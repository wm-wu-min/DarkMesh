// Standalone macOS checks. Synthetic rays never enter the app target.
// swiftc -O DarkMesh/{Types,ExposureControl,Inertial,DepthLandmarks,Tracking,Fusion}.swift Tests/TrackingTests.swift -o /tmp/dm-track && /tmp/dm-track
import Foundation
import simd

@main
enum TrackingTests {
    typealias V = SIMD3<Float>
    static let identity = simd_quatf(ix: 0, iy: 0, iz: 0, r: 1)

    // Raycast a corner (or a single, translation-ambiguous plane).
    static func fixture(_ eye: V = .zero, _ rotation: simd_quatf = identity, wall: Bool = false) -> DepthGrid {
        var samples = [V]()
        for y in 0..<96 {
            for x in 0..<128 {
                let ray = V((Float(x)-64)/92, (48-Float(y))/92, -1)
                let dir = rotation.act(ray)
                var distance = (-3 - eye.z) / dir.z
                if !wall {
                    if dir.x > 0 { distance = min(distance, (1 - eye.x) / dir.x) }
                    if dir.y < 0 { distance = min(distance, (-0.7 - eye.y) / dir.y) }
                }
                samples.append(ray * distance)
            }
        }
        return DepthGrid(width: 128, height: 96, points: samples, triangles: [])
    }

    static func driftRegression() {
        let corner = fixture(), origin = matrix_identity_float4x4
        var settings = NavigationSettings()
        let t = Tracker()
        var time = 0.0
        @discardableResult func frame(_ grid:DepthGrid, _ angle:Float, _ ar:simd_float4x4? = nil) -> TrackingResult {
            time += 1/30.0
            return t.estimate(grid:grid,arPose:ar,timestamp:time,
                attitude:simd_quatf(angle:angle,axis:[0,1,0]),settings:settings)
        }
        frame(corner,0,origin)
        for _ in 0..<15 { frame(corner,0) }
        var reset = origin
        reset[3].x = 0.11
        let jump = frame(corner,0,reset)
        let after = frame(corner,0,reset)
        print("AR reacquisition, unchanged depth (m)",jump.pose[3].x,after.pose[3].x)
        precondition(jump.reliable && jump.usedAR && after.reliable && after.usedAR)
        precondition(abs(jump.pose[3].x) < 0.003 && abs(after.pose[3].x) < 0.003)
        t.reset()
        settings.policy = .geometry
        frame(corner,0)
        var accepted = 0, error:Float = 0, heading:Float = 0
        for i in 0...90 {
            let result = frame(corner,Float(i) * 0.00045)
            if result.reliable {
                accepted += 1
                error = max(error,simd_distance(result.pose[3],origin[3]))
                heading = max(heading,abs(result.pose[2].x))
            }
        }
        print("Static scene with IMU yaw bias, accepted / worst shift (m) / yaw sine",accepted,error,heading)
        precondition(accepted >= 90 && error < 0.003 && heading < 0.002)
        t.reset()
        frame(corner,0)
        var worst:Float = 0, valid = 0
        for i in 0...90 {
            let angle = 0.32*sin(Float(i)*0.04)
            let q = simd_quatf(angle:angle,axis:[0,1,0])
            let eye = V(0.1*sin(Float(i)*0.04),0,-Float(i)*0.001)
            let result = frame(fixture(eye,q),angle + Float(i)*0.0003)
            if result.reliable {
                worst = max(worst,simd_distance(result.pose[3],SIMD4(eye,1)))
                valid += 1
            }
        }
        print("Moving scene with yaw bias, accepted / worst shift (m)",valid,worst)
        precondition(valid >= 70 && worst < 0.012)
        // Independently lost returns on a textured corner. Missing values
        // must never become vertices, even when estimating surface normals.
        func withHoles(_ grid:DepthGrid,_ seed:UInt32) -> DepthGrid {
            var g = grid
            var rng = seed
            for index in g.points.indices {
                rng = rng &* 1664525 &+ 1013904223
                if (rng >> 24) < 64 {
                    g.points[index] = V(repeating:.nan)
                } else {
                    g.points[index] *= 1 + Float(Int(rng & 1023)-512)*0.000003
                }
            }
            return g
        }
        t.reset()
        frame(withHoles(corner,1000),0)
        valid = 0
        worst = 0
        for i in 1...50 {
            let eye = V(Float(i)*0.0009,0,0)
            let result = frame(withHoles(fixture(eye),UInt32(i)),Float(i)*0.0002)
            if result.reliable {
                worst = max(worst,simd_distance(result.pose[3],SIMD4(eye,1)))
                valid += 1
            }
        }
        print("Depth gaps, accepted / worst shift (m)",valid,worst)
        precondition(valid >= 48 && worst < 0.008)
        t.reset()
        let plane = fixture(wall:true)
        for i in 1...20 {
            let frame = frame(withHoles(plane,UInt32(i)),Float(i)*0.0002)
            precondition(!frame.reliable)
        }
        // Keep healthy visual tracking independent of an inertial yaw bias.
        settings.policy = .hybrid
        t.reset()
        for i in 1...20 {
            let result = frame(corner,Float(i)*0.003,origin)
            precondition(result.reliable && result.usedAR && result.pose == origin)
        }
    }

    static func darkFusion() {
        // ARKit continues reporting normal, but its slow drift never reaches
        // the per-frame jump gate. Camera moves 5 cm out and back in 2 s.
        var nav = NavigationSettings()
        nav.strict = true
        for sparse in [false,true] {
            let t = Tracker()
            var worst:Float = 0, accepted = 0, final:Float = 0
            for i in 0...120 {
                let phase = Float(i)*Float.pi/60
                let x = 0.025*(1-cos(phase))
                let angle = 0.045*sin(phase)
                let attitude = simd_quatf(angle:angle,axis:V(0,1,0))
                let eye = V(x,0,0)
                var grid = fixture(eye,attitude)
                grid.intrinsics = [92,92,64,48]
                if sparse {
                    var state = UInt32(i+1)
                    for j in grid.points.indices {
                        state = state &* 1664525 &+ 1013904223
                        if state >> 24 < 176 { grid.points[j] = V(repeating:.nan) }
                        else { grid.points[j] *= 1 + Float(Int(state&1023)-512)*0.000004 }
                    }
                }
                var ar = simd_float4x4(attitude)
                ar[3] = SIMD4(eye+V(Float(i)*0.0009,0,0),1)
                let r = t.estimate(grid:grid,arPose:ar,timestamp:Double(i)/60,attitude:attitude,settings:nav,dark:true)
                if r.reliable {
                    accepted += 1
                    final = simd_distance(r.pose[3],SIMD4(eye,1))
                    worst = max(worst,final)
                }
            }
            print("Slow drift, sparse / accepted / max m / end m",sparse,accepted,worst,final)
            precondition(accepted >= 105 && worst < 0.008 && final < 0.006)
        }

        var room = fixture()
        room.intrinsics = [92,92,64,48]
        var empty = room
        empty.points = Array(repeating:V(repeating:.nan),count:room.points.count)
        let ar = matrix_identity_float4x4
        let live = Tracker()
        var time = 0.0
        @discardableResult func observe(_ grid:DepthGrid, _ pose:simd_float4x4?) -> TrackingResult {
            time += 1/60.0
            return live.estimate(grid:grid,arPose:pose,timestamp:time,attitude:identity,settings:nav,dark:true)
        }
        for _ in 0..<40 { precondition(!observe(empty,ar).reliable) }
        for _ in 0..<4 { observe(room,ar) }
        precondition(observe(room,ar).reliable)
        // A moving object / unrelated depth cannot displace the current map.
        let other = fixture([0.32,0,0.28])
        let conflict = observe(other,ar)
        precondition(!conflict.reliable && !conflict.supported)
        precondition(!observe(empty,ar).reliable)
        for _ in 0..<4 { observe(room,nil) }
        let recovered = observe(room,nil)
        precondition(recovered.reliable && !recovered.usedAR)
        var offset = ar
        offset[3].x = 0.032
        let restored = observe(room,offset)
        precondition(restored.reliable && restored.usedAR && abs(restored.pose[3].x) < 0.005)
        for i in 0..<30 {
            var noisy = offset
            noisy[3].x += Float(i)*0.001
            precondition(abs(observe(room,noisy).pose[3].x) < 0.006)
        }
        // A healthy visual-only policy and the opt-out must retain AR motion.
        for mode in 0..<3 {
            var options = NavigationSettings()
            options.darkChecks = mode != 0
            if mode == 1 { options.policy = .visual }
            let tracker = Tracker()
            for i in 0...30 {
                var measured = ar
                measured[3].x = Float(i)*0.001
                let value = tracker.estimate(grid:room,arPose:measured,timestamp:Double(i)/60,
                    attitude:identity,settings:options,dark:mode != 2)
                precondition(value.reliable && value.usedAR && abs(value.pose[3].x-measured[3].x) < 0.0001)
                precondition(!tracker.adjusted && tracker.residualMM == nil)
            }
        }
        print("Dim tracking dropout, conflicting geometry, AR recovery and opt-out passed")
    }

    static func reverseDepth() {
        // AR never produces a pose. The sparse initial keyframe sees real
        // parts of three surfaces. The missing rays return as the phone moves.
        var nav = NavigationSettings()
        nav.strict = true
        var start = fixture()
        start.intrinsics = [92,92,64,48]
        for y in 0..<96 {
            for x in 0..<128 where (x/10 + y/9) % 4 != 0 {
                start.points[y*128+x] = V(repeating:.nan)
            }
        }
        let track = Tracker()
        track.relock(grid:start,pose:matrix_identity_float4x4,timestamp:0,attitude:identity)
        var accepted = 0, worst:Float = 0
        for i in 1...90 {
            let a = Float(i)*Float.pi/45
            let pos = V(0.025*(1-cos(a)),0.004*sin(a),0.01*sin(a))
            let rotation = simd_quatf(angle:0.05*sin(a),axis:V(0,1,0))
            var full = fixture(pos,rotation)
            full.intrinsics = start.intrinsics
            let r = track.estimate(grid:full,arPose:nil,timestamp:Double(i)/60,attitude:rotation,settings:nav,dark:true)
            if r.reliable {
                accepted += 1
                worst = max(worst,simd_distance(r.pose[3],SIMD4(pos,1)))
            }
        }
        print("Sparse to full, no AR / accepted / max m",accepted,worst)
        precondition(accepted >= 85 && worst < 0.005)
        let planar = Tracker()
        var wall = fixture(wall:true)
        wall.intrinsics = start.intrinsics
        planar.relock(grid:wall,pose:matrix_identity_float4x4,timestamp:0,attitude:identity)
        for i in 1...12 {
            let v = planar.estimate(grid:wall,arPose:nil,timestamp:Double(i)/60,attitude:identity,settings:nav,dark:true)
            precondition(!v.reliable && !v.supported && !planar.reversed)
        }

        let still = Tracker()
        var corner = fixture()
        corner.intrinsics = start.intrinsics
        for i in 0...60 {
            still.ingest(MotionReading(time:Double(i)/100,attitude:identity,acceleration:.zero,rate:0))
        }
        still.relock(grid:corner,pose:matrix_identity_float4x4,timestamp:0.6,attitude:identity)
        let shifted = fixture(V(0.047,0,0))
        for i in 61...70 {
            still.ingest(MotionReading(time:Double(i)/100,attitude:identity,acceleration:.zero,rate:0))
            let suspect = still.estimate(grid:shifted,arPose:nil,timestamp:Double(i)/100,
                                         attitude:identity,settings:nav,dark:true)
            precondition(!suspect.reliable && !suspect.supported)
        }
        var final:TrackingResult?
        for i in 71...90 {
            still.ingest(MotionReading(time:Double(i)/100,attitude:identity,acceleration:.zero,rate:0))
            final = still.estimate(grid:wall,arPose:nil,timestamp:Double(i)/100,
                                   attitude:identity,settings:nav,dark:true)
        }
        precondition(final?.estimated == false && final?.reliable == false)
        print("PASS flat-wall rejection, IMU conflict and unsupported overlay timeout")
    }

    static func darkMotion() {
        // 100 Hz gravity-compensated acceleration and 60 Hz depth. Hold at
        // startup, then translate 5 cm and back with gentle yaw. No AR pose.
        let track = Tracker()
        var nav = NavigationSettings()
        nav.strict = true
        var sample = 0, accepted = 0, worst:Float = 0
        for frame in 0...120 {
            let time = 0.6 + Double(frame)/60
            while Double(sample)/100 <= time {
                let t = Double(sample)/100
                let phase = Float(max(0,t-0.6)) * .pi
                let q = simd_quatf(angle:0.04*sin(phase),axis:[0,1,0])
                let a:Float = t < 0.6 ? 0 : 0.025 * .pi * .pi * cos(phase)
                let bias = q.act(V(0.01,0.005,-0.02))
                track.ingest(MotionReading(time:t,attitude:q,acceleration:bias+V(a,0,0),
                                           rate:t < 0.6 ? 0 : abs(0.04 * .pi * cos(phase))))
                sample += 1
            }
            let phase = Float(frame)*Float.pi/60
            let q = simd_quatf(angle:0.04*sin(phase),axis:[0,1,0])
            let eye = V(0.025*(1-cos(phase)),0,0)
            var depth = fixture(eye,q)
            depth.intrinsics = [92,92,64,48]
            for i in depth.points.indices {
                let x = (i%128)/8, y = (i/128)/8
                if (3*x+5*y+frame/14)%7 < 2 { depth.points[i] = V(repeating:.nan) }
                else { depth.points[i] *= 1 + 0.001*sin(Float(i*13+frame)) }
            }
            let measured = track.estimate(grid:depth,arPose:nil,timestamp:time,attitude:q,settings:nav,dark:true)
            if measured.reliable {
                accepted += 1
                worst = max(worst,simd_distance(measured.pose[3],SIMD4(eye,1)))
            }
        }
        print("IMU 100 Hz / depth 60 Hz / no AR / accepted / worst m",accepted,worst)
        precondition(track.calibrated && accepted >= 100 && worst < 0.01)
    }

    static func fusionRecovery() {
        var options = NavigationSettings()
        options.strict = true
        var old = fixture()
        old.intrinsics = [92,92,64,48]
        var wall = fixture(wall:true)
        wall.intrinsics = old.intrinsics
        var other = wall
        other.points = wall.points.map { $0*0.65 }
        var local = matrix_identity_float4x4
        local[3] = SIMD4(0.6,-0.1,0.3,1)
        var ar = matrix_identity_float4x4
        ar[3] = SIMD4(3,1,-1,1)
        var candidate = local
        candidate[3].x += 0.045

        // A confirmed map registration and a simultaneous AR capture can
        // bind directly. The next depth frame alone cannot solve a wall.
        let paired = Tracker()
        paired.relock(grid:old,pose:local,timestamp:0,attitude:identity,arPose:ar)
        var next = ar
        next[3].x += 0.045
        for i in 1...4 {
            let value = paired.estimate(grid:wall,arPose:next,timestamp:Double(i)/30,attitude:identity,settings:options)
            precondition(value.usedAR && value.reliable == (i >= 3))
            precondition(simd_distance(value.pose[3],candidate[3]) < 0.0001)
        }
        // Reproduce Build 21: a successful depth-only relock followed by
        // normal, unbound AR frames outside the old keyframe's coverage.
        for rate in [30,60] {
            let track = Tracker()
            let map = Fusion()
            old.triangles = [0,128,1]
            wall.triangles = [12158,12286,12159]
            map.integrate(old,pose:local,time:0,range:5,policy:.accumulate)
            let initial = map.count
            precondition(initial > 0 && map.geometry().indices.count == 3)
            track.relock(grid:old,pose:local,timestamp:0,attitude:identity)
            for i in 1...rate {
                let v = track.estimate(grid:wall,arPose:next,timestamp:Double(i)/Double(rate),
                                       attitude:identity,settings:options)
                precondition(!v.reliable && !v.supported && track.worldFromAR == nil)
            }
            var rebound = 0, writes = 0
            for i in 1...rate {
                let time = 1+Double(i)/Double(rate)
                let v = track.estimate(grid:wall,arPose:next,timestamp:time,attitude:identity,
                                       settings:options,anchorPose:candidate)
                if track.resumedFromAnchor {
                    rebound = i
                    precondition(v.verifying && !v.reliable && !v.supported)
                }
                if v.reliable {
                    precondition(rebound > 0 && i >= rebound+3 && v.usedAR)
                    precondition(simd_distance(v.pose[3],candidate[3]) < 0.0001)
                    map.integrate(wall,pose:v.pose,time:Float(time),range:5,policy:.accumulate)
                    writes += 1
                } else if writes == 0 { precondition(map.count == initial) }
            }
            precondition(map.count > initial && map.geometry().indices.count == 6)
            precondition(map.overlap(old,pose:local,range:5) == 1)
            precondition(map.overlap(wall,pose:candidate,range:5) == 1)
            print("PASS old mesh retained, added measured surface",initial,"to",map.count)
            precondition(writes > rate/4 && track.rejoinCount == 1)
            print("PASS recovered after lost AR binding Hz / rebind frame / eligible",rate,rebound,writes)
        }
        // The anchor does not bypass policy, bad depth, excessive
        // displacement, a mismatched heading or interrupted measurements.
        for failure in 0..<7 {
            let track = Tracker()
            track.relock(grid:old,pose:local,timestamp:0,attitude:identity)
            var nav = options
            if failure == 0 { nav.policy = .geometry }
            for i in 1...65 {
                var seed = candidate
                if failure == 1 { seed[3].x += 1 }
                if failure == 2 { seed *= simd_float4x4(simd_quatf(angle:0.28,axis:V(0,1,0))) }
                let rays = failure == 3 && (i/4)%2 == 0 ? other : wall
                let pose = failure == 4 && i%9 == 0 ? nil : next
                let v = track.estimate(grid:rays,arPose:pose,timestamp:Double(i)/30,attitude:identity,
                    settings:nav,dark:failure == 5,anchorPose:failure == 6 && i%8 == 0 ? nil : seed)
                precondition(!v.reliable && track.worldFromAR == nil)
            }
        }
        print("PASS no blind origin reset, stale or conflicting anchor ignored")
    }

    static func nightReturn() {
        var places = NightPlaces()
        var start = fixture()
        start.intrinsics = [92,92,64,48]
        let origin = matrix_identity_float4x4
        places.remember(start,pose:origin,attitude:identity,time:0)
        precondition(!places.hasReturn)
        precondition(places.recognize(start,attitude:identity,time:4,lost:false,retention:0) == nil)
        // Walk away and turn. Revisit the first corner from five centimetres away.
        let turn = simd_quatf(angle:1,axis:[0,1,0])
        var away = simd_float4x4(turn)
        away[3].x = 1.5
        places.remember(start,pose:away,attitude:turn,time:1)
        precondition(places.hasReturn)
        var back = fixture([0.05,0,0])
        back.intrinsics = start.intrinsics
        let hit = places.recognize(back,attitude:identity,time:5,lost:false,retention:0)
        precondition(hit != nil && abs(hit!.pose[3].x-0.05) < 0.006)
        precondition(places.recognize(back,attitude:identity,time:40,lost:true,retention:30) == nil)
        precondition(places.recognize(fixture(wall:true),attitude:identity,time:5,lost:true,retention:0) == nil)
        // Two identical corners at incompatible positions are ambiguous.
        away = origin; away[3].x = 3
        places.remember(start,pose:away,attitude:identity,time:6)
        precondition(places.recognize(back,attitude:identity,time:9,lost:true,retention:0) == nil)
        for i in 1...42 {
            away[3].x = 5+Float(i)
            places.remember(start,pose:away,attitude:identity,time:10+Double(i))
        }
        precondition(places.count == 32)
        print("PASS background return to measured corner, expiry, flat wall, ambiguous views, bounded history")
    }

    static func main() {
        nightReturn()
        fusionRecovery()
        darkMotion()
        reverseDepth()
        darkFusion()
        driftRegression()
        let t = Tracker()
        var time: Double = 0
        func run(_ grid: DepthGrid, _ q: simd_quatf? = identity, ar: simd_float4x4? = nil) -> TrackingResult {
            time += 1.0/30
            return t.estimate(grid: grid, arPose: ar, timestamp: time, attitude: q)
        }
        let corner = fixture()
        let empty = DepthGrid(width: 0, height: 0, points: [], triangles: [])
        precondition(!run(empty).reliable && !run(corner, nil).reliable)
        precondition(!run(corner).reliable)
        precondition(run(corner).reliable)
        let yaw = simd_quatf(angle: 0.07, axis: V(0,1,0))
        let eye = V(0.025,-0.02,-0.04)
        let next = fixture(eye, yaw)
        let fit = run(next, yaw)
        precondition(fit.reliable)
        precondition(simd_distance(fit.pose.columns.3, SIMD4(eye,1)) < 0.005)
        precondition(!run(empty).reliable)
        var ar = simd_float4x4(yaw)
        ar.columns.3 = SIMD4(1,2,3,1)
        precondition(run(next, yaw, ar: ar).reliable)
        precondition(t.worldFromAR != nil)
        precondition(simd_distance(run(next, yaw, ar: ar).pose.columns.3, fit.pose.columns.3) < 0.001)
        t.reset(worldFromAR: matrix_identity_float4x4)
        precondition(!run(corner).reliable)
        precondition(run(corner, ar: matrix_identity_float4x4).reliable)
        precondition(!run(corner, ar: ar).reliable)
        precondition(run(corner, ar: matrix_identity_float4x4).reliable)
        precondition(run(next, yaw).reliable)
        t.stop()
        precondition(!run(next, yaw).reliable)
        t.reset()
        let wall = fixture(wall: true)
        precondition(!run(wall).reliable)
        precondition(!run(wall).reliable)
        // A stationary wall with millimetre-scale depth noise still leaves
        // two translations ambiguous.
        var speckle = wall
        for i in speckle.points.indices {
            speckle.points[i] *= 1 + 0.003 * sin(Float(i) * 1.23)
        }
        t.reset()
        precondition(!run(speckle).reliable && !run(speckle).reliable)
        // Revisit a local keyframe after several reference changes.
        t.reset()
        precondition(!run(corner).reliable)
        for i in 0...120 {
            let phase = Float(i) * .pi / 60
            let p = V(0.19 * sin(phase), 0.04 * sin(phase), 0.12 * (cos(phase) - 1))
            let q = simd_quatf(angle: -0.11 * sin(phase), axis: V(0,1,0))
            let frame = run(fixture(p, q), q)
            precondition(frame.reliable)
            precondition(simd_distance(frame.pose.columns.3, SIMD4(p,1)) < 0.015)
        }
        let originVector = SIMD4<Float>(0,0,0,1)
        var nav = NavigationSettings()
        nav.policy = .geometry
        func step(_ grid:DepthGrid, _ ar:simd_float4x4? = nil) -> TrackingResult {
            time += 1.0/30
            return t.estimate(grid:grid,arPose:ar,timestamp:time,attitude:identity,settings:nav,
                              acceleration:V(1,0,0),visualDelta:V(0.001,0,0))
        }
        t.reset()
        precondition(!step(wall,ar).reliable && !step(wall,ar).reliable)
        t.reset()
        precondition(!step(corner,ar).reliable)
        let geometric = step(corner,ar)
        precondition(geometric.reliable && simd_distance(geometric.pose[3],originVector) < 0.005)
        nav.policy = .visual
        precondition(!step(corner).reliable)
        nav.policy = .hybrid
        nav.strict = true
        t.reset()
        let origin = matrix_identity_float4x4
        precondition(!step(corner,origin).reliable && !step(corner,origin).reliable)
        precondition(step(corner,origin).reliable)
        for _ in 0..<4 { precondition(!step(corner,ar).reliable) }
        let rejoined = step(corner,ar)
        precondition(!rejoined.reliable && simd_distance(rejoined.pose[3],originVector) < 0.005)
        precondition(!step(corner,ar).reliable && step(corner,ar).reliable)
        nav.strict = false
        var recovered = origin
        recovered[3] = SIMD4(0.2,0.1,0.3,1)
        t.relock(grid:corner,pose:recovered,timestamp:time,attitude:identity)
        let checked = step(corner)
        precondition(checked.reliable && simd_distance(checked.pose[3],recovered[3]) < 0.005)
        let old = try! JSONDecoder().decode(Options.self,from:JSONEncoder().encode(Options()))
        precondition(!old.dynamicCapacity && !old.navigation.usesGPS)
        var custom = old
        custom.dynamicCapacity = true
        custom.navigation.environment = .outdoor
        custom.navigation.strict = true
        let decoded = try! JSONDecoder().decode(Options.self,from:JSONEncoder().encode(custom))
        precondition(decoded.dynamicCapacity && decoded.navigation.usesGPS && decoded.navigation.strict)
        print("Tracking checks passed")
    }
}
