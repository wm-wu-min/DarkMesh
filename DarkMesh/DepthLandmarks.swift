import simd

/// Match measured depth patches with a motion-compensated search. The search
/// returns camera translation in the reference camera frame, never new points.
enum DepthLandmarks {
    typealias V = SIMD3<Float>
    static func overlap(reference:DepthGrid, current:DepthGrid, rotation:simd_quatf,
                        offset:V, strict:Bool) -> Bool {
        guard let k = reference.intrinsics, reference.width*reference.height == reference.points.count else { return false }
        var valid = 0, seen = 0, inliers = 0, regions = 0
        let step = max(1,current.points.count/1200)
        for index in stride(from:0,to:current.points.count,by:step) {
            let p = current.points[index]
            guard p.z < -0.1, simd_length_squared(p) < 36 else { continue }
            valid += 1
            let q = rotation.act(p)+offset
            guard q.z < -0.08 else { continue }
            let x = k.z-k.x*q.x/q.z+0.5, y = k.w+k.y*q.y/q.z+0.5
            guard x >= 0, y >= 0, x < Float(reference.width), y < Float(reference.height) else { continue }
            let z = reference.points[Int(y)*reference.width+Int(x)].z
            guard z.isFinite else { continue }
            seen += 1
            if abs(z-q.z) < min(0.052,0.010-0.012*q.z) {
                inliers += 1
                regions |= 1 << ((Int(y)*2/reference.height)*2+Int(x)*2/reference.width)
            }
        }
        return seen >= 65 && seen*100 >= valid*(strict ? 58 : 42) &&
            inliers*100 >= seen*(strict ? 88 : 78) && regions.nonzeroBitCount >= 3
    }

    static func match(reference a:DepthGrid, current b:DepthGrid, rotation r:simd_quatf,
                      guess:V) -> V? {
        let w = a.width, h = a.height
        guard w == b.width, h == b.height, w >= 64, h >= 48,
              a.points.count == w*h, b.points.count == w*h,
              let k = b.intrinsics, let old = a.intrinsics,
              abs(k.x-old.x) < 0.03*k.x, abs(k.y-old.y) < 0.03*k.y,
              abs(r.real) > 0.985 else { return nil }
        let inverse = r.inverse
        let radius = max(2,min(5,w/52)), search = 6
        // Mix immediate neighbours and two larger radii. A single radius
        // aliases small repeated steps and makes adjacent pixels identical.
        var offsets = [-1,1,-w,w,-w-1,w-1,w+1,1-w].map { $0*radius }
        offsets += [-2,2,-2*w,2*w].map { $0*radius }
        offsets += [-1,1,-w,w]
        if radius > 2 { offsets += [-2,2,-2*w,2*w] }
        let margin = radius*2
        var votes = [(V,Int,Float)]()
        var patch = [Float](repeating:.nan,count:offsets.count)
        let axis = inverse.act(V(0,0,1))
        for by in 0..<8 {
            for bx in 0..<10 {
                var bestIndex = -1, salience:Float = 0
                let loX = max(margin,bx*w/10), hiX = min(w-margin,(bx+1)*w/10)
                let loY = max(margin,by*h/8), hiY = min(h-margin,(by+1)*h/8)
                // Prefer depth changes in two directions, skip planar interiors.
                for y in stride(from:loY,to:hiY,by:2) {
                    for x in stride(from:loX,to:hiX,by:2) {
                        let i = y*w+x, z = a.points[i].z
                        guard z < -0.12, z > -4.5 else { continue }
                        let dx = abs(a.points[i-radius].z+a.points[i+radius].z-2*z)
                        let dy = abs(a.points[i-radius*w].z+a.points[i+radius*w].z-2*z)
                        guard dx.isFinite, dy.isFinite else { continue }
                        let score = min(dx,dy) + 0.12*max(dx,dy)
                        if score > salience && score > 0.007-0.007*z {
                            salience = score; bestIndex = i
                        }
                    }
                }
                guard bestIndex >= 0 else { continue }
                let p = a.points[bestIndex], estimated = inverse.act(p-guess)
                guard estimated.z < -0.1 else { continue }
                let x = k.z-k.x*estimated.x/estimated.z+0.5, y = k.w+k.y*estimated.y/estimated.z+0.5
                let border = margin+search
                guard x >= Float(border), y >= Float(border), x < Float(w-border), y < Float(h-border) else { continue }
                for n in offsets.indices { patch[n] = a.points[bestIndex+offsets[n]].z-p.z }
                let cx = Int(x), cy = Int(y)
                var best = Float.infinity, second = best, picked = -1
                let tolerance = 0.007-0.007*p.z
                for dy in -search...search {
                    for dx in -search...search {
                        let j = (cy+dy)*w+cx+dx, q = b.points[j]
                        guard abs(q.z-estimated.z) < min(0.18,0.045-0.09*p.z) else { continue }
                        var sum:Float = 0, count = 0
                        for n in offsets.indices {
                            let error = abs(simd_dot(axis,b.points[j+offsets[n]]-q)-patch[n])
                            if error.isFinite { sum += min(error,4*tolerance); count += 1 }
                        }
                        guard count*4 >= 3*offsets.count else { continue }
                        let score = sum/Float(count)
                        if score < best { second = best; best = score; picked = j }
                        else if score < second { second = score }
                    }
                }
                guard picked >= 0, best < tolerance, second.isFinite,
                      second > best*1.18 + 0.001 else { continue }
                let t = p-r.act(b.points[picked])
                let limit = min(0.050,0.007-1.6*p.z/k.x)
                guard simd_distance(t,guess) < 0.18 else { continue }
                votes.append((t,(by/4)*2+bx/5,limit))
            }
        }
        guard votes.count >= 7 else { return nil }
        func median(_ i:Int) -> Float { votes.map { $0.0[i] }.sorted()[votes.count/2] }
        let mid = V(median(0),median(1),median(2))
        var count = 0, regions = 0, sum = V.zero
        for (position,region,limit) in votes where simd_distance(position,mid) <= limit {
            count += 1; sum += position; regions |= 1 << region
        }
        guard count >= 6, count*5 >= votes.count*3, regions.nonzeroBitCount >= 3 else { return nil }
        let offset = sum/Float(count)
        return overlap(reference:a,current:b,rotation:r,offset:offset,strict:false) ? offset : nil
    }
}
