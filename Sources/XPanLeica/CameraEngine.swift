import Foundation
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

final class SpiritLevelState: ObservableObject {
    @Published var rollDeg: Double = 0
    @Published var pitchDeg: Double = 0
    @Published var isTripodSteady: Bool = false
}

// MARK: - High-FPS Direct CAMetalLayer Viewfinder (Zero Main-Thread Rendering!)

final class FastMetalPreviewView: UIView {
    override class var layerClass: AnyClass { CAMetalLayer.self }

    private var metalLayer: CAMetalLayer { layer as! CAMetalLayer }
    private let mtlDevice: MTLDevice?
    private let commandQueue: MTLCommandQueue?
    private let ciContext: CIContext?
    private let renderSemaphore = DispatchSemaphore(value: 2)
    private let sizeLock = NSLock()
    private var cachedDrawableSize: CGSize = CGSize(width: 720, height: 960)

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

    func currentDrawableSize() -> CGSize {
        sizeLock.lock()
        let sz = cachedDrawableSize
        sizeLock.unlock()
        return sz
    }

    /// Renders a pre-sized NV12/CIImage directly on videoQueue without touching the main thread!
    func renderOffMainThread(rawCI: CIImage, grade: (CIImage) -> CIImage) {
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

        guard let drawable = metalLayer.nextDrawable(),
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

final class CameraEngine: NSObject, ObservableObject, @unchecked Sendable {
    let previewView = FastMetalPreviewView(frame: .zero)
    let levelState = SpiritLevelState()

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
    @Published var panoFramesCaptured: Int = 0
    @Published var panoYawProgress: Double = 0
    @Published var panoActive: Bool = false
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
    private let paramsLock = NSLock()
    private var _renderParams = RenderParams()
    var renderParams: RenderParams {
        get { paramsLock.lock(); defer { paramsLock.unlock() }; return _renderParams }
        set { paramsLock.lock(); _renderParams = newValue; paramsLock.unlock() }
    }

    // Physical camera references (guarantees forced Telephoto & zero unwanted auto-macro!)
    private var physicalUW: AVCaptureDevice?
    private var physicalWide: AVCaptureDevice?
    private var physicalTele: AVCaptureDevice?
    private var physicalFront: AVCaptureDevice?
    private var activePhysicalKind: PhysicalLensKind = .wide
    private var teleOpticalZoom: CGFloat = 3.0 // Auto-detected from hardware (3.0 = 77mm or 5.0 = 120mm)
    private var teleOpticalMM: Int = 77

    // Internal AVFoundation pipeline
    private let session = AVCaptureSession()
    private let sessionQueue = DispatchQueue(label: "com.xpanleica.session", qos: .userInitiated)
    private let videoQueue = DispatchQueue(label: "com.xpanleica.video", qos: .userInteractive)
    private let processQueue = DispatchQueue(label: "com.xpanleica.process", qos: .userInitiated)

    private var currentDevice: AVCaptureDevice?
    private var videoInput: AVCaptureDeviceInput?
    private let videoOutput = AVCaptureVideoDataOutput()
    private let photoOutput = AVCapturePhotoOutput()
    private let motionManager = CMMotionManager()
    private var subjectChangeObserver: NSObjectProtocol?
    private var tapFocusResumeWork: DispatchWorkItem?

    private struct PendingPhotoCapture {
        let continuation: CheckedContinuation<(UIImage, ExifMetadata, Data?), Error>
        var rawData: Data?
        var jpegData: Data?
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
            frames: [CIImage],
            highlightAnchor: CIImage?,
            exif: ExifMetadata,
            params: RenderParams,
            dimW: Int,
            dimH: Int,
            isTripod: Bool
        )
    }

    private var latestPreviewCI: CIImage?
    private let latestPreviewLock = NSLock()
    private var lastTelemetryTime: CFAbsoluteTime = 0

    private let captureMapLock = NSLock()
    private var pendingCaptures: [Int64: PendingPhotoCapture] = [:]
    private var inFlightSingleCaptures: Int = 0

    private let jobQueueLock = NSLock()
    private var queuedJobs: [QueuedPhotoJob] = []
    private var isProcessingWorkerActive: Bool = false
    private var backgroundTaskID: UIBackgroundTaskIdentifier = .invalid
    private var burstTask: Task<Void, Never>?
    private var developSessionToken: Int = 0

    // Streaming accumulators
    private var nightAccumulator: LunaNightAccumulator?
    private var nightActive = false
    private var nightStartTime: CFAbsoluteTime = 0
    private var nightTargetSecs: Double = 5.0
    private var nightLastSampleTime: CFAbsoluteTime = 0

    private var longExpAccumulator: LongExposureAccumulator?
    private var longExpActive = false
    private var longExpStartTime: CFAbsoluteTime = 0
    private var longExpTargetSecs: Double = 0 // 0 = manual BULB
    private var longExpLastFrameTime: CFAbsoluteTime = 0
    private var longExpLastPreviewTime: CFAbsoluteTime = 0
    private var maxSupportedPhotoDims: CMVideoDimensions = CMVideoDimensions(width: 4032, height: 3024)
    private var standardPhotoDims: CMVideoDimensions = CMVideoDimensions(width: 4032, height: 3024)

    private var panoFrames: [UIImage] = []
    private var panoRefYaw: Double = 0
    private var panoLastCaptureYaw: Double = 0

    override init() {
        super.init()
        discoverPhysicalHardware()
    }

    deinit {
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

    private func rebuildLensStops(front: Bool) {
        if front {
            let stops = [LensStop(id: "front_1x", focalMM: 23, displayZoom: 1.0, label: "1", kind: .front)]
            DispatchQueue.main.async {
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

        DispatchQueue.main.async {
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
                DispatchQueue.main.async {
                    self?.isAuthorized = granted
                    self?.permissionDenied = !granted
                }
                if granted {
                    self?.configureSession()
                    self?.startMotionUpdates()
                }
            }
        default:
            DispatchQueue.main.async { self.permissionDenied = true }
        }
    }

    func stop() {
        sessionQueue.async { [weak self] in
            self?.session.stopRunning()
        }
        motionManager.stopDeviceMotionUpdates()
    }

    private func configureSession() {
        sessionQueue.async { [weak self] in
            guard let self = self else { return }
            self.session.beginConfiguration()
            self.session.sessionPreset = .photo

            let targetKind: PhysicalLensKind = self.isFrontCamera ? .front : .wide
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
            self.rebuildLensStops(front: self.isFrontCamera)

            DispatchQueue.main.async {
                self.currentAperture = Double(dev.lensAperture)
                self.activePhysicalLensTag = targetKind.rawValue
            }

            if !self.session.isRunning {
                self.session.startRunning()
            }
        }
    }

    /// Unlocks maximum sensor resolution (48MP on Pro wide sensors) + Apple ProRAW & Bayer RAW on the active physical lens.
    private func configurePhotoOutputCapabilities(for dev: AVCaptureDevice) {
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
            DispatchQueue.main.async { self.activeMaxPhotoMP = mp }
        }
        if photoOutput.isAppleProRAWSupported {
            photoOutput.isAppleProRAWEnabled = true
        }
        let rawTypes = photoOutput.availableRawPhotoPixelFormatTypes
        let hasAnyRaw = !rawTypes.isEmpty
        let hasProRaw = rawTypes.contains { AVCapturePhotoOutput.isAppleProRAWPixelFormat($0) }
        DispatchQueue.main.async {
            self.rawAvailableOnActiveLens = hasAnyRaw
            self.proRawAvailableOnActiveLens = hasProRaw
        }
    }

    private func device(for kind: PhysicalLensKind) -> AVCaptureDevice? {
        switch kind {
        case .ultraWide, .macro: return physicalUW ?? physicalWide
        case .wide: return physicalWide
        case .telephoto: return physicalTele ?? physicalWide
        case .front: return physicalFront
        }
    }

    /// Configures AF-C + AE-C + smooth autofocus + high frame rate on the active physical device.
    private func configureContinuousAutoFocus(on dev: AVCaptureDevice, zoomFactor: CGFloat) {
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

        DispatchQueue.main.async {
            self.isAeAfLocked = false
            self.isTapFocusActive = false
            self.currentAperture = Double(dev.lensAperture)
        }
    }

    private func installSubjectAreaObserver(for dev: AVCaptureDevice) {
        if let old = subjectChangeObserver {
            NotificationCenter.default.removeObserver(old)
            subjectChangeObserver = nil
        }
        subjectChangeObserver = NotificationCenter.default.addObserver(
            forName: AVCaptureDevice.subjectAreaDidChangeNotification,
            object: dev,
            queue: nil
        ) { [weak self] _ in
            guard let self = self else { return }
            // When user moves camera to a new scene (and AE/AF is NOT locked), immediately resume continuous AF-C!
            if !self.isAeAfLocked && self.isTapFocusActive {
                self.resumeContinuousAF()
            }
        }
    }

    private func updateVideoConnections() {
        if let conn = videoOutput.connection(with: .video) {
            if conn.isVideoRotationAngleSupported(90) {
                conn.videoRotationAngle = 90
            }
            conn.isVideoMirrored = isFrontCamera
        }
        if let pConn = photoOutput.connection(with: .video) {
            if pConn.isVideoRotationAngleSupported(90) {
                pConn.videoRotationAngle = 90
            }
            pConn.isVideoMirrored = isFrontCamera
        }
    }

    // MARK: - Motion / Spirit Level (Updates Isolated SpiritLevelState ONLY!)

    private func startMotionUpdates() {
        guard motionManager.isDeviceMotionAvailable else { return }
        motionManager.deviceMotionUpdateInterval = 1.0 / 24.0
        motionManager.startDeviceMotionUpdates(to: .main) { [weak self] motion, _ in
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
            // Only publish to lightweight SpiritLevelState (never triggers GCamCameraView full re-render!)
            self.levelState.rollDeg = roll
            self.levelState.pitchDeg = pitch
            self.levelState.isTripodSteady = rotRate < 0.035

            if self.panoActive {
                self.handlePanoramaMotion(yawRad: m.attitude.yaw)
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
                    AudioHapticsEngine.shared.playLensShutterOpen()
                    self.lensCurtainClosed = false
                }
            }
        }
    }

    /// Computes which physical sensor owns a given displayZoom (with zero fallback on Telephoto & zero auto-macro!).
    private func targetPhysicalKind(for displayZoom: CGFloat) -> PhysicalLensKind {
        if isFrontCamera { return .front }
        if macroModeEnabled && physicalUW != nil { return .macro }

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

    private func localDeviceZoom(for displayZoom: CGFloat, kind: PhysicalLensKind) -> CGFloat {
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

    private func switchPhysicalLens(to kind: PhysicalLensKind, localZoom: CGFloat) {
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
        DispatchQueue.main.async {
            self.activePhysicalLensTag = kind.rawValue
        }
    }

    private func applyLocalZoomOnly(_ localZoom: CGFloat, on dev: AVCaptureDevice) {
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

        let targetKind = targetPhysicalKind(for: clampedDisp)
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
            let kind = self.targetPhysicalKind(for: clampedDisp)
            let localZ = self.localDeviceZoom(for: clampedDisp, kind: kind)
            self.switchPhysicalLens(to: kind, localZoom: localZ)
        }
    }

    func cycleFlash() {
        flashMode = (flashMode + 1) % 3
        AudioHapticsEngine.shared.playFilterTick()
        sessionQueue.async { [weak self] in
            guard let self = self, let dev = self.currentDevice, dev.hasTorch else { return }
            try? dev.lockForConfiguration()
            dev.torchMode = (self.flashMode == 2) ? .on : .off
            dev.unlockForConfiguration()
        }
    }

    // MARK: - Focus & Exposure: Continuous AF-C + Single Tap + Tap-and-Hold AE/AF Lock

    /// Single tap: focuses & meters at point, then automatically returns to continuous AF-C when scene changes!
    func tapToFocus(at normalizedPoint: CGPoint) {
        tapFocusResumeWork?.cancel()
        sessionQueue.async { [weak self] in
            guard let self = self, let dev = self.currentDevice else { return }
            try? dev.lockForConfiguration()
            if dev.isFocusPointOfInterestSupported {
                dev.focusPointOfInterest = normalizedPoint
                if dev.isFocusModeSupported(.autoFocus) {
                    dev.focusMode = .autoFocus
                }
            }
            if dev.isExposurePointOfInterestSupported {
                dev.exposurePointOfInterest = normalizedPoint
                if dev.isExposureModeSupported(.autoExpose) {
                    dev.exposureMode = .autoExpose
                }
            }
            dev.isSubjectAreaChangeMonitoringEnabled = true
            dev.unlockForConfiguration()

            DispatchQueue.main.async {
                self.isAeAfLocked = false
                self.isTapFocusActive = true
                AudioHapticsEngine.shared.playFocusLock()
            }

            // Safety auto-resume back to AF-C after 4.0s if not locked
            let work = DispatchWorkItem { [weak self] in
                guard let self = self, !self.isAeAfLocked else { return }
                self.resumeContinuousAF()
            }
            self.tapFocusResumeWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 4.0, execute: work)
        }
    }

    /// Tap-and-hold: focuses & meters at point, then LOCKS both AF and AE until user taps to unlock!
    func lockAeAf(at normalizedPoint: CGPoint) {
        tapFocusResumeWork?.cancel()
        sessionQueue.async { [weak self] in
            guard let self = self, let dev = self.currentDevice else { return }
            try? dev.lockForConfiguration()
            if dev.isFocusPointOfInterestSupported {
                dev.focusPointOfInterest = normalizedPoint
                if dev.isFocusModeSupported(.autoFocus) {
                    dev.focusMode = .autoFocus
                }
            }
            if dev.isExposurePointOfInterestSupported {
                dev.exposurePointOfInterest = normalizedPoint
                if dev.isExposureModeSupported(.autoExpose) {
                    dev.exposureMode = .autoExpose
                }
            }
            dev.isSubjectAreaChangeMonitoringEnabled = false
            dev.unlockForConfiguration()

            // After initial AF/AE convergence (~0.35s), hard-lock both AF and AE
            DispatchQueue.main.async {
                self.isAeAfLocked = true
                self.isTapFocusActive = true
                AudioHapticsEngine.shared.hapticHeavy()
                AudioHapticsEngine.shared.playFocusLock()
            }

            self.sessionQueue.asyncAfter(deadline: .now() + 0.35) { [weak self] in
                guard let self = self, self.isAeAfLocked, let d = self.currentDevice else { return }
                try? d.lockForConfiguration()
                if d.isFocusModeSupported(.locked) { d.focusMode = .locked }
                if d.isExposureModeSupported(.locked) { d.exposureMode = .locked }
                d.unlockForConfiguration()
            }
        }
    }

    /// Unlocks AE/AF Lock and immediately engages full-scene continuous AF-C & AE-C!
    func resumeContinuousAF() {
        tapFocusResumeWork?.cancel()
        sessionQueue.async { [weak self] in
            guard let self = self, let dev = self.currentDevice else { return }
            try? dev.lockForConfiguration()
            let center = CGPoint(x: 0.5, y: 0.5)
            if dev.isFocusPointOfInterestSupported {
                dev.focusPointOfInterest = center
            }
            if dev.isFocusModeSupported(.continuousAutoFocus) {
                dev.focusMode = .continuousAutoFocus
            }
            if dev.isExposurePointOfInterestSupported {
                dev.exposurePointOfInterest = center
            }
            if dev.isExposureModeSupported(.continuousAutoExposure) {
                dev.exposureMode = .continuousAutoExposure
            }
            dev.isSubjectAreaChangeMonitoringEnabled = true
            dev.unlockForConfiguration()

            DispatchQueue.main.async {
                self.isAeAfLocked = false
                self.isTapFocusActive = false
            }
        }
    }

    func applyManualParams(_ manual: ManualCamParams) {
        sessionQueue.async { [weak self] in
            guard let self = self, let dev = self.currentDevice else { return }
            try? dev.lockForConfiguration()

            if manual.shutterIndex > 0 || manual.isoIndex > 0 {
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
                if !self.isAeAfLocked && dev.isExposureModeSupported(.continuousAutoExposure) {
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
                if !self.isAeAfLocked && dev.isFocusModeSupported(.continuousAutoFocus) {
                    dev.focusMode = .continuousAutoFocus
                }
            } else if dev.isLockingFocusWithCustomLensPositionSupported {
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
        if longExpActive { finishLongExposure(); return }
        if panoActive { finishPanorama(); return }

        switch mode {
        case .fast:
            captureSingle(fastMode: true, mode: .fast, isBurst: false)
        case .liveArt:
            captureSingle(fastMode: false, mode: .liveArt, isBurst: false)
        case .normal:
            captureSingle(fastMode: false, mode: .normal, isBurst: false)
        case .night:
            guard !isCapturing && currentInFlightSingles() == 0 else { return }
            startNightCapture()
        case .longExp:
            guard !isCapturing && currentInFlightSingles() == 0 else { return }
            startLongExposure()
        case .panorama:
            guard !isCapturing && currentInFlightSingles() == 0 else { return }
            startPanorama()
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
            // Native 48MP Pro sensors fuse 4 aligned full-res frames; 12MP sensors run 5-frame 1.8x shift-and-add super-res!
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

    private func currentInFlightSingles() -> Int {
        captureMapLock.lock()
        defer { captureMapLock.unlock() }
        return inFlightSingleCaptures
    }

    private func totalPendingCount() -> Int {
        captureMapLock.lock()
        let inFlight = inFlightSingleCaptures
        captureMapLock.unlock()
        jobQueueLock.lock()
        let queued = queuedJobs.count + (isProcessingWorkerActive ? 1 : 0)
        jobQueueLock.unlock()
        return inFlight + queued
    }

    private func refreshQueueCountUI() {
        captureMapLock.lock()
        let inFlight = inFlightSingleCaptures
        captureMapLock.unlock()
        jobQueueLock.lock()
        let queued = queuedJobs.count + (isProcessingWorkerActive ? 1 : 0)
        jobQueueLock.unlock()
        let total = inFlight + queued
        DispatchQueue.main.async {
            self.processingQueueCount = total
        }
    }

    private func enqueueProcessingJob(_ job: QueuedPhotoJob) {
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

    private func beginQueueBackgroundTask() {
        DispatchQueue.main.async { [weak self] in
            guard let self = self, self.backgroundTaskID == .invalid else { return }
            self.backgroundTaskID = UIApplication.shared.beginBackgroundTask(withName: "XPanLeicaPhotoQueue") { [weak self] in
                guard let self = self else { return }
                if self.backgroundTaskID != .invalid {
                    UIApplication.shared.endBackgroundTask(self.backgroundTaskID)
                    self.backgroundTaskID = .invalid
                }
            }
        }
    }

    private func endQueueBackgroundTask() {
        DispatchQueue.main.async { [weak self] in
            guard let self = self, self.backgroundTaskID != .invalid else { return }
            UIApplication.shared.endBackgroundTask(self.backgroundTaskID)
            self.backgroundTaskID = .invalid
        }
    }

    private func popNextProcessingJob() -> QueuedPhotoJob? {
        jobQueueLock.withLock {
            if queuedJobs.isEmpty {
                isProcessingWorkerActive = false
                return nil
            }
            return queuedJobs.removeFirst()
        }
    }

    private func decrementInFlightSingles() {
        captureMapLock.withLock {
            inFlightSingleCaptures = max(0, inFlightSingleCaptures - 1)
        }
        refreshQueueCountUI()
    }

    private func runProcessingQueueLoop() async {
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

    private func processSingleJob(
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
                    allowGainmap: true
                )
            }

            let entry = LutCatalog.shared.byKey(params.filterKey)
            let saveTag = usedRawPipeline ? "\(entry.name) · \(algo.shortTag)" : entry.name
            let attachDng: Data? = (saveRawDng || algo == .processZero) ? dng : nil
            let canPair = !params.body.isXPan && !params.autoFrame
            let allowGainmap = !params.body.isXPan && !params.autoFrame && !usedRawPipeline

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

    private func processMultiFrameJob(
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

    private func processNightStackJob(
        framesToMerge: [CIImage],
        hiFrame: CIImage?,
        exifFinal: ExifMetadata,
        params: RenderParams,
        dimW: Int,
        dimH: Int,
        isTripod: Bool
    ) async {
        let finalResult: (UIImage?, Int) = autoreleasepool {
            guard !framesToMerge.isEmpty else { return (nil, 0) }
            let scored = framesToMerge.enumerated().map { (idx, ci) in
                (idx, ci, LunaNightAccumulator.sharpnessScore(of: ci))
            }
            let sorted = scored.sorted { $0.2 > $1.2 }

            let acc = LunaNightAccumulator(width: dimW, height: dimH)
            for (_, ci, _) in sorted {
                acc.addFrame(ci, isTripod: isTripod)
            }
            if let hi = hiFrame {
                acc.mergeHighlightAnchor(hi, isTripod: isTripod)
            }

            guard let merged = acc.finalize() else { return (nil, 0) }
            var p = params
            p.sceneTier = .dark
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

        DispatchQueue.main.async {
            self.isCapturing = true
            self.hqTargetFrames = count
            self.hqFramesCaptured = 0
            self.captureProgress = 0.05
            self.captureStageLabel = initialLabel
            self.frozenFrame = snap
            AudioHapticsEngine.shared.playShutter(isCurtain: true, isX2D: !params.body.isXPan)
        }

        Task {
            do {
                var jpegFrames: [UIImage] = []
                var rawDngFrames: [Data] = []
                var firstExif = ExifMetadata()
                var firstDng: Data? = nil

                for i in 0..<count {
                    let (img, exif, dng) = try await captureStillPhoto(
                        wantRaw: isRawMode,
                        preferBayerOnly: false,
                        useMaxResolution: isUltraPixel
                    )
                    if i == 0 { firstExif = exif; firstDng = dng }
                    jpegFrames.append(img)
                    if let rawData = dng { rawDngFrames.append(rawData) }
                    await MainActor.run {
                        self.hqFramesCaptured = i + 1
                        self.captureProgress = 0.40 * Double(i + 1) / Double(count)
                        AudioHapticsEngine.shared.hapticLight()
                    }
                }

                let capturedJpegs = jpegFrames
                let capturedRaws = rawDngFrames
                let capturedExif = firstExif
                let currentISOVal = Float(capturedExif.iso ?? Int(self.currentISO))
                let tierVal = self.sceneTier

                // Sensor burst complete — release the viewfinder immediately & process/merge in the background FIFO queue!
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
            } catch {
                await MainActor.run {
                    self.frozenFrame = nil
                    self.isCapturing = false
                    self.lastErrorToast = error.localizedDescription
                }
            }
        }
    }

    // MARK: - True Hardware OIS Multi-Frame LUNA Night (Sharpest-Anchor + 3x3 Homography + Highlight Bracket + Linear Merge)

    private func startNightCapture() {
        let secs = Double(AppSettings.shared.nightSeconds)
        let snap = snapshotPreviewUIImage()
        let isTripod = levelState.isTripodSteady
        let params = renderParams
        let dim = params.body.isXPan ? (w: 2925, h: 1080) : (w: 2268, h: 3024)
        // Capture real OIS-stabilized full-res still frames evenly spaced across nightSeconds (6..16 frames!)
        let targetFrameCount = max(6, min(16, Int((secs * (isTripod ? 1.8 : 2.2)).rounded())))
        nightActive = true

        // Engage OIS-safe slow shutter (handheld <= 1/10s so every still is razor-sharp with OIS; tripod <= 1/2s!)
        engageSlowShutterForNight(isTripod: isTripod)

        DispatchQueue.main.async {
            self.isCapturing = true
            self.frozenFrame = snap
            self.nightRemainingSec = secs
            self.nightFramesCount = 0
            self.captureProgress = 0.04
            self.captureStageLabel = isTripod ? "NIGHT · Tripod OIS Burst" : "NIGHT · OIS Multi-Frame Stack"
            AudioHapticsEngine.shared.playShutter(isCurtain: true, isX2D: !params.body.isXPan)
        }

        Task {
            // Brief settle for custom slow shutter to lock in cleanly
            try? await Task.sleep(nanoseconds: 160_000_000)

            var stillFrames: [CIImage] = []
            var capturedExif = self.currentLiveExif()
            let startTime = CFAbsoluteTimeGetCurrent()

            for i in 0..<targetFrameCount {
                guard self.nightActive else { break }
                if let (img, exif, _) = try? await self.captureStillPhoto(
                    wantRaw: false,
                    preferBayerOnly: false,
                    useMaxResolution: false,
                    preferSpeed: true
                ), let ci = CIImage(image: img) {
                    if i == 0 { capturedExif = exif }
                    let cropped = ImagePipeline.shared.cropToBody(ci, body: params.body)
                    stillFrames.append(cropped)
                }

                let elapsed = CFAbsoluteTimeGetCurrent() - startTime
                let rem = max(0, secs - elapsed)
                let progress = min(0.68, 0.68 * Double(i + 1) / Double(targetFrameCount))
                let capturedCount = stillFrames.count
                await MainActor.run {
                    self.nightFramesCount = capturedCount
                    self.nightRemainingSec = rem
                    self.captureProgress = progress
                    AudioHapticsEngine.shared.hapticLight()
                }

                // Pace burst cleanly across the requested nightSeconds without rushing or stalling
                let idealElapsed = secs * Double(i + 1) / Double(targetFrameCount + 1)
                if idealElapsed > elapsed + 0.04 {
                    let waitNs = UInt64(min(0.45, idealElapsed - elapsed) * 1_000_000_000)
                    try? await Task.sleep(nanoseconds: waitNs)
                }
            }

            // Capture 1 short-exposure highlight anchor frame (-2 EV shutter) to protect streetlights & neon!
            var highlightAnchor: CIImage? = nil
            if self.nightActive && !stillFrames.isEmpty {
                self.engageShortHighlightShutterForNight()
                try? await Task.sleep(nanoseconds: 90_000_000)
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

            // Exposure finished — release the camera right away & hand homography alignment/fusion to the background queue!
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

    private func engageSlowShutterForNight(isTripod: Bool) {
        sessionQueue.async { [weak self] in
            guard let self = self, let dev = self.currentDevice else { return }
            try? dev.lockForConfiguration()
            if dev.isFocusModeSupported(.locked) { dev.focusMode = .locked }
            if dev.isWhiteBalanceModeSupported(.locked) { dev.whiteBalanceMode = .locked }

            if dev.isExposureModeSupported(.custom) {
                let minD = CMTimeGetSeconds(dev.activeFormat.minExposureDuration)
                let maxD = CMTimeGetSeconds(dev.activeFormat.maxExposureDuration)
                let curD = CMTimeGetSeconds(dev.exposureDuration)
                let curISO = dev.iso

                // OIS-safe slow shutter: handheld 1/10s (100ms) keeps individual stills crisp; tripod up to 1/2s!
                let targetShutter = min(maxD, max(minD, isTripod ? 0.45 : 0.10))
                let evBoost: Double = (self.sceneTier == .dark) ? 1.85 : (self.sceneTier == .dim ? 1.35 : 1.0)
                let neededISO = Float(Double(curISO) * (curD / max(1e-4, targetShutter)) * evBoost)
                let clampedISO = max(dev.activeFormat.minISO, min(min(dev.activeFormat.maxISO, isTripod ? 1200 : 2400), neededISO))
                let dur = CMTimeMakeWithSeconds(targetShutter, preferredTimescale: 1_000_000)
                dev.setExposureModeCustom(duration: dur, iso: clampedISO, completionHandler: nil)
            }
            dev.unlockForConfiguration()
        }
    }

    private func engageShortHighlightShutterForNight() {
        sessionQueue.async { [weak self] in
            guard let self = self, let dev = self.currentDevice else { return }
            try? dev.lockForConfiguration()
            if dev.isExposureModeSupported(.custom) {
                let minD = CMTimeGetSeconds(dev.activeFormat.minExposureDuration)
                let curD = CMTimeGetSeconds(dev.exposureDuration)
                let shortD = max(minD, curD * 0.25)
                let dur = CMTimeMakeWithSeconds(shortD, preferredTimescale: 1_000_000)
                dev.setExposureModeCustom(duration: dur, iso: dev.iso, completionHandler: nil)
            }
            dev.unlockForConfiguration()
        }
    }

    private func finishNightCapture() {
        nightActive = false
    }

    // MARK: - Smart Long Exposure (Auto Smart / Light Trails / Silky Motion + Duration Presets + Handheld Stabilization)

    private func startLongExposure() {
        let mode = AppSettings.shared.longExpMode
        let targetSec = Double(AppSettings.shared.longExpSeconds) // 0 = BULB (manual stop)
        let dim = renderParams.body.isXPan ? (w: 1950, h: 720) : (w: 1350, h: 1800)

        longExpAccumulator = LongExposureAccumulator(width: dim.w, height: dim.h, mode: mode)
        longExpStartTime = CFAbsoluteTimeGetCurrent()
        longExpTargetSecs = targetSec
        longExpLastFrameTime = 0
        longExpLastPreviewTime = 0
        longExpActive = true

        // Lock AF/WB and step down shutter speed (preserving exact scene EV!) for continuous, non-dotted motion trails!
        engageSmoothShutterForLongExp()

        DispatchQueue.main.async {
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
    }

    private func engageSmoothShutterForLongExp() {
        sessionQueue.async { [weak self] in
            guard let self = self, let dev = self.currentDevice else { return }
            try? dev.lockForConfiguration()
            if dev.isFocusModeSupported(.locked) { dev.focusMode = .locked }
            if dev.isWhiteBalanceModeSupported(.locked) { dev.whiteBalanceMode = .locked }

            if dev.isExposureModeSupported(.custom) {
                let minD = CMTimeGetSeconds(dev.activeFormat.minExposureDuration)
                let maxD = CMTimeGetSeconds(dev.activeFormat.maxExposureDuration)
                let curD = max(1e-5, CMTimeGetSeconds(dev.exposureDuration))
                let curISO = Double(dev.iso)

                // Compute current exposure product (ISO * shutter) and slow shutter as far as minISO allows without overexposing!
                let exposureProduct = curISO * curD
                let maxCleanShutter = exposureProduct / Double(max(25.0, dev.activeFormat.minISO))
                // Cap single frame around 1/8s (0.125s) so live preview updates smoothly while light trails stay gap-free!
                let desiredShutter = min(maxD, max(minD, min(0.125, max(curD, maxCleanShutter))))
                let matchedISO = Float(exposureProduct / max(1e-5, desiredShutter))
                let clampedISO = max(dev.activeFormat.minISO, min(dev.activeFormat.maxISO, matchedISO))
                let dur = CMTimeMakeWithSeconds(desiredShutter, preferredTimescale: 1_000_000)
                dev.setExposureModeCustom(duration: dur, iso: clampedISO, completionHandler: nil)
            }
            dev.unlockForConfiguration()
        }
    }

    private func finishLongExposure() {
        guard longExpActive else { return }
        longExpActive = false
        let acc = longExpAccumulator
        longExpAccumulator = nil
        let params = renderParams
        let exif = currentLiveExif()
        let leMode = AppSettings.shared.longExpMode

        restoreAutoExposureAfterLongCapture()

        DispatchQueue.main.async {
            self.captureStageLabel = "Rendering \(leMode.fullTitle)..."
            self.captureProgress = 0.80
        }

        Task {
            // Drain all queued frames before full-res linear render!
            await drainProcessQueue()

            let finalResult = await Task.detached(priority: .userInitiated) { () -> (UIImage?, Int) in
                guard let accumulator = acc, let raw = accumulator.renderFull() else { return (nil, 0) }
                var p = params
                p.lunaBadgeText = "LUNA. Long Exp"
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
                _ = try? await ImagePipeline.shared.saveToPhotos(image: img, exif: exif, filterName: "\(entry.name) LongExp")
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

    private func restoreAutoExposureAfterLongCapture() {
        sessionQueue.async { [weak self] in
            guard let self = self, let dev = self.currentDevice else { return }
            try? dev.lockForConfiguration()
            if !self.isAeAfLocked {
                if dev.isFocusModeSupported(.continuousAutoFocus) { dev.focusMode = .continuousAutoFocus }
                if dev.isExposureModeSupported(.continuousAutoExposure) { dev.exposureMode = .continuousAutoExposure }
            }
            if dev.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) { dev.whiteBalanceMode = .continuousAutoWhiteBalance }
            dev.unlockForConfiguration()
        }
    }

    private func drainProcessQueue() async {
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            processQueue.async {
                cont.resume()
            }
        }
    }

    // MARK: - Double Exposure (2-Shot Linear Blend)

    private func captureDoubleExposureStep() {
        let params = renderParams
        DispatchQueue.main.async {
            self.isCapturing = true
            self.curtainFlashToken += 1
            AudioHapticsEngine.shared.playShutter(isCurtain: true, isX2D: !params.body.isXPan)
        }

        Task {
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

    // MARK: - Panorama XPAN (Gyro-Guided 5-Frame 65:24 Stitch)

    private func startPanorama() {
        panoFrames = []
        panoRefYaw = motionManager.deviceMotion?.attitude.yaw ?? 0
        panoLastCaptureYaw = panoRefYaw
        panoActive = true
        DispatchQueue.main.async {
            self.isCapturing = true
            self.panoFramesCaptured = 0
            self.panoYawProgress = 0
            self.captureStageLabel = "PANORAMA · Pan smoothly →"
            AudioHapticsEngine.shared.playShutter(isCurtain: true, isX2D: false)
        }
        capturePanoFrame()
    }

    private func handlePanoramaMotion(yawRad: Double) {
        var delta = yawRad - panoRefYaw
        if delta > .pi { delta -= 2 * .pi }
        if delta < -.pi { delta += 2 * .pi }
        let deg = -delta * 180.0 / .pi
        panoYawProgress = max(-1, min(1, deg / 48.0))

        var step = yawRad - panoLastCaptureYaw
        if step > .pi { step -= 2 * .pi }
        if step < -.pi { step += 2 * .pi }
        if abs(step * 180.0 / .pi) >= 10.5 && panoFrames.count < 5 {
            panoLastCaptureYaw = yawRad
            capturePanoFrame()
        }
        if panoFrames.count >= 5 {
            finishPanorama()
        }
    }

    private func capturePanoFrame() {
        if let snap = snapshotPreviewUIImage() {
            panoFrames.append(snap)
            DispatchQueue.main.async {
                self.panoFramesCaptured = self.panoFrames.count
                AudioHapticsEngine.shared.hapticLight()
            }
        }
    }

    private func finishPanorama() {
        guard panoActive else { return }
        panoActive = false
        let frames = panoFrames
        panoFrames = []
        let params = renderParams
        let exif = currentLiveExif()

        DispatchQueue.main.async {
            self.captureStageLabel = "Stitching XPAN 65:24..."
        }

        Task {
            let finalImg = await Task.detached(priority: .userInitiated) { () -> UIImage? in
                guard let stitched = ImagePipeline.shared.stitchPanorama(frames) else { return nil }
                var p = params
                p.body = .xpan
                p.lunaBadgeText = "LUNA. XPAN"
                return ImagePipeline.shared.renderFull(
                    image: stitched, params: p, exif: exif,
                    applyCrop: false, applyFrame: p.autoFrame
                )
            }.value

            if let img = finalImg {
                let entry = LutCatalog.shared.byKey(params.filterKey)
                _ = try? await ImagePipeline.shared.saveToPhotos(image: img, exif: exif, filterName: "\(entry.name) Pano")
                await MainActor.run {
                    self.lastSavedThumbnail = img
                    self.lastCapturedFull = img
                    self.lastCapturedExif = exif
                    AudioHapticsEngine.shared.hapticHeavy()
                }
            }
            await MainActor.run {
                self.isCapturing = false
                self.panoFramesCaptured = 0
                self.panoYawProgress = 0
            }
        }
    }

    // MARK: - Low-Level AVCapturePhotoOutput Bridge (True Bayer RAW · Apple ProRAW · 48MP Ultra Pixel)

    private func captureStillPhoto(
        wantRaw: Bool,
        preferBayerOnly: Bool = false,
        useMaxResolution: Bool = false,
        preferSpeed: Bool = false
    ) async throws -> (UIImage, ExifMetadata, Data?) {
        try await withCheckedThrowingContinuation { cont in
            self.sessionQueue.async { [weak self] in
                guard let self = self else {
                    cont.resume(throwing: NSError(domain: "XPanLeica", code: 30))
                    return
                }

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

                if self.photoOutput.supportedFlashModes.contains(.on) && self.flashMode == 1 {
                    settings.flashMode = .on
                } else {
                    settings.flashMode = .off
                }

                // Track each shot independently by uniqueID so rapid / burst captures never collide!
                self.captureMapLock.lock()
                self.pendingCaptures[settings.uniqueID] = PendingPhotoCapture(continuation: cont, rawData: nil, jpegData: nil)
                self.captureMapLock.unlock()

                self.photoOutput.capturePhoto(with: settings, delegate: self)
            }
        }
    }

    private func snapshotPreviewUIImage() -> UIImage? {
        latestPreviewLock.lock()
        let ci = latestPreviewCI
        latestPreviewLock.unlock()
        guard let img = ci, let cg = ImagePipeline.shared.ciContext.createCGImage(img, from: img.extent) else { return nil }
        return UIImage(cgImage: cg)
    }

    private func currentLiveExif() -> ExifMetadata {
        ExifMetadata(
            make: "Apple",
            model: ExifMetadata.readableHardwareModel(),
            focal35: currentFocalMM,
            fNumber: currentAperture,
            exposureTime: currentShutterSec,
            iso: Int(currentISO),
            dateTime: nil
        )
    }
}

// MARK: - AVCaptureVideoDataOutputSampleBufferDelegate (60fps NV12 Direct Metal Render!)

extension CameraEngine: AVCaptureVideoDataOutputSampleBufferDelegate {
    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        autoreleasepool {
            guard let pb = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
            let rawCI = CIImage(cvPixelBuffer: pb)

            latestPreviewLock.lock()
            latestPreviewCI = rawCI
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
                if abs(iso - currentISO) > 15 || abs(exp - currentShutterSec) > 0.002 || tier != sceneTier {
                    // Keep renderParams synced with real EXIF exposure & zoom for LeicaDaylight / StockShading / IPE!
                    paramsLock.lock()
                    _renderParams.sceneTier = tier
                    _renderParams.exposureSec = exp
                    _renderParams.zoomRatio = Float(max(0.5, self.currentZoom))
                    paramsLock.unlock()
                    DispatchQueue.main.async {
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
                let isTripod = levelState.isTripodSteady
                DispatchQueue.main.async {
                    self.nightRemainingSec = rem
                    self.captureProgress = min(0.72, 0.72 * elapsed / max(1, self.nightTargetSecs))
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
                            DispatchQueue.main.async { self?.nightFramesCount = acc.frameCount }
                        }
                    }
                }
            }

            // Streaming Smart Long Exposure
            if longExpActive, let acc = longExpAccumulator {
                let elapsed = now - longExpStartTime
                let isTripod = levelState.isTripodSteady
                let maxSec = longExpTargetSecs > 0 ? longExpTargetSecs : 60.0
                DispatchQueue.main.async {
                    self.longExpElapsedSec = elapsed
                    if self.longExpTargetSecs > 0 {
                        self.captureProgress = min(0.80, 0.80 * elapsed / self.longExpTargetSecs)
                    }
                }
                if elapsed >= maxSec {
                    finishLongExposure()
                } else if now - longExpLastFrameTime >= 0.10 {
                    longExpLastFrameTime = now
                    let cropped = ImagePipeline.shared.cropToBody(rawCI, body: renderParams.body)
                    if let cg = ImagePipeline.shared.ciContext.createCGImage(cropped, from: cropped.extent) {
                        let frameCI = CIImage(cgImage: cg)
                        let wantPreview = (now - longExpLastPreviewTime >= 0.30)
                        if wantPreview { longExpLastPreviewTime = now }
                        processQueue.async { [weak self] in
                            acc.addFrame(frameCI, isTripod: isTripod)
                            let cnt = acc.frameCount
                            if wantPreview, let prev = acc.renderPreview(maxEdge: 720) {
                                DispatchQueue.main.async {
                                    self?.longExpFramesCount = cnt
                                    self?.longExpPreviewImage = prev
                                }
                            } else {
                                DispatchQueue.main.async { self?.longExpFramesCount = cnt }
                            }
                        }
                    }
                }
            }

            // Direct off-main-thread Metal render on pre-scaled drawable bounds!
            let params = renderParams
            let iso = currentISO
            previewView.renderOffMainThread(rawCI: rawCI) { fittedCI in
                ImagePipeline.shared.applyGrading(to: fittedCI, params: params, iso: iso, isPreview: true)
            }
        }
    }
}

// MARK: - AVCapturePhotoCaptureDelegate (Multi-Shot Keyed by uniqueID)

extension CameraEngine: AVCapturePhotoCaptureDelegate {
    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        let uid = photo.resolvedSettings.uniqueID
        if let err = error {
            captureMapLock.lock()
            let pending = pendingCaptures.removeValue(forKey: uid)
            captureMapLock.unlock()
            pending?.continuation.resume(throwing: err)
            return
        }
        guard let data = photo.fileDataRepresentation() else { return }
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

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishCaptureFor resolvedSettings: AVCaptureResolvedPhotoSettings, error: Error?) {
        let uid = resolvedSettings.uniqueID
        captureMapLock.lock()
        let pending = pendingCaptures.removeValue(forKey: uid)
        captureMapLock.unlock()
        guard let entry = pending else { return }

        if let err = error {
            entry.continuation.resume(throwing: err)
            return
        }
        guard let jpg = entry.jpegData,
              let ui = ImagePipeline.shared.decodeUpright(from: jpg, maxEdge: Int.max) else {
            entry.continuation.resume(throwing: NSError(domain: "XPanLeica", code: 31, userInfo: [NSLocalizedDescriptionKey: "Failed to decode captured photo"]))
            return
        }
        var exif = ImagePipeline.shared.extractExif(from: jpg)
        if exif.focal35 == nil { exif.focal35 = currentFocalMM }
        if exif.iso == nil { exif.iso = Int(currentISO) }
        if exif.fNumber == nil { exif.fNumber = currentAperture }
        if exif.exposureTime == nil { exif.exposureTime = currentShutterSec }
        entry.continuation.resume(returning: (ui, exif, entry.rawData))
    }
}
