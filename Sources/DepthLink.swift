import CoreGraphics
import Foundation
import ImageIO
import Network

/// A received frame, unpacked for display, measuring and saving.
struct DepthShot {
    let frame: DepthFrame
    let picture: CGImage
    let colored: CGImage
    /// Meters from the camera plane; 0 where the iPad wasn't confident.
    let meters: [Float]

    var width: Int { frame.header.depthWidth }
    var height: Int { frame.header.depthHeight }

    init(_ frame: DepthFrame) throws {
        self.frame = frame
        guard let source = CGImageSourceCreateWithData(frame.jpeg as CFData, nil),
              let picture = CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
        else { throw Wire.Bad() }
        self.picture = picture
        let confidence = [UInt8](frame.confidence)
        meters = frame.depth.withUnsafeBytes { raw in
            raw.bindMemory(to: Float16.self).enumerated().map { i, d in
                confidence[i] > 0 && d.isFinite && d > 0 ? Float(d) : 0
            }
        }
        var pixels = [UInt8](repeating: 255, count: meters.count * 4)
        for (i, d) in meters.enumerated() {
            let (r, g, b) = Self.color(d)
            pixels[i * 4] = r; pixels[i * 4 + 1] = g; pixels[i * 4 + 2] = b
        }
        let w = frame.header.depthWidth, h = frame.header.depthHeight
        guard let provider = CGDataProvider(data: Data(pixels) as CFData),
              let colored = CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4,
                                    space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                    bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                                    provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
        else { throw Wire.Bad() }
        self.colored = colored
    }

    /// Near is red, far (5 m and beyond) is blue, no reading is near-black.
    static let farthest: Float = 5
    static func color(_ d: Float) -> (UInt8, UInt8, UInt8) {
        guard d > 0 else { return (20, 20, 20) }
        let h = min(d / farthest, 1) * 4  // red → yellow → green → cyan → blue
        let f = UInt8((h - h.rounded(.down)) * 255)
        switch Int(h) {
        case 0: return (255, f, 0)
        case 1: return (255 - f, 255, 0)
        case 2: return (0, 255, f)
        case 3: return (0, 255 - f, 255)
        default: return (0, 0, 255)
        }
    }

    /// Position in meters: x right, y up, z toward the camera.
    func point(_ u: Int, _ v: Int) -> SIMD3<Float>? {
        guard (0..<width).contains(u), (0..<height).contains(v), meters[v * width + u] > 0 else { return nil }
        let d = meters[v * width + u], k = frame.header
        return [(Float(u) - k.cx) / k.fx * d, -(Float(v) - k.cy) / k.fy * d, -d]
    }

    /// Straight-line distance from the camera at a place in the picture (0...1 each way).
    func distance(at place: CGPoint) -> Float? {
        point(Int(place.x * CGFloat(width)), Int(place.y * CGFloat(height))).map { ($0 * $0).sum().squareRoot() }
    }

    // MARK: Saving

    /// Writes photo.jpg, depth.png (16-bit, millimeters, 0 = no reading) and points.ply into `folder`.
    func save(to folder: URL) throws {
        try frame.jpeg.write(to: folder.appendingPathComponent("photo.jpg"))
        try writeDepth(to: folder.appendingPathComponent("depth.png"))
        try ply().write(to: folder.appendingPathComponent("points.ply"))
    }

    /// 16-bit PNG, millimeters, 0 = no reading.
    func writeDepth(to url: URL) throws {
        let mm = meters.map { UInt16(min($0 * 1000, 65535)).littleEndian }
        let info = CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue).union(.byteOrder16Little)
        guard let provider = CGDataProvider(data: mm.withUnsafeBytes { Data($0) } as CFData),
              let image = CGImage(width: width, height: height, bitsPerComponent: 16, bitsPerPixel: 16, bytesPerRow: width * 2,
                                  space: CGColorSpace(name: CGColorSpace.linearGray)!, bitmapInfo: info, provider: provider,
                                  decode: nil, shouldInterpolate: false, intent: .defaultIntent),
              let file = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil)
        else { throw CocoaError(.fileWriteUnknown) }
        CGImageDestinationAddImage(file, image, nil)
        guard CGImageDestinationFinalize(file) else { throw CocoaError(.fileWriteUnknown) }
    }

    /// The picture shrunk to the depth map's size: four bytes per point, red, green, blue and one unused.
    func colors() -> [UInt8]? {
        var rgba = [UInt8](repeating: 0, count: width * height * 4)
        let drawn = rgba.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                          bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return false }
            context.draw(picture, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        return drawn ? rgba : nil
    }

    private func ply() throws -> Data {
        guard let rgba = colors() else { throw CocoaError(.fileWriteUnknown) }
        var body = Data(), count = 0
        for v in 0..<height { for u in 0..<width {
            guard let p = point(u, v) else { continue }
            for value in [p.x, p.y, p.z] { withUnsafeBytes(of: value.bitPattern.littleEndian) { body.append(contentsOf: $0) } }
            let i = (v * width + u) * 4
            body.append(contentsOf: rgba[i..<i + 3])
            count += 1
        } }
        let head = """
        ply
        format binary_little_endian 1.0
        comment meters, x right, y up, z toward camera
        element vertex \(count)
        property float x
        property float y
        property float z
        property uchar red
        property uchar green
        property uchar blue
        end_header

        """
        return Data(head.utf8) + body
    }
}

/// Finds iPads running DepthPad and receives their frames. Published state is main-thread only.
final class DepthLink: ObservableObject {
    enum State: Equatable { case off, connecting, live, failed(String) }

    @Published var choosing = false
    @Published private(set) var state: State = .off
    @Published private(set) var pads: [NWBrowser.Result] = []
    @Published private(set) var searchProblem: String?
    @Published private(set) var shot: DepthShot?
    /// Scans made by carrying the iPad around.
    let walk = Walk()

    private let queue = DispatchQueue(label: "maccam.depth")
    private var browser: NWBrowser?
    private var connection: NWConnection?  // main thread
    private var attempt = 0  // main thread
    private var noteSent = 0  // `queue`: the last shadow note this connection was sent

    static func name(_ pad: NWBrowser.Result) -> String {
        if case .service(let name, _, _, _) = pad.endpoint { return name }
        return "iPad"
    }

    func search() {
        guard browser == nil else { return }
        let parameters = NWParameters.tcp
        parameters.includePeerToPeer = true
        let browser = NWBrowser(for: .bonjour(type: Wire.service, domain: nil), using: parameters)
        browser.browseResultsChangedHandler = { [weak self] results, _ in
            self?.pads = results.sorted { Self.name($0) < Self.name($1) }
        }
        browser.stateUpdateHandler = { [weak self] state in
            switch state {
            case .waiting, .failed: self?.searchProblem = "Can't search. Allow MacCam under Privacy & Security > Local Network."
            default: self?.searchProblem = nil
            }
        }
        browser.start(queue: .main)
        self.browser = browser
    }

    func stopSearching() { browser?.cancel(); browser = nil; pads = [] }

    func connect(_ endpoint: NWEndpoint, code: String) {
        disconnect()
        state = .connecting
        let attempt = self.attempt
        queue.async {  // making the key takes a moment, so it stays off the main thread
            let parameters = try? Pairing.parameters(code: code)
            DispatchQueue.main.async {
                guard self.attempt == attempt else { return }
                guard let parameters else { self.state = .failed("That code isn't the right length."); return }
                self.open(endpoint, parameters)
            }
        }
    }

    private func open(_ endpoint: NWEndpoint, _ parameters: NWParameters) {
        let connection = NWConnection(to: endpoint, using: parameters)
        self.connection = connection
        walk.forget()
        var reading = false  // `queue` only; a connection can become ready more than once
        connection.stateUpdateHandler = { [weak self, weak connection] change in
            guard let self, let connection else { return }
            switch change {
            case .ready: if !reading { reading = true; self.receive(connection) }
            case .waiting(.tls), .failed(.tls): self.fail(connection, "The iPad didn't accept that code.")
            case .failed: self.fail(connection, "Lost the connection to the iPad.")
            default: break
            }
        }
        connection.start(queue: queue)
        DispatchQueue.main.asyncAfter(deadline: .now() + 12) { [weak self, weak connection] in
            guard let self, let connection, self.connection === connection, self.state == .connecting else { return }
            self.fail(connection, "The iPad didn't answer. Check the code, and that DepthPad is open.")
        }
    }

    func disconnect() {
        attempt += 1
        connection?.cancel()
        connection = nil
        shot = nil
        state = .off
        walk.finish()
    }

    private func fail(_ connection: NWConnection, _ reason: String) {
        connection.cancel()
        DispatchQueue.main.async {
            guard self.connection === connection else { return }
            self.connection = nil
            self.shot = nil
            self.state = .failed(reason)
            self.walk.finish()  // keep what was scanned before the link dropped
        }
    }

    private func receive(_ connection: NWConnection) {
        read(connection, Wire.prefixLength) { [weak self] prefix in
            guard let self else { return }
            let lengths = try Wire.lengths(prefix)
            self.read(connection, lengths.reduce(0, +)) { [weak self] body in
                let shot = try DepthShot(Wire.decode(body, lengths: lengths))
                self?.walk.offer(shot)
                connection.send(content: self?.walk.ack ?? Data([Wire.idle]), completion: .contentProcessed { _ in })
                if let self, (shot.frame.header.speaks ?? 1) >= 2, let note = self.walk.note(after: self.noteSent) {
                    self.noteSent = note.serial
                    connection.send(content: note.packed, completion: .contentProcessed { _ in })
                }
                DispatchQueue.main.async {
                    guard let self, self.connection === connection else { return }
                    self.shot = shot
                    self.state = .live
                }
                self?.receive(connection)
            }
        }
    }

    private func read(_ connection: NWConnection, _ count: Int, far: Data = Data(), then: @escaping (Data) throws -> Void) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: count - far.count) { [weak self] data, _, done, error in
            guard let self else { return }
            let got = far + (data ?? Data())
            if got.count == count {
                do { try then(got) } catch { self.fail(connection, Wire.Bad().localizedDescription) }
            } else if done || error != nil {
                self.fail(connection, "Lost the connection to the iPad.")
            } else {
                self.read(connection, count, far: got, then: then)
            }
        }
    }
}
