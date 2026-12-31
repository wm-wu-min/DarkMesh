import Foundation
import simd

@main enum MapRelockTests {
    typealias V = SIMD3<Float>
    static func fixture(_ depth:Float, flat:Bool = false) -> DepthGrid {
        var points = [V]()
        for y in 0..<96 {
            for x in 0..<128 {
                let u = Float(x-64)/128, v = Float(48-y)/128
                let z:Float = flat ? 1 : 1.2-max(0.1-u,0.7*u,0.6*v+0.1)
                points.append(V(u,v,-z)*depth)
            }
        }
        return DepthGrid(width:128,height:96,points:points,triangles:[])
    }

    static func main() {
        let rotation = simd_quatf(angle:1.25,axis:simd_normalize(V(1,2,-1)))
        let origin = V(7,-1,4)
        var verify = MapRelock()
        for front in [false,true] {
            let depth:Float = front ? 0.42 : 1.65
            let delta:V = front ? [0.025,0.012,-0.015] : [0.08,0.025,-0.04]
            var seed = simd_float4x4(rotation)
            seed[3] = SIMD4(origin-delta,1)
            let grid = fixture(depth)
            var map = [Sample](repeating:Sample(position:[-100,0,0],time:0),count:960_000)
            map += grid.points.map { Sample(position:rotation.act($0)+origin,time:1) }
            map += [Sample](repeating:Sample(position:origin,time:2),count:940_000)
            let start = Date()
            let match = MapRelock.match(grid:grid,range:3,samples:map,seed:seed,front:front)
            guard let match else { fatalError("No match with prior geometry") }
            print(String(format:"MapRelock %d samples, %.1f ms, RMS %.4f, overlap %.2f",map.count,-start.timeIntervalSinceNow*1000,match.rms,match.overlap))
            precondition(verify.verify(match,seed:seed,time:0,front:front,recovering:true) == nil)
            let result = verify.verify(match,seed:seed,time:0.5,front:front,recovering:true)
            precondition(simd_distance(result!,delta) < 0.006)
            precondition(MapRelock.match(grid:fixture(depth,flat:true),range:3,samples:map,seed:seed,front:front) == nil)
        }

        func check(_ x:Float,_ time:Double, overlap:Float = 0.81, rms:Float = 0.01, recovering:Bool = false,
                   improvement: Float = 0.01) -> V? {
            var pose = matrix_identity_float4x4
            pose[3].x = x
            let m = AutoRegistration.Match(pose:pose,rms:rms,overlap:overlap,improvement:improvement)
            return verify.verify(m,seed:matrix_identity_float4x4,time:time,front:false,recovering:recovering)
        }
        precondition(check(0.05,1) == nil && check(0.12,1.4) == nil)
        precondition(check(0.12,4.0) == nil && check(0.12,4.02) == nil)
        precondition(check(0.12,4.5,rms:0.04) == nil && check(0.12,5) == nil)
        precondition(check(0.12,5.4,overlap:0.40) == nil && check(0.12,6) == nil)
        precondition(check(0.12,6.3,recovering:true) == nil && check(0.12,6.8,overlap:0.65,recovering:true) == nil)
        precondition(check(0.4,7.1) == nil && check(0.4,7.5) == nil)
        precondition(check(0.10,8) == nil && check(0.11,8.4) == V(0.11,0,0))
        precondition(check(0.11,9) == nil)
        precondition(verify.verify(nil,seed:matrix_identity_float4x4,time:9.4,front:false,recovering:false) == nil)
        precondition(check(0.11,9.9) == nil)
        precondition(check(0.11,10.4,improvement:0.001) == nil && check(0.11,11,improvement:0) == nil)
        precondition(check(0.006,11.5) == nil && check(-0.006,12) == nil)
        print("PASS revisit correction, dense/old regions, planar rejection and consecutive confidence checks")
    }
}
