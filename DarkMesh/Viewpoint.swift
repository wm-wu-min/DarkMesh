import UIKit
import simd

extension SIMD4 where Scalar == Float {
    var xyz: SIMD3<Float> { SIMD3(x,y,z) }
}

struct Orbit {
    var center = SIMD3<Float>.zero
    var distance: Float = 5, yaw: Float = 0, pitch: Float = -0.55
    var rotation: simd_quatf {
        simd_quatf(angle: yaw, axis: [0,1,0]) * simd_quatf(angle: pitch, axis: [1,0,0])
    }
    var view: simd_float4x4 {
        var transform = simd_float4x4(rotation)
        transform.columns.3 = SIMD4(center + rotation.act([0,0,distance]), 1)
        return simd_inverse(transform)
    }
    var eye: SIMD3<Float> { center + rotation.act([0,0,distance]) }
    mutating func turn(_ delta: CGSize, walking: Bool) {
        let previous = eye
        yaw -= Float(delta.width)*0.007
        pitch = max(-1.57,min(1.57,pitch-Float(delta.height)*0.007))
        if walking { center = previous - rotation.act([0,0,distance]) }
    }
    mutating func zoom(_ factor: Float, walking: Bool) {
        guard factor.isFinite, factor > 0 else { return }
        if walking {
            let step = max(-0.4,min(0.4,log(factor))) * min(3,distance)
            center += rotation.act([0,0,-step])
        } else { distance = min(500,max(0.07,distance/factor)) }
    }
    mutating func fit(_ geometry: Geometry, path: [SIMD3<Float>]) -> String {
        var low = SIMD3<Float>(repeating: .infinity), high = -low
        for p in geometry.samples {
            low = simd_min(low,p.position); high = simd_max(high,p.position)
        }
        for p in path where p.x.isFinite {
            low = simd_min(low,p); high = simd_max(high,p)
        }
        guard low.x.isFinite else { self = Orbit(); return "地图为空" }
        center = (low+high)*0.5
        let size = high-low
        distance = max(0.15, simd_length(size)*1.35)
        return String(format: "%.1f × %.1f × %.1f m", size.x,size.y,size.z)
    }
}

// Clip-space Y points up. Rotate from native landscape after projecting,
// using the same aspect-fill crop for color and depth.
func projection(_ lens: Lens, _ aspect: Float, _ orientation: UIInterfaceOrientation) -> (simd_float4x4, SIMD4<Float>) {
    let portrait = orientation.isPortrait
    let a = portrait ? 1/lens.aspect : lens.aspect
    let sx = max(1,a/aspect), sy = max(1,aspect/a)
    let c: Float = portrait ? 0 : (orientation == .landscapeLeft ? -1 : 1)
    let s: Float = portrait ? (orientation == .portrait ? -1 : 1) : 0
    let z: Float = -1000 / (1000 - 0.035)
    let k = simd_float4x4(columns: (
        [2*lens.fx,0,0,0],[0,2*lens.fy,0,0],
        [1-2*lens.cx,2*lens.cy-1,z,-1],[0,0,z*0.035,0]))
    var rot = matrix_identity_float4x4
    rot[0] = [sx*c,sy*s,0,0]
    rot[1] = [-sx*s,sy*c,0,0]
    return (rot*k,[c/sx,s/sy,-s/sx,c/sy])
}

struct SceneState {
    var options = Options(), orbit = Orbit(), lens = Lens()
    var live = Geometry(), memory = Geometry()
    var scannerReturns: [SIMD3<Float>] = []
    var visualCamera:simd_float4x4?
    var livePose:simd_float4x4?
    var localNight = false
    var revision = 0, sequence = 0
    var pose = matrix_identity_float4x4, scanView = matrix_identity_float4x4
    var path: [SIMD3<Float>] = []
    var marks: [SIMD3<Float>] = []
    var reliable = false, firstPerson = false
    var inertialPreview = false, inertialCapture = false
    var canScan:Bool { reliable || inertialCapture }
    var image: CVPixelBuffer?
    var timestamp: Double = 0
}
