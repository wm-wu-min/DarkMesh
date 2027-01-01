import Foundation

@main enum ExposureTests {
    static func main() throws {
        let cases = try JSONDecoder().decode([ExposureProfile].self,from:JSONEncoder().encode(ExposureProfile.allCases))
        precondition(cases == [.system,.lowLight,.manual])
        var gate = DimGate()
        precondition(!gate.observe(product:16.6*696,insufficient:false,time:0))
        precondition(gate.observe(product:16.6*5191,insufficient:false,time:0.2))
        precondition(gate.observe(product:0,insufficient:false,time:0.8))
        precondition(!gate.observe(product:0,insufficient:false,time:1))
        precondition(gate.observe(product:.nan,insufficient:true,time:1.1))
        precondition(!gate.observe(product:.infinity,insufficient:false,time:2))
        var meter = ExposureMeter()
        func observe(_ ms:Float,_ iso:Float,_ ev:Float = 0) -> Bool {
            meter.observe(milliseconds:ms,iso:iso,offset:ev)
        }
        precondition(!observe(16,1600) && !observe(4,120))
        precondition(!observe(16,1600) && observe(16,1600))
        precondition(observe(10,450) && observe(10,450))
        precondition(observe(4,120) && !observe(4,120))
        precondition(!observe(3,80,-2) && observe(3,80,-2))
        precondition(observe(.nan,100))
        print("PASS exposure profile round trip and low-light hysteresis")

        func manual(_ ms:Float,_ iso:Float,ar:Bool = true,frame:Double = 1/60,
                    low:Double = 1/2000,high:Double = 0.1)
            -> (seconds:Double,iso:Float,clipped:Bool)? {
            ExposureMeter.manual(milliseconds:ms,iso:iso,ar:ar,frame:frame,
                                 minimum:low,maximum:high,minISO:80,maxISO:2400)
        }
        let regular = manual(10,1200)!
        precondition(regular.seconds == 0.01 && regular.iso == 1200 && !regular.clipped)
        let dark = manual(50,6400)!
        precondition(dark.seconds == 1.0/60 && dark.iso == 2400 && dark.clipped)
        let bright = manual(0.1,30)!
        precondition(bright.seconds == 1.0/2000 && bright.iso == 80 && bright.clipped)
        precondition(manual(90,600,frame:0.1)?.seconds == 1.0/30)
        precondition(manual(90,600,ar:false,frame:0.1)?.seconds == 1.0/15)
        precondition(manual(50,600,frame:0.1,high:0.01)?.seconds == 0.01)
        precondition(manual(.nan,100) == nil && manual(10,.infinity) == nil)
        precondition(manual(10,100,frame:0) == nil && manual(10,100,low:0.04) == nil)
        print("PASS manual exposure bounds, ISO, invalid format and frame duration limits")
    }
}
