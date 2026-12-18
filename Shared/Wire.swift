import CommonCrypto
import Foundation
import Network
import Security

/// One picture with its matching depth map, as sent from the iPad to the Mac.
struct DepthFrame {
    struct Header: Codable {
        var depthWidth: Int
        var depthHeight: Int
        /// Lens geometry in depth-map pixels.
        var fx: Float, fy: Float, cx: Float, cy: Float
        var simulated: Bool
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
    static let ack = Data([1])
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
        let raw = try (body.suffix(lengths[2]) as NSData).decompressed(using: .lzfse) as Data
        guard (1...2048).contains(header.depthWidth), (1...2048).contains(header.depthHeight),
              header.fx > 0, header.fy > 0 else { throw Bad() }
        let count = header.depthWidth * header.depthHeight
        guard raw.count == count * 3 else { throw Bad() }
        return DepthFrame(header: header, jpeg: jpeg, depth: raw.subdata(in: 0..<count * 2),
                          confidence: raw.subdata(in: count * 2..<count * 3))
    }
}

/// The pairing code shown on the iPad. Both ends turn it into the encryption key,
/// so only a Mac that knows the code can connect, and the video is never sent in the clear.
enum Pairing {
    private static let alphabet = Array("ABCDEFGHJKLMNPQRSTUVWXYZ23456789")
    static let length = 10

    static func newCode() -> String { String((0..<length).map { _ in alphabet.randomElement()! }) }
    static func clean(_ text: String) -> String { String(text.uppercased().filter { alphabet.contains($0) }) }
    static func pretty(_ code: String) -> String { "\(code.prefix(5))-\(code.dropFirst(5))" }

    static func parameters(code: String) -> NWParameters {
        let salt = Array("maccam-depth-v1".utf8)
        var key = [UInt8](repeating: 0, count: 32)
        CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2), code, code.utf8.count, salt, salt.count,
                             CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256), 300_000, &key, key.count)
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
