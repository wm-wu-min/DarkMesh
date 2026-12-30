import simd
import Foundation

@main enum StableDepthTests {
    static func grid(_ d: Float, w: Int = 9, h: Int = 7) -> DepthGrid {
        let fx = Float(w), fy = Float(h), cx = Float(w-1)/2, cy = Float(h-1)/2
        var points = [SIMD3<Float>]()
        for y in 0..<h {
            for x in 0..<w {
                points.append(SIMD3((Float(x)-cx)*d/fx,(cy-Float(y))*d/fy,-d))
            }
        }
        return DepthGrid(width:w,height:h,points:points,triangles:[],intrinsics:[fx,fy,cx,cy])
    }

    static func main() {
        var filter = StableDepth()
        let id = matrix_identity_float4x4, center = 31
        func frame(_ g: DepthGrid, _ time: Double, pose: simd_float4x4 = matrix_identity_float4x4,
                   strength: Float = 0.7, reliable: Bool = true) -> [SIMD3<Float>] {
            filter.filter(g,pose:pose,time:time,strength:strength,reliable:reliable)
        }
        let a = grid(1), b = grid(1.006)
        precondition(frame(a,1) == a.points)
        let smoothed = frame(b,1.03)
        precondition(-smoothed[center].z > 1 && -smoothed[center].z < 1.003)
        precondition(abs(smoothed[center+1].x/smoothed[center+1].z + 1/9) < 0.000001)
        precondition(b.points[center].z == -1.006)
        var missing = b
        missing.points[center] = .init(repeating:.nan)
        let discontinuous = frame(missing,1.06)
        precondition(discontinuous[center].z.isNaN && discontinuous[center+1] == b.points[center+1])
        precondition(frame(a,1.09)[center] == a.points[center])
        let occluder = grid(0.5)
        precondition(frame(occluder,1.12) == occluder.points && frame(a,1.15) == a.points)
        precondition(frame(b,1.18,reliable:false) == b.points && frame(a,1.21) == a.points)
        precondition(frame(b,1.24,strength:0) == b.points && frame(a,1.27) == a.points)
        precondition(frame(b,2) == b.points && frame(a,1.99) == a.points)
        var moved = id
        moved[3].z = -0.08
        let shifted = frame(grid(0.924),2.02,pose:moved)
        precondition(-shifted[center].z < 0.922 && -shifted[center].z > 0.920)
        moved[3].x = 0.5
        precondition(frame(grid(0.922),2.05,pose:moved) == grid(0.922).points)
        var edge = a
        edge.points[center].z = -0.94
        _ = frame(a,3)
        precondition(frame(edge,3.03)[center] == edge.points[center])
        // Shift the center ray onto a distinct region in the previous frame.
        var patch = grid(0.7)
        for i in patch.points.indices where i%9 >= 5 { patch.points[i] = a.points[i] }
        _ = frame(patch,4)
        moved = id
        moved[3].x = 0.15
        precondition(-frame(b,4.03,pose:moved)[center].z < 1.003)
        let big = grid(1.002,w:320,h:240)
        let start = Date()
        var total:Float = 0
        for i in 0..<60 { total += frame(big,5 + Double(i)/30)[320*100+100].z }
        precondition(total < -60)
        print(String(format:"PASS display-only reprojection, depth gaps, occlusion, tracking resets and ray preservation (320x240 %.2f ms/frame)",-start.timeIntervalSinceNow*1000/60))
    }
}
