import Foundation
import UIKit
import CoreImage
import CoreImage.CIFilterBuiltins
import ImageIO
import Photos
import UniformTypeIdentifiers

final class ImagePipeline {
    static let shared = ImagePipeline()

    let ciContext: CIContext
    private let colorSpace = CGColorSpaceCreateDeviceRGB()

    // Cached procedural XPan 3D LUTs & live Luna AI adaptive cube
    private let cacheLock = NSLock()
    private var proceduralCubeCache: [String: CubePayload] = [:]
    private var lastLunaCube: (mode: Int, cube: CubePayload)?
    private var lastLunaStatsTime: CFAbsoluteTime = 0
    private var lunaAnalyzing = false
    private let lunaStatsQueue = DispatchQueue(label: "com.xpanleica.lunastats", qos: .utility)

    private init() {
        self.ciContext = CIContext(options: [
            .workingColorSpace: CGColorSpaceCreateDeviceRGB(),
            .useSoftwareRenderer: false
        ])
    }

    // MARK: - Live & Full-Res CoreImage Chain

    /// Builds a CoreImage graph for either 60fps viewfinder preview (`isPreview == true`) or full-resolution export.
    func applyGrading(
        to input: CIImage,
        params: RenderParams,
        iso: Float = 100,
        isPreview: Bool = false,
        statsOverride: LunaSceneStats? = nil
    ) -> CIImage {
        // Fast zero-overhead pass-through when Original with no overlays/adjustments
        if params.filterKey == "original" && params.leicaStyle == .off && params.palette.isNeutral && params.adjust.isZero {
            return input
        }

        var ci = input
        let extent = ci.extent

        // Resolve saved user preset if active
        var effectiveKey = params.filterKey
        var effectiveStrength = params.filterStrength
        var effectiveLeicaStyle = params.leicaStyle
        var effectivePalette = params.palette
        var effectiveAdjust = params.adjust

        let rawEntry = LutCatalog.shared.byKey(effectiveKey)
        if let sp = rawEntry.savedPreset {
            effectiveKey = sp.baseFilterKey
            effectiveStrength = sp.filterStrength * params.filterStrength
            if effectiveLeicaStyle == .off {
                effectiveLeicaStyle = LeicaGlobalStyle(rawValue: sp.leicaStyle) ?? .off
            }
            if effectivePalette.isNeutral { effectivePalette = sp.palette }
            if effectiveAdjust.isZero { effectiveAdjust = sp.adjust }
        }

        let entry = LutCatalog.shared.byKey(effectiveKey)
        let scaledStrength = max(0, min(1.8, effectiveStrength * effectivePalette.colorCharacter))

        // 1. Primary Filter (3D LUT, LUNA.4I Neural AI, XPan Procedural, or Leica Preset)
        if scaledStrength > 0.002 {
            if let aiMode = entry.aiMode, aiMode != 0 {
                ci = applyLunaAi(to: ci, mode: aiMode, strength: min(1.5, scaledStrength), iso: iso, isPreview: isPreview, statsOverride: statsOverride)
            } else if let cube = LutCatalog.shared.loadCube(for: entry) {
                ci = applyCube(to: ci, cube: cube, strength: min(1.0, scaledStrength))
            } else if let xpan = entry.xpan {
                let cube = buildXPanCube(key: entry.key, math: xpan)
                ci = applyCube(to: ci, cube: cube, strength: min(1.0, scaledStrength))
            } else if let preset = entry.preset, preset != "original" {
                ci = applyLeicaPreset(to: ci, preset: preset, strength: min(1.0, scaledStrength))
            }
        }

        // 2. Global Leica Style Overlay (Off / Authentic / Vibrant)
        if effectiveLeicaStyle == .authentic {
            ci = applyLeicaPreset(to: ci, preset: "leica_authentic", strength: 0.65)
        } else if effectiveLeicaStyle == .vibrant {
            ci = applyLeicaPreset(to: ci, preset: "leica_vibrant", strength: 0.65)
        }

        // 3. 2D Tone × Color Palette (exact Palette.kt gamma + vibrance)
        if !effectivePalette.isNeutral {
            let toneNorm = effectivePalette.tone / 100.0
            let colorNorm = effectivePalette.color / 100.0
            if abs(toneNorm) > 0.005 {
                let gamma = CIFilter.gammaAdjust()
                gamma.inputImage = ci
                gamma.power = Float(pow(2.0, -0.5 * toneNorm))
                ci = gamma.outputImage ?? ci
            }
            if abs(colorNorm) > 0.005 {
                let vib = CIFilter.vibrance()
                vib.inputImage = ci
                vib.amount = Float(colorNorm * 0.65)
                ci = vib.outputImage ?? ci
            }
        }

        // 4. Manual Color Adjustments (Contrast, Temp, Tint, Saturation)
        if abs(effectiveAdjust.contrast) > 0.5 || abs(effectiveAdjust.saturation) > 0.5 {
            let cc = CIFilter.colorControls()
            cc.inputImage = ci
            cc.contrast = Float(max(0.6, min(1.5, 1.0 + (effectiveAdjust.contrast / 100.0) * 0.35)))
            cc.saturation = Float(max(0.0, min(2.0, 1.0 + (effectiveAdjust.saturation / 100.0) * 0.60)))
            ci = cc.outputImage ?? ci
        }
        if abs(effectiveAdjust.temperature) > 0.5 || abs(effectiveAdjust.tint) > 0.5 {
            let tt = CIFilter.temperatureAndTint()
            tt.inputImage = ci
            tt.neutral = CIVector(x: 6500, y: 0)
            tt.targetNeutral = CIVector(
                x: CGFloat(6500.0 - (effectiveAdjust.temperature / 100.0) * 2000.0),
                y: CGFloat((effectiveAdjust.tint / 100.0) * 80.0)
            )
            ci = tt.outputImage ?? ci
        }

        // 5. FilmFx: Halation, Soft Glow, Optical Vignette, Film Grain
        let effHalo = min(1.0, entry.defaultHalo * min(1.0, scaledStrength) + effectiveAdjust.halationBoost / 100.0)
        let effSoftGlow = min(1.0, entry.defaultSoftGlow * min(1.0, scaledStrength))
        let styleVig: Double = effectiveLeicaStyle == .authentic ? 0.32 : (effectiveLeicaStyle == .vibrant ? 0.10 : 0.0)
        let aiVig: Double = (entry.aiMode == LunaAiEngine.modeCinema) ? 0.24 * min(1.1, scaledStrength) : 0.0
        let effVig = min(0.85, max(max(entry.defaultVignette * min(1.0, scaledStrength), styleVig), aiVig) + effectiveAdjust.vignetteBoost / 100.0)
        let effGrain = min(1.0, entry.defaultGrain * min(1.0, scaledStrength) + effectiveAdjust.grainBoost / 100.0)

        if !isPreview {
            // Full dual-radius colored Halation (FilmFx.kt)
            if effHalo > 0.01 {
                ci = applyHalation(to: ci, strength: effHalo, rgb: entry.haloColor, extent: extent)
            }
            // Soft Glow (Leica Summilux Bloom)
            if effSoftGlow > 0.01 {
                let bloom = CIFilter.bloom()
                bloom.inputImage = ci
                bloom.intensity = Float(effSoftGlow * 0.65)
                bloom.radius = Float(max(extent.width, extent.height) * 0.014)
                ci = (bloom.outputImage ?? ci).cropped(to: extent)
            }
            // Organic Film Grain
            if effGrain > 0.01 {
                ci = applyFilmGrain(to: ci, strength: effGrain, extent: extent)
            }
            // Luminance Sharpen
            let baseSharp = Double(entry.xpan?.sh ?? 0)
            let totalSharp = min(1.0, baseSharp + effectiveAdjust.sharpness / 100.0)
            if totalSharp > 0.01 {
                let sh = CIFilter.sharpenLuminance()
                sh.inputImage = ci
                sh.sharpness = Float(totalSharp * 1.1)
                ci = (sh.outputImage ?? ci).cropped(to: extent)
            }
        }

        // Optical Vignette (runs both live and full-res)
        if effVig > 0.01 {
            let vig = CIFilter.vignette()
            vig.inputImage = ci
            vig.intensity = Float(effVig * 1.85)
            vig.radius = 1.45
            ci = (vig.outputImage ?? ci).cropped(to: extent)
        }

        return ci.cropped(to: extent)
    }

    // MARK: - Full-Resolution Render & Export

    func renderFull(
        image: UIImage,
        params: RenderParams,
        exif: ExifMetadata,
        applyCrop: Bool = true,
        applyFrame: Bool = true,
        lunaEnhanceTier: SceneTier? = nil,
        fastMode: Bool = false
    ) -> UIImage? {
        guard var ci = CIImage(image: image) else { return nil }

        // 1. Optional Aspect Crop
        if applyCrop {
            ci = cropToBody(ci, body: params.body)
        }
        let extent = ci.extent

        // 2. Optional LUNA.4I Computational Finishing
        if let tier = lunaEnhanceTier {
            ci = Luna4IProcessor.shared.enhance(
                ciImage: ci,
                iso: Double(exif.iso ?? 100),
                tier: tier,
                extraSharpen: params.adjust.sharpness / 100.0,
                fastMode: fastMode
            )
        }

        // 3. Analyze scene once if LUNA AI filter active
        let entry = LutCatalog.shared.byKey(params.filterKey)
        var stats: LunaSceneStats? = nil
        if entry.isLunaAi, let cgForStats = ciContext.createCGImage(ci.transformed(by: CGAffineTransform(scaleX: 96 / max(1, extent.width), y: 96 / max(1, extent.height))), from: CGRect(x: 0, y: 0, width: 96, height: 96)) {
            stats = LunaAiEngine.shared.analyze(cgImage: cgForStats, iso: Float(exif.iso ?? 100))
        }

        // 4. Color Grading + FilmFx
        ci = applyGrading(to: ci, params: params, iso: Float(exif.iso ?? 100), isPreview: false, statsOverride: stats)

        guard let cg = ciContext.createCGImage(ci, from: ci.extent) else { return nil }
        var outImage = UIImage(cgImage: cg)

        // 5. Optional LUNA corner watermark
        if params.showLunaBadge {
            outImage = FrameRenderer.shared.drawLunaCornerBadge(on: outImage, text: params.lunaBadgeText)
        }

        // 6. Optional Leica / XPan Frame Watermark
        if applyFrame && params.frameStyle != .none {
            outImage = FrameRenderer.shared.applyFrame(
                to: outImage,
                style: params.frameStyle,
                exif: exif,
                filterName: entry.name,
                customDeviceName: params.customDeviceName,
                customSubtitle: params.customSubtitle,
                masterLensName: params.masterLensName
            )
        }
        return outImage
    }

    func cropToBody(_ ci: CIImage, body: CaptureBody) -> CIImage {
        let r = ci.extent
        let ratio = body.aspectRatio
        // In portrait photos: XPAN 65:24 is always horizontal panoramic; 1:1 is square; others orient naturally
        let target: CGFloat
        if body == .xpan || body == .ratio11 {
            target = ratio
        } else {
            target = r.height > r.width ? (1.0 / ratio) : ratio
        }
        var cw = r.width
        var ch = cw / target
        if ch > r.height {
            ch = r.height
            cw = ch * target
        }
        let cropRect = CGRect(
            x: r.origin.x + (r.width - cw) / 2.0,
            y: r.origin.y + (r.height - ch) / 2.0,
            width: cw.rounded(),
            height: ch.rounded()
        )
        return ci.cropped(to: cropRect).transformed(by: CGAffineTransform(translationX: -cropRect.origin.x, y: -cropRect.origin.y))
    }

    // MARK: - Double Exposure Linear Blend (DoubleExp.kt, GAIN = 1.3)

    func blendDoubleExposure(first: UIImage, second: UIImage) -> UIImage? {
        guard let cg1 = first.cgImage, let cg2 = second.cgImage else { return nil }
        let w = min(cg1.width, cg2.width)
        let h = min(cg1.height, cg2.height)
        let n = w * h
        var b1 = [UInt8](repeating: 0, count: n * 4)
        var b2 = [UInt8](repeating: 0, count: n * 4)
        let cs = CGColorSpaceCreateDeviceRGB()
        let bi = CGImageAlphaInfo.premultipliedLast.rawValue
        guard let c1 = CGContext(data: &b1, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: cs, bitmapInfo: bi),
              let c2 = CGContext(data: &b2, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: cs, bitmapInfo: bi) else { return nil }
        c1.draw(cg1, in: CGRect(x: 0, y: 0, width: w, height: h))
        c2.draw(cg2, in: CGRect(x: 0, y: 0, width: w, height: h))

        let toLin: [Float] = (0..<256).map { pow(Float($0) / 255.0, 2.2) }
        var out = [UInt8](repeating: 255, count: n * 4)
        for i in 0..<n {
            let p = i * 4
            for ch in 0..<3 {
                let lin = (toLin[Int(b1[p + ch])] + toLin[Int(b2[p + ch])]) * 0.5 * 1.3
                let srgb = pow(max(0, min(1, lin)), 1.0 / 2.2)
                out[p + ch] = UInt8(max(0, min(255, Int(srgb * 255.0 + 0.5))))
            }
        }
        guard let provider = CGDataProvider(data: Data(out) as CFData),
              let cg = CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4, space: cs, bitmapInfo: CGBitmapInfo(rawValue: bi), provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent) else { return nil }
        return UIImage(cgImage: cg)
    }

    // MARK: - Multi-Frame HQ / Ultra-Pixel Merge

    func mergeMultiFrame(_ frames: [UIImage], upscaleFactor: CGFloat = 1.0) -> UIImage? {
        guard let first = frames.first else { return nil }
        if frames.count == 1 && upscaleFactor <= 1.01 { return first }
        let baseW = Int(first.size.width * first.scale)
        let baseH = Int(first.size.height * first.scale)
        let targetW = min(6400, Int(CGFloat(baseW) * upscaleFactor))
        let targetH = min(4800, Int(CGFloat(baseH) * upscaleFactor))

        // Accumulate frames in CoreImage with equal blending (noise reduced by sqrt(N))
        var accCI: CIImage?
        for (idx, img) in frames.enumerated() {
            guard var ci = CIImage(image: img) else { continue }
            if targetW != Int(ci.extent.width) || targetH != Int(ci.extent.height) {
                let lanczos = CIFilter.lanczosScaleTransform()
                lanczos.inputImage = ci
                lanczos.scale = Float(CGFloat(targetW) / max(1, ci.extent.width))
                lanczos.aspectRatio = Float((CGFloat(targetW) / CGFloat(targetH)) / (ci.extent.width / max(1, ci.extent.height)))
                ci = lanczos.outputImage ?? ci
            }
            if let prev = accCI {
                let dissolve = CIFilter.dissolveTransition()
                dissolve.inputImage = prev
                dissolve.targetImage = ci
                dissolve.time = 1.0 / Float(idx + 1)
                accCI = dissolve.outputImage ?? prev
            } else {
                accCI = ci
            }
        }
        guard var merged = accCI else { return first }
        // Crisp detail recovery for HQ/UP
        let sh = CIFilter.sharpenLuminance()
        sh.inputImage = merged
        sh.sharpness = upscaleFactor > 1.2 ? 0.55 : 0.35
        merged = (sh.outputImage ?? merged).cropped(to: CGRect(x: 0, y: 0, width: targetW, height: targetH))
        guard let cg = ciContext.createCGImage(merged, from: merged.extent) else { return first }
        return UIImage(cgImage: cg)
    }

    // MARK: - XPan Panorama Multi-Frame Stitcher (65:24)

    func stitchPanorama(_ frames: [UIImage]) -> UIImage? {
        guard !frames.isEmpty else { return nil }
        if frames.count == 1 {
            guard let ci = CIImage(image: frames[0]) else { return frames[0] }
            let cropped = cropToBody(ci, body: .xpan)
            if let cg = ciContext.createCGImage(cropped, from: cropped.extent) { return UIImage(cgImage: cg) }
            return frames[0]
        }

        // Feather-blended horizontal stitch inscribed to 65:24
        let h = min(1800, frames[0].size.height)
        let scaled: [UIImage] = frames.map { img in
            let s = h / max(1, img.size.height)
            let sz = CGSize(width: (img.size.width * s).rounded(), height: h.rounded())
            let fmt = UIGraphicsImageRendererFormat(); fmt.scale = 1
            return UIGraphicsImageRenderer(size: sz, format: fmt).image { _ in
                img.draw(in: CGRect(origin: .zero, size: sz))
            }
        }
        let tileW = scaled[0].size.width
        let overlap = tileW * 0.28
        let totalW = tileW + CGFloat(scaled.count - 1) * (tileW - overlap)
        let canvasSize = CGSize(width: totalW.rounded(), height: h.rounded())
        let fmt = UIGraphicsImageRendererFormat(); fmt.scale = 1

        let stitched = UIGraphicsImageRenderer(size: canvasSize, format: fmt).image { rc in
            for (idx, img) in scaled.enumerated() {
                let x = CGFloat(idx) * (tileW - overlap)
                if idx == 0 {
                    img.draw(in: CGRect(x: x, y: 0, width: img.size.width, height: h))
                } else {
                    // Draw feathered alpha gradient on left overlap region
                    rc.cgContext.saveGState()
                    let rect = CGRect(x: x, y: 0, width: img.size.width, height: h)
                    // Draw non-overlap right portion solidly, then feather-blend overlap strip
                    let strips = 24
                    let stripW = overlap / CGFloat(strips)
                    for s in 0..<strips {
                        let alpha = CGFloat(s + 1) / CGFloat(strips)
                        let sx = x + CGFloat(s) * stripW
                        let clip = CGRect(x: sx, y: 0, width: stripW + 1, height: h)
                        rc.cgContext.saveGState()
                        rc.cgContext.clip(to: clip)
                        img.draw(in: rect, blendMode: .normal, alpha: alpha)
                        rc.cgContext.restoreGState()
                    }
                    rc.cgContext.clip(to: CGRect(x: x + overlap, y: 0, width: img.size.width - overlap, height: h))
                    img.draw(in: rect)
                    rc.cgContext.restoreGState()
                }
            }
        }

        // Inscribe exact 65:24 ratio
        guard let ci = CIImage(image: stitched) else { return stitched }
        let xpanCI = cropToBody(ci, body: .xpan)
        guard let cg = ciContext.createCGImage(xpanCI, from: xpanCI.extent) else { return stitched }
        return UIImage(cgImage: cg)
    }

    // MARK: - Save to Photos Library (EXIF & Optional DNG Preserved)

    func saveToPhotos(image: UIImage, exif: ExifMetadata, filterName: String, rawDngData: Data? = nil) async throws -> Data {
        guard let cg = image.cgImage else {
            throw NSError(domain: "XPanLeica", code: 10, userInfo: [NSLocalizedDescriptionKey: "Invalid image"])
        }
        let outData = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(outData, UTType.jpeg.identifier as CFString, 1, nil) else {
            throw NSError(domain: "XPanLeica", code: 11, userInfo: [NSLocalizedDescriptionKey: "JPEG encoder error"])
        }

        var meta = exif.rawProperties
        meta[kCGImagePropertyOrientation] = 1
        meta[kCGImageDestinationLossyCompressionQuality] = 0.97
        var tiff = (meta[kCGImagePropertyTIFFDictionary] as? [CFString: Any]) ?? [:]
        tiff[kCGImagePropertyTIFFSoftware] = "XPan Leica (\(filterName))"
        tiff[kCGImagePropertyTIFFOrientation] = 1
        meta[kCGImagePropertyTIFFDictionary] = tiff

        CGImageDestinationAddImage(dest, cg, meta as CFDictionary)
        guard CGImageDestinationFinalize(dest) else {
            throw NSError(domain: "XPanLeica", code: 12, userInfo: [NSLocalizedDescriptionKey: "JPEG finalize error"])
        }

        let jpegData = outData as Data
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard status == .authorized || status == .limited else {
            throw NSError(domain: "XPanLeica", code: 13, userInfo: [NSLocalizedDescriptionKey: "Photos library permission denied"])
        }

        try await PHPhotoLibrary.shared().performChanges {
            let req = PHAssetCreationRequest.forAsset()
            let opts = PHAssetResourceCreationOptions()
            opts.uniformTypeIdentifier = UTType.jpeg.identifier
            req.addResource(with: .photo, data: jpegData, options: opts)
            if let dng = rawDngData {
                let rawOpts = PHAssetResourceCreationOptions()
                rawOpts.uniformTypeIdentifier = "com.adobe.raw-image"
                req.addResource(with: .alternatePhoto, data: dng, options: rawOpts)
            }
        }
        return jpegData
    }

    func extractExif(from data: Data) -> ExifMetadata {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any] else {
            return ExifMetadata()
        }
        let tiff = props[kCGImagePropertyTIFFDictionary] as? [CFString: Any]
        let exif = props[kCGImagePropertyExifDictionary] as? [CFString: Any]
        let isos = exif?[kCGImagePropertyExifISOSpeedRatings] as? [Int]
        return ExifMetadata(
            rawProperties: props,
            make: tiff?[kCGImagePropertyTIFFMake] as? String,
            model: tiff?[kCGImagePropertyTIFFModel] as? String,
            lensModel: exif?[kCGImagePropertyExifLensModel] as? String,
            focal35: exif?[kCGImagePropertyExifFocalLenIn35mmFilm] as? Int,
            fNumber: exif?[kCGImagePropertyExifFNumber] as? Double,
            exposureTime: exif?[kCGImagePropertyExifExposureTime] as? Double,
            iso: isos?.first,
            dateTime: (exif?[kCGImagePropertyExifDateTimeOriginal] as? String) ?? (tiff?[kCGImagePropertyTIFFDateTime] as? String)
        )
    }

    func decodeUpright(from data: Data, maxEdge: Int) -> UIImage? {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        if maxEdge < Int.max {
            let opts: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceThumbnailMaxPixelSize: maxEdge,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true
            ]
            guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { return nil }
            return UIImage(cgImage: cg)
        } else {
            guard let ui = UIImage(data: data) else { return nil }
            if ui.imageOrientation == .up { return ui }
            let fmt = UIGraphicsImageRendererFormat(); fmt.scale = 1
            return UIGraphicsImageRenderer(size: ui.size, format: fmt).image { _ in
                ui.draw(in: CGRect(origin: .zero, size: ui.size))
            }
        }
    }

    func renderThumbnail(baseImage: UIImage, entry: FilterEntry) -> UIImage? {
        guard let ci = CIImage(image: baseImage) else { return nil }
        var p = RenderParams()
        p.filterKey = entry.key
        let graded = applyGrading(to: ci, params: p, isPreview: true)
        guard let cg = ciContext.createCGImage(graded, from: ci.extent) else { return nil }
        return UIImage(cgImage: cg)
    }

    // MARK: - Internal Filter Builders

    private func applyLunaAi(to ci: CIImage, mode: Int, strength: Double, iso: Float, isPreview: Bool, statsOverride: LunaSceneStats?) -> CIImage {
        let cube: CubePayload?
        if let stats = statsOverride {
            cube = LunaAiEngine.shared.buildAdaptiveCube(mode: mode, stats: stats)
        } else if isPreview {
            // Completely non-blocking preview: use cached adaptive 17^3 cube immediately & refresh stats async on utility queue
            let now = CFAbsoluteTimeGetCurrent()
            cacheLock.lock()
            let cached = lastLunaCube
            let age = now - lastLunaStatsTime
            let busy = lunaAnalyzing
            if cached == nil || cached?.mode != mode {
                // Build fast default-stats cube immediately so first frame is instant
                if let initial = LunaAiEngine.shared.buildAdaptiveCube(mode: mode, stats: LunaSceneStats()) {
                    lastLunaCube = (mode, initial)
                }
            }
            let currentCube = lastLunaCube?.cube
            let shouldRefresh = !busy && age >= 0.45
            if shouldRefresh {
                lunaAnalyzing = true
                lastLunaStatsTime = now
            }
            cacheLock.unlock()

            if shouldRefresh {
                let smallExtent = CGRect(x: 0, y: 0, width: 64, height: 64)
                let sx = 64.0 / max(1, ci.extent.width)
                let sy = 64.0 / max(1, ci.extent.height)
                let scaled = ci.transformed(
                    by: CGAffineTransform(translationX: -ci.extent.origin.x, y: -ci.extent.origin.y)
                        .concatenating(CGAffineTransform(scaleX: sx, y: sy))
                )
                lunaStatsQueue.async { [weak self] in
                    guard let self = self else { return }
                    let stats: LunaSceneStats
                    if let cg = self.ciContext.createCGImage(scaled, from: smallExtent) {
                        stats = LunaAiEngine.shared.analyze(cgImage: cg, iso: iso)
                    } else {
                        stats = LunaSceneStats()
                    }
                    let built = LunaAiEngine.shared.buildAdaptiveCube(mode: mode, stats: stats)
                    self.cacheLock.lock()
                    if let b = built { self.lastLunaCube = (mode, b) }
                    self.lunaAnalyzing = false
                    self.cacheLock.unlock()
                }
            }
            cube = currentCube
        } else {
            cube = LunaAiEngine.shared.buildAdaptiveCube(mode: mode, stats: LunaSceneStats())
        }

        guard let c = cube else { return ci }
        return applyCube(to: ci, cube: c, strength: min(1.0, strength))
    }

    private func applyCube(to ci: CIImage, cube: CubePayload, strength: Double) -> CIImage {
        let f = CIFilter.colorCubeWithColorSpace()
        f.inputImage = ci
        f.cubeDimension = Float(cube.dimension)
        f.cubeData = cube.data
        f.colorSpace = colorSpace
        guard let graded = f.outputImage else { return ci }
        return blend(original: ci, filtered: graded, amount: strength)
    }

    /// Compiles exact XPanFilterMath (S-curve contrast, black lift, channel gains, temp/tint, saturation/mono,
    /// and quadratic shadow/highlight split-toning from Filters.kt) into a 17^3 GPU ColorCube.
    private func buildXPanCube(key: String, math m: XPanFilterMath) -> CubePayload {
        cacheLock.lock()
        if let existing = proceduralCubeCache[key] {
            cacheLock.unlock()
            return existing
        }
        cacheLock.unlock()

        let contrast = m.c ?? 1.0
        let lift = m.l ?? 0.0
        let sat = m.s ?? 1.0
        let temp = m.t ?? 0.0
        let tint = m.i ?? 0.0
        let er = (m.r ?? 1.0) * (1.0 + 0.14 * temp) * (1.0 + 0.05 * tint)
        let eg = (m.g ?? 1.0) * (1.0 - 0.10 * tint)
        let eb = (m.b ?? 1.0) * (1.0 - 0.14 * temp) * (1.0 + 0.05 * tint)
        let mono = m.m ?? false
        let sr = (m.sr ?? 0) / 255.0, sg = (m.sg ?? 0) / 255.0, sb = (m.sb ?? 0) / 255.0
        let hr = (m.hr ?? 0) / 255.0, hg = (m.hg ?? 0) / 255.0, hb = (m.hb ?? 0) / 255.0
        let a = max(-1.0, min(1.0, (contrast - 1.0) * 2.5))

        @inline(__always)
        func curve(_ v: Float, _ gain: Float) -> Float {
            var x = max(0, min(1, v * gain))
            let s = x * x * (3.0 - 2.0 * x)
            x = x * (1.0 - a) + s * a
            return max(0, min(1, lift + x * (1.0 - lift)))
        }

        let dim = 17
        var floats = [Float](repeating: 1.0, count: dim * dim * dim * 4)
        var dst = 0
        let inv: Float = 1.0 / 16.0
        for bi in 0..<dim {
            let b0 = Float(bi) * inv
            for gi in 0..<dim {
                let g0 = Float(gi) * inv
                for ri in 0..<dim {
                    let r0 = Float(ri) * inv
                    var rr = curve(r0, er)
                    var gg = curve(g0, eg)
                    var bb = curve(b0, eb)
                    let l = 0.2113 * rr + 0.7148 * gg + 0.0742 * bb
                    if mono {
                        rr = l; gg = l; bb = l
                    } else if abs(sat - 1.0) > 0.001 {
                        rr = max(0, min(1, l + (rr - l) * sat))
                        gg = max(0, min(1, l + (gg - l) * sat))
                        bb = max(0, min(1, l + (bb - l) * sat))
                    }
                    let ws = (1.0 - l) * (1.0 - l)
                    let wh = l * l
                    rr = max(0, min(1, rr + ws * sr + wh * hr))
                    gg = max(0, min(1, gg + ws * sg + wh * hg))
                    bb = max(0, min(1, bb + ws * sb + wh * hb))
                    floats[dst] = rr
                    floats[dst + 1] = gg
                    floats[dst + 2] = bb
                    floats[dst + 3] = 1.0
                    dst += 4
                }
            }
        }

        let payload = CubePayload(dimension: dim, data: floats.withUnsafeBufferPointer { Data(buffer: $0) })
        cacheLock.lock()
        proceduralCubeCache[key] = payload
        cacheLock.unlock()
        return payload
    }

    private func applyLeicaPreset(to ci: CIImage, preset: String, strength: Double) -> CIImage {
        let t = Float(max(0, min(1, strength)))
        func mix(_ v: Float) -> Float { 1.0 + (v - 1.0) * t }
        var out = ci
        switch preset {
        case "leica_authentic":
            let cc = CIFilter.colorControls()
            cc.inputImage = out; cc.contrast = mix(1.18); cc.saturation = mix(0.92); cc.brightness = -0.015 * t
            out = cc.outputImage ?? out
            let tt = CIFilter.temperatureAndTint()
            tt.inputImage = out; tt.neutral = CIVector(x: 6500, y: 0); tt.targetNeutral = CIVector(x: CGFloat(6500 - 350 * t), y: 0)
            out = tt.outputImage ?? out
        case "leica_vibrant":
            let cc = CIFilter.colorControls()
            cc.inputImage = out; cc.contrast = mix(1.12); cc.saturation = mix(1.24); cc.brightness = 0.01 * t
            out = cc.outputImage ?? out
        case "leica_sepia":
            let sep = CIFilter.sepiaTone()
            sep.inputImage = out; sep.intensity = 0.78 * t
            out = sep.outputImage ?? out
            let cc = CIFilter.colorControls()
            cc.inputImage = out; cc.contrast = mix(1.16)
            out = cc.outputImage ?? out
        case "leica_blue":
            let cc = CIFilter.colorControls()
            cc.inputImage = out; cc.contrast = mix(1.16); cc.saturation = mix(0.28)
            out = cc.outputImage ?? out
            let tt = CIFilter.temperatureAndTint()
            tt.inputImage = out; tt.neutral = CIVector(x: 6500, y: 0); tt.targetNeutral = CIVector(x: CGFloat(6500 + 2800 * t), y: 0)
            out = tt.outputImage ?? out
        case "leica_m9":
            let cc = CIFilter.colorControls()
            cc.inputImage = out; cc.contrast = mix(1.26); cc.saturation = mix(1.32)
            out = cc.outputImage ?? out
            let tt = CIFilter.temperatureAndTint()
            tt.inputImage = out; tt.neutral = CIVector(x: 6500, y: 0); tt.targetNeutral = CIVector(x: CGFloat(6500 - 500 * t), y: 0)
            out = tt.outputImage ?? out
        case "leica_90_soft":
            let cc = CIFilter.colorControls()
            cc.inputImage = out; cc.contrast = mix(1.02); cc.saturation = mix(0.92); cc.brightness = 0.02 * t
            out = cc.outputImage ?? out
        default:
            break
        }
        return out
    }

    /// Dual-radius colored highlight halation (FilmFx.kt) composited with Screen blend mode.
    private func applyHalation(to ci: CIImage, strength: Double, rgb: (Float, Float, Float), extent: CGRect) -> CIImage {
        // Isolate bright highlights (>0.65)
        let thresh = CIFilter.colorMatrix()
        thresh.inputImage = ci
        let gain: CGFloat = 2.8
        let bias: CGFloat = -1.85
        thresh.rVector = CIVector(x: gain * CGFloat(rgb.0), y: 0, z: 0, w: 0)
        thresh.gVector = CIVector(x: 0, y: gain * CGFloat(rgb.1), z: 0, w: 0)
        thresh.bVector = CIVector(x: 0, y: 0, z: gain * CGFloat(rgb.2), w: 0)
        thresh.biasVector = CIVector(x: bias * CGFloat(rgb.0), y: bias * CGFloat(rgb.1), z: bias * CGFloat(rgb.2), w: 0)
        guard let hi = thresh.outputImage?.cropped(to: extent) else { return ci }

        let baseRadius = Float(max(4.0, max(extent.width, extent.height) * 0.012))
        let blurNear = CIFilter.gaussianBlur()
        blurNear.inputImage = hi.clampedToExtent()
        blurNear.radius = baseRadius
        let blurFar = CIFilter.gaussianBlur()
        blurFar.inputImage = hi.clampedToExtent()
        blurFar.radius = baseRadius * 2.8

        guard let nearImg = blurNear.outputImage?.cropped(to: extent),
              let farImg = blurFar.outputImage?.cropped(to: extent) else { return ci }

        let add = CIFilter.additionCompositing()
        add.inputImage = nearImg
        add.backgroundImage = farImg
        guard let combinedGlow = add.outputImage?.cropped(to: extent) else { return ci }

        // Scale glow intensity
        let scaleMat = CIFilter.colorMatrix()
        scaleMat.inputImage = combinedGlow
        let s = CGFloat(min(1.0, strength) * 0.55)
        scaleMat.rVector = CIVector(x: s, y: 0, z: 0, w: 0)
        scaleMat.gVector = CIVector(x: 0, y: s, z: 0, w: 0)
        scaleMat.bVector = CIVector(x: 0, y: 0, z: s, w: 0)
        guard let scaledGlow = scaleMat.outputImage?.cropped(to: extent) else { return ci }

        let screen = CIFilter.screenBlendMode()
        screen.inputImage = scaledGlow
        screen.backgroundImage = ci
        return (screen.outputImage ?? ci).cropped(to: extent)
    }

    private func applyFilmGrain(to ci: CIImage, strength: Double, extent: CGRect) -> CIImage {
        guard let noise = CIFilter.randomGenerator().outputImage?.cropped(to: extent) else { return ci }
        let mono = CIFilter.colorControls()
        mono.inputImage = noise
        mono.saturation = 0
        mono.contrast = 1.18
        guard let gImg = mono.outputImage else { return ci }

        let alpha = CIFilter.colorMatrix()
        alpha.inputImage = gImg
        alpha.aVector = CIVector(x: 0, y: 0, z: 0, w: CGFloat(strength * 0.16))
        guard let faded = alpha.outputImage else { return ci }

        let blend = CIFilter.softLightBlendMode()
        blend.inputImage = faded
        blend.backgroundImage = ci
        return (blend.outputImage ?? ci).cropped(to: extent)
    }

    private func blend(original: CIImage, filtered: CIImage, amount: Double) -> CIImage {
        if amount >= 0.998 { return filtered }
        if amount <= 0.002 { return original }
        let dissolve = CIFilter.dissolveTransition()
        dissolve.inputImage = original
        dissolve.targetImage = filtered
        dissolve.time = Float(amount)
        return dissolve.outputImage ?? filtered
    }
}
