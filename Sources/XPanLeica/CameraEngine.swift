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
    @Published var orientation: DeviceCaptureOrientation = .portrait

    private let steadyBox = OSAllocatedUnfairLock(initialState: false)

    nonisolated init() {}

    nonisolated var isTripodSteadySnapshot: Bool {
        steadyBox.withLock { $0 }
    }

    func update(roll: Double, pitch: Double, isTripodSteady: Bool, orientation: DeviceCaptureOrientation) {
        self.rollDeg = roll
        self.pitchDeg = pitch
        self.isTripodSteady = isTripodSteady
        if self.orientation != orientation {
            self.orientation = orientation
        }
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
    var onWindowAttached: (() -> Void)?

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil {
            onWindowAttached?()
        }
    }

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
    @Published var deviceOrientation: DeviceCaptureOrientation = .portrait
    @Published var doubleExpFirstShot: UIImage?
    @Published var doubleExpFirstOrientation: DeviceCaptureOrientation = .portrait
    @Published var nightRemainingSec: Double = 0
    @Published var nightFramesCount: Int = 0
    @Published var longExpElapsedSec: Double = 0
    @Published var longExpTargetSec: Double = 0
    @Published var longExpFramesCount: Int = 0
    @Published var longExpPreviewImage: UIImage?
    @Published var longExpCaptureOrientation: DeviceCaptureOrientation = .portrait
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
        set {
            paramsLock.lock()
            let lightChanged = _renderParams.authenticLighting != newValue.authenticLighting
            _renderParams = newValue
            paramsLock.unlock()
            if lightChanged {
                sessionQueue.async { [weak self] in
                    guard let self, let dev = self.currentDevice else { return }
                    self.applyToneMapping(to: dev)
                }
            }
        }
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
    /// Main camera paired with the LiDAR scanner (Pro models). Stands in for `physicalWide` only while the aperture effect is on.
    private nonisolated(unsafe) var physicalLiDAR: AVCaptureDevice?
    private nonisolated let lidarWantedBox = OSAllocatedUnfairLock(initialState: false)
    private nonisolated(unsafe) var lidarZoomOK = true   // sessionQueue
    private nonisolated(unsafe) var lidarFailed = false  // sessionQueue
    private nonisolated let depthOutput = AVCaptureDepthDataOutput()
    private nonisolated let depthQueue = DispatchQueue(label: "com.xpanleica.lidar", qos: .userInitiated)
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
    private var rotationCoordinator: AVCaptureDevice.RotationCoordinator?
    private nonisolated(unsafe) var previewRotationObserver: NSKeyValueObservation?
    private var rotationCoordinatorDeviceID: String?
    /// Native portrait-upright `videoRotationAngle` for the active sensor (90° on iPhone 16 & below / back cameras;
    /// 0° on iPhone 17+ front square sensor), resolved dynamically from `AVCaptureDevice.RotationCoordinator`.
    private nonisolated let portraitBaseAngleBox = OSAllocatedUnfairLock<CGFloat>(initialState: 90)
    private nonisolated let devicePortraitAngleCache = OSAllocatedUnfairLock<[String: CGFloat]>(initialState: [:])
    private nonisolated let activeDeviceIDBox = OSAllocatedUnfairLock<String?>(initialState: nil)
    private nonisolated(unsafe) var tapFocusResumeWork: DispatchWorkItem?
    private nonisolated(unsafe) var focusSettleTimeoutWork: DispatchWorkItem?
    private nonisolated(unsafe) var focusGeneration: Int = 0
    private nonisolated(unsafe) var tapFocusGraceUntil: CFAbsoluteTime = 0
    private struct BurstPreLockSnapshot {
        let focusMode: AVCaptureDevice.FocusMode
        let exposureMode: AVCaptureDevice.ExposureMode
        let whiteBalanceMode: AVCaptureDevice.WhiteBalanceMode
    }
    private nonisolated(unsafe) var burstPreLockSnapshot: BurstPreLockSnapshot?
    private nonisolated(unsafe) var pendingAeAfHardLock: Bool = false
    private nonisolated(unsafe) var sessionIsAeAfLocked: Bool = false
    private nonisolated(unsafe) var sessionIsTapFocusActive: Bool = false
    private nonisolated(unsafe) var sessionFlashMode: Int = 0
    private nonisolated(unsafe) var sessionIsFrontCamera: Bool = false
    private nonisolated(unsafe) var isManualExposureActive: Bool = false
    private nonisolated(unsafe) var lastManualParams = ManualCamParams()
    private nonisolated let specialExposureGenBox = OSAllocatedUnfairLock(initialState: 0)
    private nonisolated(unsafe) var sessionUsedSpecialExposure: Bool = false
    private nonisolated let orientationBox = OSAllocatedUnfairLock(initialState: DeviceCaptureOrientation.portrait)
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

    private final class AsyncPromise<T>: @unchecked Sendable {
        private struct Waiter {
            let id: Int
            let cont: CheckedContinuation<T, Error>
        }
        private enum State {
            case pending(nextID: Int, waiters: [Waiter], cancelledIDs: Set<Int>)
            case resolved(Result<T, Error>)
        }
        private let state = OSAllocatedUnfairLock(initialState: State.pending(nextID: 1, waiters: [], cancelledIDs: []))

        func resolve(_ result: Result<T, Error>) {
            let waiters: [Waiter] = state.withLock { st in
                guard case .pending(_, let list, _) = st else { return [] }
                st = .resolved(result)
                return list
            }
            for w in waiters { w.cont.resume(with: result) }
        }

        private func allocateWaiterID() -> Int {
            state.withLock { st in
                guard case .pending(let nextID, let list, let dead) = st else { return 0 }
                st = .pending(nextID: nextID + 1, waiters: list, cancelledIDs: dead)
                return nextID
            }
        }

        private func cancelWaiter(id: Int) {
            guard id != 0 else { return }
            let cancelled: CheckedContinuation<T, Error>? = state.withLock { st in
                guard case .pending(let nextID, var list, var dead) = st else { return nil }
                if let idx = list.firstIndex(where: { $0.id == id }) {
                    let removed = list.remove(at: idx)
                    st = .pending(nextID: nextID, waiters: list, cancelledIDs: dead)
                    return removed.cont
                } else {
                    // M8: onCancel fired before continuation registered — record in dead-set under the same lock
                    // so registration resumes immediately with CancellationError instead of leaking!
                    dead.insert(id)
                    st = .pending(nextID: nextID, waiters: list, cancelledIDs: dead)
                    return nil
                }
            }
            cancelled?.resume(throwing: CancellationError())
        }

        func value() async throws -> T {
            let wid = allocateWaiterID()
            return try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { cont in
                    let immediate: Result<T, Error>? = state.withLock { st in
                        switch st {
                        case .resolved(let res):
                            return res
                        case .pending(let nextID, var list, var dead):
                            if dead.remove(wid) != nil || Task.isCancelled {
                                st = .pending(nextID: nextID, waiters: list, cancelledIDs: dead)
                                return .failure(CancellationError())
                            }
                            list.append(Waiter(id: wid, cont: cont))
                            st = .pending(nextID: nextID, waiters: list, cancelledIDs: dead)
                            return nil
                        }
                    }
                    if let res = immediate { cont.resume(with: res) }
                }
            } onCancel: {
                self.cancelWaiter(id: wid)
            }
        }
    }

    private struct PendingPhotoCapture {
        let imageContinuation: OnceContinuation<(UIImage, ExifMetadata, Data?)>?
        let dataContinuation: OnceContinuation<(Data, ExifMetadata, Data?)>?
        var exposureCompletePromise: AsyncPromise<Void>?
        var dataPromise: AsyncPromise<(Data, ExifMetadata, Data?)>?
        var rawData: Data?
        var jpegData: Data?
        var timeoutWork: DispatchWorkItem?
        var metricDepth: ApertureDepthMap? = nil
        // State at the shutter press: by the time the photo arrives the phone may be turned or on another lens
        let shutterOrientation: Int
        let wasLiDARDevice: Bool
        let deviceZoom: Double
        let focusMirrored: Bool
    }

    /// B4: Mutable single-owner payload boxes so input Data / CIImage arrays are released BEFORE full-res grading/finalize!
    private final class MultiFrameJobPayload: @unchecked Sendable {
        var jpegDataList: [Data]
        var rawDngs: [Data]
        init(jpegDataList: [Data], rawDngs: [Data]) {
            self.jpegDataList = jpegDataList
            self.rawDngs = rawDngs
        }
    }

    private final class NightStackJobPayload: @unchecked Sendable {
        var frames: [(ci: CIImage, isLinear: Bool)]
        var highlightAnchor: CIImage?
        init(frames: [(ci: CIImage, isLinear: Bool)], highlightAnchor: CIImage?) {
            self.frames = frames
            self.highlightAnchor = highlightAnchor
        }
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
            payload: MultiFrameJobPayload,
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
            payload: NightStackJobPayload,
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

    // Night / Long Exposure state
    private struct NightCaptureControl: @unchecked Sendable {
        var active: Bool = false
        var stopRequested: Bool = false
        var framesCaptured: Int = 0
        var task: Task<Void, Never>? = nil
        var timer: DispatchSourceTimer? = nil
    }
    private nonisolated let nightControlBox = OSAllocatedUnfairLock(initialState: NightCaptureControl())
    private nonisolated var nightActive: Bool {
        get { nightControlBox.withLock { $0.active } }
        set { nightControlBox.withLock { $0.active = newValue } }
    }
    private nonisolated var isNightRunningOrStopping: Bool {
        nightControlBox.withLock { $0.active || $0.task != nil }
    }

    private nonisolated let longExpLock = NSLock()
    private nonisolated(unsafe) var longExpAccumulator: LongExposureAccumulator?
    private nonisolated(unsafe) var longExpActive = false
    private nonisolated(unsafe) var longExpOrientation: DeviceCaptureOrientation = .portrait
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
        self.previewView.onWindowAttached = { [weak self] in
            self?.refreshRotationCoordinatorForActiveDevice()
        }
        discoverPhysicalHardware()
    }

    deinit {
        cancelAllPendingCaptures(message: "Camera engine deallocated")
        focusAdjustingObserver?.invalidate()
        previewRotationObserver?.invalidate()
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
        physicalLiDAR = AVCaptureDevice.default(.builtInLiDARDepthCamera, for: .video, position: .back)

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
        // B1 + B2: deterministically terminate Night/LongExp/Burst and restore normal exposure/FPS BEFORE stopping session!
        stopBurstCapture()
        cancelNightCaptureHard()
        _ = specialExposureGenBox.withLock { $0 += 1; return $0 }

        var abortedLongExp = false
        longExpLock.lock()
        if longExpActive {
            longExpActive = false
            longExpAccumulator = nil
            abortedLongExp = true
        }
        longExpLock.unlock()
        if abortedLongExp {
            endExclusiveCapture()
            onMain {
                self.longExpPreviewImage = nil
                self.longExpElapsedSec = 0
                self.longExpFramesCount = 0
                self.isCapturing = false
            }
        }

        cancelAllPendingCaptures(message: "Camera session stopped")
        sessionQueue.async { [weak self] in
            guard let self = self else { return }
            self.burstPreLockSnapshot = nil
            if let dev = self.currentDevice {
                self.restoreExposureOnDevice(dev, forceUnlockExposure: true)
            }
            self.session.stopRunning()
        }
        motionManager.stopDeviceMotionUpdates()
    }

    /// Safe AVFoundation device configuration lock helper (B3): NEVER calls `unlockForConfiguration()` if lock threw!
    @discardableResult
    nonisolated private func withDeviceLock(_ dev: AVCaptureDevice, _ body: (AVCaptureDevice) -> Void) -> Bool {
        do {
            try dev.lockForConfiguration()
        } catch {
            return false
        }
        defer { dev.unlockForConfiguration() }
        body(dev)
        return true
    }

    /// Authentic Lighting: one tone curve for the whole picture instead of Apple's local HDR. This also switches off multi-frame
    /// fusion and applies to the viewfinder. Attaching a camera resets it, so call this after every commitConfiguration.
    nonisolated private func applyToneMapping(to dev: AVCaptureDevice) {
        let on = renderParams.authenticLighting
        withDeviceLock(dev) { dev in
            // Setting it on an unsupported format throws an Objective-C exception
            guard dev.activeFormat.isGlobalToneMappingSupported, dev.isGlobalToneMappingEnabled != on else { return }
            dev.isGlobalToneMappingEnabled = on
        }
    }

    nonisolated private func cancelAllPendingCaptures(message: String) {
        captureMapLock.lock()
        let entries = Array(pendingCaptures.values)
        pendingCaptures.removeAll()
        captureMapLock.unlock()
        let err = NSError(domain: "XPanLeica", code: 32, userInfo: [NSLocalizedDescriptionKey: message])
        for entry in entries {
            entry.timeoutWork?.cancel()
            entry.exposureCompletePromise?.resolve(.failure(err))
            entry.dataPromise?.resolve(.failure(err))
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
        let targetKind: PhysicalLensKind = wantFront ? .front : .wide
        if let targetDev = device(for: targetKind) {
            // Resolve exact sensor portrait rotation angle (90° on iPhone 16 & below / back lenses; 0° on iPhone 17+
            // front square sensor) on MainActor BEFORE sessionQueue enters beginConfiguration().
            _ = installRotationCoordinator(for: targetDev)
        }
        sessionQueue.async { [weak self] in
            guard let self = self else { return }
            self.sessionIsFrontCamera = wantFront
            self.session.beginConfiguration()
            self.session.sessionPreset = .photo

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
                self.activeDeviceIDBox.withLock { $0 = dev.uniqueID }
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
            self.applyToneMapping(to: dev)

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
        configureDepthDelivery(for: dev)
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

    /// Turns LiDAR depth on or off. Safe to call at any time; a no-op on phones without LiDAR.
    func setLiDARDepthWanted(_ wanted: Bool) {
        lidarWantedBox.withLock { $0 = wanted }
        if !wanted { ApertureDepthEstimator.shared.clearLiDAR() }
        sessionQueue.async { [weak self] in self?.applyLiDARPreference() }
    }

    nonisolated private func applyLiDARPreference() {
        dispatchPrecondition(condition: .onQueue(sessionQueue))
        guard activePhysicalKind == .wide, let cur = currentDevice,
              let target = device(for: .wide), target.uniqueID != cur.uniqueID else { return }
        // Never pull the camera out from under a photo that is still being captured
        guard currentInFlightSingles() == 0, captureMapLock.withLock({ pendingCaptures.isEmpty }) else {
            sessionQueue.asyncAfter(deadline: .now() + 0.4) { [weak self] in self?.applyLiDARPreference() }
            return
        }
        switchPhysicalLens(to: .wide, localZoom: cur.videoZoomFactor)
    }

    /// Adds depth delivery while the LiDAR camera is attached and removes every trace of it otherwise.
    /// Call inside begin/commitConfiguration, after the input is attached.
    nonisolated private func configureDepthDelivery(for dev: AVCaptureDevice) {
        let on = dev.deviceType == .builtInLiDARDepthCamera
        if on {
            if !session.outputs.contains(depthOutput), session.canAddOutput(depthOutput) {
                session.addOutput(depthOutput)
                depthOutput.isFilteringEnabled = false // holes are handled by the fusion, not smoothed over
                depthOutput.alwaysDiscardsLateDepthData = true
                depthOutput.setDelegate(self, callbackQueue: depthQueue)
            }
        } else if session.outputs.contains(depthOutput) {
            session.removeOutput(depthOutput)
        }
        if photoOutput.isDepthDataDeliverySupported {
            photoOutput.isDepthDataDeliveryEnabled = on
        }
    }

    nonisolated private func device(for kind: PhysicalLensKind) -> AVCaptureDevice? {
        switch kind {
        case .ultraWide, .macro: return physicalUW ?? physicalWide
        case .wide:
            let lidar = lidarZoomOK && !lidarFailed && lidarWantedBox.withLock { $0 }
            return (lidar ? physicalLiDAR : nil) ?? physicalWide
        case .telephoto: return physicalTele ?? physicalWide
        case .front: return physicalFront
        }
    }

    /// Applies smooth normal-mode frame duration bounds (60fps ceiling, >=15fps floor) strictly clamped to `dev.activeFormat`.
    nonisolated private func applyNormalFrameRateBounds(to dev: AVCaptureDevice) {
        dev.activeVideoMinFrameDuration = .invalid
        dev.activeVideoMaxFrameDuration = .invalid
        dev.activeMaxExposureDuration = .invalid
        if let range = dev.activeFormat.videoSupportedFrameRateRanges.max(by: { $0.maxFrameRate < $1.maxFrameRate }) {
            let targetFps = min(60.0, range.maxFrameRate)
            if targetFps >= 24.0 {
                let minDur = CMTime(value: 1, timescale: CMTimeScale(targetFps))
                dev.activeVideoMinFrameDuration = max(range.minFrameDuration, min(range.maxFrameDuration, minDur))
            }
            let floorFps = max(range.minFrameRate, min(range.maxFrameRate, 15.0))
            let maxDur = CMTime(value: 1, timescale: CMTimeScale(floorFps))
            dev.activeVideoMaxFrameDuration = max(range.minFrameDuration, min(range.maxFrameDuration, maxDur))
        }
    }

    /// Configures AF-C + AE-C + smooth autofocus + high frame rate on the active physical device.
    nonisolated private func configureContinuousAutoFocus(on dev: AVCaptureDevice, zoomFactor: CGFloat) {
        withDeviceLock(dev) { dev in
            // Reset any stale slow exposure/frame duration bounds and apply smooth normal preview FPS
            applyNormalFrameRateBounds(to: dev)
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
        }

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

    nonisolated private static func normalizedQuarterTurnAngle(_ angle: CGFloat) -> CGFloat {
        let snapped = (Int((angle / 90.0).rounded()) * 90) % 360
        return CGFloat(snapped < 0 ? snapped + 360 : snapped)
    }

    /// Installs `AVCaptureDevice.RotationCoordinator` against our portrait-locked `previewView.layer` so
    /// every sensor (including the portrait-native square front sensor on iPhone 17+) gets its exact upright angle.
    @discardableResult
    private func installRotationCoordinator(for dev: AVCaptureDevice) -> CGFloat {
        let hasWindow = (previewView.window != nil)
        let coordinator = AVCaptureDevice.RotationCoordinator(device: dev, previewLayer: previewView.layer)
        rotationCoordinator = coordinator
        rotationCoordinatorDeviceID = dev.uniqueID
        previewRotationObserver?.invalidate()

        let resolvedAngle: CGFloat
        if hasWindow {
            let angle = Self.normalizedQuarterTurnAngle(coordinator.videoRotationAngleForHorizonLevelPreview)
            devicePortraitAngleCache.withLock { $0[dev.uniqueID] = angle }
            resolvedAngle = angle
        } else {
            // `videoRotationAngleForHorizonLevelPreview` returns 0 until previewView is in a window;
            // fall back to cached value or 90° until `didMoveToWindow()` refreshes it.
            resolvedAngle = devicePortraitAngleCache.withLock { $0[dev.uniqueID] } ?? 90
        }
        portraitBaseAngleBox.withLock { $0 = resolvedAngle }

        let expectedID = dev.uniqueID
        previewRotationObserver = coordinator.observe(\.videoRotationAngleForHorizonLevelPreview, options: [.new]) { [weak self] coord, _ in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self = self,
                          self.rotationCoordinatorDeviceID == expectedID,
                          self.previewView.window != nil else { return }
                    let angle = Self.normalizedQuarterTurnAngle(coord.videoRotationAngleForHorizonLevelPreview)
                    self.devicePortraitAngleCache.withLock { $0[expectedID] = angle }
                    let prev = self.portraitBaseAngleBox.withLock { val -> CGFloat in
                        let old = val
                        val = angle
                        return old
                    }
                    if prev != angle {
                        self.sessionQueue.async { [weak self] in
                            guard let self = self, self.currentDevice?.uniqueID == expectedID else { return }
                            self.updateVideoConnections()
                        }
                    }
                }
            }
        }
        return resolvedAngle
    }

    private func refreshRotationCoordinatorForActiveDevice() {
        guard previewView.window != nil else { return }
        let allDevices = [physicalUW, physicalWide, physicalTele, physicalFront, physicalLiDAR].compactMap { $0 }
        for dev in allDevices {
            let probe = AVCaptureDevice.RotationCoordinator(device: dev, previewLayer: previewView.layer)
            let angle = Self.normalizedQuarterTurnAngle(probe.videoRotationAngleForHorizonLevelPreview)
            devicePortraitAngleCache.withLock { $0[dev.uniqueID] = angle }
        }

        let activeID = activeDeviceIDBox.withLock { $0 }
        let activeDev = allDevices.first(where: { $0.uniqueID == activeID })
            ?? device(for: isFrontCamera ? .front : .wide)
        guard let dev = activeDev else { return }

        let prev = portraitBaseAngleBox.withLock { $0 }
        let next = installRotationCoordinator(for: dev)
        if prev != next {
            let expectedID = dev.uniqueID
            sessionQueue.async { [weak self] in
                guard let self = self, self.currentDevice?.uniqueID == expectedID else { return }
                self.updateVideoConnections()
            }
        }
    }

    nonisolated private func updateVideoConnections() {
        // Viewfinder stays portrait-locked to match the portrait UI shell using the active sensor's exact
        // portrait angle from AVCaptureDevice.RotationCoordinator (90° on iPhone 16 & below / back lenses;
        // 0° on iPhone 17+ front square sensor).
        let portraitAngle = portraitBaseAngleBox.withLock { $0 }
        if let conn = videoOutput.connection(with: .video) {
            if conn.isVideoRotationAngleSupported(portraitAngle) {
                conn.videoRotationAngle = portraitAngle
            }
            if conn.isVideoMirroringSupported {
                conn.isVideoMirrored = sessionIsFrontCamera
            }
        }
        _ = applyPhotoOrientation(override: nil)
    }

    /// Updates `photoOutput`'s hardware videoRotationAngle from live gravity orientation (or explicit burst override)
    /// right before capture so landscape/portrait/upside-down photos save right-side-up even with Portrait Lock ON!
    @discardableResult
    nonisolated private func applyPhotoOrientation(override: DeviceCaptureOrientation? = nil) -> DeviceCaptureOrientation {
        let orient = override ?? orientationBox.withLock { $0 }
        let portraitAngle = portraitBaseAngleBox.withLock { $0 }
        if let pConn = photoOutput.connection(with: .video) {
            let angle = orient.photoRotationAngle(isFrontCamera: sessionIsFrontCamera, portraitBaseAngle: portraitAngle)
            if pConn.isVideoRotationAngleSupported(angle) {
                pConn.videoRotationAngle = angle
            }
            if pConn.isVideoMirroringSupported {
                pConn.isVideoMirrored = sessionIsFrontCamera
            }
        }
        return orient
    }

    /// Normally both connections mirror the front camera; a sensor that supports it on only one of them needs the focus point flipped.
    nonisolated private var photoMirroringDiffersFromPreview: Bool {
        guard let photo = photoOutput.connection(with: .video), let preview = videoOutput.connection(with: .video) else { return false }
        return photo.isVideoMirrored != preview.isVideoMirrored
    }

    // MARK: - Motion / Gravity Orientation & Spirit Level (Updates Isolated SpiritLevelState ONLY!)

    private func startMotionUpdates() {
        guard motionManager.isDeviceMotionAvailable else { return }
        motionManager.deviceMotionUpdateInterval = 1.0 / 24.0
        motionManager.startDeviceMotionUpdates(to: .main) { [weak self] motion, _ in
            dispatchPrecondition(condition: .onQueue(.main))
            guard let self = self, let m = motion else { return }
            let gx = m.gravity.x
            let gy = m.gravity.y
            let gz = m.gravity.z

            // Hysteresis gravity orientation detector (ignores flat-on-table |gz| > 0.82 so orientation stays stable)
            var activeOrient = self.orientationBox.withLock { $0 }
            if abs(gz) < 0.82 {
                let absX = abs(gx)
                let absY = abs(gy)
                var nextOrient = activeOrient
                if absX > 0.62 && absX > absY * 1.25 {
                    nextOrient = (gx < 0) ? .landscapeLeft : .landscapeRight
                } else if absY > 0.62 && absY > absX * 1.25 {
                    nextOrient = (gy < 0) ? .portrait : .portraitUpsideDown
                }
                if nextOrient != activeOrient {
                    let committed = nextOrient
                    activeOrient = committed
                    self.orientationBox.withLock { $0 = committed }
                    MainActor.assumeIsolated {
                        self.deviceOrientation = committed
                    }
                }
            }

            // Orientation-relative horizon roll (0° = level in portrait AND landscape!)
            let rollRad: Double
            switch activeOrient {
            case .portrait:           rollRad = atan2(gx, -gy)
            case .portraitUpsideDown: rollRad = atan2(-gx, gy)
            case .landscapeLeft:      rollRad = atan2(-gy, -gx)
            case .landscapeRight:     rollRad = atan2(gy, gx)
            }
            let roll = rollRad * 180.0 / .pi
            let pitch = atan2(gz, sqrt(gx * gx + gy * gy)) * 180.0 / .pi
            let rotRate = sqrt(
                m.rotationRate.x * m.rotationRate.x +
                m.rotationRate.y * m.rotationRate.y +
                m.rotationRate.z * m.rotationRate.z
            )
            // Compiler-enforced @MainActor update on SpiritLevelState (OperationQueue.main guarantees main thread)
            MainActor.assumeIsolated {
                self.levelState.update(roll: roll, pitch: pitch, isTripodSteady: rotRate < 0.035, orientation: activeOrient)
            }
        }
    }

    // MARK: - Physical Lens Switching (FORCED Telephoto + Manual Macro Control!)

    func toggleMacroMode() {
        guard !isFrontCamera && hasUltraWideMacro else { return }
        guard !isCapturing && !nightActive && !isLongExposureActive() else { return }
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
        guard !isCapturing && !nightActive && !isLongExposureActive() else { return }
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
        // LiDAR depth only covers the low zoom range; past it the plain main camera takes over (with hysteresis)
        if kind == .wide { lidarZoomOK = localZoom <= (lidarZoomOK ? 2.1 : 2.01) }
        guard let targetDev = device(for: kind) else { return }
        // H1: never swap physical devices mid-Night/LongExp/Burst capture
        guard !nightActive && !isLongExposureActive() else { return }

        if currentDevice?.uniqueID == targetDev.uniqueID && activePhysicalKind == kind {
            // Already on the right physical sensor — just update zoom smoothly!
            applyLocalZoomOnly(localZoom, on: targetDev)
            return
        }

        // H1: restore old device BEFORE detaching it so custom slow shutter is never stranded on the old sensor!
        if let oldDev = currentDevice, oldDev.uniqueID != targetDev.uniqueID {
            self.burstPreLockSnapshot = nil
            if sessionUsedSpecialExposure || oldDev.exposureMode == .custom {
                restoreExposureOnDevice(oldDev, forceUnlockExposure: true)
            } else {
                _ = specialExposureGenBox.withLock { $0 += 1; return $0 }
            }
        }

        activePhysicalKind = kind
        if currentDevice?.uniqueID != targetDev.uniqueID {
            if let cachedAngle = devicePortraitAngleCache.withLock({ $0[targetDev.uniqueID] }) {
                portraitBaseAngleBox.withLock { $0 = cachedAngle }
            }
            session.beginConfiguration()
            if let old = videoInput { session.removeInput(old) }
            if let newIn = try? AVCaptureDeviceInput(device: targetDev), session.canAddInput(newIn) {
                session.addInput(newIn)
                videoInput = newIn
                currentDevice = targetDev
                activeDeviceIDBox.withLock { $0 = targetDev.uniqueID }
            } else if targetDev.deviceType == .builtInLiDARDepthCamera {
                // Could not attach the LiDAR camera: keep the working one and stop trying
                lidarFailed = true
                if let old = videoInput, session.canAddInput(old) { session.addInput(old) }
                session.commitConfiguration()
                return
            }
            configurePhotoOutputCapabilities(for: targetDev)
            updateVideoConnections()
            session.commitConfiguration()
            applyToneMapping(to: targetDev)
            installSubjectAreaObserver(for: targetDev)
            let devRef = targetDev
            onMainAsync { [weak self] in
                guard let self = self else { return }
                let prev = self.portraitBaseAngleBox.withLock { $0 }
                let next = self.installRotationCoordinator(for: devRef)
                if prev != next {
                    let expectedID = devRef.uniqueID
                    self.sessionQueue.async { [weak self] in
                        guard let self = self, self.currentDevice?.uniqueID == expectedID else { return }
                        self.updateVideoConnections()
                    }
                }
            }
        }

        configureContinuousAutoFocus(on: targetDev, zoomFactor: localZoom)
        if kind == .wide, lidarWantedBox.withLock({ $0 }) {
            // Swapping to the LiDAR twin is invisible to the user, so their manual settings must survive it
            applyManualParamsOnSessionQueue(lastManualParams, dev: targetDev)
        }
        onMainAsync {
            self.activePhysicalLensTag = kind.rawValue
        }
    }

    nonisolated private func applyLocalZoomOnly(_ localZoom: CGFloat, on dev: AVCaptureDevice) {
        let safe = max(dev.minAvailableVideoZoomFactor, min(dev.maxAvailableVideoZoomFactor, localZoom))
        withDeviceLock(dev) { dev in
            if dev.isRampingVideoZoom { dev.cancelVideoZoomRamp() }
            dev.videoZoomFactor = safe
        }
    }

    func toggleFrontBack() {
        guard !isCapturing && !nightActive && !isLongExposureActive() else { return }
        isFrontCamera.toggle()
        if isFrontCamera { macroModeEnabled = false }
        AudioHapticsEngine.shared.playFilterTick()
        configureSession()
    }

    /// Continuous zoom driven by pinch or semicircle curved arc zoom wheel!
    func setContinuousZoom(_ displayZoom: CGFloat) {
        guard !isCapturing && !nightActive && !isLongExposureActive() else { return }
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
            self.withDeviceLock(dev) { dev in
                dev.torchMode = (nextFlash == 2) ? .on : .off
            }
        }
    }

    // MARK: - Focus & Exposure: Accurate Aspect-Fill + 90° Sensor Mapping, KVO Hardware Lock & Continuous AF-C

    /// Converts a touch point in the portrait viewfinder (which aspect-fills the camera buffer)
    /// into native `AVCaptureDevice` unrotated sensor coordinates `[0,1]x[0,1]`, accounting for
    /// both horizontal front-camera mirroring and the sensor's `portraitBaseAngle` (0° on iPhone 17+
    /// front square sensor; 90° on legacy landscape-mounted sensors).
    nonisolated static func convertViewfinderPointToSensorPoint(
        point: CGPoint,
        viewSize: CGSize,
        frameAspect: CGFloat,
        isFrontCamera: Bool,
        portraitBaseAngle: CGFloat = 90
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

        // Undo horizontal mirroring on front camera, then invert the CW portraitBaseAngle rotation:
        let uUnmirrored = isFrontCamera ? (1.0 - uFrame) : uFrame
        let snapped = (Int((portraitBaseAngle / 90.0).rounded()) * 90) % 360
        let normAngle = snapped < 0 ? snapped + 360 : snapped
        let rawSX: CGFloat
        let rawSY: CGFloat
        switch normAngle {
        case 0:
            rawSX = uUnmirrored
            rawSY = vFrame
        case 180:
            rawSX = 1.0 - uUnmirrored
            rawSY = 1.0 - vFrame
        case 270:
            rawSX = 1.0 - vFrame
            rawSY = uUnmirrored
        default: // 90° CW (legacy iPhone 16 & below / all back sensors)
            rawSX = vFrame
            rawSY = 1.0 - uUnmirrored
        }
        let sx = max(0.02, min(0.98, rawSX))
        let sy = max(0.02, min(0.98, rawSY))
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
            withDeviceLock(dev) { dev in
                if dev.isFocusModeSupported(.locked) { dev.focusMode = .locked }
                if !isManualExposureActive && dev.isExposureModeSupported(.locked) { dev.exposureMode = .locked }
                dev.isSubjectAreaChangeMonitoringEnabled = false
            }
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
            self.withDeviceLock(d) { d in
                d.isSubjectAreaChangeMonitoringEnabled = true
            }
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
            isFrontCamera: isFrontCamera,
            portraitBaseAngle: portraitBaseAngleBox.withLock { $0 }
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

            self.withDeviceLock(dev) { dev in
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
            }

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
            isFrontCamera: isFrontCamera,
            portraitBaseAngle: portraitBaseAngleBox.withLock { $0 }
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

            self.withDeviceLock(dev) { dev in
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
            }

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

            self.withDeviceLock(dev) { dev in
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
            }
        }
    }

    func applyManualParams(_ manual: ManualCamParams) {
        sessionQueue.async { [weak self] in
            guard let self = self else { return }
            self.lastManualParams = manual
            guard let dev = self.currentDevice else { return }
            self.applyManualParamsOnSessionQueue(manual, dev: dev)
        }
    }

    nonisolated private func applyManualParamsOnSessionQueue(_ manual: ManualCamParams, dev: AVCaptureDevice) {
        dispatchPrecondition(condition: .onQueue(sessionQueue))
        withDeviceLock(dev) { dev in
            if manual.shutterIndex > 0 || manual.isoIndex > 0 {
                self.isManualExposureActive = true
                // Clear frame-duration bounds so custom slow shutters (e.g. 1/4s, 1/2s) are never clipped
                dev.activeVideoMinFrameDuration = .invalid
                dev.activeVideoMaxFrameDuration = .invalid
                dev.activeMaxExposureDuration = .invalid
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
                if wasManual {
                    self.applyNormalFrameRateBounds(to: dev)
                }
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
        }
    }

    /// Called whenever the user switches capture modes (e.g. leaving Night or Long Exposure).
    /// Immediately stops any active special capture and resets exposure/frame-rate caps so slow shutter NEVER leaks!
    func handleModeChanged(to newMode: CaptureMode, manualParams: ManualCamParams) {
        if nightActive && newMode != .night {
            finishNightCapture()
        }
        if isLongExposureActive() && newMode != .longExp {
            finishLongExposure()
        }
        sessionQueue.async { [weak self] in
            guard let self = self else { return }
            self.lastManualParams = manualParams
            guard let dev = self.currentDevice else { return }
            if self.sessionUsedSpecialExposure || dev.exposureMode == .custom && !self.isManualExposureActive {
                self.restoreExposureOnDevice(dev, forceUnlockExposure: true)
            }
        }
    }

    func hardwareReport() -> String {
        let ver = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.3"
        let bld = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "4"
        var lines: [String] = []
        lines.append("Auri iOS: v\(ver) (Build \(bld))")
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
        lines.append("LiDAR: \(physicalLiDAR == nil ? "No" : (currentDevice?.deviceType == .builtInLiDARDepthCamera ? "Active" : "Yes"))")
        if ApertureSettings.shared.params.enabled {
            lines.append("Aperture: \(ApertureEngine.shared.diagnostics)")
        }
        lines.append("Normal Capture Engine: \(AppSettings.shared.normalAlgo.label)")
        lines.append("Leica Neural Engine: m9_distill MPSGraph (\(LeicaApkEngine.shared.isNeuralModelReady ? "Loaded 655KB" : "Unavailable")) + FilmInput + B43Tone + MadridShader")
        lines.append("Preview Pipeline: NV12 Full-Range -> Off-Main-Thread CAMetalLayer (<=1080px)")
        lines.append("LUT Catalog: \(LutCatalog.shared.all().count) built-in & custom filters (leica.apk CV-Style)")
        return lines.joined(separator: "\n")
    }

    // MARK: - Main Capture Dispatcher & Hold-to-Burst

    func triggerCapture(mode: CaptureMode) {
        if isNightRunningOrStopping { finishNightCapture(); return }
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
            // Native 48MP Pro sensors fuse 4 aligned full-res frames synchronously; 12MP sensors run 6-frame 2x sub-pixel super-res!
            captureMultiFrame(count: activeMaxPhotoMP >= 40 ? 4 : 6, mode: .up)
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
            case let .multiFrame(payload, firstExif, firstDng, params, mode, tier, isoFallback, upscaleFactor, requestedCount):
                await processMultiFrameJob(
                    payload: payload,
                    capturedExif: firstExif,
                    firstDng: firstDng,
                    params: params,
                    mode: mode,
                    sceneTier: tier,
                    currentISOVal: isoFallback,
                    upscaleFactor: upscaleFactor,
                    count: requestedCount
                )
            case let .nightStack(payload, exifFinal, params, dimW, dimH, isTripod):
                await processNightStackJob(
                    payload: payload,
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
                p.lunaBadgeText = "IRO.\(mode.lunaBadgeSuffix)"

                // True 16-bit linear CIRAWFilter path for RAW 1x HDR+ and Process Zero!
                if needRawForAlgo, let rawData = dng {
                    let rawStyle = RawDevelopmentStyle.forPhoto(processZero: algo == .processZero, authenticLighting: params.authenticLighting)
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

            // The Lab edits what the sensor development produced, not Apple's processed JPEG
            var libraryParams = params
            libraryParams.sceneTier = sceneTier
            libraryParams.lunaBadgeText = "IRO.\(mode.lunaBadgeSuffix)"
            let libraryMaster: AuriLibraryStore.Master
            if usedRawPipeline, let dng {
                libraryMaster = .raw(dng, style: .forPhoto(processZero: algo == .processZero, authenticLighting: params.authenticLighting), iso: Float(exif.iso ?? Int(isoFallback)))
            } else {
                libraryMaster = .image(img)
            }
            await AuriLibraryStore.shared.saveCapture(master: libraryMaster, graded: finalImg, params: libraryParams, exif: exif, mode: mode,
                                                      algo: usedRawPipeline ? algo : .hardwareIsp, dng: dng)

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
            let attachDng: Data? = saveRawDng ? dng : nil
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
        payload: MultiFrameJobPayload,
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
        let capturedTotal = max(payload.jpegDataList.count, payload.rawDngs.count)
        do {
            let result: (finalImg: UIImage?, labMaster: UIImage?, alignedCount: Int, usedRealRaw: Bool) = autoreleasepool {
                // B4 + M3: Build CIImages, merge, then immediately release ALL input Data & CIImage buffers
                // BEFORE full-res grading/framing runs!
                var mergedPair: (image: CIImage, ungradedUIImage: UIImage?, alignedCount: Int)?
                var usedRealRaw = false
                autoreleasepool {
                    var ciFrames: [CIImage] = []
                    if isRawMode && !payload.rawDngs.isEmpty {
                        for dng in payload.rawDngs {
                            if let devCI = ImagePipeline.shared.developRawDng(data: dng, style: .forPhoto(processZero: false, authenticLighting: params.authenticLighting), iso: currentISOVal) {
                                ciFrames.append(devCI)
                            }
                        }
                        usedRealRaw = !ciFrames.isEmpty
                    }

                    if ciFrames.isEmpty {
                        ciFrames = payload.jpegDataList.compactMap {
                            CIImage(data: $0, options: [.applyOrientationProperty: true])
                        }
                    }

                    mergedPair = ImagePipeline.shared.mergeMultiFrameCI(
                        ciFrames,
                        upscaleFactor: upscaleFactor,
                        iso: currentISOVal,
                        isLinearInput: usedRealRaw
                    )
                    ciFrames.removeAll()
                    // B4: Drop caller-retained JPEG/RAW Data arrays BEFORE renderFullCI!
                    payload.jpegDataList.removeAll()
                    payload.rawDngs.removeAll()
                }
                guard let mergedResult = mergedPair else {
                    return (nil, nil, 0, usedRealRaw)
                }
                mergedPair = nil

                var p = params
                p.sceneTier = sceneTier
                p.lunaBadgeText = "IRO.\(mode.lunaBadgeSuffix)"
                let finalImg = ImagePipeline.shared.renderFullCI(
                    ciImage: mergedResult.image,
                    params: p,
                    exif: capturedExif,
                    applyCrop: true,
                    applyFrame: p.autoFrame
                )
                return (finalImg, mergedResult.ungradedUIImage, mergedResult.alignedCount, usedRealRaw)
            }

            guard let finalImg = result.finalImg else {
                throw NSError(domain: "XPanLeica", code: 21, userInfo: [NSLocalizedDescriptionKey: "Multi-frame merge failed"])
            }
            if let ungraded = result.labMaster {
                var libraryParams = params
                libraryParams.sceneTier = sceneTier
                libraryParams.lunaBadgeText = "IRO.\(mode.lunaBadgeSuffix)"
                await AuriLibraryStore.shared.saveCapture(master: .image(ungraded), graded: finalImg, params: libraryParams, exif: capturedExif,
                                                          mode: mode, algo: .hardwareIsp, dng: firstDng)
            }
            let entry = LutCatalog.shared.byKey(params.filterKey)
            let tagSuffix = isRawMode ? (result.usedRealRaw ? "HQ RAW" : "HQ") : (isUltraPixel ? "UP" : "HQ")
            let canPair = !params.body.isXPan && !params.autoFrame
            _ = try await ImagePipeline.shared.saveToPhotos(
                image: finalImg,
                exif: capturedExif,
                filterName: "\(entry.name) · \(tagSuffix)",
                rawDngData: firstDng,
                allowGainmap: false,
                canPairRaw: canPair
            )

            let summaryToast: String = {
                if isRawMode {
                    return result.usedRealRaw
                        ? "HQ RAW: Fused \(result.alignedCount)/\(capturedTotal) 16-bit DNG frames"
                        : "Lens has no RAW — fused \(result.alignedCount)/\(capturedTotal) HQ frames"
                } else if isUltraPixel {
                    let mp = Int((finalImg.size.width * finalImg.size.height / 1_000_000.0).rounded())
                    return "Ultra Pixel: Merged \(result.alignedCount)/\(capturedTotal) frames (\(mp)MP)"
                } else {
                    return "HQ: Burst \(capturedTotal) · Merged \(result.alignedCount)/\(capturedTotal) frames"
                }
            }()

            await MainActor.run {
                self.lastSavedThumbnail = finalImg
                // M5: Store ONLY the ungraded merged master in Photo Lab (nil clears any stale previous capture!)
                self.lastCapturedFull = result.labMaster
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
        payload: NightStackJobPayload,
        exifFinal: ExifMetadata,
        params: RenderParams,
        dimW: Int,
        dimH: Int,
        isTripod: Bool
    ) async {
        let inputCount = payload.frames.count
        let finalResult: (finalImg: UIImage?, ungradedMerged: UIImage?, frameCount: Int, aiDenoised: Bool, params: RenderParams) = autoreleasepool {
            guard !payload.frames.isEmpty else { return (nil, nil, 0, false, params) }
            let nightISO = Float(exifFinal.iso ?? 1600)
            let nightExp = exifFinal.exposureTime ?? 0.08
            let acc = LunaNightAccumulator(width: dimW, height: dimH, iso: nightISO, exposureSec: nightExp)
            autoreleasepool {
                let scored = payload.frames.enumerated().map { (idx, item) in
                    (idx: idx, item: item, sharp: LunaNightAccumulator.sharpnessScore(of: item.ci, isLinearInput: item.isLinear))
                }
                let sharpest = scored.max(by: { $0.sharp < $1.sharp }) ?? scored[0]
                let bestSharp = max(sharpest.sharp, 1e-4)
                // Prefer Frame 0 (shutter click!) unless badly blurred; then feed remaining frames sharpest-first
                let anchor = (scored[0].sharp >= bestSharp * 0.78) ? scored[0] : sharpest
                let ordered = [anchor] + scored.filter { $0.idx != anchor.idx }.sorted { $0.sharp > $1.sharp }
                for entry in ordered {
                    acc.addFrame(entry.item.ci, isTripod: isTripod, isLinearInput: entry.item.isLinear)
                }
                if let hi = payload.highlightAnchor {
                    acc.mergeHighlightAnchor(hi, isTripod: isTripod)
                }
                // B4: Release ALL caller-retained Night RAW/JPEG CIImages & Data graphs BEFORE finalize()!
                payload.frames.removeAll()
                payload.highlightAnchor = nil
            }

            // Read straight from UserDefaults: this job runs off the main actor
            let defaults = UserDefaults.standard
            let aiOn = defaults.object(forKey: "night_ai_denoise") as? Bool ?? true
            let aiAmount = aiOn ? Float(defaults.object(forKey: "night_ai_denoise_amt") as? Double ?? 0.85) : 0
            guard let merged = acc.finalize(neuralDenoise: aiAmount) else { return (nil, nil, 0, false, params) }
            var p = params
            p.isNightStack = true
            // Preserve true scene tier (avoid forcing night bin/shoulder when Night Mode was triggered in bright daylight)
            if LeicaLowLightPolicy.isDarkScene(iso: nightISO, expSec: nightExp) {
                p.sceneTier = .dark
            }
            p.lunaBadgeText = "IRO. Night"
            let rendered = ImagePipeline.shared.renderFull(
                image: merged,
                params: p,
                exif: exifFinal,
                applyCrop: false,
                applyFrame: p.autoFrame
            )
            return (rendered, merged, acc.frameCount, acc.usedNeuralDenoise, p)
        }

        if let img = finalResult.finalImg {
            if let ungraded = finalResult.ungradedMerged {
                await AuriLibraryStore.shared.saveCapture(master: .image(ungraded), graded: img, params: finalResult.params, exif: exifFinal,
                                                          mode: .night, algo: .hardwareIsp, dng: nil)
            }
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
                    self.lastCapturedFull = finalResult.ungradedMerged
                    self.lastCapturedExif = exifFinal
                    self.lastErrorToast = "Night Stack: \(finalResult.frameCount)/\(inputCount) frames aligned & fused\(finalResult.aiDenoised ? " · AI Denoise" : "")"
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

        var params = renderParams
        params.aperture.orientation = orientationBox.withLock { $0.rawValue }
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

        // Film Develop holds a frozen frame until the photo is finished, which is too long with the aperture render
        let useFilmDevelop = !fastMode && !isBurst && !params.aperture.enabled && activeSingles == 1 && totalPendingCount() <= 1 && AppSettings.shared.captureFX == .filmDevelop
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
                    qualityPriority: (isBurst || fastMode) ? .speed : .quality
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

    /// Locks current converged AE + AF + AWB on `sessionQueue` for a crisp, flicker-free initial burst.
    /// M2: Snapshots pre-burst focus, exposure, and white balance modes so `restoreExposureOnDevice` restores them faithfully!
    nonisolated private func lockExposureForBurstAsync() async {
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            sessionQueue.async { [weak self] in
                guard let self = self, let dev = self.currentDevice else {
                    cont.resume()
                    return
                }
                self.burstPreLockSnapshot = BurstPreLockSnapshot(
                    focusMode: dev.focusMode,
                    exposureMode: dev.exposureMode,
                    whiteBalanceMode: dev.whiteBalanceMode
                )
                self.withDeviceLock(dev) { dev in
                    if dev.isFocusModeSupported(.locked) { dev.focusMode = .locked }
                    if !self.isManualExposureActive && dev.isExposureModeSupported(.locked) {
                        dev.exposureMode = .locked
                    }
                    if dev.isWhiteBalanceModeSupported(.locked) { dev.whiteBalanceMode = .locked }
                }
                cont.resume()
            }
        }
    }

    /// Fires `count` frames as a tight pipelined burst right at shutter click:
    /// triggers the next frame immediately on hardware `didCapturePhotoFor` (exposure complete!) instead of waiting
    /// for slow JPEG/RAW serialization & CPU decode, and preserves exact capture order `[0..<count]`.
    nonisolated private func captureRapidBurstData(
        count: Int,
        wantRaw: Bool,
        preferBayerOnly: Bool,
        bayerOnlyNoProRaw: Bool,
        useMaxResolution: Bool,
        qualityPriority: AVCapturePhotoOutput.QualityPrioritization,
        orientation: DeviceCaptureOrientation,
        onFrameExposed: @escaping @Sendable (Int) -> Void
    ) async throws -> [(jpeg: Data, exif: ExifMetadata, dng: Data?)] {
        await lockExposureForBurstAsync()
        var dataPromises: [AsyncPromise<(Data, ExifMetadata, Data?)>] = []
        dataPromises.reserveCapacity(count)
        var exposureError: Error?

        for i in 0..<count {
            if Task.isCancelled { break }
            let (exposedPromise, dataPromise) = fireStillPhotoCaptureData(
                wantRaw: wantRaw,
                preferBayerOnly: preferBayerOnly,
                bayerOnlyNoProRaw: bayerOnlyNoProRaw,
                useMaxResolution: useMaxResolution,
                qualityPriority: qualityPriority,
                orientationOverride: orientation
            )
            dataPromises.append(dataPromise)
            // M1: Wait for hardware exposure completion — abort firing further frames on exposure failure/timeout!
            do {
                try await exposedPromise.value()
                onFrameExposed(i + 1)
            } catch {
                exposureError = error
                break
            }
        }

        // Immediately release AE/AF/AWB lock right after the last shutter exposure finishes!
        restoreCameraAfterSpecialCapture(forceUnlockExposure: false)

        // Collect all encoded frames in exact capture order [0..<dataPromises.count]
        var results: [(jpeg: Data, exif: ExifMetadata, dng: Data?)] = []
        results.reserveCapacity(dataPromises.count)
        var firstError: Error? = exposureError
        for promise in dataPromises {
            do {
                let item = try await promise.value()
                results.append((jpeg: item.0, exif: item.1, dng: item.2))
            } catch {
                if firstError == nil { firstError = error }
            }
        }
        if results.isEmpty, let err = firstError {
            throw err
        }
        return results
    }

    private func captureMultiFrame(count: Int, mode: CaptureMode) {
        guard tryBeginExclusiveCapture() else { return }
        let params = renderParams
        let burstOrientation = orientationBox.withLock { $0 }
        let snap = snapshotPreviewUIImage()
        let isRawMode = (mode == .hqRaw)
        let isUltraPixel = (mode == .up)
        let useNative48MP = isUltraPixel && activeMaxPhotoMP >= 40
        let upscaleFactor: CGFloat = isUltraPixel ? (useNative48MP ? 1.0 : 2.0) : 1.0

        let initialLabel: String = {
            switch mode {
            case .hqRaw: return "HQ RAW · Burst"
            case .up: return useNative48MP ? "ULTRA PIXEL · \(activeMaxPhotoMP)MP Burst" : "ULTRA PIXEL · Burst"
            default: return "HQ · Multi-Frame Burst"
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

        multiFrameTask = Task { [weak self] in
            guard let self = self else { return }
            defer { self.endExclusiveCapture() }
            do {
                // True rapid initial burst right at shutter click:
                // - HQ 12MP: .speed ZSL (~4 frames in ~0.35s)
                // - HQ RAW: Bayer .speed at 1x or ProRAW .balanced
                // - Ultra Pixel 48MP: .balanced (preserves full 48MP Quad-Bayer while pipelining exposures back-to-back!)
                // - Ultra Pixel 12MP SR: .speed (6 crisp 12MP frames for 2x sub-pixel super-resolution)
                let burstPriority: AVCapturePhotoOutput.QualityPrioritization = {
                    if isUltraPixel { return useNative48MP ? .balanced : .speed }
                    if isRawMode { return .balanced }
                    return .speed
                }()

                var frames = try await captureRapidBurstData(
                    count: count,
                    wantRaw: isRawMode,
                    preferBayerOnly: isRawMode,
                    bayerOnlyNoProRaw: false,
                    useMaxResolution: useNative48MP,
                    qualityPriority: burstPriority,
                    orientation: burstOrientation,
                    onFrameExposed: { [weak self = self] capturedSoFar in
                        self?.onMainAsync {
                            guard let self = self else { return }
                            self.hqFramesCaptured = capturedSoFar
                            self.captureProgress = 0.40 * Double(capturedSoFar) / Double(max(1, count))
                            if capturedSoFar >= count {
                                self.captureStageLabel = isUltraPixel ? "ULTRA PIXEL · Receiving Burst..." : "HQ · Receiving Burst..."
                            }
                            AudioHapticsEngine.shared.hapticLight()
                        }
                    }
                )

                guard let first = frames.first else {
                    throw NSError(domain: "XPanLeica", code: 22, userInfo: [NSLocalizedDescriptionKey: "No burst frames captured"])
                }
                let capturedExif = first.exif
                let firstDng = first.dng
                let payload = MultiFrameJobPayload(
                    jpegDataList: frames.map { $0.jpeg },
                    rawDngs: frames.compactMap { $0.dng }
                )
                // B4: Immediately drop caller's `frames` tuple array so `payload` is the SOLE owner of burst Data!
                frames.removeAll()

                let snapTele = self.telemetryBox.withLock { $0 }
                let currentISOVal = Float(capturedExif.iso ?? Int(snapTele.iso))
                let tierVal = snapTele.sceneTier

                if isUltraPixel {
                    // Ultra Pixel disables the background queue completely: process synchronously while isCapturing=true
                    // so a second capture cannot overlap with 48MP merge/grading in RAM!
                    await MainActor.run {
                        self.captureStageLabel = "ULTRA PIXEL · Aligning & Merging..."
                        self.captureProgress = 0.56
                    }
                    let capturedTotal = payload.jpegDataList.count

                    let upResult = await Task.detached(priority: .userInitiated) { () -> (finalImg: UIImage?, labMaster: UIImage?, alignedCount: Int) in
                        // B4: Merge and release ALL input JPEG Data & CIImages inside an inner pool BEFORE full-res grading/framing!
                        var mergedPair: (image: CIImage, ungradedUIImage: UIImage?, alignedCount: Int)?
                        autoreleasepool {
                            var ciFrames = payload.jpegDataList.compactMap {
                                CIImage(data: $0, options: [.applyOrientationProperty: true])
                            }
                            mergedPair = ImagePipeline.shared.mergeMultiFrameCI(
                                ciFrames,
                                upscaleFactor: upscaleFactor,
                                iso: currentISOVal
                            )
                            ciFrames.removeAll()
                            payload.jpegDataList.removeAll()
                            payload.rawDngs.removeAll()
                        }
                        guard let mergedResult = mergedPair else { return (nil, nil, 0) }
                        mergedPair = nil
                        return autoreleasepool {
                            var p = params
                            p.sceneTier = tierVal
                            p.lunaBadgeText = "IRO.\(mode.lunaBadgeSuffix)"
                            let finalImg = ImagePipeline.shared.renderFullCI(
                                ciImage: mergedResult.image,
                                params: p,
                                exif: capturedExif,
                                applyCrop: true,
                                applyFrame: p.autoFrame
                            )
                            return (finalImg, mergedResult.ungradedUIImage, mergedResult.alignedCount)
                        }
                    }.value

                    guard let finalImg = upResult.finalImg else {
                        throw NSError(domain: "XPanLeica", code: 22, userInfo: [NSLocalizedDescriptionKey: "Ultra Pixel merge failed"])
                    }

                    await MainActor.run {
                        self.captureStageLabel = "ULTRA PIXEL · Saving..."
                        self.captureProgress = 0.88
                    }
                    if let ungraded = upResult.labMaster {
                        var libraryParams = params
                        libraryParams.sceneTier = tierVal
                        libraryParams.lunaBadgeText = "IRO.\(mode.lunaBadgeSuffix)"
                        await AuriLibraryStore.shared.saveCapture(master: .image(ungraded), graded: finalImg, params: libraryParams, exif: capturedExif,
                                                                  mode: mode, algo: .hardwareIsp, dng: nil)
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
                        // M5: Never store graded `finalImg` into Photo Lab; assign directly so nil clears any stale shot!
                        self.lastCapturedFull = upResult.labMaster
                        self.lastCapturedExif = capturedExif
                        self.lastCapturedRawData = nil
                        self.lastErrorToast = "Ultra Pixel: Merged \(upResult.alignedCount)/\(capturedTotal) frames (\(mp)MP)"
                        self.captureProgress = 1.0
                        self.frozenFrame = nil
                        self.isCapturing = false
                        AudioHapticsEngine.shared.hapticMedium()
                    }
                } else {
                    // HQ / HQ RAW initial burst complete — release viewfinder immediately & merge in background FIFO queue!
                    self.enqueueProcessingJob(
                        .multiFrame(
                            payload: payload,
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
                self.restoreCameraAfterSpecialCapture(forceUnlockExposure: false)
                await MainActor.run {
                    self.frozenFrame = nil
                    self.isCapturing = false
                    self.lastErrorToast = error.localizedDescription
                }
            }
        }
    }

    // MARK: - Complete leica.apk Night Mode (Fast Bayer RAW / OIS Burst + Awaited Custom Exposure + Perceptual Homography + Guaranteed Reset)

    nonisolated private static func computeNightDimensions(forExtent ext: CGRect, maxPixels: Double = 6_500_000) -> (w: Int, h: Int) {
        let ew = max(64.0, Double(ext.width))
        let eh = max(64.0, Double(ext.height))
        let area = ew * eh
        let sc = area > maxPixels ? sqrt(maxPixels / area) : 1.0
        let w = max(64, Int((ew * sc / 2.0).rounded()) * 2)
        let h = max(64, Int((eh * sc / 2.0).rounded()) * 2)
        return (w, h)
    }

    private func startNightCapture() {
        guard tryBeginExclusiveCapture() else { return }
        let secs = Double(AppSettings.shared.nightSeconds)
        let snap = snapshotPreviewUIImage()
        let isTripod = levelState.isTripodSteadySnapshot
        let nightOrient = orientationBox.withLock { $0 }
        let params = renderParams
        let flashFired = (flashMode == 1)
        let nightGen = specialExposureGenBox.withLock { $0 += 1; return $0 }
        let uiStartTime = CFAbsoluteTimeGetCurrent()

        // Smooth 12Hz background countdown ticker so LunaNightOverlay glides at 60fps without stalling @MainActor
        let countdownTimer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
        countdownTimer.schedule(deadline: .now() + 0.08, repeating: 1.0 / 12.0, leeway: .milliseconds(16))
        countdownTimer.setEventHandler { [weak self] in
            guard let self = self else { return }
            let stillActive = self.nightControlBox.withLock { $0.active && !$0.stopRequested }
            guard stillActive else { return }
            let rem = max(0.0, secs - (CFAbsoluteTimeGetCurrent() - uiStartTime))
            self.onMainAsync {
                if self.isCapturing {
                    self.nightRemainingSec = rem
                }
            }
        }

        let prevTimer: DispatchSourceTimer? = nightControlBox.withLock { st in
            let old = st.timer
            st.active = true
            st.stopRequested = false
            st.framesCaptured = 0
            st.timer = countdownTimer
            return old
        }
        prevTimer?.cancel()
        countdownTimer.resume()

        let applyStartUI = {
            self.isCapturing = true
            self.frozenFrame = snap
            self.nightRemainingSec = secs
            self.nightFramesCount = 0
            self.captureProgress = 0.04
            self.captureStageLabel = isTripod ? "NIGHT · Tripod Linear Stack" : "NIGHT · OIS Multi-Frame Stack"
            AudioHapticsEngine.shared.playShutter(isCurtain: true, isX2D: !params.body.isXPan)
        }
        if Thread.isMainThread { applyStartUI() } else { DispatchQueue.main.async(execute: applyStartUI) }

        // Run the entire Night Mode capture & CIRAWFilter development pipeline OFF @MainActor so the UI
        // stays silky-smooth and early-stop shutter taps respond instantaneously!
        let nightWork = Task.detached(priority: .userInitiated) { [weak self] in
            guard let self = self else { return }
            defer {
                let timerToCancel: DispatchSourceTimer? = self.nightControlBox.withLock { st in
                    let t = st.timer
                    st.active = false
                    st.stopRequested = false
                    st.framesCaptured = 0
                    st.task = nil
                    st.timer = nil
                    return t
                }
                timerToCancel?.cancel()
                self.restoreCameraAfterSpecialCapture(forceUnlockExposure: true)
                self.endExclusiveCapture()
            }

            // Evaluate live scene + Bayer RAW availability + lock/await custom night shutter cleanly on sessionQueue!
            let nightSetup = await self.engageSlowShutterForNight(isTripod: isTripod, flashFired: flashFired, generation: nightGen)
            let engagedSlowShutter = nightSetup.engagedSlowShutter
            let useBayerRaw = nightSetup.canUseBayerRaw && !flashFired

            let stillRunning = self.nightControlBox.withLock { $0.active && !$0.stopRequested }
            if stillRunning && !Task.isCancelled {
                await MainActor.run {
                    self.captureStageLabel = useBayerRaw
                        ? (isTripod ? "NIGHT · 16-bit Bayer RAW Tripod" : "NIGHT · 16-bit Bayer RAW Stack")
                        : (isTripod ? "NIGHT · Tripod OIS Stack" : "NIGHT · OIS Multi-Frame Stack")
                }
            }

            let targetFrameCount: Int
            if !engagedSlowShutter {
                // Bright/indoor scene: fast 4-frame clean merge without forcing slow shutter
                targetFrameCount = 4
            } else {
                // Scale target frames sensibly with nightSeconds (3s->6f, 5s->9f, 8s->12f, 10s->14f)
                let byTime = Int((secs * (isTripod ? 1.4 : 2.0)).rounded())
                targetFrameCount = max(6, min(14, byTime))
            }

            // Brief settle after awaited setExposureModeCustom completion so frame 1 uses exact custom exposure
            if !Task.isCancelled && self.nightControlBox.withLock({ $0.active && !$0.stopRequested }) {
                try? await Task.sleep(nanoseconds: engagedSlowShutter ? 80_000_000 : 30_000_000)
            }

            var stillFrames: [(ci: CIImage, isLinear: Bool)] = []
            var capturedExif = self.currentLiveExif()
            var anchorExpSec: Double = 0
            var anchorISO: Float = 0
            var stackDim: (w: Int, h: Int)? = nil
            let startTime = CFAbsoluteTimeGetCurrent()
            let deadline = startTime + max(secs, 2.0) + 1.5
            let maxAttempts = targetFrameCount + 4
            var attempt = 0

            // Continuous zero-sleep burst during the capture window — runs 100% off @MainActor!
            while stillFrames.count < targetFrameCount && attempt < maxAttempts && CFAbsoluteTimeGetCurrent() < deadline {
                let stopNow = self.nightControlBox.withLock { !$0.active || $0.stopRequested }
                // Allow frame 1 to complete on first stop tap only if not cancelled; once >=1 frame exists, break immediately
                if Task.isCancelled || !self.session.isRunning { break }
                if stopNow && !stillFrames.isEmpty { break }
                if stopNow && attempt > 0 { break }

                attempt += 1
                do {
                    let (jpgData, exif, dng) = try await self.captureStillPhotoData(
                        wantRaw: useBayerRaw,
                        preferBayerOnly: true,
                        bayerOnlyNoProRaw: true,
                        useMaxResolution: false,
                        qualityPriority: .speed,
                        orientationOverride: nightOrient
                    )
                    let frameExp = exif.exposureTime ?? 0
                    let frameISO = Float(exif.iso ?? 0)
                    let gateTol = 0.12
                    if stillFrames.isEmpty {
                        capturedExif = exif
                        anchorExpSec = frameExp
                        anchorISO = frameISO
                    } else if !LeicaLowLightPolicy.withinExposureProductGate(
                        anchorExpSec: anchorExpSec, anchorISO: anchorISO,
                        candExpSec: frameExp, candISO: frameISO,
                        tolerance: gateTol
                    ) {
                        continue
                    }

                    // Develop RAW DNG / decode CIImage strictly on this detached background thread!
                    if useBayerRaw, let rawData = dng,
                       let devRaw = ImagePipeline.shared.developRawDng(data: rawData, style: .nightRaw, iso: max(100, frameISO)) {
                        let cropped = ImagePipeline.shared.cropToBody(devRaw, body: params.body)
                        if stackDim == nil { stackDim = Self.computeNightDimensions(forExtent: cropped.extent) }
                        stillFrames.append((ci: cropped, isLinear: true))
                    } else if let srgbCI = CIImage(data: jpgData, options: [.applyOrientationProperty: true]) {
                        let cropped = ImagePipeline.shared.cropToBody(srgbCI, body: params.body)
                        if stackDim == nil { stackDim = Self.computeNightDimensions(forExtent: cropped.extent) }
                        stillFrames.append((ci: cropped, isLinear: false))
                    }
                } catch is CancellationError {
                    break
                } catch {
                    if self.nightControlBox.withLock({ !$0.active || $0.stopRequested }) { break }
                }

                let capturedCount = stillFrames.count
                let userStopped = self.nightControlBox.withLock { st -> Bool in
                    st.framesCaptured = capturedCount
                    return !st.active || st.stopRequested
                }

                let progress = min(0.72, 0.72 * Double(capturedCount) / Double(max(1, targetFrameCount)))
                self.onMainAsync {
                    self.nightFramesCount = capturedCount
                    self.captureProgress = progress
                    if !userStopped {
                        AudioHapticsEngine.shared.hapticLight()
                    }
                }

                if userStopped { break }
            }

            // Capture 1 intentional short-exposure highlight anchor (-2 EV bracket) ONLY when not stopped early!
            var highlightAnchor: CIImage? = nil
            let allowHighlightBracket = self.nightControlBox.withLock { $0.active && !$0.stopRequested }
            if allowHighlightBracket && !Task.isCancelled && self.session.isRunning && engagedSlowShutter && !stillFrames.isEmpty {
                let shortApplied = await self.engageShortHighlightShutterForNightAsync(generation: nightGen)
                if shortApplied && !Task.isCancelled && self.nightControlBox.withLock({ $0.active && !$0.stopRequested }) {
                    try? await Task.sleep(nanoseconds: 60_000_000)
                    if !Task.isCancelled && self.nightControlBox.withLock({ $0.active && !$0.stopRequested }) {
                        if let (hJpg, _, _) = try? await self.captureStillPhotoData(
                            wantRaw: false,
                            preferBayerOnly: false,
                            bayerOnlyNoProRaw: false,
                            useMaxResolution: false,
                            qualityPriority: .speed,
                            orientationOverride: nightOrient
                        ), let hCI = CIImage(data: hJpg, options: [.applyOrientationProperty: true]) {
                            highlightAnchor = ImagePipeline.shared.cropToBody(hCI, body: params.body)
                        }
                    }
                }
            }

            // Stop countdown timer & release viewfinder UI IMMEDIATELY so early stop feels instant (<25ms)!
            let timerToCancel: DispatchSourceTimer? = self.nightControlBox.withLock { st in
                let t = st.timer
                st.active = false
                st.timer = nil
                return t
            }
            timerToCancel?.cancel()

            let nightPayload = NightStackJobPayload(frames: stillFrames, highlightAnchor: highlightAnchor)
            stillFrames.removeAll()
            highlightAnchor = nil
            let exifFinal = capturedExif
            let finalDim = stackDim ?? (nightOrient.isLandscape ? (w: 2944, h: 2208) : (w: 2208, h: 2944))

            if !nightPayload.frames.isEmpty {
                self.enqueueProcessingJob(
                    .nightStack(
                        payload: nightPayload,
                        exif: exifFinal,
                        params: params,
                        dimW: finalDim.w,
                        dimH: finalDim.h,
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

            // AWAIT hardware exposure & frame-rate reset cleanly on sessionQueue before releasing exclusiveCapture!
            await self.restoreCameraAfterSpecialCaptureAsync(forceUnlockExposure: true)
        }

        nightControlBox.withLock { $0.task = nightWork }
    }

    /// Evaluates live exposure & Bayer RAW support on `sessionQueue`, locks focus/WB, and AWAITS `setExposureModeCustom`
    /// hardware completion (H7: timeout resolves `.failure` and falls back cleanly; H8: strictly guarded by `generation`).
    nonisolated private func engageSlowShutterForNight(
        isTripod: Bool,
        flashFired: Bool,
        generation gen: Int
    ) async -> (engagedSlowShutter: Bool, canUseBayerRaw: Bool, liveISO: Float, liveExpSec: Double) {
        let readyPromise = AsyncPromise<Void>()

        let initialResult: (Bool, Bool, Float, Double) = await withCheckedContinuation { setupCont in
            sessionQueue.async { [weak self] in
                guard let self = self,
                      self.nightActive,
                      self.specialExposureGenBox.withLock({ $0 }) == gen,
                      let dev = self.currentDevice else {
                    readyPromise.resolve(.success(()))
                    setupCont.resume(returning: (false, false, 100, 1.0 / 120.0))
                    return
                }
                self.sessionUsedSpecialExposure = true

                let rawFormats = self.photoOutput.availableRawPhotoPixelFormatTypes
                let devZoom = dev.videoZoomFactor
                let connScale = self.photoOutput.connection(with: .video)?.videoScaleAndCropFactor ?? 1.0
                let hasBayer = !flashFired && devZoom <= 1.001 && connScale <= 1.001 &&
                    rawFormats.contains(where: { AVCapturePhotoOutput.isBayerRAWPixelFormat($0) })

                let minD = CMTimeGetSeconds(dev.activeFormat.minExposureDuration)
                let maxD = CMTimeGetSeconds(dev.activeFormat.maxExposureDuration)
                let curD = max(1e-5, CMTimeGetSeconds(dev.exposureDuration))
                let curISO = max(dev.activeFormat.minISO, dev.iso)

                // In bright/daylight scenes: lock current converged AE/AF/AWB cleanly without forcing slow shutter!
                guard LeicaLowLightPolicy.isDarkScene(iso: curISO, expSec: curD), dev.isExposureModeSupported(.custom) else {
                    self.withDeviceLock(dev) { dev in
                        if dev.isFocusModeSupported(.locked) { dev.focusMode = .locked }
                        if dev.isExposureModeSupported(.locked) { dev.exposureMode = .locked }
                        if dev.isWhiteBalanceModeSupported(.locked) { dev.whiteBalanceMode = .locked }
                    }
                    readyPromise.resolve(.success(()))
                    setupCont.resume(returning: (false, hasBayer, curISO, curD))
                    return
                }

                let locked = self.withDeviceLock(dev) { dev in
                    // Lift normal preview frame-duration cap so custom Night shutter (up to 0.5s tripod) is never clipped
                    dev.activeVideoMinFrameDuration = .invalid
                    dev.activeVideoMaxFrameDuration = .invalid
                    dev.activeMaxExposureDuration = .invalid
                    if dev.isFocusModeSupported(.locked) { dev.focusMode = .locked }
                    if dev.isWhiteBalanceModeSupported(.locked) { dev.whiteBalanceMode = .locked }

                    let minISO = dev.activeFormat.minISO
                    let maxNightISO = min(dev.activeFormat.maxISO, isTripod ? 1600 : 3200)

                    // Sharp OIS handheld shutter caps (prevents motion-blur smears!):
                    // Wide/UW <= 1/10s (100ms), 2x-4x <= 1/15s (67ms), 5x+ <= 1/25s (40ms); Tripod <= 0.50s
                    let rp = self.renderParams
                    let zoom = Float(max(1.0, rp.zoomRatio))
                    let handheldCap: Double = zoom >= 4.5 ? (1.0 / 25.0) : (zoom >= 2.0 ? (1.0 / 15.0) : 0.10)
                    let shutterCap = min(maxD, max(minD, isTripod ? 0.50 : handheldCap))

                    let evBoost: Double = {
                        if curISO >= 1600 || rp.sceneTier == .dark { return isTripod ? 2.5 : 1.75 }
                        if curISO >= 600 || rp.sceneTier == .dim { return isTripod ? 1.8 : 1.35 }
                        return 1.15
                    }()

                    let targetProduct = Double(curISO) * curD * evBoost
                    let isoFloorShutter = targetProduct / Double(max(1.0, minISO))
                    let targetShutter = min(shutterCap, max(minD, isoFloorShutter))
                    let neededISO = Float(targetProduct / max(1e-5, targetShutter))
                    let clampedISO = max(minISO, min(maxNightISO, neededISO))
                    let dur = CMTimeMakeWithSeconds(targetShutter, preferredTimescale: 1_000_000)

                    dev.setExposureModeCustom(duration: dur, iso: clampedISO) { _ in
                        readyPromise.resolve(.success(()))
                    }
                }
                if !locked {
                    readyPromise.resolve(.failure(NSError(domain: "XPanLeica", code: 35, userInfo: [NSLocalizedDescriptionKey: "Device lock unavailable"])))
                    setupCont.resume(returning: (false, hasBayer, curISO, curD))
                    return
                }

                // H7: Safety timeout resolves .failure so we NEVER claim slow shutter succeeded if hardware never applied it!
                self.sessionQueue.asyncAfter(deadline: .now() + 1.2) {
                    readyPromise.resolve(.failure(NSError(domain: "XPanLeica", code: 36, userInfo: [NSLocalizedDescriptionKey: "Night custom exposure timed out"])))
                }
                setupCont.resume(returning: (true, hasBayer, curISO, curD))
            }
        }

        if initialResult.0 {
            do {
                try await readyPromise.value()
                return initialResult
            } catch {
                // H7: Custom shutter did not confirm in time -> fall back cleanly to locked AE!
                await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                    sessionQueue.async { [weak self] in
                        if let self = self, let dev = self.currentDevice {
                            self.withDeviceLock(dev) { dev in
                                self.applyNormalFrameRateBounds(to: dev)
                                if dev.isExposureModeSupported(.locked) { dev.exposureMode = .locked }
                            }
                        }
                        c.resume()
                    }
                }
                return (false, initialResult.1, initialResult.2, initialResult.3)
            }
        }
        return initialResult
    }

    nonisolated private func engageShortHighlightShutterForNightAsync(generation gen: Int) async -> Bool {
        let readyPromise = AsyncPromise<Void>()
        sessionQueue.async { [weak self] in
            guard let self = self,
                  self.specialExposureGenBox.withLock({ $0 }) == gen,
                  self.nightActive,
                  let dev = self.currentDevice else {
                readyPromise.resolve(.failure(NSError(domain: "XPanLeica", code: 37, userInfo: [NSLocalizedDescriptionKey: "Night highlight bracket cancelled"])))
                return
            }
            var dispatched = false
            self.withDeviceLock(dev) { dev in
                if dev.isExposureModeSupported(.custom) {
                    dev.activeVideoMinFrameDuration = .invalid
                    dev.activeVideoMaxFrameDuration = .invalid
                    dev.activeMaxExposureDuration = .invalid
                    let minD = CMTimeGetSeconds(dev.activeFormat.minExposureDuration)
                    let curD = CMTimeGetSeconds(dev.exposureDuration)
                    let snapZoom = self.telemetryBox.withLock { $0.zoom }
                    let zoomLimit = LeicaLowLightPolicy.shortBracketExposureLimitSec(zoom: Float(snapZoom))
                    let shortD = max(minD, min(zoomLimit, curD * 0.25))
                    let dur = CMTimeMakeWithSeconds(shortD, preferredTimescale: 1_000_000)
                    dispatched = true
                    dev.setExposureModeCustom(duration: dur, iso: dev.iso) { _ in
                        readyPromise.resolve(.success(()))
                    }
                }
            }
            if !dispatched {
                readyPromise.resolve(.failure(NSError(domain: "XPanLeica", code: 37, userInfo: [NSLocalizedDescriptionKey: "Short highlight shutter unsupported"])))
                return
            }
            self.sessionQueue.asyncAfter(deadline: .now() + 0.8) {
                readyPromise.resolve(.failure(NSError(domain: "XPanLeica", code: 38, userInfo: [NSLocalizedDescriptionKey: "Short highlight shutter timed out"])))
            }
        }
        do {
            try await readyPromise.value()
            return true
        } catch {
            return false
        }
    }

    nonisolated private func finishNightCapture() {
        let (timerToCancel, taskToCancel, hasFrames): (DispatchSourceTimer?, Task<Void, Never>?, Bool) = nightControlBox.withLock { st in
            let wasAlreadyStopping = st.stopRequested
            st.active = false
            st.stopRequested = true
            let t = st.timer
            st.timer = nil
            // If >=1 frame is already captured (or user taps stop a 2nd time), cancel immediately so
            // AsyncPromise wakes up in <1ms instead of blocking on the next slow-shutter exposure!
            let shouldCancelNow = st.framesCaptured >= 1 || wasAlreadyStopping
            return (t, shouldCancelNow ? st.task : nil, st.framesCaptured >= 1)
        }
        timerToCancel?.cancel()
        taskToCancel?.cancel()
        onMainAsync {
            AudioHapticsEngine.shared.hapticMedium()
            self.captureStageLabel = hasFrames ? "FINISHING NIGHT STACK..." : "FINISHING 1ST FRAME..."
        }
    }

    nonisolated private func cancelNightCaptureHard() {
        let (timerToCancel, taskToCancel): (DispatchSourceTimer?, Task<Void, Never>?) = nightControlBox.withLock { st in
            st.active = false
            st.stopRequested = true
            let tm = st.timer
            let tk = st.task
            st.timer = nil
            st.task = nil
            return (tm, tk)
        }
        timerToCancel?.cancel()
        taskToCancel?.cancel()
    }

    // MARK: - Complete leica.apk Ambilight Long Exposure (6 Modes + XML Output Caps + Per-Scene Exposure Rules)

    nonisolated private static func computeLongExpDimensions(body: CaptureBody, orientation: DeviceCaptureOrientation, maxCap: Int) -> (w: Int, h: Int) {
        let cap = Double(max(640, maxCap))
        let ratio = Double(body.aspectRatio)
        let rawW: Double
        let rawH: Double
        if body == .ratio11 {
            let side = min(cap, 2400.0)
            rawW = side
            rawH = side
        } else if orientation.isLandscape {
            rawW = cap
            rawH = cap / ratio
        } else {
            rawH = cap
            rawW = cap / ratio
        }
        let w = max(64, Int((rawW / 2.0).rounded()) * 2)
        let h = max(64, Int((rawH / 2.0).rounded()) * 2)
        return (w, h)
    }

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
        let leOrient = orientationBox.withLock { $0 }
        let maxCap = max(xmlCfg.maxWidth, xmlCfg.maxHeight)
        let dim = Self.computeLongExpDimensions(body: renderParams.body, orientation: leOrient, maxCap: maxCap)

        let liveISO = telemetryBox.withLock { $0.iso }
        let acc = LongExposureAccumulator(width: dim.w, height: dim.h, mode: mode, iso: liveISO)
        longExpLock.lock()
        longExpAccumulator = acc
        longExpOrientation = leOrient
        longExpStartTime = CFAbsoluteTimeGetCurrent()
        longExpTargetSecs = targetSec
        longExpLastFrameTime = 0
        longExpLastPreviewTime = 0
        longExpActive = true
        longExpLock.unlock()

        // Apply per-scene leica.apk AmbilightModule.updateExposureParameters() rules (porting_spec.md §2.2)
        let leGen = specialExposureGenBox.withLock { $0 += 1; return $0 }
        engageSmoothShutterForLongExp(mode: mode, generation: leGen)

        let applyStartUI = {
            self.isCapturing = true
            self.longExpElapsedSec = 0
            self.longExpTargetSec = targetSec
            self.longExpFramesCount = 0
            self.longExpCaptureOrientation = leOrient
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
    nonisolated private func engageSmoothShutterForLongExp(mode: LongExposureMode, generation gen: Int) {
        sessionQueue.async { [weak self] in
            // H8: explicitly guard on captured generation + active flag so stale blocks can never re-engage slow shutter!
            guard let self = self,
                  self.specialExposureGenBox.withLock({ $0 }) == gen,
                  self.isLongExposureActive(),
                  let dev = self.currentDevice else { return }
            self.sessionUsedSpecialExposure = true
            self.withDeviceLock(dev) { dev in
                if dev.isFocusModeSupported(.locked) { dev.focusMode = .locked }
                if dev.isWhiteBalanceModeSupported(.locked) { dev.whiteBalanceMode = .locked }

                if mode == .silkyWater {
                    // Exact spec §2.2: Silky Water keeps AE auto (EV=0, shutter=auto, ISO=auto)
                    if dev.isExposureModeSupported(.continuousAutoExposure) {
                        dev.exposureMode = .continuousAutoExposure
                    }
                    dev.setExposureTargetBias(0.0, completionHandler: nil)
                    return
                }

                if dev.isExposureModeSupported(.custom) {
                    // Lift normal preview frame-duration cap so custom Long Exp shutter (e.g. 1/3s Light Painting) is never clipped
                    dev.activeVideoMinFrameDuration = .invalid
                    dev.activeVideoMaxFrameDuration = .invalid
                    dev.activeMaxExposureDuration = .invalid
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
                        let targetProd = exposureProduct * 0.3536
                        desiredShutter = min(maxD, max(minD, 0.050))
                        desiredISO = max(minISO, min(maxISO, Float(targetProd / max(1e-5, desiredShutter))))

                    case .silkyWater:
                        desiredShutter = curD
                        desiredISO = dev.iso

                    case .lightPainting:
                        desiredISO = max(minISO, min(maxISO, 50.0))
                        desiredShutter = min(maxD, max(minD, 0.333))

                    case .starTrails, .starrySky:
                        desiredISO = max(minISO, min(maxISO, 800.0))
                        desiredShutter = min(maxD, max(minD, exposureProduct / Double(desiredISO)))

                    case .movingCrowd:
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
            }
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

        restoreCameraAfterSpecialCapture(forceUnlockExposure: true)

        onMainAsync {
            self.captureStageLabel = "Rendering \(leMode.fullTitle)..."
            self.captureProgress = 0.80
        }

        Task {
            defer { self.endExclusiveCapture() }
            // Drain all processQueue blocks enqueued BEFORE longExpActive became false -> 100% race-free!
            await drainProcessQueue()

            let finalResult = await Task.detached(priority: .userInitiated) { () -> (finalImg: UIImage?, ungradedRaw: UIImage?, count: Int) in
                guard let accumulator = acc, let raw = accumulator.renderFull() else { return (nil, nil, 0) }
                var p = params
                // Preserve real measured sceneTier rather than unconditionally forcing .dark on daylight scenes!
                p.sceneTier = measuredTier
                p.lunaBadgeText = "IRO. \(leMode.fullTitle)"
                // Accumulator already has exact oriented + body-cropped dimensions!
                let rendered = ImagePipeline.shared.renderFull(
                    image: raw,
                    params: p,
                    exif: exif,
                    applyCrop: false,
                    applyFrame: p.autoFrame
                )
                return (rendered, raw, accumulator.frameCount)
            }.value

            if let img = finalResult.finalImg {
                if let ungraded = finalResult.ungradedRaw {
                    var libraryParams = params
                    libraryParams.sceneTier = measuredTier
                    libraryParams.lunaBadgeText = "IRO. \(leMode.fullTitle)"
                    await AuriLibraryStore.shared.saveCapture(master: .image(ungraded), graded: img, params: libraryParams, exif: exif,
                                                              mode: .longExp, algo: .hardwareIsp, dng: nil)
                }
                let entry = LutCatalog.shared.byKey(params.filterKey)
                _ = try? await ImagePipeline.shared.saveToPhotos(image: img, exif: exif, filterName: "\(entry.name) \(leMode.fullTitle)", allowGainmap: false)
                await MainActor.run {
                    self.lastSavedThumbnail = img
                    self.lastCapturedFull = finalResult.ungradedRaw
                    self.lastCapturedExif = exif
                    self.lastErrorToast = "\(leMode.fullTitle): \(finalResult.count) frames blended"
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

    /// Bulletproof exposure, frame-duration, and focus reset after Night Mode, Long Exposure, or Burst.
    /// Explicitly clears `activeVideoMinFrameDuration`, `activeVideoMaxFrameDuration`, and `activeMaxExposureDuration`
    /// so AVFoundation NEVER stays stuck at a slow shutter / low preview frame rate after switching modes!
    nonisolated private func restoreExposureOnDevice(_ dev: AVCaptureDevice, forceUnlockExposure: Bool) {
        dispatchPrecondition(condition: .onQueue(sessionQueue))
        _ = specialExposureGenBox.withLock { $0 += 1; return $0 }
        let wasSpecial = self.sessionUsedSpecialExposure
        let preBurst = self.burstPreLockSnapshot
        self.burstPreLockSnapshot = nil
        if forceUnlockExposure {
            self.sessionUsedSpecialExposure = false
        }

        withDeviceLock(dev) { dev in
            if forceUnlockExposure || !self.sessionIsAeAfLocked {
                // 1. Clear ALL slow shutter / frame-rate clamps and re-establish smooth normal preview bounds!
                self.applyNormalFrameRateBounds(to: dev)
                // 2. Exit .custom / .locked exposure cleanly back to continuousAutoExposure + kick fresh AE metering!
                if dev.isFocusPointOfInterestSupported {
                    dev.focusPointOfInterest = CGPoint(x: 0.5, y: 0.5)
                }
                if dev.isFocusModeSupported(.continuousAutoFocus) { dev.focusMode = .continuousAutoFocus }
                if dev.isExposurePointOfInterestSupported {
                    dev.exposurePointOfInterest = CGPoint(x: 0.5, y: 0.5)
                }
                if dev.isExposureModeSupported(.continuousAutoExposure) { dev.exposureMode = .continuousAutoExposure }
                let clampedEV = max(dev.minExposureTargetBias, min(dev.maxExposureTargetBias, self.lastManualParams.ev))
                dev.setExposureTargetBias(clampedEV, completionHandler: nil)
                let clearedLock = (forceUnlockExposure && self.sessionIsAeAfLocked)
                let clearedTap = self.sessionIsTapFocusActive
                if clearedLock {
                    self.sessionIsAeAfLocked = false
                    self.pendingAeAfHardLock = false
                }
                if clearedLock || clearedTap {
                    self.sessionIsTapFocusActive = false
                    self.onMainAsync {
                        if clearedLock { self.isAeAfLocked = false }
                        self.isTapFocusActive = false
                    }
                }
                dev.isSubjectAreaChangeMonitoringEnabled = true
                // M2: Preserve pre-burst locked WB on non-forced burst restores; otherwise restore continuous AWB!
                if !forceUnlockExposure && preBurst?.whiteBalanceMode == .locked && dev.isWhiteBalanceModeSupported(.locked) {
                    dev.whiteBalanceMode = .locked
                } else if dev.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) {
                    dev.whiteBalanceMode = .continuousAutoWhiteBalance
                }
            } else {
                // M2: Burst ended with an intentional AE/AF lock still active — restore exact pre-burst modes!
                if wasSpecial {
                    self.applyNormalFrameRateBounds(to: dev)
                    self.sessionUsedSpecialExposure = false
                }
                // If tap-to-focus hard-lock was still settling (`pendingAeAfHardLock`), restore pre-burst focus/exposure
                // mode (e.g. `.autoFocus`/`.autoExpose`) instead of prematurely forcing `.locked`!
                if self.pendingAeAfHardLock, let snap = preBurst {
                    if dev.isFocusModeSupported(snap.focusMode) { dev.focusMode = snap.focusMode }
                    if !self.isManualExposureActive && dev.isExposureModeSupported(snap.exposureMode) {
                        dev.exposureMode = snap.exposureMode
                    }
                } else {
                    if dev.isFocusModeSupported(.locked) { dev.focusMode = .locked }
                    if !self.isManualExposureActive && dev.isExposureModeSupported(.locked) {
                        dev.exposureMode = .locked
                    }
                }
                // Preserve user's locked WB if WB was already locked prior to the burst!
                if preBurst?.whiteBalanceMode == .locked && dev.isWhiteBalanceModeSupported(.locked) {
                    dev.whiteBalanceMode = .locked
                } else if dev.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) {
                    dev.whiteBalanceMode = .continuousAutoWhiteBalance
                }
                dev.isSubjectAreaChangeMonitoringEnabled = false
            }
        }

        // 3. Re-apply user's Pro Manual settings if they intentionally had custom shutter/ISO/WB/MF active
        let manual = self.lastManualParams
        if !manual.isAutoExposure || manual.wbPreset != 0 || manual.manualFocus >= 0 {
            self.applyManualParamsOnSessionQueue(manual, dev: dev)
        }
    }

    nonisolated private func restoreCameraAfterSpecialCapture(forceUnlockExposure: Bool = true) {
        sessionQueue.async { [weak self] in
            guard let self = self, let dev = self.currentDevice else { return }
            self.restoreExposureOnDevice(dev, forceUnlockExposure: forceUnlockExposure)
        }
    }

    nonisolated private func restoreCameraAfterSpecialCaptureAsync(forceUnlockExposure: Bool = true) async {
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            sessionQueue.async { [weak self] in
                if let self = self, let dev = self.currentDevice {
                    self.restoreExposureOnDevice(dev, forceUnlockExposure: forceUnlockExposure)
                }
                cont.resume()
            }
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
        let existingFirst = doubleExpFirstShot
        let shotOrient = existingFirst != nil ? doubleExpFirstOrientation : orientationBox.withLock { $0 }
        let applyStartUI = {
            self.isCapturing = true
            self.curtainFlashToken += 1
            AudioHapticsEngine.shared.playShutter(isCurtain: true, isX2D: !params.body.isXPan)
        }
        if Thread.isMainThread { applyStartUI() } else { DispatchQueue.main.async(execute: applyStartUI) }

        Task {
            defer { self.endExclusiveCapture() }
            do {
                let (img, exif, _) = try await captureStillPhoto(
                    wantRaw: false,
                    qualityPriority: .quality,
                    orientationOverride: shotOrient
                )
                if let first = await MainActor.run(body: { self.doubleExpFirstShot }) {
                    let result = await Task.detached(priority: .userInitiated) { () -> (finalImg: UIImage?, blended: UIImage?) in
                        guard let blended = ImagePipeline.shared.blendDoubleExposure(first: first, second: img) else { return (nil, nil) }
                        let rendered = ImagePipeline.shared.renderFull(
                            image: blended, params: params, exif: exif,
                            applyCrop: true, applyFrame: params.autoFrame
                        )
                        return (rendered, blended)
                    }.value
                    if let out = result.finalImg {
                        if let ungraded = result.blended {
                            await AuriLibraryStore.shared.saveCapture(master: .image(ungraded), graded: out, params: params, exif: exif,
                                                                      mode: .doubleExp, algo: .hardwareIsp, dng: nil)
                        }
                        let entry = LutCatalog.shared.byKey(params.filterKey)
                        _ = try await ImagePipeline.shared.saveToPhotos(image: out, exif: exif, filterName: "\(entry.name) 2x")
                        await MainActor.run {
                            self.lastSavedThumbnail = out
                            self.lastCapturedFull = result.blended
                            self.lastCapturedExif = exif
                            self.doubleExpFirstShot = nil
                            self.isCapturing = false
                        }
                    }
                } else {
                    await MainActor.run {
                        self.doubleExpFirstOrientation = shotOrient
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
        bayerOnlyNoProRaw: Bool = false,
        useMaxResolution: Bool,
        qualityPriority: AVCapturePhotoOutput.QualityPrioritization
    ) -> AVCapturePhotoSettings {
        let rawFormats = self.photoOutput.availableRawPhotoPixelFormatTypes
        let devZoom = self.currentDevice?.videoZoomFactor ?? 1.0
        let connScale = self.photoOutput.connection(with: .video)?.videoScaleAndCropFactor ?? 1.0
        // Apple AVFoundation strictly throws NSInvalidArgumentException if Bayer RAW is requested while zoomed!
        let canUseBayerRaw = (devZoom <= 1.001 && connScale <= 1.001)

        var chosenRaw: OSType? = nil
        if wantRaw && !rawFormats.isEmpty {
            let bayerFmt = canUseBayerRaw ? rawFormats.first(where: { AVCapturePhotoOutput.isBayerRAWPixelFormat($0) }) : nil
            let proRawFmt = bayerOnlyNoProRaw ? nil : rawFormats.first(where: { AVCapturePhotoOutput.isAppleProRAWPixelFormat($0) })
            if preferBayerOnly {
                chosenRaw = bayerFmt ?? proRawFmt
            } else {
                chosenRaw = proRawFmt ?? bayerFmt
            }
        }

        let isChosenBayer = chosenRaw.map { AVCapturePhotoOutput.isBayerRAWPixelFormat($0) } ?? false
        let isChosenProRaw = chosenRaw.map { AVCapturePhotoOutput.isAppleProRAWPixelFormat($0) } ?? false

        let maxPrio = self.photoOutput.maxPhotoQualityPrioritization
        // Authentic Lighting: least processing, also on lenses without global tone mapping. 48 MP keeps what its mode asked for.
        let wantedPrio = renderParams.authenticLighting && !useMaxResolution ? .speed : qualityPriority
        let clampedPrio: AVCapturePhotoOutput.QualityPrioritization =
            wantedPrio.rawValue <= maxPrio.rawValue ? wantedPrio : maxPrio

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
            if self.photoOutput.isDepthDataDeliveryEnabled {
                settings.isDepthDataDeliveryEnabled = true
                settings.isDepthDataFiltered = false
                settings.embedsDepthDataInPhoto = false
            }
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
        bayerOnlyNoProRaw: Bool = false,
        useMaxResolution: Bool = false,
        qualityPriority: AVCapturePhotoOutput.QualityPrioritization = .quality,
        orientationOverride: DeviceCaptureOrientation? = nil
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
                let orient = self.applyPhotoOrientation(override: orientationOverride)
                let settings = self.buildPhotoSettings(
                    wantRaw: wantRaw,
                    preferBayerOnly: preferBayerOnly,
                    bayerOnlyNoProRaw: bayerOnlyNoProRaw,
                    useMaxResolution: useMaxResolution,
                    qualityPriority: qualityPriority
                )
                let uid = settings.uniqueID
                let timeoutWork = DispatchWorkItem { [weak self] in
                    if let self = self {
                        self.captureMapLock.lock()
                        _ = self.pendingCaptures.removeValue(forKey: uid)
                        self.captureMapLock.unlock()
                    }
                    once.resume(throwing: NSError(domain: "XPanLeica", code: 34, userInfo: [NSLocalizedDescriptionKey: "Photo capture timed out"]))
                }
                self.captureMapLock.lock()
                self.pendingCaptures[uid] = PendingPhotoCapture(
                    imageContinuation: once,
                    dataContinuation: nil,
                    exposureCompletePromise: nil,
                    dataPromise: nil,
                    rawData: nil,
                    jpegData: nil,
                    timeoutWork: timeoutWork,
                    shutterOrientation: orient.rawValue,
                    wasLiDARDevice: self.currentDevice?.deviceType == .builtInLiDARDepthCamera,
                    deviceZoom: Double(self.currentDevice?.videoZoomFactor ?? 1),
                    focusMirrored: self.photoMirroringDiffersFromPreview
                )
                self.captureMapLock.unlock()
                self.sessionQueue.asyncAfter(deadline: .now() + timeoutSec, execute: timeoutWork)

                self.photoOutput.capturePhoto(with: settings, delegate: self)
            }
        }
    }

    /// Fires a still photo capture and returns TWO promises:
    /// - `exposureReady`: resolves the millisecond `didCapturePhotoFor` fires (~60-150ms) so burst loops pipeline immediately!
    /// - `dataReady`: resolves when compressed JPEG (+ optional RAW DNG) bytes arrive in `didFinishCaptureFor`.
    nonisolated private func fireStillPhotoCaptureData(
        wantRaw: Bool,
        preferBayerOnly: Bool = false,
        bayerOnlyNoProRaw: Bool = false,
        useMaxResolution: Bool = false,
        qualityPriority: AVCapturePhotoOutput.QualityPrioritization = .speed,
        orientationOverride: DeviceCaptureOrientation? = nil
    ) -> (exposureReady: AsyncPromise<Void>, dataReady: AsyncPromise<(Data, ExifMetadata, Data?)>) {
        let exposedPromise = AsyncPromise<Void>()
        let dataPromise = AsyncPromise<(Data, ExifMetadata, Data?)>()
        let timeoutSec: Double = (wantRaw || useMaxResolution) ? 16.0 : 12.0

        self.sessionQueue.async { [weak self] in
            guard let self = self else {
                let err = NSError(domain: "XPanLeica", code: 30, userInfo: [NSLocalizedDescriptionKey: "Camera unavailable"])
                exposedPromise.resolve(.failure(err))
                dataPromise.resolve(.failure(err))
                return
            }
            guard self.session.isRunning else {
                let err = NSError(domain: "XPanLeica", code: 33, userInfo: [NSLocalizedDescriptionKey: "Camera session is not running"])
                exposedPromise.resolve(.failure(err))
                dataPromise.resolve(.failure(err))
                return
            }
            let orient = self.applyPhotoOrientation(override: orientationOverride)
            let settings = self.buildPhotoSettings(
                wantRaw: wantRaw,
                preferBayerOnly: preferBayerOnly,
                bayerOnlyNoProRaw: bayerOnlyNoProRaw,
                useMaxResolution: useMaxResolution,
                qualityPriority: qualityPriority
            )
            let uid = settings.uniqueID
            let timeoutWork = DispatchWorkItem { [weak self] in
                if let self = self {
                    self.captureMapLock.lock()
                    _ = self.pendingCaptures.removeValue(forKey: uid)
                    self.captureMapLock.unlock()
                }
                let err = NSError(domain: "XPanLeica", code: 34, userInfo: [NSLocalizedDescriptionKey: "Photo capture timed out"])
                exposedPromise.resolve(.failure(err))
                dataPromise.resolve(.failure(err))
            }
            self.captureMapLock.lock()
            self.pendingCaptures[uid] = PendingPhotoCapture(
                imageContinuation: nil,
                dataContinuation: nil,
                exposureCompletePromise: exposedPromise,
                dataPromise: dataPromise,
                rawData: nil,
                jpegData: nil,
                timeoutWork: timeoutWork,
                shutterOrientation: orient.rawValue,
                wasLiDARDevice: self.currentDevice?.deviceType == .builtInLiDARDepthCamera,
                deviceZoom: Double(self.currentDevice?.videoZoomFactor ?? 1),
                focusMirrored: self.photoMirroringDiffersFromPreview
            )
            self.captureMapLock.unlock()
            self.sessionQueue.asyncAfter(deadline: .now() + timeoutSec, execute: timeoutWork)

            // M1: Safety fallback for exposureReady resolves .failure (not .success!) so stalled 48MP captures never overlap!
            let exposureTimeoutSec: Double = useMaxResolution ? 6.0 : 3.0
            self.sessionQueue.asyncAfter(deadline: .now() + exposureTimeoutSec) {
                exposedPromise.resolve(.failure(NSError(domain: "XPanLeica", code: 39, userInfo: [NSLocalizedDescriptionKey: "Shutter exposure confirmation timed out"])))
            }

            self.photoOutput.capturePhoto(with: settings, delegate: self)
        }

        return (exposedPromise, dataPromise)
    }

    /// Captures a still photo and returns compressed JPEG `Data` directly (skips eager 195MB 48MP UIImage decode!).
    nonisolated private func captureStillPhotoData(
        wantRaw: Bool,
        preferBayerOnly: Bool = false,
        bayerOnlyNoProRaw: Bool = false,
        useMaxResolution: Bool = false,
        qualityPriority: AVCapturePhotoOutput.QualityPrioritization = .quality,
        orientationOverride: DeviceCaptureOrientation? = nil
    ) async throws -> (Data, ExifMetadata, Data?) {
        let (_, dataPromise) = fireStillPhotoCaptureData(
            wantRaw: wantRaw,
            preferBayerOnly: preferBayerOnly,
            bayerOnlyNoProRaw: bayerOnlyNoProRaw,
            useMaxResolution: useMaxResolution,
            qualityPriority: qualityPriority,
            orientationOverride: orientationOverride
        )
        return try await dataPromise.value()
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
                    _renderParams.lensAperture = ap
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

            // Streaming Smart Long Exposure (C-L1: lock-protected so finishLongExposure + drainProcessQueue are 100% race-free!)
            var shouldFinishLongExp = false
            longExpLock.lock()
            if longExpActive, let acc = longExpAccumulator {
                let elapsed = now - longExpStartTime
                let targetSecs = longExpTargetSecs
                let maxSec = targetSecs > 0 ? targetSecs : 60.0
                let isTripod = levelState.isTripodSteadySnapshot
                let leOrient = longExpOrientation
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
                    // Rotate portrait-locked video frame into the captured gravity orientation before cropping & accumulating!
                    let orientedCI = leOrient == .portrait ? rawCI : rawCI.oriented(leOrient.videoBufferToUprightOrientation)
                    let cropped = ImagePipeline.shared.cropToBody(orientedCI, body: body)
                    if let cg = ImagePipeline.shared.ciContext.createCGImage(cropped, from: cropped.extent) {
                        let frameCI = CIImage(cgImage: cg)
                        // Non-blocking O(1) enqueue under longExpLock guarantees finishLongExposure's drainProcessQueue
                        // sees EVERY enqueued addFrame/renderPreview block before touching `acc.renderFull()`!
                        processQueue.async { [weak self] in
                            acc.addFrame(frameCI, isTripod: isTripod)
                            let cnt = acc.frameCount
                            if wantPreview, let prev = acc.renderPreview(maxEdge: 720) {
                                // Zero-copy screen-orientation wrap so landscape long exposure aligns 1:1 with portrait viewfinder!
                                let screenPrev: UIImage
                                if leOrient != .portrait, let prevCG = prev.cgImage {
                                    screenPrev = UIImage(cgImage: prevCG, scale: 1.0, orientation: leOrient.uprightToPortraitScreenUIImageOrientation)
                                } else {
                                    screenPrev = prev
                                }
                                self?.onMainAsync {
                                    self?.longExpFramesCount = cnt
                                    self?.longExpPreviewImage = screenPrev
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
            // Skip redundant GPU preview grading while Night Mode's opaque frozenFrame + dial overlay covers the viewfinder.
            if !nightActive {
                var params = renderParams
                params.aperture.orientation = orientationBox.withLock { $0.rawValue }
                let (iso, zoom) = telemetryBox.withLock { ($0.iso, $0.zoom) }
                params.aperture.depthZoom = Double(max(1, zoom)) // LiDAR only runs on the main camera, where display zoom is digital zoom
                previewView.renderOffMainThread(rawCI: rawCI) { fittedCI in
                    ImagePipeline.shared.applyGrading(to: fittedCI, params: params, iso: iso, isPreview: true)
                }
            }
        }
    }
}

// MARK: - LiDAR depth stream (only while the aperture effect is on)

extension CameraEngine: AVCaptureDepthDataOutputDelegate {
    nonisolated func depthDataOutput(_ output: AVCaptureDepthDataOutput, didOutput depthData: AVDepthData, timestamp: CMTime, connection: AVCaptureConnection) {
        autoreleasepool {
            // Depth arrives in the sensor's own orientation unless the connection already rotates it
            let remaining = portraitBaseAngleBox.withLock { $0 } - connection.videoRotationAngle
            ApertureDepthEstimator.shared.submitLiDAR(depthData, nativeToPortrait: Int((remaining / 90).rounded()))
        }
    }
}

// MARK: - AVCapturePhotoCaptureDelegate (Multi-Shot Keyed by uniqueID)

extension CameraEngine: AVCapturePhotoCaptureDelegate {
    nonisolated func photoOutput(_ output: AVCapturePhotoOutput, didCapturePhotoFor resolvedSettings: AVCaptureResolvedPhotoSettings) {
        // Hardware shutter exposure completed — immediately unblock pipelined bursts for the next frame!
        let uid = resolvedSettings.uniqueID
        captureMapLock.lock()
        let promise = pendingCaptures[uid]?.exposureCompletePromise
        pendingCaptures[uid]?.exposureCompletePromise = nil
        captureMapLock.unlock()
        promise?.resolve(.success(()))
    }

    nonisolated func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        let uid = photo.resolvedSettings.uniqueID
        if let err = error {
            captureMapLock.lock()
            let pending = pendingCaptures.removeValue(forKey: uid)
            captureMapLock.unlock()
            pending?.timeoutWork?.cancel()
            pending?.exposureCompletePromise?.resolve(.failure(err))
            pending?.dataPromise?.resolve(.failure(err))
            pending?.imageContinuation?.resume(throwing: err)
            pending?.dataContinuation?.resume(throwing: err)
            return
        }
        guard let data = photo.fileDataRepresentation() else {
            // Do not prematurely discard an already-stored companion component in mixed RAW+JPEG captures;
            // didFinishCaptureFor will cleanly succeed if JPEG arrived or fail (code 31) if JPEG is absent.
            return
        }
        // Converted before taking the lock: the capture path must never wait for it
        let metricDepth: ApertureDepthMap? = photo.isRawPhoto ? nil : photo.depthData.flatMap { depth in
            let exif = (photo.metadata[kCGImagePropertyOrientation as String] as? NSNumber)?.uint32Value ?? 1
            return ApertureDepthMap(depth)?.rotated(quarterTurnsCW: ApertureDepthMap.quarterTurns(exif: exif))
        }
        captureMapLock.lock()
        if var entry = pendingCaptures[uid] {
            if photo.isRawPhoto {
                entry.rawData = data
            } else {
                entry.jpegData = data
                entry.metricDepth = metricDepth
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
            entry.exposureCompletePromise?.resolve(.failure(err))
            entry.dataPromise?.resolve(.failure(err))
            entry.imageContinuation?.resume(throwing: err)
            entry.dataContinuation?.resume(throwing: err)
            return
        }
        entry.exposureCompletePromise?.resolve(.success(()))
        guard let jpg = entry.jpegData else {
            let err = NSError(domain: "XPanLeica", code: 31, userInfo: [NSLocalizedDescriptionKey: "Failed to capture photo data"])
            entry.dataPromise?.resolve(.failure(err))
            entry.imageContinuation?.resume(throwing: err)
            entry.dataContinuation?.resume(throwing: err)
            return
        }
        var exif = ImagePipeline.shared.extractExif(from: jpg)
        exif.metricDepth = entry.metricDepth
            ?? (entry.wasLiDARDevice ? ApertureDepthEstimator.shared.recentLiDAR(orientation: entry.shutterOrientation) : nil)
        exif.depthZoom = entry.deviceZoom
        exif.focusMirrored = entry.focusMirrored
        let snapTele = telemetryBox.withLock { $0 }
        if exif.focal35 == nil { exif.focal35 = snapTele.focalMM }
        if exif.iso == nil { exif.iso = Int(snapTele.iso) }
        if exif.fNumber == nil { exif.fNumber = snapTele.aperture }
        if exif.exposureTime == nil { exif.exposureTime = snapTele.shutterSec }

        if let dataPromise = entry.dataPromise {
            dataPromise.resolve(.success((jpg, exif, entry.rawData)))
            return
        }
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
