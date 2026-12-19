import CoreGraphics
import Foundation
import ImageIO
import simd

/// Builds one scene out of many frames while the iPad is carried around.
/// The iPad says where it is with each frame, and every depth point is placed in the room from that.
final class Walk: ObservableObject {
    @Published private(set) var start: Date?
    @Published private(set) var points = 0
    @Published private(set) var map: CGImage?
    @Published private(set) var hint: String?
    /// With a base scan in use: the share of its shadows filled so far, 0...1.
    @Published private(set) var filled: Float?
    /// The tripod scan being worked from, if any, and whether one is being read in.
    @Published private(set) var baseName: String?
    @Published private(set) var readingBase = false

    /// Set by the app: where a scan goes, and what to do once it is saved (or wasn't).
    var newFolder: () throws -> URL = { throw CocoaError(.fileWriteUnknown) }
    var finished: (Result<URL, Error>) -> Void = { _ in }

    struct Empty: LocalizedError { var errorDescription: String? { "Nothing was scanned, so nothing was saved." } }

    private let lock = NSLock()
    private var running = 0  // 0 when idle, otherwise which run this is
    private var runs = 0
    private var busy = false
    private var lastAsk: Int?
    private let queue = DispatchQueue(label: "maccam.walk", qos: .userInitiated)
    private var scene = Scene()  // `queue` only
    private var base: Base?  // lock
    private var mail: [UInt8: (packed: Data, serial: Int)] = [:]  // lock: the newest message of each kind for the iPad
    private var posted = 0  // lock
    private var status = PadStatus()  // lock

    /// What the iPad hasn't had yet (`after` is the serial it last got; 0 for a new connection), given what it `speaks`.
    func mail(after serial: Int, speaks: Int) -> (packed: [Data], serial: Int)? {
        lock.withLock {
            let due = mail.filter { $0.value.serial > serial && speaks >= ($0.key == Wire.note ? 2 : 3) }
            guard !due.isEmpty else { return nil }
            return (due.sorted { $0.value.serial < $1.value.serial }.map(\.value.packed), posted)
        }
    }

    private func post(_ kind: UInt8, _ packed: Data) { lock.withLock { put(kind, packed) } }

    /// With the lock held.
    private func put(_ kind: UInt8, _ packed: Data) {
        guard packed.count <= Wire.noteLimit else { return }
        posted += 1
        mail[kind] = (packed, posted)
    }

    private func tell(_ shadows: ShadowNote) {
        if let packed = shadows.packed() { post(Wire.note, packed) }
    }

    private func say(_ change: (inout PadStatus) -> Void) {
        lock.withLock {  // posted under the same lock, so a later change can't be overtaken by an earlier one
            let before = status
            change(&status)
            if status.saved != before.saved { savedAt = Date() }
            if let body = try? JSONEncoder().encode(status) { put(Wire.status, Wire.framed(Wire.status, body)) }
        }
    }
    private var savedAt = Date.distantPast  // lock

    private func show(_ map: CGImage?) {
        var png = Data()
        if let map {
            let data = NSMutableData()
            // A JPEG: a busy map as a PNG can be bigger than a message may be.
            guard let file = CGImageDestinationCreateWithData(data, "public.jpeg" as CFString, 1, nil) else { return }
            CGImageDestinationAddImage(file, map, [kCGImageDestinationLossyCompressionQuality: 0.7] as CFDictionary)
            guard CGImageDestinationFinalize(file) else { return }
            png = data as Data
        }
        post(Wire.map, Wire.framed(Wire.map, png))
    }

    /// Work from a tripod scan (a PLY in the scanner's own frame), or from none. Takes effect at the next walk-around.
    func useBase(_ url: URL?, problem: @escaping (String) -> Void = { _ in }) {
        guard let url else {
            lock.withLock { base = nil }
            baseName = nil
            say { $0.base = nil }
            UserDefaults.standard.removeObject(forKey: Self.remembered)
            return
        }
        readingBase = true
        DispatchQueue.global(qos: .userInitiated).async {
            let read = Result { try Base(url: url) }
            DispatchQueue.main.async {
                self.readingBase = false
                switch read {
                case .success(let base):
                    self.useBase(base)
                    UserDefaults.standard.set(url.path, forKey: Self.remembered)  // so it is there next time MacCam opens
                case .failure(let error): problem(error.localizedDescription)
                }
            }
        }
    }

    private static let remembered = "tripodScan"

    /// At launch: take up the tripod scan that was in use last time, if its file is still there.
    func restoreBase() {
        guard let path = UserDefaults.standard.string(forKey: Self.remembered) else { return }
        guard FileManager.default.fileExists(atPath: path) else { UserDefaults.standard.removeObject(forKey: Self.remembered); return }
        useBase(URL(fileURLWithPath: path)) { _ in UserDefaults.standard.removeObject(forKey: Self.remembered) }
    }

    func useBase(_ base: Base) { lock.withLock { self.base = base }; baseName = base.name; say { $0.base = base.name } }

    var isRunning: Bool { lock.withLock { running != 0 } }
    /// What the iPad is told after each frame, so its own screen can show whether a scan is on.
    var ack: Data { Data([isRunning ? Wire.walking : Wire.idle]) }

    func toggle() { if isRunning { finish() } else { begin() } }

    func begin() {
        let run: Int? = lock.withLock {
            guard running == 0 else { return nil }
            runs += 1
            running = runs
            return runs
        }
        guard let run else { return }
        let base = lock.withLock { self.base }
        say { $0.saved = nil }
        queue.async { self.scene = Scene(run: run, folder: Result { try self.newFolder() }, base: base) }
        DispatchQueue.main.async {
            self.start = Date(); self.points = 0; self.map = nil
            self.filled = base == nil ? nil : 0
            self.hint = base == nil ? nil : Filling.look
        }
    }

    func finish(then: (() -> Void)? = nil) {
        let was: Int = lock.withLock { let was = running; running = 0; return was }
        guard was != 0 else { then?(); return }
        queue.async {
            let scene = self.scene
            self.scene = Scene()
            if scene.fills { self.tell(ShadowNote(state: .off)) }  // clears the iPad's screen
            self.show(nil)
            let result = Result { try scene.save() }
            switch result {
            case .success: self.say { $0.saved = scene.ending }
            case .failure(let error): self.say { $0.saved = error.localizedDescription }
            }
            DispatchQueue.main.async {
                // Unless another scan was started while this one was being saved.
                if !self.isRunning { self.start = nil; self.map = nil; self.hint = nil; self.filled = nil }
                self.finished(result)
                then?()
            }
        }
    }

    /// A new connection: don't mistake the iPad's old button presses for a new one.
    func forget() {
        lock.withLock { lastAsk = nil }
        // How the last scan ended is news for a couple of minutes, not for whoever connects this afternoon.
        if lock.withLock({ status.saved != nil && Date().timeIntervalSince(savedAt) > 120 }) { say { $0.saved = nil } }
    }

    /// Call for every frame that arrives. Frames that come while the last is still being added are skipped.
    func offer(_ shot: DepthShot) {
        let ask = shot.frame.header.ask
        let pressed: Bool = lock.withLock {
            defer { lastAsk = ask }
            return ask != nil && lastAsk != nil && ask != lastAsk
        }
        if pressed { toggle() }
        let run: Int = lock.withLock {
            guard running != 0, !busy else { return 0 }
            busy = true
            return running
        }
        guard run != 0 else { return }
        queue.async {
            defer { self.lock.withLock { self.busy = false } }
            guard self.scene.run == run else { return }
            let news = self.scene.add(shot)
            if let shadows = news.shadows { self.tell(shadows) }
            if let map = news.map, !news.stop { self.show(map) }
            if news.stop { self.finish() }
            DispatchQueue.main.async {
                guard self.start != nil, !news.stop else { return }
                self.hint = news.hint
                self.points = news.points
                self.filled = news.filled
                if let map = news.map { self.map = map }
            }
        }
    }
}

private struct Scene {
    struct News { var hint: String?; var points = 0; var filled: Float?; var map: CGImage?; var shadows: ShadowNote?; var stop = false }

    static let voxel: Float = 0.01  // one point kept per centimeter cube
    static let limit = 4_000_000
    static let nearest: Float = 0.25, farthest: Float = 4.5

    var run = 0
    private var seen = Set<UInt64>()
    private var xyz: [Float] = []
    private var rgb: [UInt8] = []
    private var from: [Int32] = []  // which kept frame each point came from, counting from 1
    private var path: [(seconds: Double, at: SIMD3<Float>)] = []
    private var frames: [[String: Any]] = []
    private let folder: Result<URL, Error>
    private var trouble: Error?
    private var world: Int?
    private let began = Date()
    private var keptAt: SIMD3<Float>?
    private var keptFacing = SIMD3<Float>()
    private var here = SIMD3<Float>()
    private var facing = SIMD3<Float>(0, 0, -1)
    private var eye: Float = 0  // height of the iPad when the scan began
    private var low = SIMD3<Float>(repeating: .infinity), high = SIMD3<Float>(repeating: -.infinity)
    private var drawn = Date.distantPast
    private var filling: Filling?
    private var told = Date.distantPast
    var fills: Bool { filling != nil }
    /// What to tell the person once the scan is saved.
    var ending: String {
        guard let filling else { return "Saved on the Mac." }
        guard filling.matrix != nil else { return "Saved, but the Mac never found where you were in the tripod scan, so no shadows were filled." }
        guard let share = filling.progress else { return "Saved on the Mac." }
        return "Saved on the Mac. \(Int((share * 100).rounded(.down)))% of the shadows are filled."
    }

    init(run: Int = 0, folder: Result<URL, Error> = .failure(Walk.Empty()), base: Base? = nil) {
        self.run = run
        filling = base.map(Filling.init)
        // The folder is made at the start so each kept frame can go straight to disk instead of piling up in memory.
        self.folder = folder.flatMap { url in
            Result { try FileManager.default.createDirectory(at: url.appendingPathComponent("frames"), withIntermediateDirectories: true); return url }
        }
    }

    /// Saved files use the survey convention, z up; the iPad counts y as up. Turns one into the other.
    private static let zUp = simd_float4x4(SIMD4(1, 0, 0, 0), SIMD4(0, 0, 1, 0), SIMD4(0, -1, 0, 0), SIMD4(0, 0, 0, 1))

    mutating func add(_ shot: DepthShot) -> News {
        let header = shot.frame.header
        var news = News(points: xyz.count / 3, filled: filling?.progress)
        guard let pose = header.pose, pose.count == 16 else {
            news.hint = "Update DepthPad on the iPad to use walk-around."
            return news
        }
        if path.isEmpty { world = header.world } else if header.world != world {
            news.stop = true  // the iPad began tracking afresh, so new frames no longer line up with old ones
            return news
        }
        guard header.tracking == 2 else {
            news.hint = "The iPad lost its place. Hold it still, facing something with detail."
            return news
        }
        let lens = simd_float4x4(SIMD4(pose[0], pose[1], pose[2], pose[3]), SIMD4(pose[4], pose[5], pose[6], pose[7]),
                                 SIMD4(pose[8], pose[9], pose[10], pose[11]), SIMD4(pose[12], pose[13], pose[14], pose[15]))
        here = simd_make_float3(lens.columns.3)
        facing = -simd_make_float3(lens.columns.2)
        if path.isEmpty { eye = here.y }

        // Only add a frame once the iPad has moved or turned a little; standing still adds nothing new.
        let moved = keptAt.map { simd_distance($0, here) > 0.05 || simd_dot(keptFacing, facing) < 0.9976 } ?? true
        if moved, xyz.count / 3 >= Self.limit {
            news.hint = "This scan is full. Finish it and start another."
        } else if moved, let colors = shot.colors() {
            keptAt = here
            keptFacing = facing
            path.append((Date().timeIntervalSince(began), here))
            keep(shot, lens)
            low = simd_min(low, here); high = simd_max(high, here)
            let seen = place(shot, lens, colors)
            filling?.add(seen, from: here, at: path[path.count - 1].seconds)
            news.points = xyz.count / 3
        }
        if let filling {
            news.filled = filling.progress
            news.hint = news.hint ?? filling.hint ?? (filling.grid.total == 0 ? "The tripod scan has no shadows within reach to fill." : nil)
            if Date().timeIntervalSince(told) > 1 {
                told = Date()
                news.shadows = filling.note(near: here)
            }
        }
        if Date().timeIntervalSince(drawn) > 0.5 {
            drawn = Date()
            news.map = picture(size: 640)  // big enough to fill the iPad's screen
        }
        return news
    }

    /// Writes a kept frame's photo and depth map, and notes where the camera was, so the scan can be rebuilt later.
    private mutating func keep(_ shot: DepthShot, _ lens: simd_float4x4) {
        guard case .success(let folder) = folder else { return }
        let n = path.count, k = shot.frame.header, name = String(format: "frames/%04d", n)
        do {
            try shot.frame.jpeg.write(to: folder.appendingPathComponent(name + ".jpg"))
            try shot.writeDepth(to: folder.appendingPathComponent(name + ".png"))
        } catch { trouble = trouble ?? error }
        let m = Self.zUp * lens
        frames.append([
            "n": n, "seconds": (path[n - 1].seconds * 100).rounded() / 100, "photo": name + ".jpg", "depth": name + ".png",
            "width": shot.width, "height": shot.height, "fx": k.fx, "fy": k.fy, "cx": k.cx, "cy": k.cy,
            "camera_to_room": (0..<4).map { row in (0..<4).map { m[$0][row] } },
        ])
    }

    /// Adds the frame's points to the scene. Answers with everything it saw, new or not, in the iPad's frame.
    @discardableResult
    private mutating func place(_ shot: DepthShot, _ lens: simd_float4x4, _ colors: [UInt8]) -> [SIMD3<Float>] {
        var all: [SIMD3<Float>] = []
        all.reserveCapacity(shot.width * shot.height)
        let k = shot.frame.header, w = shot.width, h = shot.height, meters = shot.meters
        let confidence = [UInt8](shot.frame.confidence)
        for v in 0..<h - 1 { for u in 0..<w - 1 {
            let i = v * w + u, d = meters[i]
            guard confidence[i] == 2, d > Self.nearest, d < Self.farthest else { continue }
            // Where depth jumps between neighbors is the edge of something, and readings there float in mid-air.
            let jump = 0.03 * d + 0.01
            guard abs(meters[i + 1] - d) < jump, abs(meters[i + w] - d) < jump else { continue }
            let p = lens * SIMD4((Float(u) - k.cx) / k.fx * d, -(Float(v) - k.cy) / k.fy * d, -d, 1)
            all.append(SIMD3(p.x, p.y, p.z))
            let cell = SIMD3(p.x, p.y, p.z) / Self.voxel
            let x = Int(cell.x.rounded(.down)) + 1 << 20, y = Int(cell.y.rounded(.down)) + 1 << 20,
                z = Int(cell.z.rounded(.down)) + 1 << 20
            guard x >= 0, y >= 0, z >= 0, x < 1 << 21, y < 1 << 21, z < 1 << 21,
                  seen.insert(UInt64(x) << 42 | UInt64(y) << 21 | UInt64(z)).inserted else { continue }
            xyz.append(p.x); xyz.append(p.y); xyz.append(p.z)
            rgb.append(colors[i * 4]); rgb.append(colors[i * 4 + 1]); rgb.append(colors[i * 4 + 2])
            from.append(Int32(path.count))
            low = simd_min(low, SIMD3(p.x, p.y, p.z)); high = simd_max(high, SIMD3(p.x, p.y, p.z))
        } }
        return all
    }

    /// The scan seen from above, with the way walked and where the iPad is now.
    /// The way the iPad faced when DepthPad started is up. Anything well above the iPad (the ceiling) is left out.
    func picture(size requested: Int? = nil) -> CGImage? {
        guard !path.isEmpty else { return nil }
        // With a base scan, and once the iPad has been found in it, show the base and its shadows instead.
        if let based = filling?.picture(size: requested ?? 1024, path: path.map(\.at), here: here, facing: facing) { return based }
        let span = max(high.x - low.x, high.z - low.z, 1)
        let size = requested ?? min(max(Int(span * 100 / 0.9), 256), 2048)
        let scale = Float(size) * 0.9 / span, half = Float(size) / 2
        let mid = SIMD2((low.x + high.x) / 2, (low.z + high.z) / 2)
        let dot = max(1, Int((scale * Self.voxel).rounded(.up)))
        var pixels = [UInt8](repeating: 255, count: size * size * 4)
        for i in 0..<size * size { pixels[i * 4] = 18; pixels[i * 4 + 1] = 18; pixels[i * 4 + 2] = 18 }
        var top = [Float](repeating: -.infinity, count: size * size)
        for n in 0..<xyz.count / 3 {
            let y = xyz[n * 3 + 1]
            guard y < eye + 0.6 else { continue }
            let column = Int(half + (xyz[n * 3] - mid.x) * scale), row = Int(half + (xyz[n * 3 + 2] - mid.y) * scale)
            guard column >= 0, row >= 0, column + dot <= size, row + dot <= size else { continue }
            for r in row..<row + dot { for c in column..<column + dot where y > top[r * size + c] {
                let j = r * size + c
                top[j] = y
                pixels[j * 4] = rgb[n * 3]; pixels[j * 4 + 1] = rgb[n * 3 + 1]; pixels[j * 4 + 2] = rgb[n * 3 + 2]
            } }
        }
        func spot(_ p: SIMD3<Float>) -> CGPoint {  // drawing counts up from the bottom, rows count down from the top
            CGPoint(x: CGFloat(half + (p.x - mid.x) * scale), y: CGFloat(size) - CGFloat(half + (p.z - mid.y) * scale))
        }
        return pixels.withUnsafeMutableBytes { buffer -> CGImage? in
            guard let context = CGContext(data: buffer.baseAddress, width: size, height: size, bitsPerComponent: 8,
                                          bytesPerRow: size * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                          bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
            let line = CGFloat(size) / 160
            context.setLineWidth(line); context.setLineJoin(.round)
            context.setStrokeColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.9))
            context.addLines(between: path.map { spot($0.at) })
            context.strokePath()
            let at = spot(here), ahead = spot(here + simd_normalize(SIMD3(facing.x, 0, facing.z) + SIMD3(0, 0, -1e-6)) * (span / 12))
            context.setStrokeColor(CGColor(red: 0.2, green: 0.6, blue: 1, alpha: 1))
            context.setLineWidth(line * 2)
            context.addLines(between: [at, ahead]); context.strokePath()
            context.setFillColor(CGColor(red: 0.2, green: 0.6, blue: 1, alpha: 1))
            context.fillEllipse(in: CGRect(x: at.x - line * 3, y: at.y - line * 3, width: line * 6, height: line * 6))
            return context.makeImage()
        }
    }

    /// Finishes the folder: points.ply, path.csv, frames.json and map.png beside the frames. Answers with the map.
    /// Everything saved is in meters with z up; x and y are level, and the origin is where the iPad was when DepthPad started.
    func save() throws -> URL {
        let folder = try folder.get()
        do {
            guard !xyz.isEmpty else { throw Walk.Empty() }
            if let trouble { throw trouble }
            let count = xyz.count / 3
            let head = """
            ply
            format binary_little_endian 1.0
            comment meters, z up, origin where the iPad was when DepthPad started
            comment frame is the kept frame a point came from; see frames.json
            element vertex \(count)
            property float x
            property float y
            property float z
            property uchar red
            property uchar green
            property uchar blue
            property int frame
            end_header

            """
            var ply = Data(head.utf8)
            ply.reserveCapacity(ply.count + count * 19)
            for n in 0..<count {
                for value in [xyz[n * 3], -xyz[n * 3 + 2], xyz[n * 3 + 1]] {
                    withUnsafeBytes(of: value.bitPattern.littleEndian) { ply.append(contentsOf: $0) }
                }
                ply.append(contentsOf: rgb[n * 3..<n * 3 + 3])
                withUnsafeBytes(of: from[n].littleEndian) { ply.append(contentsOf: $0) }
            }
            try ply.write(to: folder.appendingPathComponent("points.ply"))
            let walk = "seconds,x,y,z\n" + path.map { String(format: "%.2f,%.3f,%.3f,%.3f\n", $0.seconds, $0.at.x, -$0.at.z, $0.at.y) }.joined()
            try Data(walk.utf8).write(to: folder.appendingPathComponent("path.csv"))
            let about: [String: Any] = [
                "room": "meters; z up, x and y level; origin where the iPad was when DepthPad started",
                "camera": "x right, y up, z toward the viewer, so it looks along -z; camera_to_room is a 4 x 4, row by row",
                "lens": "fx, fy, cx, cy are in depth-map pixels; the photo shows the same view at a larger size",
                "depth": "16-bit PNG, millimeters along the camera's view axis, 0 = no reading",
                "frames": frames,
            ]
            try JSONSerialization.data(withJSONObject: about, options: [.prettyPrinted, .sortedKeys])
                .write(to: folder.appendingPathComponent("frames.json"))
            if let fit = filling?.report {
                try JSONSerialization.data(withJSONObject: fit, options: [.prettyPrinted, .sortedKeys])
                    .write(to: folder.appendingPathComponent("fit.json"))
            }
            let map = folder.appendingPathComponent("map.png")
            guard let image = picture(), let file = CGImageDestinationCreateWithURL(map as CFURL, "public.png" as CFString, 1, nil)
            else { throw CocoaError(.fileWriteUnknown) }
            CGImageDestinationAddImage(file, image, nil)
            guard CGImageDestinationFinalize(file) else { throw CocoaError(.fileWriteUnknown) }
            return map
        } catch let empty as Walk.Empty {
            try? FileManager.default.removeItem(at: folder)  // nothing in it worth keeping
            throw empty
        }
    }
}
