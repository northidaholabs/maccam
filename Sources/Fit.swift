import Accelerate
import Foundation
import simd

/// Lines a walk-around scan up with a tripod scan of the same place.
///
/// The iPad measures true distances and knows which way is down, so only four numbers are free: a turn
/// about the vertical and a shift. Both clouds are in meters with z up. (The same method as the site
/// viewer's prep/handheld_fit.py.)
enum Fit {
    struct Found {
        /// Takes a walk point into the tripod scan's frame.
        var matrix: simd_float4x4
        var turn: Int
        var runnerUp: Int
        /// The runner-up's score as a share of the best. Near 1 means the place looks the same turned that way
        /// (a bare rectangular room does, half way round), so the fit can't be trusted.
        var runnerUpScore: Float
        /// How many 5 cm plan cells of the walk hold something tall: how much wall there was to go on.
        var walls: Int
        /// The next best turns, each well away from the winner and from each other, in case the winner is a look-alike.
        var rivals: [simd_float4x4] = []
    }

    static func turnAboutUp(_ degrees: Float) -> simd_float4x4 {
        let t = degrees * .pi / 180
        return simd_float4x4(SIMD4(cos(t), sin(t), 0, 0), SIMD4(-sin(t), cos(t), 0, 0), SIMD4(0, 0, 1, 0), SIMD4(0, 0, 0, 1))
    }

    static func move(_ m: simd_float4x4, _ p: SIMD3<Float>) -> SIMD3<Float> { simd_make_float3(m * SIMD4(p, 1)) }

    /// Whether a point is a sensible place: a number, and within 10 km of the origin.
    static func sane(_ p: SIMD3<Float>) -> Bool { abs(p.x) < 1e4 && abs(p.y) < 1e4 && abs(p.z) < 1e4 }

    /// One real point per cube. Points that aren't sensible places are dropped.
    static func thin(_ points: [SIMD3<Float>], _ size: Float) -> [SIMD3<Float>] {
        var seen = Set<SIMD3<Int32>>()
        return points.filter { sane($0) && seen.insert(SIMD3<Int32>(($0 / size).rounded(.down))).inserted }
    }

    /// How far to raise the walk so its height profile (floor, ceiling) sits on the tripod scan's.
    static func lift(ref: [SIMD3<Float>], walk: [SIMD3<Float>], cell: Float = 0.02) -> Float {
        // The middle 99.8% of each, so one stray point far above or below doesn't stretch the search.
        func span(_ points: [SIMD3<Float>]) -> ClosedRange<Float>? {
            let z = points.map(\.z).filter { abs($0) < 1e4 }.sorted()
            return z.isEmpty ? nil : z[z.count / 1000]...z[z.count - 1 - z.count / 1000]
        }
        guard let one = span(ref), let other = span(walk) else { return 0 }
        let lowest = min(one.lowerBound, other.lowerBound), highest = max(one.upperBound, other.upperBound)
        let n = min(Int((highest - lowest) / cell) + 2, 20_000)
        func profile(_ points: [SIMD3<Float>]) -> [Float] {
            var counts = [Float](repeating: 0, count: n)
            for p in points where p.z >= lowest && p.z <= highest { counts[min(n - 1, Int((p.z - lowest) / cell))] += 1 }
            return counts.map { $0.squareRoot() }
        }
        let a = profile(ref), b = profile(walk)
        var best = (score: -Float.infinity, lag: 0)
        for lag in -(n - 1)...(n - 1) {
            var score: Float = 0
            for i in max(0, -lag)..<min(n, n - lag) { score += a[i + lag] * b[i] }
            if score > best.score { best = (score, lag) }
        }
        return Float(best.lag) * cell
    }

    /// How much stands above each plan cell. Walls fill their cells from floor to ceiling and so count for
    /// most, up to a cap; a floor, a table top or loose clutter counts for little. `points` are already thinned.
    private static func plan(_ points: [SIMD3<Float>], origin: SIMD2<Float>, cell: Float, n: Int, into grid: inout [Float]) {
        for i in grid.indices { grid[i] = 0 }
        for p in points {
            let x = Int(((p.x - origin.x) / cell).rounded(.down)), y = Int(((p.y - origin.y) / cell).rounded(.down))
            if x >= 0, y >= 0, x < n, y < n { grid[x * n + y] += 1 }
        }
        // Capped, so a wall counts the same whether the scanner stood near it (many points) or far (few).
        // The figures are for 5 cm cells; a bigger cell holds more points for the same wall.
        let per = cell / 0.05
        for i in grid.indices { grid[i] = min(max(grid[i] / per - 6, 0), 18) }
    }

    /// Tries every whole degree: slides the walk's plan over the tripod scan's and keeps the best overlap.
    /// Both clouds should be thinned to about 3 cm, and the walk already lifted.
    static func search(ref: [SIMD3<Float>], walk: [SIMD3<Float>]) -> Found? {
        let ref = ref.filter(sane), walk = walk.filter(sane)
        guard ref.count > 100, walk.count > 100 else { return nil }
        let middle = walk.reduce(SIMD3<Float>(), +) / Float(walk.count)
        let reach = walk.map { simd_distance(SIMD2($0.x, $0.y), SIMD2(middle.x, middle.y)) }.max()!
        var least = SIMD2(ref[0].x, ref[0].y), most = least
        for p in ref { least = simd_min(least, SIMD2(p.x, p.y)); most = simd_max(most, SIMD2(p.x, p.y)) }
        least -= SIMD2(repeating: reach); most += SIMD2(repeating: reach)
        let extent = max(most.x - least.x, most.y - least.y)
        let cell = max(0.05, extent / 1024)
        let log2n = Int(ceil(log2(extent / cell))), n = 1 << log2n
        guard let setup = vDSP_create_fftsetup(vDSP_Length(log2n), FFTRadix(kFFTRadix2)) else { return nil }
        defer { vDSP_destroy_fftsetup(setup) }

        func transform(_ re: inout [Float], _ im: inout [Float], _ direction: Int) {
            var outRe = [Float](repeating: 0, count: n * n), outIm = outRe
            re.withUnsafeMutableBufferPointer { r in im.withUnsafeMutableBufferPointer { i in
                outRe.withUnsafeMutableBufferPointer { or in outIm.withUnsafeMutableBufferPointer { oi in
                    var input = DSPSplitComplex(realp: r.baseAddress!, imagp: i.baseAddress!)
                    var output = DSPSplitComplex(realp: or.baseAddress!, imagp: oi.baseAddress!)
                    vDSP_fft2d_zop(setup, &input, 1, 0, &output, 1, 0, vDSP_Length(log2n), vDSP_Length(log2n), FFTDirection(Int32(direction)))
                } }
            } }
            re = outRe; im = outIm
        }

        var refRe = [Float](repeating: 0, count: n * n), refIm = refRe
        plan(ref, origin: least, cell: cell, n: n, into: &refRe)
        // Spread the tripod scan's plan over neighboring cells, so a wall that falls across a cell edge
        // after turning still scores as a match.
        var spread = refRe
        for x in 1..<n - 1 { for y in 1..<n - 1 {
            var sum: Float = 0
            for dx in -1...1 { for dy in -1...1 { sum += refRe[(x + dx) * n + y + dy] } }
            spread[x * n + y] = sum
        } }
        refRe = spread
        transform(&refRe, &refIm, FFT_FORWARD)

        let corner = SIMD2<Float>(repeating: -Float(n) * cell / 2)
        var scores = [Float](repeating: 0, count: 360), shifts = [SIMD2<Float>](repeating: .zero, count: 360)
        var re = [Float](repeating: 0, count: n * n), im = re
        var walls = 0
        for degrees in 0..<360 {
            let turn = turnAboutUp(Float(degrees))
            plan(walk.map { move(turn, $0 - middle) }, origin: corner, cell: cell, n: n, into: &re)
            if degrees == 0 { walls = Int(Float(re.filter { $0 > 0 }.count) * (cell / 0.05)) }
            for i in im.indices { im[i] = 0 }
            transform(&re, &im, FFT_FORWARD)
            for i in re.indices {  // tripod scan times the walk's mirror image: their overlap at every shift at once
                let a = refRe[i], b = refIm[i], c = re[i], d = im[i]
                re[i] = a * c + b * d
                im[i] = b * c - a * d
            }
            transform(&re, &im, FFT_INVERSE)
            var peak: Float = 0, at: vDSP_Length = 0
            vDSP_maxvi(re, 1, &peak, &at, vDSP_Length(n * n))
            scores[degrees] = peak
            var shift = SIMD2(Float(Int(at) / n), Float(Int(at) % n)) * cell + least - corner
            if shift.x > most.x { shift.x -= Float(n) * cell }
            if shift.y > most.y { shift.y -= Float(n) * cell }
            shifts[degrees] = shift
        }
        let best = scores.indices.max { scores[$0] < scores[$1] }!
        guard scores[best] > 0 else { return nil }
        // The runner-up is the best turn at least 20 degrees from the winner.
        let second = scores.indices.filter { min(abs($0 - best), 360 - abs($0 - best)) >= 20 }.max { scores[$0] < scores[$1] }!
        func fit(_ turn: Int) -> simd_float4x4 {
            var matrix = turnAboutUp(Float(turn))
            let placed = SIMD2(shifts[turn].x, shifts[turn].y) - simd_make_float2(move(matrix, SIMD3(middle.x, middle.y, 0)))
            matrix.columns.3 = SIMD4(placed.x, placed.y, 0, 1)
            return matrix
        }
        var taken = [best], rivals: [simd_float4x4] = []
        while rivals.count < 3 {
            let free = scores.indices.filter { turn in taken.allSatisfy { min(abs(turn - $0), 360 - abs(turn - $0)) >= 20 } }
            guard let next = free.max(by: { scores[$0] < scores[$1] }), scores[next] > scores[best] * 0.5 else { break }
            taken.append(next)
            rivals.append(fit(next))
        }
        return Found(matrix: fit(best), turn: best, runnerUp: second, runnerUpScore: scores[second] / scores[best], walls: walls, rivals: rivals)
    }

    /// The tripod scan's points, kept so the nearest one to any place can be found quickly.
    struct Index {
        private let size: Float
        private var cells: [SIMD3<Int32>: [SIMD3<Float>]] = [:]

        /// `size` is the farthest `nearest` can be asked to look.
        init(_ points: [SIMD3<Float>], size: Float = 0.06) {
            self.size = size
            for p in points where Fit.sane(p) { cells[SIMD3<Int32>((p / size).rounded(.down)), default: []].append(p) }
        }

        /// The nearest point within `cap` (which should be no more than the index's `size`).
        func nearest(_ p: SIMD3<Float>, within cap: Float) -> SIMD3<Float>? {
            guard Fit.sane(p) else { return nil }
            let home = SIMD3<Int32>((p / size).rounded(.down))
            var best: SIMD3<Float>?, least = cap * cap
            for dz: Int32 in -1...1 { for dy: Int32 in -1...1 { for dx: Int32 in -1...1 {
                for q in cells[home &+ SIMD3(dx, dy, dz)] ?? [] {
                    let d = simd_distance_squared(p, q)
                    if d < least { least = d; best = q }
                }
            } } }
            return best
        }
    }

    struct Refined {
        var matrix: simd_float4x4
        /// How many walk points found a tripod point close by, out of how many were tried.
        var matched: Int
        var tried: Int
    }

    /// Nudges a fit that is already close onto the nearest points, looking `caps` far in each round
    /// (no farther than the index can look). It may turn about the vertical and shift, never tilt or scale.
    static func refine(_ index: Index, walk: [SIMD3<Float>], from start: simd_float4x4,
                       caps: [Float] = [0.06, 0.06, 0.06, 0.04, 0.04, 0.04, 0.04, 0.04]) -> Refined {
        var matrix = start, matched = 0
        for cap in caps {
            var a: [SIMD3<Float>] = [], b: [SIMD3<Float>] = []
            for p in walk {
                let q = move(matrix, p)
                if let near = index.nearest(q, within: cap) { a.append(q); b.append(near) }
            }
            matched = a.count
            guard matched >= 100 else { break }
            let ca = a.reduce(SIMD3<Float>(), +) / Float(matched), cb = b.reduce(SIMD3<Float>(), +) / Float(matched)
            var cross: Float = 0, dot: Float = 0
            for i in 0..<matched {
                let u = a[i] - ca, v = b[i] - cb
                cross += u.x * v.y - u.y * v.x
                dot += u.x * v.x + u.y * v.y
            }
            var step = turnAboutUp(atan2(cross, dot) * 180 / .pi)
            let shift = cb - move(step, ca)
            step.columns.3 = SIMD4(shift, 1)
            matrix = step * matrix
        }
        return Refined(matrix: matrix, matched: matched, tried: walk.count)
    }
}
