import CoreGraphics
import CoreImage
import CoreVideo
import Foundation
@preconcurrency import Vision

/// Background replacement and retouching for camera frames, shared by the live preview
/// and the camera writer so what the presenter sees is what gets recorded.
///
/// This class owns the *stateful* parts — Vision requests, the previous frame's mask,
/// tracked face boxes, cached backgrounds. The image maths lives in `CameraMatte` and
/// `CameraRetouch` as pure functions.
public final class CameraFrameProcessor: @unchecked Sendable {
    /// How much of the new background's light spills over the presenter's rim.
    static let lightWrapStrength = 0.55
    /// How far the presenter's colour balance drifts toward the new background's.
    static let ambientTintStrength = 0.15
    /// Share of the previous frame's mask kept in this frame's (see `personMask`).
    static let maskHistoryWeight = 0.3
    private static let maskBufferCount = 3
    static let maximumTrackedFaces = 3
    /// Detections a face may go missing (a turned head, a hand in front) before its box
    /// is dropped, so smoothing and slimming do not flicker off for a single frame.
    static let faceHoldDetections = 2
    /// How far a tracked box moves toward each new detection. Detections jitter by a few
    /// pixels frame to frame, and the slimming warp follows the box, so an unsmoothed
    /// box made the jaw visibly wobble.
    static let faceFollowWeight = 0.6

    private let ciContext = CIContext(options: [.cacheIntermediates: false])
    private let colorSpace = CGColorSpaceCreateDeviceRGB()
    private var photoBackgroundCache: [CameraBackgroundStyle: CIImage] = [:]
    private var customBackgroundCache: [String: CIImage] = [:]
    private var staticBackgroundKey: StaticBackgroundKey?
    private var staticBackgroundValue: StaticBackground?

    private struct StaticBackgroundKey: Equatable {
        var style: CameraBackgroundStyle
        var blur: CameraBackgroundBlur
        var customImagePath: String?
        var extent: CGRect
    }

    private struct StaticBackground {
        var image: CIImage
        /// Linear average of the background, for the ambient tint on the presenter.
        var averageColor: CIColor?
    }

    private var trackedFaces: [CGRect] = []
    private var faceDetectionCountdown = 0
    /// Frames skipped between face detections — Vision on every frame at 30fps is
    /// wasted work when faces move a few pixels per frame, and the boxes are eased
    /// between detections anyway.
    private let faceDetectionFrameInterval = 2
    private var missedFaceDetections = 0
    private lazy var faceRequest = VNDetectFaceRectanglesRequest()

    /// Person segmentation is meant to run on a frame *sequence*: a sequence handler
    /// reused across frames, instead of a fresh image handler per frame, lets Vision
    /// treat consecutive frames as one clip.
    private let sequenceHandler = VNSequenceRequestHandler()
    private lazy var segmentationRequest: VNGeneratePersonSegmentationRequest = {
        let request = VNGeneratePersonSegmentationRequest()
        request.qualityLevel = .balanced
        request.outputPixelFormat = kCVPixelFormatType_OneComponent8
        return request
    }()
    private var smoothedLowResMask: CIImage?
    private var maskBuffers: [CVPixelBuffer?] = Array(repeating: nil, count: maskBufferCount)
    private var maskBufferWidth = 0
    private var maskBufferHeight = 0
    private var maskBufferCursor = 0

    public init() {}

    public func makePreviewImage(from pixelBuffer: CVPixelBuffer, preferences: RecordingPreferences) -> CGImage? {
        let image = processedImage(from: pixelBuffer, preferences: preferences)
        return ciContext.createCGImage(image, from: image.extent, format: .BGRA8, colorSpace: colorSpace)
    }

    public func processedImage(from pixelBuffer: CVPixelBuffer, preferences: RecordingPreferences) -> CIImage {
        let source = CIImage(cvPixelBuffer: pixelBuffer)
        let extent = source.extent
        let beauty = preferences.cameraBeauty

        // Retouch the presenter *before* any background goes behind them. Slimming
        // applied to the finished composite bent the virtual background's straight
        // lines around the jaw — the classic giveaway of a face filter.
        let faces = beauty.needsFaceDetection ? trackedFaces(in: pixelBuffer, extent: extent) : []
        let person = CameraRetouch.retouched(source, beauty: beauty, faces: faces)

        let style = preferences.cameraBackgroundStyle
        let blur = preferences.cameraBackgroundBlur
        guard style != .original || blur != .off else {
            return person.cropped(to: extent)
        }

        guard let lowResMask = personMask(for: pixelBuffer) else {
            // Vision failed outright. Keep the change visible rather than silently
            // showing the raw room.
            if style != .original {
                return fallbackBlendedImage(for: person, extent: extent, preferences: preferences)
            }
            return CameraMatte.softened(person, radius: liveBlurRadius(blur, extent: extent))
        }

        var mask = CameraMatte.refinedMask(lowResMask, guide: source)
        if beauty.faceSlimming > 0.001, !faces.isEmpty {
            // The matte has to follow the slimmed jaw, or a sliver of the old room would
            // show where the face used to be.
            mask = CameraRetouch.slimmedFace(mask, amount: beauty.faceSlimming, faces: faces)
        }

        if let replacement = staticBackground(for: source, extent: extent, preferences: preferences) {
            return CameraMatte.composite(
                person: person,
                background: replacement.image,
                mask: mask,
                defringe: true,
                lightWrap: Self.lightWrapStrength,
                ambient: replacement.averageColor,
                ambientStrength: Self.ambientTintStrength
            )
            .cropped(to: extent)
        }

        // The presenter's own room, blurred (or a custom picture that went missing,
        // which falls back to the room). Same scene, so no light wrap or tint.
        let radius = liveBlurRadius(blur, extent: extent)
        guard radius > 0.5 else {
            return person.cropped(to: extent)
        }
        let room = CameraMatte.haloFreeBlur(person, personMask: mask, radius: radius)
        return CameraMatte.composite(person: person, background: room, mask: mask).cropped(to: extent)
    }

    private func fallbackBlendedImage(for source: CIImage, extent: CGRect, preferences: RecordingPreferences) -> CIImage {
        let background = resolvedBackgroundImage(for: source, extent: extent, preferences: preferences)
        let foregroundAlpha = source.applyingFilter(
            "CIColorMatrix",
            parameters: [
                "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 0.78)
            ]
        )
        return foregroundAlpha
            .applyingFilter("CISourceOverCompositing", parameters: [kCIInputBackgroundImageKey: background])
            .cropped(to: extent)
    }

    // MARK: - Blur radii

    /// The user's blur level for the live room, scaled so a level looks the same at
    /// 720p and 1080p (the radii used to be fixed pixel counts).
    private func liveBlurRadius(_ blur: CameraBackgroundBlur, extent: CGRect) -> Double {
        blur.radius * Double(extent.height) / 720
    }

    /// Blur for a picture standing in for the room. Even at "off" it gets the slight
    /// softness a webcam lens gives anything a couple of metres away: a razor-sharp
    /// photo behind a camera-soft presenter is what reads as a pasted-on backdrop.
    /// Pictures take half the live room's blur on top, so a scene stays recognisable.
    private func sceneryBlurRadius(_ blur: CameraBackgroundBlur, extent: CGRect) -> Double {
        let lensSoftness = max(0.7, Double(extent.height) * 0.0016)
        let chosen = liveBlurRadius(blur, extent: extent) * 0.5
        return (lensSoftness * lensSoftness + chosen * chosen).squareRoot()
    }

    // MARK: - Backgrounds

    /// The background for the current preferences, reusing a pre-rendered bitmap
    /// when the style does not depend on the live camera frame.
    private func resolvedBackgroundImage(for source: CIImage, extent: CGRect, preferences: RecordingPreferences) -> CIImage {
        staticBackground(for: source, extent: extent, preferences: preferences)?.image
            ?? backgroundImage(for: source, extent: extent, preferences: preferences)
    }

    /// Gradients, built-in scenes and the custom picture are static per (style,
    /// blur, image, size), but as lazy CIImage recipes their gradient and
    /// Gaussian-blur chain was re-executed on the GPU for every camera frame.
    /// Render the recipe once into a bitmap and reuse it, together with its average
    /// colour. `.original` (and a missing custom picture, which falls back to blurring
    /// the live feed) stays dynamic and returns nil.
    private func staticBackground(for source: CIImage, extent: CGRect, preferences: RecordingPreferences) -> StaticBackground? {
        let style = preferences.cameraBackgroundStyle
        guard style != .original else { return nil }
        if style == .custom {
            guard let path = preferences.cameraBackgroundImagePath, !path.isEmpty,
                  cachedCustomBackground(path: path) != nil else {
                return nil
            }
        }

        let key = StaticBackgroundKey(
            style: style,
            blur: preferences.cameraBackgroundBlur,
            customImagePath: style == .custom ? preferences.cameraBackgroundImagePath : nil,
            extent: extent
        )
        if key == staticBackgroundKey, let cached = staticBackgroundValue {
            return cached
        }

        // None of the styles left at this point reads `source` (guarded above), so
        // the recipe is frame-independent and safe to freeze into a bitmap.
        let recipe = backgroundImage(for: source, extent: extent, preferences: preferences)
        guard let rendered = ciContext.createCGImage(recipe, from: extent, format: .BGRA8, colorSpace: colorSpace) else {
            return StaticBackground(image: recipe, averageColor: nil)
        }
        let image = CIImage(cgImage: rendered)
            .transformed(by: CGAffineTransform(translationX: extent.minX, y: extent.minY))
            .cropped(to: extent)
        let value = StaticBackground(image: image, averageColor: CameraMatte.averageColor(of: image, context: ciContext))
        staticBackgroundKey = key
        staticBackgroundValue = value
        return value
    }

    private func backgroundImage(
        for source: CIImage,
        extent: CGRect,
        preferences: RecordingPreferences,
        overridingStyle: CameraBackgroundStyle? = nil
    ) -> CIImage {
        switch overridingStyle ?? preferences.cameraBackgroundStyle {
        case .original:
            return CameraMatte.softened(source, radius: liveBlurRadius(preferences.cameraBackgroundBlur, extent: extent))
        case .studioBlue:
            return gradient(
                top: CIColor(red: 0.08, green: 0.22, blue: 0.52),
                bottom: CIColor(red: 0.02, green: 0.08, blue: 0.20),
                extent: extent
            )
        case .softGray:
            return gradient(
                top: CIColor(red: 0.82, green: 0.84, blue: 0.87),
                bottom: CIColor(red: 0.53, green: 0.57, blue: 0.62),
                extent: extent
            )
        case .warmSunset:
            return gradient(
                top: CIColor(red: 0.93, green: 0.56, blue: 0.35),
                bottom: CIColor(red: 0.33, green: 0.16, blue: 0.30),
                extent: extent
            )
        case .mint:
            return gradient(
                top: CIColor(red: 0.55, green: 0.78, blue: 0.70),
                bottom: CIColor(red: 0.10, green: 0.29, blue: 0.26),
                extent: extent
            )
        case .graphite:
            return gradient(
                top: CIColor(red: 0.18, green: 0.19, blue: 0.22),
                bottom: CIColor(red: 0.04, green: 0.05, blue: 0.06),
                extent: extent
            )
        case .custom:
            if let custom = customBackground(path: preferences.cameraBackgroundImagePath, extent: extent, preferences: preferences) {
                return custom
            }
            // Missing or unreadable file: fall back to the plain blurred camera feed
            // rather than dropping the person onto a flat colour.
            return backgroundImage(for: source, extent: extent, preferences: preferences, overridingStyle: .original)
        case .office, .bookshelf, .meetingRoom, .cityWindow, .lightStudio:
            if let photo = photoBackground(preferences.cameraBackgroundStyle, extent: extent, preferences: preferences) {
                return photo
            }
            return sceneBackground(preferences.cameraBackgroundStyle, extent: extent, preferences: preferences)
        }
    }

    private func photoBackground(_ style: CameraBackgroundStyle, extent: CGRect, preferences: RecordingPreferences) -> CIImage? {
        guard let image = cachedPhotoBackground(for: style) else { return nil }
        // A little overscan: the bundled pictures carry a few pixels of light border
        // (the office scene has a white column down its right side), which showed as a
        // stripe along the frame edge — as clear a "this is a picture" tell as any.
        return aspectFilled(
            image,
            into: extent,
            blurRadius: sceneryBlurRadius(preferences.cameraBackgroundBlur, extent: extent),
            overscan: 1.03
        )
    }

    /// The user's own background picture, aspect-filled into the camera frame and
    /// blurred by the same amount the built-in photo scenes use.
    private func customBackground(path: String?, extent: CGRect, preferences: RecordingPreferences) -> CIImage? {
        guard let path, !path.isEmpty, let image = cachedCustomBackground(path: path) else { return nil }
        return aspectFilled(image, into: extent, blurRadius: sceneryBlurRadius(preferences.cameraBackgroundBlur, extent: extent))
    }

    private func cachedCustomBackground(path: String) -> CIImage? {
        if let cached = customBackgroundCache[path] {
            return cached
        }
        guard let image = CIImage(contentsOf: URL(fileURLWithPath: path), options: [.colorSpace: colorSpace]) else {
            return nil
        }
        // One slot only: the path changes rarely and holding every image ever picked
        // would pin full-resolution photos in memory for the whole session.
        customBackgroundCache = [path: image]
        return image
    }

    private func aspectFilled(_ image: CIImage, into extent: CGRect, blurRadius: Double, overscan: CGFloat = 1) -> CIImage {
        let scale = overscan * max(
            extent.width / max(1, image.extent.width),
            extent.height / max(1, image.extent.height)
        )
        let scaledWidth = image.extent.width * scale
        let scaledHeight = image.extent.height * scale
        let fitted = image
            .transformed(by: CGAffineTransform(scaleX: scale, y: scale))
            .transformed(
                by: CGAffineTransform(
                    translationX: extent.midX - scaledWidth / 2,
                    y: extent.midY - scaledHeight / 2
                )
            )
            .cropped(to: extent)
        return CameraMatte.softened(fitted, radius: blurRadius)
    }

    private func cachedPhotoBackground(for style: CameraBackgroundStyle) -> CIImage? {
        if let cached = photoBackgroundCache[style] {
            return cached
        }
        guard let resourceName = photoResourceName(for: style),
              let url = photoResourceURL(named: resourceName),
              let image = CIImage(contentsOf: url, options: [.colorSpace: colorSpace]) else {
            return nil
        }
        photoBackgroundCache[style] = image
        return image
    }

    private func photoResourceURL(named resourceName: String) -> URL? {
        Bundle.module.url(
            forResource: resourceName,
            withExtension: "png",
            subdirectory: "CameraBackgrounds"
        ) ?? Bundle.module.url(forResource: resourceName, withExtension: "png")
    }

    private func photoResourceName(for style: CameraBackgroundStyle) -> String? {
        switch style {
        case .office:
            "office-photo"
        case .bookshelf:
            "bookshelf-photo"
        case .meetingRoom:
            "meeting-room-photo"
        case .cityWindow:
            "city-window-photo"
        case .lightStudio:
            "light-studio-photo"
        default:
            nil
        }
    }

    private func sceneBackground(_ style: CameraBackgroundStyle, extent: CGRect, preferences: RecordingPreferences) -> CIImage {
        let width = max(16, Int(extent.width.rounded(.up)))
        let height = max(16, Int(extent.height.rounded(.up)))
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue

        guard let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            return gradient(
                top: CIColor(red: 0.72, green: 0.74, blue: 0.78),
                bottom: CIColor(red: 0.40, green: 0.43, blue: 0.48),
                extent: extent
            )
        }

        let canvas = CGRect(x: 0, y: 0, width: CGFloat(width), height: CGFloat(height))
        drawScene(style, in: canvas, context: context)

        guard let cgImage = context.makeImage() else {
            return CIImage(color: CIColor(red: 0.64, green: 0.66, blue: 0.70)).cropped(to: extent)
        }

        let image = CIImage(cgImage: cgImage)
            .transformed(by: CGAffineTransform(translationX: extent.minX, y: extent.minY))
            .cropped(to: extent)
        return CameraMatte.softened(image, radius: sceneryBlurRadius(preferences.cameraBackgroundBlur, extent: extent))
    }

    private func drawScene(_ style: CameraBackgroundStyle, in rect: CGRect, context: CGContext) {
        switch style {
        case .office:
            drawOfficeScene(in: rect, context: context)
        case .bookshelf:
            drawBookshelfScene(in: rect, context: context)
        case .meetingRoom:
            drawMeetingRoomScene(in: rect, context: context)
        case .cityWindow:
            drawCityWindowScene(in: rect, context: context)
        case .lightStudio:
            drawLightStudioScene(in: rect, context: context)
        default:
            context.setFillColor(cgColor(red: 0.65, green: 0.67, blue: 0.70))
            context.fill(rect)
        }
    }

    private func drawOfficeScene(in rect: CGRect, context: CGContext) {
        fill(rect, color: cgColor(red: 0.80, green: 0.82, blue: 0.78), context: context)
        fill(CGRect(x: rect.width * 0.05, y: rect.height * 0.44, width: rect.width * 0.28, height: rect.height * 0.42), color: cgColor(red: 0.84, green: 0.90, blue: 0.93), context: context)
        fill(CGRect(x: rect.width * 0.07, y: rect.height * 0.46, width: rect.width * 0.24, height: rect.height * 0.38), color: cgColor(red: 0.58, green: 0.70, blue: 0.78), context: context)
        fill(CGRect(x: rect.width * 0.60, y: rect.height * 0.48, width: rect.width * 0.30, height: rect.height * 0.22), color: cgColor(red: 0.68, green: 0.64, blue: 0.58), context: context)
        fill(CGRect(x: 0, y: 0, width: rect.width, height: rect.height * 0.24), color: cgColor(red: 0.45, green: 0.38, blue: 0.30), context: context)
        fill(CGRect(x: rect.width * 0.58, y: rect.height * 0.18, width: rect.width * 0.24, height: rect.height * 0.06), color: cgColor(red: 0.20, green: 0.23, blue: 0.24), context: context)
        fill(CGRect(x: rect.width * 0.82, y: rect.height * 0.22, width: rect.width * 0.05, height: rect.height * 0.18), color: cgColor(red: 0.12, green: 0.32, blue: 0.22), context: context)
    }

    private func drawBookshelfScene(in rect: CGRect, context: CGContext) {
        fill(rect, color: cgColor(red: 0.50, green: 0.42, blue: 0.33), context: context)
        for row in 0..<4 {
            let shelfY = rect.height * (0.18 + CGFloat(row) * 0.19)
            fill(CGRect(x: rect.width * 0.08, y: shelfY, width: rect.width * 0.84, height: rect.height * 0.035), color: cgColor(red: 0.26, green: 0.18, blue: 0.12), context: context)
            for column in 0..<10 {
                let bookX = rect.width * (0.10 + CGFloat(column) * 0.078)
                let bookHeight = rect.height * (0.10 + CGFloat((row + column) % 3) * 0.022)
                let palette = CGFloat((row * 3 + column) % 5)
                fill(
                    CGRect(x: bookX, y: shelfY + rect.height * 0.035, width: rect.width * 0.044, height: bookHeight),
                    color: shelfBookColor(index: palette),
                    context: context
                )
            }
        }
        fill(CGRect(x: 0, y: 0, width: rect.width, height: rect.height * 0.18), color: cgColor(red: 0.28, green: 0.22, blue: 0.18), context: context)
    }

    private func drawMeetingRoomScene(in rect: CGRect, context: CGContext) {
        fill(rect, color: cgColor(red: 0.70, green: 0.73, blue: 0.75), context: context)
        fill(CGRect(x: rect.width * 0.14, y: rect.height * 0.48, width: rect.width * 0.72, height: rect.height * 0.24), color: cgColor(red: 0.86, green: 0.88, blue: 0.86), context: context)
        fill(CGRect(x: rect.width * 0.18, y: rect.height * 0.52, width: rect.width * 0.64, height: rect.height * 0.16), color: cgColor(red: 0.55, green: 0.67, blue: 0.75), context: context)
        fill(CGRect(x: rect.width * 0.16, y: rect.height * 0.12, width: rect.width * 0.68, height: rect.height * 0.17), color: cgColor(red: 0.37, green: 0.31, blue: 0.25), context: context)
        for column in 0..<4 {
            fill(CGRect(x: rect.width * (0.20 + CGFloat(column) * 0.16), y: rect.height * 0.06, width: rect.width * 0.08, height: rect.height * 0.11), color: cgColor(red: 0.13, green: 0.15, blue: 0.16), context: context)
        }
    }

    private func drawCityWindowScene(in rect: CGRect, context: CGContext) {
        fill(rect, color: cgColor(red: 0.70, green: 0.77, blue: 0.84), context: context)
        fill(CGRect(x: rect.width * 0.08, y: rect.height * 0.20, width: rect.width * 0.84, height: rect.height * 0.60), color: cgColor(red: 0.84, green: 0.90, blue: 0.94), context: context)
        for column in 0..<7 {
            let buildingHeight = rect.height * (0.18 + CGFloat((column * 2) % 4) * 0.06)
            fill(CGRect(x: rect.width * (0.12 + CGFloat(column) * 0.11), y: rect.height * 0.20, width: rect.width * 0.08, height: buildingHeight), color: cgColor(red: 0.40, green: 0.47, blue: 0.54), context: context)
        }
        fill(CGRect(x: rect.width * 0.08, y: rect.height * 0.18, width: rect.width * 0.84, height: rect.height * 0.035), color: cgColor(red: 0.21, green: 0.23, blue: 0.25), context: context)
        fill(CGRect(x: 0, y: 0, width: rect.width, height: rect.height * 0.18), color: cgColor(red: 0.58, green: 0.54, blue: 0.49), context: context)
    }

    private func drawLightStudioScene(in rect: CGRect, context: CGContext) {
        fill(rect, color: cgColor(red: 0.88, green: 0.89, blue: 0.86), context: context)
        fill(CGRect(x: 0, y: 0, width: rect.width, height: rect.height * 0.28), color: cgColor(red: 0.72, green: 0.70, blue: 0.66), context: context)
        fill(CGRect(x: rect.width * 0.12, y: rect.height * 0.36, width: rect.width * 0.17, height: rect.height * 0.34), color: cgColor(red: 0.94, green: 0.92, blue: 0.86), context: context)
        fill(CGRect(x: rect.width * 0.72, y: rect.height * 0.33, width: rect.width * 0.16, height: rect.height * 0.42), color: cgColor(red: 0.95, green: 0.93, blue: 0.88), context: context)
        fill(CGRect(x: rect.width * 0.40, y: rect.height * 0.22, width: rect.width * 0.20, height: rect.height * 0.06), color: cgColor(red: 0.42, green: 0.43, blue: 0.43), context: context)
    }

    private func fill(_ rect: CGRect, color: CGColor, context: CGContext) {
        context.setFillColor(color)
        context.fill(rect)
    }

    private func shelfBookColor(index: CGFloat) -> CGColor {
        switch Int(index) {
        case 0:
            cgColor(red: 0.50, green: 0.16, blue: 0.14)
        case 1:
            cgColor(red: 0.14, green: 0.29, blue: 0.47)
        case 2:
            cgColor(red: 0.78, green: 0.58, blue: 0.22)
        case 3:
            cgColor(red: 0.24, green: 0.42, blue: 0.28)
        default:
            cgColor(red: 0.72, green: 0.70, blue: 0.62)
        }
    }

    private func cgColor(red: CGFloat, green: CGFloat, blue: CGFloat, alpha: CGFloat = 1) -> CGColor {
        CGColor(colorSpace: colorSpace, components: [red, green, blue, alpha]) ?? CGColor(gray: 0.5, alpha: alpha)
    }

    private func gradient(top: CIColor, bottom: CIColor, extent: CGRect) -> CIImage {
        guard let filter = CIFilter(name: "CILinearGradient") else {
            return CIImage(color: bottom).cropped(to: extent)
        }

        filter.setValue(CIVector(x: extent.midX, y: extent.maxY), forKey: "inputPoint0")
        filter.setValue(CIVector(x: extent.midX, y: extent.minY), forKey: "inputPoint1")
        filter.setValue(top, forKey: "inputColor0")
        filter.setValue(bottom, forKey: "inputColor1")
        return filter.outputImage?.cropped(to: extent) ?? CIImage(color: bottom).cropped(to: extent)
    }

    // MARK: - Person mask

    /// Vision's low-resolution person mask for this frame, blended with the previous
    /// frame's and rendered into a buffer this processor owns.
    ///
    /// Rendering is what makes the history safe to keep: Vision reuses its output
    /// buffers, and chaining each frame's blend onto the last one's recipe would grow
    /// the Core Image graph without bound.
    private func personMask(for pixelBuffer: CVPixelBuffer) -> CIImage? {
        do {
            try sequenceHandler.perform([segmentationRequest], on: pixelBuffer, orientation: .up)
        } catch {
            return nil
        }
        guard let observation = segmentationRequest.results?.first else {
            return nil
        }

        let visionBuffer = observation.pixelBuffer
        let raw = CIImage(cvPixelBuffer: visionBuffer, options: [.colorSpace: NSNull()])
        guard let buffer = nextMaskBuffer(
            width: CVPixelBufferGetWidth(visionBuffer),
            height: CVPixelBufferGetHeight(visionBuffer)
        ) else {
            smoothedLowResMask = nil
            return raw
        }

        let blended = CameraMatte.temporallySmoothed(raw, previous: smoothedLowResMask, previousWeight: Self.maskHistoryWeight)
        ciContext.render(blended, to: buffer, bounds: raw.extent, colorSpace: nil)
        let stored = CIImage(cvPixelBuffer: buffer, options: [.colorSpace: NSNull()])
        smoothedLowResMask = stored
        return stored
    }

    /// A ring of three: this frame writes one buffer while reading the previous frame's,
    /// and the one before that has long been rendered by whoever consumed it.
    private func nextMaskBuffer(width: Int, height: Int) -> CVPixelBuffer? {
        if width != maskBufferWidth || height != maskBufferHeight {
            // A different camera or quality level: the old history no longer lines up.
            maskBuffers = Array(repeating: nil, count: Self.maskBufferCount)
            maskBufferWidth = width
            maskBufferHeight = height
            smoothedLowResMask = nil
        }
        maskBufferCursor = (maskBufferCursor + 1) % Self.maskBufferCount
        if let existing = maskBuffers[maskBufferCursor] {
            return existing
        }

        var created: CVPixelBuffer?
        let attributes: [String: Any] = [kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()]
        let status = CVPixelBufferCreate(
            nil,
            width,
            height,
            kCVPixelFormatType_OneComponent8,
            attributes as CFDictionary,
            &created
        )
        guard status == kCVReturnSuccess, let created else { return nil }
        maskBuffers[maskBufferCursor] = created
        return created
    }

    // MARK: - Face tracking

    /// Face boxes in pixel space, for the skin prior and the slimming warp.
    ///
    /// Vision face detection is too slow to run on every frame at 30fps and faces move
    /// a few pixels per frame, so detect every few frames, ease the boxes toward each
    /// new detection, and hold them briefly through a missed detection.
    private func trackedFaces(in pixelBuffer: CVPixelBuffer, extent: CGRect) -> [CGRect] {
        // Reuse the last result between detections — including a result of "nobody
        // here", otherwise an empty frame would run Vision on every single frame.
        guard faceDetectionCountdown <= 0 else {
            faceDetectionCountdown -= 1
            return trackedFaces
        }
        faceDetectionCountdown = faceDetectionFrameInterval

        let handler = VNImageRequestHandler(cvPixelBuffer: pixelBuffer, orientation: .up, options: [:])
        do {
            try handler.perform([faceRequest])
        } catch {
            return trackedFaces
        }

        let detected = (faceRequest.results ?? [])
            .map { observation -> CGRect in
                let box = observation.boundingBox
                return CGRect(
                    x: extent.minX + box.minX * extent.width,
                    y: extent.minY + box.minY * extent.height,
                    width: box.width * extent.width,
                    height: box.height * extent.height
                )
            }
            .sorted { $0.width * $0.height > $1.width * $1.height }
            .prefix(Self.maximumTrackedFaces)

        guard !detected.isEmpty else {
            missedFaceDetections += 1
            if missedFaceDetections > Self.faceHoldDetections {
                trackedFaces = []
            }
            return trackedFaces
        }
        missedFaceDetections = 0
        trackedFaces = Self.followed(Array(detected), from: trackedFaces)
        return trackedFaces
    }

    /// Eases each new detection's box from the tracked box nearest to it; a face with
    /// no tracked box close by is taken as is.
    static func followed(_ detected: [CGRect], from previous: [CGRect]) -> [CGRect] {
        detected.map { face in
            func distance(_ other: CGRect) -> CGFloat {
                hypot(other.midX - face.midX, other.midY - face.midY)
            }
            guard let match = previous.min(by: { distance($0) < distance($1) }),
                  distance(match) < face.width * 0.5 else {
                return face
            }
            let weight = CGFloat(faceFollowWeight)
            return CGRect(
                x: match.minX + (face.minX - match.minX) * weight,
                y: match.minY + (face.minY - match.minY) * weight,
                width: match.width + (face.width - match.width) * weight,
                height: match.height + (face.height - match.height) * weight
            )
        }
    }
}
