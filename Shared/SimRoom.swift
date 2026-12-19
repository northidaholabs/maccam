import simd

/// A made-up room for trying things without a scanner or an iPad's depth camera: 4 m by 5 m, 2.5 m high,
/// with a pillar in one corner and a desk near another so it isn't the same turned half way round.
/// Meters, z up. Used by DepthPad in the simulator and by the tests.
enum SimRoom {
    static let low = SIMD3<Float>(-2, -2.5, -1.2), high = SIMD3<Float>(2, 2.5, 1.3)
    static let pillar = (low: SIMD3<Float>(1.4, 1.9, -1.2), high: SIMD3<Float>(2, 2.5, 1.3))
    static let desk = (low: SIMD3<Float>(-1.8, 0.8, -1.2), high: SIMD3<Float>(-0.6, 1.6, -0.4))

    /// How far a ray from inside the room travels before it meets something, in multiples of `along`.
    static func reach(from eye: SIMD3<Float>, along ray: SIMD3<Float>) -> Float {
        var steps = Float.infinity
        for axis in 0..<3 where ray[axis] != 0 {  // the walls, floor and ceiling, from inside
            steps = min(steps, ((ray[axis] > 0 ? high[axis] : low[axis]) - eye[axis]) / ray[axis])
        }
        for box in [pillar, desk] {  // the things standing in it, from outside
            var enter = -Float.infinity, leave = Float.infinity
            for axis in 0..<3 {
                if ray[axis] == 0 {
                    if eye[axis] < box.low[axis] || eye[axis] > box.high[axis] { enter = .infinity }
                    continue
                }
                let a = (box.low[axis] - eye[axis]) / ray[axis], b = (box.high[axis] - eye[axis]) / ray[axis]
                enter = max(enter, min(a, b)); leave = min(leave, max(a, b))
            }
            if enter > 0, enter <= leave { steps = min(steps, enter) }
        }
        return steps
    }
}
