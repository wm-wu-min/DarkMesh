import simd
@main enum RouteTests {
    static func main() {
        var path: [SIMD3<Float>] = [[0,0,0],[1,0,0],[2,0,0],.init(repeating:.nan),[4,0,0]]
        var r = RouteCorrection()
        for i in [0,2,4] { r.controls.append(.init(index:i,original:path[i])) }
        precondition(r.apply([[0,0,0],[2,0.1,0],[9,9,9]],to:&path))
        precondition(path[1].y == 0.025 && path[2].y == 0.05 && path[3].x.isNaN && path[4].x == 4)
        precondition(!r.apply([nil,nil,nil],to:&path))
        var guide = ReturnGuide()
        guide.begin([[0,0,0],[0.4,0,0],[0.8,0,0]])
        guide.update(position:[0.8,0,0],heading:0,reliable:true)
        precondition(guide.status == .guiding && abs(guide.bearing + 90) < 0.001)
        guide.update(position:[0.3,0,0],heading:0,reliable:false)
        precondition(guide.status == .uncertain)
        guide.update(position:.zero,heading:0,reliable:true)
        precondition(guide.status == .reached)
        guide.begin(path)
        precondition(guide.status == .gap)
        print("PASS return bearing, arrival and uncertainty")
        print("PASS bounded route corrections, interpolation, breaks and outlier rejection")
    }
}
