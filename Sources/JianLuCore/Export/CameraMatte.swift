import CoreGraphics
import CoreImage
import Foundation

/// Turns Vision's coarse person mask into a matte that holds up at full resolution,
/// and puts the presenter onto a new background without the cut-out look.
///
/// Every step is a pure `CIImage → CIImage` function so the checks can drive it with
/// synthetic masks — Vision will not find a person in a test pattern. The stateful
/// parts (running Vision, remembering the previous frame's mask) live in
/// `CameraFrameProcessor`.
///
/// Masks are grey images whose values are coverage, not colour. Create them with
/// `[.colorSpace: NSNull()]`, otherwise Core Image linearises a 0.5 edge into 0.21 and
/// every threshold below moves.
public enum CameraMatte {
    /// The matte ramp. Vision's mask is soft and a little too generous: its low band is
    /// a rim of the *old* room hugging the shoulders and hair, which is exactly the
    /// outline that makes a virtual background read as a sticker. Coverage below
    /// `chokeLow` becomes background, above `chokeHigh` becomes person.
    public static let chokeLow = 0.30
    public static let chokeHigh = 0.80

    /// `CIEdgePreserveUpsampleFilter` tuning. The spatial sigma is in small-image pixels
    /// (the mask is brought to a quarter of the frame first); the luma sigma decides how
    /// big a brightness step has to be before the matte refuses to cross it.
    static let upsampleSpatialSigma = 3.0
    static let upsampleLumaSigma = 0.12

    /// How far the background's light spills over the presenter's edge, and how hard.
    /// Real footage always has some: the rim of hair and shoulders picks up the colour
    /// of whatever is behind it. A matte without it is the other half of the cut-out
    /// look.
    static let lightWrapSpreadFraction = 0.012
    static let lightWrapSourceBlurFraction = 0.03

    /// How deep into the presenter the camera's own edge pixels are distrusted, and how
    /// wide a neighbourhood of trusted pixels stands in for them (fractions of height).
    /// About 4px at 1080p: the depth of a typical backlight glow, measured on a portrait
    /// against a bright window.
    static let defringeDepthFraction = 0.004
    static let defringeSourceFraction = 0.008

    // MARK: - Matte

    /// Upsamples a low-resolution coverage mask to `guide`'s extent so its edges land on
    /// the frame's real edges (hair, shoulders), then chokes off the old-room rim and
    /// feathers by a resolution-scaled amount.
    ///
    /// The previous approach — an affine stretch of Vision's mask plus a fixed 2px blur —
    /// produced an edge as wide as one mask pixel is tall on screen (8–10px at 1080p),
    /// blocky on diagonals, and faded to transparent along the frame border so shoulders
    /// touching the bottom edge showed a line of the old room.
    public static func refinedMask(_ lowResMask: CIImage, guide: CIImage) -> CIImage {
        let extent = guide.extent
        let maskExtent = lowResMask.extent
        guard extent.width >= 4, extent.height >= 4, maskExtent.width >= 1, maskExtent.height >= 1 else {
            return lowResMask
        }

        // Vision's output does not share the frame's aspect ratio, and the edge-aware
        // upsampler behaves best with a moderate, uniform factor, so bring the mask onto
        // a quarter-size canvas with the frame's own proportions first. Clamp before
        // resampling: sampling past the edge mixes in transparency and fades the matte
        // along the frame border.
        let workingSize = CGSize(
            width: max(1, (extent.width / 4).rounded()),
            height: max(1, (extent.height / 4).rounded())
        )
        let working = lowResMask
            .clampedToExtent()
            .transformed(by: CGAffineTransform(translationX: -maskExtent.minX, y: -maskExtent.minY))
            .transformed(by: CGAffineTransform(
                scaleX: workingSize.width / maskExtent.width,
                y: workingSize.height / maskExtent.height
            ))
            .cropped(to: CGRect(origin: .zero, size: workingSize))

        let guideAtOrigin = guide.transformed(by: CGAffineTransform(translationX: -extent.minX, y: -extent.minY))
        let upsampled = guideAtOrigin.applyingFilter(
            "CIEdgePreserveUpsampleFilter",
            parameters: [
                "inputSmallImage": working,
                "inputSpatialSigma": upsampleSpatialSigma,
                "inputLumaSigma": upsampleLumaSigma
            ]
        )

        let choked = ramped(upsampled, from: chokeLow, to: chokeHigh)
        let feathered = softened(
            choked.cropped(to: CGRect(origin: .zero, size: extent.size)),
            radius: max(0.4, extent.height * 0.0011)
        )
        return feathered
            .transformed(by: CGAffineTransform(translationX: extent.minX, y: extent.minY))
            .cropped(to: extent)
    }

    /// Blends this frame's mask with the previous one. Vision's per-frame masks shimmer
    /// along the edges; a light history takes that out without visibly dragging behind
    /// a moving head. The caller renders the result into its own buffer before keeping
    /// it, so neither Vision's reused buffer nor an ever-growing recipe is retained.
    public static func temporallySmoothed(_ current: CIImage, previous: CIImage?, previousWeight: Double) -> CIImage {
        guard let previous, previous.extent == current.extent, previousWeight > 0 else { return current }
        return current
            .applyingFilter(
                "CIDissolveTransition",
                parameters: [
                    kCIInputTargetImageKey: previous,
                    kCIInputTimeKey: min(max(previousWeight, 0), 1)
                ]
            )
            .cropped(to: current.extent)
    }

    // MARK: - Backgrounds

    /// The room behind the presenter, blurred without smearing the presenter into it.
    ///
    /// Blurring the whole frame (the old approach) spreads the person's own colours
    /// outward, so a bright face got a glowing halo and a dark jumper a grey shadow in
    /// the "blurred" room right next to them. This is a normalised convolution: blur the
    /// room with the person cut out (premultiplied by room coverage), then divide the
    /// coverage back out, so every blurred pixel is an average of *room* pixels only.
    public static func haloFreeBlur(_ image: CIImage, personMask: CIImage, radius: Double) -> CIImage {
        let extent = image.extent
        guard radius > 0.5 else { return image }

        // A floor on the coverage keeps the division finite deep inside the person,
        // where no room pixel is within reach. Those pixels sit under a fully opaque
        // matte, so what they average to never shows.
        let roomCoverage = scaled(inverted(personMask), by: 0.998, adding: 0.002)
        let clear = CIImage(color: .clear).cropped(to: extent)
        let roomOnly = image.applyingFilter(
            "CIBlendWithMask",
            parameters: [
                kCIInputBackgroundImageKey: clear,
                kCIInputMaskImageKey: roomCoverage
            ]
        )
        // Unpremultiply only after coming back to full size: at the coverage floor the
        // divided colour is enormous, and interpolating *that* would spray it over the
        // neighbourhood. Premultiplied values interpolate correctly.
        let scale = blurWorkingScale(for: radius, extent: extent)
        let blurred = scale < 1
            ? upscaled(softened(downscaled(roomOnly, by: scale), radius: radius * scale), to: extent, from: scale)
            : softened(roomOnly, radius: radius)
        return blurred
            .unpremultiplyingAlpha()
            .settingAlphaOne(in: extent)
            .cropped(to: extent)
    }

    /// A Gaussian blur that keeps the frame edges bright. Without the clamp the blur
    /// pulls transparent pixels in from outside the extent and every blurred background
    /// got a dark vignette along the frame border.
    public static func softened(_ image: CIImage, radius: Double) -> CIImage {
        guard radius > 0.01 else { return image }
        return image
            .clampedToExtent()
            .applyingGaussianBlur(sigma: radius)
            .cropped(to: image.extent)
    }

    /// The radius a wide blur is reduced to before it runs; see `coarselySoftened`.
    static let workingBlurRadius = 8.0

    /// How far an image is shrunk before a blur of `radius` runs on it. 1 means "no
    /// point", which is the case for the small radii (a matte feather, a fringe band)
    /// where the shrink itself would cost more than it saves.
    static func blurWorkingScale(for radius: Double, extent: CGRect) -> Double {
        guard radius > workingBlurRadius * 1.2, extent.width >= 32, extent.height >= 32 else { return 1 }
        return min(1, max(0.2, workingBlurRadius / radius))
    }

    /// A wide blur, computed on a smaller copy.
    ///
    /// A blur that reaches tens of pixels is low-frequency by definition: shrinking the
    /// image, blurring by the same *relative* amount and scaling back is visually the
    /// same picture for a fraction of the work — and these blurs (the light wrap, the
    /// blurred room) are the expensive part of putting someone on a new background.
    static func coarselySoftened(_ image: CIImage, radius: Double) -> CIImage {
        let extent = image.extent
        let scale = blurWorkingScale(for: radius, extent: extent)
        guard scale < 1 else { return softened(image, radius: radius) }
        let small = downscaled(image, by: scale)
        return upscaled(softened(small, radius: radius * scale), to: extent, from: scale)
    }

    static func downscaled(_ image: CIImage, by scale: Double) -> CIImage {
        let extent = image.extent
        return image
            .clampedToExtent()
            .transformed(by: CGAffineTransform(translationX: -extent.minX, y: -extent.minY))
            .transformed(by: CGAffineTransform(scaleX: scale, y: scale))
            .cropped(to: CGRect(
                x: 0,
                y: 0,
                width: max(1, (extent.width * scale).rounded(.up)),
                height: max(1, (extent.height * scale).rounded(.up))
            ))
    }

    static func upscaled(_ image: CIImage, to extent: CGRect, from scale: Double) -> CIImage {
        image
            .clampedToExtent()
            .transformed(by: CGAffineTransform(scaleX: 1 / scale, y: 1 / scale))
            .transformed(by: CGAffineTransform(translationX: extent.minX, y: extent.minY))
            .cropped(to: extent)
    }

    // MARK: - Compositing

    /// Places `person` over `background` through `mask`, integrating the two the way a
    /// real camera would have: the background's light wraps a little way round the
    /// presenter's rim, and the presenter's colour balance drifts gently toward the
    /// background's so a warm room does not surround a cold face.
    public static func composite(
        person: CIImage,
        background: CIImage,
        mask: CIImage,
        defringe: Bool = false,
        lightWrap: Double = 0,
        ambient: CIColor? = nil,
        ambientStrength: Double = 0
    ) -> CIImage {
        let extent = person.extent
        var subject = person

        if defringe {
            subject = defringed(subject, mask: mask)
        }

        if let ambient, ambientStrength > 0 {
            subject = ambientTinted(subject, toward: ambient, strength: ambientStrength)
        }

        if lightWrap > 0 {
            // Where the room is close by (a blurred inverse matte) *and* the pixel is
            // still person, mix in a wide blur of the new background.
            let spread = coarselySoftened(inverted(mask), radius: max(1, extent.height * lightWrapSpreadFraction))
            let rim = scaled(multiplied(spread, mask), by: lightWrap)
            let glow = coarselySoftened(background, radius: max(2, extent.height * lightWrapSourceBlurFraction))
            subject = glow.applyingFilter(
                "CIBlendWithMask",
                parameters: [
                    kCIInputBackgroundImageKey: subject,
                    kCIInputMaskImageKey: rim
                ]
            )
        }

        return subject
            .applyingFilter(
                "CIBlendWithMask",
                parameters: [
                    kCIInputBackgroundImageKey: background,
                    kCIInputMaskImageKey: mask
                ]
            )
            .cropped(to: extent)
    }

    /// Replaces the presenter's outermost band with colour from just inside it.
    ///
    /// The camera's edge pixels are part presenter, part *old room*: against a bright
    /// window they carry a white glow, against a dark wall a dark rim. A matte, however
    /// accurate, keeps that band, and on a new background it reads as a cut-out
    /// outline. This pulls the band toward the presenter's own nearby colour — a
    /// normalised blur of the presenter with the band itself left out — which is what
    /// compositors call colour decontamination. Only for a *new* background: in front of
    /// the presenter's own (blurred) room the band's colour is correct.
    public static func defringed(_ person: CIImage, mask: CIImage, strength: Double = 0.85) -> CIImage {
        let extent = person.extent
        let depth = max(2, extent.height * defringeDepthFraction)
        // Coverage of pixels safely inside the presenter: the matte eroded by `depth`.
        // Blurred by σ, a straight edge only reaches 97% coverage 1.9σ inside it, so
        // thresholding there puts the interior's edge `depth` in, and the band tapers
        // back to untouched over a couple more σ — no hard inner seam. (A plain
        // threshold at 80% only distrusted a fraction of `depth`, and a glow deeper than
        // that stayed in the "trusted" pixels.)
        let interior = ramped(softened(mask, radius: depth / 1.9), from: 0.97, to: 1.0)
        let trusted = haloFreeBlur(
            person,
            personMask: inverted(interior),
            radius: max(3, extent.height * defringeSourceFraction)
        )
        // Still presenter, but not interior: the band to replace.
        let band = scaled(multiplied(mask, inverted(interior)), by: strength)
        return trusted
            .applyingFilter(
                "CIBlendWithMask",
                parameters: [
                    kCIInputBackgroundImageKey: person,
                    kCIInputMaskImageKey: band
                ]
            )
            .cropped(to: extent)
    }

    /// Nudges `image`'s white balance toward `color` (a linear average of the new
    /// background) without changing its brightness much: each channel is scaled by how
    /// far that channel of the background sits from the background's luminance.
    public static func ambientTinted(_ image: CIImage, toward color: CIColor, strength: Double) -> CIImage {
        let red = Double(color.red)
        let green = Double(color.green)
        let blue = Double(color.blue)
        let luminance = max(0.02, 0.2126 * red + 0.7152 * green + 0.0722 * blue)
        func gain(_ channel: Double) -> CGFloat {
            let ratio = min(1.6, max(0.6, channel / luminance))
            return CGFloat(1 + strength * (ratio - 1))
        }
        return image.applyingFilter(
            "CIColorMatrix",
            parameters: [
                "inputRVector": CIVector(x: gain(red), y: 0, z: 0, w: 0),
                "inputGVector": CIVector(x: 0, y: gain(green), z: 0, w: 0),
                "inputBVector": CIVector(x: 0, y: 0, z: gain(blue), w: 0),
                "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 1),
                "inputBiasVector": CIVector(x: 0, y: 0, z: 0, w: 0)
            ]
        )
    }

    /// The linear average colour of `image`, read back once per static background.
    public static func averageColor(of image: CIImage, context: CIContext) -> CIColor? {
        guard !image.extent.isInfinite, image.extent.width >= 1, image.extent.height >= 1 else { return nil }
        let average = image.applyingFilter(
            "CIAreaAverage",
            parameters: [kCIInputExtentKey: CIVector(cgRect: image.extent)]
        )
        var pixel = [Float](repeating: 0, count: 4)
        context.render(
            average,
            toBitmap: &pixel,
            rowBytes: MemoryLayout<Float>.size * 4,
            bounds: CGRect(origin: average.extent.origin, size: CGSize(width: 1, height: 1)),
            format: .RGBAf,
            colorSpace: nil
        )
        guard pixel.allSatisfy(\.isFinite) else { return nil }
        return CIColor(red: CGFloat(pixel[0]), green: CGFloat(pixel[1]), blue: CGFloat(pixel[2]))
    }

    // MARK: - Mask arithmetic

    /// `1 − mask`, per channel.
    static func inverted(_ mask: CIImage) -> CIImage {
        scaled(mask, by: -1, adding: 1)
    }

    /// `mask × factor + offset` on the colour channels; alpha untouched.
    static func scaled(_ mask: CIImage, by factor: Double, adding offset: Double = 0) -> CIImage {
        let factor = CGFloat(factor)
        let offset = CGFloat(offset)
        return mask.applyingFilter(
            "CIColorMatrix",
            parameters: [
                "inputRVector": CIVector(x: factor, y: 0, z: 0, w: 0),
                "inputGVector": CIVector(x: 0, y: factor, z: 0, w: 0),
                "inputBVector": CIVector(x: 0, y: 0, z: factor, w: 0),
                "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 1),
                "inputBiasVector": CIVector(x: offset, y: offset, z: offset, w: 0)
            ]
        )
    }

    /// A linear ramp: `low` and below → 0, `high` and above → 1.
    static func ramped(_ mask: CIImage, from low: Double, to high: Double) -> CIImage {
        let width = max(0.0001, high - low)
        return clamped(scaled(mask, by: 1 / width, adding: -low / width))
    }

    static func clamped(_ image: CIImage) -> CIImage {
        image.applyingFilter(
            "CIColorClamp",
            parameters: [
                "inputMinComponents": CIVector(x: 0, y: 0, z: 0, w: 0),
                "inputMaxComponents": CIVector(x: 1, y: 1, z: 1, w: 1)
            ]
        )
    }

    /// Per-channel product of two opaque images.
    static func multiplied(_ lhs: CIImage, _ rhs: CIImage) -> CIImage {
        lhs.applyingFilter("CIMultiplyCompositing", parameters: [kCIInputBackgroundImageKey: rhs])
    }
}
