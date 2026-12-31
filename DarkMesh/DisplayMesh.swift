import simd
#if os(iOS)
import os
#endif

/// Display only. Every surviving vertex is an original world-space sample.
/// The target is soft: boundaries, creases, and sparse fragments take precedence.
enum DisplayMesh {
    static func simplify(_ mesh: Geometry, fraction: Float) -> [UInt32] {
        guard fraction.isFinite, fraction > 0 else { return [] }
        guard fraction < 1 else { return mesh.indices }
        let n = mesh.samples.count
        guard n > 2, n <= Int(Int32.max), mesh.indices.count <= Int(Int32.max) else { return mesh.indices }
        #if os(iOS) && !targetEnvironment(simulator)
        // The full mesh already exists. Skip the optional simplification if
        // its adjacency, deduplication and temporary face buffers do not fit.
        let scratch = n*24 + mesh.indices.count*24
        guard scratch + 96*1024*1024 < os_proc_available_memory() else { return mesh.indices }
        #endif
        let points = mesh.samples.map(\.position)
        var faces = unique(mesh.indices, count:n)
        let goal = max(1,Int((Float(faces.count/3)*fraction).rounded()))
        guard faces.count/3 > goal else { return faces }

        // Each pass contracts an independent set. No two moved vertices
        // belong to the same triangle, so local orientation tests stay valid.
        var head = [Int32](repeating:-1,count:n)
        var next = [Int32](repeating:0,count:faces.count)
        var blocked = [UInt8](repeating:0,count:n)
        var changed = false
        for pass: UInt8 in 1...7 {
            var budget = (faces.count/3 - goal)/2
            if budget <= 0 { break }
            head.withUnsafeMutableBufferPointer { $0.update(repeating:-1) }
            for i in faces.indices {
                let v = Int(faces[i])
                next[i] = head[v]
                head[v] = Int32(i)
            }
            let before = budget
            // A fixed interleaving spreads the work across the whole map even
            // when only a few faces need removing. No per-frame random choices.
            for phase in 0..<31 {
                if budget == 0 { break }
                for v in stride(from:phase*13 % 31, to:n, by:31) {
                    guard head[v] >= 0, blocked[v] != pass else { continue }
                    guard let target = candidate(v,faces,head,next,points) else { continue }
                    var i = Int(head[v])
                    while i >= 0 {
                        let a = i%3 == 2 ? i-2 : i+1
                        let b = i%3 == 0 ? i+2 : i-1
                        blocked[Int(faces[a])] = pass
                        blocked[Int(faces[b])] = pass
                        faces[i] = target
                        i = Int(next[i])
                    }
                    budget -= 1
                    if budget == 0 { break }
                }
            }
            if before == budget { break }
            changed = true
            var at = 0
            for i in stride(from:0,to:faces.count,by:3) {
                let a = faces[i], b = faces[i+1], c = faces[i+2]
                if a == b || b == c || c == a { continue }
                faces[at] = a; faces[at+1] = b; faces[at+2] = c
                at += 3
            }
            faces.removeLast(faces.count-at)
        }
        return changed ? unique(faces,count:n) : faces
    }

    // Every incident face contributes a directed edge opposite the vertex.
    // Require a closed fan, and only collapse onto a neighbor in that fan.
    private static func candidate(_ v:Int, _ faces:[UInt32], _ head:[Int32], _ next:[Int32],
                                  _ points:[SIMD3<Float>]) -> UInt32? {
        let p = points[v]
        var i = Int(head[v]), degree = 0
        var from = SIMD16<UInt32>.zero, to = SIMD16<UInt32>.zero
        var best = Float.infinity, target = v
        while i >= 0 {
            if degree >= 16 { return nil }
            let a = faces[i%3 == 2 ? i-2 : i+1], b = faces[i%3 == 0 ? i+2 : i-1]
            from[degree] = a
            to[degree] = b
            degree += 1
            let d = simd_distance_squared(points[Int(a)],p)
            if d < best { target = Int(a); best = d }
            i = Int(next[i])
        }
        guard degree >= 3, best > 0, best.isFinite else { return nil }
        // Reject disconnected fans around a shared vertex. They can have
        // perfectly balanced edge counts while representing different sheets.
        var cursor = to[0], remaining = (1 << degree)-2
        while remaining != 0 {
            var bits = remaining, match = -1
            while bits != 0 {
                let j = bits.trailingZeroBitCount
                if from[j] == cursor {
                    if match >= 0 { return nil }
                    match = j
                }
                bits &= bits-1
            }
            if match < 0 || cursor == from[0] { return nil }
            remaining &= ~(1 << match)
            cursor = to[match]
        }
        guard cursor == from[0] else { return nil }
        let q = points[target]
        var axis = SIMD3<Float>.zero, shared = 0
        i = Int(head[v])
        while i >= 0 {
            let a = Int(faces[i%3 == 2 ? i-2 : i+1]), b = Int(faces[i%3 == 0 ? i+2 : i-1])
            let x = points[a], y = points[b]
            let normal = simd_cross(x-p,y-p)
            let area = simd_length_squared(normal)
            guard area > 1e-19 else { return nil }
            if i == Int(head[v]) { axis = simd_normalize(normal) }
            // Do not move a corner shared by substantially different normals.
            let along = simd_dot(axis,normal)
            guard along > 0, along*along > 0.57*area else { return nil }
            if a == target || b == target {
                shared += 1
            } else {
                let after = simd_cross(x-q,y-q)
                let dot = simd_dot(after,normal)
                guard dot > 0.06*area, dot*dot > 0.75*area*simd_length_squared(after) else { return nil }
            }
            i = Int(next[i])
        }
        return shared == 2 ? UInt32(target) : nil
    }

    private static func unique(_ faces:[UInt32], count:Int) -> [UInt32] {
        var result = [UInt32](), seen = Set<FaceKey>()
        result.reserveCapacity(faces.count)
        seen.reserveCapacity(faces.count/3)
        for i in stride(from:0,to:faces.count-2,by:3) {
            let a = faces[i], b = faces[i+1], c = faces[i+2]
            guard max(a,b,c) < count, a != b, b != c, c != a else { continue }
            if seen.insert(FaceKey(a,b,c)).inserted {
                result.append(a); result.append(b); result.append(c)
            }
        }
        return result
    }
}
