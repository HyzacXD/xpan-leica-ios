import Foundation
import UIKit
import CoreGraphics

struct CubePayload {
    let dimension: Int
    let data: Data
}

struct FilterSection: Identifiable {
    let id: String
    let title: String
    let subtitle: String
    let isFavorites: Bool
    let items: [FilterEntry]
}

enum FilterCollection: String, CaseIterable, Identifiable {
    case leicaSignature = "Leica Signature"
    case filmAndCameras = "Film & Cameras"
    case cinemaPortrait = "Cinema & Portrait"
    case scenesEveryday = "Scenes & Everyday"
    case logPro         = "Log & Pro"
    case customRecipes  = "Custom & Recipes"

    var id: String { rawValue }

    var iconName: String {
        switch self {
        case .leicaSignature: return "camera.aperture"
        case .filmAndCameras: return "film"
        case .cinemaPortrait: return "sparkles.rectangle.stack"
        case .scenesEveryday: return "sun.haze"
        case .logPro:         return "waveform.path.ecg"
        case .customRecipes:  return "cube.transparent"
        }
    }

    var tagline: String {
        switch self {
        case .leicaSignature: return "M9 Neural, M3 Mono & Iconic M"
        case .filmAndCameras: return "Hasselblad, Portra, Fuji, GR & XPan"
        case .cinemaPortrait: return "Cinema Grades, Portrait & Light"
        case .scenesEveryday: return "AI Scene LUTs & Everyday Tones"
        case .logPro:         return "Log Profiles & Technical LUTs"
        case .customRecipes:  return "Imported .cube & Saved Recipes"
        }
    }

    var rawCategories: [String] {
        switch self {
        case .leicaSignature: return ["Leica Neural", "Leica"]
        case .filmAndCameras: return ["Camera Looks", "XPan & Film", "Film"]
        case .cinemaPortrait: return ["Cinematic", "Portrait", "Lighting"]
        case .scenesEveryday: return ["AI Scenes", "Standard"]
        case .logPro:         return ["Log / Pro"]
        case .customRecipes:  return ["Custom"]
        }
    }
}

final class LutCatalog: ObservableObject {
    static let shared = LutCatalog()

    static let favoritesCategory = "★ Favorites"

    /// Streamlined top-level categories (replaces the old 14-tab clutter!)
    static let categories: [String] = [
        "All", "★ Favorites",
        FilterCollection.leicaSignature.rawValue,
        FilterCollection.filmAndCameras.rawValue,
        FilterCollection.cinemaPortrait.rawValue,
        FilterCollection.scenesEveryday.rawValue,
        FilterCollection.logPro.rawValue,
        FilterCollection.customRecipes.rawValue
    ]

    @Published private(set) var version: Int = 0
    @Published private(set) var favoriteKeys: Set<String> = []

    private let favDefaultsKey = "favorite_filter_keys_v1"
    private let lock = NSLock()
    private var entries: [FilterEntry] = []
    private var cubeCache: [String: CubePayload] = [:]
    private var cacheOrder: [String] = []
    private let maxCached = 28

    private init() {
        if let saved = UserDefaults.standard.stringArray(forKey: favDefaultsKey) {
            favoriteKeys = Set(saved)
        }
        reloadAll()
    }

    func isFavorite(_ key: String) -> Bool {
        favoriteKeys.contains(key)
    }

    func toggleFavorite(_ key: String) {
        if favoriteKeys.contains(key) {
            favoriteKeys.remove(key)
        } else {
            favoriteKeys.insert(key)
        }
        UserDefaults.standard.set(Array(favoriteKeys), forKey: favDefaultsKey)
        version += 1
    }

    func favoriteEntries() -> [FilterEntry] {
        all().filter { favoriteKeys.contains($0.key) }
    }

    func entries(in collection: FilterCollection) -> [FilterEntry] {
        let allowed = Set(collection.rawCategories)
        return all().filter { allowed.contains($0.cat) }
    }

    func sections(for collection: FilterCollection) -> [FilterSection] {
        let list = all()
        var out: [FilterSection] = []
        for rawCat in collection.rawCategories {
            let items = list.filter { $0.cat == rawCat }
            if !items.isEmpty {
                out.append(FilterSection(
                    id: "col_\(collection.rawValue)_\(rawCat)",
                    title: Self.sectionHeaderTitle(for: rawCat),
                    subtitle: "\(items.count) looks",
                    isFavorites: false,
                    items: items
                ))
            }
        }
        return out
    }

    /// Resolves the always-accessible Top 5 favorite entries (excluding Original which is always shown first).
    func top5Entries(for pinnedKeys: [String]) -> [FilterEntry] {
        var resolved: [FilterEntry] = []
        var seen: Set<String> = ["original"]
        for key in pinnedKeys {
            guard !seen.contains(key) else { continue }
            let e = byKey(key)
            if e.key == key {
                resolved.append(e)
                seen.insert(key)
            }
            if resolved.count >= 5 { break }
        }
        return resolved
    }

    /// Returns cleanly organized sections with Favorites pinned at top, supporting both 6 curated collections and legacy category names.
    func groupedSections(category: String, searchQuery: String, lutOnly: Bool = false) -> [FilterSection] {
        let q = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let baseList: [FilterEntry]
        if !q.isEmpty {
            baseList = search(q)
        } else if lutOnly {
            baseList = byCategory("Custom")
        } else if category == Self.favoritesCategory {
            let favs = favoriteEntries()
            return favs.isEmpty ? [] : [
                FilterSection(id: "fav_only", title: "★ FAVORITES", subtitle: "\(favs.count) starred looks", isFavorites: true, items: favs)
            ]
        } else if let col = FilterCollection(rawValue: category) {
            return sections(for: col)
        } else if category != "All" {
            let catItems = byCategory(category)
            let favs = catItems.filter { favoriteKeys.contains($0.key) }
            let rest = catItems.filter { !favoriteKeys.contains($0.key) }
            var out: [FilterSection] = []
            if !favs.isEmpty {
                out.append(FilterSection(id: "fav_\(category)", title: "★ FAVORITES IN \(category.uppercased())", subtitle: "\(favs.count) pinned", isFavorites: true, items: favs))
            }
            if !rest.isEmpty {
                out.append(FilterSection(id: "sec_\(category)", title: Self.sectionHeaderTitle(for: category), subtitle: "\(rest.count) looks", isFavorites: false, items: rest))
            }
            return out
        } else {
            baseList = all()
        }

        var sections: [FilterSection] = []

        // 1. Always pin Favorites right at the top when any exist!
        let favItems = baseList.filter { favoriteKeys.contains($0.key) }
        if !favItems.isEmpty {
            sections.append(FilterSection(
                id: "sec_favorites",
                title: "★ FAVORITES",
                subtitle: "\(favItems.count) pinned to top",
                isFavorites: true,
                items: favItems
            ))
        }

        // 2. Group remaining items into well-organized photography sections
        let orderedCats = [
            "Leica Neural", "Leica", "Camera Looks", "XPan & Film",
            "Film", "Cinematic", "Portrait", "Standard", "Lighting", "AI Scenes", "Log / Pro", "Custom"
        ]

        // Put Original cleanly at top of Leica or its own spot inside LUNA/Leica
        for cat in orderedCats {
            let items = baseList.filter { $0.cat == cat }
            if !items.isEmpty {
                sections.append(FilterSection(
                    id: "sec_\(cat)",
                    title: Self.sectionHeaderTitle(for: cat),
                    subtitle: "\(items.count) looks",
                    isFavorites: false,
                    items: items
                ))
            }
        }
        return sections
    }

    static func sectionHeaderTitle(for cat: String) -> String {
        switch cat {
        case "Leica Neural": return "LEICA NEURAL · M9 / M3 ENGINE"
        case "Leica": return "LEICA SIGNATURE & LEGENDARY M"
        case "Camera Looks": return "CAMERA LOOKS (HASSELBLAD · PORTRA · FUJI · GR)"
        case "XPan & Film": return "XPAN & ANALOG HALATION"
        case "Film": return "CLASSIC FILM STOCKS"
        case "Cinematic": return "CINEMATIC & VIDEO GRADES"
        case "Portrait": return "PORTRAIT & STUDIO"
        case "Standard": return "STANDARD & EVERYDAY"
        case "Lighting": return "STUDIO LIGHTING"
        case "AI Scenes": return "AI SCENE LUTS"
        case "Log / Pro": return "LOG / PRO CALIBRATION"
        case "Custom": return "CUSTOM .CUBE & SAVED PRESETS"
        default: return cat.uppercased()
        }
    }

    func reloadAll() {
        var loaded: [FilterEntry] = []
        if let url = Bundle.module.url(forResource: "catalog", withExtension: "json", subdirectory: "luts"),
           let raw = try? Data(contentsOf: url),
           let decoded = try? JSONDecoder().decode([FilterEntry].self, from: raw) {
            loaded = decoded
        } else {
            loaded = [
                FilterEntry(
                    cat: "Leica", name: "Original", key: "original",
                    lut: nil, preset: "original", aiMode: nil,
                    vignette: nil, grain: nil, softGlow: nil,
                    halo: nil, haloR: nil, haloG: nil, haloB: nil,
                    xpan: nil, customURL: nil, savedPreset: nil
                )
            ]
        }

        // Load user-imported .cube LUTs
        let customDir = customLutDirectory()
        if let files = try? FileManager.default.contentsOfDirectory(at: customDir, includingPropertiesForKeys: nil) {
            for file in files.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) where file.pathExtension.lowercased() == "cube" {
                let base = file.deletingPathExtension().lastPathComponent
                let display = base.components(separatedBy: "__").last ?? base
                loaded.append(
                    FilterEntry(
                        cat: "Custom", name: display, key: "custom_\(file.lastPathComponent)",
                        lut: nil, preset: nil, aiMode: nil,
                        vignette: nil, grain: nil, softGlow: nil,
                        halo: nil, haloR: nil, haloG: nil, haloB: nil,
                        xpan: nil, customURL: file, savedPreset: nil
                    )
                )
            }
        }

        // Load user-saved filter presets
        for preset in loadSavedPresets() {
            loaded.append(
                FilterEntry(
                    cat: "Custom", name: preset.name, key: "preset_\(preset.id)",
                    lut: nil, preset: nil, aiMode: nil,
                    vignette: nil, grain: nil, softGlow: nil,
                    halo: nil, haloR: nil, haloG: nil, haloB: nil,
                    xpan: nil, customURL: nil, savedPreset: preset
                )
            )
        }

        lock.lock()
        entries = loaded
        lock.unlock()
        DispatchQueue.main.async { self.version += 1 }
    }

    private func customLutDirectory() -> URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
        let dir = docs.appendingPathComponent("custom_luts", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func presetsFileURL() -> URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
        return docs.appendingPathComponent("saved_presets.json")
    }

    func loadSavedPresets() -> [SavedPreset] {
        guard let data = try? Data(contentsOf: presetsFileURL()),
              let decoded = try? JSONDecoder().decode([SavedPreset].self, from: data) else {
            return []
        }
        return decoded
    }

    func saveUserPreset(_ preset: SavedPreset) {
        var list = loadSavedPresets()
        list.removeAll { $0.id == preset.id }
        list.append(preset)
        if let data = try? JSONEncoder().encode(list) {
            try? data.write(to: presetsFileURL(), options: .atomic)
        }
        reloadAll()
    }

    func deleteCustomEntry(_ entry: FilterEntry) {
        if let url = entry.customURL {
            try? FileManager.default.removeItem(at: url)
            lock.lock()
            cubeCache.removeValue(forKey: entry.key)
            lock.unlock()
        } else if let p = entry.savedPreset {
            var list = loadSavedPresets()
            list.removeAll { $0.id == p.id }
            if let data = try? JSONEncoder().encode(list) {
                try? data.write(to: presetsFileURL(), options: .atomic)
            }
        }
        reloadAll()
    }

    func all() -> [FilterEntry] {
        lock.lock()
        defer { lock.unlock() }
        return entries
    }

    func byCategory(_ cat: String) -> [FilterEntry] {
        if cat == "All" { return all() }
        return all().filter { $0.cat == cat }
    }

    func search(_ query: String) -> [FilterEntry] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if q.isEmpty { return all() }
        return all().filter {
            $0.name.lowercased().contains(q) || $0.cat.lowercased().contains(q) || $0.key.lowercased().contains(q)
        }
    }

    func byKey(_ key: String) -> FilterEntry {
        let migrated: String
        switch key {
        case "luna_cinema": migrated = "leica_m9_neural"
        case "luna_vibrant": migrated = "leica_m9_vibrant"
        case "luna_real": migrated = "leica_m3_monopan"
        default: migrated = key
        }
        let list = all()
        return list.first(where: { $0.key == migrated }) ?? list[0]
    }

    func customLutEntries() -> [FilterEntry] {
        all().filter { $0.customURL != nil }
    }

    /// Loads and caches a bundled 198x198 (33^3) LUT PNG directly by filename (e.g. "cv_bixi_common.png").
    func loadBundledCube(fileName: String) -> CubePayload? {
        let cacheKey = "__bundled_\(fileName)"
        lock.lock()
        if let cached = cubeCache[cacheKey] {
            lock.unlock()
            return cached
        }
        lock.unlock()

        let base = (fileName as NSString).deletingPathExtension
        let ext = (fileName as NSString).pathExtension.isEmpty ? "png" : (fileName as NSString).pathExtension
        guard let url = Bundle.module.url(forResource: base, withExtension: ext, subdirectory: "luts"),
              let data = try? Data(contentsOf: url),
              let img = UIImage(data: data)?.cgImage,
              let payload = Self.stripImageToCube(img, size: 33, cols: 6) else {
            return nil
        }

        lock.lock()
        cubeCache[cacheKey] = payload
        lock.unlock()
        return payload
    }

    func loadCube(for entry: FilterEntry) -> CubePayload? {
        guard entry.lut != nil || entry.customURL != nil else { return nil }
        lock.lock()
        if let cached = cubeCache[entry.key] {
            lock.unlock()
            return cached
        }
        lock.unlock()

        let payload: CubePayload?
        if let lutPath = entry.lut {
            let fileName = (lutPath as NSString).lastPathComponent
            let base = (fileName as NSString).deletingPathExtension
            let ext = (fileName as NSString).pathExtension
            if let url = Bundle.module.url(forResource: base, withExtension: ext, subdirectory: "luts"),
               let data = try? Data(contentsOf: url),
               let img = UIImage(data: data)?.cgImage {
                payload = Self.stripImageToCube(img, size: 33, cols: 6)
            } else {
                payload = nil
            }
        } else if let fileURL = entry.customURL,
                  let text = try? String(contentsOf: fileURL, encoding: .utf8) {
            payload = Self.parseCubeFile(text)
        } else {
            payload = nil
        }

        if let p = payload {
            lock.lock()
            cubeCache[entry.key] = p
            cacheOrder.removeAll(where: { $0 == entry.key })
            cacheOrder.append(entry.key)
            if cacheOrder.count > maxCached {
                let evict = cacheOrder.removeFirst()
                cubeCache.removeValue(forKey: evict)
            }
            lock.unlock()
        }
        return payload
    }

    func importCube(from sourceURL: URL) throws -> FilterEntry {
        let accessed = sourceURL.startAccessingSecurityScopedResource()
        defer { if accessed { sourceURL.stopAccessingSecurityScopedResource() } }

        let text = try String(contentsOf: sourceURL, encoding: .utf8)
        guard let cube = Self.parseCubeFile(text) else {
            throw NSError(domain: "XPanLeica", code: 1, userInfo: [NSLocalizedDescriptionKey: "Invalid .cube 3D LUT file"])
        }
        let rawName = sourceURL.deletingPathExtension().lastPathComponent.trimmingCharacters(in: .whitespacesAndNewlines)
        let displayName = rawName.isEmpty ? "Custom LUT" : rawName
        let safe = displayName.replacingOccurrences(of: "[^a-zA-Z0-9._ -]", with: "_", options: .regularExpression)
        let prefix = UUID().uuidString.prefix(8)
        let dst = customLutDirectory().appendingPathComponent("\(prefix)__\(safe).cube")
        try text.write(to: dst, atomically: true, encoding: .utf8)

        let entry = FilterEntry(
            cat: "Custom", name: displayName, key: "custom_\(dst.lastPathComponent)",
            lut: nil, preset: nil, aiMode: nil,
            vignette: nil, grain: nil, softGlow: nil,
            halo: nil, haloR: nil, haloG: nil, haloB: nil,
            xpan: nil, customURL: dst, savedPreset: nil
        )
        lock.lock()
        cubeCache[entry.key] = cube
        cacheOrder.append(entry.key)
        lock.unlock()
        reloadAll()
        return entry
    }

    /// Converts a 198x198 (6x6 grid of 33x33 slices) PNG strip into CoreImage RGBA float32 cube data.
    static func stripImageToCube(_ cgImage: CGImage, size: Int = 33, cols: Int = 6) -> CubePayload? {
        let w = cgImage.width
        let h = cgImage.height
        let bytesPerRow = w * 4
        var rgba = [UInt8](repeating: 0, count: h * bytesPerRow)
        guard let ctx = CGContext(
            data: &rgba,
            width: w, height: h,
            bitsPerComponent: 8, bytesPerRow: bytesPerRow,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: w, height: h))

        let count = size * size * size * 4
        var floats = [Float](repeating: 1.0, count: count)
        let inv: Float = 1.0 / 255.0
        var dst = 0
        for b in 0..<size {
            let ox = (b % cols) * size
            let oy = (b / cols) * size
            for g in 0..<size {
                let rowOff = (oy + g) * bytesPerRow + ox * 4
                for r in 0..<size {
                    let p = rowOff + r * 4
                    floats[dst] = Float(rgba[p]) * inv
                    floats[dst + 1] = Float(rgba[p + 1]) * inv
                    floats[dst + 2] = Float(rgba[p + 2]) * inv
                    floats[dst + 3] = 1.0
                    dst += 4
                }
            }
        }
        let data = floats.withUnsafeBufferPointer { Data(buffer: $0) }
        return CubePayload(dimension: size, data: data)
    }

    /// Parses standard Adobe/Resolve .cube 3D LUT files (downsamples >64 cubes to 33 for CoreImage).
    static func parseCubeFile(_ text: String) -> CubePayload? {
        var size = 0
        var values: [Float] = []
        for rawLine in text.split(whereSeparator: \.isNewline) {
            let line = rawLine.split(separator: "#", maxSplits: 1).first?.trimmingCharacters(in: .whitespaces) ?? ""
            if line.isEmpty { continue }
            if line.uppercased().hasPrefix("LUT_3D_SIZE") {
                let parts = line.split(whereSeparator: \.isWhitespace)
                if parts.count >= 2, let n = Int(parts[1]), n >= 2, n <= 65 {
                    size = n
                    values.reserveCapacity(n * n * n * 4)
                }
            } else if let first = line.first, first.isNumber || first == "-" || first == "." {
                let parts = line.split(whereSeparator: \.isWhitespace)
                if parts.count >= 3,
                   let r = Float(parts[0]),
                   let g = Float(parts[1]),
                   let b = Float(parts[2]) {
                    values.append(max(0, min(1, r)))
                    values.append(max(0, min(1, g)))
                    values.append(max(0, min(1, b)))
                    values.append(1.0)
                }
            }
        }
        guard size >= 2, values.count >= size * size * size * 4 else { return nil }
        if size <= 64 {
            let exact = Array(values.prefix(size * size * size * 4))
            return CubePayload(dimension: size, data: exact.withUnsafeBufferPointer { Data(buffer: $0) })
        }
        let outN = 33
        var out = [Float](repeating: 1.0, count: outN * outN * outN * 4)
        let scale = Float(size - 1) / Float(outN - 1)
        var dst = 0
        for b in 0..<outN {
            let bi = Int((Float(b) * scale).rounded())
            for g in 0..<outN {
                let gi = Int((Float(g) * scale).rounded())
                for r in 0..<outN {
                    let ri = Int((Float(r) * scale).rounded())
                    let src = ((bi * size + gi) * size + ri) * 4
                    out[dst] = values[src]
                    out[dst + 1] = values[src + 1]
                    out[dst + 2] = values[src + 2]
                    out[dst + 3] = 1.0
                    dst += 4
                }
            }
        }
        return CubePayload(dimension: outN, data: out.withUnsafeBufferPointer { Data(buffer: $0) })
    }
}
