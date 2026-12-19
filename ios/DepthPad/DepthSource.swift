import ARKit
import CoreImage
import UIKit

#if targetEnvironment(simulator)
/// The simulator has no depth camera: send a made-up one, carried in a slow circle around an empty room
/// 4 m wide, 2.5 m high and 5 m long, turning and tilting as it goes.
final class DepthSource: NSObject {
    static let supported = true
    static let low = SIMD3<Float>(-2, -1.2, -2.5), high = SIMD3<Float>(2, 1.3, 2.5)
    var onLost: ((Bool) -> Void)?
    private let sender: Sender
    private var timer: DispatchSourceTimer?
    private let world = Int.random(in: 1..<1_000_000)
    private let began = Date()
    private let w = 256, h = 192, f: Float = 210
    init(sender: Sender) { self.sender = sender }

    private lazy var jpeg: Data = {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: CGSize(width: 1024, height: 768), format: format).image { c in
            UIColor.lightGray.setFill(); c.fill(CGRect(x: 0, y: 0, width: 1024, height: 768))
            UIColor.red.setFill(); c.fill(CGRect(x: 256, y: 192, width: 256, height: 384))
        }.jpegData(compressionQuality: 0.8)!
    }()

    private func frame() -> DepthFrame {
        let t = Float(Date().timeIntervalSince(began))
        let around = t * 2 * .pi / 12, yaw = t * 2 * .pi / 8, pitch = 0.5 * sin(t * 2 * .pi / 5)
        let at = SIMD3<Float>(0.6 * sin(around), 0, 0.6 * (1 - cos(around)))
        let turn = simd_float3x3(simd_quatf(angle: yaw, axis: [0, 1, 0]) * simd_quatf(angle: pitch, axis: [1, 0, 0]))
        var depth = [Float16](repeating: 0, count: w * h), confidence = [UInt8](repeating: 2, count: w * h)
        for v in 0..<h { for u in 0..<w {
            // A ray whose z is -1 in the camera reaches a wall after exactly "depth" steps.
            let ray = turn * SIMD3((Float(u) - 128) / f, -(Float(v) - 96) / f, -1)
            var steps = Float.infinity
            for axis in 0..<3 where ray[axis] != 0 {
                steps = min(steps, ((ray[axis] > 0 ? Self.high[axis] : Self.low[axis]) - at[axis]) / ray[axis])
            }
            depth[v * w + u] = Float16(steps)
            if u >= 240 { confidence[v * w + u] = 0 }
        } }
        let pose = simd_float4x4(SIMD4(turn.columns.0, 0), SIMD4(turn.columns.1, 0), SIMD4(turn.columns.2, 0), SIMD4(at, 1))
        return DepthFrame(
            header: .init(depthWidth: w, depthHeight: h, fx: f, fy: f, cx: 128, cy: 96, simulated: true,
                          pose: (0..<4).flatMap { c in (0..<4).map { pose[c][$0] } }, tracking: 2, world: world),
            jpeg: jpeg, depth: depth.withUnsafeBytes { Data($0) }, confidence: Data(confidence))
    }

    func start() {
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "depthpad.sim"))
        timer.schedule(deadline: .now(), repeating: 1.0 / 15)
        timer.setEventHandler { [weak self] in guard let self else { return }; self.sender.offer { self.frame() } }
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
    /// Called when the iPad loses or regains track of where it is.
    var onLost: ((Bool) -> Void)?
    private var world = 0  // frames queue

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
        // Start tracking from scratch each time, and say so: positions from before a pause can't be trusted.
        session.delegateQueue?.async { self.world = Int.random(in: 1..<1_000_000) }
        session.run(configuration, options: [.resetTracking, .removeExistingAnchors])
    }
    func stop() { session.pause() }

    func session(_ session: ARSession, didUpdate frame: ARFrame) {
        guard let scene = frame.sceneDepth else { return }
        sender.offer { try self.pack(frame, scene) }
    }

    func session(_ session: ARSession, cameraDidChangeTrackingState camera: ARCamera) {
        let lost = camera.trackingState != .normal
        DispatchQueue.main.async { self.onLost?(lost) }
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
        // The camera's place in the room. Its axes match the picture: x right, y up, z toward the viewer.
        let pose = frame.camera.transform
        let tracking: Int
        switch frame.camera.trackingState {
        case .normal: tracking = 2
        case .limited: tracking = 1
        default: tracking = 0
        }
        return DepthFrame(
            header: .init(depthWidth: width, depthHeight: height, fx: k[0][0] * sx, fy: k[1][1] * sy,
                          cx: k[2][0] * sx, cy: k[2][1] * sy, simulated: false,
                          pose: (0..<4).flatMap { c in (0..<4).map { pose[c][$0] } }, tracking: tracking, world: world),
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
