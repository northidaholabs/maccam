import CoreGraphics
import Foundation
import simd

/// A tripod scan to work from: the walk-around scan is lined up with it and fills in what it couldn't see.
/// The file is a point cloud in the scanner's own frame: meters, z up, the scanner at the origin
/// (what the x9-bridge exports for one station).
final class Base {
    let name: String
    /// One point per 3 cm cube, for lining up.
    let thin: [SIMD3<Float>]
    let index: Fit.Index
    /// The same surfaces more thinly, for looking farther (15 cm) when the fit may have slipped.
    let wide: Fit.Index
    /// What the scan saw and didn't, before any filling.
    let grid: ShadowGrid
    /// The room's walls, as far as they can be told from the scan. Shadows on them are set aside in `grid`.
    let walls: Walls
    /// Heights of the floor and ceiling, near enough: 1% and 97% of the way up through the points.
    let floor: Float, ceiling: Float

    convenience init(url: URL) throws {
        let points = try Ply.points(at: url)
        guard points.count > 1000 else { throw Ply.Unreadable(why: "it has too few points to work from") }
        self.init(name: url.deletingPathExtension().lastPathComponent, points: points)
    }

    init(name: String, points: [SIMD3<Float>]) {
        self.name = name
        thin = Fit.thin(points, 0.03)
        index = Fit.Index(thin)
        wide = Fit.Index(Fit.thin(thin, 0.06), size: 0.15)
        let fine = Fit.thin(points, 0.02)
        var grid = ShadowGrid(points: fine)
        let walls = Walls(points: points, thin: fine, reach: grid.reach)
        grid.setAside { walls.covers($0) ? ShadowGrid.wall : walls.beyond($0) ? ShadowGrid.outside : nil }
        self.grid = grid
        self.walls = walls
        let heights = thin.filter { simd_length($0) < grid.reach }.map(\.z).sorted()
        floor = heights.isEmpty ? 0 : heights[heights.count / 100]
        ceiling = heights.isEmpty ? 0 : heights[heights.count * 97 / 100]
    }
}

/// One walk against a base scan: finds where the iPad is in the base's frame, keeps that from drifting,
/// and clears the base's shadows as the iPad sees into them.
struct Filling {
    let base: Base
    private(set) var grid: ShadowGrid
    /// Takes a walk point (meters, z up) into the base's frame, once that has been found.
    private(set) var matrix: simd_float4x4?
    /// True when the fit was found and then stopped agreeing with the base. Nothing is filled until it is found again.
    private(set) var lost = false
    /// What the person should do, if anything.
    private(set) var hint: String? = Self.look
    /// The last check against the base: how many readings on walls it had to go on, and the share that agreed.
    private(set) var checked: Quality?
    /// How far the fit has moved since it was first found, in meters, measured where the iPad last was:
    /// how much the iPad's own tracking has wandered over the walk.
    private(set) var corrected: Float = 0
    private var first: simd_float4x4?

    static let look = "Look around the room, walls and corners too, so MacCam can find where the iPad is."
    static let stray = "Point the iPad at something the scanner saw, so it keeps its place."

    private var known = Set<SIMD3<Int32>>()
    private var sample: [SIMD3<Float>] = []  // before the fit is found: the walk so far, one point per 3 cm cube
    private var recent: [[SIMD3<Float>]] = []  // the last frames, thinned, for checking the fit and for finding it again
    private var waiting: [(eye: SIMD3<Float>, seen: [SIMD3<Float>], thin: [SIMD3<Float>])] = []  // frames not yet used to fill
    private var frames = 0, nextTry = 15, gap = 10
    private var unchecked = 0
    private var lostAt = 0
    private var jumped = false  // lost because the iPad's position leapt: the old fit means nothing now
    private var last: (eye: SIMD3<Float>, seconds: Double)?
    /// For studying a recorded walk: called at each check with the frame, wall readings, share agreeing, how far the fit moved, and what was decided.
    var onCheck: ((Int, Int, Float, Float, String) -> Void)?

    init(base: Base) { self.base = base; grid = base.grid }

    /// The iPad counts y as up; the base and everything saved count z.
    static func level(_ p: SIMD3<Float>) -> SIMD3<Float> { SIMD3(p.x, -p.z, p.y) }

    /// The share of the shadows filled, or nil if the base scan has none in reach.
    var progress: Float? { grid.total == 0 ? nil : grid.share }

    /// The share of wall readings that must sit on the tripod scan for the fit to count. A real room is cluttered,
    /// and much of what the iPad sees is near something the scanner saw without being on it, so this is not high.
    static let bar: Float = 0.5

    /// One kept frame: everything the iPad saw (in its own frame, y up) and where it saw it from.
    /// `seconds` is when the frame was taken, on any clock.
    mutating func add(_ seen: [SIMD3<Float>], from eye: SIMD3<Float>, at seconds: Double) {
        frames += 1
        let seen = seen.map(Self.level), eye = Self.level(eye)
        // Nobody carries an iPad at 3 m/s indoors. A leap like that is the iPad's tracking changing its mind about
        // where it is, and from then on its positions are in a different frame from the ones the fit was made for.
        if let last, matrix != nil {
            let gone = simd_distance(eye, last.eye)
            if gone > 0.2, gone > 3 * Float(max(seconds - last.seconds, 0.02)) {
                lost = true; jumped = true; lostAt = frames - 1
                hint = Self.look
                waiting.removeAll(); recent.removeAll()
                gap = 20; nextTry = frames + gap
            }
        }
        last = (eye, seconds)
        recent.append(Fit.thin(seen, 0.06))
        if recent.count > 40 { recent.removeFirst() }

        guard matrix != nil else {
            for p in seen where Fit.sane(p) && known.insert(SIMD3<Int32>((p / 0.03).rounded(.down))).inserted { sample.append(p) }
            if frames >= nextTry {
                // Each try takes most of a second, so they come less often the longer it goes without one working.
                find(sample)
                gap = min(gap * 3 / 2, 60)
                nextTry = frames + gap
            }
            return
        }
        // Frames wait for the next check before they fill anything, so a fit that has slipped fills nothing.
        // Every other reading is enough: at the depth camera's farthest they are 2 cm apart, and a cube is 5.
        if !jumped {
            waiting.append((eye, stride(from: 0, to: seen.count, by: 2).map { seen[$0] }, recent[recent.count - 1]))
            if waiting.count >= 6 { check() }
        }
        // Lost for a while, and the checks from the old fit aren't getting it back: the iPad's tracking may
        // have jumped, so look for it afresh using only what it has seen since.
        if lost, frames >= nextTry {
            let since = min(frames - lostAt, recent.count)
            if since >= 20 { find(recent.suffix(since).flatMap { $0 }) }
            gap = min(gap * 3 / 2, 60)
            nextTry = frames + gap
        }
    }

    /// How a stretch of the walk sits on the tripod scan under a fit.
    struct Quality {
        /// Readings that land near something the scanner saw on a wall (not floor or ceiling, which agree wherever you stand).
        var walls = 0
        /// The share of those that land right on it.
        var agree: Float = 0
        /// The share of all readings that put something solid where the scanner saw clear through empty space,
        /// with nothing it saw anywhere near. A few are normal (a chair moved, a door opened); many mean the fit is wrong.
        var clash: Float = 0

        func good(_ least: Float, clash most: Float = Filling.mostClash) -> Bool { walls >= 800 && agree >= least && clash <= most }
    }

    /// More than this share of readings in space the scanner saw empty, and the fit is not believed.
    /// On real walks a right fit gives well under 1%, with the odd check at 1 to 2%; wrong ones give 4% and up.
    static let mostClash: Float = 0.05
    /// A fit found afresh has nothing before it to lean on, so it has to be cleaner still.
    static let mostClashAfresh: Float = 0.02

    private func agreement(_ cloud: [SIMD3<Float>], _ matrix: simd_float4x4) -> Quality {
        var near = 0, on = 0, clash = 0, all = 0
        for p in cloud {
            let q = Fit.move(matrix, p)
            let close = base.wide.nearest(q, within: 0.15) != nil
            all += 1
            if !close, let cube = base.grid.index(q), base.grid.state[cube] == ShadowGrid.empty { clash += 1 }
            guard close, q.z > base.floor + 0.15, q.z < base.ceiling - 0.15 else { continue }
            near += 1
            if base.index.nearest(q, within: 0.05) != nil { on += 1 }
        }
        return Quality(walls: near, agree: near == 0 ? 0 : Float(on) / Float(near), clash: all == 0 ? 0 : Float(clash) / Float(all))
    }

    /// Tries to line a stretch of the walk up with the base.
    ///
    /// Seen from above, a room often looks much the same turned a quarter or half way round, so the best few
    /// turns are each tried in full, in three dimensions, where furniture tells them apart. One counts only if
    /// there were walls to go on (a floor alone fits anywhere; 150 cells is 7.5 m of wall), its walls agree
    /// with the tripod scan, and it clearly beats the other turns, in three dimensions or from above.
    private mutating func find(_ whole: [SIMD3<Float>]) {
        var raised = matrix_identity_float4x4
        raised.columns.3.z = Fit.lift(ref: base.thin, walk: whole)
        guard let found = Fit.search(ref: base.thin, walk: whole.map({ Fit.move(raised, $0) })) else { return }
        guard found.walls >= 150 else { onCheck?(frames, found.walls, 0, 0, "find: too little wall"); return }
        let cloud = whole.count > 15_000 ? stride(from: 0, to: whole.count, by: whole.count / 15_000 + 1).map { whole[$0] } : whole
        var tried: [(matrix: simd_float4x4, quality: Quality, winner: Bool)] = []
        for (place, candidate) in ([found.matrix] + found.rivals).enumerated() {
            var fine = Fit.refine(base.wide, walk: cloud, from: candidate * raised, caps: [0.15, 0.15, 0.10])
            fine = Fit.refine(base.index, walk: cloud, from: fine.matrix)
            let quality = agreement(cloud, fine.matrix)
            tried.append((fine.matrix, quality, place == 0))
        }
        // Only turns whose walls agree and that put nothing solid in space the scanner saw empty are in the running.
        let sound = tried.filter { $0.quality.good(0.6, clash: Self.mostClashAfresh) }.sorted { $0.quality.agree > $1.quality.agree }
        guard let best = sound.first else {
            let nearest = tried.max { $0.quality.agree < $1.quality.agree }!.quality
            onCheck?(frames, nearest.walls, nearest.agree, nearest.clash, "find: no turn is sound")
            return
        }
        // One sound turn is the answer. With several, it must clearly beat the rest in three dimensions; or, in a room
        // too bare for that, be the turn that also clearly won seen from above.
        let next = sound.count > 1 ? sound[1].quality.agree : 0
        let good = sound.count == 1 || best.quality.agree - next >= 0.15 || (best.winner && found.runnerUpScore < 0.9)
        onCheck?(frames, best.quality.walls, best.quality.agree, best.quality.clash, good ? "find: yes" : "find: no, \(sound.count) turns fit")
        guard good else { return }
        checked = best.quality
        if matrix == nil {
            // What was seen before the fit: its surfaces count, though not what was seen through on the way.
            for p in sample { let q = Fit.move(best.matrix, p); grid.see(from: q, to: q) }
            sample = []; known = []
        }
        if first == nil { first = best.matrix }
        matrix = best.matrix
        lost = false; jumped = false; hint = nil; unchecked = 0; gap = 10
        waiting.removeAll()
    }

    /// The iPad's own tracking drifts over a walk and sometimes jumps. The base doesn't, so every few frames
    /// the fit is nudged back onto it, and the frames since the last check fill shadows only if it still agrees.
    /// When it doesn't, nothing is filled, and the next check tries again from the same fit: most often the
    /// iPad was only looking at clutter for a moment.
    private mutating func check() {
        guard let before = matrix else { return }
        let cloud = recent.suffix(6).flatMap { $0 }
        var fine = Fit.refine(base.wide, walk: cloud, from: before, caps: [0.15, 0.15, 0.10])
        fine = Fit.refine(base.index, walk: cloud, from: fine.matrix, caps: [0.06, 0.04, 0.04])
        let quality = agreement(cloud, fine.matrix)
        guard quality.walls >= 800 else {
            // Little the scanner saw is in view. That is the point of filling shadows, so carry on for a while on trust.
            unchecked += 1
            // Even with few walls in view, solid things in space the scanner saw empty say the fit is off.
            let trusted = !lost && unchecked < 3 && quality.clash <= Self.mostClash
            onCheck?(frames, quality.walls, quality.agree, quality.clash, trusted ? "few walls, trusted" : "few walls, waiting")
            if !trusted { if !lost { hint = Self.stray }; waiting.removeAll() } else { fill(before) }
            return
        }
        checked = quality
        let probe = cloud.reduce(SIMD3<Float>(), +) / Float(max(cloud.count, 1))
        let moved = simd_distance(Fit.move(fine.matrix, probe), Fit.move(before, probe))
        // Coming back after being lost takes the higher bar a fresh fit has to clear.
        let good = quality.good(lost ? 0.6 : Self.bar) && moved < 0.35
        onCheck?(frames, quality.walls, quality.agree, quality.clash, good ? (lost ? "ok, back" : "ok") : "LOST")
        if good {
            matrix = fine.matrix
            if let first { corrected = simd_distance(Fit.move(fine.matrix, probe), Fit.move(first, probe)) }
            unchecked = 0; hint = nil; lost = false
            fill(fine.matrix)
        } else {
            if !lost {
                lost = true; lostAt = frames
                // Unless a fresh look is already due: flapping between lost and found mustn't keep putting it off.
                if nextTry <= frames - 60 || nextTry > frames + 30 { gap = 30; nextTry = frames + gap }
            }
            hint = Self.look
            waiting.removeAll()
        }
    }

    private mutating func fill(_ matrix: simd_float4x4) {
        for frame in waiting {
            // A check covers several frames. One that disagrees with the base on its own (a jump just now) is left out.
            let own = agreement(frame.thin, matrix)
            if own.clash > Self.mostClash || (own.walls >= 150 && own.agree < Self.bar) { continue }
            let from = Fit.move(matrix, frame.eye)
            for p in frame.seen { grid.see(from: from, to: Fit.move(matrix, p)) }
        }
        waiting.removeAll()
    }

    /// What to tell the iPad: how it is going, and the open shadows nearest to it, in the iPad's own frame.
    func note(near eye: SIMD3<Float>) -> ShadowNote {
        guard let matrix else { return ShadowNote(state: .finding) }
        let back = matrix.inverse, from = Fit.move(matrix, Self.level(eye))
        var open = grid.openPlaces()
        if open.count > ShadowNote.most {  // send the nearest; the rest come into range as the iPad moves
            open.sort { simd_distance_squared($0, from) < simd_distance_squared($1, from) }
            open.removeLast(open.count - ShadowNote.most)
        }
        if lost { return ShadowNote(state: .finding) }
        return ShadowNote(state: hint == Self.stray ? .stray : .filling, filled: UInt8((grid.share * 100).rounded(.down)),
                          places: open.map { let p = Fit.move(back, $0); return SIMD3(p.x, p.z, -p.y) })
    }

    /// For the saved scan: the fit and how much was filled.
    var report: [String: Any]? {
        guard let m = matrix else { return nil }
        return [
            "matrix": (0..<4).map { row in (0..<4).map { Double(m[$0][row]) } },
            "still_agreed_at_the_end": !lost && unchecked < 3,
            "last_check": ["wall_readings": checked?.walls ?? 0, "share_agreeing": Double(((checked?.agree ?? 0) * 1000).rounded() / 1000),
                           "share_in_space_seen_empty": Double(((checked?.clash ?? 0) * 1000).rounded() / 1000)],
            "tracking_corrected_m": Double((corrected * 1000).rounded() / 1000),
            "caution": "one fit for the whole walk, the last one. The fit moved by tracking_corrected_m between first being found and the end, so points from early in the walk can be off by about that much.",
            "note": "walk-around scan fitted to the tripod scan \(base.name) by a turn about the vertical and a shift (no tilt, no scale)",
            "report": ["base": base.name, "shadow_cubes": grid.total, "filled": grid.filled,
                       "share_filled": (Double(grid.share) * 1000).rounded() / 1000, "cube_m": 0.05,
                       "set_aside_as_probably_wall": grid.walls, "of_those_seen_anyway": grid.wallsSeen,
                       "set_aside_as_outside_a_window": grid.outside,
                       "walls_found": base.walls.walls.count],
        ]
    }

    /// The base from above with its shadows: red still open, green filled, dull amber probably wall. `path` and `here` are in the iPad's frame.
    func picture(size: Int, path: [SIMD3<Float>], here: SIMD3<Float>, facing: SIMD3<Float>) -> CGImage? {
        // As much as the shadow grid covers, which leaves out anything far off seen through a window.
        let low = SIMD2(grid.low.x, grid.low.y), high = low + SIMD2(Float(grid.nx), Float(grid.ny)) * grid.cell
        let ceiling = base.ceiling - 0.25, floor = base.floor
        let span = max(high.x - low.x, high.y - low.y, 1), scale = Float(size) * 0.94 / span
        let corner = (low + high) / 2 - SIMD2(repeating: span / 0.94 / 2)
        var pixels = [UInt8](repeating: 255, count: size * size * 4)
        for i in 0..<size * size { pixels[i * 4] = 18; pixels[i * 4 + 1] = 18; pixels[i * 4 + 2] = 18 }
        func spot(_ p: SIMD3<Float>) -> (x: Int, y: Int)? {  // rows count down from the top; the base's y counts up
            let x = Int((p.x - corner.x) * scale), y = size - 1 - Int((p.y - corner.y) * scale)
            return x >= 0 && y >= 0 && x < size && y < size ? (x, y) : nil
        }
        var top = [Float](repeating: -.infinity, count: size * size)
        for p in base.thin where p.z < ceiling {
            guard let at = spot(p), p.z > top[at.y * size + at.x] else { continue }
            let i = at.y * size + at.x, grey = UInt8(50 + 120 * min(max((p.z - floor) / max(ceiling - floor, 0.1), 0), 1))
            top[i] = p.z
            pixels[i * 4] = grey; pixels[i * 4 + 1] = grey; pixels[i * 4 + 2] = grey
        }
        let dot = max(1, Int((scale * grid.cell).rounded(.up)))
        let colours: [UInt8: (UInt8, UInt8, UInt8)] = [ShadowGrid.wall: (150, 110, 40), ShadowGrid.wallSeen: (60, 190, 90),
                                                       ShadowGrid.filled: (60, 190, 90), ShadowGrid.open: (230, 60, 60)]
        for pass in [ShadowGrid.wall, ShadowGrid.wallSeen, ShadowGrid.filled, ShadowGrid.open] {  // open drawn last, so it shows wherever any is left
            let colour = colours[pass]!
            for i in grid.shadow.indices where grid.shadow[i] == pass {
                guard let at = spot(grid.center(i) + SIMD3(-grid.cell / 2, grid.cell / 2, 0)) else { continue }  // its top corner in the picture
                for y in at.y..<min(at.y + dot, size) { for x in at.x..<min(at.x + dot, size) {
                    let j = (y * size + x) * 4
                    pixels[j] = colour.0; pixels[j + 1] = colour.1; pixels[j + 2] = colour.2
                } }
            }
        }
        func point(_ p: SIMD3<Float>) -> CGPoint {  // drawing counts up from the bottom
            let q = Fit.move(matrix ?? matrix_identity_float4x4, Self.level(p))
            return CGPoint(x: CGFloat((q.x - corner.x) * scale), y: CGFloat((q.y - corner.y) * scale))
        }
        return pixels.withUnsafeMutableBytes { buffer -> CGImage? in
            guard let context = CGContext(data: buffer.baseAddress, width: size, height: size, bitsPerComponent: 8,
                                          bytesPerRow: size * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                          bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
            let line = CGFloat(size) / 160
            context.setLineWidth(line); context.setLineJoin(.round)
            context.setStrokeColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.9))
            // Where the iPad is can only be drawn once it has been found, and not while it is lost.
            guard matrix != nil, !lost else { return context.makeImage() }
            context.addLines(between: path.map(point)); context.strokePath()
            let at = point(here), ahead = point(here + simd_normalize(SIMD3(facing.x, 0, facing.z) + SIMD3(0, 0, -1e-6)) * (span / 12))
            context.setStrokeColor(CGColor(red: 0.2, green: 0.6, blue: 1, alpha: 1))
            context.setLineWidth(line * 2)
            context.addLines(between: [at, ahead]); context.strokePath()
            context.setFillColor(CGColor(red: 0.2, green: 0.6, blue: 1, alpha: 1))
            context.fillEllipse(in: CGRect(x: at.x - line * 3, y: at.y - line * 3, width: line * 6, height: line * 6))
            return context.makeImage()
        }
    }
}
