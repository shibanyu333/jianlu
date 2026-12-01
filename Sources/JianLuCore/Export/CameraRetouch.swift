import CoreGraphics
import CoreImage
import Foundation

/// 美颜 — skin smoothing, whitening and face slimming as pure image functions.
///
/// Stateless on purpose: `CameraFrameProcessor` owns face tracking and hands the boxes
/// in, which is also what lets the checks measure every effect on synthetic frames
/// with a known face box instead of hoping Vision finds a face in a test pattern.
///
/// Face boxes are in the image's own pixel space (Core Image, origin bottom-left).
public enum CameraRetouch {
    /// Share of the whitening lift that applies everywhere rather than only on skin. A
    /// bright face on a neck and room that stayed dim reads as a filter; a little
    /// global lift keeps the frame coherent while the skin gets the real brightening.
    static let whiteningGlobalShare = 0.3
    /// How much smoothing reaches skin-coloured pixels *outside* the face region
    /// (hands, arms — and wooden shelves, which share skin's chroma).
    static let facePriorFloor = 0.25

    /// Slimming geometry, as fractions of the face box. A bump sits just outside each
    /// side of the jaw, sized so the jaw outline falls at about half its radius (where a
    /// bump displaces most) and the mouth corners fall just beyond it (where it
    /// displaces nothing).
    static let slimmingOutsetFraction = 0.12
    static let slimmingJawHeightFraction = 0.24
    static let slimmingRadiusFraction = 0.42
    static let slimmingMaxBump = 0.45

    public static func retouched(_ image: CIImage, beauty: CameraBeautySettings, faces: [CGRect]) -> CIImage {
        guard beauty.isEnabled else { return image }
        var result = image
        if beauty.smoothing > 0.001 || beauty.whitening > 0.001 {
            let skin = skinMask(for: image, faces: faces)
            if beauty.smoothing > 0.001 {
                result = smoothedSkin(result, amount: beauty.smoothing, skinMask: skin, faces: faces)
            }
            if beauty.whitening > 0.001 {
                result = whitened(result, amount: beauty.whitening, skinMask: skin)
            }
        }
        // Warp last: the skin mask was measured on the unwarped frame.
        if beauty.faceSlimming > 0.001 {
            result = slimmedFace(result, amount: beauty.faceSlimming, faces: faces)
        }
        return result.cropped(to: image.extent)
    }

    // MARK: - Skin mask

    /// A soft 0…1 map of where the frame looks like skin, weighted toward the faces.
    ///
    /// Skin sits in a narrow band of chroma (YCbCr Cb/Cr) whatever its brightness, so the
    /// test is a soft box on Cb and Cr in sRGB gamma plus a floor on luma that keeps
    /// dark hair and deep shadows out. Built from colour-matrix/clamp/multiply filters
    /// because custom kernels are off the table, and evaluated at quarter resolution —
    /// the result is blurred anyway.
    public static func skinMask(for image: CIImage, faces: [CGRect]) -> CIImage {
        let extent = image.extent
        guard extent.width >= 4, extent.height >= 4 else {
            return CIImage(color: .white).cropped(to: extent)
        }
        let scale = min(1, max(0.05, 0.25))
        let small = image
            .clampedToExtent()
            .transformed(by: CGAffineTransform(translationX: -extent.minX, y: -extent.minY))
            .transformed(by: CGAffineTransform(scaleX: scale, y: scale))
            .cropped(to: CGRect(x: 0, y: 0, width: extent.width * scale, height: extent.height * scale))
        let gamma = small.applyingFilter("CILinearToSRGBToneCurve")

        let crRising = SkinRamp.rising(.chromaRed, from: 0.505, to: 0.545)
        let crFalling = SkinRamp.falling(.chromaRed, fullBelow: 0.66, zeroAt: 0.70)
        let cbRising = SkinRamp.rising(.chromaBlue, from: 0.29, to: 0.33)
        let cbFalling = SkinRamp.falling(.chromaBlue, fullBelow: 0.48, zeroAt: 0.52)
        let lumaRising = SkinRamp.rising(.luma, from: 0.20, to: 0.32)

        // Five soft tests, two images: R/G/B of `first` and R/G of `second`.
        let first = CameraMatte.clamped(colorMatrix(gamma, red: crRising, green: crFalling, blue: cbRising))
        let second = CameraMatte.clamped(colorMatrix(gamma, red: cbFalling, green: lumaRising, blue: .one))
        // Fold the five factors into the red channel by multiplying shifted copies.
        let pairs = CameraMatte.multiplied(first, second)          // R = crR·cbF, G = crF·Y, B = cbR
        let shiftedOnce = channelShuffle(pairs, red: 1, green: 2)  // R = G, G = B
        let triples = CameraMatte.multiplied(pairs, shiftedOnce)   // R = crR·cbF·crF·Y, G = crF·Y·cbR
        let shiftedTwice = channelShuffle(pairs, red: 2, green: nil)
        let product = CameraMatte.multiplied(triples, shiftedTwice) // R = all five
        let grey = channelShuffle(product, red: 0, green: 0, blue: 0)

        var mask = CameraMatte.softened(grey, radius: max(0.8, small.extent.height * 0.006))
            .transformed(by: CGAffineTransform(scaleX: 1 / scale, y: 1 / scale))
            .transformed(by: CGAffineTransform(translationX: extent.minX, y: extent.minY))
            .cropped(to: extent)
        if let prior = facePrior(faces, extent: extent) {
            mask = CameraMatte.multiplied(mask, prior)
        }
        return mask.cropped(to: extent)
    }

    /// Soft ellipses over each face and neck, lifted to `facePriorFloor` elsewhere.
    static func facePrior(_ faces: [CGRect], extent: CGRect) -> CIImage? {
        var union: CIImage?
        for face in faces where face.width > 1 && face.height > 1 {
            guard let disc = CIFilter(
                name: "CIRadialGradient",
                parameters: [
                    "inputCenter": CIVector(x: 0, y: 0),
                    "inputRadius0": 55,
                    "inputRadius1": 100,
                    "inputColor0": CIColor.white,
                    "inputColor1": CIColor.black
                ]
            )?.outputImage else { continue }
            // Wider than the box (cheeks run past Vision's face box) and reaching down
            // past the chin onto the neck.
            let ellipse = disc
                .transformed(by: CGAffineTransform(scaleX: face.width * 0.8 / 100, y: face.height * 1.25 / 100))
                .transformed(by: CGAffineTransform(translationX: face.midX, y: face.midY - face.height * 0.12))
            union = union.map {
                ellipse.applyingFilter("CIMaximumCompositing", parameters: [kCIInputBackgroundImageKey: $0])
            } ?? ellipse
        }
        guard let union else { return nil }
        return CameraMatte.scaled(union, by: 1 - facePriorFloor, adding: facePriorFloor).cropped(to: extent)
    }

    // MARK: - 磨皮 / smoothing

    /// Flattens skin texture (pores, blemishes, uneven patches) while keeping every real
    /// edge — eyes, brows, lips, the face outline — sharp.
    ///
    /// The old smoothing blended a Gaussian blur of the *whole frame* back over it, which
    /// read as a soft-focus haze and blurred the eyes and hair as much as the skin. Here
    /// the frame is shrunk until skin texture is gone, then brought back up with
    /// `CIEdgePreserveUpsampleFilter` guided by the full-resolution frame (a joint
    /// bilateral upsample), and only skin pixels take the result.
    public static func smoothedSkin(_ image: CIImage, amount: Double, skinMask: CIImage, faces: [CGRect] = []) -> CIImage {
        let extent = image.extent
        let amount = min(max(amount, 0), 1)
        guard amount > 0.001, extent.width >= 8, extent.height >= 8 else { return image }

        // Pores are a fixed fraction of a face, not of the frame, so size the shrink to
        // the face: it spans this many small pixels (fewer = smoother).
        let faceHeight = faces.map(\.height).max() ?? extent.height * 0.35
        let smallPixelsAcrossFace = 46 - 16 * amount
        let scale = min(0.5, max(0.02, smallPixelsAcrossFace / max(1, faceHeight)))

        let atOrigin = image.transformed(by: CGAffineTransform(translationX: -extent.minX, y: -extent.minY))
        let small = atOrigin
            .clampedToExtent()
            .applyingFilter(
                "CILanczosScaleTransform",
                parameters: [kCIInputScaleKey: scale, kCIInputAspectRatioKey: 1]
            )
            .cropped(to: CGRect(x: 0, y: 0, width: extent.width * scale, height: extent.height * scale))
        let smooth = atOrigin
            .applyingFilter(
                "CIEdgePreserveUpsampleFilter",
                parameters: [
                    "inputSmallImage": small,
                    "inputSpatialSigma": 2.0,
                    "inputLumaSigma": 0.08
                ]
            )
            .transformed(by: CGAffineTransform(translationX: extent.minX, y: extent.minY))
            .cropped(to: extent)

        // Never all the way: a trace of real texture is what keeps skin from reading as
        // plastic even at the top of the slider.
        let strength = 0.3 + 0.62 * amount
        return smooth
            .applyingFilter(
                "CIBlendWithMask",
                parameters: [
                    kCIInputBackgroundImageKey: image,
                    kCIInputMaskImageKey: CameraMatte.scaled(skinMask, by: strength)
                ]
            )
            .cropped(to: extent)
    }

    // MARK: - 美白 / whitening

    /// Brightens skin with a curve that lifts mid-tones and highlights (`x + k·x²(1−x)`
    /// in sRGB gamma) while leaving shadows nearly where they were, so faces brighten
    /// without the washed-out look of an exposure push. Most of it lands on skin; a
    /// smaller share applies everywhere so the face does not glow against its own neck.
    public static func whitened(_ image: CIImage, amount: Double, skinMask: CIImage) -> CIImage {
        let extent = image.extent
        let amount = min(max(amount, 0), 1)
        guard amount > 0.001 else { return image }

        let lift = CGFloat(0.95 * amount)
        let curve = CIVector(x: 0, y: 1, z: lift, w: -lift)
        let brightened = image
            .applyingFilter("CILinearToSRGBToneCurve")
            .applyingFilter(
                "CIColorPolynomial",
                parameters: [
                    "inputRedCoefficients": curve,
                    "inputGreenCoefficients": curve,
                    "inputBlueCoefficients": curve,
                    "inputAlphaCoefficients": CIVector(x: 0, y: 1, z: 0, w: 0)
                ]
            )
            .applyingFilter("CISRGBToneCurveToLinear")
            // Brighter skin reads as more saturated; ease the yellow back.
            .applyingFilter(
                "CIColorControls",
                parameters: [
                    kCIInputSaturationKey: 1 - 0.1 * amount,
                    kCIInputBrightnessKey: 0,
                    kCIInputContrastKey: 1
                ]
            )

        let weight = CameraMatte.scaled(skinMask, by: 1 - whiteningGlobalShare, adding: whiteningGlobalShare)
        return brightened
            .applyingFilter(
                "CIBlendWithMask",
                parameters: [
                    kCIInputBackgroundImageKey: image,
                    kCIInputMaskImageKey: weight
                ]
            )
            .cropped(to: extent)
    }

    // MARK: - 瘦脸 / face slimming

    /// Pushes the jaw in with a pair of bump distortions per face.
    ///
    /// A bump pushes everything inside its radius away from its centre, most at half
    /// the radius and not at all at the rim. Centred just *outside* the jaw, that moves
    /// the jaw outline in toward the face while the mouth, beyond the radius, stays put
    /// — a V-shaped lower face rather than a squeezed one. (Pinches centred inside the
    /// cheeks, tried first, pulled the mouth corners out toward them and widened the
    /// smile; the original version sat pinches almost on the face edge, where they
    /// hardly moved the outline at all.) Callers apply the identical warp to the person
    /// matte, so the background behind a slimmed face stays straight.
    public static func slimmedFace(_ image: CIImage, amount: Double, faces: [CGRect]) -> CIImage {
        let extent = image.extent
        let amount = min(max(amount, 0), 1)
        guard amount > 0.001, !faces.isEmpty else { return image }

        var result = image.clampedToExtent()
        for face in faces where face.width > 4 && face.height > 4 {
            let radius = max(8, face.width * slimmingRadiusFraction)
            let centerY = face.minY + face.height * slimmingJawHeightFraction
            for centerX in [face.minX - face.width * slimmingOutsetFraction, face.maxX + face.width * slimmingOutsetFraction] {
                result = result.applyingFilter(
                    "CIBumpDistortion",
                    parameters: [
                        kCIInputCenterKey: CIVector(x: centerX, y: centerY),
                        kCIInputRadiusKey: radius,
                        kCIInputScaleKey: slimmingMaxBump * amount
                    ]
                )
            }
        }
        return result.cropped(to: extent)
    }

    // MARK: - Colour matrix helpers

    /// `(form − low) / width` as a colour-matrix row over gamma-encoded r, g, b.
    struct SkinRamp {
        var red: CGFloat
        var green: CGFloat
        var blue: CGFloat
        var bias: CGFloat

        static let one = SkinRamp(red: 0, green: 0, blue: 0, bias: 1)

        struct Form {
            var red: Double
            var green: Double
            var blue: Double
            var constant: Double

            // BT.601 YCbCr, full range, on values in 0…1.
            static let chromaRed = Form(red: 0.5, green: -0.418688, blue: -0.081312, constant: 0.5)
            static let chromaBlue = Form(red: -0.168736, green: -0.331264, blue: 0.5, constant: 0.5)
            static let luma = Form(red: 0.299, green: 0.587, blue: 0.114, constant: 0)
        }

        /// 0 at `low`, 1 at `high`.
        static func rising(_ form: Form, from low: Double, to high: Double) -> SkinRamp {
            let width = high - low
            return SkinRamp(
                red: CGFloat(form.red / width),
                green: CGFloat(form.green / width),
                blue: CGFloat(form.blue / width),
                bias: CGFloat((form.constant - low) / width)
            )
        }

        /// 1 up to `fullBelow`, 0 from `zeroAt`.
        static func falling(_ form: Form, fullBelow: Double, zeroAt: Double) -> SkinRamp {
            let width = zeroAt - fullBelow
            return SkinRamp(
                red: CGFloat(-form.red / width),
                green: CGFloat(-form.green / width),
                blue: CGFloat(-form.blue / width),
                bias: CGFloat((zeroAt - form.constant) / width)
            )
        }
    }

    private static func colorMatrix(_ image: CIImage, red: SkinRamp, green: SkinRamp, blue: SkinRamp) -> CIImage {
        image.applyingFilter(
            "CIColorMatrix",
            parameters: [
                "inputRVector": CIVector(x: red.red, y: red.green, z: red.blue, w: 0),
                "inputGVector": CIVector(x: green.red, y: green.green, z: green.blue, w: 0),
                "inputBVector": CIVector(x: blue.red, y: blue.green, z: blue.blue, w: 0),
                "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 1),
                "inputBiasVector": CIVector(x: red.bias, y: green.bias, z: blue.bias, w: 0)
            ]
        )
    }

    /// Copies channels around: `red`/`green`/`blue` name the source channel index
    /// (0 = R, 1 = G, 2 = B) for each output channel; `nil` fills it with 1.
    private static func channelShuffle(_ image: CIImage, red: Int?, green: Int?, blue: Int? = nil) -> CIImage {
        func row(_ source: Int?) -> (CIVector, CGFloat) {
            switch source {
            case 0: (CIVector(x: 1, y: 0, z: 0, w: 0), 0)
            case 1: (CIVector(x: 0, y: 1, z: 0, w: 0), 0)
            case 2: (CIVector(x: 0, y: 0, z: 1, w: 0), 0)
            default: (CIVector(x: 0, y: 0, z: 0, w: 0), 1)
            }
        }
        let (redRow, redBias) = row(red)
        let (greenRow, greenBias) = row(green)
        let (blueRow, blueBias) = row(blue)
        return image.applyingFilter(
            "CIColorMatrix",
            parameters: [
                "inputRVector": redRow,
                "inputGVector": greenRow,
                "inputBVector": blueRow,
                "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 1),
                "inputBiasVector": CIVector(x: redBias, y: greenBias, z: blueBias, w: 0)
            ]
        )
    }
}
