import Foundation
import simd

/// Reads the positions out of a binary little-endian PLY file, whatever else each point carries.
enum Ply {
    struct Unreadable: LocalizedError {
        let why: String
        var errorDescription: String? { "That file couldn't be read as a point cloud: \(why)." }
    }

    private static let sizes = ["char": 1, "int8": 1, "uchar": 1, "uint8": 1, "short": 2, "int16": 2, "ushort": 2, "uint16": 2,
                                "int": 4, "int32": 4, "uint": 4, "uint32": 4, "float": 4, "float32": 4, "double": 8, "float64": 8]

    static func points(at url: URL) throws -> [SIMD3<Float>] {
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        guard let end = data.range(of: Data("end_header\n".utf8), in: 0..<min(data.count, 8192)),
              let head = String(data: data[..<end.lowerBound], encoding: .ascii), head.hasPrefix("ply") else { throw Unreadable(why: "it has no PLY header") }
        var count: Int?, stride = 0, offsets: [String: Int] = [:], inVertex = false
        for line in head.split(separator: "\n") {
            let words = line.split(separator: " ").map(String.init)
            if words.first == "format", words.count > 1, words[1] != "binary_little_endian" { throw Unreadable(why: "it is \(words[1]), and only binary little-endian is read") }
            if words.first == "element", words.count == 3 {
                guard count == nil || words[1] != "vertex" else { throw Unreadable(why: "it has two lists of points") }
                inVertex = words[1] == "vertex"
                if inVertex { count = Int(words[2]) } else if count == nil { throw Unreadable(why: "its points don't come first") }
            } else if words.first == "property", inVertex {
                guard words.count == 3, let size = sizes[words[1]] else { throw Unreadable(why: "it has a kind of value this doesn't know") }
                if ["x", "y", "z"].contains(words[2]) {
                    guard size == 4, words[1].hasPrefix("float") else { throw Unreadable(why: "its positions aren't 32-bit numbers") }
                    offsets[words[2]] = stride
                }
                stride += size
            }
        }
        guard let count, count >= 0, let x = offsets["x"], let y = offsets["y"], let z = offsets["z"], stride > 0 else { throw Unreadable(why: "it has no x, y and z") }
        let start = end.upperBound
        guard count <= (data.count - start) / stride else { throw Unreadable(why: "it is shorter than it says") }
        var points = [SIMD3<Float>](repeating: .zero, count: count)
        data.withUnsafeBytes { raw in
            for i in 0..<count {
                let at = start + i * stride
                points[i] = SIMD3(raw.loadUnaligned(fromByteOffset: at + x, as: Float.self),
                                  raw.loadUnaligned(fromByteOffset: at + y, as: Float.self),
                                  raw.loadUnaligned(fromByteOffset: at + z, as: Float.self))
            }
        }
        return points.filter { abs($0.x) < 1e4 && abs($0.y) < 1e4 && abs($0.z) < 1e4 }  // drops anything not a sensible place
    }
}
