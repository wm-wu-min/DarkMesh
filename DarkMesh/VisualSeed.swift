import CoreVideo
import simd

/// A short-baseline translation prior for depth matching. No pose, camera
/// buffers or visual map are retained. An absent match must never permit a scan.
struct VisualSeed {
    private typealias V = SIMD3<Float>
    private struct Frame {
        let time: Double
        let attitude: simd_quatf
        let width: Int
        let height: Int
        let k: SIMD4<Float>
        let luma: [Float]
        let points: [V]

        init?(_ image: CVPixelBuffer, _ grid: DepthGrid, _ q: simd_quatf, _ t: Double) {
            let format = CVPixelBufferGetPixelFormatType(image)
            guard format == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange ||
                  format == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                  CVPixelBufferGetPlaneCount(image) == 2,
                  t.isFinite, abs(simd_length_squared(q.vector) - 1) < 0.01,
                  let intrinsics = grid.intrinsics, intrinsics.x > 0, intrinsics.y > 0,
                  simd_length_squared(intrinsics).isFinite,
                  (48...4096).contains(grid.width), (36...4096).contains(grid.height),
                  grid.points.count == grid.width*grid.height else { return nil }
            let w = CVPixelBufferGetWidthOfPlane(image,0)
            let h = CVPixelBufferGetHeightOfPlane(image,0)
            let sx = Float(w)/Float(grid.width), sy = Float(h)/Float(grid.height)
            guard sx >= 1, sy >= 1, abs(sx/sy - 1) < 0.04,
                  CVPixelBufferLockBaseAddress(image,.readOnly) == kCVReturnSuccess else { return nil }
            defer { CVPixelBufferUnlockBaseAddress(image,.readOnly) }
            guard let raw = CVPixelBufferGetBaseAddressOfPlane(image,0) else { return nil }
            let yPlane = raw.assumingMemoryBound(to:UInt8.self)
            let stride = CVPixelBufferGetBytesPerRowOfPlane(image,0)
            let step = (max(grid.width,grid.height) + 191)/192
            let nx = grid.width/step, ny = grid.height/step
            guard nx >= 48, ny >= 36 else { return nil }
            let center = Float(step/2)
            k = (intrinsics - SIMD4(0,0,center,center))/Float(step)
            width = nx; height = ny; attitude = q; time = t
            // A two-by-two exposure sample reduces noise. Match the measured
            // depth ray at each sample, independent of row padding and scale.
            var pixels = [Float](), depth = [V]()
            pixels.reserveCapacity(nx*ny)
            depth.reserveCapacity(nx*ny)
            for j in 0..<ny {
                let gy = j*step + step/2
                let y = min(h-2, Int((Float(gy)+0.5)*sy - 0.5))
                let row = yPlane + y*stride
                for i in 0..<nx {
                    let gx = i*step + step/2
                    let x = min(w-2, Int((Float(gx)+0.5)*sx - 0.5))
                    let pair = Int(row[x])+Int(row[x+1])
                    let next = Int(row[x+stride])+Int(row[x+stride+1])
                    pixels.append(Float(pair+next)*0.25)
                    depth.append(grid.points[gy*grid.width+gx])
                }
            }
            luma = pixels
            points = depth
        }

        /// Reject silhouettes and invalid depth on either side of a match.
        func point(_ x:Int, _ y:Int) -> V? {
            let i = y*width+x
            let p = points[i]
            guard p.z < -0.12, simd_length_squared(p) < 36 else { return nil }
            let tol = 0.012 - p.z*0.035
            guard abs(points[i+1].z-p.z) < tol, abs(points[i-1].z-p.z) < tol,
                  abs(points[i+width].z-p.z) < tol, abs(points[i-width].z-p.z) < tol else { return nil }
            return p
        }
    }

    private var previous: Frame?

    mutating func update(image: CVPixelBuffer?, grid: DepthGrid,
                         attitude: simd_quatf, time: Double) -> SIMD3<Float>? {
        guard let image, let now = Frame(image,grid,attitude,time) else {
            previous = nil
            return nil
        }
        defer { previous = now }
        guard let old = previous, old.width == now.width, old.height == now.height,
              time > old.time, time-old.time <= 0.12 else { return nil }
        let delta = now.attitude.inverse * old.attitude
        guard abs(delta.real) > 0.996 else { return nil }
        let w = now.width, h = now.height
        let maxMotion = min(0.16,0.012 + 2.2*Float(time-old.time))
        var votes = [(offset:V,sector:Int,limit:Float)]()
        var patch = [Float](repeating:0,count:49)
        var scores = [Float](repeating:0,count:121)
        for j in 0..<6 {
            let y = (2*j+1)*h/12
            for i in 0..<8 {
                let x = (2*i+1)*w/16
                guard let p = old.point(x,y) else { continue }
                let r = delta.act(p)
                guard r.z < -0.1 else { continue }
                let u = now.k.z-now.k.x*r.x/r.z
                let v = now.k.w+now.k.y*r.y/r.z
                guard u >= 8, u < Float(w)-8.5, v >= 8, v < Float(h)-8.5 else { continue }
                let cx = Int(u+0.5), cy = Int(v+0.5)
                var mean:Float = 0
                for row in 0..<7 {
                    let start = (y+row-3)*w+x-3
                    for col in 0..<7 {
                        let a = old.luma[start+col]
                        patch[row*7+col] = a
                        mean += a
                    }
                }
                mean /= 49
                var variance:Float = 0, edge:Float = 0
                for n in patch.indices {
                    patch[n] -= mean
                    variance += patch[n]*patch[n]
                    if n >= 7 && n%7 != 0 {
                        let du = patch[n]-patch[n-1], dv = patch[n]-patch[n-7]
                        edge += du*du+dv*dv
                    }
                }
                guard variance > 49*9, edge > max(250,variance*0.25) else { continue }
                // Zero-mean normalized correlation tolerates changes in bias
                // and gain during the camera's automatic exposure adjustment.
                var best:Float = 0, index = 0
                for n in scores.indices {
                    let base = (cy+n/11-8)*w+cx+n%11-8
                    var sum:Float = 0, squared:Float = 0, dot:Float = 0
                    for row in 0..<7 {
                        let start = base+row*w
                        for col in 0..<7 {
                            let b = now.luma[start+col]
                            sum += b
                            squared += b*b
                            dot += b*patch[row*7+col]
                        }
                    }
                    let energy = squared-sum*sum/49
                    let score = energy > 49*9 ? dot/sqrt(variance*energy) : 0
                    scores[n] = score
                    if score > best { best = score; index = n }
                }
                let bx = index%11, by = index/11
                guard best > 0.78, (1...9).contains(bx), (1...9).contains(by),
                      !scores.indices.contains(where: {
                        scores[$0] > best-0.09 && (abs($0%11-bx)>1 || abs($0/11-by)>1)
                      }),
                      let dest = now.point(cx+bx-5,cy+by-5) else { continue }
                let offset = old.attitude.act(p)-now.attitude.act(dest)
                guard simd_length(offset) < maxMotion else { continue }
                let tolerance = min(0.045,0.008-1.4*p.z/min(now.k.x,now.k.y))
                votes.append((offset,(j/3)*2+i/4,tolerance))
            }
        }

        guard votes.count >= 8 else { return nil }
        func median(_ axis:Int) -> Float {
            votes.map { $0.offset[axis] }.sorted()[votes.count/2]
        }
        let center = V(median(0),median(1),median(2))
        var total = V.zero, count = 0, mask = 0
        for vote in votes where simd_distance(vote.offset,center) <= vote.limit {
            total += vote.offset
            count += 1
            mask |= 1 << vote.sector
        }
        guard count >= 7, count*5 >= votes.count*3, mask.nonzeroBitCount >= 3 else { return nil }
        return total/Float(count)
    }
}
