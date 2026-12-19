import CommonCrypto
import Compression
import Foundation
import Network
import Security
import simd

/// One picture with its matching depth map, as sent from the iPad to the Mac.
struct DepthFrame {
    struct Header: Codable {
        var depthWidth: Int
        var depthHeight: Int
        /// Lens geometry in depth-map pixels.
        var fx: Float, fy: Float, cx: Float, cy: Float
        var simulated: Bool
        /// Where the iPad's camera is in the room: 16 numbers, a 4×4 camera-to-room matrix, column by column.
        /// Camera axes are x right, y up, z toward the viewer; the room's y is up and its units are meters.
        var pose: [Float]? = nil
        /// How sure the iPad is of that: 0 not at all, 1 unsure, 2 good.
        var tracking: Int? = nil
        /// Changes whenever the iPad starts tracking afresh, because positions before and after don't line up.
        var world: Int? = nil
        /// Goes up by one each time the walk-around button on the iPad is pressed.
        var ask: Int? = nil
        /// What the sender understands of the Mac's answers: 2 means shadow notes as well as the one-byte answers,
        /// 3 means status and map messages too.
        var speaks: Int? = nil
    }

    var header: Header
    var jpeg: Data
    /// Float16 meters from the camera plane, row by row.
    var depth: Data
    /// One byte per point: 0 low, 1 medium, 2 high.
    var confidence: Data
}

/// Message layout: three big-endian UInt32 lengths, then JSON header, JPEG, compressed depth + confidence.
enum Wire {
    static let service = "_maccam._tcp"
    static let prefixLength = 12
    /// After each frame the Mac answers with one byte, which also says whether a walk-around scan is on.
    static let idle: UInt8 = 1, walking: UInt8 = 2
    /// Between those answers the Mac may send a shadow note: this byte, a big-endian UInt32 length, then that many bytes.
    static let note: UInt8 = 3
    /// Sent the same way to an iPad that speaks 3: what the Mac is working from and how the last scan ended (JSON, `PadStatus`),
    /// and the Mac's map of the scan so far (a JPEG; empty to clear it).
    static let status: UInt8 = 4, map: UInt8 = 5
    static let noteLimit = 200_000

    static func framed(_ kind: UInt8, _ body: Data) -> Data {
        var out = Data([kind])
        withUnsafeBytes(of: UInt32(body.count).bigEndian) { out.append(contentsOf: $0) }
        return out + body
    }
    private static let limits = [4_096, 16_000_000, 8_000_000]

    struct Bad: LocalizedError { var errorDescription: String? { "The iPad sent something MacCam couldn't read." } }

    static func encode(_ frame: DepthFrame) throws -> Data {
        let parts = [try JSONEncoder().encode(frame.header), frame.jpeg,
                     try ((frame.depth + frame.confidence) as NSData).compressed(using: .lzfse) as Data]
        var out = Data()
        for part in parts { withUnsafeBytes(of: UInt32(part.count).bigEndian) { out.append(contentsOf: $0) } }
        for part in parts { out.append(part) }
        return out
    }

    static func lengths(_ prefix: Data) throws -> [Int] {
        let bytes = [UInt8](prefix)
        guard bytes.count == prefixLength else { throw Bad() }
        let lengths = (0..<3).map { i in bytes[i * 4..<i * 4 + 4].reduce(0) { $0 << 8 | Int($1) } }
        guard zip(lengths, limits).allSatisfy({ $0 > 0 && $0 <= $1 }) else { throw Bad() }
        return lengths
    }

    static func decode(_ body: Data, lengths: [Int]) throws -> DepthFrame {
        guard body.count == lengths.reduce(0, +) else { throw Bad() }
        let body = Data(body)
        let header = try JSONDecoder().decode(DepthFrame.Header.self, from: body.prefix(lengths[0]))
        let jpeg = body.subdata(in: lengths[0]..<lengths[0] + lengths[1])
        guard (1...2048).contains(header.depthWidth), (1...2048).contains(header.depthHeight),
              [header.fx, header.fy, header.cx, header.cy].allSatisfy({ $0.isFinite && abs($0) < 1e6 }),
              header.fx > 0.01, header.fy > 0.01,
              header.pose.map({ $0.count == 16 && $0.allSatisfy { $0.isFinite && abs($0) < 1e5 } }) ?? true
        else { throw Bad() }
        let count = header.depthWidth * header.depthHeight
        // Unpack into a buffer of exactly the size the header promises (plus one byte to catch excess),
        // so a small hostile message can't expand into a huge one.
        let packed = body.suffix(lengths[2])
        var raw = Data(count: count * 3 + 1)
        let size = raw.withUnsafeMutableBytes { out in
            packed.withUnsafeBytes { input in
                compression_decode_buffer(out.bindMemory(to: UInt8.self).baseAddress!, count * 3 + 1,
                                          input.bindMemory(to: UInt8.self).baseAddress!, packed.count, nil, COMPRESSION_LZFSE)
            }
        }
        guard size == count * 3 else { throw Bad() }
        raw.removeLast()
        return DepthFrame(header: header, jpeg: jpeg, depth: raw.subdata(in: 0..<count * 2),
                          confidence: raw.subdata(in: count * 2..<count * 3))
    }
}

/// What the person holding the iPad needs to know about the Mac, which may be in another room.
struct PadStatus: Codable, Equatable {
    /// The tripod scan walk-around scans will fill in, if one is loaded.
    var base: String?
    /// How the last walk-around scan ended, in words, until the next one starts.
    var saved: String?
}

/// What the Mac tells the iPad while a walk-around scan is filling in a tripod scan:
/// how it is going, and where the tripod scan's shadows are still open, in the iPad's own frame.
struct ShadowNote: Equatable {
    enum State: UInt8 { case off = 0, finding = 1, filling = 2, stray = 3 }
    static let most = 6000

    var state: State
    /// 0...100
    var filled: UInt8
    /// Meters, in the frame the iPad's positions are in (y up).
    var places: [SIMD3<Float>]

    /// Packed: state, percent, a little-endian UInt16 count, then x, y, z per place as little-endian Int16 centimeters.
    func packed() -> Data? {
        let places = places.prefix(Self.most)
        var raw = Data([state.rawValue, min(filled, 100)])
        withUnsafeBytes(of: UInt16(places.count).littleEndian) { raw.append(contentsOf: $0) }
        for p in places { for v in [p.x, p.y, p.z] {
            withUnsafeBytes(of: Int16(max(-32000, min(32000, (v * 100).rounded()))).littleEndian) { raw.append(contentsOf: $0) }
        } }
        guard let body = try? (raw as NSData).compressed(using: .lzfse) as Data else { return nil }
        return Wire.framed(Wire.note, body)
    }

    /// Reads the bytes after the marker and length. Unpacks into a buffer no bigger than the largest honest note.
    init?(body: Data) {
        let limit = 4 + Self.most * 6
        var raw = [UInt8](repeating: 0, count: limit + 1)
        let size = body.withUnsafeBytes { input in
            compression_decode_buffer(&raw, limit + 1, input.bindMemory(to: UInt8.self).baseAddress!, body.count, nil, COMPRESSION_LZFSE)
        }
        guard !body.isEmpty, size >= 4, size <= limit, let state = State(rawValue: raw[0]) else { return nil }
        let count = Int(raw[2]) | Int(raw[3]) << 8
        guard size == 4 + count * 6 else { return nil }
        self.state = state
        filled = min(raw[1], 100)
        places = (0..<count).map { i in
            func value(_ k: Int) -> Float { Float(Int16(bitPattern: UInt16(raw[4 + i * 6 + k * 2]) | UInt16(raw[5 + i * 6 + k * 2]) << 8)) / 100 }
            return SIMD3(value(0), value(1), value(2))
        }
    }

    init(state: State, filled: UInt8 = 0, places: [SIMD3<Float>] = []) { self.state = state; self.filled = filled; self.places = places }
}

/// The pairing code shown on the iPad. Both ends turn it into the encryption key,
/// so only a Mac that knows the code can connect, and the video is never sent in the clear.
enum Pairing {
    private static let alphabet = Array("ABCDEFGHJKLMNPQRSTUVWXYZ23456789")
    static let length = 10

    static func newCode() -> String { String((0..<length).map { _ in alphabet.randomElement()! }) }
    static func clean(_ text: String) -> String { String(text.uppercased().filter { alphabet.contains($0) }) }
    static func pretty(_ code: String) -> String { "\(code.prefix(5))-\(code.dropFirst(5))" }

    struct NoKey: Error {}

    /// Slow on purpose (it makes guessing the code expensive): call it off the main thread.
    static func parameters(code: String) throws -> NWParameters {
        let salt = Array("maccam-depth-v1".utf8)
        var key = [UInt8](repeating: 0, count: 32)
        guard code.count == length,
              CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2), code, code.utf8.count, salt, salt.count,
                                   CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256), 300_000, &key, key.count) == kCCSuccess
        else { throw NoKey() }
        let tls = NWProtocolTLS.Options()
        let options = tls.securityProtocolOptions
        sec_protocol_options_add_pre_shared_key(options, data(key), data(Array("maccam".utf8)))
        sec_protocol_options_append_tls_ciphersuite(
            options, tls_ciphersuite_t(rawValue: UInt16(TLS_PSK_WITH_AES_128_GCM_SHA256))!)
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 5
        let parameters = NWParameters(tls: tls, tcp: tcp)
        parameters.includePeerToPeer = true  // works device to device, without a shared network
        return parameters
    }

    private static func data(_ bytes: [UInt8]) -> __DispatchData {
        bytes.withUnsafeBytes { DispatchData(bytes: $0) } as __DispatchData
    }
}
