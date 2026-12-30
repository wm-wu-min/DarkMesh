import simd

/// A single frame of display history. Never writes back into the measured grid.
/// Gather the previous depths from the projection of each current return. The
/// correction moves that return only along its own ray and cannot fill a hole.
struct StableDepth {
    private var history = [SIMD3<Float>]()
    private var width = 0
    private var previousPose = matrix_identity_float4x4
    private var intrinsics = SIMD4<Float>.zero
    private var stamp = -Double.infinity

    mutating func filter(_ grid: DepthGrid, pose: simd_float4x4, time: Double,
                         strength: Float, reliable: Bool) -> [SIMD3<Float>] {
        let w = grid.width, h = grid.height
        guard reliable, strength > 0, strength.isFinite, time.isFinite,
              w >= 3, h >= 3, grid.points.count / w == h, grid.points.count % w == 0,
              let k = grid.intrinsics, k.x > 0, k.y > 0, simd_length_squared(k).isFinite,
              (0...3).allSatisfy({ simd_length_squared(pose[$0]).isFinite }) else {
            history = []
            return grid.points
        }

        var output = grid.points
        let dt = time-stamp
        defer {
            history = output
            previousPose = pose
            intrinsics = k
            width = w
            stamp = time
        }
        guard dt > 0, dt < 0.12, width == w, history.count == output.count else { return output }
        let relative = previousPose.inverse * pose
        let trace = relative[0].x + relative[1].y + relative[2].z
        guard trace > 2.88, simd_distance_squared(relative[3],SIMD4(0,0,0,1)) < 0.04 else {
            return output
        }

        // Bound persistence when the device throttles or drops a frame.
        let gain = min(0.85,strength) * min(1,Float(0.040/dt))
        let prev = intrinsics
        for y in 1..<(h-1) {
            for x in 1..<(w-1) {
                let i = y*w+x
                let p = grid.points[i]
                let d = -p.z
                guard d > 0.08, d.isFinite else { continue }
                let tolerance = min(0.08, 0.003 + d*0.018)
                // Keep silhouettes and the rim of missing depth instantaneous.
                guard abs(grid.points[i-1].z-p.z) < tolerance,
                      abs(grid.points[i+1].z-p.z) < tolerance,
                      abs(grid.points[i-w].z-p.z) < tolerance,
                      abs(grid.points[i+w].z-p.z) < tolerance else { continue }
                let q = relative * SIMD4(p,1)
                let expected = -q.z
                let rayZ = expected + relative[3].z
                guard expected > 0.08, rayZ > d*0.7 else { continue }
                let u = prev.x*q.x/expected + prev.z
                let v = prev.w - prev.y*q.y/expected
                guard u >= 0, u < Float(w-1), v >= 0, v < Float(h-1) else { continue }
                let j = Int(v)*w+Int(u)
                let a = -history[j].z, b = -history[j+1].z
                let c = -history[j+w].z, e = -history[j+w+1].z
                guard abs(a-expected) < tolerance, abs(b-expected) < tolerance,
                      abs(c-expected) < tolerance, abs(e-expected) < tolerance else { continue }
                let dx = u-Float(Int(u)), dy = v-Float(Int(v))
                let top = a+(b-a)*dx, bottom = c+(e-c)*dx
                let delta = (top+(bottom-top)*dy) - expected
                let ratio = delta / tolerance
                let weight = gain*(1-ratio*ratio)
                output[i] = p * (1+weight*delta/rayZ)
            }
        }
        return output
    }
}
