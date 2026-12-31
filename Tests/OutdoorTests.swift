import simd

// Synthetic metre offsets stay outside the app target. The local x axis points
// north to exercise yaw estimation rather than assuming a compass alignment.
@main enum OutdoorTests {
    static func main() {
        var helper = OutdoorDrift()
        func walk(_ count: Int, accuracy: Float = 1, age: Double = 0.1,
                  error: (Float) -> Float) {
            helper = OutdoorDrift()
            var previous = SIMD3<Float>.zero
            for i in 0...count*10 {
                let time = Double(i)*0.1
                let x = Float(time)
                helper.track(position:[x,x/10,0],reliable:true,time:time)
                if i%10 == 1 {
                    let at = Float(time-age)
                    helper.fix(eastNorth:[0,at+error(at)],accuracy:accuracy,maxAccuracy:5,time:time-age)
                }
                let offset = helper.result
                precondition(offset.y == 0 && abs(offset.z) < 0.0001)
                precondition(simd_length(offset) <= 0.45001)
                precondition(simd_distance(previous,offset) <= 0.00061)
                previous = offset
            }
        }

        walk(15) { _ in 4 }
        precondition(helper.result == .zero)
        walk(90) { _ in 0 }
        precondition(helper.result == .zero)
        walk(90,accuracy:8) { $0>30 ? 2 : 0 }
        precondition(helper.result == .zero)
        walk(90,age:3) { $0>30 ? 2 : 0 }
        precondition(helper.result == .zero)
        walk(90) { $0 > 30 ? 80 : 0 }
        precondition(helper.result == .zero)
        walk(90) { $0 > 30 && $0 < 32 ? 2 : 0 }
        precondition(helper.result == .zero)
        walk(90) { $0>30 ? 0.3 : 0 }
        precondition(helper.result == .zero)
        walk(90) { min(3,max(0,($0-30)*0.08)) }
        let applied = helper.result
        precondition(applied.x > 0.01 && applied.x < 0.4)
        for i in 901...990 {
            helper.track(position:[90,9,0],reliable:true,time:Double(i)*0.1)
            precondition(helper.result == applied)
        }
        helper.track(position:[95,0,0],reliable:false,time:100)
        helper.fix(eastNorth:[0,105],accuracy:1,maxAccuracy:5,time:100)
        precondition(helper.result == applied)
        helper.pause("停用")
        precondition(helper.result == applied)
        walk(180) { min(3,max(0,($0-30)*0.08)) }
        precondition(abs(helper.result.x-0.45) < 0.001)
        print("PASS horizontal outdoor aid · yaw, time pairing, stale/poor fixes, outliers, tracking loss, stationary, rate and total bounds")
    }
}
