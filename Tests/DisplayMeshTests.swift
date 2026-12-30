import Foundation
import simd

@main enum DisplayMeshTests {
    static func grid(_ w:Int,_ h:Int,_ z:Float, hole:Bool = false) -> Geometry {
        var g = Geometry()
        for y in 0..<h {
            for x in 0..<w {
                let p = SIMD3(Float(x)*0.01,Float(y)*0.01,z)
                g.samples.append(Sample(position:p,time:0))
                if x == 0 || y == 0 { continue }
                if hole && (6...9).contains(x) && (6...9).contains(y) { continue }
                let c = UInt32(y*w+x), a = c-UInt32(w)-1
                g.indices.append(contentsOf:[a,a+1,c,a,c,c-1])
            }
        }
        return g
    }

    static func area(_ g:Geometry, _ f:[UInt32]) -> Double {
        var sum:Double = 0
        var seen = Set<[UInt32]>()
        for i in stride(from:0,to:f.count,by:3) {
            precondition(seen.insert(f[i...i+2].sorted()).inserted)
            let a = g.samples[Int(f[i])].position
            let b = g.samples[Int(f[i+1])].position
            let c = g.samples[Int(f[i+2])].position
            let n = simd_cross(b-a,c-a)
            precondition(n.z > 0 && a.z == b.z && a.z == c.z)
            sum += Double(n.z)*0.5
        }
        return sum
    }

    static func main() {
        var g = grid(32,32,-1,hole:true)
        let second = grid(32,32,-1.0001,hole:true)
        let offset = UInt32(g.samples.count)
        g.samples += second.samples
        g.indices += second.indices.map { $0+offset }
        let original = g.indices
        let size = area(g,original)
        precondition(DisplayMesh.simplify(g,fraction:1) == original)
        precondition(DisplayMesh.simplify(g,fraction:0).isEmpty)
        for ratio:Float in [0.9,0.6,0.3] {
            let f = DisplayMesh.simplify(g,fraction:ratio)
            precondition(f == DisplayMesh.simplify(g,fraction:ratio))
            precondition(abs(Float(f.count)/Float(original.count)-ratio) < 0.05)
            precondition(abs(area(g,f)-size) < 1e-6)
            let used = Set(f)
            for index in 0..<32 {
                precondition(used.contains(UInt32(index)) && used.contains(UInt32(index*32)))
            }
            for index in 5...9 {
                precondition(used.contains(UInt32(5*32+index)) && used.contains(UInt32(index*32+9)))
            }
        }
        precondition(g.indices == original)
        g.indices = [0,1,33,33,1,0,0,0,1,2,1,9999999]
        precondition(DisplayMesh.simplify(g,fraction:0.2) == [0,1,33])
        var fold = grid(31,31,-2)
        for i in fold.samples.indices where i%31 > 15 {
            fold.samples[i].position.x = 0.15
            fold.samples[i].position.z += Float(i%31-15)*0.01
        }
        let folded = Set(DisplayMesh.simplify(fold,fraction:0.25))
        for y in 0..<31 { precondition(folded.contains(UInt32(y*31+15))) }
        let full = grid(600,400,-2)
        let start = Date()
        let f = DisplayMesh.simplify(full,fraction:0.4)
        let ms = -start.timeIntervalSinceNow*1000
        precondition(Float(f.count) < 0.45*Float(full.indices.count))
        print(String(format:"PASS display mesh, holes, separate surfaces and winding, %d -> %d triangles, %.1f ms",
                     full.indices.count/3,f.count/3,ms))
    }
}
