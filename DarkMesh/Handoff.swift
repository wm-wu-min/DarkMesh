import simd

/// Core Motion retains its arbitrary yaw while the camera service is switched.
/// Only geometry can establish the displacement between the two exposures.
struct MotionReference {
    let worldFromIMU: simd_quatf
    let center: SIMD3<Float>

    init(pose: simd_float4x4, attitude: simd_quatf) {
        worldFromIMU = simd_normalize(simd_quatf(pose) * attitude.inverse)
        center = SIMD3(pose[3].x,pose[3].y,pose[3].z)
    }

    func seed(_ attitude: simd_quatf) -> simd_float4x4 {
        var candidate = simd_float4x4(worldFromIMU * attitude)
        candidate.columns.3 = SIMD4(center,1)
        return candidate
    }
}

struct RegistrationCheck {
    private var previous: (transform:simd_float4x4, epoch:Int, time:Double)?

    mutating func verify(world:simd_float4x4, local:simd_float4x4,
                         epoch:Int, time:Double, closeUp:Bool) -> Bool {
        let transform = world * local.inverse
        guard (0...3).allSatisfy({ simd_length_squared(transform[$0]).isFinite }) else {
            previous = nil
            return false
        }
        defer { previous = (transform,epoch,time) }
        guard let old = previous, old.epoch == epoch,
              time-old.time >= 0.10, time-old.time < 2.5 else { return false }
        // Compare at the camera, not at a possibly distant AR world origin.
        let predicted = old.transform * local
        let angle = (simd_quatf(predicted).inverse * simd_quatf(world)).angle
        return min(angle,2*Float.pi-angle) < 0.038 &&
            simd_distance(predicted[3],world[3]) < (closeUp ? 0.022 : 0.04)
    }
}
