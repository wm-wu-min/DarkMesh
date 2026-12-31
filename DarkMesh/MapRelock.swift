import simd

/// Local revisit matching. Only the background search touches the captured
/// samples. The capture queue verifies consecutive corrections in world axes.
struct MapRelock {
    private typealias V = SIMD3<Float>
    private var pending: (delta: V, time: Double, front: Bool, recovering: Bool)?

    static func match(grid: DepthGrid, range: Float, samples: [Sample],
                      seed: simd_float4x4, front: Bool) -> AutoRegistration.Match? {
        guard range.isFinite, range > 0.08, samples.count >= 96,
              (0..<4).allSatisfy({ simd_length_squared(seed[$0]).isFinite }) else { return nil }
        let origin = V(seed[3].x,seed[3].y,seed[3].z)
        let axes = simd_float3x3((0..<3).map { V(seed[$0].x,seed[$0].y,seed[$0].z) })
        guard abs(simd_determinant(axes)-1) < 0.01 else { return nil }
        let limit = min(3.2,range)
        var lower = V(repeating:.infinity), upper = -lower, valid = 0
        for point in grid.points where point.z < -0.08 && -point.z <= limit && simd_length_squared(point) < 25 {
            let relative = axes*point
            lower = simd_min(lower,relative)
            upper = simd_max(upper,relative)
            valid += 1
        }
        guard valid >= 96 else { return nil }
        // Include competing locations within the registration search radius,
        // even when only the closer one would pass the final movement gate.
        lower -= 0.68
        upper += 0.68
        // A bounded spatial hash reservoir samples *all* acquisition times.
        // A voxel competes once by deterministic hash rank, so dense recent
        // scans cannot crowd out more distant or earlier parts of the view.
        let slots = 32768
        var ranks = [UInt64](repeating:.max,count:slots)
        var points = [V](repeating:.zero,count:slots)
        let scale: Float = front ? 125 : 64
        for sample in samples {
            let q = sample.position-origin
            guard all(q .>= lower), all(q .<= upper), simd_length_squared(q) < 48 else { continue }
            let c = SIMD3<Int32>(floor(q*scale))
            var h = UInt64(truncatingIfNeeded:c.x) &* 0x9e3779b97f4a7c15
            h ^= UInt64(truncatingIfNeeded:c.y) &* 0xbf58476d1ce4e5b9
            h ^= UInt64(truncatingIfNeeded:c.z) &* 0x94d049bb133111eb
            h = (h ^ (h >> 30)) &* 0xbf58476d1ce4e5b9
            h ^= h >> 31
            let index = Int(h & UInt64(slots-1))
            if h < ranks[index] {
                ranks[index] = h
                points[index] = sample.position
            }
        }
        var local = [V]()
        local.reserveCapacity(slots)
        for i in ranks.indices where ranks[i] != .max { local.append(points[i]) }
        guard local.count >= 96 else { return nil }
        return AutoRegistration.match(grid:grid,range:limit,reference:local,seed:seed,compareSeed:true)
    }

    mutating func verify(_ match: AutoRegistration.Match?, seed: simd_float4x4,
                         time: Double, front: Bool, recovering: Bool) -> SIMD3<Float>? {
        let previous = pending
        pending = nil
        let rmsLimit: Float = front ? (recovering ? 0.009 : 0.012) : (recovering ? 0.020 : 0.025)
        let distanceLimit: Float = front ? (recovering ? 0.075 : 0.04) : (recovering ? 0.17 : 0.12)
        guard let match, time.isFinite,
              match.overlap >= 0.72, match.overlap <= 1,
              recovering || match.improvement >= (front ? 0.0012 : 0.003),
              match.rms >= 0, match.rms <= rmsLimit,
              (0..<3).allSatisfy({ simd_distance_squared(seed[$0],match.pose[$0]) < 1e-6 }) else { return nil }
        let shift = match.pose[3]-seed[3]
        let delta = V(shift.x,shift.y,shift.z)
        guard abs(shift.w) < 0.0001, simd_length(delta) <= distanceLimit else { return nil }
        let tolerance: Float = front ? (recovering ? 0.009 : 0.005) : (recovering ? 0.020 : 0.014)
        guard let previous, previous.front == front, previous.recovering == recovering,
              time-previous.time >= 0.06, time-previous.time <= 2.5,
              simd_distance(delta,previous.delta) < tolerance,
              recovering || simd_dot(delta,previous.delta) > 0.85 * simd_length(delta) * simd_length(previous.delta) else {
            pending = (delta,time,front,recovering)
            return nil
        }
        return delta
    }
}
