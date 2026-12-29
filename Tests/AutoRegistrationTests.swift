import Foundation
import simd

@main
enum AutoRegistrationTests {
    typealias V = SIMD3<Float>

    // Analytic folds and a curved feature, rendered from different pixel grids.
    static func grid(_ w: Int, _ scale: Float, flat: Bool = false, holes: Bool = false) -> DepthGrid {
        var points = [V]()
        let h = 3*w/4
        for j in 0..<h {
            for i in 0..<w {
                if holes && (i*47+j*13)%83 == 0 { points.append(V(repeating:.nan)); continue }
                let x = (Float(i)+0.5)/Float(w)-0.5
                let y = 0.375-(Float(j)+0.5)/Float(w)
                let fold = max(0.1-x,0.66*x,0.6*y+0.095)
                let bump = 0.10*exp(-40*((x-0.25)*(x-0.25)+y*y))
                let d: Float = flat ? 1 : 1.18-fold-bump
                let noise = 0.0008 * sin(Float(i*137+j))
                points.append(V(x,y,-d)*scale+V(0,0,noise))
            }
        }
        return DepthGrid(width:w,height:h,points:points,triangles:[])
    }

    static func main() {
        let rotation = simd_quatf(angle:1.6,axis:simd_normalize(V(1,-2,0.3)))
        let origin = V(1.8,-1.1,2.2)
        var seed = simd_float4x4(rotation)
        for d: Float in [0.36,1.6] {
            let live = grid(192,d,holes:true)
            let ref = grid(d < 1 ? 25 : 84,d).points.map { rotation.act($0)+origin }
            let outliers = (0..<200).map { origin+V(Float($0)*0.01,0,-0.2) }
            for delta: V in [[0.13,-0.06,0.17],[-0.37,0.18,-0.24],[0,0,0]] {
                seed.columns.3 = SIMD4(origin+delta,1)
                let start = Date()
                let match = AutoRegistration.match(grid:live,range:3,reference:ref+outliers,seed:seed)
                let ms = -start.timeIntervalSinceNow*1000
                guard let match else { fatalError("No match at \(d), \(delta)") }
                let error = simd_distance(match.pose[3],SIMD4(origin,1))
                print(String(format:"AutoRegistration synthetic %.2f m, shift %.2f m, error %.4f m, %.1f ms",d,simd_length(delta),error,ms))
                precondition(error < 0.009 && match.overlap > 0.6)
            }
            let flat = grid(96,d,flat:true)
            let wall = flat.points.map { rotation.act($0)+origin }
            precondition(AutoRegistration.match(grid:flat,range:3,reference:wall,seed:seed) == nil)
            precondition(AutoRegistration.match(grid:live,range:3,reference:wall,seed:seed) == nil)
            precondition(AutoRegistration.match(grid:live,range:3,reference:ref.map { $0+V(4,0,0) },seed:seed) == nil)
            precondition(AutoRegistration.match(grid:live,range:0.1,reference:ref,seed:seed) == nil)
            if d < 1 {
                let repeated = ref + ref.map { $0+V(0.45,0,0) }
                precondition(AutoRegistration.match(grid:live,range:3,reference:repeated,seed:seed) == nil)
            }
            // New camera sees structure missing from a partial old scan. The
            // measured IMU rotation may also have a small calibration error.
            let partial = ref.filter { rotation.inverse.act($0-origin).x > -0.28*d }
            var biased = simd_float4x4(rotation * simd_quatf(angle:0.008,axis:[0,1,0]))
            biased.columns.3 = SIMD4(origin+V(-0.1,0.03,0.14),1)
            let aligned = AutoRegistration.match(grid:live,range:3,reference:partial,seed:biased)
            guard let aligned else { fatalError("partial match at \(d)") }
            precondition(simd_distance(aligned.pose[3],SIMD4(origin,1)) < 0.022)
            if d > 1 {
                let dense = grid(560,d).points.map { rotation.act($0)+origin }
                let start = Date()
                let result = AutoRegistration.match(grid:live,range:3,reference:dense,seed:biased)
                print(String(format:"AutoRegistration synthetic %d points, %.1f ms",dense.count,-start.timeIntervalSinceNow*1000))
                precondition(result != nil)
            }
        }
        print("PASS auto registration, IMU seed, mixed resolution, holes, planes, repetition and no overlap")
    }
}
