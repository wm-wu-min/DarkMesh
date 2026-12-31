@main enum MemoryTests {
    static func main() {
        var control = MemoryPressure()
        func trim(_ available:Int,warning:Bool=false,enabled:Bool=true,points:Int=2_500_000,now:Double=1) -> Int {
            control.removal(enabled:enabled,points:points,indices:points*6,incoming:49000,
                maxPoints:7_000_000,available:available*MemoryPressure.mb,warning:warning,now:now)
        }
        precondition(trim(3000) == 0)
        precondition(trim(50,warning:true,enabled:false) == 0)
        precondition(trim(620) == 625_000)
        precondition(trim(620,now:1.2) == 0)
        precondition(trim(3000,warning:true) == 1_250_000)
        precondition(trim(0,points:0) == 0)
        precondition(trim(3500,points:6_990_000) >= 39_000)
        print("PASS memory policy, fixed opt-out, dynamic growth, warning, cooldown and buffer boundary")
    }
}
