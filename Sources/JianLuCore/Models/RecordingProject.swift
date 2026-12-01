import CoreGraphics
import Foundation

public enum CameraFrameShape: String, Codable, CaseIterable, Sendable {
    case circle
    case ellipse
    case square
    case roundedSquare

    public var displayName: String {
        switch self {
        case .circle:
            tr("圆形", "Circle")
        case .ellipse:
            tr("椭圆", "Oval")
        case .square:
            tr("方形", "Square")
        case .roundedSquare:
            tr("圆角方形", "Rounded")
        }
    }

    /// Whether the bubble is forced to a square box. 圆形/方形/圆角方形 all need a
    /// square so a "circle" is a real circle on a 16:9 canvas; 椭圆 is the shape that
    /// deliberately keeps the normalized frame's own aspect ratio and therefore looks
    /// like an oval. See `NormalizedRect.cameraBubbleRect(in:shape:)`.
    public var usesSquareBubble: Bool {
        self != .ellipse
    }
}

public enum CameraBackgroundStyle: String, Codable, CaseIterable, Sendable {
    case original
    case studioBlue
    case softGray
    case warmSunset
    case mint
    case graphite
    case office
    case bookshelf
    case meetingRoom
    case cityWindow
    case lightStudio
    case custom

    public var displayName: String {
        switch self {
        case .original:
            tr("原始背景", "Original")
        case .studioBlue:
            tr("商务蓝", "Studio Blue")
        case .softGray:
            tr("浅灰", "Soft Gray")
        case .warmSunset:
            tr("暖橙", "Warm Sunset")
        case .mint:
            tr("薄荷绿", "Mint")
        case .graphite:
            tr("深灰", "Graphite")
        case .office:
            tr("真实办公室", "Office")
        case .bookshelf:
            tr("书架", "Bookshelf")
        case .meetingRoom:
            tr("会议室", "Meeting Room")
        case .cityWindow:
            tr("城市窗景", "City Window")
        case .lightStudio:
            tr("明亮影棚", "Bright Studio")
        case .custom:
            tr("自定义图片", "Custom Image")
        }
    }

    /// Whether this style paints a user-supplied image rather than a built-in scene.
    public var usesCustomImage: Bool {
        self == .custom
    }
}

public enum CameraBackgroundBlur: String, Codable, CaseIterable, Sendable {
    case off
    case light
    case medium
    case strong

    public var displayName: String {
        switch self {
        case .off:
            tr("关闭", "Off")
        case .light:
            tr("轻度", "Light")
        case .medium:
            tr("中度", "Medium")
        case .strong:
            tr("重度", "Strong")
        }
    }

    public var radius: Double {
        switch self {
        case .off:
            0
        case .light:
            8
        case .medium:
            16
        case .strong:
            26
        }
    }
}

/// How the camera's background is treated, the way a presenter thinks about it: left
/// alone, blurred, or replaced. It is stored through the two existing preferences
/// (style + blur), so saved preferences and projects need no migration.
public enum CameraBackgroundMode: String, CaseIterable, Sendable {
    case off
    case blur
    case replace

    public var displayName: String {
        switch self {
        case .off:
            tr("关闭", "Off")
        case .blur:
            tr("虚化", "Blur")
        case .replace:
            tr("替换", "Replace")
        }
    }
}

public extension CameraBackgroundStyle {
    /// Every style that swaps the real background for something else.
    static var replacements: [CameraBackgroundStyle] {
        allCases.filter { $0 != .original }
    }
}

public enum ZoomShortcut: String, Codable, CaseIterable, Sendable {
    case controlOptionCommandZ
    case controlOptionZ
    case controlOptionCommandSpace
    case controlOptionSpace

    public var displayName: String {
        switch self {
        case .controlOptionCommandZ:
            "⌃⌥⌘Z"
        case .controlOptionZ:
            "⌃⌥Z"
        case .controlOptionCommandSpace:
            "⌃⌥⌘Space"
        case .controlOptionSpace:
            "⌃⌥Space"
        }
    }
}

/// Which physical mouse button toggles the recording zoom. 简录 only *observes* the
/// button state (`NSEvent.pressedMouseButtons` polling), so the click still reaches
/// whatever app is under the cursor — nothing is swallowed.
public enum ZoomMouseButton: String, Codable, CaseIterable, Sendable {
    case off
    case middle
    case right
    case left

    public var displayName: String {
        switch self {
        case .off:
            tr("关闭", "Off")
        case .middle:
            tr("鼠标中键", "Middle button")
        case .right:
            tr("鼠标右键", "Right button")
        case .left:
            tr("鼠标左键", "Left button")
        }
    }

    /// The bit inside `NSEvent.pressedMouseButtons` for this button
    /// (bit 0 = 左键, bit 1 = 右键, bit 2 = 中键). `0` means "no button".
    public var pressedButtonMask: Int {
        switch self {
        case .off:
            0
        case .left:
            1 << 0
        case .right:
            1 << 1
        case .middle:
            1 << 2
        }
    }
}

/// Individually adjustable beauty controls, all 0…1.
///
/// Split out of the old single `cameraBeautyLevel` so each effect can be dialled in on
/// its own — smoothing evens skin texture, whitening lifts skin tone, and slimming
/// pulls the jaw of the detected face inward. See `CameraRetouch` for how each works.
public struct CameraBeautySettings: Codable, Equatable, Sendable {
    /// 磨皮 — edge-preserving smoothing, on skin only.
    public var smoothing: Double
    /// 美白 — brightens skin with a mid-tone lift, plus a little everywhere.
    public var whitening: Double
    /// 瘦脸 — narrows the jaw using Vision's detected face box.
    public var faceSlimming: Double

    public static let off = CameraBeautySettings(smoothing: 0, whitening: 0, faceSlimming: 0)
    /// Visible on a close look, invisible as an effect.
    public static let natural = CameraBeautySettings(smoothing: 0.5, whitening: 0.35, faceSlimming: 0.1)
    /// 精致 — clearly retouched: smooth skin, bright tone, a slimmer jaw.
    public static let refined = CameraBeautySettings(smoothing: 0.85, whitening: 0.6, faceSlimming: 0.4)

    public var isEnabled: Bool {
        smoothing > 0.001 || whitening > 0.001 || faceSlimming > 0.001
    }

    /// Every control uses the face box: slimming warps around it, and smoothing and
    /// whitening weight the skin mask toward it so skin-coloured walls and wooden
    /// shelves are left alone. All off is the only case that skips Vision.
    public var needsFaceDetection: Bool {
        isEnabled
    }

    public init(smoothing: Double, whitening: Double, faceSlimming: Double) {
        self.smoothing = Self.clamped(smoothing)
        self.whitening = Self.clamped(whitening)
        self.faceSlimming = Self.clamped(faceSlimming)
    }

    /// Migration for recordings and preferences saved with the single beauty slider:
    /// the old slider mostly did light smoothing plus a touch of brightening.
    public init(legacyLevel: Double) {
        let level = Self.clamped(legacyLevel)
        self.init(smoothing: level, whitening: level * 0.5, faceSlimming: 0)
    }

    private static func clamped(_ value: Double) -> Double {
        guard value.isFinite else { return 0 }
        return min(max(value, 0), 1)
    }
}

public enum CaptureShortcutPreset: String, Codable, CaseIterable, Sendable {
    case jianLuDefault
    case macReplacement

    public var displayName: String {
        switch self {
        case .jianLuDefault:
            tr("简录默认", "JianLu default")
        case .macReplacement:
            tr("替代系统快捷键", "Replace system keys")
        }
    }

    public var detail: String {
        switch self {
        case .jianLuDefault:
            tr(
                "截图 ⌃⌥⌘4，录屏 ⌃⌥⌘R；不拦截 macOS 原生 ⇧⌘3、⇧⌘4、⇧⌘5",
                "Screenshot ⌃⌥⌘4, recording ⌃⌥⌘R. macOS ⇧⌘3/4/5 keep working as usual."
            )
        case .macReplacement:
            tr(
                "接管 ⇧⌘3、⇧⌘4、⇧⌘5：简录用于全屏截图、区域截图和录屏入口，并阻止 macOS 原生截图/录屏继续响应",
                "JianLu takes over ⇧⌘3, ⇧⌘4 and ⇧⌘5 for full-screen shots, region shots and recording, and blocks the macOS originals."
            )
        }
    }
}

public struct RecordingPreferences: Codable, Equatable, Sendable {
    public var includeAppInterface: Bool
    public var cameraEnabled: Bool
    public var microphoneEnabled: Bool
    public var microphoneNoiseReductionEnabled: Bool
    /// AVFoundation `uniqueID` of the camera to record with; `nil` follows whatever
    /// macOS reports as the default camera. Stored as an ID rather than an index so a
    /// remembered choice survives unplugging and replugging other devices.
    public var cameraDeviceID: String?
    /// AVFoundation `uniqueID` of the microphone to record with; `nil` follows the
    /// system default input. The same string drives both capture paths — it is handed
    /// to `SCStreamConfiguration.microphoneCaptureDeviceID` for the plain path and
    /// translated to a CoreAudio device for the noise-reduced `AVAudioEngine` path.
    public var microphoneDeviceID: String?
    public var cameraBackgroundStyle: CameraBackgroundStyle
    public var cameraBackgroundBlur: CameraBackgroundBlur
    /// Absolute path of the user's own background image, used when
    /// `cameraBackgroundStyle == .custom`.
    public var cameraBackgroundImagePath: String?
    public var cameraBeauty: CameraBeautySettings
    public var cameraFrame: NormalizedRect
    public var cameraShape: CameraFrameShape
    public var zoomShortcut: ZoomShortcut
    public var zoomMouseButton: ZoomMouseButton
    public var captureShortcutPreset: CaptureShortcutPreset
    public var screenshotAutoCopyOnFinish: Bool
    /// Freeze the whole screen the instant the screenshot shortcut fires, and select
    /// the region on that still frame, so the capture is exactly what the user saw
    /// when they pressed the key. Off = select over the live screen (macOS behavior).
    public var screenshotFreezesScreen: Bool
    /// Bring the main window back when a recording stops. Off by default: the window
    /// is minimized while recording, and restoring it would pull focus away from
    /// whatever the user moved on to. The menu bar icon reopens it on demand.
    public var openMainWindowAfterRecording: Bool
    /// UI language; `.system` follows the Mac's preferred languages.
    public var language: AppLanguage
    public var recordingDirectoryPath: String?
    public var lastSelectedRegion: RecordingRegion?

    private enum CodingKeys: String, CodingKey {
        case includeAppInterface
        case cameraEnabled
        case microphoneEnabled
        case microphoneNoiseReductionEnabled
        case cameraDeviceID
        case microphoneDeviceID
        case cameraBackgroundStyle
        case cameraBackgroundBlur
        case cameraBackgroundImagePath
        case cameraBeauty
        case cameraFrame
        case cameraShape
        case zoomShortcut
        case zoomMouseButton
        case captureShortcutPreset
        case screenshotAutoCopyOnFinish
        case screenshotFreezesScreen
        case openMainWindowAfterRecording
        case language
        case recordingDirectoryPath
        case lastSelectedRegion
    }

    /// Keys that only exist in files written by older builds.
    private enum LegacyCodingKeys: String, CodingKey {
        case cameraBeautyLevel
    }

    public init(
        includeAppInterface: Bool,
        cameraEnabled: Bool = false,
        microphoneEnabled: Bool = true,
        microphoneNoiseReductionEnabled: Bool = false,
        cameraDeviceID: String? = nil,
        microphoneDeviceID: String? = nil,
        cameraBackgroundStyle: CameraBackgroundStyle,
        cameraBackgroundBlur: CameraBackgroundBlur,
        cameraBackgroundImagePath: String? = nil,
        cameraBeauty: CameraBeautySettings = .natural,
        cameraFrame: NormalizedRect = .defaultCameraFrame,
        cameraShape: CameraFrameShape = .circle,
        zoomShortcut: ZoomShortcut = .controlOptionCommandZ,
        zoomMouseButton: ZoomMouseButton = .middle,
        captureShortcutPreset: CaptureShortcutPreset = .jianLuDefault,
        screenshotAutoCopyOnFinish: Bool = true,
        screenshotFreezesScreen: Bool = true,
        openMainWindowAfterRecording: Bool = false,
        language: AppLanguage = .system,
        recordingDirectoryPath: String? = nil,
        lastSelectedRegion: RecordingRegion? = nil
    ) {
        self.includeAppInterface = includeAppInterface
        self.cameraEnabled = cameraEnabled
        self.microphoneEnabled = microphoneEnabled
        self.microphoneNoiseReductionEnabled = microphoneNoiseReductionEnabled
        self.cameraDeviceID = cameraDeviceID
        self.microphoneDeviceID = microphoneDeviceID
        self.cameraBackgroundStyle = cameraBackgroundStyle
        self.cameraBackgroundBlur = cameraBackgroundBlur
        self.cameraBackgroundImagePath = cameraBackgroundImagePath
        self.cameraBeauty = cameraBeauty
        self.cameraFrame = cameraFrame.clampedCameraFrame
        self.cameraShape = cameraShape
        self.zoomShortcut = zoomShortcut
        self.zoomMouseButton = zoomMouseButton
        self.captureShortcutPreset = captureShortcutPreset
        self.screenshotAutoCopyOnFinish = screenshotAutoCopyOnFinish
        self.screenshotFreezesScreen = screenshotFreezesScreen
        self.openMainWindowAfterRecording = openMainWindowAfterRecording
        self.language = language
        self.recordingDirectoryPath = recordingDirectoryPath
        self.lastSelectedRegion = lastSelectedRegion
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        includeAppInterface = try container.decodeIfPresent(Bool.self, forKey: .includeAppInterface) ?? false
        cameraEnabled = try container.decodeIfPresent(Bool.self, forKey: .cameraEnabled) ?? false
        microphoneEnabled = try container.decodeIfPresent(Bool.self, forKey: .microphoneEnabled) ?? true
        microphoneNoiseReductionEnabled = try container.decodeIfPresent(Bool.self, forKey: .microphoneNoiseReductionEnabled) ?? false
        cameraDeviceID = try container.decodeIfPresent(String.self, forKey: .cameraDeviceID)
        microphoneDeviceID = try container.decodeIfPresent(String.self, forKey: .microphoneDeviceID)
        cameraBackgroundStyle = (try? container.decodeIfPresent(CameraBackgroundStyle.self, forKey: .cameraBackgroundStyle)) ?? .original
        cameraBackgroundBlur = (try? container.decodeIfPresent(CameraBackgroundBlur.self, forKey: .cameraBackgroundBlur)) ?? .light
        cameraBackgroundImagePath = try container.decodeIfPresent(String.self, forKey: .cameraBackgroundImagePath)
        // Preferences and projects saved before the split still carry a single slider.
        if let beauty = try? container.decodeIfPresent(CameraBeautySettings.self, forKey: .cameraBeauty) {
            cameraBeauty = beauty
        } else {
            let legacy = try decoder.container(keyedBy: LegacyCodingKeys.self)
            cameraBeauty = CameraBeautySettings(
                legacyLevel: try legacy.decodeIfPresent(Double.self, forKey: .cameraBeautyLevel) ?? 0.25
            )
        }
        cameraFrame = (try container.decodeIfPresent(NormalizedRect.self, forKey: .cameraFrame) ?? .defaultCameraFrame).clampedCameraFrame
        cameraShape = (try? container.decodeIfPresent(CameraFrameShape.self, forKey: .cameraShape)) ?? .circle
        zoomShortcut = (try? container.decodeIfPresent(ZoomShortcut.self, forKey: .zoomShortcut)) ?? .controlOptionCommandZ
        zoomMouseButton = (try? container.decodeIfPresent(ZoomMouseButton.self, forKey: .zoomMouseButton)) ?? .middle
        captureShortcutPreset = (try? container.decodeIfPresent(CaptureShortcutPreset.self, forKey: .captureShortcutPreset)) ?? .jianLuDefault
        screenshotAutoCopyOnFinish = try container.decodeIfPresent(Bool.self, forKey: .screenshotAutoCopyOnFinish) ?? true
        screenshotFreezesScreen = try container.decodeIfPresent(Bool.self, forKey: .screenshotFreezesScreen) ?? true
        openMainWindowAfterRecording = try container.decodeIfPresent(Bool.self, forKey: .openMainWindowAfterRecording) ?? false
        language = (try? container.decodeIfPresent(AppLanguage.self, forKey: .language)) ?? .system
        recordingDirectoryPath = try container.decodeIfPresent(String.self, forKey: .recordingDirectoryPath)
        lastSelectedRegion = try container.decodeIfPresent(RecordingRegion.self, forKey: .lastSelectedRegion)
    }

    public static let defaults = RecordingPreferences(
        includeAppInterface: false,
        microphoneEnabled: true,
        microphoneNoiseReductionEnabled: false,
        cameraBackgroundStyle: .original,
        cameraBackgroundBlur: .light,
        cameraBeauty: .natural,
        cameraFrame: .defaultCameraFrame,
        cameraShape: .circle,
        zoomShortcut: .controlOptionCommandZ,
        zoomMouseButton: .middle,
        captureShortcutPreset: .jianLuDefault,
        screenshotAutoCopyOnFinish: true,
        screenshotFreezesScreen: true,
        openMainWindowAfterRecording: false
    )
}

public extension RecordingPreferences {
    var cameraBackgroundMode: CameraBackgroundMode {
        if cameraBackgroundStyle != .original {
            return .replace
        }
        return cameraBackgroundBlur == .off ? .off : .blur
    }

    /// Off really is off: the real background, unblurred. Blur keeps the chosen amount
    /// (or starts at medium), and replace returns to `replacement`.
    mutating func setCameraBackgroundMode(_ mode: CameraBackgroundMode, replacement: CameraBackgroundStyle = .office) {
        switch mode {
        case .off:
            cameraBackgroundStyle = .original
            cameraBackgroundBlur = .off
        case .blur:
            cameraBackgroundStyle = .original
            if cameraBackgroundBlur == .off {
                cameraBackgroundBlur = .medium
            }
        case .replace:
            cameraBackgroundStyle = replacement == .original ? .office : replacement
        }
    }
}

public struct RecordingRegion: Codable, Equatable, Sendable {
    public var displayID: UInt32
    public var x: Double
    public var y: Double
    public var width: Double
    public var height: Double

    public var isUsable: Bool {
        width >= 80 && height >= 80
    }

    public init(displayID: UInt32, x: Double, y: Double, width: Double, height: Double) {
        self.displayID = displayID
        self.x = x
        self.y = y
        self.width = max(0, width)
        self.height = max(0, height)
    }

    public func screenCaptureSourceRect(
        displayPointWidth: Double,
        displayPointHeight: Double
    ) -> CGRect {
        let pointWidth = min(max(80, width), max(80, displayPointWidth))
        let pointHeight = min(max(80, height), max(80, displayPointHeight))
        let pointX = min(max(0, x), max(0, displayPointWidth - pointWidth))
        let pointY = min(max(0, y), max(0, displayPointHeight - pointHeight))
        return CGRect(x: pointX, y: pointY, width: pointWidth, height: pointHeight)
    }

    public func screenCaptureOutputSize(
        displayPixelWidth: Double,
        displayPixelHeight: Double,
        displayPointWidth: Double,
        displayPointHeight: Double
    ) -> CGSize {
        sourceRect(
            displayPixelWidth: displayPixelWidth,
            displayPixelHeight: displayPixelHeight,
            displayPointWidth: displayPointWidth,
            displayPointHeight: displayPointHeight
        ).size
    }

    public func sourceRect(
        displayPixelWidth: Double,
        displayPixelHeight: Double,
        displayPointWidth: Double,
        displayPointHeight: Double
    ) -> CGRect {
        let scaleX = displayPixelWidth / max(1, displayPointWidth)
        let scaleY = displayPixelHeight / max(1, displayPointHeight)
        let sourceRect = screenCaptureSourceRect(
            displayPointWidth: displayPointWidth,
            displayPointHeight: displayPointHeight
        )
        let pixelWidth = min(max(80, sourceRect.width * scaleX), max(80, displayPixelWidth))
        let pixelHeight = min(max(80, sourceRect.height * scaleY), max(80, displayPixelHeight))
        let pixelX = min(max(0, sourceRect.minX * scaleX), max(0, displayPixelWidth - pixelWidth))
        let pixelY = min(max(0, sourceRect.minY * scaleY), max(0, displayPixelHeight - pixelHeight))
        return CGRect(x: pixelX, y: pixelY, width: pixelWidth, height: pixelHeight)
    }
}

public struct CameraLayoutEvent: Codable, Equatable, Sendable {
    public var time: TimeInterval
    public var frame: NormalizedRect
    public var shape: CameraFrameShape
    public var isVisible: Bool

    public init(time: TimeInterval, frame: NormalizedRect, shape: CameraFrameShape, isVisible: Bool) {
        self.time = time
        self.frame = frame
        self.shape = shape
        self.isVisible = isVisible
    }
}

public struct ZoomEvent: Codable, Equatable, Sendable {
    public var time: TimeInterval
    public var magnification: Double
    public var focus: NormalizedPoint

    public init(time: TimeInterval, magnification: Double, focus: NormalizedPoint) {
        self.time = time
        self.magnification = magnification
        self.focus = focus
    }
}

public struct NormalizedPoint: Codable, Equatable, Hashable, Sendable {
    public var x: Double
    public var y: Double

    public init(x: Double, y: Double) {
        self.x = x
        self.y = y
    }
}

public struct StrokePoint: Codable, Equatable, Sendable {
    public var time: TimeInterval
    public var point: NormalizedPoint

    public init(time: TimeInterval, point: NormalizedPoint) {
        self.time = time
        self.point = point
    }
}

public enum AnnotationTool: String, Codable, CaseIterable, Sendable {
    case pen
    case highlight
    case line
    case arrow
    case rectangle
    case ellipse

    public var displayName: String {
        switch self {
        case .pen:
            tr("画笔", "Pen")
        case .highlight:
            tr("高亮", "Highlight")
        case .line:
            tr("直线", "Line")
        case .arrow:
            tr("箭头", "Arrow")
        case .rectangle:
            tr("方框", "Rectangle")
        case .ellipse:
            tr("圆框", "Ellipse")
        }
    }

    public var isShapeTool: Bool {
        self == .line || self == .arrow || self == .rectangle || self == .ellipse
    }
}

public struct AnnotationEvent: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public var time: TimeInterval
    public var tool: AnnotationTool
    public var points: [StrokePoint]
    public var colorHex: String
    public var lineWidth: Double

    public init(
        id: UUID = UUID(),
        time: TimeInterval,
        tool: AnnotationTool,
        points: [StrokePoint],
        colorHex: String,
        lineWidth: Double
    ) {
        self.id = id
        self.time = time
        self.tool = tool
        self.points = points
        self.colorHex = colorHex
        self.lineWidth = lineWidth
    }
}

public struct AnnotationClearEvent: Codable, Equatable, Sendable {
    public var time: TimeInterval

    public init(time: TimeInterval) {
        self.time = time
    }
}

public enum EffectEvent: Codable, Equatable, Sendable {
    case cameraLayout(CameraLayoutEvent)
    case zoom(ZoomEvent)
    case annotation(AnnotationEvent)
    case annotationClear(AnnotationClearEvent)

    public var time: TimeInterval {
        switch self {
        case .cameraLayout(let event):
            event.time
        case .zoom(let event):
            event.time
        case .annotation(let event):
            event.time
        case .annotationClear(let event):
            event.time
        }
    }
}

/// What a take captured. `.camera` takes never record the screen: the camera movie —
/// background and retouch already baked in — is the picture itself.
public enum RecordingCaptureMode: String, Codable, CaseIterable, Sendable {
    case screen
    case camera

    public var displayName: String {
        switch self {
        case .screen:
            tr("录屏", "Screen")
        case .camera:
            tr("摄像头", "Camera")
        }
    }
}

public struct RecordingProject: Codable, Identifiable, Equatable, Sendable {
    public let id: UUID
    public var createdAt: Date
    /// The movie the edit timeline cuts and the export builds on. For `.camera`
    /// projects there is no screen, so this is the camera movie itself and
    /// `cameraRecordingURL` stays nil — the export then treats the talking head as the
    /// whole picture instead of a bubble on top of something.
    public var screenRecordingURL: URL
    public var cameraRecordingURL: URL?
    public var microphoneRecordingURL: URL?
    public var cameraRecordingOffset: TimeInterval
    /// Source time at picture time zero. A negative value means the microphone started later.
    public var microphoneRecordingOffset: TimeInterval
    public var sourceDuration: TimeInterval
    public var preferences: RecordingPreferences
    public var events: [EffectEvent]
    public var timeline: EditTimeline
    public var captureMode: RecordingCaptureMode

    private enum CodingKeys: String, CodingKey {
        case id
        case createdAt
        case screenRecordingURL
        case cameraRecordingURL
        case microphoneRecordingURL
        case cameraRecordingOffset
        case microphoneRecordingOffset
        case sourceDuration
        case preferences
        case events
        case timeline
        case captureMode
    }

    public var duration: TimeInterval {
        timeline.totalExportDuration
    }

    public var needsRenderedPreview: Bool {
        if cameraRecordingURL != nil || microphoneRecordingURL != nil {
            return true
        }

        for event in events {
            switch event {
            case .annotation:
                return true
            case .annotationClear:
                break
            case .zoom(let zoom) where zoom.magnification > 1.001:
                return true
            case .cameraLayout(let layout) where cameraRecordingURL != nil && layout.isVisible:
                return true
            default:
                break
            }
        }

        guard timeline.segments.count == 1, let onlySegment = timeline.segments.first else {
            return true
        }
        return onlySegment.sourceStart > 0.001 || abs(onlySegment.sourceEnd - sourceDuration) > 0.001
    }

    public init(
        id: UUID = UUID(),
        createdAt: Date = Date(),
        screenRecordingURL: URL,
        cameraRecordingURL: URL?,
        microphoneRecordingURL: URL? = nil,
        cameraRecordingOffset: TimeInterval = 0,
        microphoneRecordingOffset: TimeInterval = 0,
        sourceDuration: TimeInterval? = nil,
        preferences: RecordingPreferences = .defaults,
        events: [EffectEvent],
        timeline: EditTimeline,
        captureMode: RecordingCaptureMode = .screen
    ) {
        self.id = id
        self.createdAt = createdAt
        self.screenRecordingURL = screenRecordingURL
        self.cameraRecordingURL = cameraRecordingURL
        self.microphoneRecordingURL = microphoneRecordingURL
        self.cameraRecordingOffset = max(0, cameraRecordingOffset)
        self.microphoneRecordingOffset = microphoneRecordingOffset.isFinite ? microphoneRecordingOffset : 0
        self.sourceDuration = max(0, sourceDuration ?? timeline.sourceDurationEstimate)
        self.preferences = preferences
        self.events = events.sorted { $0.time < $1.time }
        self.timeline = timeline
        self.captureMode = captureMode
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        createdAt = try container.decodeIfPresent(Date.self, forKey: .createdAt) ?? Date()
        screenRecordingURL = try container.decode(URL.self, forKey: .screenRecordingURL)
        cameraRecordingURL = try container.decodeIfPresent(URL.self, forKey: .cameraRecordingURL)
        microphoneRecordingURL = try container.decodeIfPresent(URL.self, forKey: .microphoneRecordingURL)
        cameraRecordingOffset = max(0, try container.decodeIfPresent(TimeInterval.self, forKey: .cameraRecordingOffset) ?? 0)
        microphoneRecordingOffset = try container.decodeIfPresent(TimeInterval.self, forKey: .microphoneRecordingOffset) ?? 0
        preferences = (try? container.decodeIfPresent(RecordingPreferences.self, forKey: .preferences)) ?? .defaults
        events = (try container.decodeIfPresent([EffectEvent].self, forKey: .events) ?? []).sorted { $0.time < $1.time }
        timeline = try container.decodeIfPresent(EditTimeline.self, forKey: .timeline) ?? .fullLength(duration: 0)
        sourceDuration = max(0, try container.decodeIfPresent(TimeInterval.self, forKey: .sourceDuration) ?? timeline.sourceDurationEstimate)
        // Every project saved before camera-only takes existed was a screen recording.
        captureMode = (try? container.decodeIfPresent(RecordingCaptureMode.self, forKey: .captureMode)) ?? .screen
    }

    public mutating func appendEvent(_ event: EffectEvent) {
        events.append(event)
        events.sort { $0.time < $1.time }
    }
}

public extension RecordingProject {
    func exportedCameraLayoutStates() -> [CameraLayoutEvent] {
        let sourceLayoutEvents = events.compactMap { event -> CameraLayoutEvent? in
            if case .cameraLayout(let layout) = event {
                return layout
            }
            return nil
        }.sorted { $0.time < $1.time }

        var exported: [CameraLayoutEvent] = []
        var exportCursor: TimeInterval = 0

        for segment in timeline.segments {
            let stateAtStart = latestCameraLayoutState(at: segment.sourceStart, in: sourceLayoutEvents)
            exported.append(
                CameraLayoutEvent(
                    time: exportCursor,
                    frame: stateAtStart.frame,
                    shape: stateAtStart.shape,
                    isVisible: stateAtStart.isVisible
                )
            )

            for event in sourceLayoutEvents where event.time > segment.sourceStart && event.time < segment.sourceEnd {
                exported.append(
                    CameraLayoutEvent(
                        time: exportCursor + event.time - segment.sourceStart,
                        frame: event.frame,
                        shape: event.shape,
                        isVisible: event.isVisible
                    )
                )
            }

            exportCursor += segment.duration
        }

        return coalescedCameraLayoutStates(exported)
    }

    func exportedZoomStates() -> [ZoomEvent] {
        let sourceZoomEvents = events.compactMap { event -> ZoomEvent? in
            if case .zoom(let zoom) = event {
                return zoom
            }
            return nil
        }.sorted { $0.time < $1.time }

        var exported: [ZoomEvent] = []
        var exportCursor: TimeInterval = 0

        for segment in timeline.segments {
            let stateAtStart = latestZoomState(at: segment.sourceStart, in: sourceZoomEvents)
            exported.append(
                ZoomEvent(
                    time: exportCursor,
                    magnification: stateAtStart.magnification,
                    focus: stateAtStart.focus
                )
            )

            for event in sourceZoomEvents where event.time > segment.sourceStart && event.time < segment.sourceEnd {
                exported.append(
                    ZoomEvent(
                        time: exportCursor + event.time - segment.sourceStart,
                        magnification: event.magnification,
                        focus: event.focus
                    )
                )
            }

            exportCursor += segment.duration
        }

        return coalescedZoomStates(exported)
    }

    func exportedAnnotationEvents() -> [EffectEvent] {
        let sourceAnnotationEvents = annotationTimelineEvents()
        var exported: [EffectEvent] = []
        var exportCursor: TimeInterval = 0
        var activeAnnotations: [AnnotationEvent] = []
        var previousSourceEnd: TimeInterval?

        for segment in timeline.segments {
            if let previousSourceEnd, segment.sourceStart > previousSourceEnd {
                applyRemovedRangeAnnotationClears(
                    sourceAnnotationEvents,
                    from: previousSourceEnd,
                    to: segment.sourceStart,
                    exportTime: exportCursor,
                    activeAnnotations: &activeAnnotations,
                    exported: &exported
                )
            }
            applySegmentBoundaryAnnotationClears(
                sourceAnnotationEvents,
                at: segment.sourceStart,
                exportTime: exportCursor,
                activeAnnotations: &activeAnnotations,
                exported: &exported
            )

            for annotation in activeAnnotations.sorted(by: { $0.time < $1.time }) {
                exported.append(
                    .annotation(
                        remappedAnnotation(
                            annotation,
                            time: exportCursor,
                            sourceStart: segment.sourceStart,
                            exportCursor: exportCursor,
                            forcePointTimeToEventTime: true
                        )
                    )
                )
            }

            for event in sourceAnnotationEvents where event.time >= segment.sourceStart && event.time < segment.sourceEnd {
                switch event {
                case .annotation(let annotation):
                    let exportTime = exportCursor + annotation.time - segment.sourceStart
                    let remapped = remappedAnnotation(
                        annotation,
                        time: exportTime,
                        sourceStart: segment.sourceStart,
                        exportCursor: exportCursor,
                        forcePointTimeToEventTime: false
                    )
                    exported.append(
                        .annotation(
                            remapped
                        )
                    )
                    activeAnnotations.removeAll { $0.id == remapped.id }
                    activeAnnotations.append(remapped)
                case .annotationClear:
                    guard abs(event.time - segment.sourceStart) >= 0.001 else { break }
                    exported.append(
                        .annotationClear(
                            AnnotationClearEvent(time: exportCursor + event.time - segment.sourceStart)
                        )
                    )
                    activeAnnotations.removeAll()
                default:
                    break
                }
            }

            exportCursor += segment.duration
            previousSourceEnd = segment.sourceEnd
        }

        return exported.sorted { $0.time < $1.time }
    }

    private func applySegmentBoundaryAnnotationClears(
        _ sourceAnnotationEvents: [EffectEvent],
        at sourceTime: TimeInterval,
        exportTime: TimeInterval,
        activeAnnotations: inout [AnnotationEvent],
        exported: inout [EffectEvent]
    ) {
        guard sourceAnnotationEvents.contains(where: { event in
            guard case .annotationClear = event else { return false }
            return abs(event.time - sourceTime) < 0.001
        }) else {
            return
        }

        if !activeAnnotations.isEmpty {
            exported.append(.annotationClear(AnnotationClearEvent(time: exportTime)))
        }
        activeAnnotations.removeAll()
    }

    private func applyRemovedRangeAnnotationClears(
        _ sourceAnnotationEvents: [EffectEvent],
        from sourceStart: TimeInterval,
        to sourceEnd: TimeInterval,
        exportTime: TimeInterval,
        activeAnnotations: inout [AnnotationEvent],
        exported: inout [EffectEvent]
    ) {
        var didEmitClear = false
        for event in sourceAnnotationEvents where event.time >= sourceStart && event.time < sourceEnd {
            guard case .annotationClear = event else { continue }
            if !activeAnnotations.isEmpty, !didEmitClear {
                exported.append(.annotationClear(AnnotationClearEvent(time: exportTime)))
                didEmitClear = true
            }
            activeAnnotations.removeAll()
        }
    }

    private func latestCameraLayoutState(at sourceTime: TimeInterval, in events: [CameraLayoutEvent]) -> CameraLayoutEvent {
        events.last { $0.time <= sourceTime } ?? CameraLayoutEvent(
            time: sourceTime,
            frame: .defaultCameraFrame,
            shape: .circle,
            isVisible: cameraRecordingURL != nil
        )
    }

    private func coalescedCameraLayoutStates(_ states: [CameraLayoutEvent]) -> [CameraLayoutEvent] {
        var result: [CameraLayoutEvent] = []
        for state in states.sorted(by: { $0.time < $1.time }) {
            if let last = result.last, abs(last.time - state.time) < 0.001 {
                result[result.count - 1] = state
            } else if let last = result.last,
                      last.frame == state.frame,
                      last.shape == state.shape,
                      last.isVisible == state.isVisible {
                continue
            } else {
                result.append(state)
            }
        }
        return result
    }

    private func latestZoomState(at sourceTime: TimeInterval, in events: [ZoomEvent]) -> ZoomEvent {
        events.last { $0.time <= sourceTime } ?? ZoomEvent(
            time: sourceTime,
            magnification: 1,
            focus: NormalizedPoint(x: 0.5, y: 0.5)
        )
    }

    private func annotationTimelineEvents() -> [EffectEvent] {
        events.compactMap { event -> EffectEvent? in
            switch event {
            case .annotation, .annotationClear:
                event
            default:
                nil
            }
        }
        .sorted { $0.time < $1.time }
    }

    private func remappedAnnotation(
        _ annotation: AnnotationEvent,
        time: TimeInterval,
        sourceStart: TimeInterval,
        exportCursor: TimeInterval,
        forcePointTimeToEventTime: Bool
    ) -> AnnotationEvent {
        let delta = exportCursor - sourceStart
        let points = annotation.points.map { point in
            StrokePoint(
                time: forcePointTimeToEventTime ? time : max(time, point.time + delta),
                point: point.point
            )
        }
        return AnnotationEvent(
            id: annotation.id,
            time: time,
            tool: annotation.tool,
            points: points,
            colorHex: annotation.colorHex,
            lineWidth: annotation.lineWidth
        )
    }

    private func coalescedZoomStates(_ states: [ZoomEvent]) -> [ZoomEvent] {
        var result: [ZoomEvent] = []
        for state in states.sorted(by: { $0.time < $1.time }) {
            if let last = result.last, abs(last.time - state.time) < 0.001 {
                result[result.count - 1] = state
            } else if let last = result.last,
                      abs(last.magnification - state.magnification) < 0.001,
                      last.focus == state.focus {
                continue
            } else {
                result.append(state)
            }
        }
        return result
    }
}
