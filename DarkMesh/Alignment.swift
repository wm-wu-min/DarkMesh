import Foundation
import simd

/// Aligns a frozen depth frame to an existing map, in metres. The three
/// paired landmarks determine a rigid transform. No scale or reflection.
enum Alignment {
    typealias Point = SIMD3<Float>

    struct Solution {
        let transform: simd_float4x4
        let rms: Float       // residual of the three landmark pairs, in metres
        let overlap: Float   // fraction of sampled current returns near the map
    }

    private enum Failure: LocalizedError {
        case picks, spread, mismatch, sparse, overlap
        var errorDescription: String? {
            switch self {
            case .picks: return "请在两幅点云中按相同顺序各选三个实测点。"
            case .spread: return "选点过近或接近一条直线，请选分散的三个角点。"
            case .mismatch: return "三组点的间距不一致，请核对选点顺序与位置。"
            case .sparse: return "有效深度太少，请重新采集更完整的画面。"
            case .overlap: return "点云重叠不足，请靠近已扫描的区域并重新对齐。"
            }
        }
    }

    private static func valid(_ p: Point) -> Bool { simd_length_squared(p) < 4e8 }

    /// A proper rotation between ordered triangle planes leaves one
    /// in-plane angle. Minimize squared error over all three pairs for it.
    private static func axes(_ p: [Point]) throws -> simd_float3x3 {
        let a = p[1]-p[0], b = p[2]-p[0]
        let normal = simd_cross(a,b)
        let span = max(simd_length(a),simd_length(b),simd_length(a-b))
        guard span > 0.04, simd_length(normal) > span * max(0.015,span * 0.10)
            else { throw Failure.spread }
        let x = simd_normalize(a), z = simd_normalize(normal)
        return simd_float3x3(x,simd_cross(z,x),z)
    }

    private struct Rigid {
        var rotation: simd_float3x3
        var offset: Point
        func apply(_ point: Point) -> Point { rotation * point + offset }
        var matrix: simd_float4x4 {
            simd_float4x4(SIMD4(rotation[0],0),SIMD4(rotation[1],0),
                          SIMD4(rotation[2],0),SIMD4(offset,1))
        }
    }

    static func solve(local: [Point], world: [Point], measured: [Point], reference: [Point]) throws -> Solution {
        guard local.count == 3, world.count == 3,
              local.allSatisfy(valid), world.allSatisfy(valid) else { throw Failure.picks }
        let a = try axes(local), b = try axes(world)
        let range = local.map { simd_length($0) }.sorted()[1]
        let radius = min(0.09, max(0.020, 0.012 + range*0.032))
        let lc = local.reduce(Point.zero,+)/3, wc = world.reduce(Point.zero,+)/3
        var dot: Float = 0, cross: Float = 0
        for i in 0..<3 {
            let j = (i+1)%3
            let d = simd_distance(local[i],local[j]), e = simd_distance(world[i],world[j])
            guard abs(d-e) <= min(radius, max(0.008, 0.16*min(d,e))) else { throw Failure.mismatch }
            let x = a.transpose * (local[i]-lc)
            let y = b.transpose * (world[i]-wc)
            dot += x.x*y.x + x.y*y.y
            cross += x.x*y.y - x.y*y.x
        }
        let twist = simd_quatf(angle:atan2(cross,dot),axis:Point(0,0,1))
        let rotation = b * simd_float3x3(twist) * a.transpose
        var pose = Rigid(rotation:rotation, offset:wc-rotation*lc)
        func residual(_ pose: Rigid) -> Float {
            var error: Float = 0
            for i in 0..<3 { error += simd_distance_squared(pose.apply(local[i]),world[i]) }
            return sqrt(error/3)
        }
        guard residual(pose) < radius*0.6 else { throw Failure.mismatch }
        let points = measured.filter(valid)
        let target = reference.filter(valid)
        guard points.count >= 24, target.count >= 24 else { throw Failure.sparse }
        let count = min(2400,points.count)
        let samples = (0..<count).map { points[$0*points.count/count] }

        // A collection of duplicate returns or a lone edge cannot establish
        // geometric overlap, even if its nearest-neighbor distance is zero.
        func hasArea(_ cloud: [Point]) -> Bool {
            guard let origin = cloud.first else { return false }
            var axis = Point.zero
            for p in cloud where simd_distance_squared(origin,p) > simd_length_squared(axis) {
                axis = p-origin
            }
            let span = simd_length(axis)
            guard span > 0.02 else { return false }
            return cloud.contains { simd_length(simd_cross($0-origin,axis)) > 0.008*span }
        }
        guard hasArea(samples), hasArea(target) else { throw Failure.sparse }
        let index = Neighbors(target,radius:radius)

        // Only refine away small systematic bias. A large update can snap
        // to another surface, particularly in repetitive or planar scenes.
        var pairs = index.pairs(samples, pose)
        func enough(_ n: Int) -> Bool { n >= max(24, count/5) }
        guard enough(pairs.count), hasArea(pairs.map { $0.1 }) else { throw Failure.overlap }
        for _ in 0..<4 {
            guard let candidate = refined(pose,pairs,radius),
                  residual(candidate) < radius*0.6 else { break }
            let updated = index.pairs(samples,candidate)
            guard enough(updated.count), updated.count >= pairs.count,
                  cost(updated) < cost(pairs)*0.999 else { break }
            pose = candidate
            pairs = updated
        }
        return Solution(transform:pose.matrix,rms:residual(pose),overlap:Float(pairs.count)/Float(count))
    }

    private typealias Pair = (Point,Point)
    private static func cost(_ pairs: [Pair]) -> Float {
        pairs.reduce(Float(0)) { $0 + simd_distance_squared($1.0,$1.1) } / Float(pairs.count)
    }

    // Linearized, robust point-to-point ICP around the matched centroid.
    private static func refined(_ pose: Rigid, _ pairs: [Pair], _ radius: Float) -> Rigid? {
        var center = Point.zero, target = Point.zero
        var weight: Float = 0
        func w(_ p: Point, _ q: Point) -> Float {
            min(1, 0.35*radius / max(0.00001,simd_distance(p,q)))
        }
        for (p,q) in pairs {
            let factor = w(p,q)
            center += p*factor
            target += q*factor
            weight += factor
        }
        center /= weight
        target /= weight
        var h = simd_float3x3(diagonal:.zero), gradient = Point.zero
        for (p,q) in pairs {
            let x = p-center, y = q-target, factor = w(p,q)
            let diagonal = Point(repeating:simd_length_squared(x))
            let outer = simd_float3x3(x*x.x,x*x.y,x*x.z)
            h += (simd_float3x3(diagonal:diagonal)-outer) * factor
            gradient += simd_cross(x,y)*factor
        }
        let trace = h[0,0]+h[1,1]+h[2,2]
        guard simd_determinant(h) > 0.0005*trace*trace*trace else { return nil }
        let angle = simd_inverse(h)*gradient
        let size = simd_length(angle)
        guard size < 0.04, simd_distance(center,target) < 0.55*radius else { return nil }
        let turn = size < 1e-6 ? matrix_identity_float3x3 :
            simd_float3x3(simd_quatf(angle:size,axis:angle/size))
        return Rigid(rotation:turn*pose.rotation,offset:turn*(pose.offset-center)+target)
    }

    /// A linked list per voxel avoids allocating an array for every bin.
    private struct Neighbors {
        typealias Cell = SIMD3<Int32>
        let points: [Point], radius: Float
        var heads: [Cell:Int] = [:], next: [Int] = []
        func cell(_ p: Point) -> Cell { Cell(floor(p/radius)) }

        init(_ points: [Point], radius: Float) {
            self.points = points
            self.radius = radius
            next.reserveCapacity(points.count)
            for (i,p) in points.enumerated() {
                let key = cell(p)
                next.append(heads.updateValue(i,forKey:key) ?? -1)
            }
        }

        func pairs(_ samples: [Point], _ pose: Rigid) -> [Pair] {
            var matches: [Pair] = []
            matches.reserveCapacity(samples.count)
            for sample in samples {
                let p = pose.apply(sample), key = cell(p)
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
                if found >= 0 { matches.append((p,points[found])) }
            }
            return matches
        }
    }
}
