import Foundation
import simd

/// Local cross-camera registration. The continuous IMU fixes rotation. Find a
/// translation by correlating measured voxels, then fit the overlapping surfaces.
/// A failed or ambiguous fit never falls back to assuming the phone stayed still.
enum AutoRegistration {
    struct Match {
        let pose: simd_float4x4
        let rms: Float
        let overlap: Float
        var improvement: Float = 0
    }

    private typealias V = SIMD3<Float>
    private typealias Cell = SIMD3<Int32>
    private struct Surface {
        let p: V
        let n: V
    }

    private static func surfaces(_ grid: DepthGrid, _ limit: Float, _ rotation: simd_float3x3) -> [Surface] {
        let w = grid.width, h = grid.height, p = grid.points
        guard w >= 7, h >= 7, w <= p.count / h else { return [] }
        let step = max(1, Int(sqrt(Float(w*h)/1300)))
        let span = max(1, min(w,h)/42)
        var result = [Surface]()
        for y in stride(from:span,to:h-span,by:step) {
            for x in stride(from:span,to:w-span,by:step) {
                let i = y*w+x, point = p[i], d = -point.z
                guard d > 0.08, d <= limit, simd_length_squared(point) < 25 else { continue }
                let left = p[i-span], right = p[i+span], up = p[i-span*w], down = p[i+span*w]
                let dx = right-left, dy = up-down
                let maxSpan = 0.016 + d*0.18
                guard simd_length(dx) < maxSpan, simd_length(dy) < maxSpan,
                      simd_distance((left+right)/2,point) < 0.008 + d*0.02,
                      simd_distance((up+down)/2,point) < 0.008 + d*0.02 else { continue }
                let n = simd_normalize(simd_cross(dx,dy))
                guard abs(simd_dot(n,point)) > d*0.16 else { continue }
                result.append(Surface(p:rotation*point,n:rotation*n))
            }
        }
        return result
    }

    // A translation bin gets one vote per different occupied source/destination
    // voxel pair. This avoids favoring densely sampled TrueDepth over LiDAR.
    private static func hypotheses(_ source: [Surface], _ target: [V], _ step: Float) -> [V] {
        let bound = Int(ceil(0.60/step))
        let width = 2*bound+3, plane = width*width, center = (bound+1)*(1+width+plane)
        var votes = [Int32](repeating:0,count:width*plane)
        var occupied = Set<Cell>()
        for q in target { occupied.insert(Cell(floor(q/step))) }
        let targets = Array(occupied)
        let count = min(340,source.count)
        occupied.removeAll()
        for i in 0..<count {
            let a = Cell(floor(source[i*source.count/count].p/step))
            guard occupied.insert(a).inserted else { continue }
            for b in targets {
                let v = b &- a
                if abs(v.x) > bound || abs(v.y) > bound || abs(v.z) > bound { continue }
                let index = center + Int(v.x) + width*Int(v.y) + plane*Int(v.z)
                votes[index] += 1
            }
        }
        // Smooth a one-bin quantization error on each axis.
        for delta in [1,width,plane] {
            let previous = votes
            for i in delta..<(votes.count-delta) {
                votes[i] = 2*previous[i] + previous[i-delta] + previous[i+delta]
            }
        }
        let separation = max(2,Int(0.075/step))
        var shifts = [V]()
        for _ in 0..<6 {
            var best = 0
            for i in votes.indices where votes[i] > votes[best] { best = i }
            guard votes[best] >= 40 else { break }
            let x = best%width, y = best/width%width, z = best/plane
            let shift = (V(Float(x),Float(y),Float(z))-Float(bound+1))*step
            shifts.append(shift)
            func near(_ i: Int) -> ClosedRange<Int> { max(0,i-separation)...min(width-1,i+separation) }
            for k in near(z) {
                for j in near(y) {
                    for i in near(x) { votes[k*plane+j*width+i] = 0 }
                }
            }
        }
        return shifts
    }

    private struct Index {
        let cell: Float
        var heads = [Cell:Int]()
        var next = [Int]()
        var points = [V]()
        init(_ target: [V], cell: Float) {
            self.cell = cell
            // Keep at most one representative per fine voxel in dense scans.
            var seen = Set<Cell>()
            for q in target {
                guard seen.insert(Cell(floor(q*(4/cell)))).inserted else { continue }
                let key = Cell(floor(q/cell))
                next.append(heads.updateValue(points.count,forKey:key) ?? -1)
                points.append(q)
            }
        }
        func nearest(_ p: V, _ radius: Float) -> V? {
            let key = Cell(floor(p/cell))
            var best = radius*radius, found = -1
            for x: Int32 in -1...1 {
                for y: Int32 in -1...1 {
                    for z: Int32 in -1...1 {
                        var i = heads[key &+ Cell(x,y,z)] ?? -1
                        while i >= 0 {
                            let d = simd_distance_squared(points[i],p)
                            if d < best { best = d; found = i }
                            i = next[i]
                        }
                    }
                }
            }
            return found >= 0 ? points[found] : nil
        }
    }

    private struct Fit {
        var shift: V
        var rms: Float
        var overlap: Float
        var score: Float
    }
    private static func outer(_ v: V) -> simd_float3x3 { simd_float3x3(v*v.x,v*v.y,v*v.z) }

    private static func refine(_ start: V, _ points: [Surface], _ index: Index, _ radius: Float) -> Fit? {
        var shift = start
        for iteration in 0...6 {
            var h = simd_float3x3(diagonal:.zero), gradient = V.zero
            var sum = V.zero, moment = simd_float3x3(diagonal:.zero)
            var count: Float = 0, squared: Float = 0, weight: Float = 0
            let last = iteration == 6
            let gate = max(radius,index.cell * (1 - 0.16*Float(iteration)))
            let strideSize = last ? 1 : max(1, points.count/360)
            for i in stride(from:0,to:points.count,by:strideSize) {
                let sample = points[i], p = sample.p + shift
                guard let q = index.nearest(p,gate) else { continue }
                let n = sample.n, d = simd_dot(q-p,n)
                let w = min(1,0.25*gate/max(abs(d),0.0001))
                h += outer(n)*w
                gradient += n*(d*w)
                count += 1
                weight += w
                if last {
                    sum += q
                    moment += outer(q)
                    squared += simd_distance_squared(q,p)
                }
            }
            guard count >= 32, count*Float(strideSize) >= Float(points.count)*0.30,
                  simd_determinant(h) > (last ? 0.001 : 0.00024)*weight*weight*weight else { return nil }
            let update = simd_inverse(h)*gradient
            guard simd_length(update) < gate, simd_length(shift) < 0.67 else { return nil }
            if last {
                // Surface normals alone can be misleading on a noisy flat wall.
                let covariance = moment*(1/count)-outer(sum/count)
                let trace = covariance[0,0]+covariance[1,1]+covariance[2,2]
                let rms = sqrt(squared/count), overlap = count/Float(points.count)
                guard overlap >= 0.48, rms < 0.66*radius, simd_length(update) < 0.24*radius,
                      trace > 0.001, simd_determinant(covariance) > 0.0008*trace*trace*trace else { return nil }
                return Fit(shift:shift,rms:rms,overlap:overlap,score:overlap*(1-rms/radius))
            }
            shift += update
        }
        return nil
    }

    static func match(grid: DepthGrid, range: Float, reference: [SIMD3<Float>], seed: simd_float4x4,
                      compareSeed:Bool = false) -> Match? {
        let rotation = simd_float3x3((0..<3).map { V(seed[$0].x,seed[$0].y,seed[$0].z) })
        let origin = V(seed[3].x,seed[3].y,seed[3].z)
        guard abs(simd_determinant(rotation)-1) < 0.01, simd_length_squared(origin).isFinite else { return nil }
        let source = surfaces(grid,min(range,3.2),rotation)
        guard source.count >= 96 else { return nil }
        var low = source[0].p, high = low
        for s in source {
            low = simd_min(low,s.p)
            high = simd_max(high,s.p)
        }
        let depth = source.map { simd_length($0.p) }.sorted()[source.count/2]
        let step = min(0.065,max(0.032,depth*0.034))
        let radius = min(0.055,0.018 + 0.011*depth)
        var target = [V]()
        for p in reference {
            let q = p-origin
            if all(q .>= low-0.68) && all(q .<= high+0.68) { target.append(q) }
        }
        guard target.count >= 70 else { return nil }
        let candidates = hypotheses(source,target,step)
        guard !candidates.isEmpty else { return nil }
        let index = Index(target,cell:step*1.55)
        let fits = candidates.compactMap { refine($0,source,index,radius) }.sorted { $0.score > $1.score }
        guard let best = fits.first else { return nil }
        for other in fits.dropFirst() where other.score >= best.score*0.88 {
            if simd_distance(other.shift,best.shift) > radius*1.5 { return nil }
        }
        var pose = seed
        pose.columns.3 = SIMD4(origin+best.shift,1)
        var match = Match(pose:pose,rms:best.rms,overlap:best.overlap)
        if compareSeed {
            // Penalize unmatched rays identically at both poses. Otherwise a
            // shift discarding the hardest surfaces can appear to improve RMS.
            let cap = radius*radius
            var before:Float = 0
            for sample in source {
                if let p = index.nearest(sample.p,radius) {
                    before += simd_distance_squared(sample.p,p)
                } else { before += cap }
            }
            let after = best.rms*best.rms*best.overlap + cap*(1-best.overlap)
            match.improvement = sqrt(before/Float(source.count)) - sqrt(after)
        }
        return match
    }
}
