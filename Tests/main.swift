// Checks for the parts of MacCam that need no camera: the shadow grid and the fit.
// Run: ./test.sh
import Foundation
import simd

var failures = 0
func expect(_ ok: Bool, _ what: String) {
    print(ok ? "  ok    " : "  FAIL  ", what)
    if !ok { failures += 1 }
}

/// What a scanner standing at `eye` in the made-up room would record, in the room's frame.
func scan(from eye: SIMD3<Float>, step: Float = 0.006) -> [SIMD3<Float>] {
    var points: [SIMD3<Float>] = []
    var up = -Float.pi / 2 + step
    while up < .pi / 2 {
        var around: Float = 0
        while around < 2 * .pi {
            let ray = SIMD3(cos(up) * cos(around), cos(up) * sin(around), sin(up))
            let far = SimRoom.reach(from: eye, along: ray)
            if far.isFinite { points.append(eye + ray * far) }
            around += step / max(cos(up), 0.05)
        }
        up += step
    }
    return points
}

// The tripod stands near one corner; the desk hides the floor and wall behind it.
let station = SIMD3<Float>(1.0, -1.5, 0.3)
let roomScan = scan(from: station)
// A scanner's own frame starts at the scanner and faces wherever it was set down.
let toStation = Fit.turnAboutUp(-25) * simd_float4x4(SIMD4(1, 0, 0, 0), SIMD4(0, 1, 0, 0), SIMD4(0, 0, 1, 0), SIMD4(-station, 1))
let base = roomScan.map { Fit.move(toStation, $0) }
print("made-up tripod scan: \(base.count) points")

print("Shadow grid")
var grid = ShadowGrid(points: base)
expect(grid.total > 500, "finds shadows (\(grid.total) cubes)")
let behindDesk = Fit.move(toStation, SIMD3(-1.2, 2.0, -1.0)), openFloor = Fit.move(toStation, SIMD3(0.5, -0.5, -1.0))
func near(_ p: SIMD3<Float>, _ radius: Float) -> Int {
    grid.shadow.indices.filter { grid.shadow[$0] == ShadowGrid.open && simd_distance(grid.center($0), p) < radius }.count
}
// The floor behind the desk is hidden; the desk's own top edge is where the shadow starts.
expect(near(Fit.move(toStation, SIMD3(-1.2, 1.9, -0.45)), 0.6) > 20, "there is shadow behind the desk")
expect(near(openFloor + SIMD3(0, 0, 0.6), 0.5) == 0, "there is none in the open middle of the room")
expect(grid.state[grid.index(openFloor + SIMD3(0, 0, 0.6))!] == ShadowGrid.empty, "the open middle is known to be empty")
let before = grid.total
// None of them should be somewhere nothing can ever look: inside a wall, the pillar, the desk, or outside the room.
func inSolid(_ p: SIMD3<Float>) -> Bool {
    let room = Fit.move(toStation.inverse, p), margin = SIMD3<Float>(repeating: 0.08)
    func inside(_ box: (low: SIMD3<Float>, high: SIMD3<Float>)) -> Bool { all(room .> box.low + margin) && all(room .< box.high - margin) }
    return !(all(room .> SimRoom.low - margin) && all(room .< SimRoom.high + margin)) || inside(SimRoom.pillar) || inside(SimRoom.desk)
}
let buried = grid.shadow.indices.filter { grid.shadow[$0] == ShadowGrid.open && inSolid(grid.center($0)) }.count
expect(buried * 50 <= grid.total, "almost none are buried inside walls or furniture (\(buried) of \(grid.total))")
let coarse = ShadowGrid(points: scan(from: station, step: 0.012).map { Fit.move(toStation, $0) })
expect(coarse.total < grid.total * 2, "a scan with half the points doesn't sprout shadows in plain view (\(coarse.total) against \(grid.total))")
let short = ShadowGrid(points: base, reach: 4.5)
expect(short.total > 0 && short.total < grid.total * 2 && short.reach == 4.5, "sightlines longer than the grid still clear its near part (\(short.total) shadows at 4.5 m reach)")
let known = grid.state
// A second look from the far side of the desk, over its top, down at the floor behind it.
let second = SIMD3<Float>(-1.2, 2.3, 0.6)
for hit in scan(from: second, step: 0.01) { grid.see(from: Fit.move(toStation, second), to: Fit.move(toStation, hit)) }
expect(grid.total == before && grid.total == grid.shadow.filter { $0 != ShadowGrid.none }.count, "the count of shadows doesn't change as they fill")
expect(grid.share > 0.5, "a look from the other side fills most of it (\(Int(grid.share * 100))%)")
expect(grid.filled == grid.shadow.filter { $0 == ShadowGrid.filled }.count && grid.filled > 0, "the filled count matches the cubes marked filled")
expect(zip(known, grid.state).allSatisfy { $0 == $1 || $0 == ShadowGrid.unknown }, "a whole second look changes nothing the tripod scan knew")
grid.see(from: .zero, to: SIMD3(0, 0, .infinity)); grid.see(from: SIMD3(.nan, 0, 0), to: .zero); grid.see(from: .zero, to: SIMD3(1e20, 0, 0))
expect(true, "readings that aren't sensible numbers are ignored, not fatal")
do {  // a reading whose line runs corner to corner through cubes must still end as a surface
    var small = ShadowGrid(points: [SIMD3(2, 0, 0), SIMD3(-2, 0, 0), SIMD3(0, 2, 0), SIMD3(0, -2, 0), SIMD3(0, 0, 2), SIMD3(0, 0, -2)])
    let hit = SIMD3<Float>(0.545, 0.545, 0.545)
    small.see(from: SIMD3(0.145, 0.145, 0.145), to: hit)
    expect(small.state[small.index(hit)!] == ShadowGrid.surface, "the cube a reading ends in is a surface, even on a diagonal")
}
expect(near(behindDesk, 0.4) == 0, "nothing is left open on the floor behind the desk")
expect(grid.openPlaces().count <= grid.total - grid.filled, "open places are no more than open cubes")

print("Fit")
// A walk sees the room from several places, in its own frame: started somewhere else, facing another way.
let eyes: [SIMD3<Float>] = [[0, -0.6, 0], [0.6, 0, 0], [-0.5, -1.2, 0.2], [-1.0, 0.2, 0.4]]
struct Lcg: RandomNumberGenerator { var s: UInt64 = 42; mutating func next() -> UInt64 { s = s &* 6364136223846793005 &+ 1442695040888963407; return s } }
var rng = Lcg()  // the same noise every run
let seen = eyes.flatMap { scan(from: $0, step: 0.02) }.map { $0 + SIMD3(Float.random(in: -0.005...0.005, using: &rng), Float.random(in: -0.005...0.005, using: &rng), Float.random(in: -0.005...0.005, using: &rng)) }
let walkStart = Fit.turnAboutUp(140) * simd_float4x4(SIMD4(1, 0, 0, 0), SIMD4(0, 1, 0, 0), SIMD4(0, 0, 1, 0), SIMD4(0.4, 0.9, -0.2, 1))
let walk = seen.map { Fit.move(walkStart.inverse, $0) }
let truth = toStation * walkStart  // walk frame -> tripod frame
let ref3 = Fit.thin(base, 0.03), walk3 = Fit.thin(walk, 0.03)
let rise = Fit.lift(ref: ref3, walk: walk3)
expect(abs(rise - truth.columns.3.z) < 0.03, "height found within 3 cm (\(rise) for \(truth.columns.3.z))")
var raised = matrix_identity_float4x4
raised.columns.3.z = rise
if let found = Fit.search(ref: ref3, walk: walk3.map { Fit.move(raised, $0) }) {
    expect(found.runnerUpScore < 0.9, "one turn clearly wins (runner-up at \(found.runnerUpScore))")
    let coarse = found.matrix * raised
    let off = walk3.map { simd_distance(Fit.move(coarse, $0), Fit.move(truth, $0)) }.max()!
    expect(off < 0.12, "plan search lands within 12 cm everywhere (\(off) m)")
    let fine = Fit.refine(Fit.Index(ref3), walk: walk3, from: coarse)
    let left = walk3.map { simd_distance(Fit.move(fine.matrix, $0), Fit.move(truth, $0)) }.max()!
    expect(left < 0.015, "refining brings it within 1.5 cm everywhere (\(left) m)")
    expect(fine.matched > fine.tried / 2, "most walk points find a tripod point (\(fine.matched) of \(fine.tried))")
    expect(abs(fine.matrix.columns.2.z - 1) < 1e-5 && abs(fine.matrix.columns.0.z) < 1e-5, "the fit never tilts")
} else { expect(false, "plan search finds a fit") }

// A bare rectangular room looks the same turned half way round, and must say so.
func bare(from eye: SIMD3<Float>) -> [SIMD3<Float>] {
    var points: [SIMD3<Float>] = []
    for u in stride(from: Float(-1.5), to: 1.5, by: 0.02) { for v in stride(from: Float(0), to: 2 * .pi, by: 0.02) {
        let ray = SIMD3(cos(u) * cos(v), cos(u) * sin(v), sin(u))
        var far = Float.infinity
        for axis in 0..<3 where ray[axis] != 0 { far = min(far, ((ray[axis] > 0 ? SimRoom.high[axis] : SimRoom.low[axis]) - eye[axis]) / ray[axis]) }
        points.append(eye + ray * far)
    } }
    return points
}
let plain = Fit.thin(bare(from: [0.3, 0.2, 0]), 0.03)
if let found = Fit.search(ref: plain, walk: plain.map { Fit.move(Fit.turnAboutUp(60), $0) }) {
    expect(found.runnerUpScore > 0.9, "a bare room is called ambiguous (runner-up at \(found.runnerUpScore))")
} else { expect(false, "plan search runs on a bare room") }

expect(Fit.thin([SIMD3(1e9, 0, 0), SIMD3(.nan, 0, 0), SIMD3(1, 1, 1)], 0.03).count == 1, "thinning drops places that aren't sensible")
expect(Fit.lift(ref: ref3 + [SIMD3(0, 0, 2000)], walk: walk3) == rise, "one stray point far overhead doesn't change the height found")
let walkFloor = walk3.map(\.z).min()!
if let found = Fit.search(ref: ref3, walk: walk3.filter { $0.z < walkFloor + 0.04 }) {
    expect(found.walls < 150, "a walk that saw only floor is known to have no walls to go on (\(found.walls) cells)")
} else { expect(true, "a walk that saw only floor gives no fit") }

print("Reading PLY files")
let folder = FileManager.default.temporaryDirectory.appendingPathComponent("maccam-check-\(getpid())")
try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: folder) }
func ply(_ name: String, _ head: String, _ body: Data) -> URL {
    let url = folder.appendingPathComponent(name); try! (Data(head.utf8) + body).write(to: url); return url
}
var body = Data()
for (i, p) in [SIMD3<Float>(1, 2, 3), SIMD3(4, 5, 6), SIMD3(.infinity, 0, 0), SIMD3(1e9, 0, 0)].enumerated() {
    body.append(UInt8(i))  // something else before the position, to check offsets are honored
    for v in [p.x, p.y, p.z] { withUnsafeBytes(of: v.bitPattern.littleEndian) { body.append(contentsOf: $0) } }
    body.append(contentsOf: [9, 9, 9])
}
let head = "ply\nformat binary_little_endian 1.0\nelement vertex 4\nproperty uchar tag\nproperty float x\nproperty float y\nproperty float z\nproperty uchar red\nproperty uchar green\nproperty uchar blue\nend_header\n"
expect((try? Ply.points(at: ply("good.ply", head, body))) == [SIMD3(1, 2, 3), SIMD3(4, 5, 6)], "positions are read at their offsets, and senseless ones dropped")
expect((try? Ply.points(at: ply("short.ply", head, body.prefix(20)))) == nil, "a file shorter than it claims is refused")
expect((try? Ply.points(at: ply("text.ply", head.replacingOccurrences(of: "binary_little_endian", with: "ascii"), body))) == nil, "a text PLY is refused")
expect((try? Ply.points(at: ply("junk.ply", "not a point cloud", body))) == nil, "a file that isn't a PLY is refused")


print("Filling in a tripod scan from a walk")
/// What a depth camera at `eye`, turned `yaw` about the vertical and tipped `pitch`, sees of the made-up room.
func glimpse(eye: SIMD3<Float>, yaw: Float, pitch: Float) -> [SIMD3<Float>] {
    let ahead = SIMD3(cos(yaw) * cos(pitch), sin(yaw) * cos(pitch), sin(pitch))
    let right = simd_normalize(simd_cross(ahead, SIMD3(0, 0, 1))), up = simd_cross(right, ahead)
    var seen: [SIMD3<Float>] = []
    for v in 0..<96 { for u in 0..<128 {
        let ray = simd_normalize(ahead + right * ((Float(u) - 64) / 110) + up * ((Float(v) - 48) / 110))
        let far = SimRoom.reach(from: eye, along: ray)
        if far > 0.25, far < 4.5 { seen.append(eye + ray * far) }
    } }
    return seen
}
/// A walk in a slow circle, looking all around. `pad` is where the iPad believes the room is; `jump` moves that part way through.
func stroll(_ filling: inout Filling, frames: Range<Int>, pad: simd_float4x4, each: (Int, Filling) -> Void = { _, _ in }) {
    func up(_ p: SIMD3<Float>) -> SIMD3<Float> { let q = Fit.move(pad, p); return SIMD3(q.x, q.z, -q.y) }  // to the iPad's y-up frame
    for i in frames {
        let turn = Float(i) * 0.05, eye = SIMD3(0.6 * cos(turn), 0.6 * sin(turn), 0.2)
        filling.add(glimpse(eye: eye, yaw: Float(i) * 0.13, pitch: 0.5 * sin(Float(i) * 0.21)).map(up), from: up(eye), at: Double(i) * 0.1)
        each(i, filling)
    }
}
let roomCorners = [SIMD3<Float>(-2, -2.5, -1.2), SIMD3(2, 2.5, 1.3), SIMD3(2, -2.5, 0), SIMD3(-2, 2.5, 0)]
func off(_ filling: Filling, _ pad: simd_float4x4) -> Float {
    guard let m = filling.matrix else { return 99 }
    let want = toStation * pad.inverse
    return roomCorners.map { simd_distance(Fit.move(m, Fit.move(pad, $0)), Fit.move(want, Fit.move(pad, $0))) }.max()!
}
let tripod = Base(name: "made-up", points: base)
var pad = Fit.turnAboutUp(70); pad.columns.3 = SIMD4(0.8, -0.3, 1.1, 1)
do {
    var filling = Filling(base: tripod)
    expect(filling.hint == Filling.look && filling.progress == 0, "it starts by asking for a look around")
    stroll(&filling, frames: 0..<120, pad: pad)
    expect(off(filling, pad) < 0.02, "it finds where the iPad is (within \(Int(off(filling, pad) * 1000)) mm)")
    expect(filling.hint == nil && !filling.lost, "and stops asking")
    expect((filling.progress ?? 0) > 0.1, "shadows fill as it walks (\(Int((filling.progress ?? 0) * 100))%)")
    let note = filling.note(near: SIMD3(0.8, 1.1, 0.3))
    expect(note.state == .filling && !note.places.isEmpty, "the iPad is told where shadows are still open (\(note.places.count) places)")
    // Those places, taken from the iPad's frame back to the room, should be in the room.
    let home = note.places.map { Fit.move(pad.inverse, SIMD3($0.x, -$0.z, $0.y)) }
    expect(home.allSatisfy { all($0 .> SimRoom.low - 0.3) && all($0 .< SimRoom.high + 0.3) }, "and those places are in the room, in the iPad's own frame")
    if let packed = note.packed(), let back = ShadowNote(body: packed.dropFirst(5)) {
        expect(back.state == note.state && back.filled == note.filled && back.places.count == note.places.count
               && zip(back.places, note.places).allSatisfy { simd_distance($0, $1) < 0.01 }, "the note survives being packed and unpacked")
    } else { expect(false, "the note survives being packed and unpacked") }
    expect(ShadowNote(body: Data([1, 2, 3, 4, 5, 6])) == nil && ShadowNote(body: Data()) == nil, "a note that makes no sense is refused")

    // The iPad's tracking slips by 15 cm: small enough to be pulled back.
    var slipped = pad; slipped.columns.3.x += 0.15
    stroll(&filling, frames: 120..<180, pad: slipped)
    expect(!filling.lost && off(filling, slipped) < 0.03, "a 15 cm slip in the iPad's tracking is pulled back (\(Int(off(filling, slipped) * 1000)) mm)")

    // Then it jumps by 60 cm and a turn: too far. Nothing may be filled until it is found again.
    var jumped = Fit.turnAboutUp(95); jumped.columns.3 = SIMD4(1.4, -0.3, 1.1, 1)
    var filledWhileLost = 0, lostAt: Int?, foundAt: Int?, before = filling.grid.filled
    stroll(&filling, frames: 180..<330, pad: jumped) { i, now in
        if now.lost, lostAt == nil { lostAt = i }
        if lostAt != nil, foundAt == nil { if now.lost { filledWhileLost += now.grid.filled - before } else { foundAt = i } }
        before = now.grid.filled
    }
    expect(lostAt.map { $0 < 192 } ?? false, "a 60 cm jump is noticed within two checks (frame \(lostAt.map(String.init) ?? "never") after 180)")
    expect(filledWhileLost == 0, "nothing is filled while it doesn't know where it is")
    expect(foundAt != nil && off(filling, jumped) < 0.03, "and it finds its place again (frame \(foundAt.map(String.init) ?? "never"), \(Int(off(filling, jumped) * 1000)) mm)")
    expect(filling.report?["matrix"] != nil, "the fit is there to save")
}
// Jumps of other sizes and kinds. Whatever happens, shadows must not fill while the fit is wrong,
// and it must end either right or knowing it is lost.
func afterJump(_ name: String, to jumped: simd_float4x4) {
    var filling = Filling(base: tripod)
    stroll(&filling, frames: 0..<120, pad: pad)
    var wrong = 0, before = filling.grid.filled
    stroll(&filling, frames: 120..<300, pad: jumped) { _, now in
        if off(now, jumped) > 0.08 { wrong += now.grid.filled - before }
        before = now.grid.filled
    }
    let end = off(filling, jumped)
    expect(wrong <= 5, "\(name): nothing fills while the fit is wrong (\(wrong) cubes)")
    expect(filling.lost || end < 0.03, "\(name): it ends right or knowing it is lost (\(filling.lost ? "lost" : "\(Int(end * 1000)) mm off"))")
}
var quarter = pad; quarter.columns.3.x += 0.25
afterJump("a 25 cm jump", to: quarter)
var more = pad; more.columns.3.y += 0.40
afterJump("a 40 cm jump", to: more)
afterJump("a quarter turn about the middle of the room", to: pad * Fit.turnAboutUp(90))
afterJump("a half turn about the middle of the room", to: pad * Fit.turnAboutUp(180))

do {  // a walk that only ever looks at the floor must not claim to know where it is
    var filling = Filling(base: tripod)
    func up(_ p: SIMD3<Float>) -> SIMD3<Float> { let q = Fit.move(pad, p); return SIMD3(q.x, q.z, -q.y) }
    for i in 0..<60 {
        let eye = SIMD3<Float>(-0.5 + Float(i) * 0.02, -1 + Float(i) * 0.02, 0.2)
        filling.add(glimpse(eye: eye, yaw: Float(i) * 0.1, pitch: -1.35).map(up), from: up(eye), at: Double(i) * 0.1)
    }
    expect(filling.matrix == nil && filling.grid.filled == 0, "looking only at the floor finds no place and fills nothing")
}

print("Walls")
do {
    let back = toStation.inverse
    /// How far inside the made-up room a place is from its nearest wall (negative: outside the room).
    func inside(_ p: SIMD3<Float>) -> Float {
        let q = Fit.move(back, p)
        return min(q.x - SimRoom.low.x, SimRoom.high.x - q.x, q.y - SimRoom.low.y, SimRoom.high.y - q.y)
    }
    let walls = tripod.walls
    expect(walls.walls.count == 4, "finds the room's four walls and nothing else (\(walls.walls.count))")
    expect(abs(walls.floor - (SimRoom.low.z - station.z)) < 0.04 && abs(walls.ceiling - (SimRoom.high.z - station.z)) < 0.04, "finds the floor and ceiling")
    // The foot of the wall behind the desk was never seen, and is covered all the same; the middle of the room is not.
    expect(walls.covers(Fit.move(toStation, SIMD3(-2, 1.2, -0.9))), "the wall hidden behind the desk counts as wall")
    expect(!walls.covers(Fit.move(toStation, SIMD3(0, 0, 0))) && !walls.covers(Fit.move(toStation, SIMD3(-1.7, 1.2, -0.9))), "open floor and the space under the desk do not")
    let grid = tripod.grid
    let aside = grid.shadow.indices.filter { grid.shadow[$0] == ShadowGrid.wall }
    expect(grid.walls == aside.count && grid.walls > 0, "some shadows are set aside as probably wall (\(grid.walls), leaving \(grid.total))")
    expect(aside.allSatisfy { inside(grid.center($0)) < 0.13 }, "all of them are on a wall or behind one")
    let left = grid.shadow.indices.filter { grid.shadow[$0] == ShadowGrid.open }
    expect(left.count == grid.total && !left.contains { inside(grid.center($0)) < -0.1 }, "none left to fill is behind a wall")

    // An opening in one wall onto a hallway 1.5 m deep with the room's own floor and ceiling, or onto a yard
    // with a building 4 m off and nothing overhead.
    func opened(_ y: ClosedRange<Float>, _ z: ClosedRange<Float>, yard: Bool = false) -> [SIMD3<Float>] {
        roomScan.compactMap { p -> SIMD3<Float>? in
            guard abs(p.x - SimRoom.high.x) < 0.001, y.contains(p.y), z.contains(p.z) else { return p }
            let ray = p - station
            var steps = (SimRoom.high.x + (yard ? 4 : 1.5) - station.x) / ray.x
            if ray.z > 0 { let up = (SimRoom.high.z - station.z) / ray.z; if up < steps { if yard { return nil }; steps = up } }
            if ray.z < 0 { steps = min(steps, ((yard ? SimRoom.low.z - 0.6 : SimRoom.low.z) - station.z) / ray.z) }
            return station + ray * steps
        }.map { Fit.move(toStation, $0) }
    }
    func beyondWall(_ grid: ShadowGrid, _ state: UInt8) -> Int {
        grid.shadow.indices.filter { grid.shadow[$0] == state && Fit.move(back, grid.center($0)).x > SimRoom.high.x + 0.3 }.count
    }
    let low = SimRoom.low.z, door = opened(-0.6...0.3, low...0.9)
    let cut = Walls(points: door, thin: Fit.thin(door, 0.02), reach: 12)
    expect(!cut.covers(Fit.move(toStation, SIMD3(2, -0.15, 0))) && !cut.covers(Fit.move(toStation, SIMD3(2.2, -0.15, 0))), "a doorway is not wall, nor is the space beyond it")
    expect(cut.covers(Fit.move(toStation, SIMD3(2, -1.6, 0))) && cut.covers(Fit.move(toStation, SIMD3(2, 1.2, 0))), "the wall either side of the doorway still is")

    // Through a doorway, a blocked doorway or a hatch there is a room to walk into: its shadows stay.
    for (name, points) in [("a doorway", door), ("a doorway with a box 70 cm high in it", opened(-0.6...0.3, low + 0.7...0.9)),
                           ("a hatch", opened(-0.6...0.6, low + 0.9...0.8)), ("a counter open to the ceiling", opened(-0.6...0.6, low + 0.9...SimRoom.high.z))] {
        let grid = Base(name: name, points: points).grid
        expect(beyondWall(grid, ShadowGrid.open) > 200 && beyondWall(grid, ShadowGrid.outside) == 0, "shadows through \(name) are still there to fill (\(beyondWall(grid, ShadowGrid.open)))")
    }
    // Through a window there is only outdoors.
    let window = opened(-0.6...0.6, low + 1...0.9, yard: true)
    let plain = ShadowGrid(points: Fit.thin(window, 0.02)), glazed = Base(name: "window", points: window).grid
    let outdoors = beyondWall(plain, ShadowGrid.open)
    expect(outdoors > 100 && beyondWall(glazed, ShadowGrid.outside) > outdoors * 9 / 10 && beyondWall(glazed, ShadowGrid.open) < outdoors / 20,
           "shadows outside a window are set aside (\(beyondWall(glazed, ShadowGrid.outside)) of \(outdoors) out there, \(beyondWall(glazed, ShadowGrid.open)) left red)")
    let indoors = glazed.shadow.indices.filter { glazed.shadow[$0] == ShadowGrid.outside && inside(glazed.center($0)) > 0 }.count
    expect(indoors == 0, "none of those is inside the room")
    expect(tripod.grid.outside == 0, "a room with no window sets nothing aside as outside")

    // A screen 2 m high standing in the room is not a wall, though the floor and ceiling cross its line: the
    // space behind it can be walked round to and filled.
    var screened = roomScan
    for iy in 0..<220 { for iz in 0..<200 { screened.append(SIMD3(0, -1 + Float(iy) * 0.01, SimRoom.low.z + Float(iz) * 0.01)) } }
    let withScreen = screened.map { Fit.move(toStation, $0) }
    let partial = Walls(points: withScreen, thin: Fit.thin(withScreen, 0.02), reach: 12)
    expect(!partial.covers(Fit.move(toStation, SIMD3(0, 0, -0.5))) && !partial.covers(Fit.move(toStation, SIMD3(-0.1, 0, -0.5))), "a screen that stops short of the ceiling is not a wall")
    expect(partial.walls.count == 4, "and the real walls are still found (\(partial.walls.count))")

    // Seen anyway, a set-aside cube is counted apart and never as filled.
    var seenGrid = grid
    let before = (seenGrid.filled, seenGrid.total)
    if let i = aside.first { seenGrid.see(from: .zero, to: grid.center(i)) }
    expect(seenGrid.wallsSeen == 1 && seenGrid.total == before.1 && seenGrid.shadow.filter { $0 == ShadowGrid.wall }.count == grid.walls - 1, "a probably-wall cube the iPad sees is counted apart")

    // Outdoors there is no ceiling: no walls are claimed.
    let field = (0..<40000).map { i -> SIMD3<Float> in SIMD3(Float(i % 200) * 0.05 - 5, Float(i / 200) * 0.05 - 5, -1.5 + Float(i % 7) * 0.001) }
    expect(Walls(points: field, thin: field, reach: 12).walls.isEmpty, "a scan with no ceiling claims no walls")
}

print(failures == 0 ? "all checks passed" : "\(failures) checks FAILED")
exit(failures == 0 ? 0 : 1)
