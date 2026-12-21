import Combine
import CoreImage
import Foundation
import ImageIO
import UIKit
import UniformTypeIdentifiers

// MARK: - Auri Library: ungraded masters with editable, non-destructive recipes
//
// Application Support/AuriLibrary/library_index.json
//                                /assets/<UUID>/{master.heic|jpg, master.dng?, thumb.jpg, sidecar.json}
// The sidecar is written last, so a folder without one is an interrupted save. The index can be rebuilt from sidecars.

enum AuriAssetSource: String, Codable { case camera, imported }

/// Every `RenderParams` field an edit can change. Decoding tolerates missing or unknown values, so photos saved by an
/// older or newer version never disappear from the library.
struct AuriEditRecipe: Codable, Equatable {
    var filterKey = "original"
    var filterStrength = 1.0
    var leicaStyle = LeicaGlobalStyle.off
    var authenticLighting = false
    var sceneTier = SceneTier.daylight
    var isNightStack = false
    var exposureSec = 1.0 / 120
    var zoomRatio: Float = 1
    var lensAperture = 1.8
    var palette = PaletteSelection()
    var adjust = ColorAdjust()
    var exposureEV = 0.0
    var aperture = ApertureParams()
    var body = CaptureBody.photo43
    var frameStyle = FrameStyle.none
    var autoFrame = false
    var showLunaBadge = false
    var lunaBadgeText = "IRO."
    var customDeviceName = ""
    var customSubtitle = ""
    var masterLensName = "SUMMILUX-M 1:1.4/35 ASPH."

    /// `upright`: the aperture focus point is stored relative to the upright photo, not the viewfinder it was tapped in.
    init(_ p: RenderParams) {
        filterKey = p.filterKey; filterStrength = p.filterStrength; leicaStyle = p.leicaStyle
        authenticLighting = p.authenticLighting; sceneTier = p.sceneTier; isNightStack = p.isNightStack
        exposureSec = p.exposureSec; zoomRatio = p.zoomRatio; lensAperture = p.lensAperture
        palette = p.palette; adjust = p.adjust; exposureEV = p.exposureEV
        aperture = p.aperture
        let focus = p.aperture.uprightFocus
        aperture.focusX = focus?.x; aperture.focusY = focus?.y
        aperture.orientation = 0; aperture.metricDepth = nil; aperture.depthZoom = 1
        body = p.body; frameStyle = p.frameStyle; autoFrame = p.autoFrame
        showLunaBadge = p.showLunaBadge; lunaBadgeText = p.lunaBadgeText
        customDeviceName = p.customDeviceName; customSubtitle = p.customSubtitle; masterLensName = p.masterLensName
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        func read<T: Decodable>(_ k: CodingKeys, _ into: inout T) { if let v = try? c.decodeIfPresent(T.self, forKey: k) { into = v } }
        read(.filterKey, &filterKey); read(.filterStrength, &filterStrength); read(.leicaStyle, &leicaStyle)
        read(.authenticLighting, &authenticLighting); read(.sceneTier, &sceneTier); read(.isNightStack, &isNightStack)
        read(.exposureSec, &exposureSec); read(.zoomRatio, &zoomRatio); read(.lensAperture, &lensAperture)
        read(.palette, &palette); read(.adjust, &adjust); read(.exposureEV, &exposureEV); read(.aperture, &aperture)
        read(.body, &body); read(.frameStyle, &frameStyle); read(.autoFrame, &autoFrame)
        read(.showLunaBadge, &showLunaBadge); read(.lunaBadgeText, &lunaBadgeText)
        read(.customDeviceName, &customDeviceName); read(.customSubtitle, &customSubtitle); read(.masterLensName, &masterLensName)
    }

    var renderParams: RenderParams {
        var p = RenderParams()
        p.filterKey = filterKey; p.filterStrength = filterStrength; p.leicaStyle = leicaStyle
        p.authenticLighting = authenticLighting; p.sceneTier = sceneTier; p.isNightStack = isNightStack
        p.exposureSec = exposureSec; p.zoomRatio = zoomRatio; p.lensAperture = lensAperture
        p.palette = palette; p.adjust = adjust; p.exposureEV = exposureEV; p.aperture = aperture
        p.body = body; p.frameStyle = frameStyle; p.autoFrame = autoFrame
        p.showLunaBadge = showLunaBadge; p.lunaBadgeText = lunaBadgeText
        p.customDeviceName = customDeviceName; p.customSubtitle = customSubtitle; p.masterLensName = masterLensName
        return p
    }
}

/// The part of `ExifMetadata` frames and the info panel need. The complete EXIF block travels inside the master file.
struct CodableExifSnapshot: Codable, Equatable {
    var make: String?
    var model: String?
    var lensModel: String?
    var focal35: Int?
    var fNumber: Double?
    var exposureTime: Double?
    var iso: Int?
    var dateTime: String?
    var locationTag: String?

    init(_ e: ExifMetadata, createdAt: Date) {
        make = e.make; model = e.model; lensModel = e.lensModel; focal35 = e.focal35; fNumber = e.fNumber
        exposureTime = e.exposureTime; iso = e.iso; locationTag = e.locationTag
        dateTime = e.dateTime ?? Self.stamp.string(from: createdAt)
    }

    func metadata(rawProperties: [CFString: Any] = [:]) -> ExifMetadata {
        ExifMetadata(rawProperties: rawProperties, make: make, model: model, lensModel: lensModel, focal35: focal35, fNumber: fNumber,
                     exposureTime: exposureTime, iso: iso, dateTime: dateTime, locationTag: locationTag)
    }

    private static let stamp: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy:MM:dd HH:mm:ss"
        return f
    }()
}

struct AuriAsset: Codable, Identifiable, Equatable {
    let id: UUID
    let createdAt: Date
    let source: AuriAssetSource
    let captureMode: CaptureMode
    let normalAlgo: NormalAlgo
    let pixelWidth: Int
    let pixelHeight: Int
    let masterFileName: String
    let rawDngFileName: String?
    let thumbFileName: String
    var fileSizeBytes: Int64
    var isFavorite: Bool
    let exif: CodableExifSnapshot
    var recipe: AuriEditRecipe
    let initialRecipe: AuriEditRecipe
    /// Changes whenever the thumbnail does.
    var editedAt: Date?

    var hasDng: Bool { rawDngFileName != nil }
    var isRawDeveloped: Bool { captureMode == .hqRaw || normalAlgo != .hardwareIsp }
}

final class AuriLibraryStore: ObservableObject, @unchecked Sendable {
    static let shared = AuriLibraryStore()

    // Published copies for SwiftUI; only touched on the main thread
    @Published private(set) var assets: [AuriAsset] = []
    @Published private(set) var totalBytes: Int64 = 0
    @Published private(set) var latestThumbnail: UIImage?
    @Published private(set) var isLoaded = false
    /// Photos still being written.
    @Published private(set) var pendingSaves = 0

    /// Where the ungraded picture comes from. RAW is developed again on the library's own queue, with 10-bit precision.
    enum Master {
        case image(UIImage)
        case raw(Data, style: RawDevelopmentStyle, iso: Float)
    }

    private static let longEdgeCap = ImagePipeline.labMasterEdge
    private static let thumbEdge: CGFloat = 360

    private let queue = DispatchQueue(label: "com.xpanleica.library", qos: .utility)
    private var items: [AuriAsset] = [] // the truth; only touched on `queue`
    private let root: URL
    private let thumbCache = NSCache<NSString, UIImage>()
    private let backlogLock = NSLock()
    private var backlog = 0

    private init() {
        let fm = FileManager.default
        root = (fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first ?? fm.temporaryDirectory)
            .appendingPathComponent("AuriLibrary", isDirectory: true)
        thumbCache.countLimit = 400
        queue.async { self.load() }
    }

    // MARK: Locations

    private var indexURL: URL { root.appendingPathComponent("library_index.json") }
    private var assetsURL: URL { root.appendingPathComponent("assets", isDirectory: true) }
    private func folder(_ id: UUID) -> URL { assetsURL.appendingPathComponent(id.uuidString, isDirectory: true) }
    func masterURL(for a: AuriAsset) -> URL { folder(a.id).appendingPathComponent(a.masterFileName) }
    func dngURL(for a: AuriAsset) -> URL? { a.rawDngFileName.map { folder(a.id).appendingPathComponent($0) } }

    // MARK: Saving captures

    /// Stores the ungraded picture of a capture. Returns right away unless several saves are already waiting, in which
    /// case it waits so that a burst cannot pile up full-size pictures in memory.
    func saveCapture(master: Master, graded: UIImage, params: RenderParams, exif: ExifMetadata, mode: CaptureMode, algo: NormalAlgo, dng: Data?) async {
        let defaults = UserDefaults.standard // read directly: captures finish off the main actor
        guard defaults.object(forKey: AppSettings.libraryEnabledKey) as? Bool ?? true else { return }
        let keepDng = defaults.bool(forKey: AppSettings.libraryKeepDngKey)

        var p = params
        if exif.focusMirrored { p.aperture = p.aperture.mirroredFocus() }
        if let f = exif.fNumber, f > 0 { p.lensAperture = f }
        if let t = exif.exposureTime, t > 0 { p.exposureSec = t }
        if !p.autoFrame { p.frameStyle = .none } // the Lab always draws the recipe's frame; the photo was saved without one
        let recipe = AuriEditRecipe(p)

        let waiting = backlogLock.withLock { backlog += 1; return backlog }
        DispatchQueue.main.async { self.pendingSaves += 1 }
        let work: @Sendable () -> Void = { [self] in
            whileKeepingAppAwake {
                autoreleasepool {
                    do {
                        try insert(master: master, thumbSource: graded, recipe: recipe, exif: exif, source: .camera, mode: mode, algo: algo, dng: keepDng ? dng : nil)
                    } catch {
                        NSLog("AuriLibrary: could not save capture: \(error.localizedDescription)")
                    }
                }
            }
            backlogLock.withLock { backlog -= 1 }
            DispatchQueue.main.async { self.pendingSaves -= 1 }
        }
        if waiting > 2 {
            await withCheckedContinuation { cont in queue.async { work(); cont.resume() } }
        } else {
            queue.async(execute: work)
        }
    }

    /// Adds a picture from the photo library, ungraded and with the crop that trims least.
    func importFromData(_ data: Data) async throws -> AuriAsset {
        try await withCheckedThrowingContinuation { cont in
            queue.async { [self] in
                cont.resume(with: Result {
                    try autoreleasepool {
                        guard let ui = ImagePipeline.shared.decodeUpright(from: data, maxEdge: .max) else { throw Self.error("This picture could not be opened.") }
                        let bodies = CaptureBody.allCases
                        var p = RenderParams()
                        p.body = bodies[AuriLibraryPolicy.closestRatio(width: ui.size.width, height: ui.size.height, among: bodies.map { Double($0.aspectRatio) })]
                        p.lunaBadgeText = "IRO."
                        let exif = ImagePipeline.shared.extractExif(from: data)
                        if let f = exif.fNumber, f > 0 { p.lensAperture = f }
                        if let t = exif.exposureTime, t > 0 { p.exposureSec = t }
                        return try insert(master: .image(ui), thumbSource: ui, recipe: AuriEditRecipe(p), exif: exif, source: .imported, mode: .normal, algo: .hardwareIsp, dng: nil)
                    }
                })
            }
        }
    }

    @discardableResult
    private func insert(master: Master, thumbSource: UIImage, recipe: AuriEditRecipe, exif: ExifMetadata, source: AuriAssetSource,
                        mode: CaptureMode, algo: NormalAlgo, dng: Data?) throws -> AuriAsset {
        let id = UUID(), now = Date(), dir = folder(id), fm = FileManager.default
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        do {
            let m = try encodeMaster(master, exif: exif, capped: source == .camera)
            let masterName = m.isHeic ? "master.heic" : "master.jpg"
            try m.data.write(to: dir.appendingPathComponent(masterName), options: .atomic)
            guard let thumb = Self.thumbnail(of: thumbSource), let thumbData = thumb.jpegData(compressionQuality: 0.8) else { throw Self.error("No thumbnail") }
            try thumbData.write(to: dir.appendingPathComponent("thumb.jpg"), options: .atomic)
            var dngName: String?
            if let dng, !dng.isEmpty {
                dngName = "master.dng"
                try dng.write(to: dir.appendingPathComponent("master.dng"), options: .atomic)
            }
            let asset = AuriAsset(id: id, createdAt: now, source: source, captureMode: mode, normalAlgo: algo, pixelWidth: m.width, pixelHeight: m.height,
                                  masterFileName: masterName, rawDngFileName: dngName, thumbFileName: "thumb.jpg",
                                  fileSizeBytes: Int64(m.data.count + thumbData.count + (dngName == nil ? 0 : dng?.count ?? 0)), isFavorite: false,
                                  exif: CodableExifSnapshot(exif, createdAt: now), recipe: recipe, initialRecipe: recipe, editedAt: nil)
            try writeSidecar(asset)
            thumbCache.setObject(thumb, forKey: Self.cacheKey(asset))
            items.insert(asset, at: 0)
            prune()
            commit()
            return asset
        } catch {
            try? fm.removeItem(at: dir)
            throw error
        }
    }

    // MARK: Editing

    /// `thumb`: the edited picture at any size, for the album.
    func updateRecipe(id: UUID, recipe: AuriEditRecipe, thumb: UIImage? = nil) {
        queue.async { [self] in
            guard let i = items.firstIndex(where: { $0.id == id }) else { return }
            guard items[i].recipe != recipe || thumb != nil else { return }
            items[i].recipe = recipe
            if let small = thumb.flatMap(Self.thumbnail(of:)), let data = small.jpegData(compressionQuality: 0.8),
               (try? data.write(to: folder(id).appendingPathComponent(items[i].thumbFileName), options: .atomic)) != nil {
                items[i].editedAt = Date()
                thumbCache.setObject(small, forKey: Self.cacheKey(items[i]))
            }
            saveChange(i)
        }
    }

    func toggleFavorite(id: UUID) {
        queue.async { [self] in
            guard let i = items.firstIndex(where: { $0.id == id }) else { return }
            items[i].isFavorite.toggle()
            saveChange(i)
        }
    }

    private func saveChange(_ i: Int) {
        do { try writeSidecar(items[i]) } catch { NSLog("AuriLibrary: could not save edit: \(error.localizedDescription)") }
        commit()
    }

    func delete(ids: Set<UUID>) {
        queue.async { [self] in
            remove(ids)
            commit()
        }
    }

    func clearAll() {
        queue.async { [self] in
            items = []
            // The whole folder, so files the index does not know about go too
            try? FileManager.default.removeItem(at: assetsURL)
            try? FileManager.default.createDirectory(at: assetsURL, withIntermediateDirectories: true)
            thumbCache.removeAllObjects()
            commit()
        }
    }

    // MARK: Reading

    func asset(_ id: UUID) -> AuriAsset? { assets.first { $0.id == id } }

    /// Full-size ungraded master, decoded lazily.
    func loadMasterCI(for a: AuriAsset) -> CIImage? {
        CIImage(contentsOf: masterURL(for: a), options: [.applyOrientationProperty: true])
    }

    func loadMasterImage(for a: AuriAsset, maxEdge: Int = .max) -> UIImage? {
        guard let data = try? Data(contentsOf: masterURL(for: a), options: .mappedIfSafe) else { return nil }
        return ImagePipeline.shared.decodeUpright(from: data, maxEdge: maxEdge)
    }

    func loadThumbnail(for a: AuriAsset) -> UIImage? {
        let key = Self.cacheKey(a)
        if let hit = thumbCache.object(forKey: key) { return hit }
        guard let img = UIImage(contentsOfFile: folder(a.id).appendingPathComponent(a.thumbFileName).path) else { return nil }
        let ready = img.preparingForDisplay() ?? img
        thumbCache.setObject(ready, forKey: key)
        return ready
    }

    /// The snapshot plus everything stored in the master file itself, for exports.
    func fullExif(for a: AuriAsset) -> ExifMetadata {
        let raw = (try? Data(contentsOf: masterURL(for: a), options: .mappedIfSafe)).map { ImagePipeline.shared.extractExif(from: $0).rawProperties } ?? [:]
        return a.exif.metadata(rawProperties: raw)
    }

    // MARK: Index (all on `queue`)

    private func load() {
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: assetsURL, withIntermediateDirectories: true)
            var url = root, values = URLResourceValues()
            values.isExcludedFromBackup = true
            try url.setResourceValues(values)
        } catch {
            NSLog("AuriLibrary: could not prepare folder: \(error.localizedDescription)")
        }
        // The folders decide what exists: the index only saves reading every sidecar
        struct Lossy: Decodable { let asset: AuriAsset?; init(from d: Decoder) throws { asset = try? AuriAsset(from: d) } }
        let indexed = (try? Data(contentsOf: indexURL)).flatMap { try? Self.decoder.decode([Lossy].self, from: $0) }?.compactMap(\.asset) ?? []
        let byID = Dictionary(indexed.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        var found: [AuriAsset] = []
        for dir in (try? fm.contentsOfDirectory(at: assetsURL, includingPropertiesForKeys: nil)) ?? [] {
            guard let id = UUID(uuidString: dir.lastPathComponent) else { continue }
            let sidecar = dir.appendingPathComponent("sidecar.json")
            if let a = byID[id] {
                found.append(a)
            } else if fm.fileExists(atPath: sidecar.path) {
                if let data = try? Data(contentsOf: sidecar), let a = try? Self.decoder.decode(AuriAsset.self, from: data) { found.append(a) }
            } else {
                try? fm.removeItem(at: dir) // the app was closed in the middle of this save
            }
        }
        items = found.sorted { $0.createdAt > $1.createdAt }
        commit(writeIndex: items != indexed)
        DispatchQueue.main.async { self.isLoaded = true }
    }

    private func commit(writeIndex: Bool = true) {
        if writeIndex {
            do { try Self.encoder.encode(items).write(to: indexURL, options: .atomic) } catch { NSLog("AuriLibrary: could not write index: \(error.localizedDescription)") }
        }
        let snapshot = items, bytes = items.reduce(0) { $0 + $1.fileSizeBytes }
        let thumb = items.first.flatMap(loadThumbnail(for:))
        DispatchQueue.main.async {
            self.assets = snapshot
            self.totalBytes = bytes
            self.latestThumbnail = thumb
        }
    }

    private func writeSidecar(_ a: AuriAsset) throws {
        try Self.encoder.encode(a).write(to: folder(a.id).appendingPathComponent("sidecar.json"), options: .atomic)
    }

    private func remove(_ ids: Set<UUID>) {
        for id in ids where items.contains(where: { $0.id == id }) { try? FileManager.default.removeItem(at: folder(id)) }
        items.removeAll { ids.contains($0.id) }
    }

    private func prune() {
        let gb = UserDefaults.standard.object(forKey: AppSettings.libraryCapKey) as? Double ?? AppSettings.libraryDefaultCapGB
        remove(Set(AuriLibraryPolicy.idsToPrune(items.map { .init(id: $0.id, bytes: $0.fileSizeBytes, createdAt: $0.createdAt, isFavorite: $0.isFavorite) },
                                                capBytes: AuriLibraryPolicy.capBytes(gigabytes: gb))))
    }

    private static let encoder: JSONEncoder = { let e = JSONEncoder(); e.dateEncodingStrategy = .millisecondsSince1970; return e }()
    private static let decoder: JSONDecoder = { let d = JSONDecoder(); d.dateDecodingStrategy = .millisecondsSince1970; return d }()

    // MARK: Encoding

    private func encodeMaster(_ master: Master, exif: ExifMetadata, capped: Bool) throws -> (data: Data, isHeic: Bool, width: Int, height: Int) {
        let meta = ImagePipeline.uprightMetadata(from: exif)
        let image: CGImage
        switch master {
        case .raw(let dng, let style, let iso):
            let pipeline = ImagePipeline.shared
            guard let developed = pipeline.developRawDng(data: dng, style: style, iso: iso) else { throw Self.error("RAW could not be developed") }
            let e = developed.extent
            let area = CGRect(x: 0, y: 0, width: e.width.rounded(.down), height: e.height.rounded(.down))
            let ci = developed.transformed(by: CGAffineTransform(translationX: -e.origin.x, y: -e.origin.y)).cropped(to: area).settingProperties(meta)
            let p3 = CGColorSpace(name: CGColorSpace.displayP3) ?? CGColorSpaceCreateDeviceRGB()
            let quality = [CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String): 0.94]
            // 10 bits keep the latitude of the RAW development for later edits
            if let data = try? pipeline.ciContext.heif10Representation(of: ci, colorSpace: p3, options: quality) {
                return (data, true, Int(area.width), Int(area.height))
            }
            guard let cg = pipeline.ciContext.createCGImage(ci, from: area, format: .RGBA8, colorSpace: p3) else { throw Self.error("RAW could not be rendered") }
            image = cg
        case .image(let ui):
            guard let cg = ui.cgImage else { throw Self.error("Empty picture") }
            image = cg
        }
        let long = max(image.width, image.height)
        // Merged 48 MP results are trimmed to stay lean; 12 and 24 MP photos and imports keep every pixel
        let scale = capped && image.width * image.height > 30_000_000 ? min(1, Double(Self.longEdgeCap) / Double(long)) : 1
        for (type, quality, heic) in [(UTType.heic, 0.94, true), (UTType.jpeg, 0.95, false)] {
            let out = NSMutableData()
            guard let dest = CGImageDestinationCreateWithData(out, type.identifier as CFString, 1, nil) else { continue }
            var props = meta
            props[kCGImageDestinationLossyCompressionQuality as String] = quality
            if scale < 1 { props[kCGImageDestinationImageMaxPixelSize as String] = Self.longEdgeCap }
            CGImageDestinationAddImage(dest, image, props as CFDictionary)
            if CGImageDestinationFinalize(dest) {
                return (out as Data, heic, Int((Double(image.width) * scale).rounded()), Int((Double(image.height) * scale).rounded()))
            }
        }
        throw Self.error("The picture could not be encoded")
    }

    private static func thumbnail(of image: UIImage) -> UIImage? {
        let long = max(image.size.width, image.size.height)
        guard long > 0 else { return nil }
        let s = min(1, thumbEdge / long)
        let size = CGSize(width: max(1, (image.size.width * s).rounded()), height: max(1, (image.size.height * s).rounded()))
        let f = UIGraphicsImageRendererFormat()
        f.scale = 1
        f.opaque = true
        return UIGraphicsImageRenderer(size: size, format: f).image { _ in image.draw(in: CGRect(origin: .zero, size: size)) }
    }

    private static func cacheKey(_ a: AuriAsset) -> NSString { "\(a.id.uuidString)-\(a.editedAt?.timeIntervalSince1970 ?? 0)" as NSString }

    private static func error(_ text: String) -> NSError { NSError(domain: "AuriLibrary", code: 1, userInfo: [NSLocalizedDescriptionKey: text]) }

    /// Keeps iOS from suspending the app in the middle of a save when the user leaves right after the shutter.
    private func whileKeepingAppAwake(_ body: () -> Void) {
        let done = DispatchSemaphore(value: 0)
        ProcessInfo.processInfo.performExpiringActivity(withReason: "Saving to Auri Library") { expired in
            if expired { done.signal() } else { done.wait() }
        }
        body()
        done.signal()
    }
}
