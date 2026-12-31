import Foundation
import simd

// Full vertex IDs, independent of winding. Packing three IDs into UInt64
// aliases unrelated faces once a layer crosses 2^21 vertices.
struct FaceKey: Hashable {
    private let low: UInt32, mid: UInt32, high: UInt32
    @inline(__always) init(_ a:UInt32,_ b:UInt32,_ c:UInt32) {
        low = min(a,b,c)
        high = max(a,b,c)
        mid = a ^ b ^ c ^ low ^ high
    }
}

/// All operations, including snapshots, are serialized by the capture queue.
final class Fusion {
    // Structural limit only. Both the 32-byte sample buffer and the UInt32
    // index buffer must fit individually within 256 MiB.
    static let pointLimit = 7_000_000
    static let indexLimit = pointLimit * 9
    private(set) var voxel: Float
    private var baseVoxel: Float
    private(set) var capacityReached = false
    init(closeUp: Bool = false) {
        baseVoxel = closeUp ? 0.003 : 0.025
        voxel = baseVoxel
    }

    var detailed: Bool { baseVoxel < 0.01 }
    func retainFineDetail() {
        guard !detailed else { return }
        baseVoxel = 0.003
        voxel = baseVoxel
        reindex()
    }

    private var mesh = Geometry()
    private var lookup = [UInt64: UInt32]()
    private var weights = [UInt8]()
    private var misses = [UInt8]()
    private var checkpoint: (Geometry, [UInt8], [UInt8], Float, Bool)?
    private var scanning = false
    private var cursor = 0
    private var oldest: Float = .infinity
    var count: Int { mesh.samples.count }
    var canUndo: Bool { checkpoint != nil }
    func geometry() -> Geometry { mesh }

    // Signed coordinates packed into three 21-bit fields. A voxel's weighted
    // centroid stays inside that voxel even as observations are refined.
    private func key(_ p: SIMD3<Float>) -> UInt64 {
        let q = floor(p / voxel)
        func field(_ v: Float) -> UInt64 { UInt64(bitPattern: Int64(v)) & 0x1fffff }
        return (field(q.x) << 42) | (field(q.y) << 21) | field(q.z)
    }

    func beginScan() {
        guard !scanning else { return }
        scanning = true
        checkpoint = (mesh, weights, misses, voxel, capacityReached)
    }

    func endScan() { scanning = false }

    func undo() {
        guard let previous = checkpoint else { return }
        (mesh, weights, misses, voxel, capacityReached) = previous
        checkpoint = nil
        scanning = false
        reindex()
    }

    func clear() { restore(Geometry()) }

    func restore(_ geometry: Geometry, spacing:Float? = nil) {
        voxel = baseVoxel
        if let spacing, spacing.isFinite, spacing >= baseVoxel, spacing <= 0.21 { voxel = spacing }
        capacityReached = false
        mesh = geometry
        weights = Array(repeating: 1, count: count)
        misses = Array(repeating: 0, count: count)
        scanning = false
        checkpoint = nil
        reindex()
    }

    private func reindex() {
        lookup.removeAll(keepingCapacity: count > 0)
        lookup.reserveCapacity(count)
        cursor = 0
        oldest = .infinity
        for (index, point) in mesh.samples.enumerated() {
            lookup[key(point.position)] = UInt32(index)
            oldest = min(oldest, point.time)
        }
    }

    func erase(center: SIMD3<Float>, radius: Float) {
        checkpoint = nil
        compact { point, _ in simd_distance_squared(point.position, center) > radius * radius }
    }

    func expire(before cutoff: Float) {
        guard oldest < cutoff else { return }
        compact { point, _ in point.time >= cutoff }
    }

    // Rebuild indices atomically. A removed vertex always removes all its
    // incident faces, so neither holes nor unobserved free space get filled.
    private func compact(_ keep: (Sample, Int) -> Bool) {
        var out = Geometry()
        var remap = [UInt32](repeating: .max, count: count)
        var keptWeights = [UInt8]()
        var keptMisses = [UInt8]()
        out.samples.reserveCapacity(count)
        out.indices.reserveCapacity(mesh.indices.count)
        for (i, s) in mesh.samples.enumerated() where keep(s, i) {
            remap[i] = UInt32(out.samples.count)
            out.samples.append(s)
            keptWeights.append(weights[i])
            keptMisses.append(misses[i])
        }
        if out.samples.count != count {
            capacityReached = false
            for i in stride(from: 0, to: mesh.indices.count, by: 3) {
                let a = remap[Int(mesh.indices[i])]
                let b = remap[Int(mesh.indices[i + 1])]
                let c = remap[Int(mesh.indices[i + 2])]
                if a != .max && b != .max && c != .max {
                    out.indices.append(a)
                    out.indices.append(b)
                    out.indices.append(c)
                }
            }
            mesh = out
            weights = keptWeights
            misses = keptMisses
            reindex()
        } else {
            oldest = mesh.samples.reduce(.infinity) { min($0, $1.time) }
        }
    }

    // Samples are appended in acquisition order. A revisit updates time but
    // must not move a sample ahead of the other scan regions in the FIFO.
    // Drop the expensive index and undo references before allocating compact
    // buffers. Never interrupt an active hold, even when releasing the lot.
    @discardableResult func evictOldest(_ number: Int) -> Int {
        let removed = min(number,count)
        guard removed > 0 else { return 0 }
        checkpoint = nil
        lookup = [:]
        capacityReached = false
        if removed == count {
            mesh = Geometry()
            weights = []
            misses = []
            voxel = baseVoxel
        } else {
            mesh.samples = Array(mesh.samples.dropFirst(removed))
            weights = Array(weights.dropFirst(removed))
            misses = Array(misses.dropFirst(removed))
            // Prefix removal maps i to i - removed. A count pass avoids
            // retaining old face capacity or growing a temporary index array.
            let first = UInt32(removed)
            let indices = mesh.indices
            var size = 0
            for i in stride(from:0,to:indices.count,by:3) {
                if min(indices[i],indices[i+1],indices[i+2]) >= first { size += 3 }
            }
            var faces = [UInt32]()
            faces.reserveCapacity(size)
            for i in stride(from:0,to:indices.count,by:3) {
                let a = indices[i], b = indices[i+1], c = indices[i+2]
                if min(a,b,c) < first { continue }
                faces.append(a-first); faces.append(b-first); faces.append(c-first)
            }
            mesh.indices = faces
        }
        reindex()
        return removed
    }

    // Doubling the cell width nests all previous cells inside new cells.
    // Keep an actual measured representative per occupied cell, never drop a
    // whole room by age. Only existing measured faces may survive the remap.
    private func coarsen() {
        voxel *= 2
        var ids = [UInt32](repeating:0,count:count)
        var out = Geometry()
        var kept = [UInt8]()
        lookup.removeAll(keepingCapacity:true)
        out.samples.reserveCapacity(count/2)
        for (i,s) in mesh.samples.enumerated() {
            let key = key(s.position)
            if let id = lookup[key] {
                ids[i] = id
                let j = Int(id)
                let center = (floor(s.position/voxel)+0.5)*voxel
                let old = out.samples[j]
                if simd_distance_squared(s.position,center) < simd_distance_squared(old.position,center) {
                    out.samples[j].position = s.position
                    kept[j] = weights[i]
                }
                out.samples[j].time = max(old.time,s.time)
            } else {
                let id = UInt32(out.samples.count)
                ids[i] = id
                lookup[key] = id
                out.samples.append(s)
                kept.append(weights[i])
            }
        }
        var seen = Set<FaceKey>()
        for i in stride(from:0,to:mesh.indices.count,by:3) {
            let ia = Int(mesh.indices[i]), ib = Int(mesh.indices[i+1]), ic = Int(mesh.indices[i+2])
            let a = ids[ia], b = ids[ib], c = ids[ic]
            guard a != b, b != c, a != c else { continue }
            let p = mesh.samples[ia].position, q = out.samples[Int(a)].position
            let old = simd_cross(mesh.samples[ib].position-p,mesh.samples[ic].position-p)
            let new = simd_cross(out.samples[Int(b)].position-q,out.samples[Int(c)].position-q)
            guard simd_dot(old,new) > 0, seen.insert(FaceKey(a,b,c)).inserted else { continue }
            out.indices.append(a); out.indices.append(b); out.indices.append(c)
        }
        mesh = out
        weights = kept
        misses = Array(repeating:0,count:count)
        oldest = mesh.samples.reduce(Float.infinity) { min($0,$1.time) }
        cursor = 0
    }

    // Repeated captures of a full but stationary view need no regridding.
    private func needsSpace(_ grid:DepthGrid, pose:simd_float4x4, range:Float, limit:Int) -> Bool {
        if count > limit { return true }
        if count + grid.points.count <= limit && mesh.indices.count < limit*9 { return false }
        var fresh = Set<UInt64>()
        for p in grid.points where p.z < 0 && -p.z <= range && simd_length_squared(p) < 10_000 {
            let v = pose * SIMD4(p,1)
            let world = SIMD3(v.x,v.y,v.z)
            guard simd_length_squared(world) < 4e8 else { continue }
            let k = key(world)
            if lookup[k] == nil {
                fresh.insert(k)
                if count+fresh.count > limit || mesh.indices.count >= limit*9 { return true }
            }
        }
        return false
    }

    enum UpdatePolicy {
        case accumulate      // Manual scan: keep all earlier observations.
        case rescan          // Manual scan: compare the entire map on each capture.
        case passive         // Night vision: confirm changes across multiple frames.
    }

    func integrate(_ grid: DepthGrid, pose: simd_float4x4, time: Float, range: Float,
                   policy: UpdatePolicy = .passive, weightLimit: Int = 15, confirmations: Int = 3, budget:Int = Fusion.pointLimit) {
        guard range > 0, time.isFinite else { return }
        // Explicit rescan changes are independent of the capacity policy.
        if policy != .accumulate {
            removeContradictions(grid, pose: pose, range: range, immediate: policy == .rescan, confirmations:confirmations)
        }
        let limit = max(1,min(Self.pointLimit,budget))
        capacityReached = false
        while voxel*2 <= 0.201 && needsSpace(grid,pose:pose,range:range,limit:limit) {
            coarsen()
        }
        let cap = UInt8(max(1,min(64,weightLimit)))
        var remap = [UInt32](repeating: .max, count: grid.points.count)
        let initial = UInt32(count)
        for (i, p) in grid.points.enumerated() {
            guard p.z < 0, -p.z <= range, simd_length_squared(p) < 10_000 else { continue }
            let v = pose * SIMD4<Float>(p, 1)
            let world = SIMD3(v.x, v.y, v.z)
            guard simd_length_squared(world) < 4e8 else { continue }
            let k = key(world)
            if let idx = lookup[k] {
                let j = Int(idx)
                remap[i] = idx
                var sample = mesh.samples[j]
                let delta = (world - sample.position) / Float(min(weights[j],cap) + 1)
                sample.position += delta
                sample.time = time
                mesh.samples[j] = sample
                weights[j] = min(weights[j] + 1, cap)
                misses[j] = 0
            } else if count < limit {
                let idx = UInt32(count)
                lookup[k] = idx
                remap[i] = idx
                mesh.samples.append(Sample(position: world, time: time))
                weights.append(1)
                misses.append(0)
                oldest = min(oldest, time)
            } else { capacityReached = true }
        }

        // Keep measured connectivity only. Avoid stacking a new surface on
        // every revisit. Within this frame deduplicate triangles collapsed
        // onto the same three voxels.
        var added = Set<FaceKey>()
        for i in stride(from: 0, to: grid.triangles.count, by: 3) {
            if mesh.indices.count >= limit*9 { capacityReached = true; break }
            let a = remap[Int(grid.triangles[i])]
            let b = remap[Int(grid.triangles[i+1])]
            let c = remap[Int(grid.triangles[i+2])]
            let high = max(a, b, c)
            guard high != .max, high >= initial, a != b, b != c, a != c else { continue }
            guard added.insert(FaceKey(a,b,c)).inserted else { continue }
            mesh.indices.append(a)
            mesh.indices.append(b)
            mesh.indices.append(c)
        }
    }

    // A farther return is evidence of free space only in front of that
    // return. Unknown pixels, silhouettes and nearer occluders are protected.
    private func removeContradictions(_ grid: DepthGrid, pose: simd_float4x4, range: Float, immediate: Bool, confirmations: Int) {
        let w = grid.width, h = grid.height
        guard count > 0, w >= 3, h >= 3, w*h == grid.points.count,
              let k = grid.intrinsics, k.x > 0, k.y > 0 else { return }
        let inverse = pose.inverse
        let threshold: UInt8 = immediate ? 1 : UInt8(min(10,max(2,confirmations)))
        let budget = immediate ? count : min(count, 20_000)
        var dirty = false
        let offsets = [0, -1, 1, -w, w]
        for _ in 0..<budget {
            let i = cursor
            cursor = (cursor + 1) % count
            let local = inverse * SIMD4(mesh.samples[i].position, 1)
            let z = -local.z
            guard z > 0.08, z < range else { continue }
            let x = (k.x * local.x / z + k.z).rounded()
            let y = (k.w - k.y * local.y / z).rounded()
            guard x >= 1, y >= 1, x < Float(w-1), y < Float(h-1) else { continue }
            let j = Int(y)*w + Int(x)
            let tolerance = voxel < 0.01 ? max(0.012, 0.025*z) : max(0.06, 0.04*z)
            let margin = z + (immediate ? tolerance : max(tolerance*1.5,voxel*4))
            let through = offsets.allSatisfy { offset in
                let depth = -grid.points[j + offset].z
                return depth > margin && depth <= range
            }
            misses[i] = through ? min(threshold, misses[i] + 1) : 0
            if misses[i] >= threshold { dirty = true }
        }
        if dirty {
            let flags = misses
            let next = cursor
            compact { _, i in flags[i] < threshold }
            cursor = next % max(count, 1)
        }
    }
}

extension Fusion {
    // Fraction of subsampled valid returns with a stored neighbor within
    // the voxel-dependent tolerance. Missing depth is excluded and cannot imply an open passage.
    func overlap(_ grid: DepthGrid, pose: simd_float4x4, range: Float) -> Float? {
        var total = 0, recorded = 0
        let radius = voxel * 1.6
        let step = max(1, Int(sqrt(Float(grid.points.count)/450)))
        for y in stride(from:0,to:grid.height,by:step) {
            for x in stride(from:0,to:grid.width,by:step) {
                let p = grid.points[y*grid.width+x]
                guard p.z < 0, -p.z <= range else { continue }
                let v = pose * SIMD4(p,1)
                let q = SIMD3(v.x,v.y,v.z)
                guard simd_length_squared(q) < 4e8 else { continue }
                total += 1
                neighbor: for i in -1...1 {
                    for j in -1...1 {
                        for k in -1...1 {
                            let offset = SIMD3(Float(i),Float(j),Float(k))*voxel
                            if let idx = lookup[key(q+offset)],
                               simd_distance_squared(mesh.samples[Int(idx)].position,q) <= radius*radius {
                                recorded += 1
                                break neighbor
                            }
                        }
                    }
                }
            }
        }
        return total >= 12 ? Float(recorded)/Float(total) : nil
    }
}
