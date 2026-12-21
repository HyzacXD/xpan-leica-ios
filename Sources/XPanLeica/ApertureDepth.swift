import Foundation
import AVFoundation
import CoreImage
import CoreML
import CoreVideo
import Metal
import Vision

// MARK: - Aperture Simulation: disparity estimation
//
// Depth Anything V2 Small (Apache 2.0, Apple's Core ML export, 6-bit palettized) works on every lens, including
// the physically locked telephoto and front camera where AVDepthData is unavailable.

final class ApertureDepthEstimator: @unchecked Sendable {
    static let shared = ApertureDepthEstimator()

    enum State: Equatable, Sendable { case idle, loading, ready, failed }

    struct Scene {
        /// Normalized disparity (0 far, 1 near), row 0 = top of the supplied image.
        let depth: ApertureDepthMap
        let focus: Float
        /// Person matte in CoreImage coordinates covering the same frame (stills only).
        let personMatte: CIImage?
        /// True when LiDAR set the scale (values are dioptres / 1.2 rather than 0...1).
        var metric = false
    }

    static let inputWidth = 518
    static let inputHeight = 392

    private let modelLock = NSLock()
    private var model: MLModel?
    private var loadFailed = false

    // Stills and viewfinder never share a context: a full-res render would block live frames
    private let stillContext: CIContext
    private let liveContext: CIContext
    private let colorSpace = CGColorSpaceCreateDeviceRGB()
    private let previewQueue = DispatchQueue(label: "com.xpanleica.aperture.depth", qos: .userInitiated)

    private let previewLock = NSLock()
    private var previewBusy = false
    private var previewScene: Scene?
    private var previewOrientation = 0
    private var lastPreviewTime: CFAbsoluteTime = 0
    private var lastFaceTime: CFAbsoluteTime = 0
    private var cachedFace: CGRect?
    private var smoothedFocus: Float?
    private var _state: State = .idle

    /// Called on an arbitrary queue whenever `state` changes.
    var onStateChange: (@Sendable (State) -> Void)?

    var state: State { previewLock.withLock { _state } }

    private init() {
        let opts: [CIContextOption: Any] = [.workingColorSpace: CGColorSpaceCreateDeviceRGB(), .cacheIntermediates: false]
        if let dev = LeicaApkEngine.shared.device {
            stillContext = CIContext(mtlDevice: dev, options: opts)
            liveContext = CIContext(mtlDevice: dev, options: opts)
        } else {
            stillContext = CIContext(options: opts)
            liveContext = CIContext(options: opts)
        }
    }

    private func setState(_ s: State) {
        let changed: Bool = previewLock.withLock {
            let c = _state != s
            _state = s
            return c
        }
        if changed { onStateChange?(s) }
    }

    // MARK: Model

    /// Warms the model up so the first shot does not pay for compilation.
    func preload() {
        previewQueue.async {
            _ = ApertureEngine.shared // compiles the shaders
            _ = self.loadedModel()
        }
    }

    private func loadedModel() -> MLModel? {
        modelLock.lock()
        defer { modelLock.unlock() }
        if let m = model { return m }
        if loadFailed { return nil }
        setState(.loading)
        let name = "DepthAnythingV2SmallF16P6"
        guard let pkg = Bundle.module.url(forResource: name, withExtension: "mlpackage", subdirectory: "leica_engine/depth") else {
            return failLoading("model missing from bundle")
        }
        let cfg = MLModelConfiguration()
        // Keeps the GPU free for the viewfinder
        cfg.computeUnits = .cpuAndNeuralEngine
        let fm = FileManager.default
        let dir = (fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first ?? fm.temporaryDirectory)
            .appendingPathComponent("ApertureDepth", isDirectory: true)
        let cached = dir.appendingPathComponent("\(name)-1.mlmodelc", isDirectory: true)
        if fm.fileExists(atPath: cached.path), let m = try? MLModel(contentsOf: cached, configuration: cfg) {
            model = m
            setState(.ready)
            return m
        }
        do {
            let compiled = try MLModel.compileModel(at: pkg)
            var final = compiled
            do {
                try fm.createDirectory(at: dir, withIntermediateDirectories: true)
                if fm.fileExists(atPath: cached.path) { try fm.removeItem(at: cached) }
                try fm.moveItem(at: compiled, to: cached)
                final = cached
            } catch {
                NSLog("Aperture: could not cache compiled depth model: \(error.localizedDescription)")
            }
            let m = try MLModel(contentsOf: final, configuration: cfg)
            model = m
            setState(.ready)
            return m
        } catch {
            return failLoading(error.localizedDescription)
        }
    }

    private func failLoading(_ why: String) -> MLModel? {
        NSLog("Aperture: depth model unavailable: \(why)")
        loadFailed = true
        setState(.failed)
        return nil
    }

    // MARK: Inference

    private func renderInput(_ ci: CIImage, _ context: CIContext) -> CVPixelBuffer? {
        let w = Self.inputWidth, h = Self.inputHeight
        var pb: CVPixelBuffer?
        let attrs: [CFString: Any] = [
            kCVPixelBufferIOSurfacePropertiesKey: [CFString: Any](),
            kCVPixelBufferMetalCompatibilityKey: true
        ]
        CVPixelBufferCreate(nil, w, h, kCVPixelFormatType_32BGRA, attrs as CFDictionary, &pb)
        guard let out = pb else { return nil }
        let e = ci.extent
        guard e.width > 1, e.height > 1 else { return nil }
        // Stretching (not letterboxing or rotating) keeps every model pixel useful; measured as accurate as letterbox.
        let fitted = ci
            .transformed(by: CGAffineTransform(translationX: -e.origin.x, y: -e.origin.y))
            .transformed(by: CGAffineTransform(scaleX: CGFloat(w) / e.width, y: CGFloat(h) / e.height), highQualityDownsample: true)
        context.render(fitted, to: out, bounds: CGRect(x: 0, y: 0, width: w, height: h), colorSpace: colorSpace)
        return out
    }

    private func predict(_ input: CVPixelBuffer) -> ApertureDepthMap? {
        guard let m = loadedModel(),
              let features = try? MLDictionaryFeatureProvider(dictionary: ["image": MLFeatureValue(pixelBuffer: input)]) else { return nil }
        modelLock.lock()
        let result = try? m.prediction(from: features)
        modelLock.unlock()
        guard let pb = result?.featureValue(for: "depth")?.imageBufferValue else { return nil }
        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        guard CVPixelBufferGetPixelFormatType(pb) == kCVPixelFormatType_OneComponent16Half,
              let base = CVPixelBufferGetBaseAddress(pb) else { return nil }
        let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb), stride = CVPixelBufferGetBytesPerRow(pb)
        var values = [Float](repeating: 0, count: w * h)
        for y in 0..<h {
            let row = base.advanced(by: y * stride).assumingMemoryBound(to: Float16.self)
            for x in 0..<w { values[y * w + x] = Float(row[x]) }
        }
        return ApertureDepthMap(width: w, height: h, values: values)
    }

    /// Largest face, normalized with the origin at the top-left.
    private func largestFace(in image: CGImage) -> CGRect? {
        let req = VNDetectFaceRectanglesRequest()
        try? VNImageRequestHandler(cgImage: image, options: [:]).perform([req])
        guard let box = (req.results ?? []).map(\.boundingBox).max(by: { $0.width * $0.height < $1.width * $1.height }) else { return nil }
        return CGRect(x: box.minX, y: 1 - box.maxY, width: box.width, height: box.height)
    }

    private func smallImage(_ ci: CIImage, maxEdge: CGFloat, _ context: CIContext) -> CGImage? {
        let e = ci.extent
        let s = min(1, maxEdge / max(e.width, e.height))
        let small = ci
            .transformed(by: CGAffineTransform(translationX: -e.origin.x, y: -e.origin.y))
            .transformed(by: CGAffineTransform(scaleX: s, y: s), highQualityDownsample: true)
        return context.createCGImage(small, from: CGRect(x: 0, y: 0, width: floor(e.width * s), height: floor(e.height * s)))
    }

    // MARK: LiDAR

    private let lidarLock = NSLock()
    private var lidarMap: (map: ApertureDepthMap, time: CFAbsoluteTime)?
    private var lidarInUse = false
    var onLiDARChange: (@Sendable (Bool) -> Void)?

    /// `nativeToPortrait`: clockwise quarter turns from the sensor's own orientation to the portrait viewfinder.
    func submitLiDAR(_ data: AVDepthData, nativeToPortrait: Int) {
        guard let map = ApertureDepthMap(data) else { return }
        let portrait = map.rotated(quarterTurnsCW: nativeToPortrait)
        lidarLock.withLock { lidarMap = (portrait, CFAbsoluteTimeGetCurrent()) }
    }

    /// Latest streamed LiDAR frame, gravity-upright; nil once it is stale or LiDAR is off.
    func recentLiDAR(orientation: Int) -> ApertureDepthMap? {
        guard let l = lidarLock.withLock({ lidarMap }), CFAbsoluteTimeGetCurrent() - l.time < 0.35 else { return nil }
        return l.map.rotated(quarterTurnsCW: [0, 3, 1, 2][max(0, min(3, orientation))])
    }

    /// Drops the last LiDAR frame and turns the "LiDAR" badge off.
    func clearLiDAR() {
        lidarLock.withLock { lidarMap = nil }
        reportLiDAR(false)
    }

    private func reportLiDAR(_ on: Bool) {
        let changed: Bool = lidarLock.withLock {
            let c = lidarInUse != on
            lidarInUse = on
            return c
        }
        if changed { onLiDARChange?(on) }
    }

    // MARK: Stills

    /// Blocking; call from a background queue with a gravity-upright image.
    func analyzeStill(_ ci: CIImage, params: ApertureParams) -> Scene? {
        guard let input = renderInput(ci, stillContext), let raw = predict(input),
              let small = smallImage(ci, maxEdge: 1536, stillContext) else { return nil }
        let fused = params.metricDepth.flatMap {
            ApertureDepthFusion.fuse(neural: raw, lidar: $0.centerCropped(aspect: Double(ci.extent.width / ci.extent.height), zoom: params.depthZoom))
        }
        let depth = fused ?? raw.normalized()
        let tap = params.uprightFocus
        let face = tap == nil ? largestFace(in: small) : nil
        let focus = depth.focusDisparity(tap: tap, face: face)

        let req = VNGeneratePersonSegmentationRequest()
        req.qualityLevel = .accurate
        req.outputPixelFormat = kCVPixelFormatType_OneComponent8
        try? VNImageRequestHandler(cgImage: small, options: [:]).perform([req])
        let matte = req.results?.first.map { CIImage(cvPixelBuffer: $0.pixelBuffer) }
        return Scene(depth: depth, focus: focus, personMatte: matte, metric: fused != nil)
    }

    // MARK: Viewfinder

    /// Non-blocking; returns the latest scene (already rotated into the viewfinder) and refreshes it ~8x per second.
    func previewScene(for ci: CIImage, params: ApertureParams) -> Scene? {
        let now = CFAbsoluteTimeGetCurrent()
        let (run, wantsFace, scene): (Bool, Bool, Scene?) = previewLock.withLock {
            if previewOrientation != params.orientation {
                previewOrientation = params.orientation
                previewScene = nil
                smoothedFocus = nil
                cachedFace = nil
            } else if now - lastPreviewTime > 2 {
                previewScene = nil // stale after the effect was off or the lens changed
                smoothedFocus = nil
            }
            let go = !previewBusy && _state != .failed && now - lastPreviewTime >= 0.12
            let face = go && params.uprightFocus == nil && now - lastFaceTime > 0.5
            if go { previewBusy = true; lastPreviewTime = now }
            if face { lastFaceTime = now }
            return (go, face, previewScene)
        }
        guard run else { return scene }

        let orient = DeviceCaptureOrientation(rawValue: params.orientation) ?? .portrait
        let upright = orient == .portrait ? ci : ci.oriented(orient.videoBufferToUprightOrientation)
        // Rendered here so the camera's pixel buffer is never retained by the async work
        guard let input = renderInput(upright, liveContext) else {
            previewLock.withLock { previewBusy = false }
            return scene
        }
        let faceImage = wantsFace ? smallImage(upright, maxEdge: 480, liveContext) : nil
        let lidar = recentLiDAR(orientation: params.orientation)?
            .centerCropped(aspect: Double(upright.extent.width / upright.extent.height), zoom: params.depthZoom)

        previewQueue.async {
            defer { self.previewLock.withLock { self.previewBusy = false } }
            guard let raw = self.predict(input) else { return }
            let fused = lidar.flatMap { ApertureDepthFusion.fuse(neural: raw, lidar: $0) }
            let metric = fused != nil
            // LiDAR may have been switched off while the model was running
            self.reportLiDAR(metric && self.lidarLock.withLock { self.lidarMap != nil })
            var depth = fused ?? raw.normalized()
            let face = faceImage.flatMap { self.largestFace(in: $0) }
            let previous = self.previewLock.withLock { () -> Scene? in
                if wantsFace { self.cachedFace = face }
                return self.previewScene
            }
            let tap = params.uprightFocus
            var focus = depth.focusDisparity(tap: tap, face: tap == nil ? self.previewLock.withLock { self.cachedFace } : nil)
            depth = depth.rotatedToViewfinder(orientation: params.orientation)
            // Calm frame-to-frame flicker
            if previous?.metric == metric, let old = previous?.depth, old.width == depth.width, old.height == depth.height {
                for i in depth.values.indices { depth.values[i] = old.values[i] * 0.4 + depth.values[i] * 0.6 }
            }
            self.previewLock.withLock {
                guard self.previewOrientation == params.orientation else { return }
                if previous?.metric == metric, let f = self.smoothedFocus, abs(f - focus) < 0.25 { focus = f * 0.6 + focus * 0.4 }
                self.smoothedFocus = focus
                self.previewScene = Scene(depth: depth, focus: focus, personMatte: nil, metric: metric)
            }
        }
        return scene
    }
}

extension ApertureDepthMap {
    /// Disparity in 1/m, in the sensor's own orientation. Holes stay NaN.
    init?(_ data: AVDepthData) {
        let pb = data.converting(toDepthDataType: kCVPixelFormatType_DisparityFloat32).depthDataMap
        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(pb) else { return nil }
        let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb), stride = CVPixelBufferGetBytesPerRow(pb)
        guard w > 8, h > 8 else { return nil }
        var out: [Float] = []
        out.reserveCapacity(w * h)
        for y in 0..<h {
            out.append(contentsOf: UnsafeBufferPointer(start: base.advanced(by: y * stride).assumingMemoryBound(to: Float.self), count: w))
        }
        self.init(width: w, height: h, values: out)
    }

    /// Clockwise quarter turns that make a photo with this EXIF orientation upright.
    static func quarterTurns(exif: UInt32) -> Int {
        switch exif {
        case 6, 5: return 1
        case 3, 4: return 2
        case 8, 7: return 3
        default: return 0
        }
    }
}
