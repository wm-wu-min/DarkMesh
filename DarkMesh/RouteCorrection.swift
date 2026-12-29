import simd

/// Sparse ARKit anchors act as control points for already recorded route
/// segments. Only small, persistent corrections in the same frame are used.
struct RouteCorrection {
    struct Control {
        var index: Int
        var original: SIMD3<Float>
        var offset = SIMD3<Float>.zero
    }
    var controls: [Control] = []

    mutating func apply(_ estimates: [SIMD3<Float>?], to path: inout [SIMD3<Float>]) -> Bool {
        guard estimates.count == controls.count, !controls.isEmpty else { return false }
        var changes = [SIMD3<Float>](repeating:.zero,count:controls.count)
        var dirty = false
        for i in controls.indices {
            guard let target = estimates[i] else { continue }
            let offset = target-controls[i].original
            let d = offset-controls[i].offset
            guard simd_length(offset) < 0.25, simd_length(d) > 0.012 else { continue }
            changes[i] = d*0.5
            controls[i].offset += changes[i]
            dirty = true
        }
        guard dirty else { return false }
        var j = 0
        for i in path.indices where i >= controls[0].index && path[i].x.isFinite {
            while j+1 < controls.count && controls[j+1].index <= i { j += 1 }
            if j+1 < controls.count {
                let t = Float(i-controls[j].index)/Float(controls[j+1].index-controls[j].index)
                path[i] += changes[j]*(1-t)+changes[j+1]*t
            } else {
                let t = Float(i-controls[j].index)/Float(max(1,path.count-1-controls[j].index))
                path[i] += changes[j]*(1-t)
            }
        }
        return true
    }
}
