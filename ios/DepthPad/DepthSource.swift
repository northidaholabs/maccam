import ARKit
import CoreImage
import UIKit

#if targetEnvironment(simulator)
/// The simulator has no depth camera: send a made-up scene, a red box 1 m away in front of a wall at 3 m.
final class DepthSource: NSObject {
    static let supported = true
    private let sender: Sender
    private var timer: DispatchSourceTimer?
    init(sender: Sender) { self.sender = sender }

    private lazy var frame: DepthFrame = {
        let w = 256, h = 192
        var depth = [Float16](repeating: 3, count: w * h), confidence = [UInt8](repeating: 2, count: w * h)
        for v in 0..<h { for u in 0..<w {
            if (64..<128).contains(u), (48..<144).contains(v) { depth[v * w + u] = 1 }
            if u >= 240 { confidence[v * w + u] = 0 }
        } }
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let image = UIGraphicsImageRenderer(size: CGSize(width: 1024, height: 768), format: format).image { c in
            UIColor.lightGray.setFill(); c.fill(CGRect(x: 0, y: 0, width: 1024, height: 768))
            UIColor.red.setFill(); c.fill(CGRect(x: 256, y: 192, width: 256, height: 384))
        }
        return DepthFrame(header: .init(depthWidth: w, depthHeight: h, fx: 210, fy: 210, cx: 128, cy: 96, simulated: true),
                          jpeg: image.jpegData(compressionQuality: 0.8)!,
                          depth: depth.withUnsafeBytes { Data($0) }, confidence: Data(confidence))
    }()

    func start() {
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "depthpad.sim"))
        timer.schedule(deadline: .now(), repeating: 1.0 / 15)
        timer.setEventHandler { [weak self] in guard let self else { return }; self.sender.offer { self.frame } }
        timer.resume()
        self.timer = timer
    }
    func stop() { timer?.cancel(); timer = nil }
}
#else
final class DepthSource: NSObject, ARSessionDelegate {
    static var supported: Bool { ARWorldTrackingConfiguration.supportsFrameSemantics(.sceneDepth) }
    let session = ARSession()
    private let sender: Sender
    private let context = CIContext()

    init(sender: Sender) {
        self.sender = sender
        super.init()
        session.delegateQueue = DispatchQueue(label: "depthpad.frames")
        session.delegate = self
    }

    func start() {
        guard Self.supported else { return }
        let configuration = ARWorldTrackingConfiguration()
        configuration.frameSemantics = .sceneDepth
        session.run(configuration)
    }
    func stop() { session.pause() }

    func session(_ session: ARSession, didUpdate frame: ARFrame) {
        guard let scene = frame.sceneDepth else { return }
        sender.offer { try self.pack(frame, scene) }
    }

    private func pack(_ frame: ARFrame, _ scene: ARDepthData) throws -> DepthFrame {
        let image = CIImage(cvPixelBuffer: frame.capturedImage)
        guard let jpeg = context.jpegRepresentation(
            of: image, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!,
            options: [kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: 0.7]),
            CVPixelBufferGetPixelFormatType(scene.depthMap) == kCVPixelFormatType_DepthFloat32 else { throw Wire.Bad() }
        let width = CVPixelBufferGetWidth(scene.depthMap), height = CVPixelBufferGetHeight(scene.depthMap)
        let meters: [Float] = Self.rows(scene.depthMap)
        let depth = meters.map { $0.isFinite ? Float16($0) : 0 }
        let confidence: [UInt8] = scene.confidenceMap.map { Self.rows($0) } ?? Array(repeating: 2, count: meters.count)
        // ARKit describes the lens in full-picture pixels; convert to depth-map pixels.
        let k = frame.camera.intrinsics, size = frame.camera.imageResolution
        let sx = Float(width) / Float(size.width), sy = Float(height) / Float(size.height)
        return DepthFrame(
            header: .init(depthWidth: width, depthHeight: height, fx: k[0][0] * sx, fy: k[1][1] * sy,
                          cx: k[2][0] * sx, cy: k[2][1] * sy, simulated: false),
            jpeg: jpeg, depth: depth.withUnsafeBytes { Data($0) }, confidence: Data(confidence))
    }

    /// Copies a pixel buffer without its row padding.
    private static func rows<T>(_ buffer: CVPixelBuffer) -> [T] {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let width = CVPixelBufferGetWidth(buffer), stride = CVPixelBufferGetBytesPerRow(buffer)
        let base = CVPixelBufferGetBaseAddress(buffer)!
        return (0..<CVPixelBufferGetHeight(buffer)).flatMap { y in
            UnsafeBufferPointer(start: (base + y * stride).assumingMemoryBound(to: T.self), count: width)
        }
    }
}
#endif
