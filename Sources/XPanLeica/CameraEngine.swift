import Foundation
import os
import AVFoundation
import CoreImage
import CoreMotion
import Metal
import QuartzCore
import SwiftUI
import UIKit
import Photos

// MARK: - Discovered Lens Preset

struct LensStop: Identifiable, Equatable {
    let id: String
    let focalMM: Int
    let displayZoom: CGFloat   // User-facing zoom (0.5, 1.0, 2.0, 3.0 or 5.0)
    let label: String          // e.g. ".5", "1", "2", "3", "5"
    let kind: PhysicalLensKind
}

enum PhysicalLensKind: String, Equatable {
    case ultraWide = "UW"
    case wide = "WIDE"
    case telephoto = "TELE"
    case macro = "MACRO"
    case front = "FRONT"
}

// MARK: - Isolated High-Frequency Spirit Level State (Prevents Full View Tree Re-renders!)

@MainActor
final class SpiritLevelState: ObservableObject {
    @Published var rollDeg: Double = 0
    @Published var pitchDeg: Double = 0
    @Published var isTripodSteady: Bool = false

    private let steadyBox = OSAllocatedUnfairLock(initialState: false)

    nonisolated init() {}

    nonisolated var isTripodSteadySnapshot: Bool {
        steadyBox.withLock { $0 }
    }

    func update(roll: Double, pitch: Double, isTripodSteady: Bool) {
        self.rollDeg = roll
        self.pitchDeg = pitch
        self.isTripodSteady = isTripodSteady
        steadyBox.withLock { $0 = isTripodSteady }
    }
}

// MARK: - High-FPS Direct CAMetalLayer Viewfinder (Zero Main-Thread Rendering!)

final class FastMetalPreviewView: UIView {
    override class var layerClass: AnyClass { CAMetalLayer.self }

    private var metalLayer: CAMetalLayer { layer as! CAMetalLayer }
    private nonisolated(unsafe) var cachedMetalLayer: CAMetalLayer?
    private nonisolated let mtlDevice: MTLDevice?
    private nonisolated let commandQueue: MTLCommandQueue?
    private nonisolated let ciContext: CIContext?
    private nonisolated let renderSemaphore = DispatchSemaphore(value: 2)
    private nonisolated let sizeLock = NSLock()
    private nonisolated(unsafe) var cachedDrawableSize: CGSize = CGSize(width: 720, height: 960)

    override init(frame: CGRect) {
        let dev = MTLCreateSystemDefaultDevice()
        self.mtlDevice = dev
        self.commandQueue = dev?.makeCommandQueue()
        if let d = dev {
            self.ciContext = CIContext(mtlDevice: d, options: [
                .workingColorSpace: CGColorSpaceCreateDeviceRGB(),
                .cacheIntermediates: false
            ])
        } else {
            self.ciContext = nil
        }
        super.init(frame: frame)
        self.cachedMetalLayer = self.layer as? CAMetalLayer
        configureLayer()
    }

    required init?(coder: NSCoder) {
        let dev = MTLCreateSystemDefaultDevice()
        self.mtlDevice = dev
        self.commandQueue = dev?.makeCommandQueue()
        if let d = dev {
            self.ciContext = CIContext(mtlDevice: d, options: [
                .workingColorSpace: CGColorSpaceCreateDeviceRGB(),
                .cacheIntermediates: false
            ])
        } else {
            self.ciContext = nil
        }
        super.init(coder: coder)
        configureLayer()
    }

    private func configureLayer() {
        backgroundColor = .black
        isOpaque = true
        let scale = min(UIScreen.main.scale, 2.0)
        contentScaleFactor = scale
        metalLayer.device = mtlDevice
        metalLayer.pixelFormat = .bgra8Unorm
        metalLayer.framebufferOnly = false
        metalLayer.presentsWithTransaction = false
        metalLayer.contentsScale = scale
        metalLayer.maximumDrawableCount = 3
        metalLayer.isOpaque = true
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let scale = min(UIScreen.main.scale, 2.0)
        var w = max(64, bounds.width * scale)
        var h = max(64, bounds.height * scale)
        let maxEdge = max(w, h)
        if maxEdge > 1080 {
            let k = 1080 / maxEdge
            w = (w * k).rounded()
            h = (h * k).rounded()
        }
        let sz = CGSize(width: w, height: h)
        metalLayer.drawableSize = sz
        sizeLock.lock()
        cachedDrawableSize = sz
        sizeLock.unlock()
    }

    nonisolated func currentDrawableSize() -> CGSize {
        sizeLock.lock()
        let sz = cachedDrawableSize
        sizeLock.unlock()
        return sz
    }

    /// Renders a pre-sized NV12/CIImage directly on videoQueue without touching the main thread!
    nonisolated func renderOffMainThread(rawCI: CIImage, grade: (CIImage) -> CIImage) {
        guard renderSemaphore.wait(timeout: .now()) == .success else { return }
        guard let cmdQueue = commandQueue,
              let ctx = ciContext else {
            renderSemaphore.signal()
            return
        }

        let drawSize = currentDrawableSize()
        guard drawSize.width > 16, drawSize.height > 16 else {
            renderSemaphore.signal()
            return
        }

        let src = rawCI.extent
        guard src.width > 1, src.height > 1 else {
            renderSemaphore.signal()
            return
        }
        let scale = max(drawSize.width / src.width, drawSize.height / src.height)
        let scaledW = src.width * scale
        let scaledH = src.height * scale
        let tx = (drawSize.width - scaledW) * 0.5 - src.origin.x * scale
        let ty = (drawSize.height - scaledH) * 0.5 - src.origin.y * scale
        let bounds = CGRect(origin: .zero, size: drawSize)

        let fitted = rawCI
            .transformed(by: CGAffineTransform(scaleX: scale, y: scale).concatenating(CGAffineTransform(translationX: tx, y: ty)))
            .cropped(to: bounds)

        let finalCI = grade(fitted).cropped(to: bounds)

        guard let drawable = cachedMetalLayer?.nextDrawable(),
              let cmdBuf = cmdQueue.makeCommandBuffer() else {
            renderSemaphore.signal()
            return
        }

        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let dest = CIRenderDestination(
            width: Int(bounds.width),
            height: Int(bounds.height),
            pixelFormat: drawable.texture.pixelFormat,
            commandBuffer: cmdBuf,
            mtlTextureProvider: { drawable.texture }
        )
        dest.colorSpace = colorSpace
        // CAMetalLayer row 0 is TOP of screen; CoreImage y=0 is BOTTOM. isFlipped = true renders upright!
        dest.isFlipped = true
        _ = try? ctx.startTask(toRender: finalCI, from: bounds, to: dest, at: .zero)

        cmdBuf.addCompletedHandler { [weak self] _ in
            self?.renderSemaphore.signal()
        }
        cmdBuf.present(drawable)
        cmdBuf.commit()
    }
}

struct CameraPreviewRepresentable: UIViewRepresentable {
    let previewView: FastMetalPreviewView

    func makeUIView(context: Context) -> FastMetalPreviewView {
        previewView
    }

    func updateUIView(_ uiView: FastMetalPreviewView, context: Context) {}
}

// MARK: - Camera Engine (Forced Physical Telephoto · Manual Macro · Continuous AF-C + AE/AF Lock · NV12 60fps)

@MainActor
final class CameraEngine: NSObject, ObservableObject {
    nonisolated let previewView: FastMetalPreviewView
    nonisolated let levelState = SpiritLevelState()

    // Published live camera telemetry & state
    @Published var isAuthorized = false
    @Published var permissionDenied = false
    @Published var isFrontCamera = false
    @Published var flashMode: Int = 0 // 0=Off, 1=On, 2=Torch
    @Published var lensStops: [LensStop] = []
    @Published var activeLensIndex: Int = 1
    @Published var currentZoom: CGFloat = 1.0
    @Published var minDisplayZoom: CGFloat = 0.5
    @Published var maxDisplayZoom: CGFloat = 15.0
    @Published var currentFocalMM: Int = 24
    @Published var activePhysicalLensTag: String = "WIDE"

    // Manual Macro & Focus/Exposure Lock states
    @Published var macroModeEnabled: Bool = false
    @Published var hasUltraWideMacro: Bool = false
    @Published var isAeAfLocked: Bool = false
    @Published var isTapFocusActive: Bool = false
    @Published var isAdjustingFocus: Bool = false
    @Published var tapFocusSettled: Bool = false

    @Published var currentISO: Float = 100
    @Published var currentShutterSec: Double = 1.0 / 120.0
    @Published var currentAperture: Double = 1.8
    @Published var currentEV100: Double = 9.0
    @Published var sceneTier: SceneTier = .daylight

    // Capture progress & overlays
    @Published var isCapturing = false
    @Published var captureProgress: Double = 0.0
    @Published var captureStageLabel: String = ""
    @Published var processingQueueCount: Int = 0
    @Published var isBurstCapturing: Bool = false
    @Published var burstShotCount: Int = 0
    @Published var lastSavedThumbnail: UIImage?
    @Published var lastCapturedFull: UIImage?
    @Published var lastCapturedExif: ExifMetadata = ExifMetadata()
    @Published var lastCapturedRawData: Data?
    @Published var lastErrorToast: String?

    // Special mode active states
    @Published var doubleExpFirstShot: UIImage?
    @Published var nightRemainingSec: Double = 0
    @Published var nightFramesCount: Int = 0
    @Published var longExpElapsedSec: Double = 0
    @Published var longExpTargetSec: Double = 0
    @Published var longExpFramesCount: Int = 0
    @Published var longExpPreviewImage: UIImage?
    @Published var hqFramesCaptured: Int = 0
    @Published var hqTargetFrames: Int = 5
    @Published var activeMaxPhotoMP: Int = 12
    @Published var rawAvailableOnActiveLens: Bool = false
    @Published var proRawAvailableOnActiveLens: Bool = false

    // Film Develop / Curtain / Lens Switch FX triggers
    @Published var frozenFrame: UIImage?
    @Published var developPhase: Int = 0
    @Published var curtainFlashToken: Int = 0
    @Published var lensCurtainClosed: Bool = false
    @Published var lensZoomBlurActive: Bool = false

    // Render params synchronized from UI
    private nonisolated let paramsLock = NSLock()
    private nonisolated(unsafe) var _renderParams = RenderParams()
    nonisolated var renderParams: RenderParams {
        get { paramsLock.lock(); defer { paramsLock.unlock() }; return _renderParams }
        set { paramsLock.lock(); _renderParams = newValue; paramsLock.unlock() }
    }

    // Lock-protected telemetry snapshot for thread-safe reads on videoQueue, sessionQueue, photoOutput, and async Tasks (H-N3)
    private struct TelemetrySnapshot: Sendable {
        var iso: Float = 100
        var shutterSec: Double = 1.0 / 120.0
        var aperture: Double = 1.8
        var focalMM: Int = 24
        var zoom: CGFloat = 1.0
        var sceneTier: SceneTier = .daylight
    }
    private nonisolated let telemetryBox = OSAllocatedUnfairLock(initialState: TelemetrySnapshot())

    // Physical camera references (guarantees forced Telephoto & zero unwanted auto-macro!)
    private nonisolated(unsafe) var physicalUW: AVCaptureDevice?
    private nonisolated(unsafe) var physicalWide: AVCaptureDevice?
    private nonisolated(unsafe) var physicalTele: AVCaptureDevice?
    private nonisolated(unsafe) var physicalFront: AVCaptureDevice?
    private nonisolated(unsafe) var activePhysicalKind: PhysicalLensKind = .wide
    private nonisolated(unsafe) var teleOpticalZoom: CGFloat = 3.0 // Auto-detected from hardware (3.0 = 77mm or 5.0 = 120mm)
    private nonisolated(unsafe) var teleOpticalMM: Int = 77

    // Internal AVFoundation pipeline
    private nonisolated let session = AVCaptureSession()
    private nonisolated let sessionQueue = DispatchQueue(label: "com.xpanleica.session", qos: .userInitiated)
    private nonisolated let videoQueue = DispatchQueue(label: "com.xpanleica.video", qos: .userInteractive)
    private nonisolated let processQueue = DispatchQueue(label: "com.xpanleica.process", qos: .userInitiated)

    private nonisolated(unsafe) var currentDevice: AVCaptureDevice?
    private nonisolated(unsafe) var videoInput: AVCaptureDeviceInput?
    private nonisolated let videoOutput = AVCaptureVideoDataOutput()
    private nonisolated let photoOutput = AVCapturePhotoOutput()
    private nonisolated let motionManager = CMMotionManager()
    private nonisolated(unsafe) var subjectChangeObserver: NSObjectProtocol?
    private nonisolated(unsafe) var focusAdjustingObserver: NSKeyValueObservation?
    private nonisolated(unsafe) var tapFocusResumeWork: DispatchWorkItem?
    private nonisolated(unsafe) var focusSettleTimeoutWork: DispatchWorkItem?
    private nonisolated(unsafe) var focusGeneration: Int = 0
    private nonisolated(unsafe) var tapFocusGraceUntil: CFAbsoluteTime = 0
    private nonisolated(unsafe) var pendingAeAfHardLock: Bool = false
    private nonisolated(unsafe) var sessionIsAeAfLocked: Bool = false
    private nonisolated(unsafe) var sessionIsTapFocusActive: Bool = false
    private nonisolated(unsafe) var sessionFlashMode: Int = 0
    private nonisolated(unsafe) var sessionIsFrontCamera: Bool = false
    private nonisolated(unsafe) var isManualExposureActive: Bool = false
    private nonisolated(unsafe) var latestFrameAspect: CGFloat = 0.75

    /// Atomic exactly-once continuation box (C-U1): safe across timeout, delegate, cancel, and dealloc!
    private final class OnceContinuation<T>: @unchecked Sendable {
        private let box: OSAllocatedUnfairLock<CheckedContinuation<T, Error>?>
        init(_ cont: CheckedContinuation<T, Error>) {
            self.box = OSAllocatedUnfairLock(initialState: cont)
        }
        func resume(returning value: T) {
            if let c = box.withLock({ let cur = $0; $0 = nil; return cur }) {
                c.resume(returning: value)
            }
        }
        func resume(throwing error: Error) {
            if let c = box.withLock({ let cur = $0; $0 = nil; return cur }) {
                c.resume(throwing: error)
            }
        }
    }

    private struct PendingPhotoCapture {
        let imageContinuation: OnceContinuation<(UIImage, ExifMetadata, Data?)>?
        let dataContinuation: OnceContinuation<(Data, ExifMetadata, Data?)>?
        var rawData: Data?
        var jpegData: Data?
        var timeoutWork: DispatchWorkItem?
    }

    private enum QueuedPhotoJob {
        case single(
            image: UIImage,
            exif: ExifMetadata,
            rawDng: Data?,
            params: RenderParams,
            algo: NormalAlgo,
            mode: CaptureMode,
            sceneTier: SceneTier,
            isoFallback: Float,
            keepOriginal: Bool,
            saveRawDng: Bool,
            useFilmDevelop: Bool,
            developToken: Int,
            captureStartTime: CFAbsoluteTime
        )
        case multiFrame(
            jpegs: [UIImage],
            rawDngs: [Data],
            firstExif: ExifMetadata,
            firstDng: Data?,
            params: RenderParams,
            mode: CaptureMode,
            sceneTier: SceneTier,
            isoFallback: Float,
            upscaleFactor: CGFloat,
            requestedCount: Int
        )
        case nightStack(
            frames: [(ci: CIImage, isLinear: Bool)],
            highlightAnchor: CIImage?,
            exif: ExifMetadata,
            params: RenderParams,
            dimW: Int,
            dimH: Int,
            isTripod: Bool
        )
    }

    private nonisolated(unsafe) var latestPreviewCI: CIImage?
    private nonisolated let latestPreviewLock = NSLock()
    private nonisolated(unsafe) var lastTelemetryTime: CFAbsoluteTime = 0

    private nonisolated let captureMapLock = NSLock()
    private nonisolated(unsafe) var pendingCaptures: [Int64: PendingPhotoCapture] = [:]
    private nonisolated(unsafe) var inFlightSingleCaptures: Int = 0
    private nonisolated(unsafe) var exclusiveCaptureInFlight: Bool = false
    private var multiFrameTask: Task<Void, Never>?

    private nonisolated let jobQueueLock = NSLock()
    private nonisolated(unsafe) var queuedJobs: [QueuedPhotoJob] = []
    private nonisolated(unsafe) var isProcessingWorkerActive: Bool = false
    private var backgroundTaskID: UIBackgroundTaskIdentifier = .invalid
    private var burstTask: Task<Void, Never>?
    private nonisolated(unsafe) var developSessionToken: Int = 0

    // Streaming accumulators
    private nonisolated(unsafe) var nightAccumulator: LunaNightAccumulator?
    private nonisolated(unsafe) var nightActive = false
    private nonisolated(unsafe) var nightStartTime: CFAbsoluteTime = 0
    private nonisolated(unsafe) var nightTargetSecs: Double = 5.0
    private nonisolated(unsafe) var nightLastSampleTime: CFAbsoluteTime = 0

    private nonisolated let longExpLock = NSLock()
    private nonisolated(unsafe) var longExpAccumulator: LongExposureAccumulator?
    private nonisolated(unsafe) var longExpActive = false
    private nonisolated(unsafe) var longExpStartTime: CFAbsoluteTime = 0
    private nonisolated(unsafe) var longExpTargetSecs: Double = 0 // 0 = manual BULB
    private nonisolated(unsafe) var longExpLastFrameTime: CFAbsoluteTime = 0
    private nonisolated(unsafe) var longExpLastPreviewTime: CFAbsoluteTime = 0
    private nonisolated(unsafe) var maxSupportedPhotoDims: CMVideoDimensions = CMVideoDimensions(width: 4032, height: 3024)
    private nonisolated(unsafe) var standardPhotoDims: CMVideoDimensions = CMVideoDimensions(width: 4032, height: 3024)

    /// Compiler-enforced @MainActor hop helper for background queue callbacks (H-N3).
    nonisolated private func onMain(_ work: @escaping @MainActor () -> Void) {
        if Thread.isMainThread {
            MainActor.assumeIsolated(work)
        } else {
            DispatchQueue.main.async {
                MainActor.assumeIsolated(work)
            }
        }
    }

    nonisolated private func onMainAsync(_ work: @escaping @MainActor () -> Void) {
        DispatchQueue.main.async {
            MainActor.assumeIsolated(work)
        }
    }

    override init() {
        self.previewView = FastMetalPreviewView(frame: .zero)
        super.init()
        discoverPhysicalHardware()
    }

    deinit {
        cancelAllPendingCaptures(message: "Camera engine deallocated")
        focusAdjustingObserver?.invalidate()
        if let obs = subjectChangeObserver {
            NotificationCenter.default.removeObserver(obs)
        }
    }

    // MARK: - Hardware Discovery (Exact Optical Stops for 3× 77mm or 5× 120mm Pro Telephoto!)

    private func discoverPhysicalHardware() {
        physicalUW = AVCaptureDevice.default(.builtInUltraWideCamera, for: .video, position: .back)
        physicalWide = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back)
        physicalTele = AVCaptureDevice.default(.builtInTelephotoCamera, for: .video, position: .back)
        physicalFront = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .front)

        // Probe virtual triple/dual camera ONLY to read the exact factory optical zoom ratio of the Telephoto lens (e.g. 3x vs 5x)!
        if let triple = AVCaptureDevice.default(.builtInTripleCamera, for: .video, position: .back) {
            let switchOvers = triple.virtualDeviceSwitchOverVideoZoomFactors.map { CGFloat($0.doubleValue) }
            let constituents = triple.constituentDevices
            let wideIdx = constituents.firstIndex { $0.deviceType == .builtInWideAngleCamera } ?? 1
            let teleIdx = constituents.firstIndex { $0.deviceType == .builtInTelephotoCamera }
            let wideFactor = (wideIdx > 0 && wideIdx - 1 < switchOvers.count) ? switchOvers[wideIdx - 1] : 2.0
            if let ti = teleIdx, ti > 0, ti - 1 < switchOvers.count {
                let rawRatio = switchOvers[ti - 1] / max(0.5, wideFactor)
                teleOpticalZoom = rawRatio
                if abs(rawRatio - 5.0) < 0.35 {
                    teleOpticalZoom = 5.0
                    teleOpticalMM = 120
                } else if abs(rawRatio - 3.0) < 0.35 {
                    teleOpticalZoom = 3.0
                    teleOpticalMM = 77
                } else if abs(rawRatio - 2.0) < 0.35 {
                    teleOpticalZoom = 2.0
                    teleOpticalMM = 52
                } else {
                    teleOpticalMM = Int((24.0 * rawRatio).rounded())
                }
            }
        } else if let dual = AVCaptureDevice.default(.builtInDualCamera, for: .video, position: .back),
                  let firstSwitch = dual.virtualDeviceSwitchOverVideoZoomFactors.first {
            let ratio = CGFloat(firstSwitch.doubleValue)
            teleOpticalZoom = ratio
            teleOpticalMM = Int((24.0 * ratio).rounded())
        }

        let hasUW = (physicalUW != nil)
        DispatchQueue.main.async {
            self.hasUltraWideMacro = hasUW
        }
        rebuildLensStops(front: false)
    }

    nonisolated private func rebuildLensStops(front: Bool) {
        if front {
            let stops = [LensStop(id: "front_1x", focalMM: 23, displayZoom: 1.0, label: "1", kind: .front)]
            telemetryBox.withLock { $0.zoom = 1.0; $0.focalMM = 23 }
            onMainAsync {
                self.lensStops = stops
                self.activeLensIndex = 0
                self.minDisplayZoom = 1.0
                self.maxDisplayZoom = 4.0
                self.currentZoom = 1.0
                self.currentFocalMM = 23
                self.activePhysicalLensTag = "FRONT"
            }
            return
        }

        var stops: [LensStop] = []
        if physicalUW != nil {
            stops.append(LensStop(id: "uw", focalMM: 13, displayZoom: 0.5, label: ".5", kind: .ultraWide))
        }
        let wideIdx = stops.count
        stops.append(LensStop(id: "wide", focalMM: 24, displayZoom: 1.0, label: "1", kind: .wide))
        stops.append(LensStop(id: "w2x", focalMM: 48, displayZoom: 2.0, label: "2", kind: .wide))
        if physicalTele != nil {
            let lbl = abs(teleOpticalZoom - teleOpticalZoom.rounded()) < 0.05
                ? "\(Int(teleOpticalZoom.rounded()))"
                : String(format: "%.1f", teleOpticalZoom)
            stops.append(LensStop(id: "tele", focalMM: teleOpticalMM, displayZoom: teleOpticalZoom, label: lbl, kind: .telephoto))
        }

        let minZ: CGFloat = physicalUW != nil ? 0.5 : 1.0
        let maxZ: CGFloat = physicalTele != nil ? max(15.0, teleOpticalZoom * 5.0) : 10.0

        telemetryBox.withLock { $0.zoom = 1.0; $0.focalMM = 24 }
        onMainAsync {
            self.lensStops = stops
            self.activeLensIndex = wideIdx
            self.minDisplayZoom = minZ
            self.maxDisplayZoom = maxZ
            self.currentZoom = 1.0
            self.currentFocalMM = 24
        }
    }

    // MARK: - Setup & Permissions

    func start() {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            DispatchQueue.main.async { self.isAuthorized = true }
            configureSession()
            startMotionUpdates()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
                self?.onMainAsync {
                    guard let self = self else { return }
                    self.isAuthorized = granted
                    self.permissionDenied = !granted
                    if granted {
                        self.configureSession()
                        self.startMotionUpdates()
                    }
                }
            }
        default:
            DispatchQueue.main.async { self.permissionDenied = true }
        }
    }

    func stop() {
        cancelAllPendingCaptures(message: "Camera session stopped")
        sessionQueue.async { [weak self] in
            self?.session.stopRunning()
        }
        motionManager.stopDeviceMotionUpdates()
    }

    nonisolated private func cancelAllPendingCaptures(message: String) {
        captureMapLock.lock()
        let entries = Array(pendingCaptures.values)
        pendingCaptures.removeAll()
        captureMapLock.unlock()
        let err = NSError(domain: "XPanLeica", code: 32, userInfo: [NSLocalizedDescriptionKey: message])
        for entry in entries {
            entry.timeoutWork?.cancel()
            entry.imageContinuation?.resume(throwing: err)
            entry.dataContinuation?.resume(throwing: err)
        }
    }

    nonisolated private func tryBeginExclusiveCapture() -> Bool {
        captureMapLock.lock()
        if exclusiveCaptureInFlight {
            captureMapLock.unlock()
            return false
        }
        exclusiveCaptureInFlight = true
        captureMapLock.unlock()
        onMain {
            self.isCapturing = true
        }
        return true
    }

    nonisolated private func endExclusiveCapture() {
        captureMapLock.lock()
        exclusiveCaptureInFlight = false
        captureMapLock.unlock()
        onMain {
            self.isCapturing = false
        }
    }

    private func configureSession() {
        let wantFront = isFrontCamera
        sessionQueue.async { [weak self] in
            guard let self = self else { return }
            self.sessionIsFrontCamera = wantFront
            self.session.beginConfiguration()
            self.session.sessionPreset = .photo

            let targetKind: PhysicalLensKind = wantFront ? .front : .wide
            guard let dev = self.device(for: targetKind),
                  let input = try? AVCaptureDeviceInput(device: dev) else {
                self.session.commitConfiguration()
                return
            }

            if let old = self.videoInput { self.session.removeInput(old) }
            if self.session.canAddInput(input) {
                self.session.addInput(input)
                self.videoInput = input
                self.currentDevice = dev
                self.activePhysicalKind = targetKind
            }

            // Native full-range NV12 YUV -> zero ISP BGRA conversion overhead, 2.5x lower memory bandwidth!
            self.videoOutput.videoSettings = [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
            ]
            self.videoOutput.alwaysDiscardsLateVideoFrames = true
            self.videoOutput.setSampleBufferDelegate(self, queue: self.videoQueue)
            if !self.session.outputs.contains(self.videoOutput), self.session.canAddOutput(self.videoOutput) {
                self.session.addOutput(self.videoOutput)
            }

            if !self.session.outputs.contains(self.photoOutput), self.session.canAddOutput(self.photoOutput) {
                self.session.addOutput(self.photoOutput)
                self.photoOutput.maxPhotoQualityPrioritization = .quality
            }

            self.configurePhotoOutputCapabilities(for: dev)
            self.updateVideoConnections()
            self.session.commitConfiguration()

            // Always engage Continuous AF-C & Continuous AE-C immediately on start!
            self.configureContinuousAutoFocus(on: dev, zoomFactor: 1.0)
            self.installSubjectAreaObserver(for: dev)
            self.rebuildLensStops(front: wantFront)

            let ap = Double(dev.lensAperture)
            self.telemetryBox.withLock { $0.aperture = ap }
            self.onMainAsync {
                self.currentAperture = ap
                self.activePhysicalLensTag = targetKind.rawValue
            }

            if !self.session.isRunning {
                self.session.startRunning()
            }
        }
    }

    /// Unlocks maximum sensor resolution (48MP on Pro wide sensors) + Apple ProRAW & Bayer RAW on the active physical lens.
    nonisolated private func configurePhotoOutputCapabilities(for dev: AVCaptureDevice) {
        let supportedDims = dev.activeFormat.supportedMaxPhotoDimensions
        if let largest = supportedDims.max(by: { Int64($0.width) * Int64($0.height) < Int64($1.width) * Int64($1.height) }) {
            photoOutput.maxPhotoDimensions = largest
            maxSupportedPhotoDims = largest
            // Standard fast dimension (~12MP) for everyday ISP / burst speed
            if let std = supportedDims.min(by: { Int64($0.width) * Int64($0.height) < Int64($1.width) * Int64($1.height) }) {
                standardPhotoDims = std
            } else {
                standardPhotoDims = largest
            }
            let mp = Int((Double(largest.width) * Double(largest.height) / 1_000_000.0).rounded())
            onMainAsync { self.activeMaxPhotoMP = mp }
        }
        if photoOutput.isAppleProRAWSupported {
            photoOutput.isAppleProRAWEnabled = true
        }
        let rawTypes = photoOutput.availableRawPhotoPixelFormatTypes
        let hasAnyRaw = !rawTypes.isEmpty
        let hasProRaw = rawTypes.contains { AVCapturePhotoOutput.isAppleProRAWPixelFormat($0) }
        onMainAsync {
            self.rawAvailableOnActiveLens = hasAnyRaw
            self.proRawAvailableOnActiveLens = hasProRaw
        }
    }

    nonisolated private func device(for kind: PhysicalLensKind) -> AVCaptureDevice? {
        switch kind {
        case .ultraWide, .macro: return physicalUW ?? physicalWide
        case .wide: return physicalWide
        case .telephoto: return physicalTele ?? physicalWide
        case .front: return physicalFront
        }
    }

    /// Configures AF-C + AE-C + smooth autofocus + high frame rate on the active physical device.
    nonisolated private func configureContinuousAutoFocus(on dev: AVCaptureDevice, zoomFactor: CGFloat) {
        try? dev.lockForConfiguration()
        // Prefer smooth high frame rate (up to 60fps if supported by the active photo format)
        if let maxRange = dev.activeFormat.videoSupportedFrameRateRanges.max(by: { $0.maxFrameRate < $1.maxFrameRate }) {
            let targetFps = min(60.0, maxRange.maxFrameRate)
            if targetFps >= 30.0 {
                let minDur = CMTime(value: 1, timescale: CMTimeScale(targetFps))
                dev.activeVideoMinFrameDuration = minDur
            }
        }
        if dev.isFocusModeSupported(.continuousAutoFocus) {
            dev.focusMode = .continuousAutoFocus
        }
        if dev.isSmoothAutoFocusSupported {
            dev.isSmoothAutoFocusEnabled = true
        }
        if dev.isAutoFocusRangeRestrictionSupported {
            dev.autoFocusRangeRestriction = (activePhysicalKind == .macro) ? .near : .none
        }
        if dev.isExposureModeSupported(.continuousAutoExposure) {
            dev.exposureMode = .continuousAutoExposure
        }
        if dev.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) {
            dev.whiteBalanceMode = .continuousAutoWhiteBalance
        }
        dev.isSubjectAreaChangeMonitoringEnabled = true
        let safeZoom = max(dev.minAvailableVideoZoomFactor, min(dev.maxAvailableVideoZoomFactor, zoomFactor))
        if dev.isRampingVideoZoom { dev.cancelVideoZoomRamp() }
        dev.videoZoomFactor = safeZoom
        dev.unlockForConfiguration()

        sessionIsAeAfLocked = false
        sessionIsTapFocusActive = false
        pendingAeAfHardLock = false
        let ap = Double(dev.lensAperture)
        telemetryBox.withLock { $0.aperture = ap }
        onMainAsync {
            self.isAeAfLocked = false
            self.isTapFocusActive = false
            self.currentAperture = ap
        }
    }

    nonisolated private func installSubjectAreaObserver(for dev: AVCaptureDevice) {
        if let old = subjectChangeObserver {
            NotificationCenter.default.removeObserver(old)
            subjectChangeObserver = nil
        }
        focusAdjustingObserver?.invalidate()
        focusAdjustingObserver = nil

        focusAdjustingObserver = dev.observe(\.isAdjustingFocus, options: [.new]) { [weak self] device, _ in
            guard let self = self else { return }
            let adjusting = device.isAdjustingFocus
            self.onMainAsync {
                self.isAdjustingFocus = adjusting
            }
            if !adjusting {
                self.sessionQueue.async { [weak self] in
                    self?.handleFocusHardwareSettled(for: device)
                }
            }
        }

        subjectChangeObserver = NotificationCenter.default.addObserver(
            forName: AVCaptureDevice.subjectAreaDidChangeNotification,
            object: dev,
            queue: nil
        ) { [weak self] _ in
            guard let self = self else { return }
            self.sessionQueue.async { [weak self] in
                guard let self = self else { return }
                // Ignore spurious subjectAreaDidChange notifications fired while the lens or AE is still settling!
                // Read sessionQueue-confined focus/lock state exclusively (H-N3).
                let now = CFAbsoluteTimeGetCurrent()
                guard !self.sessionIsAeAfLocked,
                      self.sessionIsTapFocusActive,
                      now >= self.tapFocusGraceUntil,
                      !(self.currentDevice?.isAdjustingFocus ?? false) else { return }
                self.resumeContinuousAF()
            }
        }
    }

    nonisolated private func updateVideoConnections() {
        if let conn = videoOutput.connection(with: .video) {
            if conn.isVideoRotationAngleSupported(90) {
                conn.videoRotationAngle = 90
            }
            conn.isVideoMirrored = sessionIsFrontCamera
        }
        if let pConn = photoOutput.connection(with: .video) {
            if pConn.isVideoRotationAngleSupported(90) {
                pConn.videoRotationAngle = 90
            }
            pConn.isVideoMirrored = sessionIsFrontCamera
        }
    }

    // MARK: - Motion / Spirit Level (Updates Isolated SpiritLevelState ONLY!)

    private func startMotionUpdates() {
        guard motionManager.isDeviceMotionAvailable else { return }
        motionManager.deviceMotionUpdateInterval = 1.0 / 24.0
        motionManager.startDeviceMotionUpdates(to: .main) { [weak self] motion, _ in
            dispatchPrecondition(condition: .onQueue(.main))
            guard let self = self, let m = motion else { return }
            let gx = m.gravity.x
            let gy = m.gravity.y
            let gz = m.gravity.z
            let roll = atan2(gx, -gy) * 180.0 / .pi
            let pitch = atan2(gz, sqrt(gx * gx + gy * gy)) * 180.0 / .pi
            let rotRate = sqrt(
                m.rotationRate.x * m.rotationRate.x +
                m.rotationRate.y * m.rotationRate.y +
                m.rotationRate.z * m.rotationRate.z
            )
            // Compiler-enforced @MainActor update on SpiritLevelState (OperationQueue.main guarantees main thread)
            MainActor.assumeIsolated {
                self.levelState.update(roll: roll, pitch: pitch, isTripodSteady: rotRate < 0.035)
            }
        }
    }

    // MARK: - Physical Lens Switching (FORCED Telephoto + Manual Macro Control!)

    func toggleMacroMode() {
        guard !isFrontCamera && hasUltraWideMacro else { return }
        let next = !macroModeEnabled
        AudioHapticsEngine.shared.playFilterTick()
        DispatchQueue.main.async {
            self.macroModeEnabled = next
        }
        if next {
            // Switch directly to physical Ultra-Wide Macro lens at 2.0x crop (~24mm close-focus framing!)
            telemetryBox.withLock { $0.zoom = 1.0; $0.focalMM = 24 }
            DispatchQueue.main.async {
                self.currentZoom = 1.0
                self.currentFocalMM = 24
                self.activePhysicalLensTag = "MACRO"
            }
            sessionQueue.async { [weak self] in
                guard let self = self else { return }
                self.switchPhysicalLens(to: .macro, localZoom: 2.0)
            }
        } else {
            // Return cleanly to physical Wide lens at 1.0x
            let wideIdx = lensStops.firstIndex(where: { $0.id == "wide" }) ?? 0
            selectLens(index: wideIdx)
        }
    }

    func selectLens(index: Int) {
        guard index >= 0 && index < lensStops.count else { return }
        let stop = lensStops[index]
        let useShutterFX = AppSettings.shared.lensSwitchFX == .shutterClose

        telemetryBox.withLock { $0.zoom = stop.displayZoom; $0.focalMM = stop.focalMM }
        DispatchQueue.main.async {
            if self.macroModeEnabled { self.macroModeEnabled = false }
            self.activeLensIndex = index
            self.currentZoom = stop.displayZoom
            self.currentFocalMM = stop.focalMM
            self.activePhysicalLensTag = stop.kind.rawValue
            if useShutterFX {
                AudioHapticsEngine.shared.playLensShutterClose()
                self.lensCurtainClosed = true
            }
        }

        sessionQueue.async { [weak self] in
            guard let self = self else { return }
            let localZoom = self.localDeviceZoom(for: stop.displayZoom, kind: stop.kind)
            self.switchPhysicalLens(to: stop.kind, localZoom: localZoom)

            if useShutterFX {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.14) {
                    MainActor.assumeIsolated {
                        AudioHapticsEngine.shared.playLensShutterOpen()
                        self.lensCurtainClosed = false
                    }
                }
            }
        }
    }

    /// Computes which physical sensor owns a given displayZoom (with zero fallback on Telephoto & zero auto-macro!).
    nonisolated private func targetPhysicalKind(for displayZoom: CGFloat, isFront: Bool, isMacro: Bool) -> PhysicalLensKind {
        if isFront { return .front }
        if isMacro && physicalUW != nil { return .macro }

        // Hysteresis prevents rapid switching right at optical boundaries
        if physicalTele != nil {
            let enterTele = teleOpticalZoom * 0.96
            let exitTele = teleOpticalZoom * 0.90
            if activePhysicalKind == .telephoto {
                if displayZoom >= exitTele { return .telephoto }
            } else if displayZoom >= enterTele {
                return .telephoto
            }
        }

        if physicalUW != nil {
            let enterUW: CGFloat = 0.94
            let exitUW: CGFloat = 0.99
            if activePhysicalKind == .ultraWide {
                if displayZoom < exitUW { return .ultraWide }
            } else if displayZoom < enterUW {
                return .ultraWide
            }
        }

        return .wide
    }

    nonisolated private func localDeviceZoom(for displayZoom: CGFloat, kind: PhysicalLensKind) -> CGFloat {
        switch kind {
        case .ultraWide:
            return max(1.0, displayZoom / 0.5)
        case .macro:
            // Macro runs on UW sensor: display 1.0x = 2.0x UW crop (~24mm close-up)
            return max(1.0, min(6.0, displayZoom * 2.0))
        case .wide:
            return max(1.0, displayZoom)
        case .telephoto:
            // FORCED physical Telephoto: native 1.0x on tele hardware = teleOpticalZoom (3x 77mm or 5x 120mm)
            return max(1.0, displayZoom / max(1.0, teleOpticalZoom))
        case .front:
            return max(1.0, displayZoom)
        }
    }

    nonisolated private func switchPhysicalLens(to kind: PhysicalLensKind, localZoom: CGFloat) {
        guard let targetDev = device(for: kind) else { return }

        if currentDevice?.uniqueID == targetDev.uniqueID && activePhysicalKind == kind {
            // Already on the right physical sensor — just update zoom smoothly!
            applyLocalZoomOnly(localZoom, on: targetDev)
            return
        }

        activePhysicalKind = kind
        if currentDevice?.uniqueID != targetDev.uniqueID {
            session.beginConfiguration()
            if let old = videoInput { session.removeInput(old) }
            if let newIn = try? AVCaptureDeviceInput(device: targetDev), session.canAddInput(newIn) {
                session.addInput(newIn)
                videoInput = newIn
                currentDevice = targetDev
            }
            configurePhotoOutputCapabilities(for: targetDev)
            updateVideoConnections()
            session.commitConfiguration()
            installSubjectAreaObserver(for: targetDev)
        }

        configureContinuousAutoFocus(on: targetDev, zoomFactor: localZoom)
        onMainAsync {
            self.activePhysicalLensTag = kind.rawValue
        }
    }

    nonisolated private func applyLocalZoomOnly(_ localZoom: CGFloat, on dev: AVCaptureDevice) {
        let safe = max(dev.minAvailableVideoZoomFactor, min(dev.maxAvailableVideoZoomFactor, localZoom))
        try? dev.lockForConfiguration()
        if dev.isRampingVideoZoom { dev.cancelVideoZoomRamp() }
        dev.videoZoomFactor = safe
        dev.unlockForConfiguration()
    }

    func toggleFrontBack() {
        isFrontCamera.toggle()
        if isFrontCamera { macroModeEnabled = false }
        AudioHapticsEngine.shared.playFilterTick()
        configureSession()
    }

    /// Continuous zoom driven by pinch or semicircle curved arc zoom wheel!
    func setContinuousZoom(_ displayZoom: CGFloat) {
        let minZ: CGFloat = macroModeEnabled ? 0.5 : minDisplayZoom
        let maxZ: CGFloat = macroModeEnabled ? 3.0 : maxDisplayZoom
        let clampedDisp = max(minZ, min(maxZ, displayZoom))
        let focalMM = max(13, Int((24.0 * clampedDisp).rounded()))

        // Update closest pill highlight
        var closestIdx = activeLensIndex
        var bestDist = CGFloat.greatestFiniteMagnitude
        for (i, st) in lensStops.enumerated() {
            let d = abs(st.displayZoom - clampedDisp)
            if d < bestDist { bestDist = d; closestIdx = i }
        }

        let isFrontSnap = isFrontCamera
        let isMacroSnap = macroModeEnabled
        let targetKind = targetPhysicalKind(for: clampedDisp, isFront: isFrontSnap, isMacro: isMacroSnap)
        telemetryBox.withLock { $0.zoom = clampedDisp; $0.focalMM = focalMM }
        DispatchQueue.main.async {
            self.currentZoom = clampedDisp
            self.currentFocalMM = focalMM
            self.activePhysicalLensTag = targetKind.rawValue
            if !self.macroModeEnabled && closestIdx != self.activeLensIndex {
                self.activeLensIndex = closestIdx
            }
        }

        sessionQueue.async { [weak self] in
            guard let self = self else { return }
            let kind = self.targetPhysicalKind(for: clampedDisp, isFront: isFrontSnap, isMacro: isMacroSnap)
            let localZ = self.localDeviceZoom(for: clampedDisp, kind: kind)
            self.switchPhysicalLens(to: kind, localZoom: localZ)
        }
    }

    func cycleFlash() {
        let nextFlash = (flashMode + 1) % 3
        flashMode = nextFlash
        AudioHapticsEngine.shared.playFilterTick()
        sessionQueue.async { [weak self] in
            guard let self = self else { return }
            self.sessionFlashMode = nextFlash
            guard let dev = self.currentDevice, dev.hasTorch else { return }
            try? dev.lockForConfiguration()
            dev.torchMode = (nextFlash == 2) ? .on : .off
            dev.unlockForConfiguration()
        }
    }

    // MARK: - Focus & Exposure: Accurate Aspect-Fill + 90° Sensor Mapping, KVO Hardware Lock & Continuous AF-C

    /// Converts a touch point in the portrait viewfinder (which aspect-fills the 3:4 camera buffer)
    /// into native `AVCaptureDevice` landscape-right sensor coordinates `[0,1]x[0,1]`.
    nonisolated static func convertViewfinderPointToSensorPoint(
        point: CGPoint,
        viewSize: CGSize,
        frameAspect: CGFloat,
        isFrontCamera: Bool
    ) -> CGPoint {
        let vw = max(1.0, viewSize.width)
        let vh = max(1.0, viewSize.height)
        let u = max(0.0, min(1.0, point.x / vw))
        let v = max(0.0, min(1.0, point.y / vh))

        let vfAspect = vw / vh
        let fAspect = max(0.2, frameAspect)

        // Undo FastMetalPreviewView aspect-fill center crop
        let uFrame: CGFloat
        let vFrame: CGFloat
        if vfAspect > fAspect {
            let visibleHFrac = fAspect / vfAspect
            uFrame = u
            vFrame = 0.5 + (v - 0.5) * visibleHFrac
        } else {
            let visibleWFrac = vfAspect / fAspect
            uFrame = 0.5 + (u - 0.5) * visibleWFrac
            vFrame = v
        }

        // Convert upright portrait frame (videoRotationAngle = 90 CW) to landscape-right sensor coordinates:
        // Back camera: portrait top (v=0) -> sensor x=0; portrait left (u=0) -> sensor y=1
        // Front camera (mirrored horizontally): portrait left (u=0) -> sensor y=0
        let sx = max(0.02, min(0.98, vFrame))
        let sy = max(0.02, min(0.98, isFrontCamera ? uFrame : (1.0 - uFrame)))
        return CGPoint(x: sx, y: sy)
    }

    nonisolated private func handleFocusHardwareSettled(for dev: AVCaptureDevice) {
        dispatchPrecondition(condition: .onQueue(sessionQueue))
        guard currentDevice?.uniqueID == dev.uniqueID else { return }
        guard sessionIsTapFocusActive else { return }
        let gen = focusGeneration

        if pendingAeAfHardLock {
            pendingAeAfHardLock = false
            focusSettleTimeoutWork?.cancel()
            try? dev.lockForConfiguration()
            if dev.isFocusModeSupported(.locked) { dev.focusMode = .locked }
            if !isManualExposureActive && dev.isExposureModeSupported(.locked) { dev.exposureMode = .locked }
            dev.isSubjectAreaChangeMonitoringEnabled = false
            dev.unlockForConfiguration()
            onMainAsync {
                self.tapFocusSettled = true
                self.isAdjustingFocus = false
                AudioHapticsEngine.shared.hapticHeavy()
                AudioHapticsEngine.shared.playFocusLock()
            }
            return
        }

        guard !sessionIsAeAfLocked else { return }
        // Real hardware focus finished! Play subtle lock feedback and arm scene-change monitoring after a grace window
        // so normal hand micro-tremor or AE settling never kicks focus back to center.
        tapFocusGraceUntil = CFAbsoluteTimeGetCurrent() + 1.0
        onMainAsync {
            if !self.tapFocusSettled {
                self.tapFocusSettled = true
                self.isAdjustingFocus = false
                AudioHapticsEngine.shared.playFocusLock()
            }
        }

        let monitorWork = DispatchWorkItem { [weak self] in
            guard let self = self, self.focusGeneration == gen, !self.sessionIsAeAfLocked, self.sessionIsTapFocusActive,
                  let d = self.currentDevice else { return }
            try? d.lockForConfiguration()
            d.isSubjectAreaChangeMonitoringEnabled = true
            d.unlockForConfiguration()
        }
        tapFocusResumeWork?.cancel()
        tapFocusResumeWork = monitorWork
        sessionQueue.asyncAfter(deadline: .now() + 1.0, execute: monitorWork)
    }

    /// Bounded retry for AE/AF hard-lock (H-N2): waits for `!isAdjustingFocus` (re-checking every 0.20s up to `deadline`).
    nonisolated private func scheduleAeAfHardLockCheck(generation gen: Int, delay: TimeInterval, deadline: CFAbsoluteTime) {
        dispatchPrecondition(condition: .onQueue(sessionQueue))
        let work = DispatchWorkItem { [weak self] in
            guard let self = self, self.focusGeneration == gen, self.pendingAeAfHardLock,
                  let d = self.currentDevice else { return }
            if !d.isAdjustingFocus || CFAbsoluteTimeGetCurrent() >= deadline {
                self.handleFocusHardwareSettled(for: d)
            } else {
                self.scheduleAeAfHardLockCheck(generation: gen, delay: 0.20, deadline: deadline)
            }
        }
        focusSettleTimeoutWork?.cancel()
        focusSettleTimeoutWork = work
        sessionQueue.asyncAfter(deadline: .now() + delay, execute: work)
    }

    /// Single tap: maps exact viewfinder touch through aspect-fill crop + 90° sensor orientation,
    /// drives real single-shot AF + AE metering at that point, and holds focus until scene genuinely moves!
    func tapToFocus(at viewPoint: CGPoint, in viewSize: CGSize) {
        latestPreviewLock.lock()
        let fAspect = latestFrameAspect
        latestPreviewLock.unlock()
        let sensorPt = Self.convertViewfinderPointToSensorPoint(
            point: viewPoint,
            viewSize: viewSize,
            frameAspect: fAspect,
            isFrontCamera: isFrontCamera
        )

        let updateUI = {
            self.isAeAfLocked = false
            self.isTapFocusActive = true
            self.tapFocusSettled = false
            self.isAdjustingFocus = true
        }
        if Thread.isMainThread { updateUI() } else { DispatchQueue.main.async(execute: updateUI) }

        sessionQueue.async { [weak self] in
            guard let self = self, let dev = self.currentDevice else { return }
            self.focusGeneration += 1
            let gen = self.focusGeneration
            self.tapFocusResumeWork?.cancel()
            self.focusSettleTimeoutWork?.cancel()
            self.pendingAeAfHardLock = false
            self.sessionIsAeAfLocked = false
            self.sessionIsTapFocusActive = true
            self.tapFocusGraceUntil = CFAbsoluteTimeGetCurrent() + 1.8

            try? dev.lockForConfiguration()
            // CRITICAL: Disable subject-area monitoring BEFORE driving focus/exposure so the focus shift
            // itself cannot fire subjectAreaDidChangeNotification and snap AF back to center!
            dev.isSubjectAreaChangeMonitoringEnabled = false
            if dev.isFocusPointOfInterestSupported {
                dev.focusPointOfInterest = sensorPt
                if dev.isFocusModeSupported(.autoFocus) {
                    dev.focusMode = .autoFocus
                } else if dev.isFocusModeSupported(.continuousAutoFocus) {
                    dev.focusMode = .continuousAutoFocus
                }
            }
            if !self.isManualExposureActive && dev.isExposurePointOfInterestSupported {
                dev.exposurePointOfInterest = sensorPt
                if dev.isExposureModeSupported(.autoExpose) {
                    dev.exposureMode = .autoExpose
                } else if dev.isExposureModeSupported(.continuousAutoExposure) {
                    dev.exposureMode = .continuousAutoExposure
                }
            }
            dev.unlockForConfiguration()

            // Safety fallback if lens is already exactly in focus or fixed-focus (so KVO won't fire true->false)
            let settleWork = DispatchWorkItem { [weak self] in
                guard let self = self, self.focusGeneration == gen, let d = self.currentDevice else { return }
                if !d.isAdjustingFocus {
                    self.handleFocusHardwareSettled(for: d)
                }
            }
            self.focusSettleTimeoutWork = settleWork
            self.sessionQueue.asyncAfter(deadline: .now() + 0.55, execute: settleWork)
        }
    }

    /// Tap-and-hold: focuses & meters at exact tapped sensor point, waits for hardware AF convergence, then hard-locks AF + AE!
    func lockAeAf(at viewPoint: CGPoint, in viewSize: CGSize) {
        latestPreviewLock.lock()
        let fAspect = latestFrameAspect
        latestPreviewLock.unlock()
        let sensorPt = Self.convertViewfinderPointToSensorPoint(
            point: viewPoint,
            viewSize: viewSize,
            frameAspect: fAspect,
            isFrontCamera: isFrontCamera
        )

        // Update UI lock flag synchronously on MainThread so a trailing tap can never undo the lock (C-T2)!
        let updateUI = {
            self.isAeAfLocked = true
            self.isTapFocusActive = true
            self.tapFocusSettled = false
            self.isAdjustingFocus = true
        }
        if Thread.isMainThread { updateUI() } else { DispatchQueue.main.async(execute: updateUI) }

        sessionQueue.async { [weak self] in
            guard let self = self, let dev = self.currentDevice else { return }
            self.focusGeneration += 1
            let gen = self.focusGeneration
            self.tapFocusResumeWork?.cancel()
            self.focusSettleTimeoutWork?.cancel()
            self.pendingAeAfHardLock = true
            self.sessionIsAeAfLocked = true
            self.sessionIsTapFocusActive = true
            self.tapFocusGraceUntil = .greatestFiniteMagnitude

            try? dev.lockForConfiguration()
            dev.isSubjectAreaChangeMonitoringEnabled = false
            if dev.isFocusPointOfInterestSupported {
                dev.focusPointOfInterest = sensorPt
                if dev.isFocusModeSupported(.autoFocus) {
                    dev.focusMode = .autoFocus
                }
            }
            if !self.isManualExposureActive && dev.isExposurePointOfInterestSupported {
                dev.exposurePointOfInterest = sensorPt
                if dev.isExposureModeSupported(.autoExpose) {
                    dev.exposureMode = .autoExpose
                }
            }
            dev.unlockForConfiguration()

            // Gate hard-lock on `!isAdjustingFocus` with bounded retry up to 2.0s max (H-N2)
            let deadline = CFAbsoluteTimeGetCurrent() + 2.0
            self.scheduleAeAfHardLockCheck(generation: gen, delay: 0.55, deadline: deadline)
        }
    }

    /// Unlocks AE/AF Lock and immediately engages full-scene continuous AF-C & AE-C!
    nonisolated func resumeContinuousAF() {
        onMain {
            self.isAeAfLocked = false
            self.isTapFocusActive = false
            self.tapFocusSettled = false
            self.isAdjustingFocus = false
        }

        sessionQueue.async { [weak self] in
            guard let self = self, let dev = self.currentDevice else { return }
            self.focusGeneration += 1
            self.tapFocusResumeWork?.cancel()
            self.focusSettleTimeoutWork?.cancel()
            self.pendingAeAfHardLock = false
            self.sessionIsAeAfLocked = false
            self.sessionIsTapFocusActive = false
            self.tapFocusGraceUntil = 0

            try? dev.lockForConfiguration()
            let center = CGPoint(x: 0.5, y: 0.5)
            if dev.isFocusPointOfInterestSupported {
                dev.focusPointOfInterest = center
            }
            if dev.isFocusModeSupported(.continuousAutoFocus) {
                dev.focusMode = .continuousAutoFocus
            }
            if !self.isManualExposureActive {
                if dev.isExposurePointOfInterestSupported {
                    dev.exposurePointOfInterest = center
                }
                if dev.isExposureModeSupported(.continuousAutoExposure) {
                    dev.exposureMode = .continuousAutoExposure
                }
            }
            dev.isSubjectAreaChangeMonitoringEnabled = true
            dev.unlockForConfiguration()
        }
    }

    func applyManualParams(_ manual: ManualCamParams) {
        sessionQueue.async { [weak self] in
            guard let self = self, let dev = self.currentDevice else { return }
            try? dev.lockForConfiguration()

            if manual.shutterIndex > 0 || manual.isoIndex > 0 {
                self.isManualExposureActive = true
                let isoVal: Float
                if manual.isoIndex > 0 && manual.isoIndex < ManualCamParams.isoSteps.count {
                    isoVal = max(dev.activeFormat.minISO, min(dev.activeFormat.maxISO, ManualCamParams.isoSteps[manual.isoIndex].value))
                } else {
                    isoVal = dev.iso
                }
                let dur: CMTime
                if manual.shutterIndex > 0 && manual.shutterIndex < ManualCamParams.shutterSpeeds.count {
                    let sec = ManualCamParams.shutterSpeeds[manual.shutterIndex].seconds
                    let minS = CMTimeGetSeconds(dev.activeFormat.minExposureDuration)
                    let maxS = min(0.5, CMTimeGetSeconds(dev.activeFormat.maxExposureDuration))
                    dur = CMTimeMakeWithSeconds(max(minS, min(maxS, sec)), preferredTimescale: 1_000_000)
                } else {
                    dur = dev.exposureDuration
                }
                if dev.isExposureModeSupported(.custom) {
                    dev.setExposureModeCustom(duration: dur, iso: isoVal, completionHandler: nil)
                }
            } else {
                let wasManual = self.isManualExposureActive
                self.isManualExposureActive = false
                // Never override an active AE/AF lock when exiting manual exposure or adjusting EV/WB (H-N3 / Medium)!
                if !self.sessionIsAeAfLocked && (wasManual || !self.sessionIsTapFocusActive) && dev.isExposureModeSupported(.continuousAutoExposure) {
                    dev.exposureMode = .continuousAutoExposure
                }
                let clampedEV = max(dev.minExposureTargetBias, min(dev.maxExposureTargetBias, manual.ev))
                dev.setExposureTargetBias(clampedEV, completionHandler: nil)
            }

            if manual.wbPreset == 0 {
                if dev.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) {
                    dev.whiteBalanceMode = .continuousAutoWhiteBalance
                }
            } else if manual.wbPreset < ManualCamParams.wbPresets.count, dev.isLockingWhiteBalanceWithCustomDeviceGainsSupported {
                let p = ManualCamParams.wbPresets[manual.wbPreset]
                let tempTint = AVCaptureDevice.WhiteBalanceTemperatureAndTintValues(temperature: p.kelvin, tint: p.tint)
                var gains = dev.deviceWhiteBalanceGains(for: tempTint)
                let maxGain = dev.maxWhiteBalanceGain
                gains.redGain = max(1, min(maxGain, gains.redGain))
                gains.greenGain = max(1, min(maxGain, gains.greenGain))
                gains.blueGain = max(1, min(maxGain, gains.blueGain))
                dev.setWhiteBalanceModeLocked(with: gains, completionHandler: nil)
            }

            if manual.manualFocus < 0 {
                // Never clobber an active Tap-to-Focus or AE/AF Lock when the user adjusts EV/WB sliders!
                if !self.sessionIsAeAfLocked && !self.sessionIsTapFocusActive && dev.isFocusModeSupported(.continuousAutoFocus) {
                    dev.focusMode = .continuousAutoFocus
                }
            } else if !self.sessionIsAeAfLocked && dev.isLockingFocusWithCustomLensPositionSupported {
                self.sessionIsTapFocusActive = false
                self.onMainAsync { self.isTapFocusActive = false }
                dev.setFocusModeLocked(lensPosition: max(0, min(1, manual.manualFocus)), completionHandler: nil)
            }

            dev.unlockForConfiguration()
        }
    }

    func hardwareReport() -> String {
        let ver = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.3"
        let bld = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "4"
        var lines: [String] = []
        lines.append("XPan Leica iOS: v\(ver) (Build \(bld))")
        lines.append("Device: \(ExifMetadata.readableHardwareModel())")
        lines.append("iOS: \(UIDevice.current.systemVersion)")
        lines.append("Lens Switching: Direct Physical Sensor Lock (Forced Optical Telephoto + Manual Macro)")
        lines.append("Physical Sensors: UW=\(physicalUW != nil ? "Yes" : "No") · Wide=\(physicalWide != nil ? "Yes" : "No") · Tele=\(physicalTele != nil ? "\(teleOpticalMM)mm (\(String(format: "%.0f×", teleOpticalZoom)))" : "No")")
        lines.append("Active Lens: \(activePhysicalLensTag) · AF: \(isAeAfLocked ? "AE/AF LOCK" : "AF-C Continuous")")
        if let dev = currentDevice {
            lines.append(String(format: "Sensor: %@ · f/%.1f · ISO %.0f–%.0f", dev.localizedName, dev.lensAperture, dev.activeFormat.minISO, dev.activeFormat.maxISO))
            lines.append("Max Photo Resolution: \(maxSupportedPhotoDims.width)×\(maxSupportedPhotoDims.height) (~\(activeMaxPhotoMP)MP)")
            lines.append("RAW DNG: \(rawAvailableOnActiveLens ? "Yes" : "No") · Apple ProRAW: \(proRawAvailableOnActiveLens ? "Yes" : "No")")
        }
        lines.append("Normal Capture Engine: \(AppSettings.shared.normalAlgo.label)")
        lines.append("Leica Neural Engine: m9_distill MPSGraph (\(LeicaApkEngine.shared.isNeuralModelReady ? "Loaded 655KB" : "Unavailable")) + FilmInput + B43Tone + MadridShader")
        lines.append("Preview Pipeline: NV12 Full-Range -> Off-Main-Thread CAMetalLayer (<=1080px)")
        lines.append("LUT Catalog: \(LutCatalog.shared.all().count) built-in & custom filters (leica.apk CV-Style)")
        return lines.joined(separator: "\n")
    }

    // MARK: - Main Capture Dispatcher & Hold-to-Burst

    func triggerCapture(mode: CaptureMode) {
        if nightActive { finishNightCapture(); return }
        if isLongExposureActive() { finishLongExposure(); return }

        switch mode {
        case .fast:
            captureSingle(fastMode: true, mode: .fast, isBurst: false)
        case .normal:
            captureSingle(fastMode: false, mode: .normal, isBurst: false)
        case .night:
            guard !isCapturing && currentInFlightSingles() == 0 else { return }
            startNightCapture()
        case .longExp:
            guard !isCapturing && currentInFlightSingles() == 0 else { return }
            startLongExposure()
        case .doubleExp:
            guard !isCapturing && currentInFlightSingles() == 0 else { return }
            captureDoubleExposureStep()
        case .hq:
            guard !isCapturing && currentInFlightSingles() == 0 else { return }
            captureMultiFrame(count: renderParams.body.isXPan ? 5 : 4, mode: .hq)
        case .hqRaw:
            guard !isCapturing && currentInFlightSingles() == 0 else { return }
            captureMultiFrame(count: 3, mode: .hqRaw)
        case .up:
            guard !isCapturing && currentInFlightSingles() == 0 else { return }
            // Ultra Pixel uses high-resolution multi-frame buffers: disable background queue overlap so it never OOMs!
            if totalPendingCount() > 0 {
                DispatchQueue.main.async {
                    self.lastErrorToast = "Finishing queued photos — tap Ultra Pixel again in a moment"
                }
                return
            }
            // Native 48MP Pro sensors fuse 4 aligned full-res frames synchronously; 12MP sensors run 5-frame 1.8x super-res!
            captureMultiFrame(count: activeMaxPhotoMP >= 40 ? 4 : 5, mode: .up)
        }
    }

    func startBurstCapture(mode: CaptureMode) {
        guard mode == .normal || mode == .fast else {
            triggerCapture(mode: mode)
            return
        }
        guard !isCapturing else { return }
        stopBurstCapture()

        let algo: NormalAlgo = (mode == .fast) ? .hardwareIsp : AppSettings.shared.normalAlgo
        let wantsRaw = (algo == .rawHdr || algo == .processZero || AppSettings.shared.saveRawDng)
        let intervalNs: UInt64 = wantsRaw ? 420_000_000 : 280_000_000

        jobQueueLock.withLock { developSessionToken += 1 }

        DispatchQueue.main.async {
            self.developPhase = 0
            self.frozenFrame = nil
            self.isBurstCapturing = true
            self.burstShotCount = 0
        }

        burstTask = Task { [weak self] in
            guard let self = self else { return }
            var fired = 0
            while !Task.isCancelled {
                let queued = self.totalPendingCount()
                let maxDepth = wantsRaw ? 8 : 14
                if queued >= maxDepth || self.isCapturing {
                    break
                }
                fired += 1
                let countSnapshot = fired
                await MainActor.run {
                    self.burstShotCount = countSnapshot
                }
                self.captureSingle(fastMode: mode == .fast, mode: mode, isBurst: true)
                try? await Task.sleep(nanoseconds: intervalNs)
            }
            await MainActor.run {
                self.isBurstCapturing = false
            }
        }
    }

    func stopBurstCapture() {
        burstTask?.cancel()
        burstTask = nil
        DispatchQueue.main.async {
            self.isBurstCapturing = false
            self.burstShotCount = 0
        }
    }

    nonisolated private func currentInFlightSingles() -> Int {
        captureMapLock.lock()
        defer { captureMapLock.unlock() }
        return inFlightSingleCaptures
    }

    nonisolated private func totalPendingCount() -> Int {
        captureMapLock.lock()
        let inFlight = inFlightSingleCaptures + (exclusiveCaptureInFlight ? 1 : 0)
        captureMapLock.unlock()
        jobQueueLock.lock()
        let queued = queuedJobs.count + (isProcessingWorkerActive ? 1 : 0)
        jobQueueLock.unlock()
        return inFlight + queued
    }

    nonisolated private func refreshQueueCountUI() {
        captureMapLock.lock()
        let inFlight = inFlightSingleCaptures
        captureMapLock.unlock()
        jobQueueLock.lock()
        let queued = queuedJobs.count + (isProcessingWorkerActive ? 1 : 0)
        jobQueueLock.unlock()
        let total = inFlight + queued
        onMainAsync {
            self.processingQueueCount = total
        }
    }

    nonisolated private func enqueueProcessingJob(_ job: QueuedPhotoJob) {
        var shouldStartWorker = false
        jobQueueLock.lock()
        queuedJobs.append(job)
        if !isProcessingWorkerActive {
            isProcessingWorkerActive = true
            shouldStartWorker = true
        }
        jobQueueLock.unlock()

        refreshQueueCountUI()

        if shouldStartWorker {
            beginQueueBackgroundTask()
            Task.detached(priority: .userInitiated) { [weak self] in
                await self?.runProcessingQueueLoop()
            }
        }
    }

    nonisolated private func beginQueueBackgroundTask() {
        onMainAsync { [weak self] in
            guard let self = self, self.backgroundTaskID == .invalid else { return }
            self.backgroundTaskID = UIApplication.shared.beginBackgroundTask(withName: "XPanLeicaPhotoQueue") { [weak self] in
                guard let self = self else { return }
                self.onMain {
                    if self.backgroundTaskID != .invalid {
                        UIApplication.shared.endBackgroundTask(self.backgroundTaskID)
                        self.backgroundTaskID = .invalid
                    }
                }
            }
        }
    }

    nonisolated private func endQueueBackgroundTask() {
        onMainAsync { [weak self] in
            guard let self = self, self.backgroundTaskID != .invalid else { return }
            UIApplication.shared.endBackgroundTask(self.backgroundTaskID)
            self.backgroundTaskID = .invalid
        }
    }

    nonisolated private func popNextProcessingJob() -> QueuedPhotoJob? {
        jobQueueLock.withLock {
            if queuedJobs.isEmpty {
                isProcessingWorkerActive = false
                return nil
            }
            return queuedJobs.removeFirst()
        }
    }

    nonisolated private func decrementInFlightSingles() {
        captureMapLock.withLock {
            inFlightSingleCaptures = max(0, inFlightSingleCaptures - 1)
        }
        refreshQueueCountUI()
    }

    nonisolated private func runProcessingQueueLoop() async {
        while true {
            guard let job = popNextProcessingJob() else {
                refreshQueueCountUI()
                endQueueBackgroundTask()
                return
            }

            refreshQueueCountUI()

            switch job {
            case let .single(img, exif, dng, params, algo, mode, tier, isoFallback, keepOriginal, saveRawDng, useFilmDevelop, devToken, start):
                await processSingleJob(
                    img: img,
                    exif: exif,
                    dng: dng,
                    params: params,
                    algo: algo,
                    mode: mode,
                    sceneTier: tier,
                    isoFallback: isoFallback,
                    keepOriginal: keepOriginal,
                    saveRawDng: saveRawDng,
                    useFilmDevelop: useFilmDevelop,
                    developToken: devToken,
                    captureStartTime: start
                )
            case let .multiFrame(jpegs, rawDngs, firstExif, firstDng, params, mode, tier, isoFallback, upscaleFactor, requestedCount):
                await processMultiFrameJob(
                    capturedJpegs: jpegs,
                    capturedRaws: rawDngs,
                    capturedExif: firstExif,
                    firstDng: firstDng,
                    params: params,
                    mode: mode,
                    sceneTier: tier,
                    currentISOVal: isoFallback,
                    upscaleFactor: upscaleFactor,
                    count: requestedCount
                )
            case let .nightStack(frames, hiFrame, exifFinal, params, dimW, dimH, isTripod):
                await processNightStackJob(
                    framesToMerge: frames,
                    hiFrame: hiFrame,
                    exifFinal: exifFinal,
                    params: params,
                    dimW: dimW,
                    dimH: dimH,
                    isTripod: isTripod
                )
            }
        }
    }

    nonisolated private func processSingleJob(
        img: UIImage,
        exif: ExifMetadata,
        dng: Data?,
        params: RenderParams,
        algo: NormalAlgo,
        mode: CaptureMode,
        sceneTier: SceneTier,
        isoFallback: Float,
        keepOriginal: Bool,
        saveRawDng: Bool,
        useFilmDevelop: Bool,
        developToken: Int,
        captureStartTime: CFAbsoluteTime
    ) async {
        let needRawForAlgo = (algo == .rawHdr || algo == .processZero)
        do {
            let processed: (UIImage?, Bool) = autoreleasepool {
                var p = params
                p.sceneTier = sceneTier
                p.lunaBadgeText = "LUNA.\(mode.lunaBadgeSuffix)"

                // True 16-bit linear CIRAWFilter path for RAW 1x HDR+ and Process Zero!
                if needRawForAlgo, let rawData = dng {
                    let rawStyle: RawDevelopmentStyle = (algo == .processZero) ? .processZero : .rawHdr
                    if let developedCI = ImagePipeline.shared.developRawDng(
                        data: rawData,
                        style: rawStyle,
                        iso: Float(exif.iso ?? Int(isoFallback))
                    ) {
                        let rendered = ImagePipeline.shared.renderFullCI(
                            ciImage: developedCI,
                            params: p,
                            exif: exif,
                            applyCrop: true,
                            applyFrame: p.autoFrame
                        )
                        return (rendered, true)
                    }
                }

                // Hardware ISP path (clean Apple Photonic Engine / Deep Fusion + Leica/LUT grading, zero redundant NR!)
                let rendered = ImagePipeline.shared.renderFull(
                    image: img,
                    params: p,
                    exif: exif,
                    applyCrop: true,
                    applyFrame: p.autoFrame
                )
                return (rendered, false)
            }

            let usedRawPipeline = processed.1
            guard let finalImg = processed.0 else {
                throw NSError(domain: "XPanLeica", code: 20, userInfo: [NSLocalizedDescriptionKey: "Render failed"])
            }

            if needRawForAlgo && !usedRawPipeline {
                await MainActor.run {
                    self.lastErrorToast = "\(algo.label): Lens does not expose RAW — used Hardware ISP"
                }
            }

            if keepOriginal {
                _ = try? await ImagePipeline.shared.saveToPhotos(
                    image: img,
                    exif: exif,
                    filterName: "Original",
                    allowGainmap: false
                )
            }

            let entry = LutCatalog.shared.byKey(params.filterKey)
            let saveTag = usedRawPipeline ? "\(entry.name) · \(algo.shortTag)" : entry.name
            let attachDng: Data? = (saveRawDng || algo == .processZero) ? dng : nil
            let canPair = !params.body.isXPan && !params.autoFrame
            // Never attach raw landscape ISP gainmap onto an upright-decoded/graded JPEG (causes 90° rotated ghost overlay in iOS Photos EDR!)
            let allowGainmap = false

            _ = try await ImagePipeline.shared.saveToPhotos(
                image: finalImg,
                exif: exif,
                filterName: saveTag,
                rawDngData: attachDng,
                allowGainmap: allowGainmap,
                canPairRaw: canPair
            )

            // Only play Film Develop if this shot is STILL the active develop session & no burst/newer shot took over!
            let tokenStillValid: () -> Bool = {
                self.jobQueueLock.withLock { self.developSessionToken == developToken }
            }
            if useFilmDevelop && tokenStillValid() && totalPendingCount() <= 1 {
                let elapsed = CFAbsoluteTimeGetCurrent() - captureStartTime
                if elapsed < 0.65 {
                    try? await Task.sleep(nanoseconds: UInt64((0.65 - elapsed) * 1_000_000_000))
                }
                if tokenStillValid() && totalPendingCount() <= 1 {
                    await MainActor.run { self.developPhase = 2 }
                    try? await Task.sleep(nanoseconds: 140_000_000)
                }
                if tokenStillValid() && totalPendingCount() <= 1 {
                    await MainActor.run {
                        self.frozenFrame = finalImg
                        self.developPhase = 3
                    }
                    try? await Task.sleep(nanoseconds: 720_000_000)
                }
                if tokenStillValid() && totalPendingCount() <= 1 {
                    await MainActor.run { self.developPhase = 4 }
                    try? await Task.sleep(nanoseconds: 220_000_000)
                }
            }

            await MainActor.run {
                self.lastSavedThumbnail = finalImg
                self.lastCapturedFull = img
                self.lastCapturedExif = exif
                self.lastCapturedRawData = dng
                if tokenStillValid() && self.developPhase != 0 {
                    self.developPhase = 0
                    self.frozenFrame = nil
                }
            }
        } catch {
            await MainActor.run {
                self.developPhase = 0
                self.frozenFrame = nil
                self.lastErrorToast = error.localizedDescription
            }
        }
    }

    nonisolated private func processMultiFrameJob(
        capturedJpegs: [UIImage],
        capturedRaws: [Data],
        capturedExif: ExifMetadata,
        firstDng: Data?,
        params: RenderParams,
        mode: CaptureMode,
        sceneTier: SceneTier,
        currentISOVal: Float,
        upscaleFactor: CGFloat,
        count: Int
    ) async {
        let isRawMode = (mode == .hqRaw)
        let isUltraPixel = (mode == .up)
        do {
            let result: (UIImage?, Int, Bool) = autoreleasepool {
                var ciFrames: [CIImage] = []
                var usedRealRaw = false

                if isRawMode && !capturedRaws.isEmpty {
                    for dng in capturedRaws {
                        if let devCI = ImagePipeline.shared.developRawDng(data: dng, style: .rawHdr, iso: currentISOVal) {
                            ciFrames.append(devCI)
                        }
                    }
                    usedRealRaw = !ciFrames.isEmpty
                }

                if ciFrames.isEmpty {
                    ciFrames = capturedJpegs.compactMap { CIImage(image: $0) }
                }

                guard let mergedResult = ImagePipeline.shared.mergeMultiFrameCI(
                    ciFrames,
                    upscaleFactor: upscaleFactor,
                    iso: currentISOVal
                ) else {
                    return (nil, 0, usedRealRaw)
                }

                var p = params
                p.sceneTier = sceneTier
                p.lunaBadgeText = "LUNA.\(mode.lunaBadgeSuffix)"
                let finalImg = ImagePipeline.shared.renderFullCI(
                    ciImage: mergedResult.image,
                    params: p,
                    exif: capturedExif,
                    applyCrop: true,
                    applyFrame: p.autoFrame
                )
                return (finalImg, mergedResult.alignedCount, usedRealRaw)
            }

            guard let finalImg = result.0 else {
                throw NSError(domain: "XPanLeica", code: 21, userInfo: [NSLocalizedDescriptionKey: "Multi-frame merge failed"])
            }
            let entry = LutCatalog.shared.byKey(params.filterKey)
            let tagSuffix = isRawMode ? (result.2 ? "HQ RAW" : "HQ") : (isUltraPixel ? "UP" : "HQ")
            let canPair = !params.body.isXPan && !params.autoFrame
            _ = try await ImagePipeline.shared.saveToPhotos(
                image: finalImg,
                exif: capturedExif,
                filterName: "\(entry.name) · \(tagSuffix)",
                rawDngData: firstDng,
                allowGainmap: false,
                canPairRaw: canPair
            )

            let firstFrameCopy = capturedJpegs.first
            let summaryToast: String = {
                if isRawMode {
                    return result.2
                        ? "HQ RAW: Fused \(result.1) 16-bit DNG frames + saved DNG"
                        : "Lens has no RAW — saved \(result.1)-frame aligned HQ"
                } else if isUltraPixel {
                    let mp = Int((finalImg.size.width * finalImg.size.height / 1_000_000.0).rounded())
                    return "Ultra Pixel: \(result.1) frames aligned (\(mp)MP)"
                } else {
                    return "HQ: Fused \(result.1)/\(count) aligned frames"
                }
            }()

            await MainActor.run {
                self.lastSavedThumbnail = finalImg
                self.lastCapturedFull = firstFrameCopy
                self.lastCapturedExif = capturedExif
                self.lastCapturedRawData = firstDng
                self.lastErrorToast = summaryToast
                AudioHapticsEngine.shared.hapticMedium()
            }
        } catch {
            await MainActor.run {
                self.lastErrorToast = error.localizedDescription
            }
        }
    }

    nonisolated private func processNightStackJob(
        framesToMerge: [(ci: CIImage, isLinear: Bool)],
        hiFrame: CIImage?,
        exifFinal: ExifMetadata,
        params: RenderParams,
        dimW: Int,
        dimH: Int,
        isTripod: Bool
    ) async {
        let finalResult: (UIImage?, Int) = autoreleasepool {
            guard !framesToMerge.isEmpty else { return (nil, 0) }
            let scored = framesToMerge.enumerated().map { (idx, item) in
                (idx, item, LunaNightAccumulator.sharpnessScore(of: item.ci))
            }
            let sorted = scored.sorted { $0.2 > $1.2 }

            let nightISO = Float(exifFinal.iso ?? 1600)
            let nightExp = exifFinal.exposureTime ?? 0.18
            let acc = LunaNightAccumulator(width: dimW, height: dimH, iso: nightISO, exposureSec: nightExp)
            for (_, item, _) in sorted {
                acc.addFrame(item.ci, isTripod: isTripod, isLinearInput: item.isLinear)
            }
            if let hi = hiFrame {
                acc.mergeHighlightAnchor(hi, isTripod: isTripod)
            }

            guard let merged = acc.finalize() else { return (nil, 0) }
            var p = params
            p.isNightStack = true
            // Preserve true scene tier (avoid forcing night bin/shoulder when Night Mode was triggered in bright daylight)
            if LeicaLowLightPolicy.isDarkScene(iso: nightISO, expSec: nightExp) {
                p.sceneTier = .dark
            }
            p.lunaBadgeText = "LUNA. Night"
            let rendered = ImagePipeline.shared.renderFull(
                image: merged,
                params: p,
                exif: exifFinal,
                applyCrop: false,
                applyFrame: p.autoFrame
            )
            return (rendered, acc.frameCount)
        }

        if let img = finalResult.0 {
            let entry = LutCatalog.shared.byKey(params.filterKey)
            do {
                _ = try await ImagePipeline.shared.saveToPhotos(
                    image: img,
                    exif: exifFinal,
                    filterName: "\(entry.name) Night",
                    allowGainmap: false
                )
                await MainActor.run {
                    self.lastSavedThumbnail = img
                    self.lastCapturedFull = img
                    self.lastCapturedExif = exifFinal
                    self.lastErrorToast = "Night Stack: \(finalResult.1) OIS stills aligned & fused"
                    AudioHapticsEngine.shared.hapticHeavy()
                }
            } catch {
                await MainActor.run {
                    self.lastErrorToast = error.localizedDescription
                }
            }
        }
    }

    // MARK: - Single / Rapid / Burst Capture (Hardware ISP · RAW 1x HDR+ · Process Zero)

    private func captureSingle(fastMode: Bool, mode: CaptureMode, isBurst: Bool) {
        guard !isCapturing else { return }

        let params = renderParams
        let algo: NormalAlgo = fastMode ? .hardwareIsp : AppSettings.shared.normalAlgo
        let keepOriginal = AppSettings.shared.keepOriginal
        let saveRawDng = AppSettings.shared.saveRawDng
        let needRawForAlgo = (algo == .rawHdr || algo == .processZero)
        let wantRaw = needRawForAlgo || saveRawDng
        let preferBayerOnly = (algo == .processZero)

        // Memory safety cap so rapid bursts never exhaust iOS jetsam memory
        let maxQueueDepth = wantRaw ? 8 : 14
        if totalPendingCount() >= maxQueueDepth {
            DispatchQueue.main.async {
                self.lastErrorToast = "Processing queue full (\(maxQueueDepth)) — draining…"
            }
            return
        }

        captureMapLock.lock()
        inFlightSingleCaptures += 1
        let activeSingles = inFlightSingleCaptures
        captureMapLock.unlock()
        refreshQueueCountUI()

        let useFilmDevelop = !fastMode && !isBurst && activeSingles == 1 && totalPendingCount() <= 1 && AppSettings.shared.captureFX == .filmDevelop
        let devToken: Int = jobQueueLock.withLock {
            developSessionToken += 1
            return developSessionToken
        }
        let isX2D = !params.body.isXPan
        let rawSnap = useFilmDevelop ? snapshotPreviewUIImage() : nil
        let capturedTier = sceneTier
        let capturedISO = currentISO
        let captureStart = CFAbsoluteTimeGetCurrent()

        DispatchQueue.main.async {
            // Immediately dismiss any earlier Film Develop overlay whenever another shot or burst fires!
            if !useFilmDevelop {
                if self.developPhase != 0 || self.frozenFrame != nil {
                    self.developPhase = 0
                    self.frozenFrame = nil
                }
            }
            AudioHapticsEngine.shared.playShutter(isCurtain: !useFilmDevelop, isX2D: isX2D)
            if useFilmDevelop {
                self.frozenFrame = rawSnap
                self.developPhase = 1
            } else {
                self.curtainFlashToken += 1
            }
        }

        Task {
            do {
                let (img, exif, dng) = try await captureStillPhoto(
                    wantRaw: wantRaw,
                    preferBayerOnly: preferBayerOnly,
                    useMaxResolution: false,
                    preferSpeed: isBurst || fastMode
                )

                // Hand off immediately to the serial background FIFO processing queue!
                self.enqueueProcessingJob(
                    .single(
                        image: img,
                        exif: exif,
                        rawDng: dng,
                        params: params,
                        algo: algo,
                        mode: mode,
                        sceneTier: capturedTier,
                        isoFallback: capturedISO,
                        keepOriginal: keepOriginal,
                        saveRawDng: saveRawDng,
                        useFilmDevelop: useFilmDevelop,
                        developToken: devToken,
                        captureStartTime: captureStart
                    )
                )

                self.decrementInFlightSingles()
            } catch {
                self.decrementInFlightSingles()
                await MainActor.run {
                    self.developPhase = 0
                    self.frozenFrame = nil
                    self.lastErrorToast = error.localizedDescription
                }
            }
        }
    }

    // MARK: - Vision-Aligned Multi-Frame HQ / 16-bit HQ RAW / 48MP Ultra Pixel (UP)

    private func captureMultiFrame(count: Int, mode: CaptureMode) {
        guard tryBeginExclusiveCapture() else { return }
        let params = renderParams
        let snap = snapshotPreviewUIImage()
        let isRawMode = (mode == .hqRaw)
        let isUltraPixel = (mode == .up)
        let useNative48MP = isUltraPixel && activeMaxPhotoMP >= 40
        let upscaleFactor: CGFloat = isUltraPixel ? (useNative48MP ? 1.0 : 1.8) : 1.0

        let initialLabel: String = {
            switch mode {
            case .hqRaw: return "HQ RAW · 16-bit DNG Capture"
            case .up: return useNative48MP ? "ULTRA PIXEL · \(activeMaxPhotoMP)MP Burst" : "ULTRA PIXEL · Super-Res Capture"
            default: return "HQ · Multi-Frame Capture"
            }
        }()

        let applyStartUI = {
            self.isCapturing = true
            self.hqTargetFrames = count
            self.hqFramesCaptured = 0
            self.captureProgress = 0.05
            self.captureStageLabel = initialLabel
            self.frozenFrame = snap
            AudioHapticsEngine.shared.playShutter(isCurtain: true, isX2D: !params.body.isXPan)
        }
        if Thread.isMainThread { applyStartUI() } else { DispatchQueue.main.async(execute: applyStartUI) }

        multiFrameTask = Task {
            defer { self.endExclusiveCapture() }
            do {
                var jpegFrames: [UIImage] = []
                var compressedJpegs: [Data] = []
                var rawDngFrames: [Data] = []
                var firstExif = ExifMetadata()
                var firstDng: Data? = nil

                for i in 0..<count {
                    if isUltraPixel {
                        // Keep 48MP frames as compact compressed JPEG Data (~8MB each instead of 195MB decoded UIImage bitmaps!)
                        let (jpgData, exif, dng) = try await captureStillPhotoData(
                            wantRaw: false,
                            preferBayerOnly: false,
                            useMaxResolution: true
                        )
                        if i == 0 { firstExif = exif; firstDng = dng }
                        compressedJpegs.append(jpgData)
                    } else {
                        let (img, exif, dng) = try await captureStillPhoto(
                            wantRaw: isRawMode,
                            preferBayerOnly: false,
                            useMaxResolution: false
                        )
                        if i == 0 { firstExif = exif; firstDng = dng }
                        jpegFrames.append(img)
                        if let rawData = dng { rawDngFrames.append(rawData) }
                    }
                    await MainActor.run {
                        self.hqFramesCaptured = i + 1
                        self.captureProgress = 0.40 * Double(i + 1) / Double(count)
                        AudioHapticsEngine.shared.hapticLight()
                    }
                }

                let capturedExif = firstExif
                let snapTele = self.telemetryBox.withLock { $0 }
                let currentISOVal = Float(capturedExif.iso ?? Int(snapTele.iso))
                let tierVal = snapTele.sceneTier

                if isUltraPixel {
                    // Ultra Pixel disables the background queue completely: process synchronously while isCapturing=true
                    // so a second capture cannot overlap with 48MP merge/grading in RAM!
                    await MainActor.run {
                        self.captureStageLabel = "ULTRA PIXEL · Aligning & Fusing..."
                        self.captureProgress = 0.58
                    }
                    let upJpegs = compressedJpegs
                    compressedJpegs.removeAll()

                    let upResult = await Task.detached(priority: .userInitiated) { () -> (UIImage?, Int) in
                        autoreleasepool {
                            let ciFrames = upJpegs.compactMap {
                                CIImage(data: $0, options: [.applyOrientationProperty: true])
                            }
                            guard let mergedResult = ImagePipeline.shared.mergeMultiFrameCI(
                                ciFrames,
                                upscaleFactor: upscaleFactor,
                                iso: currentISOVal
                            ) else {
                                return (nil, 0)
                            }
                            var p = params
                            p.sceneTier = tierVal
                            p.lunaBadgeText = "LUNA.\(mode.lunaBadgeSuffix)"
                            let finalImg = ImagePipeline.shared.renderFullCI(
                                ciImage: mergedResult.image,
                                params: p,
                                exif: capturedExif,
                                applyCrop: true,
                                applyFrame: p.autoFrame
                            )
                            return (finalImg, mergedResult.alignedCount)
                        }
                    }.value

                    guard let finalImg = upResult.0 else {
                        throw NSError(domain: "XPanLeica", code: 22, userInfo: [NSLocalizedDescriptionKey: "Ultra Pixel merge failed"])
                    }

                    await MainActor.run {
                        self.captureStageLabel = "ULTRA PIXEL · Saving..."
                        self.captureProgress = 0.88
                    }
                    let entry = LutCatalog.shared.byKey(params.filterKey)
                    _ = try await ImagePipeline.shared.saveToPhotos(
                        image: finalImg,
                        exif: capturedExif,
                        filterName: "\(entry.name) · UP",
                        rawDngData: nil,
                        allowGainmap: false,
                        canPairRaw: false
                    )
                    let mp = Int((finalImg.size.width * finalImg.size.height / 1_000_000.0).rounded())
                    await MainActor.run {
                        self.lastSavedThumbnail = finalImg
                        self.lastCapturedFull = finalImg
                        self.lastCapturedExif = capturedExif
                        self.lastCapturedRawData = nil
                        self.lastErrorToast = "Ultra Pixel: \(upResult.1) frames aligned (\(mp)MP)"
                        self.captureProgress = 1.0
                        self.frozenFrame = nil
                        self.isCapturing = false
                        AudioHapticsEngine.shared.hapticMedium()
                    }
                } else {
                    let capturedJpegs = jpegFrames
                    let capturedRaws = rawDngFrames

                    // HQ / HQ RAW burst complete — release viewfinder & process in background FIFO queue!
                    self.enqueueProcessingJob(
                        .multiFrame(
                            jpegs: capturedJpegs,
                            rawDngs: capturedRaws,
                            firstExif: capturedExif,
                            firstDng: firstDng,
                            params: params,
                            mode: mode,
                            sceneTier: tierVal,
                            isoFallback: currentISOVal,
                            upscaleFactor: upscaleFactor,
                            requestedCount: count
                        )
                    )

                    await MainActor.run {
                        self.captureProgress = 1.0
                        self.frozenFrame = nil
                        self.isCapturing = false
                    }
                }
            } catch {
                await MainActor.run {
                    self.frozenFrame = nil
                    self.isCapturing = false
                    self.lastErrorToast = error.localizedDescription
                }
            }
        }
    }

    // MARK: - Complete leica.apk Night Mode (SoftwareRaw Linear Float RAW Burst + Approximate Motion-Guided Homography + Highlight Bracket)

    private func startNightCapture() {
        guard tryBeginExclusiveCapture() else { return }
        let secs = Double(AppSettings.shared.nightSeconds)
        let snap = snapshotPreviewUIImage()
        let isTripod = levelState.isTripodSteadySnapshot
        let params = renderParams
        let dim = params.body.isXPan ? (w: 2925, h: 1080) : (w: 2268, h: 3024)
        let useRawBurst = rawAvailableOnActiveLens && flashMode != 1
        let flashFired = (flashMode == 1)
        nightActive = true

        let applyStartUI = {
            self.isCapturing = true
            self.frozenFrame = snap
            self.nightRemainingSec = secs
            self.nightFramesCount = 0
            self.captureProgress = 0.04
            self.captureStageLabel = useRawBurst
                ? (isTripod ? "NIGHT · 16-bit RAW Tripod Stack" : "NIGHT · 16-bit RAW OIS Stack")
                : (isTripod ? "NIGHT · Tripod OIS Burst" : "NIGHT · OIS Multi-Frame Stack")
            AudioHapticsEngine.shared.playShutter(isCurtain: true, isX2D: !params.body.isXPan)
        }
        if Thread.isMainThread { applyStartUI() } else { DispatchQueue.main.async(execute: applyStartUI) }

        Task {
            defer { self.endExclusiveCapture() }
            // Single authoritative live-device evaluation of LowLightPolicy.dark() on sessionQueue (eliminates snapshot-vs-live mismatch!)
            let (engagedSlowShutter, liveISO, liveExpSec) = await self.engageSlowShutterForNight(isTripod: isTripod)
            let policyBase = LeicaLowLightPolicy.rawBurstFrameCount(iso: liveISO, expSec: liveExpSec, flashFired: flashFired)
            let durationFrames = Int((secs * (useRawBurst ? 1.2 : 1.8)).rounded())
            let targetFrameCount: Int
            if !engagedSlowShutter {
                // Daylight / bright scene: retain AE with compact burst (2..4 frames), never force slow shutter!
                targetFrameCount = max(2, min(4, policyBase))
            } else {
                targetFrameCount = useRawBurst
                    ? max(max(4, policyBase), min(8, durationFrames))
                    : max(6, min(12, durationFrames))
            }

            // Allow sensor custom exposure to settle before anchor frame 0
            try? await Task.sleep(nanoseconds: engagedSlowShutter ? 200_000_000 : 60_000_000)

            var stillFrames: [(ci: CIImage, isLinear: Bool)] = []
            var capturedExif = self.currentLiveExif()
            var anchorExpSec: Double = 0
            var anchorISO: Float = 0
            let startTime = CFAbsoluteTimeGetCurrent()
            let deadline = startTime + max(secs, 2.0) + 2.0
            let maxAttempts = targetFrameCount + 4
            var attempt = 0

            while stillFrames.count < targetFrameCount && attempt < maxAttempts && CFAbsoluteTimeGetCurrent() < deadline {
                guard self.nightActive else { break }
                attempt += 1
                if let (img, exif, dng) = try? await self.captureStillPhoto(
                    wantRaw: useRawBurst,
                    preferBayerOnly: false,
                    useMaxResolution: false,
                    preferSpeed: !useRawBurst
                ) {
                    let snapTele = self.telemetryBox.withLock { $0 }
                    let frameExp = exif.exposureTime ?? snapTele.shutterSec
                    let frameISO = Float(exif.iso ?? Int(snapTele.iso))
                    if stillFrames.isEmpty {
                        capturedExif = exif
                        anchorExpSec = frameExp
                        anchorISO = frameISO
                    } else if !LeicaLowLightPolicy.withinExposureProductGate(
                        anchorExpSec: anchorExpSec, anchorISO: anchorISO,
                        candExpSec: frameExp, candISO: frameISO
                    ) {
                        // SoftwareRaw.merge() unconditional 5% EV-product gate on EVERY stacked frame (RAW & OIS)!
                        // Reject inconsistent supplement and keep trying until deadline (anchor-only fallback per spec §1.2).
                        continue
                    }

                    // Linear float CIRAWFilter (.nightRaw) with zero per-frame boosts/NR/curves; OIS fallback flagged isLinear=false so sRGB EOTF linearizes it!
                    if useRawBurst, let rawData = dng,
                       let devRaw = ImagePipeline.shared.developRawDng(data: rawData, style: .nightRaw, iso: frameISO) {
                        let cropped = ImagePipeline.shared.cropToBody(devRaw, body: params.body)
                        stillFrames.append((ci: cropped, isLinear: true))
                    } else if let srgbCI = CIImage(image: img) {
                        let cropped = ImagePipeline.shared.cropToBody(srgbCI, body: params.body)
                        stillFrames.append((ci: cropped, isLinear: false))
                    }
                }

                let elapsed = CFAbsoluteTimeGetCurrent() - startTime
                let rem = max(0, secs - elapsed)
                let progress = min(0.68, 0.68 * Double(stillFrames.count) / Double(max(1, targetFrameCount)))
                let capturedCount = stillFrames.count
                await MainActor.run {
                    self.nightFramesCount = capturedCount
                    self.nightRemainingSec = rem
                    self.captureProgress = progress
                    AudioHapticsEngine.shared.hapticLight()
                }

                // Pace burst cleanly across the requested nightSeconds without rushing or stalling
                let idealElapsed = secs * Double(stillFrames.count) / Double(targetFrameCount + 1)
                if idealElapsed > elapsed + 0.04 {
                    let waitNs = UInt64(min(0.45, idealElapsed - elapsed) * 1_000_000_000)
                    try? await Task.sleep(nanoseconds: waitNs)
                }
            }

            // Capture 1 intentional short-exposure highlight anchor (-2 EV bracket, distinct EV by design)
            // ONLY when slow shutter was engaged in a dark scene so streetlights/neon retain crisp detail!
            var highlightAnchor: CIImage? = nil
            if self.nightActive && engagedSlowShutter && !stillFrames.isEmpty {
                self.engageShortHighlightShutterForNight()
                try? await Task.sleep(nanoseconds: 110_000_000)
                if let (hImg, _, _) = try? await self.captureStillPhoto(
                    wantRaw: false,
                    preferBayerOnly: false,
                    useMaxResolution: false,
                    preferSpeed: true
                ), let hCI = CIImage(image: hImg) {
                    highlightAnchor = ImagePipeline.shared.cropToBody(hCI, body: params.body)
                }
            }

            self.nightActive = false
            self.restoreAutoExposureAfterLongCapture()

            let framesToMerge = stillFrames
            let hiFrame = highlightAnchor
            let exifFinal = capturedExif

            if !framesToMerge.isEmpty {
                self.enqueueProcessingJob(
                    .nightStack(
                        frames: framesToMerge,
                        highlightAnchor: hiFrame,
                        exif: exifFinal,
                        params: params,
                        dimW: dim.w,
                        dimH: dim.h,
                        isTripod: isTripod
                    )
                )
            }

            await MainActor.run {
                self.frozenFrame = nil
                self.isCapturing = false
                self.nightRemainingSec = 0
                self.captureProgress = 1.0
            }
        }
    }

    /// Evaluates `LowLightPolicy.dark()` ONCE against the live device on `sessionQueue`, returning `(engagedSlowShutter, liveISO, liveExpSec)`.
    /// In daylight / bright scenes: retains AE/AF/AWB cleanly (does NOT lock focus/WB or force slow shutter!).
    nonisolated private func engageSlowShutterForNight(isTripod: Bool) async -> (engagedSlowShutter: Bool, liveISO: Float, liveExpSec: Double) {
        await withCheckedContinuation { cont in
            sessionQueue.async { [weak self] in
                guard let self = self, let dev = self.currentDevice else {
                    cont.resume(returning: (false, 100, 1.0 / 120.0))
                    return
                }
                let minD = CMTimeGetSeconds(dev.activeFormat.minExposureDuration)
                let maxD = CMTimeGetSeconds(dev.activeFormat.maxExposureDuration)
                let curD = max(1e-5, CMTimeGetSeconds(dev.exposureDuration))
                let curISO = max(dev.activeFormat.minISO, dev.iso)

                // Gate slow shutter strictly on LowLightPolicy.dark() (verified classes11.dex bytecode):
                // In bright/daylight scenes, retain AE/AF/AWB cleanly -> ZERO blowout and no daylight focus/WB freeze!
                guard LeicaLowLightPolicy.isDarkScene(iso: curISO, expSec: curD) else {
                    cont.resume(returning: (false, curISO, curD))
                    return
                }

                guard dev.isExposureModeSupported(.custom) else {
                    cont.resume(returning: (false, curISO, curD))
                    return
                }

                try? dev.lockForConfiguration()
                if dev.isFocusModeSupported(.locked) { dev.focusMode = .locked }
                if dev.isWhiteBalanceModeSupported(.locked) { dev.whiteBalanceMode = .locked }

                let minISO = dev.activeFormat.minISO
                let maxNightISO = min(dev.activeFormat.maxISO, isTripod ? 1600 : 4800)

                // Zoom-aware handheld OIS cap (tighter on 5x telephoto per LowLightPolicy.exposureLimit scaling)
                // Read lock-protected renderParams snapshot instead of @Published UI properties on sessionQueue (H-N3).
                let rp = self.renderParams
                let zoom = Float(max(1.0, rp.zoomRatio))
                let handheldCap: Double = zoom >= 5.0 ? (1.0 / 15.0) : (zoom >= 3.0 ? 0.125 : 0.25)
                let shutterCap = min(maxD, max(minD, isTripod ? 0.85 : handheldCap))

                // Conservative EV boost in genuinely dark scenes only (daylight already returned above)
                let evBoost: Double = {
                    if curISO >= 1600 || rp.sceneTier == .dark { return isTripod ? 2.6 : 2.0 }
                    if curISO >= 800 || rp.sceneTier == .dim { return isTripod ? 1.8 : 1.5 }
                    return 1.15
                }()

                // Derive shutter from EV preservation against measured AE:
                // Extend shutter ONLY until computed ISO hits minISO (capped by shutterCap, floored at minD -> zero blowout!).
                let targetProduct = Double(curISO) * curD * evBoost
                let isoFloorShutter = targetProduct / Double(max(1.0, minISO))
                let targetShutter = min(shutterCap, max(minD, isoFloorShutter))
                let neededISO = Float(targetProduct / max(1e-5, targetShutter))
                let clampedISO = max(minISO, min(maxNightISO, neededISO))
                let dur = CMTimeMakeWithSeconds(targetShutter, preferredTimescale: 1_000_000)
                dev.setExposureModeCustom(duration: dur, iso: clampedISO, completionHandler: nil)
                dev.unlockForConfiguration()
                cont.resume(returning: (true, curISO, curD))
            }
        }
    }

    nonisolated private func engageShortHighlightShutterForNight() {
        sessionQueue.async { [weak self] in
            guard let self = self, let dev = self.currentDevice else { return }
            try? dev.lockForConfiguration()
            if dev.isExposureModeSupported(.custom) {
                let minD = CMTimeGetSeconds(dev.activeFormat.minExposureDuration)
                let curD = CMTimeGetSeconds(dev.exposureDuration)
                let snapZoom = self.telemetryBox.withLock { $0.zoom }
                let zoomLimit = LeicaLowLightPolicy.shortBracketExposureLimitSec(zoom: Float(snapZoom))
                let shortD = max(minD, min(zoomLimit, curD * 0.25))
                let dur = CMTimeMakeWithSeconds(shortD, preferredTimescale: 1_000_000)
                dev.setExposureModeCustom(duration: dur, iso: dev.iso, completionHandler: nil)
            }
            dev.unlockForConfiguration()
        }
    }

    nonisolated private func finishNightCapture() {
        nightActive = false
    }

    // MARK: - Complete leica.apk Ambilight Long Exposure (6 Modes + XML Output Caps + Per-Scene Exposure Rules)

    nonisolated private func isLongExposureActive() -> Bool {
        longExpLock.lock()
        defer { longExpLock.unlock() }
        return longExpActive
    }

    private func startLongExposure() {
        guard tryBeginExclusiveCapture() else { return }
        let mode = AppSettings.shared.longExpMode
        let xmlCfg = AmbilightParameterLoader.shared.config(for: mode)
        let targetSec = Double(AppSettings.shared.longExpSeconds) // 0 = BULB (manual stop up to 60s cap)
        // Honor ambilight_parameter.xml output caps directly (2006x1504 traffic/crowd, 3008x2256 silky, 4012x3008 light/star).
        // Float16 peak/static planes + dropped peakLuma keep 4012x3008 well within iOS 17+ memory budgets (~216 MB).
        let maxCap = max(xmlCfg.maxWidth, xmlCfg.maxHeight)
        let dim: (w: Int, h: Int)
        if renderParams.body.isXPan {
            let w = min(maxCap, 2925)
            dim = (w: w, h: Int((Double(w) / (65.0 / 24.0)).rounded()))
        } else {
            let h = maxCap
            let w = Int((Double(h) * 0.75).rounded())
            dim = (w: w, h: h)
        }

        let acc = LongExposureAccumulator(width: dim.w, height: dim.h, mode: mode)
        longExpLock.lock()
        longExpAccumulator = acc
        longExpStartTime = CFAbsoluteTimeGetCurrent()
        longExpTargetSecs = targetSec
        longExpLastFrameTime = 0
        longExpLastPreviewTime = 0
        longExpActive = true
        longExpLock.unlock()

        // Apply per-scene leica.apk AmbilightModule.updateExposureParameters() rules (porting_spec.md §2.2)
        engageSmoothShutterForLongExp(mode: mode)

        let applyStartUI = {
            self.isCapturing = true
            self.longExpElapsedSec = 0
            self.longExpTargetSec = targetSec
            self.longExpFramesCount = 0
            self.longExpPreviewImage = self.snapshotPreviewUIImage()
            self.captureStageLabel = targetSec > 0
                ? "\(mode.fullTitle.uppercased()) · \(Int(targetSec))s"
                : "\(mode.fullTitle.uppercased()) · BULB"
            AudioHapticsEngine.shared.playShutter(isCurtain: true, isX2D: false)
        }
        if Thread.isMainThread { applyStartUI() } else { DispatchQueue.main.async(execute: applyStartUI) }
    }

    /// Per-scene leica.apk `AmbilightModule.updateExposureParameters()` rules (porting_spec.md §2.2):
    /// - Neon Trails (0): EV -1.5, shutter 1/20s (50ms), auto-derived ISO (iOS .custom requires explicit ISO)
    /// - Silky Water (1): AE auto (EV 0, continuousAutoExposure — spec §2.2 does NOT lock manual shutter/ISO!)
    /// - Light Painting (2): ISO 50, shutter 1/3s (333ms)
    /// - Star Trails (3) / Starry Sky (5): ISO 800, exposure-derived shutter bounded purely by sensor [minD, maxD]
    /// - Moving Crowd (4): ISO 800, exposure-derived shutter bounded purely by sensor [minD, maxD] (lowering ISO only if daylight hits minD)
    nonisolated private func engageSmoothShutterForLongExp(mode: LongExposureMode) {
        sessionQueue.async { [weak self] in
            guard let self = self, let dev = self.currentDevice else { return }
            try? dev.lockForConfiguration()
            if dev.isFocusModeSupported(.locked) { dev.focusMode = .locked }
            if dev.isWhiteBalanceModeSupported(.locked) { dev.whiteBalanceMode = .locked }

            if mode == .silkyWater {
                // Exact spec §2.2: Silky Water keeps AE auto (EV=0, shutter=auto, ISO=auto)
                if dev.isExposureModeSupported(.continuousAutoExposure) {
                    dev.exposureMode = .continuousAutoExposure
                }
                dev.setExposureTargetBias(0.0, completionHandler: nil)
                dev.unlockForConfiguration()
                return
            }

            if dev.isExposureModeSupported(.custom) {
                let minD = CMTimeGetSeconds(dev.activeFormat.minExposureDuration)
                let maxD = CMTimeGetSeconds(dev.activeFormat.maxExposureDuration)
                let minISO = dev.activeFormat.minISO
                let maxISO = dev.activeFormat.maxISO
                let curD = max(1e-5, CMTimeGetSeconds(dev.exposureDuration))
                let curISO = Double(dev.iso)
                let exposureProduct = curISO * curD

                let desiredShutter: Double
                let desiredISO: Float

                switch mode {
                case .neonTrails:
                    // Spec §2.2: EV -1.5 (2^-1.5 ≈ 0.3536), shutter 1/20s (50ms), auto ISO
                    // [INFERRED-PORT]: AVFoundation .custom requires explicit ISO -> derive from live converged AE product
                    let targetProd = exposureProduct * 0.3536
                    desiredShutter = min(maxD, max(minD, 0.050))
                    desiredISO = max(minISO, min(maxISO, Float(targetProd / max(1e-5, desiredShutter))))

                case .silkyWater:
                    desiredShutter = curD
                    desiredISO = dev.iso

                case .lightPainting:
                    // Spec §2.2 exact: ISO 50, shutter 333ms (1/3s)
                    desiredISO = max(minISO, min(maxISO, 50.0))
                    desiredShutter = min(maxD, max(minD, 0.333))

                case .starTrails, .starrySky:
                    // Spec §2.2: ISO 800; derive shutter from live AE product bounded purely by hardware [minD, maxD]
                    desiredISO = max(minISO, min(maxISO, 800.0))
                    desiredShutter = min(maxD, max(minD, exposureProduct / Double(desiredISO)))

                case .movingCrowd:
                    // Spec §2.2: ISO 800; bounded purely by hardware [minD, maxD] (lower ISO only if daylight would clip below minD)
                    let specISO = max(minISO, min(maxISO, 800.0))
                    let shutterAtSpecISO = exposureProduct / Double(specISO)
                    if shutterAtSpecISO < minD {
                        desiredShutter = minD
                        desiredISO = max(minISO, min(maxISO, Float(exposureProduct / max(1e-5, minD))))
                    } else {
                        desiredISO = specISO
                        desiredShutter = min(maxD, max(minD, shutterAtSpecISO))
                    }
                }

                let dur = CMTimeMakeWithSeconds(desiredShutter, preferredTimescale: 1_000_000)
                dev.setExposureModeCustom(duration: dur, iso: desiredISO, completionHandler: nil)
            }
            dev.unlockForConfiguration()
        }
    }

    nonisolated private func finishLongExposure() {
        // C-L1: Atomically flip longExpActive = false and detach accumulator under longExpLock
        // so videoQueue can NEVER enqueue another processQueue.async block on `acc` after this point!
        longExpLock.lock()
        guard longExpActive else {
            longExpLock.unlock()
            return
        }
        longExpActive = false
        let acc = longExpAccumulator
        longExpAccumulator = nil
        longExpLock.unlock()

        let params = renderParams
        let measuredTier = telemetryBox.withLock { $0.sceneTier }
        let exif = currentLiveExif()
        let leMode = AppSettings.shared.longExpMode

        restoreAutoExposureAfterLongCapture()

        onMainAsync {
            self.captureStageLabel = "Rendering \(leMode.fullTitle)..."
            self.captureProgress = 0.80
        }

        Task {
            defer { self.endExclusiveCapture() }
            // Drain all processQueue blocks enqueued BEFORE longExpActive became false -> 100% race-free!
            await drainProcessQueue()

            let finalResult = await Task.detached(priority: .userInitiated) { () -> (UIImage?, Int) in
                guard let accumulator = acc, let raw = accumulator.renderFull() else { return (nil, 0) }
                var p = params
                // Preserve real measured sceneTier rather than unconditionally forcing .dark on daylight scenes!
                p.sceneTier = measuredTier
                p.lunaBadgeText = "LUNA. \(leMode.fullTitle)"
                let rendered = ImagePipeline.shared.renderFull(
                    image: raw,
                    params: p,
                    exif: exif,
                    applyCrop: true,
                    applyFrame: p.autoFrame
                )
                return (rendered, accumulator.frameCount)
            }.value

            if let img = finalResult.0 {
                let entry = LutCatalog.shared.byKey(params.filterKey)
                _ = try? await ImagePipeline.shared.saveToPhotos(image: img, exif: exif, filterName: "\(entry.name) \(leMode.fullTitle)", allowGainmap: false)
                await MainActor.run {
                    self.lastSavedThumbnail = img
                    self.lastCapturedFull = img
                    self.lastCapturedExif = exif
                    self.lastErrorToast = "\(leMode.fullTitle): \(finalResult.1) frames blended"
                    AudioHapticsEngine.shared.hapticMedium()
                }
            }
            await MainActor.run {
                self.longExpPreviewImage = nil
                self.isCapturing = false
                self.longExpElapsedSec = 0
                self.longExpFramesCount = 0
            }
        }
    }

    nonisolated private func restoreAutoExposureAfterLongCapture() {
        sessionQueue.async { [weak self] in
            guard let self = self, let dev = self.currentDevice else { return }
            try? dev.lockForConfiguration()
            if !self.sessionIsAeAfLocked {
                if dev.isFocusModeSupported(.continuousAutoFocus) { dev.focusMode = .continuousAutoFocus }
                if dev.isExposureModeSupported(.continuousAutoExposure) { dev.exposureMode = .continuousAutoExposure }
            }
            if dev.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) { dev.whiteBalanceMode = .continuousAutoWhiteBalance }
            dev.unlockForConfiguration()
        }
    }

    nonisolated private func drainProcessQueue() async {
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            processQueue.async {
                cont.resume()
            }
        }
    }

    // MARK: - Double Exposure (2-Shot Linear Blend)

    private func captureDoubleExposureStep() {
        guard tryBeginExclusiveCapture() else { return }
        let params = renderParams
        let applyStartUI = {
            self.isCapturing = true
            self.curtainFlashToken += 1
            AudioHapticsEngine.shared.playShutter(isCurtain: true, isX2D: !params.body.isXPan)
        }
        if Thread.isMainThread { applyStartUI() } else { DispatchQueue.main.async(execute: applyStartUI) }

        Task {
            defer { self.endExclusiveCapture() }
            do {
                let (img, exif, _) = try await captureStillPhoto(wantRaw: false)
                if let first = await MainActor.run(body: { self.doubleExpFirstShot }) {
                    let finalImg = await Task.detached(priority: .userInitiated) { () -> UIImage? in
                        guard let blended = ImagePipeline.shared.blendDoubleExposure(first: first, second: img) else { return nil }
                        return ImagePipeline.shared.renderFull(
                            image: blended, params: params, exif: exif,
                            applyCrop: true, applyFrame: params.autoFrame
                        )
                    }.value
                    if let out = finalImg {
                        let entry = LutCatalog.shared.byKey(params.filterKey)
                        _ = try await ImagePipeline.shared.saveToPhotos(image: out, exif: exif, filterName: "\(entry.name) 2x")
                        await MainActor.run {
                            self.lastSavedThumbnail = out
                            self.lastCapturedFull = out
                            self.lastCapturedExif = exif
                            self.doubleExpFirstShot = nil
                            self.isCapturing = false
                        }
                    }
                } else {
                    await MainActor.run {
                        self.doubleExpFirstShot = img
                        self.isCapturing = false
                    }
                }
            } catch {
                await MainActor.run {
                    self.isCapturing = false
                    self.lastErrorToast = error.localizedDescription
                }
            }
        }
    }

    func clearDoubleExposure() {
        doubleExpFirstShot = nil
    }

    // MARK: - Low-Level AVCapturePhotoOutput Bridge (True Bayer RAW · Apple ProRAW · 48MP Ultra Pixel)

    nonisolated private func buildPhotoSettings(
        wantRaw: Bool,
        preferBayerOnly: Bool,
        useMaxResolution: Bool,
        preferSpeed: Bool
    ) -> AVCapturePhotoSettings {
        let rawFormats = self.photoOutput.availableRawPhotoPixelFormatTypes
        let devZoom = self.currentDevice?.videoZoomFactor ?? 1.0
        let connScale = self.photoOutput.connection(with: .video)?.videoScaleAndCropFactor ?? 1.0
        // Apple AVFoundation strictly throws NSInvalidArgumentException if Bayer RAW is requested while zoomed!
        let canUseBayerRaw = (devZoom <= 1.001 && connScale <= 1.001)

        var chosenRaw: OSType? = nil
        if wantRaw && !rawFormats.isEmpty {
            let bayerFmt = canUseBayerRaw ? rawFormats.first(where: { AVCapturePhotoOutput.isBayerRAWPixelFormat($0) }) : nil
            let proRawFmt = rawFormats.first(where: { AVCapturePhotoOutput.isAppleProRAWPixelFormat($0) })
            if preferBayerOnly {
                // Process Zero: strictly prefer true unprocessed Bayer sensor RAW (at 1.0x zoom), else ProRAW Linear DNG!
                chosenRaw = bayerFmt ?? proRawFmt
            } else {
                // RAW 1x HDR+ & HQ RAW: prefer ProRAW Linear DNG if supported, otherwise Bayer RAW (if 1.0x zoom)
                chosenRaw = proRawFmt ?? bayerFmt
            }
        }

        let isChosenBayer = chosenRaw.map { AVCapturePhotoOutput.isBayerRAWPixelFormat($0) } ?? false
        let isChosenProRaw = chosenRaw.map { AVCapturePhotoOutput.isAppleProRAWPixelFormat($0) } ?? false

        let maxPrio = self.photoOutput.maxPhotoQualityPrioritization
        let clampedPrio: AVCapturePhotoOutput.QualityPrioritization = {
            let desired: AVCapturePhotoOutput.QualityPrioritization = preferSpeed ? .speed : .quality
            return desired.rawValue <= maxPrio.rawValue ? desired : maxPrio
        }()

        let settings: AVCapturePhotoSettings
        if let rawType = chosenRaw {
            settings = AVCapturePhotoSettings(
                rawPixelFormatType: rawType,
                processedFormat: [AVVideoCodecKey: AVVideoCodecType.jpeg]
            )
            if isChosenBayer {
                // Apple AVFoundation strictly requires .speed and standard 12MP sensor dimensions for Bayer RAW!
                settings.photoQualityPrioritization = .speed
                settings.maxPhotoDimensions = self.standardPhotoDims
            } else if isChosenProRaw {
                settings.maxPhotoDimensions = useMaxResolution ? self.maxSupportedPhotoDims : self.standardPhotoDims
                settings.photoQualityPrioritization = clampedPrio
            } else {
                settings.photoQualityPrioritization = .speed
            }
        } else {
            settings = AVCapturePhotoSettings()
            settings.maxPhotoDimensions = useMaxResolution ? self.maxSupportedPhotoDims : self.standardPhotoDims
            settings.photoQualityPrioritization = clampedPrio
        }

        if self.photoOutput.supportedFlashModes.contains(.on) && self.sessionFlashMode == 1 {
            settings.flashMode = .on
        } else {
            settings.flashMode = .off
        }
        return settings
    }

    nonisolated private func captureStillPhoto(
        wantRaw: Bool,
        preferBayerOnly: Bool = false,
        useMaxResolution: Bool = false,
        preferSpeed: Bool = false
    ) async throws -> (UIImage, ExifMetadata, Data?) {
        let timeoutSec: Double = (wantRaw || useMaxResolution) ? 15.0 : 10.0
        return try await withCheckedThrowingContinuation { cont in
            let once = OnceContinuation(cont)
            self.sessionQueue.async { [weak self] in
                guard let self = self else {
                    once.resume(throwing: NSError(domain: "XPanLeica", code: 30, userInfo: [NSLocalizedDescriptionKey: "Camera unavailable"]))
                    return
                }
                guard self.session.isRunning else {
                    once.resume(throwing: NSError(domain: "XPanLeica", code: 33, userInfo: [NSLocalizedDescriptionKey: "Camera session is not running"]))
                    return
                }
                let settings = self.buildPhotoSettings(
                    wantRaw: wantRaw,
                    preferBayerOnly: preferBayerOnly,
                    useMaxResolution: useMaxResolution,
                    preferSpeed: preferSpeed
                )
                let uid = settings.uniqueID
                let timeoutWork = DispatchWorkItem { [weak self] in
                    if let self = self {
                        self.captureMapLock.lock()
                        _ = self.pendingCaptures.removeValue(forKey: uid)
                        self.captureMapLock.unlock()
                    }
                    // Atomic OnceContinuation resumes cleanly even if self deallocated mid-capture (C-U1).
                    once.resume(throwing: NSError(domain: "XPanLeica", code: 34, userInfo: [NSLocalizedDescriptionKey: "Photo capture timed out"]))
                }
                self.captureMapLock.lock()
                self.pendingCaptures[uid] = PendingPhotoCapture(
                    imageContinuation: once,
                    dataContinuation: nil,
                    rawData: nil,
                    jpegData: nil,
                    timeoutWork: timeoutWork
                )
                self.captureMapLock.unlock()
                self.sessionQueue.asyncAfter(deadline: .now() + timeoutSec, execute: timeoutWork)

                self.photoOutput.capturePhoto(with: settings, delegate: self)
            }
        }
    }

    /// Captures a still photo and returns compressed JPEG `Data` directly (skips eager 195MB 48MP UIImage decode!).
    nonisolated private func captureStillPhotoData(
        wantRaw: Bool,
        preferBayerOnly: Bool = false,
        useMaxResolution: Bool = false,
        preferSpeed: Bool = false
    ) async throws -> (Data, ExifMetadata, Data?) {
        let timeoutSec: Double = (wantRaw || useMaxResolution) ? 15.0 : 10.0
        return try await withCheckedThrowingContinuation { cont in
            let once = OnceContinuation(cont)
            self.sessionQueue.async { [weak self] in
                guard let self = self else {
                    once.resume(throwing: NSError(domain: "XPanLeica", code: 30, userInfo: [NSLocalizedDescriptionKey: "Camera unavailable"]))
                    return
                }
                guard self.session.isRunning else {
                    once.resume(throwing: NSError(domain: "XPanLeica", code: 33, userInfo: [NSLocalizedDescriptionKey: "Camera session is not running"]))
                    return
                }
                let settings = self.buildPhotoSettings(
                    wantRaw: wantRaw,
                    preferBayerOnly: preferBayerOnly,
                    useMaxResolution: useMaxResolution,
                    preferSpeed: preferSpeed
                )
                let uid = settings.uniqueID
                let timeoutWork = DispatchWorkItem { [weak self] in
                    if let self = self {
                        self.captureMapLock.lock()
                        _ = self.pendingCaptures.removeValue(forKey: uid)
                        self.captureMapLock.unlock()
                    }
                    // Atomic OnceContinuation resumes cleanly even if self deallocated mid-capture (C-U1).
                    once.resume(throwing: NSError(domain: "XPanLeica", code: 34, userInfo: [NSLocalizedDescriptionKey: "Photo capture timed out"]))
                }
                self.captureMapLock.lock()
                self.pendingCaptures[uid] = PendingPhotoCapture(
                    imageContinuation: nil,
                    dataContinuation: once,
                    rawData: nil,
                    jpegData: nil,
                    timeoutWork: timeoutWork
                )
                self.captureMapLock.unlock()
                self.sessionQueue.asyncAfter(deadline: .now() + timeoutSec, execute: timeoutWork)

                self.photoOutput.capturePhoto(with: settings, delegate: self)
            }
        }
    }

    nonisolated private func snapshotPreviewUIImage() -> UIImage? {
        latestPreviewLock.lock()
        let ci = latestPreviewCI
        latestPreviewLock.unlock()
        guard let img = ci, let cg = ImagePipeline.shared.ciContext.createCGImage(img, from: img.extent) else { return nil }
        return UIImage(cgImage: cg)
    }

    nonisolated private func currentLiveExif() -> ExifMetadata {
        let t = telemetryBox.withLock { $0 }
        return ExifMetadata(
            make: "Apple",
            model: ExifMetadata.readableHardwareModel(),
            focal35: t.focalMM,
            fNumber: t.aperture,
            exposureTime: t.shutterSec,
            iso: Int(t.iso),
            dateTime: nil
        )
    }
}

// MARK: - AVCaptureVideoDataOutputSampleBufferDelegate (60fps NV12 Direct Metal Render!)

extension CameraEngine: AVCaptureVideoDataOutputSampleBufferDelegate {
    nonisolated func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        autoreleasepool {
            guard let pb = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
            let rawCI = CIImage(cvPixelBuffer: pb)

            latestPreviewLock.lock()
            latestPreviewCI = rawCI
            if rawCI.extent.width > 1, rawCI.extent.height > 1 {
                // Ensure portrait displayed aspect (~0.75) when connection is rotated 90°/270° (C-T1)!
                let angle = Int(connection.videoRotationAngle.rounded()) % 360
                let isPortraitRotated = (angle == 90 || angle == 270)
                let dispW = isPortraitRotated ? min(rawCI.extent.width, rawCI.extent.height) : rawCI.extent.width
                let dispH = isPortraitRotated ? max(rawCI.extent.width, rawCI.extent.height) : rawCI.extent.height
                latestFrameAspect = dispW / dispH
            }
            latestPreviewLock.unlock()

            // Throttle telemetry to ~3Hz so main thread stays silky smooth
            let now = CFAbsoluteTimeGetCurrent()
            if now - lastTelemetryTime >= 0.35, let dev = currentDevice {
                lastTelemetryTime = now
                let iso = dev.iso
                let exp = CMTimeGetSeconds(dev.exposureDuration)
                let ap = Double(dev.lensAperture)
                let ev = LunaAiEngine.ev100(aperture: ap, exposureSec: exp, iso: Double(iso))
                let tier = LunaAiEngine.sceneTier(ev100: ev, iso: Double(iso))
                let prevTele = telemetryBox.withLock { $0 }
                if abs(iso - prevTele.iso) > 15 || abs(exp - prevTele.shutterSec) > 0.002 || tier != prevTele.sceneTier {
                    telemetryBox.withLock {
                        $0.iso = iso
                        $0.shutterSec = exp
                        $0.aperture = ap
                        $0.sceneTier = tier
                    }
                    // Keep renderParams synced with real EXIF exposure & zoom for LeicaDaylight / StockShading / IPE!
                    paramsLock.lock()
                    _renderParams.sceneTier = tier
                    _renderParams.exposureSec = exp
                    _renderParams.zoomRatio = Float(max(0.5, prevTele.zoom))
                    paramsLock.unlock()
                    onMainAsync {
                        self.currentISO = iso
                        self.currentShutterSec = exp
                        self.currentEV100 = ev
                        self.sceneTier = tier
                    }
                }
            }

            // Streaming LUNA Night (backs each frame with CGImage so CVPixelBuffer pool never stalls!)
            if nightActive, let acc = nightAccumulator {
                let elapsed = now - nightStartTime
                let rem = max(0, nightTargetSecs - elapsed)
                let isTripod = levelState.isTripodSteadySnapshot
                let targetSecs = nightTargetSecs
                onMainAsync {
                    self.nightRemainingSec = rem
                    self.captureProgress = min(0.72, 0.72 * elapsed / max(1, targetSecs))
                }
                // Let sensor settle ~0.18s after engaging slow shutter before sampling frame 0
                let sampleInterval = isTripod ? 0.38 : 0.20
                if elapsed >= nightTargetSecs {
                    finishNightCapture()
                } else if elapsed >= 0.18 && now - nightLastSampleTime >= sampleInterval {
                    nightLastSampleTime = now
                    let cropped = ImagePipeline.shared.cropToBody(rawCI, body: renderParams.body)
                    if let cg = ImagePipeline.shared.ciContext.createCGImage(cropped, from: cropped.extent) {
                        let frameCI = CIImage(cgImage: cg)
                        processQueue.async { [weak self] in
                            acc.addFrame(frameCI, isTripod: isTripod)
                            let cnt = acc.frameCount
                            self?.onMainAsync { self?.nightFramesCount = cnt }
                        }
                    }
                }
            }

            // Streaming Smart Long Exposure (C-L1: lock-protected so finishLongExposure + drainProcessQueue are 100% race-free!)
            var shouldFinishLongExp = false
            longExpLock.lock()
            if longExpActive, let acc = longExpAccumulator {
                let elapsed = now - longExpStartTime
                let targetSecs = longExpTargetSecs
                let maxSec = targetSecs > 0 ? targetSecs : 60.0
                let isTripod = levelState.isTripodSteadySnapshot
                onMainAsync {
                    self.longExpElapsedSec = elapsed
                    if targetSecs > 0 {
                        self.captureProgress = min(0.80, 0.80 * elapsed / targetSecs)
                    }
                }
                if elapsed >= maxSec {
                    shouldFinishLongExp = true
                    longExpLock.unlock()
                } else if now - longExpLastFrameTime >= 0.10 {
                    longExpLastFrameTime = now
                    let wantPreview = (now - longExpLastPreviewTime >= 0.30)
                    if wantPreview { longExpLastPreviewTime = now }
                    let body = renderParams.body
                    // Render CGImage copy before unlocking, or enqueue onto processQueue while holding longExpLock!
                    let cropped = ImagePipeline.shared.cropToBody(rawCI, body: body)
                    if let cg = ImagePipeline.shared.ciContext.createCGImage(cropped, from: cropped.extent) {
                        let frameCI = CIImage(cgImage: cg)
                        // Non-blocking O(1) enqueue under longExpLock guarantees finishLongExposure's drainProcessQueue
                        // sees EVERY enqueued addFrame/renderPreview block before touching `acc.renderFull()`!
                        processQueue.async { [weak self] in
                            acc.addFrame(frameCI, isTripod: isTripod)
                            let cnt = acc.frameCount
                            if wantPreview, let prev = acc.renderPreview(maxEdge: 720) {
                                self?.onMainAsync {
                                    self?.longExpFramesCount = cnt
                                    self?.longExpPreviewImage = prev
                                }
                            } else {
                                self?.onMainAsync { self?.longExpFramesCount = cnt }
                            }
                        }
                    }
                    longExpLock.unlock()
                } else {
                    longExpLock.unlock()
                }
            } else {
                longExpLock.unlock()
            }
            if shouldFinishLongExp {
                finishLongExposure()
            }

            // Direct off-main-thread Metal render on pre-scaled drawable bounds!
            let params = renderParams
            let iso = telemetryBox.withLock { $0.iso }
            previewView.renderOffMainThread(rawCI: rawCI) { fittedCI in
                ImagePipeline.shared.applyGrading(to: fittedCI, params: params, iso: iso, isPreview: true)
            }
        }
    }
}

// MARK: - AVCapturePhotoCaptureDelegate (Multi-Shot Keyed by uniqueID)

extension CameraEngine: AVCapturePhotoCaptureDelegate {
    nonisolated func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        let uid = photo.resolvedSettings.uniqueID
        if let err = error {
            captureMapLock.lock()
            let pending = pendingCaptures.removeValue(forKey: uid)
            captureMapLock.unlock()
            pending?.timeoutWork?.cancel()
            pending?.imageContinuation?.resume(throwing: err)
            pending?.dataContinuation?.resume(throwing: err)
            return
        }
        guard let data = photo.fileDataRepresentation() else {
            // Do not prematurely discard an already-stored companion component in mixed RAW+JPEG captures;
            // didFinishCaptureFor will cleanly succeed if JPEG arrived or fail (code 31) if JPEG is absent.
            return
        }
        captureMapLock.lock()
        if var entry = pendingCaptures[uid] {
            if photo.isRawPhoto {
                entry.rawData = data
            } else {
                entry.jpegData = data
            }
            pendingCaptures[uid] = entry
        }
        captureMapLock.unlock()
    }

    nonisolated func photoOutput(_ output: AVCapturePhotoOutput, didFinishCaptureFor resolvedSettings: AVCaptureResolvedPhotoSettings, error: Error?) {
        let uid = resolvedSettings.uniqueID
        captureMapLock.lock()
        let pending = pendingCaptures.removeValue(forKey: uid)
        captureMapLock.unlock()
        guard let entry = pending else { return }
        entry.timeoutWork?.cancel()

        if let err = error {
            entry.imageContinuation?.resume(throwing: err)
            entry.dataContinuation?.resume(throwing: err)
            return
        }
        guard let jpg = entry.jpegData else {
            let err = NSError(domain: "XPanLeica", code: 31, userInfo: [NSLocalizedDescriptionKey: "Failed to capture photo data"])
            entry.imageContinuation?.resume(throwing: err)
            entry.dataContinuation?.resume(throwing: err)
            return
        }
        var exif = ImagePipeline.shared.extractExif(from: jpg)
        let snapTele = telemetryBox.withLock { $0 }
        if exif.focal35 == nil { exif.focal35 = snapTele.focalMM }
        if exif.iso == nil { exif.iso = Int(snapTele.iso) }
        if exif.fNumber == nil { exif.fNumber = snapTele.aperture }
        if exif.exposureTime == nil { exif.exposureTime = snapTele.shutterSec }

        if let dataCont = entry.dataContinuation {
            dataCont.resume(returning: (jpg, exif, entry.rawData))
            return
        }
        guard let ui = ImagePipeline.shared.decodeUpright(from: jpg, maxEdge: Int.max) else {
            entry.imageContinuation?.resume(throwing: NSError(domain: "XPanLeica", code: 31, userInfo: [NSLocalizedDescriptionKey: "Failed to decode captured photo"]))
            return
        }
        entry.imageContinuation?.resume(returning: (ui, exif, entry.rawData))
    }
}
