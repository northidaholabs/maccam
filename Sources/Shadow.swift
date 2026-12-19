import Foundation
import simd

/// What a tripod scan could and could not see, as a grid of small cubes.
///
/// Every point of the scan is a line of sight from the scanner: the cubes it passes through are known to be
/// empty, and the one it ends in holds a surface. Everything else is unknown. A shadow is the unknown just
/// behind what was seen: the far side of a desk, the floor under a table, round a door. Those are the cubes
/// worth pointing a handheld scanner at, and `see` clears them as it does.
struct ShadowGrid {
    /// What is known of a cube. `empty` and `surface` come from the tripod scan and never change;
    /// `cleared` is a cube the handheld scanner has since seen through.
    static let unknown: UInt8 = 0, empty: UInt8 = 1, surface: UInt8 = 2, cleared: UInt8 = 3
    static let none: UInt8 = 0, open: UInt8 = 1, filled: UInt8 = 2
    /// A shadow that is probably wall (see `Walls`), and one of those the handheld scanner has since seen.
    /// Neither counts toward `total` or `filled`: nobody is sent to look at them.
    static let wall: UInt8 = 3, wallSeen: UInt8 = 4
    /// A shadow outside the room, seen out to through a window. Not counted, not drawn, and never filled.
    static let outside: UInt8 = 5
    /// The grid is kept to about this many cubes, by gridding less far from the scanner if it must.
    static let most = 24_000_000

    let cell: Float
    let low: SIMD3<Float>
    let nx: Int, ny: Int, nz: Int
    /// How far from the scanner the grid reaches.
    let reach: Float
    private(set) var state: [UInt8]
    /// For each cube: not a shadow, a shadow still open, or a shadow since filled.
    private(set) var shadow: [UInt8]
    private(set) var total = 0
    private(set) var filled = 0
    private(set) var walls = 0
    private(set) var wallsSeen = 0
    private(set) var outside = 0

    /// `points` are in the scan's own frame (meters), seen from `station`. Only what lies within `reach`
    /// of the station is gridded, so an outdoor scan doesn't ask for a grid the size of a field.
    init(points all: [SIMD3<Float>], station: SIMD3<Float> = .zero, cell: Float = 0.05, reach wanted: Float = 12) {
        self.cell = cell
        let points = all.filter { ($0 - station).x.isFinite && ($0 - station).y.isFinite && ($0 - station).z.isFinite && simd_distance($0, station) < 1000 }
        // A line of sight longer than the reach still shows that its first stretch is empty.
        func clipped(_ p: SIMD3<Float>, _ reach: Float) -> SIMD3<Float> {
            let far = simd_distance(p, station)
            return far <= reach ? p : station + (p - station) * (reach / far)
        }
        var reach = wanted, least = station, most = station
        while true {
            least = station; most = station
            for p in points { let q = clipped(p, reach); least = simd_min(least, q); most = simd_max(most, q) }
            let size = (most - least) / cell + 5
            if Double(size.x) * Double(size.y) * Double(size.z) <= Double(Self.most) || reach < 1 { break }
            reach *= 0.8
        }
        self.reach = reach
        low = least - SIMD3(repeating: cell * 2)
        let size = (most - least) / cell
        nx = Int(size.x) + 5; ny = Int(size.y) + 5; nz = Int(size.z) + 5
        state = [UInt8](repeating: Self.unknown, count: nx * ny * nz)
        shadow = [UInt8](repeating: Self.none, count: nx * ny * nz)

        // How far the scanner saw in each direction, in half-degree steps, for telling real shadows from gaps.
        var seenTo = [Float](repeating: 0, count: Self.around * Self.upDown)
        for hit in points {
            let far = simd_distance(station, hit)
            guard far > 0 else { continue }
            let way = Self.direction((hit - station) / far)
            seenTo[way] = max(seenTo[way], far)
            let length = min(far, reach) - cell
            guard length > 0 else { continue }
            let step = (hit - station) / far * (cell / 2)
            var p = station, last = -1
            for _ in 0...Int(length / (cell / 2)) {
                if let i = index(p), i != last { state[i] = Self.empty; last = i }
                p += step
            }
        }
        // Surfaces last, so a line of sight that grazes past one doesn't wipe it out.
        for p in points where simd_distance(p, station) <= reach { if let i = index(p) { state[i] = Self.surface } }
        markShadows(station, seenTo)
    }

    private static let around = 720, upDown = 360

    private static func direction(_ unit: SIMD3<Float>) -> Int {
        let a = Int((atan2(unit.y, unit.x) + .pi) / (2 * .pi) * Float(around)) % around
        let u = min(upDown - 1, max(0, Int((asin(max(-1, min(1, unit.z))) + .pi / 2) / .pi * Float(upDown))))
        return u * around + a
    }

    func index(_ p: SIMD3<Float>) -> Int? {
        let c = (p - low) / cell
        // Written so that anything not a sensible number (infinite, or not a number at all) fails the test.
        guard c.x >= 0, c.y >= 0, c.z >= 0, c.x < Float(nx), c.y < Float(ny), c.z < Float(nz) else { return nil }
        return (Int(c.z) * ny + Int(c.y)) * nx + Int(c.x)
    }

    func center(_ i: Int) -> SIMD3<Float> {
        low + (SIMD3(Float(i % nx), Float(i / nx % ny), Float(i / (nx * ny))) + 0.5) * cell
    }

    /// A shadow is an unknown cube beside a known-empty one, well behind whatever the scanner saw in that
    /// direction (or where it got nothing back at all, as through glass).
    ///
    /// "Well behind" matters. Lines of sight are a little apart, and where they skim along a floor or wall
    /// some slip between the surface's cubes; without the test, the inside of every wall would count as a
    /// shadow nobody can fill. Lone cubes are left out too.
    private mutating func markShadows(_ station: SIMD3<Float>, _ seenTo: [Float]) {
        let near = [1, -1, nx, -nx, nx * ny, -nx * ny]
        var edge = [Bool](repeating: false, count: state.count)
        for z in 1..<nz - 1 { for y in 1..<ny - 1 { for x in 1..<nx - 1 {
            let i = (z * ny + y) * nx + x
            guard state[i] == Self.unknown, near.contains(where: { state[i + $0] == Self.empty }) else { continue }
            let to = center(i) - station, far = simd_length(to)
            guard far > 0 else { continue }
            let way = Self.direction(to / far), a = way % Self.around, u = way / Self.around
            // Its own direction if the scanner got anything back that way; if not (a sparser scan), the ones around it.
            var farthest = seenTo[way]
            if farthest == 0 {
                for du in -1...1 where u + du >= 0 && u + du < Self.upDown { for da in -1...1 {
                    farthest = max(farthest, seenTo[(u + du) * Self.around + (a + da + Self.around) % Self.around])
                } }
            }
            if farthest == 0 || far > farthest + cell * 2.5 { edge[i] = true }
        } } }
        for z in 1..<nz - 1 { for y in 1..<ny - 1 { for x in 1..<nx - 1 {
            let i = (z * ny + y) * nx + x
            guard edge[i] else { continue }
            var friends = 0
            for dz in -1...1 { for dy in -1...1 { for dx in -1...1 where edge[i + (dz * ny + dy) * nx + dx] { friends += 1 } } }
            if friends >= 5 { shadow[i] = Self.open; total += 1 }  // itself and four around it
        } } }
    }

    /// A handheld scanner at `eye` saw something at `hit` (both in the scan's frame). Unknown cubes on the
    /// way become cleared and the one at the end becomes a surface; any that were shadows count as filled.
    /// What the tripod scan itself knew is never changed.
    mutating func see(from eye: SIMD3<Float>, to hit: SIMD3<Float>) {
        let far = simd_distance(eye, hit)
        guard far.isFinite, far < 20, let end = index(hit) else { return }
        let length = far - cell
        if length > 0 {
            let step = (hit - eye) / far * (cell / 2)
            var p = eye, last = -1
            for _ in 0...Int(length / (cell / 2)) {
                if let i = index(p), i != last, i != end {
                    last = i
                    if state[i] == Self.unknown { state[i] = Self.cleared; fill(i) }
                }
                p += step
            }
        }
        // A surface found where an earlier glance had only passed through wins.
        if state[end] == Self.unknown || state[end] == Self.cleared { state[end] = Self.surface; fill(end) }
    }

    private mutating func fill(_ i: Int) {
        if shadow[i] == Self.open { shadow[i] = Self.filled; filled += 1 }
        if shadow[i] == Self.wall { shadow[i] = Self.wallSeen; wallsSeen += 1 }
    }

    /// Sets aside the open shadows that `what` gives a reason for (`wall` or `outside`). For before any filling.
    mutating func setAside(_ what: (SIMD3<Float>) -> UInt8?) {
        for i in shadow.indices where shadow[i] == Self.open {
            guard let why = what(center(i)), why == Self.wall || why == Self.outside else { continue }
            shadow[i] = why; total -= 1
            if why == Self.wall { walls += 1 } else { outside += 1 }
        }
    }

    /// The share of the shadows filled so far, 0...1.
    var share: Float { total == 0 ? 1 : Float(filled) / Float(total) }

    /// Where the open shadows are, one place per `group` cubes each way (so a screen isn't sent every cube).
    func openPlaces(group: Int = 2) -> [SIMD3<Float>] {
        var seen = Set<Int>(), places: [SIMD3<Float>] = []
        let gx = nx / group + 1, gy = ny / group + 1
        for i in shadow.indices where shadow[i] == Self.open {
            let x = i % nx / group, y = i / nx % ny / group, z = i / (nx * ny) / group
            if seen.insert((z * gy + y) * gx + x).inserted {
                places.append(low + (SIMD3(Float(x), Float(y), Float(z)) + 0.5) * cell * Float(group))
            }
        }
        return places
    }
}
