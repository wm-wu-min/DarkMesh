// Analytic image/depth fixtures are isolated from the application.
import Foundation
import CoreVideo
import simd

@main enum VisualSeedTests {
    typealias V = SIMD3<Float>
    static let identity = simd_quatf(angle:0,axis:[0,1,0])
    static let w = 160, h = 120
    static let k = SIMD4<Float>(128,128,80,60)

    // Observe textured z = -2 through calibrated pinhole rays. Y is double
    // the depth resolution, and its rows are independently padded.
    static func fixture(eye:V = .zero, rotation:simd_quatf = identity, brightness:Int = 0, gain:Int = 1,
                        flat:Bool = false, repeating:Bool = false, blurred:Bool = false) -> (CVPixelBuffer,DepthGrid) {
        var target: CVPixelBuffer?
        let format = kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        let props = [kCVPixelBufferBytesPerRowAlignmentKey as String:128] as CFDictionary
        precondition(CVPixelBufferCreate(nil,2*w,2*h,format,props,&target) == kCVReturnSuccess)
        let image = target!
        precondition(CVPixelBufferLockBaseAddress(image,[]) == kCVReturnSuccess)
        defer { CVPixelBufferUnlockBaseAddress(image,[]) }
        let raw = CVPixelBufferGetBaseAddressOfPlane(image,0)!.assumingMemoryBound(to:UInt8.self)
        let stride = CVPixelBufferGetBytesPerRowOfPlane(image,0)
        var grid = DepthGrid(width:w,height:h,points:[],triangles:[],intrinsics:k)
        for y in 0..<h {
            for x in 0..<w {
                let ray = V((Float(x)-k.z)/k.x,(k.w-Float(y))/k.y,-1)
                let dir = rotation.act(ray)
                let z = (-2-eye.z)/dir.z
                let p = eye+dir*z
                grid.points.append(ray*z)
                let u = Int((p.x*64).rounded()), v = Int((p.y*64).rounded())
                let hash = (u*983 + v*4523 + u*v*12347 + v*v*4133) & 0x7fff
                let pattern = repeating ? ((x+y)%2)*50 : (hash ^ (hash>>5))%52
                let luma = flat ? 0 : UInt8(blurred ? x : 9+brightness+gain*pattern)
                let i = 2*y*stride+2*x
                raw[i] = luma; raw[i+1] = luma
                raw[i+stride] = luma; raw[i+stride+1] = luma
            }
        }
        return (image,grid)
    }

    static func main() {
        let origin = fixture()
        let eye = V(2,-1,0)/64
        let moved = fixture(eye:eye,brightness:19,gain:2)
        let turn = simd_quatf(angle:0.03,axis:[0,1,0])
        let rotated = fixture(rotation:turn)
        let darkness = fixture(flat:true), repeatView = fixture(repeating:true)
        var seed = VisualSeed()
        func tick(_ pair:(CVPixelBuffer,DepthGrid),_ time:Double,_ attitude:simd_quatf = identity) -> V? {
            seed.update(image:pair.0,grid:pair.1,attitude:attitude,time:time)
        }
        precondition(tick(origin,0) == nil)
        precondition(simd_distance(tick(moved,0.033)!,eye)<0.001)
        precondition(simd_distance(tick(origin,0.067)!,-eye)<0.001)
        precondition(simd_length(tick(rotated,0.10,turn)!)<0.009)
        precondition(tick(origin,0.4) == nil)
        precondition(tick(darkness,0.43) == nil && tick(darkness,0.46) == nil)
        precondition(tick(repeatView,0.49) == nil && tick(repeatView,0.52) == nil)
        var unknown = origin
        unknown.1.points = Array(repeating:V(repeating:.nan),count:w*h)
        precondition(tick(unknown,0.55) == nil && tick(origin,0.58) == nil)
        precondition(tick(moved,0.581) == nil)
        precondition(seed.update(image:nil,grid:moved.1,attitude:identity,time:0.60) == nil)
        precondition(tick(origin,0.63) == nil)
        var blurTracker = VisualSeed()
        let blur = fixture(blurred:true)
        for i in 0...1 {
            precondition(blurTracker.update(image:blur.0,grid:blur.1,attitude:identity,time:Double(i)/30) == nil)
        }
        let start = ProcessInfo.processInfo.systemUptime
        for i in 1...40 {
            precondition(tick(i%2==0 ? origin : moved,0.63+Double(i)/30) != nil)
        }
        let ms = (ProcessInfo.processInfo.systemUptime-start)*1000/40
        print(String(format:"PASS grayscale motion prior, gain changes, gyro, gaps, ambiguity, unobserved depth · %.2f ms",ms))
    }
}
