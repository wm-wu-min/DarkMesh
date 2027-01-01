// macOS standalone tests. Synthetic inputs stay out of the application target.
// xcrun swiftc -O DarkMesh/{Types,ExposureControl,Depth,StableDepth,NightFeed}.swift Tests/DepthTests.swift -o /tmp/dm-depth && /tmp/dm-depth
import AVFoundation
import simd

@main
enum DepthTests {
    // Odd sizes and padded rows exercise separate depth and confidence strides.
    static func buffer<T>(_ format: OSType, _ w: Int, _ h: Int,
                          value: (Int, Int) -> T) -> CVPixelBuffer {
        var result: CVPixelBuffer?
        let attributes = [kCVPixelBufferBytesPerRowAlignmentKey as String: 64] as CFDictionary
        let status = CVPixelBufferCreate(nil, w, h, format, attributes, &result)
        precondition(status == kCVReturnSuccess)
        let pixels = result!
        let lock = CVPixelBufferLockBaseAddress(pixels, [])
        precondition(lock == kCVReturnSuccess)
        defer { CVPixelBufferUnlockBaseAddress(pixels, []) }
        for y in 0..<h {
            let base = CVPixelBufferGetBaseAddress(pixels)!.advanced(by: y * CVPixelBufferGetBytesPerRow(pixels))
            let row = base.assumingMemoryBound(to: T.self)
            for x in 0..<w { row[x] = value(x, y) }
        }
        return pixels
    }

    static func depth(_ w: Int = 5, _ h: Int = 5, _ value: (Int, Int) -> Float) -> CVPixelBuffer {
        buffer(kCVPixelFormatType_DepthFloat32, w, h, value: value)
    }

    static func checkTriangles(_ mesh: DepthGrid, _ expectedFaces: Int) {
        precondition(mesh.triangles.count == expectedFaces * 3)
        for i in stride(from: 0, to: mesh.triangles.count, by: 3) {
            let a = mesh.points[Int(mesh.triangles[i])]
            let b = mesh.points[Int(mesh.triangles[i+1])]
            let c = mesh.points[Int(mesh.triangles[i+2])]
            // Faces point toward the camera and never touch invalid pixels.
            let normal = simd_cross(b-a, c-a)
            precondition(simd_dot(normal, -a) > 0 && simd_length_squared(normal).isFinite)
        }
    }

    static func nightFeed() {
        let lens = Lens(), owner = NSObject(), feed = NightFeed()
        let first = depth(40,32) { _,_ in 2 }
        let second = depth(40,32) { x,y in x == 20 && y == 16 ? .nan : 1 }
        var settings = Options()
        settings.tuning.source = .model
        let identity = matrix_identity_float4x4
        feed.configure(source:owner,options:settings)
        func capture(_ buffer:CVPixelBuffer, _ pose:simd_float4x4?) {
            feed.queue.sync {
                _ = feed.capture(from:owner,depth:buffer,confidence:nil,lens:lens,image:nil,visual:pose)
            }
        }
        // There is no map worker or AR pose here. Even the model preference
        // must leave a calibrated, renderable local mesh available.
        capture(first,nil)
        guard let a = feed.latest() else { fatalError("No independent depth frame") }
        precondition(a.measurement.valid == 1280 && a.measurement.hit?.z == -2)
        precondition(a.geometry.indices.count == 39*31*6)
        precondition(a.worldView(previous:nil,camera:identity,stamp:a.measurement.stamp,reliable:false) == nil)
        Thread.sleep(forTimeInterval:0.04)
        capture(second,nil)
        guard let b = feed.latest() else { fatalError("No second live frame") }
        precondition(a.sequence != b.sequence && b.measurement.valid == 1279)
        precondition(b.geometry.samples[660].position.z.isNaN && !b.geometry.indices.contains(660))
        precondition(b.geometry.samples[0].position.z == -1 && a.geometry.samples[0].position.z == -2)
        Thread.sleep(forTimeInterval:0.04)
        var moved = identity
        moved[3].x = 0.03
        capture(first,moved)
        let c = feed.latest()!
        let stamp = c.measurement.stamp
        let valid = c.worldView(previous:identity,camera:identity,stamp:stamp-0.016,reliable:true)
        precondition(abs((valid?[3].x ?? 0)-0.03) < 0.00001)
        precondition(c.worldView(previous:identity,camera:identity,stamp:stamp-0.1,reliable:true) == nil)
        moved[3].x = 1
        precondition(c.worldView(previous:moved,camera:identity,stamp:stamp-0.015,reliable:true) == nil)
        feed.configure(source:nil,options:settings)
        capture(second,nil)
        precondition(feed.latest() == nil)
        print("PASS night feed without world tracking, newest depth, unknown rays, stale or jumping history, shutdown")
    }

    static func main() {
        nightFeed()
        let lens = Lens()
        let plane = depth { _, _ in 2 }
        let (flat, hit) = lens.grid(plane, confidence: nil, step: 1, limit: 2)
        precondition(flat.width == 5 && flat.height == 5 && flat.points.count == 25)
        precondition(hit == SIMD3<Float>(0, 0, -2))
        checkTriangles(flat, 32)

        for invalid in [Float.nan, .infinity, -.infinity, 0, -1, 0.08, 2.01] {
            let frame = depth { x, y in x == 2 && y == 2 ? invalid : 2 }
            let (hole, target) = lens.grid(frame, confidence: nil, step: 1, limit: 2)
            precondition(target == nil && hole.points[12].z.isNaN && !hole.triangles.contains(12))
            checkTriangles(hole, 28)
        }

        let quality = buffer(kCVPixelFormatType_OneComponent8, 5, 5) { x, y -> UInt8 in
            if x == 2 && y == 2 { return 0 }
            return x < 2 ? 1 : 2
        }
        let (filtered, missing) = lens.grid(plane, confidence: quality, step: 1, limit: 4)
        precondition(missing == nil && filtered.points[12].z.isNaN)
        checkTriangles(filtered, 28)
        let (rays, crosshair) = lens.grid(plane,confidence:quality,step:1,limit:4,raysOnly:true)
        precondition(rays.triangles.isEmpty && crosshair == nil && rays.intrinsics == filtered.intrinsics)
        precondition(rays.points.count == filtered.points.count)
        for (a,b) in zip(rays.points,filtered.points) {
            precondition(a == b || (a.z.isNaN && b.z.isNaN))
        }

        // Large foreground/background jump. No face may cross it.
        let edge = depth { x, _ in x < 2 ? 1 : 3 }
        let (split, far) = lens.grid(edge, confidence: nil, step: 1, limit: 4)
        precondition(far?.z == -3)
        checkTriangles(split, 24)
        for i in stride(from: 0, to: split.triangles.count, by: 3) {
            let zs = split.triangles[i..<(i+3)].map { split.points[Int($0)].z }
            precondition(zs[0] == zs[1] && zs[1] == zs[2])
        }

        // Downsampling must distinguish a continuous sloped tread from
        // identical endpoints separated by a void or a sharp step.
        var oblique = lens
        oblique.fx = 32
        func faces(_ frame:CVPixelBuffer,enabled:Bool = true,confidence:CVPixelBuffer? = nil) -> DepthGrid {
            oblique.grid(frame,confidence:confidence,step:2,limit:4,stepSupport:enabled).0
        }
        let ramp = depth(8,8) { _,y in y <= 3 ? 1 : y == 4 ? 1.029 : 1.06 }
        checkTriangles(faces(ramp,enabled:false),12)
        checkTriangles(faces(ramp),18)
        let stair = depth(8,8) { _,y in y < 4 ? 1 : 1.06 }
        checkTriangles(faces(stair),12)
        let slit = depth(8,8) { _,y in y == 4 ? .nan : 1 }
        checkTriangles(faces(slit),12)
        let low = buffer(kCVPixelFormatType_OneComponent8,8,8) { _,y -> UInt8 in y == 4 ? 0 : 2 }
        checkTriangles(faces(ramp,confidence:low),12)
        checkTriangles(oblique.grid(stair,confidence:nil,step:1,limit:4,stepSupport:true).0,84)
        print("PASS measured slope connectivity without bridging steps, missing or low-confidence rows")

        // Center smoothing must retain an isolated real depth return.
        let isolated = depth { x, y in x == 2 && y == 2 ? 0.5 : 2 }
        let (_, near) = lens.grid(isolated, confidence: nil, step: 1, limit: 4)
        precondition(near?.z == -0.5)
        let noisy = depth { x, y in x == 2 && y == 2 ? 2.03 : 2 }
        let (_, median) = lens.grid(noisy, confidence: nil, step: 1, limit: 4)
        precondition(median?.z == -2)

        // Calibration dimensions are larger than the depth map. The principal
        // point is deliberately off-center to distinguish range from Z-depth.
        let k = simd_float3x3(columns: ([80,0,0], [0,120,0], [30,36,1]))
        let calibrated = Lens(k, CGSize(width: 80, height: 60))
        let (coarse, ray) = calibrated.grid(depth(8,6) { _, _ in 2 }, confidence: nil, step: 2, limit: 5)
        precondition(coarse.width == 4 && coarse.height == 3)
        checkTriangles(coarse, 12)
        let projection = coarse.intrinsics!
        for (i,p) in coarse.points.enumerated() {
            let x = projection.z - projection.x*p.x/p.z
            let y = projection.w + projection.y*p.y/p.z
            precondition(abs(x-Float(i%coarse.width)) < 0.001 && abs(y-Float(i/coarse.width)) < 0.001)
        }
        precondition(simd_distance(coarse.points[0], [-0.375, 0.35, -2]) < 1e-5)
        precondition(simd_distance(ray!, [0.25, 0.10, -2]) < 1e-5 && simd_length(ray!) > 2)
        var close = Lens()
        close.closeUp = true
        let limits = depth { x,_ in [Float(0.09),0.25,0.30,0.72,0.80][x] }
        let (clipped,center) = close.grid(limits,confidence:nil,step:1,limit:0.65)
        precondition(clipped.points[0].z.isNaN && clipped.points[3].z.isNaN)
        precondition(center?.z == -0.30)
        let detail = depth { x,_ in x < 2 ? 0.3 : 0.32 }
        let (outline,_) = close.grid(detail,confidence:nil,step:1,limit:0.65)
        checkTriangles(outline,24)
        close.correction = RadialCalibration(center:[2.5,2.5],dimensions:[5,5],table:[0.5,0.5])
        let (corrected,hitCenter) = close.grid(depth { _,_ in 0.3 },confidence:nil,step:1,limit:0.65)
        precondition(corrected.points[0].z.isNaN && hitCenter?.z == -0.3)
        precondition(close.correction!.source([3.5,2.5],size:[5,5]) == [4,2.5])
        print("PASS TrueDepth close range clipping, edge preservation and lens lookup")
        print("PASS depth validity, confidence, holes, jumps, center, stride, intrinsics, winding")
    }
}
