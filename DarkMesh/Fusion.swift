import Foundation
import simd

/// All operations, including snapshots, are serialized by the capture queue.
final class Fusion {
    static let pointLimit = 240_000
    static let indexLimit = pointLimit * 9
    private var voxel: Float
    init(closeUp: Bool = false) { voxel = closeUp ? 0.003 : 0.025 }

    var detailed: Bool { voxel < 0.01 }
    func retainFineDetail() {
        guard !detailed else { return }
        voxel = 0.003
        reindex()
    }

    private var mesh = Geometry()
    private var lookup = [UInt64: UInt32]()
    private var weights = [UInt8]()
    private var misses = [UInt8]()
    private var checkpoint: (Geometry, [UInt8], [UInt8])?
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
        checkpoint = (mesh, weights, misses)
    }

    func endScan() { scanning = false }

    func undo() {
        guard let previous = checkpoint else { return }
        (mesh, weights, misses) = previous
        checkpoint = nil
        scanning = false
        reindex()
    }

    func clear() { restore(Geometry()) }

    func restore(_ geometry: Geometry) {
        mesh = geometry
        weights = Array(repeating: 1, count: count)
        misses = Array(repeating: 0, count: count)
        scanning = false
        checkpoint = nil
        reindex()
    }

    private func reindex() {
        lookup.removeAll(keepingCapacity: true)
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

    enum UpdatePolicy {
        case accumulate      // Manual scan: keep all earlier observations.
        case rescan          // Manual scan: compare the entire map on each capture.
        case passive         // Night vision: confirm changes across multiple frames.
    }

    func integrate(_ grid: DepthGrid, pose: simd_float4x4, time: Float, range: Float,
                   policy: UpdatePolicy = .passive, weightLimit: Int = 15, confirmations: Int = 3) {
        guard range > 0, time.isFinite else { return }
        // Reclaim confirmed empty voxels before evicting unrelated map data.
        if policy != .accumulate {
            removeContradictions(grid, pose: pose, range: range, immediate: policy == .rescan, confirmations:confirmations)
        }
        if count >= Self.pointLimit {
            // Evict the least recently seen quarter. Break timestamp ties by
            // insertion order to avoid discarding an entire large sweep.
            let times = mesh.samples.map(\.time).sorted()
            let limit = times[count / 4]
            var tied = count / 4 - times.prefix(while: { $0 < limit }).count
            compact { s, _ in
                if s.time == limit && tied > 0 { tied -= 1; return false }
                return s.time >= limit
            }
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
            } else if count < Self.pointLimit {
                let idx = UInt32(count)
                lookup[k] = idx
                remap[i] = idx
                mesh.samples.append(Sample(position: world, time: time))
                weights.append(1)
                misses.append(0)
                oldest = min(oldest, time)
            }
        }

        // Keep measured connectivity only. Avoid stacking a new surface on
        // every revisit. Within this frame deduplicate triangles collapsed
        // onto the same three voxels (indices fit comfortably in 20 bits).
        var added = Set<UInt64>()
        for i in stride(from: 0, to: grid.triangles.count, by: 3) {
            if mesh.indices.count >= Self.indexLimit { break }
            let a = remap[Int(grid.triangles[i])]
            let b = remap[Int(grid.triangles[i+1])]
            let c = remap[Int(grid.triangles[i+2])]
            let high = max(a, b, c)
            guard high != .max, high >= initial, a != b, b != c, a != c else { continue }
            let low = min(a, b, c)
            let mid = a ^ b ^ c ^ low ^ high
            let code = UInt64(low) | (UInt64(mid) << 20) | (UInt64(high) << 40)
            guard added.insert(code).inserted else { continue }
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
