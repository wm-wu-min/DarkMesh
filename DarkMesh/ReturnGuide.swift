import simd

/// Uses only the last continuous segment at the moment the guide is enabled.
/// New route samples still record the return trip but cannot move the target.
struct ReturnGuide {
    enum Status: Equatable {
        case idle, guiding, uncertain, reached, gap
    }
    private var targets = [SIMD3<Float>]()
    private var endsAtGap = false
    private(set) var status: Status = .idle
    private(set) var bearing: Float = 0
    private(set) var remaining: Float = 0
    private var lengths = [Float]()

    mutating func begin(_ path: [SIMD3<Float>]) {
        self = ReturnGuide()
        for p in path.reversed() {
            if !p.x.isFinite { endsAtGap = true; break }
            targets.append(p)
        }
        guard targets.count >= 2 else { status = .gap; return }
        targets.reverse()
        lengths = [0]
        for i in 1..<targets.count {
            lengths.append(lengths[i-1]+simd_distance(targets[i-1],targets[i]))
        }
        status = .guiding
    }

    mutating func update(position: SIMD3<Float>, heading: Float, reliable: Bool) {
        guard status == .guiding || status == .uncertain else { return }
        guard reliable else { status = .uncertain; return }
        while let p = targets.last, simd_distance(p,position) < (targets.count > 1 ? 0.47 : 0.28) {
            targets.removeLast()
            lengths.removeLast()
        }
        guard let p = targets.last else {
            status = endsAtGap ? .gap : .reached
            remaining = 0
            return
        }
        let v = p-position
        remaining = (lengths.last ?? 0) + simd_length(v)
        guard simd_length(v) < 1.8 && v.x*v.x+v.z*v.z > 0.025 else {
            status = .uncertain
            return
        }
        bearing = atan2(v.x,-v.z)*180 / .pi - heading
        status = .guiding
    }
}
