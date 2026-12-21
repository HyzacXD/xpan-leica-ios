import Foundation

var failures = 0
func check(_ ok: Bool, _ what: String) { if !ok { failures += 1 }; print(ok ? "  ok   " : "  FAIL ", what) }
typealias P = AuriLibraryPolicy

let ids = (0..<10).map { _ in UUID() }
/// Item 0 is the oldest.
func items(_ sizes: [Int64], favorites: Set<Int> = []) -> [P.Item] {
    sizes.enumerated().map { .init(id: ids[$0.offset], bytes: $0.element, createdAt: Date(timeIntervalSince1970: Double($0.offset)), isFavorite: favorites.contains($0.offset)) }
}
func pruned(_ i: [P.Item], cap: Int64) -> [Int] { P.idsToPrune(i, capBytes: cap).map { ids.firstIndex(of: $0)! } }

check(pruned(items([10, 10, 10]), cap: 30).isEmpty, "exactly at the cap nothing is removed")
check(pruned(items([10, 10, 10, 10]), cap: 35) == [0], "over the cap: oldest first, down to 90 %")
check(pruned(items([10, 10, 10, 10]), cap: 30) == [0, 1], "stops as soon as 90 % is reached")
check(pruned(items([10, 10, 10, 10], favorites: [0, 1]), cap: 35) == [2], "favorites are skipped")
check(pruned(items([10, 10, 10], favorites: [0, 1, 2]), cap: 5).isEmpty, "a library of favorites is never touched")
check(pruned(items([10, 50]), cap: 20) == [0], "the newest photo survives even when it alone is over the cap")
check(pruned(items([10, 10, 10]), cap: 0).isEmpty, "0 means unlimited")
check(pruned(Array(items([10, 10, 10, 10]).reversed()), cap: 35) == [0], "input order does not matter")
check(P.idsToPrune([], capBytes: 5).isEmpty, "empty library")
check(P.capBytes(gigabytes: 3) == 3_000_000_000 && P.capBytes(gigabytes: 0) == 0 && P.capBytes(gigabytes: -1) == 0, "cap in bytes")

// Focus point after a crop change: same subject, different frame
func near(_ a: (x: Double, y: Double)?, _ x: Double, _ y: Double) -> Bool { a.map { abs($0.x - x) < 1e-6 && abs($0.y - y) < 1e-6 } ?? false }
check(near(P.remapFocus(x: 0.5, y: 0.5, width: 4000, height: 3000, from: 4.0 / 3, to: 65.0 / 24), 0.5, 0.5), "the centre stays the centre")
let wide = P.remapFocus(x: 0.2, y: 0.4, width: 4000, height: 3000, from: 4.0 / 3, to: 16.0 / 9) // keeps 3000 -> 2250 rows
check(near(wide, 0.2, (0.4 * 3000 - 375) / 2250), "landscape: 16:9 trims rows")
let tall = P.remapFocus(x: 0.4, y: 0.2, width: 3000, height: 4000, from: 4.0 / 3, to: 1)
check(near(tall, 0.4, (0.2 * 4000 - 500) / 3000), "portrait: square trims rows")
check(near(P.remapFocus(x: wide!.x, y: wide!.y, width: 4000, height: 3000, from: 16.0 / 9, to: 4.0 / 3), 0.2, 0.4), "there and back")
check(P.remapFocus(x: 0.5, y: 0.05, width: 4000, height: 3000, from: 4.0 / 3, to: 65.0 / 24) == nil, "a point that was cropped away is dropped")
check(P.closestRatio(width: 4000, height: 2250, among: [65.0 / 24, 4.0 / 3, 1.5, 16.0 / 9, 1]) == 3 && P.closestRatio(width: 3000, height: 4000, among: [65.0 / 24, 4.0 / 3, 1.5, 16.0 / 9, 1]) == 1, "imports get the crop that trims least")

print(failures == 0 ? "PASS" : "\(failures) FAILED")
exit(failures == 0 ? 0 : 1)
