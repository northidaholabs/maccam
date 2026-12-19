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
        let grid = ShadowGrid(points: Fit.thin(points, 0.02))
        self.grid = grid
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
    private(set) var checked: (walls: Int, agree: Float)?
    /// How much the iPad's own tracking has been corrected since the fit was first found, added up, in meters.
    private(set) var corrected: Float = 0

    static let look = "Look around the room, walls and corners too, so MacCam can find where the iPad is."
    static let stray = "Point the iPad at something the scanner saw, so it keeps its place."

    private var known = Set<SIMD3<Int32>>()
    private var sample: [SIMD3<Float>] = []  // before the fit is found: the walk so far, one point per 3 cm cube
    private var recent: [[SIMD3<Float>]] = []  // the last frames, thinned, for checking the fit and for finding it again
    private var waiting: [(eye: SIMD3<Float>, seen: [SIMD3<Float>], thin: [SIMD3<Float>])] = []  // frames not yet used to fill
    private var frames = 0, nextTry = 15, gap = 10
    private var unchecked = 0

    init(base: Base) { self.base = base; grid = base.grid }

    /// The iPad counts y as up; the base and everything saved count z.
    static func level(_ p: SIMD3<Float>) -> SIMD3<Float> { SIMD3(p.x, -p.z, p.y) }

    /// The share of the shadows filled, or nil if the base scan has none in reach.
    var progress: Float? { grid.total == 0 ? nil : grid.share }

    /// One kept frame: everything the iPad saw (in its own frame, y up) and where it saw it from.
    mutating func add(_ seen: [SIMD3<Float>], from eye: SIMD3<Float>) {
        frames += 1
        let seen = seen.map(Self.level), eye = Self.level(eye)
        recent.append(Fit.thin(seen, 0.06))
        if recent.count > 40 { recent.removeFirst() }

        guard matrix != nil, !lost else {
            if matrix == nil { for p in seen where Fit.sane(p) && known.insert(SIMD3<Int32>((p / 0.03).rounded(.down))).inserted { sample.append(p) } }
            if frames >= nextTry {
                // Each try takes most of a second, so they come less often the longer it goes without one working.
                find(matrix == nil ? sample : recent.flatMap { $0 })
                gap = min(gap * 3 / 2, 60)
                nextTry = frames + gap
            }
            return
        }
        // Frames wait for the next check before they fill anything, so a fit that has slipped fills nothing.
        // Every other reading is enough: at the depth camera's farthest they are 2 cm apart, and a cube is 5.
        waiting.append((eye, stride(from: 0, to: seen.count, by: 2).map { seen[$0] }, recent[recent.count - 1]))
        if waiting.count >= 6 { check() }
    }

    /// Of the readings that land near something the scanner saw on a wall (not floor or ceiling, which agree
    /// wherever you stand), the share that land right on it.
    private func agreement(_ cloud: [SIMD3<Float>], _ matrix: simd_float4x4) -> (walls: Int, agree: Float) {
        var near = 0, on = 0
        for p in cloud {
            let q = Fit.move(matrix, p)
            guard q.z > base.floor + 0.15, q.z < base.ceiling - 0.15, base.wide.nearest(q, within: 0.15) != nil else { continue }
            near += 1
            if base.index.nearest(q, within: 0.05) != nil { on += 1 }
        }
        return (near, near == 0 ? 0 : Float(on) / Float(near))
    }

    /// Tries to line a stretch of the walk up with the base. It only counts if one turn clearly wins,
    /// there were walls to go on (a floor alone fits anywhere; 150 cells is 7.5 m of wall), and the walls agree.
    private mutating func find(_ cloud: [SIMD3<Float>]) {
        var raised = matrix_identity_float4x4
        raised.columns.3.z = Fit.lift(ref: base.thin, walk: cloud)
        guard let found = Fit.search(ref: base.thin, walk: cloud.map({ Fit.move(raised, $0) })),
              found.runnerUpScore < 0.9, found.walls >= 150 else { return }
        let fine = Fit.refine(base.index, walk: cloud, from: found.matrix * raised)
        let quality = agreement(cloud, fine.matrix)
        guard quality.walls >= 800, quality.agree >= 0.6 else { return }
        checked = quality
        if matrix == nil {
            // What was seen before the fit: its surfaces count, though not what was seen through on the way.
            for p in sample { let q = Fit.move(fine.matrix, p); grid.see(from: q, to: q) }
            sample = []; known = []
        }
        matrix = fine.matrix
        lost = false; hint = nil; unchecked = 0; gap = 10
        waiting.removeAll()
    }

    /// The iPad's own tracking drifts over a walk and sometimes jumps. The base doesn't, so every few frames
    /// the fit is nudged back onto it, and the frames since the last check fill shadows only if it still agrees.
    private mutating func check() {
        guard let before = matrix else { return }
        let cloud = recent.suffix(6).flatMap { $0 }
        var fine = Fit.refine(base.wide, walk: cloud, from: before, caps: [0.15, 0.15, 0.10])
        fine = Fit.refine(base.index, walk: cloud, from: fine.matrix, caps: [0.06, 0.04, 0.04])
        let quality = agreement(cloud, fine.matrix)
        guard quality.walls >= 800 else {
            // Little the scanner saw is in view. That is the point of filling shadows, so carry on for a while on trust.
            unchecked += 1
            if unchecked >= 3 { hint = Self.stray; waiting.removeAll() } else { fill(before) }
            return
        }
        checked = quality
        let probe = cloud.reduce(SIMD3<Float>(), +) / Float(max(cloud.count, 1))
        let moved = simd_distance(Fit.move(fine.matrix, probe), Fit.move(before, probe))
        if quality.agree >= 0.6, moved < 0.35 {
            matrix = fine.matrix
            corrected += moved
            unchecked = 0; hint = nil
            fill(fine.matrix)
        } else {
            // The iPad's idea of where it is has jumped. Start finding it again from what it sees from here on.
            lost = true; hint = Self.look
            waiting.removeAll(); recent.removeAll()
            gap = 12; nextTry = frames + gap
        }
    }

    private mutating func fill(_ matrix: simd_float4x4) {
        for frame in waiting {
            // A check covers several frames. One that disagrees with the base on its own (a jump just now) is left out.
            let own = agreement(frame.thin, matrix)
            if own.walls >= 150, own.agree < 0.6 { continue }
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
            "last_check": ["wall_readings": checked?.walls ?? 0, "share_agreeing": Double(((checked?.agree ?? 0) * 1000).rounded() / 1000)],
            "tracking_corrected_m": Double((corrected * 1000).rounded() / 1000),
            "caution": "one fit for the whole walk, the last one. The iPad's tracking was corrected by the amount above along the way, so points from early in the walk can be off by up to that much.",
            "note": "walk-around scan fitted to the tripod scan \(base.name) by a turn about the vertical and a shift (no tilt, no scale)",
            "report": ["base": base.name, "shadow_cubes": grid.total, "filled": grid.filled,
                       "share_filled": (Double(grid.share) * 1000).rounded() / 1000, "cube_m": 0.05],
        ]
    }

    /// The base from above with its shadows: red still open, green filled. `path` and `here` are in the iPad's frame.
    func picture(size: Int, path: [SIMD3<Float>], here: SIMD3<Float>, facing: SIMD3<Float>) -> CGImage? {
        guard let matrix, !lost else { return nil }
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
        for pass in [ShadowGrid.filled, ShadowGrid.open] {  // open drawn last, so it shows wherever any is left
            for i in grid.shadow.indices where grid.shadow[i] == pass {
                guard let at = spot(grid.center(i) + SIMD3(-grid.cell / 2, grid.cell / 2, 0)) else { continue }  // its top corner in the picture
                for y in at.y..<min(at.y + dot, size) { for x in at.x..<min(at.x + dot, size) {
                    let j = (y * size + x) * 4
                    pixels[j] = pass == ShadowGrid.open ? 230 : 60; pixels[j + 1] = pass == ShadowGrid.open ? 60 : 190; pixels[j + 2] = pass == ShadowGrid.open ? 60 : 90
                } }
            }
        }
        func point(_ p: SIMD3<Float>) -> CGPoint {  // drawing counts up from the bottom
            let q = Fit.move(matrix, Self.level(p))
            return CGPoint(x: CGFloat((q.x - corner.x) * scale), y: CGFloat((q.y - corner.y) * scale))
        }
        return pixels.withUnsafeMutableBytes { buffer -> CGImage? in
            guard let context = CGContext(data: buffer.baseAddress, width: size, height: size, bitsPerComponent: 8,
                                          bytesPerRow: size * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                          bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
            let line = CGFloat(size) / 160
            context.setLineWidth(line); context.setLineJoin(.round)
            context.setStrokeColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.9))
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
