import Foundation

// MARK: - Auri Library rules (Foundation only; tested by scripts/library/run_tests.sh)

enum AuriLibraryPolicy {
    struct Item {
        let id: UUID
        let bytes: Int64
        let createdAt: Date
        let isFavorite: Bool
    }

    static func capBytes(gigabytes: Double) -> Int64 { gigabytes > 0 ? Int64(gigabytes * 1_000_000_000) : 0 }

    /// Photos to delete once the library exceeds the cap: oldest first until 90 % of the cap, never a favorite and never
    /// the newest photo. A cap of 0 means unlimited.
    static func idsToPrune(_ items: [Item], capBytes: Int64) -> [UUID] {
        var total = items.reduce(0) { $0 + $1.bytes }
        guard capBytes > 0, total > capBytes else { return [] }
        let target = Int64(Double(capBytes) * 0.90)
        var out: [UUID] = []
        for item in items.sorted(by: { $0.createdAt < $1.createdAt }).dropLast() where !item.isFavorite {
            if total <= target { break }
            out.append(item.id)
            total -= item.bytes
        }
        return out
    }

    /// Size of the centred crop `ImagePipeline.cropToBody` takes; `ratio` is long side over short side.
    private static func crop(_ w: Double, _ h: Double, _ ratio: Double) -> (w: Double, h: Double) {
        let target = h > w ? 1 / ratio : ratio
        return w / target <= h ? (w, w / target) : (h * target, h)
    }

    /// Moves a focus point (0...1 inside one crop) to the same subject inside another crop; nil when it was cropped away.
    static func remapFocus(x: Double, y: Double, width: Double, height: Double, from: Double, to: Double) -> (x: Double, y: Double)? {
        guard width > 0, height > 0, from > 0, to > 0 else { return nil }
        let a = crop(width, height, from), b = crop(width, height, to)
        let nx = 0.5 + (x - 0.5) * a.w / b.w, ny = 0.5 + (y - 0.5) * a.h / b.h
        return (0...1).contains(nx) && (0...1).contains(ny) ? (nx, ny) : nil
    }

    /// Index of the crop that keeps most of a picture.
    static func closestRatio(width: Double, height: Double, among ratios: [Double]) -> Int {
        func kept(_ r: Double) -> Double { let c = crop(width, height, r); return c.w * c.h }
        return ratios.indices.max { kept(ratios[$0]) < kept(ratios[$1]) } ?? 0
    }
}
