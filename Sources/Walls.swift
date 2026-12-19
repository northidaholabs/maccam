import Foundation
import simd

/// The walls of a room, worked out from one tripod scan.
///
/// A wall is a flat upright surface that reaches the ceiling. Furniture hides the foot of it, but the same
/// wall is usually in plain view higher up, so where it runs is known even where it wasn't seen. Shadows that
/// lie on a wall or just behind one are not worth sending anyone to look at: they are probably wall.
///
/// This is a guess from the shape of things and is kept apart from what was measured. Each stretch of a
/// wall is judged on its own: a doorway is cut out, and nothing is joined up across one.
struct Walls {
    struct Wall {
        /// Level, pointing away from the scanner. `normal . p == offset` on the wall.
        let normal: SIMD2<Float>, offset: Float
        /// Along the wall; `along . p` of the first column is `start`.
        let along: SIMD2<Float>, start: Float
        /// Which 5 cm columns of it are wall.
        let column: [Bool]
        /// Columns the scanner saw through into another room: it saw a ceiling or floor on the far side.
        let indoors: [Bool]
        var length: Float { Float(column.filter { $0 }.count) * Walls.cell }
    }

    static let cell: Float = 0.05
    let walls: [Wall]
    let floor: Float, ceiling: Float

    /// True for a place on a wall or in the 20 cm behind it: inside the wall, where no one can look.
    func covers(_ p: SIMD3<Float>) -> Bool {
        guard p.z > floor - 0.1, p.z < ceiling + 0.1 else { return false }
        let flat = SIMD2(p.x, p.y)
        for wall in walls {
            let off = simd_dot(wall.normal, flat) - wall.offset
            guard off > -0.075, off < 0.2 else { continue }
            let i = Int(((simd_dot(wall.along, flat) - wall.start) / Walls.cell).rounded(.down))
            if i >= 0, i < wall.column.count, wall.column[i] { return true }
        }
        return false
    }

    /// True for a place the scanner could only have seen out to through a window: its line of sight from the
    /// scanner crosses a wall well inside one of its stretches (30 cm or more of wall either side). Nobody
    /// walking the room can fill a shadow out there. A place seen round the end of a wall, or through a
    /// doorway, crosses at the end of a stretch or not at all, and is left alone. So is one seen through a
    /// hatch into another room: what tells a room from outdoors is a ceiling or floor seen on the far side.
    func beyond(_ p: SIMD3<Float>) -> Bool {
        let flat = SIMD2(p.x, p.y)
        for wall in walls {
            let out = simd_dot(wall.normal, flat)
            guard out - wall.offset >= 0.2 else { continue }
            let crossing = flat * (wall.offset / out)
            let i = Int(((simd_dot(wall.along, crossing) - wall.start) / Walls.cell).rounded(.down))
            guard i - 6 >= 0, i + 6 < wall.column.count else { continue }
            if (i - 6...i + 6).allSatisfy({ wall.column[$0] && !wall.indoors[$0] }) { return true }
        }
        return false
    }

    private static let around = 720, upDown = 360

    private static func direction(_ p: SIMD3<Float>, _ far: Float) -> Int {
        let a = Int((atan2(p.y, p.x) + .pi) / (2 * .pi) * Float(around)) % around
        let u = min(upDown - 1, max(0, Int((asin(max(-1, min(1, p.z / far))) + .pi / 2) / .pi * Float(upDown))))
        return u * around + a
    }

    /// `points` are every point of the scan and `thin` one per 2 cm cube, both in the scanner's frame with
    /// the scanner at the origin. Only what lies within `reach` is looked at.
    init(points: [SIMD3<Float>], thin: [SIMD3<Float>], reach: Float) {
        var found: [Wall] = [], floor: Float = 0, ceiling: Float = 0
        Walls.find(points, thin, reach, &found, &floor, &ceiling)
        walls = found; self.floor = floor; self.ceiling = ceiling
    }

    private static func find(_ points: [SIMD3<Float>], _ all: [SIMD3<Float>], _ reach: Float,
                             _ found: inout [Wall], _ floor: inout Float, _ ceiling: inout Float) {
        let thin = all.filter { Fit.sane($0) && simd_length($0) < reach }
        guard thin.count > 5000 else { return }

        // Floor and ceiling: the fullest 2 cm slices of height, low down and high up.
        let heights = thin.map(\.z).sorted()
        let lowest = heights[heights.count / 200], highest = heights[heights.count - 1 - heights.count / 200]
        let slices = Int((highest - lowest) / 0.02) + 6
        var full = [Int](repeating: 0, count: slices)
        for z in heights { let i = Int((z - lowest) / 0.02) + 2; if i >= 0, i < slices { full[i] += 1 } }
        let part = slices * 2 / 5
        guard part > 0, let f = (0..<part).max(by: { full[$0] < full[$1] }), let c = (slices - part..<slices).max(by: { full[$0] < full[$1] }) else { return }
        floor = lowest + (Float(f) - 1.5) * 0.02; ceiling = lowest + (Float(c) - 1.5) * 0.02
        let height = ceiling - floor
        // Not a room (outdoors, a stairwell, a hall): say nothing.
        guard height > 1.8, height < 6, full[c] > thin.count / 200 else { return }
        let rows = Int((height / Walls.cell).rounded(.up))

        // How near the scanner's nearest return is in each direction, in half-degree steps, from every point
        // of the scan (a scanner's points are evenly spread by direction, so no direction it got something
        // back from is left empty). Not smoothed: that hides a doorway seen at a shallow angle.
        var near = [Float](repeating: .infinity, count: Walls.around * Walls.upDown)
        for p in points {
            let far = simd_length(p)
            guard far.isFinite, far > 0.05, far < 1000 else { continue }
            let way = Walls.direction(p, far)
            near[way] = min(near[way], far)
        }

        // Seen from above: how much of the room's height each 2.5 cm square has something in.
        let fine: Float = 0.025
        var stack: [SIMD2<Int32>: (UInt64, UInt64)] = [:]
        for p in thin where p.z > floor + 0.05 && p.z < ceiling - 0.05 {
            let key = SIMD2<Int32>(Int32((p.x / fine).rounded(.down)), Int32((p.y / fine).rounded(.down)))
            let row = min(127, Int((p.z - floor) / Walls.cell))
            var bits = stack[key] ?? (0, 0)
            if row < 64 { bits.0 |= 1 << UInt64(row) } else { bits.1 |= 1 << UInt64(row - 64) }
            stack[key] = bits
        }
        var squares: [(at: SIMD2<Float>, weight: Float)] = stack.compactMap { key, bits in
            let tall = bits.0.nonzeroBitCount + bits.1.nonzeroBitCount
            return tall >= 6 ? ((SIMD2(Float(key.x), Float(key.y)) + 0.5) * fine, Float(tall)) : nil
        }
        guard !squares.isEmpty else { return }
        let farthest = squares.map { simd_length($0.at) }.max()! + 0.1

        // Straight lines through those squares, strongest first (a Hough search: every line a square could lie on gets its vote).
        let turns = 360, steps = Int(2 * farthest / fine) + 1
        let ways = (0..<turns).map { i -> SIMD2<Float> in let t = Float(i) / Float(turns) * .pi; return SIMD2(cos(t), sin(t)) }
        let enough = Float(rows) * 0.4 * (1 / fine)  // a metre of wall seen over two fifths of its height
        for _ in 0..<12 {
            var votes = [Float](repeating: 0, count: turns * steps)
            for s in squares { for i in 0..<turns {
                let r = Int((simd_dot(ways[i], s.at) + farthest) / fine)
                if r >= 0, r < steps { votes[i * steps + r] += s.weight }
            } }
            guard let best = votes.indices.max(by: { votes[$0] < votes[$1] }), votes[best] >= enough else { break }
            var normal = ways[best / steps], offset = (Float(best % steps) + 0.5) * fine - farthest
            for _ in 0..<2 {  // settle the line on the squares near it
                let on = squares.filter { abs(simd_dot(normal, $0.at) - offset) < 0.03 }
                let total = on.reduce(Float(0)) { $0 + $1.weight }
                guard total > 0 else { break }
                let middle = on.reduce(SIMD2<Float>.zero) { $0 + $1.at * $1.weight } / total
                var xx: Float = 0, xy: Float = 0, yy: Float = 0
                for s in on { let d = s.at - middle; xx += d.x * d.x * s.weight; xy += d.x * d.y * s.weight; yy += d.y * d.y * s.weight }
                let run = 0.5 * atan2(2 * xy, xx - yy)  // the way the squares run
                normal = SIMD2(-sin(run), cos(run)); offset = simd_dot(normal, middle)
            }
            if offset < 0 { normal = -normal; offset = -offset }
            let mine = squares.filter { abs(simd_dot(normal, $0.at) - offset) < 0.03 }
            squares.removeAll { abs(simd_dot(normal, $0.at) - offset) < 0.03 }
            guard offset > 0.1, mine.count > 10 else { continue }  // the scanner cannot be standing in a wall

            let along = SIMD2(-normal.y, normal.x)
            let reach = mine.map { simd_dot(along, $0.at) }
            let start = (reach.min()! / Walls.cell).rounded(.down) * Walls.cell
            let columns = Int((reach.max()! - start) / Walls.cell) + 1
            var seen = [Bool](repeating: false, count: columns * rows)
            for p in thin where p.z > floor + 0.05 && p.z < ceiling - 0.05 {  // not the floor or ceiling themselves, which every line crosses
                let flat = SIMD2(p.x, p.y)
                guard abs(simd_dot(normal, flat) - offset) < 0.03 else { continue }
                let i = Int((simd_dot(along, flat) - start) / Walls.cell), row = Int((p.z - floor) / Walls.cell)
                if i >= 0, i < columns, row >= 0, row < rows { seen[i * rows + row] = true }
            }
            // A column of wall was seen within 25 cm of the ceiling and over half a metre of height or more.
            // A column the scanner mostly saw through, to something beyond, is an opening.
            var wall = [Bool](repeating: false, count: columns), opening = wall, indoors = wall
            for i in 0..<columns {
                var top = -1, bottom = rows, through = 0, sill = rows
                var above: [Float] = [], below: [Float] = []  // how far beyond the wall it saw something at ceiling height, and at floor height
                for row in 0..<rows {
                    if seen[i * rows + row] { top = row; bottom = min(bottom, row); continue }
                    let flat = normal * offset + along * (start + (Float(i) + 0.5) * Walls.cell)
                    let at = SIMD3(flat.x, flat.y, floor + (Float(row) + 0.5) * Walls.cell), far = simd_length(at)
                    let way = Walls.direction(at, far), back = near[way]
                    if back.isFinite, back > far + 0.15 {
                        through += 1; sill = min(sill, row)
                        let height = at.z * (back / far)
                        if back - far < 6, abs(height - ceiling) < 0.3 { above.append(back - far) }
                        if back - far < 6, abs(height - floor) < 0.15 { below.append(back - far) }
                    }
                    // Nothing back at all (the blind spot under the scanner, glass, too close to range) says nothing either way.
                }
                // A ceiling or a floor on the far side runs away from the wall, so it is seen at a spread of
                // distances; the face of a building across the yard is all at one.
                func level(_ far: [Float]) -> Bool { far.count >= 3 && far.max()! - far.min()! >= 0.3 }
                indoors[i] = level(above) || level(below)
                // Seen through only from 60 cm up, with no room beyond: a window, which is wall with glass in it.
                // A doorway is seen through from the floor, and a hatch or a counter has a room on the far side.
                opening[i] = Float(through) > 0.4 * Float(rows) && (Float(sill) * Walls.cell < 0.6 || indoors[i])
                wall[i] = !opening[i] && top >= rows - 5 && Float(top - bottom) * Walls.cell >= 0.5
            }
            // Wall either side of a stretch hidden right up to the ceiling joins up across it, up to 1.5 m. Nothing joins across an opening.
            var column = wall, last: Int?
            for i in 0..<columns {
                if opening[i] { last = nil } else if wall[i] {
                    if let last, i - last > 1, i - last <= 30 { for j in last..<i { column[j] = true } }
                    last = i
                }
            }
            // Stretches under a metre are dropped: a door standing open, the end of a cupboard.
            var i = 0
            while i < columns {
                guard column[i] else { i += 1; continue }
                var end = i
                while end < columns, column[end] { end += 1 }
                if Float(end - i) * Walls.cell < 1 { for j in i..<end { column[j] = false } }
                i = end
            }
            if column.contains(true) { found.append(Wall(normal: normal, offset: offset, along: along, start: start, column: column, indoors: indoors)) }
        }
    }
}
