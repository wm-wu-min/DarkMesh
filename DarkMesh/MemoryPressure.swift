import Foundation

/// Headroom is reported for this process, not total physical RAM. Leave room
/// for replacing the GPU buffers and for a copy-on-write geometry snapshot.
struct MemoryPressure {
    static let mb = 1_048_576
    private var lastTrim = -Double.infinity

    mutating func removal(enabled:Bool, points:Int, indices:Int, incoming:Int,
                          maxPoints:Int, available:Int, warning:Bool, now:Double) -> Int {
        guard enabled, points > 0 else { return 0 }
        let full = points + incoming > maxPoints || indices + incoming*6 > maxPoints*9
        let reserve = 280*Self.mb + points*155 + indices*6 + incoming*256
        let low = available < reserve
        guard full || warning || (low && now-lastTrim >= 1.5) else { return 0 }
        lastTrim = now
        let critical = warning || available < reserve/2
        let batch = max(1,points/(critical ? 2 : 4))
        return min(points,max(batch,points+incoming-maxPoints))
    }
}
