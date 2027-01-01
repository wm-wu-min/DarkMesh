// Isolated deterministic reference signals, never included in the app.
import Foundation
import simd

@main enum InertialTests {
    typealias V = SIMD3<Float>
    static let q = simd_quatf(angle:0,axis:[0,1,0])
    static let bias = V(0.008,0.012,-0.021)
    static func reading(_ i:Int, _ x:Float=0, _ rate:Float=0, _ attitude:simd_quatf=q) -> MotionReading {
        MotionReading(time:Double(i)/100,attitude:attitude,
                      acceleration:attitude.act(bias)+V(x,0,0),rate:rate)
    }
    static func grid(shift:Int=0, features:Bool=false, z:Float=2) -> DepthGrid {
        var points = [V]()
        for y in 0..<120 {
            for x in 0..<160 {
                let u = (x+shift)/6, v = y/6
                let p = (u*37+v*13+u*v*11+u*u*3)%29
                let distance = features ? z + Float(p)*0.006 : z
                points.append(V(Float(x-80)/128,Float(60-y)/128,-1)*distance)
            }
        }
        return DepthGrid(width:160,height:120,points:points,triangles:[],intrinsics:[128,128,80,60])
    }

    static func main() {
        var nav = NavigationSettings()
        nav.policy = .geometry
        let tracker = Tracker()
        let wall = grid()
        var model = Inertial()
        for i in 0...60 {
            let s = reading(i)
            model.ingest(s)
            tracker.ingest(s)
        }
        precondition(model.calibrated && model.stationary)
        model.anchor(time:0.60,measuredVelocity:nil)
        let origin = tracker.estimate(grid:wall,arPose:nil,timestamp:0.60,attitude:q,settings:nav)
        precondition(origin.reliable && origin.label == "静止原点")
        var written = 0
        for i in 61...160 {
            // 0.2 s at 1 m/s², 0.3 s coasting, then symmetric braking.
            let x:Float = i <= 80 ? 1 : i <= 110 ? 0 : i <= 130 ? -1 : 0
            let input = reading(i,x)
            model.ingest(input)
            tracker.ingest(input)
            if i%3 == 0 {
                let frame = tracker.estimate(grid:wall,arPose:nil,timestamp:input.time,attitude:q,settings:nav)
                precondition(frame.estimated && !frame.reliable)
                if frame.supported { written += 1 }
                if i >= 135 { precondition(abs(frame.pose[3].x-0.10) < 0.002) }
            }
        }
        precondition(model.stationary && written >= 30)
        precondition(simd_distance(model.delta,V(0.10,0,0)) < 0.002)
        precondition(model.prediction(at:1.6,horizon:0.5) == nil)
        tracker.ingest(reading(161))
        let conflict = tracker.estimate(grid:grid(z:1),arPose:nil,timestamp:1.61,attitude:q,settings:nav)
        precondition(conflict.estimated && !conflict.supported)
        for i in 162...225 { tracker.ingest(reading(i)) }
        let expired = tracker.estimate(grid:wall,arPose:nil,timestamp:2.25,attitude:q,settings:nav)
        precondition(!expired.estimated && !expired.reliable && !expired.supported)
        model.ingest(reading(190))
        precondition(!model.calibrated && model.prediction(at:1.9,horizon:3) == nil)
        for i in 191...290 { model.ingest(reading(i,0,0.7)) }
        precondition(!model.calibrated)
        print("PASS rest calibration, zero velocity, 10 cm translation, conflicting depth, timeout and gaps (\(written) supported frames)")

        // Pure rotation with a fixed accelerometer bias in device axes.
        model = Inertial()
        for i in 0...55 { model.ingest(reading(i)) }
        model.anchor(time:0.55,measuredVelocity:nil)
        for i in 56...155 {
            let yaw = simd_quatf(angle:Float(i-55)*0.012,axis:[0,1,0])
            model.ingest(reading(i,0,1.2,yaw))
        }
        precondition(simd_length(model.delta) < 0.0005)
        print("PASS rotation with device-axis acceleration bias")

        let field = grid(features:true)
        let start = ProcessInfo.processInfo.systemUptime
        var fit:V?
        for _ in 0..<20 { fit = DepthLandmarks.match(reference:field,current:grid(shift:3,features:true),rotation:q,guess:.zero) }
        let ms = (ProcessInfo.processInfo.systemUptime-start)*50
        guard let fit else { fatalError("No depth feature match") }
        precondition(simd_distance(fit,V(3*2.08/128,0,0)) < 0.003)
        precondition(DepthLandmarks.match(reference:wall,current:wall,rotation:q,guess:.zero) == nil)
        print(String(format:"PASS depth patch correspondences, untextured plane rejection, estimated %.4f m · %.2f ms",fit.x,ms))

        let visual = Tracker()
        let seed = matrix_identity_float4x4
        nav.policy = .hybrid
        _ = visual.estimate(grid:wall,arPose:seed,timestamp:0,attitude:q,settings:nav)
        let photo = visual.estimate(grid:wall,arPose:nil,timestamp:0.03,attitude:q,settings:nav,visualDelta:V(0.018,0,0))
        precondition(photo.reliable && photo.label == "图像＋深度" && abs(photo.pose[3].x-0.018)<0.001)
        let bad = visual.estimate(grid:grid(z:1),arPose:nil,timestamp:0.06,attitude:q,settings:nav,visualDelta:V(0.018,0,0))
        precondition(!bad.reliable)
        print("PASS image motion requires consistent measured depth")

        func observer(gap: Bool) -> TrackingResult {
            let local = Tracker()
            var settings = NavigationSettings()
            settings.policy = .geometry
            settings.strict = true
            for i in 0...60 { local.ingest(reading(i)) }
            _ = local.estimate(grid:wall,arPose:seed,timestamp:0.60,attitude:q,settings:settings)
            var ar = seed
            for i in 1...30 {
                ar[3].x = Float(i)*0.018
                let source = gap && i == 15 ? nil : ar
                let f = local.estimate(grid:wall,arPose:source,timestamp:0.60+Double(i)/30,attitude:q,settings:settings)
                precondition(!f.usedAR && abs(f.pose[3].x) < 0.001)
            }
            precondition(local.canResumeAR != gap)
            settings.policy = .hybrid
            var final = origin
            for i in 1...8 {
                final = local.estimate(grid:wall,arPose:ar,timestamp:1.6+Double(i)/30,attitude:q,settings:settings)
            }
            return final
        }
        let resumed = observer(gap:false)
        precondition(resumed.usedAR && resumed.reliable && abs(resumed.pose[3].x-0.54) < 0.001)
        precondition(!observer(gap:true).reliable)
        print("PASS manual handoff after continuous visual tracking, interrupted handoff rejected")
        let switching = Tracker()
        for i in 0...60 { switching.ingest(reading(i)) }
        var toggles = NavigationSettings()
        let confirmed = switching.estimate(grid:wall,arPose:seed,timestamp:0.6,attitude:q,settings:toggles)
        precondition(confirmed.usedAR && confirmed.reliable && switching.calibrated)
        toggles.policy = .geometry
        var shifted = seed
        for i in 1...30 {
            switching.ingest(reading(i+60))
            shifted[3].x = Float(i)*0.004
            let f = switching.estimate(grid:wall,arPose:shifted,timestamp:Double(i+60)/100,attitude:q,settings:toggles)
            precondition(f.estimated && !f.usedAR && switching.canResumeAR && switching.calibrated)
        }
        toggles.policy = .hybrid
        let returned = switching.estimate(grid:wall,arPose:shifted,timestamp:0.91,attitude:q,settings:toggles)
        precondition(returned.usedAR && returned.reliable && abs(returned.pose[3].x-0.12) < 0.001)
        print("PASS round trip from automatic to geometry and back without a new geometric lock")
        let cold = Tracker()
        var strict = NavigationSettings()
        strict.strict = true
        for i in 0...60 { cold.ingest(reading(i)) }
        let tentative = cold.estimate(grid:wall,arPose:nil,timestamp:0.6,attitude:q,settings:strict)
        precondition(tentative.verifying && !tentative.reliable)
        for i in 1...3 {
            let frame = cold.estimate(grid:wall,arPose:seed,timestamp:0.6+Double(i)/60,attitude:q,settings:strict)
            precondition(frame.usedAR && frame.reliable == (i == 3))
        }
        let prior = Tracker()
        for i in 0...60 { prior.ingest(reading(i)) }
        let existing = prior.estimate(grid:wall,arPose:nil,timestamp:0.6,attitude:q)
        precondition(existing.reliable)
        var distant = seed
        distant[3].x = 0.8
        let refused = prior.estimate(grid:wall,arPose:distant,timestamp:0.62,attitude:q,settings:strict)
        precondition(!refused.usedAR && !refused.reliable)
        print("PASS immediate visual cold start with strict verification, existing frame protected")

        // A flat initial scene gives no lateral constraints. The camera
        // acquires a second wall and floor around the edge of the view.
        var structured = wall
        structured.points = wall.points.map { p in
            let distance = min(1, p.x > 0 ? 1.02/p.x : 1, p.y < 0 ? -0.83/p.y : 1)
            return p*distance
        }
        let corner = Tracker()
        nav.policy = .geometry
        for i in 0...60 { corner.ingest(reading(i)) }
        _ = corner.estimate(grid:wall,arPose:nil,timestamp:0.6,attitude:q,settings:nav)
        var acquired = false
        for i in 61...80 {
            corner.ingest(reading(i))
            let result = corner.estimate(grid:structured,arPose:nil,timestamp:Double(i)/100,
                                         attitude:q,settings:nav)
            if result.reliable && result.label == "惯性＋深度重捕" { acquired = true }
        }
        precondition(acquired)
        print("PASS recovery when new wall and floor enter a flat view")
    }
}
