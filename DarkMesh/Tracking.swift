import Foundation
import simd
#if os(iOS)
import CoreMotion
import CoreVideo
#endif

struct TrackingResult {
    var pose: simd_float4x4
    var reliable: Bool
    var quality: Float     // UI heuristic, not a calibrated error bound
    var label: String
    var usedAR = false
    var verifying = false
    var estimated = false
    var supported = false
}

private typealias V3 = SIMD3<Float>
private typealias Q = simd_quatf
private typealias M4 = simd_float4x4

private func translation(_ m: M4) -> V3 {
    V3(m.columns.3.x, m.columns.3.y, m.columns.3.z)
}

private func rigid(_ orientation: Q, _ t: V3) -> M4 {
    var result = M4(orientation)
    result.columns.3 = SIMD4(t, 1)
    return result
}

#if os(iOS)
/// Motion timestamps and capture timestamps are both seconds since boot.
private final class Attitudes {
    private let queue = OperationQueue()
    private let manager = CMMotionManager()
    private let lock = NSLock()
    private var history: [MotionReading] = []
    private var basis = Q(ix:0,iy:0,iz:0,r:1)
    private var bridge: Q?
    private var generation = 0
    private(set) var corrected = false

    func start(magnetic:Bool) {
        guard manager.isDeviceMotionAvailable else { return }
        let useMagnetic = magnetic && CMMotionManager.availableAttitudeReferenceFrames().contains(.xArbitraryCorrectedZVertical)
        if manager.isDeviceMotionActive {
            guard corrected != useMagnetic else { return }
            manager.stopDeviceMotionUpdates()
            lock.lock()
            generation += 1
            bridge = history.last?.attitude
            history.removeAll()
            lock.unlock()
        }
        corrected = useMagnetic
        let token = generation
        queue.maxConcurrentOperationCount = 1
        manager.deviceMotionUpdateInterval = 0.01
        manager.startDeviceMotionUpdates(using: useMagnetic ? .xArbitraryCorrectedZVertical : .xArbitraryZVertical, to: queue) { [weak self] sample, _ in
            guard let self, let sample else { return }
            // CMRotationMatrix maps the gravity reference to device coordinates.
            // Supply its rows as columns to invert the rotation.
            let m = sample.attitude.rotationMatrix
            let device = simd_float3x3(
                V3(Float(m.m11), Float(m.m12), Float(m.m13)),
                V3(Float(m.m21), Float(m.m22), Float(m.m23)),
                V3(Float(m.m31), Float(m.m32), Float(m.m33)))
            let g = sample.gravity
            let gravity = V3(Float(g.x), Float(g.y), Float(g.z))
            guard simd_distance(device * gravity, V3(0, 0, -1)) < 0.08 else { return }
            // AR camera +X points toward the home button, +Z out of the screen.
            let cameraToDevice = Q(angle: -.pi / 2, axis: V3(0, 0, 1))
            let zUpToYUp = Q(angle: -.pi / 2, axis: V3(1, 0, 0))
            let attitude = zUpToYUp * Q(device) * cameraToDevice
            let a = sample.userAcceleration
            let acceleration = zUpToYUp.act(device * V3(Float(a.x),Float(a.y),Float(a.z))) * 9.80665
            self.lock.lock()
            guard self.generation == token else { self.lock.unlock(); return }
            // A Core Motion restart chooses an arbitrary yaw. Preserve the
            // old reference when the user toggles magnetic correction.
            if let anchor = self.bridge {
                self.basis = simd_normalize(anchor * attitude.inverse)
                self.bridge = nil
            }
            let w = sample.rotationRate
            self.history.append(MotionReading(time:sample.timestamp,attitude:self.basis * attitude,
                acceleration:self.basis.act(acceleration),rate:Float(sqrt(w.x*w.x+w.y*w.y+w.z*w.z))))
            if self.history.count > 130 { self.history.removeFirst(20) }
            self.lock.unlock()
        }
    }

    func stop() {
        manager.stopDeviceMotionUpdates()
        lock.lock()
        generation += 1
        bridge = nil
        basis = Q(ix:0,iy:0,iz:0,r:1)
        history.removeAll()
        lock.unlock()
    }

    func at(_ t: Double, integrating inertial:inout Inertial) -> (Q,V3)? {
        lock.lock()
        defer { lock.unlock() }
        guard let end = history.last, let start = history.first,
              t >= start.time - 0.025, t <= end.time + 0.04 else { return nil }
        guard let i = history.lastIndex(where: { $0.time <= t }) else { return (start.attitude,start.acceleration) }
        let since = inertial.timestamp ?? t-0.02
        for sample in history[...i] where sample.time > since { inertial.ingest(sample) }
        if i + 1 == history.count { return (end.attitude,end.acceleration) }
        let a = history[i], b = history[i+1]
        guard b.time > a.time, b.time - a.time < 0.08 else { return nil }
        let w = Float((t-a.time)/(b.time-a.time))
        return (simd_slerp(a.attitude,b.attitude,w),a.acceleration+(b.acceleration-a.acceleration)*w)
    }
}
#endif

/// Registration in a previous camera's coordinate system. Gravity constrains
/// tilt. Solve translation and a bounded heading correction together so that
/// a small yaw error cannot masquerade as lateral camera movement.
/// Keep a keyframe instead of accumulating jitter between neighboring frames.
private struct Keyframe {
    var grid: DepthGrid
    private var additions = 0
    let pose: M4
    let time: Double

    init(grid: DepthGrid, pose: M4, time: Double) {
        self.grid = DepthGrid(width: grid.width, height: grid.height, points: grid.points,
                              triangles: [], intrinsics:grid.intrinsics)
        self.pose = pose
        self.time = time
    }

    /// Tracking-only reference. Reproject a few verified exposures into
    /// unobserved pixels. Never interpolate a sample or feed these points
    /// to the renderer, the stored mesh or a rescan's free-space test.
    mutating func collect(_ observation: DepthGrid, at camera:M4, time now:Double) {
        guard additions < 6, now-time < 0.55, let k = grid.intrinsics,
              grid.width == observation.width, grid.height == observation.height else { return }
        let transform = pose.inverse * camera
        guard simd_distance(camera[3],pose[3]) < 0.075, transform[2].z > 0.993 else { return }
        additions += 1
        for p in observation.points where p.z < -0.1 && simd_length_squared(p) < 49 {
            let v = transform * SIMD4(p,1)
            guard v.z < -0.1 else { continue }
            let x = k.z-k.x*v.x/v.z+0.5, y = k.w+k.y*v.y/v.z+0.5
            guard x >= 0, y >= 0, x < Float(grid.width), y < Float(grid.height) else { continue }
            let i = Int(y)*grid.width+Int(x)
            if !grid.points[i].z.isFinite { grid.points[i] = V3(v.x,v.y,v.z) }
        }
    }

    // If an old reference has large holes, projecting the new view into it
    // penalizes newly visible surfaces. Reverse the correspondence direction.
    // For a predicted camera P, the fitted old pose B = P * inv(C) * pose.
    // Recover C, then verify the measured ranges in several image sectors.
    func reverse(_ current:DepthGrid, rotation:Q, guess:V3, maxStep:Float,
                 minimum:Float, strict:Bool) -> (V3,Float,Q)? {
        guard current.intrinsics != nil, grid.intrinsics != nil else { return nil }
        let predicted = rigid(rotation,guess)
        let now = Keyframe(grid:current,pose:predicted,time:time)
        guard let old = now.match(grid,rotation:Q(pose),guess:translation(pose),maxStep:maxStep,sparse:true),
              old.1 >= max(0.60,minimum) else { return nil }
        let measured = pose * rigid(old.2,old.0).inverse * predicted
        let location = translation(measured), heading = Q(measured)
        guard simd_distance(location,guess) <= maxStep,
              simd_angleBetween(heading,rotation) < 0.025 else { return nil }
        let offset = measured.inverse * pose
        guard DepthLandmarks.overlap(reference:current,current:grid,rotation:Q(offset),
                                     offset:translation(offset),strict:strict) else { return nil }
        return (location,old.1,heading)
    }

    // Recover grid projection from the actual back-projected depth rays, so
    // downsampling and intrinsics changes don't need a camera-specific model.
    private func projection() -> SIMD4<Float>? {
        if let k = grid.intrinsics, k.x > 0, k.y > 0, simd_length_squared(k).isFinite { return k }
        var sum = SIMD2<Float>.zero, squares = sum, pixel = sum, product = sum
        var count: Float = 0
        for y in stride(from: 0, to: grid.height, by: max(grid.height / 12, 1)) {
            for x in stride(from: 0, to: grid.width, by: max(grid.width / 16, 1)) {
                let p = grid.points[y * grid.width + x]
                guard p.z < -0.08, simd_length_squared(p).isFinite else { continue }
                let r = SIMD2(p.x, -p.y) / -p.z
                let uv = SIMD2(Float(x), Float(y))
                sum += r
                squares += r * r
                pixel += uv
                product += r * uv
                count += 1
            }
        }
        guard count >= 12 else { return nil }
        let f = (product - sum * pixel / count) / (squares - sum * sum / count)
        let c = (pixel - sum * f) / count
        guard f.x > 0, f.y > 0, f.x.isFinite, f.y.isFinite else { return nil }
        return SIMD4(f.x, f.y, c.x, c.y)
    }

    func match(_ current: DepthGrid, rotation: Q, guess: V3, maxStep: Float, sparse:Bool = false) -> (V3, Float, Q)? {
        guard let k = projection() else { return nil }
        let inverse = Q(pose).inverse
        let relative = inverse * rotation
        let up = inverse.act(V3(0,1,0))
        var yaw:Float = 0
        let origin = translation(pose)
        var t = inverse.act(guess - origin)
        let step = max(1, Int(sqrt(Double(current.points.count) / (sparse ? 1800 : 800))))
        var points = [V3]()
        points.reserveCapacity(1500)
        for v in stride(from: 0, to: current.height, by: step) {
            for u in stride(from: 0, to: current.width, by: step) {
                let p = current.points[v * current.width + u]
                if p.z < -0.1 && simd_length_squared(p) < 49 { points.append(relative.act(p)) }
            }
        }
        guard points.count >= 50 else { return nil }
        // Speckle can give a flat wall apparently independent local normals.
        // Also test the spatial extent along the least constrained axis.
        let mean = points.reduce(V3.zero, +) / Float(points.count)
        var covariance = simd_float3x3(diagonal: .zero)
        for p in points {
            let d = p - mean
            covariance += simd_float3x3(d * d.x, d * d.y, d * d.z)
        }
        let trace = covariance.columns.0.x + covariance.columns.1.y + covariance.columns.2.z
        guard simd_determinant(covariance) > 0.00035 * trace * trace * trace else { return nil }
        let w = grid.width, h = grid.height
        let stridePixels = max(1,min(w,h)/64)
        let margin = max(2,stridePixels)
        // Estimate the normal from real returns around the projected pixel.
        // A single missing neighbour must not invalidate four nearby normals.
        // Do not cross a measured edge or create geometry in an empty pixel.
        @inline(__always) func tangent(_ index:Int,_ increment:Int,_ center:V3,_ span:Float) -> V3 {
            @inline(__always) func side(_ direction:Int) -> V3 {
                let p = grid.points[index + direction*stridePixels]
                if p.z.isFinite { return p }
                let alternate = stridePixels == 1 ? 2 : stridePixels-1
                return grid.points[index + direction*alternate]
            }
            let left = side(-increment), right = side(increment)
            let a = left - center, b = right - center
            let bound = span*span*0.49
            if simd_length_squared(a) < bound {
                return simd_length_squared(b) < bound ? b-a : -a
            }
            return simd_length_squared(b) < bound ? b : V3.zero
        }
        var score: Float = 0
        for iteration in 0..<5 {
            var hessian = simd_float3x3(diagonal: .zero)
            var gradient = V3.zero
            var coupling = V3.zero
            var turnEnergy:Float = 0, turnGradient:Float = 0
            let turn = Q(angle:yaw,axis:up)
            var total: Float = 0, error: Float = 0
            let limit: Float = iteration == 0 ? 0.18 : 0.085
            for base in points {
                let p = turn.act(base)
                let q = p + t
                guard q.z < -0.1 else { continue }
                let x = k.z - k.x * q.x / q.z + 0.5
                let y = k.w + k.y * q.y / q.z + 0.5
                let bound = sparse ? margin+1 : margin
                guard x >= Float(bound), x < Float(w-bound),
                      y >= Float(bound), y < Float(h-bound) else { continue }
                var i = Int(y) * w + Int(x)
                if sparse && !grid.points[i].z.isFinite {
                    // A neighbouring real surface can constrain the normal
                    // even when the exact projected ray had no measurement.
                    var best:Float = 0.045
                    let base = i
                    for j in [base-1,base+1,base-w,base+w] {
                        let dz = abs(grid.points[j].z-q.z)
                        if dz < best { best = dz; i = j }
                    }
                }
                let center = grid.points[i]
                guard abs(center.z - q.z) < limit else { continue }
                let span = min(0.32, 6 * Float(stridePixels) * -q.z / min(k.x, k.y) + 0.025)
                let dx = tangent(i,1,center,span)
                let dy = tangent(i,w,center,span)
                guard simd_length_squared(dx) > 1e-10, simd_length_squared(dy) > 1e-10,
                      simd_length_squared(dx) < span * span, simd_length_squared(dy) < span * span else { continue }
                let n = simd_normalize(simd_cross(dx, dy))
                let d = simd_dot(center - q, n)
                guard abs(d) < limit else { continue }
                let weight = min(1, 0.025 / max(abs(d), 0.0001))
                let a = weight * n
                hessian += simd_float3x3(a * n.x, a * n.y, a * n.z)
                gradient += a * d
                let lever = simd_dot(simd_cross(up,p),n)
                coupling += a * lever
                turnEnergy += weight * lever * lever
                turnGradient += weight * d * lever
                error += abs(d) * weight
                total += weight
            }
            let fraction = total / Float(points.count)
            guard total >= 35, fraction > 0.35 else { return nil }
            // A single wall cannot constrain lateral motion. Reject degenerate
            // geometry instead of treating the unobserved directions as zero.
            let condition = simd_determinant(hessian) / (total * total * total)
            guard condition > 0.00055 else { return nil }
            let inverseH = simd_inverse(hessian)
            let translationOnly = inverseH * gradient
            let influence = inverseH * coupling
            // Eliminate translation first. If the remaining yaw constraint
            // is weak (e.g. a very small object), keep the inertial heading.
            let observable = turnEnergy - simd_dot(coupling,influence)
            let correction:Float = observable > total*0.005 && fraction > 0.44
                ? (turnGradient - simd_dot(coupling,translationOnly) - yaw*total*0.002)
                    / (observable + total*0.002) : 0
            guard abs(correction) <= 0.045, abs(yaw+correction) <= 0.055 else { return nil }
            yaw += correction
            let shift = translationOnly - influence * correction
            guard simd_length(shift) < 0.18 else { return nil }
            t += shift
            let residual = error / total
            score = min(0.79, 0.25 + fraction * 0.5 + min(0.1, condition * 10) - residual * 4)
            if iteration == 4 || (simd_length(shift) < 0.001 && abs(correction) < 0.0005) {
                guard residual < 0.024, simd_length(shift) < 0.012, abs(correction) < 0.004 else { return nil }
                break
            }
        }
        let location = origin + Q(pose).act(t)
        guard simd_distance(location, guess) < maxStep else { return nil }
        return (location, score, simd_normalize(Q(angle:yaw,axis:[0,1,0])*rotation))
    }
}

/// Verify a camera that is once again tracking in the same AR session.
/// The persistent world anchor supplies the absolute reference. New depth
/// pairs only verify local motion, never establish the old origin by themselves.
private struct VisualRejoin {
    private var frame:Keyframe?
    private var attitude:Q?
    private var previous:(pose:M4, attitude:Q, time:Double)?
    private var confirmations = 0
    var checking:Bool { confirmations > 0 }

    mutating func observe(_ grid:DepthGrid, at candidate:M4, imu:Q, time:Double,
                          strict:Bool) -> Bool {
        if let last = previous {
            let dt = time-last.time
            let gyroDelta = last.attitude.inverse * imu
            let arDelta = Q(last.pose).inverse * Q(candidate)
            if dt <= 0 || dt > 0.12 ||
                simd_distance(last.pose[3],candidate[3]) > 0.012 + 1.4*Float(dt) ||
                simd_angleBetween(gyroDelta,arDelta) > 0.025 {
                self = VisualRejoin()
            }
        }
        previous = (candidate,imu,time)
        if let reference = frame, let start = attitude {
            guard time-reference.time >= 0.12 else { return false }
            let relative = reference.pose.inverse * candidate
            guard simd_angleBetween(Q(relative),start.inverse*imu) < 0.025,
                  DepthLandmarks.overlap(reference:reference.grid,current:grid,rotation:Q(relative),
                                         offset:translation(relative),strict:strict) else {
                self = VisualRejoin()
                return false
            }
            confirmations += 1
        }
        frame = Keyframe(grid:grid,pose:candidate,time:time)
        attitude = imu
        return confirmations >= (strict ? 4 : 3)
    }
}

/// Call on one capture queue. Clients must gate map and route writes on reliable.
final class Tracker {
    private var inertia = Inertial()
    private var supportedStreak = 0
    private(set) var featureSource = ""
    var calibrated:Bool { inertia.calibrated }
    var stationary:Bool { inertia.stationary }
    var displacement:Float { simd_length(inertia.delta) }
    func calibrate() {
        inertia = Inertial(); supportedStreak = 0; secondary = nil
        velocityReference = nil; lastReverse = -.infinity
    }
    func ingest(_ sample:MotionReading) { inertia.ingest(sample) }
    #if os(iOS)
    private let imu = Attitudes()
    private var visual = VisualSeed()
    private(set) var usedVisual = false
    var magneticActive:Bool { imu.corrected }
    func configureMotion(_ magnetic:Bool) { calibrate(); imu.start(magnetic:magnetic) }
    #endif
    private(set) var worldFromAR: simd_float4x4?
    private var pose = matrix_identity_float4x4
    private(set) var lastAttitude: simd_quatf?
    private var worldFromIMU: Q?
    private var key: Keyframe?
    private var history: [Keyframe] = []
    private var lastGood: Double?
    private var lastRecovery = -Double.infinity
    private var pendingAR: M4?
    private var pendingCount = 0
    private var depthSinceAR = false
    // This observation never drives a geometry-only pose. It tracks whether
    // ARKit stayed in the same frame if the operator later changes policy.
    private var observedAR: (pose:M4, attitude:Q, time:Double)?
    private var previousPolicy: TrackingPolicy?
    private var rejoin = VisualRejoin()
    private(set) var resumedFromAnchor = false
    private(set) var recoveryStatus = ""
    private(set) var rejoinCount = 0
    private var dim = false
    private var lastDimCorrection = -Double.infinity
    private var dimBasis: Q?
    private(set) var residualMM: Float?
    private(set) var adjusted = false
    private(set) var dimStatus = ""
    private(set) var reversed = false
    private var velocityReference: (time:Double, location:V3)?
    private var lastReverse = -Double.infinity
    var canResumeAR: Bool { observedAR != nil && worldFromAR != nil }
    private var secondary: Keyframe?
    private var established = false

    private var velocity = V3.zero
    private var lastEstimate:Double?
    private var goodStreak = 0
    var canRelock:Bool { lastGood != nil && worldFromIMU != nil && lastAttitude != nil }

    func start(magnetic:Bool = true) {
        #if os(iOS)
        imu.start(magnetic:magnetic)
        #endif
    }

    func stop() {
        calibrate()
        dimBasis = nil; dim = false
        rejoin = VisualRejoin(); recoveryStatus = ""
        observedAR = nil
        #if os(iOS)
        imu.stop()
        visual = VisualSeed()
        #endif
        // A restarted xArbitraryZVertical reference has a new yaw. Only a
        // known AR transform can re-establish that relation in an old world.
        velocity = .zero; lastEstimate = nil; goodStreak = 0
        depthSinceAR = false
        lastAttitude = nil
        worldFromIMU = nil
        if lastGood == nil { key = nil }
    }

    func reset(worldFromAR: simd_float4x4? = nil) {
        calibrate()
        dimBasis = nil; dim = false; lastDimCorrection = -.infinity
        rejoin = VisualRejoin(); recoveryStatus = ""; rejoinCount = 0
        established = worldFromAR != nil
        observedAR = nil
        #if os(iOS)
        visual = VisualSeed()
        usedVisual = false
        #endif
        depthSinceAR = false
        self.worldFromAR = worldFromAR
        pose = matrix_identity_float4x4
        velocity = .zero; lastEstimate = nil; goodStreak = 0
        lastAttitude = nil
        worldFromIMU = nil
        key = nil
        history.removeAll()
        lastGood = nil
        lastRecovery = -.infinity
        pendingAR = nil
        pendingCount = 0
    }

    #if os(iOS)
    func update(grid:DepthGrid,arPose:simd_float4x4?,timestamp:Double,front:Bool,
                image:CVPixelBuffer?,settings:NavigationSettings,dark:Bool = false, anchorPose:simd_float4x4? = nil) -> TrackingResult {
        let motion = imu.at(timestamp,integrating:&inertia)
        let attitude = motion.map { front ? $0.0 * Q(angle:.pi,axis:[1,0,0]) : $0.0 }
        var measured:V3?
        if let attitude, let image, settings.useLuma, !front, settings.policy != .visual,
           arPose == nil || settings.policy == .geometry {
            measured = visual.update(image:image, grid:grid, attitude:attitude, time:timestamp)
        } else { visual = VisualSeed() }
        usedVisual = measured != nil && lastGood != nil && lastGood == lastEstimate && arPose == nil
        return estimate(grid:grid,arPose:arPose,timestamp:timestamp,attitude:attitude,
                        settings:settings,acceleration:motion?.1,visualDelta:measured,dark:dark,anchorPose:anchorPose)
    }
    #endif

    // Only a verified map registration may install a new geometric keyframe.
    func relock(grid:DepthGrid, pose recovered:simd_float4x4, timestamp:Double, attitude:simd_quatf,
                arPose:simd_float4x4? = nil) {
        rejoin = VisualRejoin()
        dimBasis = nil; lastDimCorrection = -.infinity
        velocityReference = nil; lastReverse = -.infinity
        established = true
        observedAR = nil; secondary = nil
        inertia.anchor(time:timestamp,measuredVelocity:nil)
        pose = recovered
        worldFromIMU = Q(pose)*attitude.inverse
        // These observations must belong to exactly the same capture.
        // Keep their transform even when the next view is a single plane.
        worldFromAR = arPose.map { recovered * $0.inverse }
        depthSinceAR = arPose == nil
        if dim && arPose != nil { dimBasis = worldFromIMU }
        key = Keyframe(grid:grid,pose:pose,time:timestamp)
        history.removeAll()
        velocity = .zero; lastGood = timestamp; goodStreak = 0
        pendingAR = nil; pendingCount = 0
    }

    // Keep propagation strictly short. A prediction is only an ICP seed,
    // never sufficient by itself to publish a position or change a map.
    private func prior(dt:Float, motion:V3?, visual:V3?, settings:NavigationSettings) -> V3 {
        guard dt > 0, dt <= 0.12, let alignment = worldFromIMU else { return .zero }
        var delta = V3.zero
        if settings.acceleration, let motion, simd_length_squared(motion) < 144 {
            delta = velocity * dt + alignment.act(motion) * (0.5*dt*dt)
        }
        if settings.useLuma, lastGood == lastEstimate, let visual, simd_length(visual) < min(0.10,dt*2+0.01) {
            let displacement = alignment.act(visual)
            if simd_distance(displacement,delta)<0.06 { delta += (displacement-delta)*0.72 }
        }
        let length = simd_length(delta)
        return length > 0.09 ? delta*(0.09/length) : delta
    }

    func estimate(grid:DepthGrid,arPose:simd_float4x4?,timestamp:Double,attitude:simd_quatf?,
                  settings:NavigationSettings = NavigationSettings(),
                  acceleration:SIMD3<Float>? = nil,visualDelta:SIMD3<Float>? = nil,dark:Bool = false,
                  anchorPose:simd_float4x4? = nil) -> TrackingResult {
        resumedFromAnchor = false; recoveryStatus = ""
        let guardActive = dark && settings.darkChecks && settings.policy != .visual
        if dim != guardActive || previousPolicy != settings.policy {
            rejoin = VisualRejoin()
            velocityReference = nil; lastReverse = -.infinity
            dimBasis = guardActive && previousPolicy == settings.policy && !depthSinceAR ? worldFromIMU : nil
            lastDimCorrection = -.infinity
        }
        dim = guardActive
        residualMM = nil; adjusted = false; dimStatus = ""; reversed = false
        // A single depth fit can set lastGood before strict verification
        // ever publishes a pose. An uncommitted cold-start frame must not
        // strand a healthy AR session behind a failed depth registration.
        if !established, settings.policy != .geometry, arPose != nil, worldFromAR == nil, lastGood != nil {
            key = nil; secondary = nil; history.removeAll()
            worldFromIMU = nil; lastGood = nil; depthSinceAR = false
            velocity = .zero; goodStreak = 0; supportedStreak = 0
        }
        let before = translation(pose)
        let dt = Float(timestamp - (lastGood ?? timestamp))
        featureSource = ""
        let projected = settings.acceleration && settings.policy != .visual
            ? inertia.prediction(at:timestamp,horizon:settings.horizon) : nil
        let drift = projected.flatMap { v in worldFromIMU.map { $0.act(v) } }
        var guess = drift ?? prior(dt:dt,motion:acceleration,visual:visualDelta,settings:settings)
        let imageStep = visualDelta.flatMap { v in worldFromIMU.map { $0.act(v) } }
        let useImage = settings.useLuma && lastGood != nil && lastGood == lastEstimate &&
            dt > 0 && dt < 0.12 && imageStep.map { simd_distance($0,guess) < 0.055 } == true
        if useImage, let imageStep { guess += (imageStep-guess)*0.55 }
        // A previously bound AR world can restore the basis after a restart.
        // In geometry mode no subsequent visual poses drive the solution.
        let restoreBasis = worldFromAR != nil && worldFromIMU == nil
        var transfer = false
        if let last = observedAR, let arPose, let attitude {
            let interval = Float(timestamp-last.time)
            let arTurn = Q(last.pose).inverse * Q(arPose)
            let gyroTurn = last.attitude.inverse * attitude
            let continuous = interval > 0 && interval < 0.12 &&
                simd_distance(last.pose[3],arPose[3]) < 0.012 + 2.6*interval &&
                simd_angleBetween(arTurn,gyroTurn) < 0.055
            transfer = continuous && previousPolicy == .geometry && settings.policy != .geometry && worldFromAR != nil
            observedAR = continuous && !transfer ? (arPose,attitude,timestamp) : nil
        } else { observedAR = nil }
        var result = solve(grid:grid,arPose:settings.policy == .geometry && !restoreBasis ? nil : arPose,
                           timestamp:timestamp,attitude:attitude,guess:guess,settings:settings,
                           imageStep:useImage ? imageStep : nil,drift:drift,transfer:transfer)
        // ARKit can report normal long after the old geometric keyframe
        // left the field of view. Do not require that same ICP to succeed
        // forever, or bind an arbitrary AR origin to an existing map.
        if !result.reliable, !result.supported, established, dt > 0.32,
           settings.policy != .geometry, let arPose, let attitude, let base = worldFromIMU {
            recoveryStatus = "请对准已扫区域"
            if !dark, let candidate = anchorPose,
               simd_distance(candidate[3],pose[3]) <= 0.45,
               simd_angleBetween(Q(candidate),base*attitude) < 0.10 {
                if rejoin.observe(grid,at:candidate,imu:attitude,time:timestamp,strict:settings.strict) {
                    relock(grid:grid,pose:candidate,timestamp:timestamp,attitude:attitude,arPose:arPose)
                    rejoinCount += 1; resumedFromAnchor = true
                    recoveryStatus = "锚点复位"
                    // No writes on the rebinding frame. The next estimate
                    // must also pass the normal strict streak if enabled.
                    result = TrackingResult(pose:candidate,reliable:false,quality:0.55,
                                            label:"已找回视觉锚点",usedAR:true,verifying:true)
                } else if rejoin.checking {
                    recoveryStatus = "保持平稳 · 核验视觉锚点"
                }
            } else { rejoin = VisualRejoin() }
        } else { rejoin = VisualRejoin() }
        lastEstimate = timestamp
        previousPolicy = settings.policy
        if result.reliable {
            supportedStreak = 0
            secondary = nil
            if settings.policy == .geometry, let arPose {
                worldFromAR = result.pose * arPose.inverse
                if let attitude { observedAR = (arPose,attitude,timestamp) }
            } else if result.usedAR, let arPose, let attitude {
                // Carry the last visual anchor into geometry-only mode even
                // when the very first depth frame there is degenerate.
                observedAR = (arPose,attitude,timestamp)
            }
            if dt > 0.001 && dt < 0.12 {
                let v = (translation(result.pose)-before)/dt
                velocity = simd_length(v) < 2.8 ? velocity*0.6 + v*0.4 : .zero
            } else { velocity = .zero }
            // Do not feed a correction of the coordinate frame back into the
            // accelerometer as if it were a sudden movement of the phone.
            var referenceVelocity = adjusted ? nil : worldFromIMU.map { $0.inverse.act(velocity) }
            if dim {
                // Frame-to-frame depth jitter of just 1 cm at 60 Hz can
                // inject 0.6 m/s into dead reckoning. Only feed back a
                // velocity measured over a longer uninterrupted baseline.
                referenceVelocity = nil
                let location = translation(result.pose)
                if adjusted || dt > 0.08 || velocityReference == nil {
                    velocityReference = (timestamp,location)
                } else if let start = velocityReference, timestamp-start.time >= 0.10 {
                    let elapsed = Float(timestamp-start.time)
                    let measured = (location-start.location)/elapsed
                    if elapsed < 0.20 && simd_length(measured) < 2.5 {
                        referenceVelocity = worldFromIMU.map { $0.inverse.act(measured) }
                    }
                    velocityReference = (timestamp,location)
                }
            }
            inertia.anchor(time:timestamp,measuredVelocity:referenceVelocity)
            goodStreak = min(goodStreak+1,4)
            if settings.strict && goodStreak<3 {
                result.reliable = false
                result.verifying = true
                result.label = "连续核验中"
            }
        } else {
            velocityReference = nil
            goodStreak = 0
            supportedStreak = result.supported ? min(4,supportedStreak+1) : 0
            // A previously flat view can acquire useful structure during a
            // brief motion. Keep a second measured view, without extending
            // the inertial timeout. A full geometric fit must confirm it.
            if !result.supported { secondary = nil }
            else if supportedStreak >= 2 && dt < 0.65 && simd_length(guess) < 0.20 &&
                        timestamp - (secondary?.time ?? -.infinity) > 0.12 {
                secondary = Keyframe(grid:grid,pose:result.pose,time:timestamp)
            }
            if result.supported && supportedStreak < (settings.strict ? 3 : 2) {
                result.supported = false
                result.label = "惯性推算 · 深度核验中"
            }
            if dt > 0.12 { velocity = .zero }
        }
        if result.reliable || result.supported { established = true }
        return result
    }

    private func solve(grid:DepthGrid, arPose:M4?, timestamp:Double,attitude:Q?,
                       guess:V3, settings:NavigationSettings, imageStep:V3?, drift:V3?, transfer:Bool) -> TrackingResult {
        lastAttitude = attitude
        let dt = Float(max(0, timestamp - (lastGood ?? timestamp)))
        let step = max(min(0.35, 0.045 + dt * 2.8),drift.map { simd_length($0)+0.06 } ?? 0)
        let previous = translation(pose)
        if dim {
            guard attitude != nil else {
                return TrackingResult(pose:pose,reliable:false,quality:0,label:"等待姿态")
            }
            guard grid.points.lazy.filter({ $0.z < -0.1 && simd_length_squared($0) < 49 }).prefix(80).count == 80 else {
                dimStatus = "深度不足"
                return TrackingResult(pose:pose,reliable:false,quality:0,label:"等待深度 · 暂停写图")
            }
        }
        if let arPose, worldFromAR != nil || lastGood == nil {
            var alignment = worldFromAR ?? matrix_identity_float4x4
            var candidate = alignment * arPose
            let displacement = simd_distance(previous, translation(candidate))
            let turn = simd_angleBetween(Q(pose), Q(candidate))
            let jump = !transfer && lastGood != nil && (displacement > step || turn > min(1.0, 0.18 + dt * 9))
            if jump {
                if let pendingAR,
                   simd_distance(translation(candidate), translation(pendingAR)) < 0.1,
                   simd_angleBetween(Q(candidate), Q(pendingAR)) < 0.18 {
                    pendingCount += 1
                } else {
                    pendingCount = 1
                }
                pendingAR = candidate
                if pendingCount < 5 {
                    return TrackingResult(pose: pose, reliable: false, quality: 0.2, label: "重定位中")
                }
            }
            // A recovered AR world can be internally stable but offset by
            // less than one allowed motion step. Bind it to a simultaneous
            // depth observation before writing in that coordinate frame.
            if !transfer, settings.policy != .visual, lastGood != nil, worldFromIMU != nil,
               depthSinceAR || jump || displacement > 0.025 + min(dt,0.1)*1.35 {
                if let key, let attitude, let worldFromIMU,
                   let match = key.match(grid,rotation:worldFromIMU*attitude,guess:previous+guess,maxStep:min(step,0.15),sparse:dim),
                   match.1 >= max(settings.strict ? 0.56 : 0.48,settings.minimumScore) {
                    let error = simd_distance(match.0,translation(candidate))
                    if dim { residualMM = error*1000; dimStatus = "恢复核验" }
                    if jump || error > (depthSinceAR ? 0.008 : 0.035) ||
                        simd_angleBetween(Q(candidate),match.2) > (depthSinceAR ? 0.008 : 0.035) {
                        candidate = rigid(match.2,match.0)
                        alignment = candidate*arPose.inverse
                        adjusted = dim
                    }
                } else if jump || (depthSinceAR && (settings.strict || displacement > 0.035 || turn > 0.045)) {
                    return TrackingResult(pose:pose,reliable:false,quality:0.2,label:"跳变 · 等待匹配")
                }
            }
            if jump || transfer { history.removeAll() }
            if jump || transfer || depthSinceAR { dimBasis = nil }
            var quality:Float = 0.95
            if dim, let attitude, let base = dimBasis, let key, !jump, !transfer, !depthSinceAR {
                // Check small, cumulative drift even if ARKit still reports
                // normal tracking. Keep both a geometric and an IMU reference
                // independent of the latest AR pose.
                let orientation = base * attitude
                let seed = translation(candidate)
                let threshold = max(settings.strict ? 0.56 : 0.49,settings.minimumScore)
                var fit = key.match(grid,rotation:orientation,guess:seed,maxStep:0.11,sparse:true)
                if (fit?.1 ?? 0) < threshold, timestamp-lastReverse > 0.045 {
                    lastReverse = timestamp
                    fit = key.reverse(grid,rotation:orientation,guess:seed,maxStep:0.055,
                                      minimum:threshold,strict:settings.strict)
                    reversed = fit != nil
                }
                if let fit, fit.1 >= threshold {
                    let difference = fit.0-seed
                    let error = simd_length(difference)
                    let angle = simd_angleBetween(fit.2,Q(candidate))
                    residualMM = error*1000
                    // A conflicting observation is ambiguous. A large isolated
                    // mismatch must not permanently relocate the whole model.
                    if error > 0.075 || angle > 0.060 {
                        return rejectDim(candidate,timestamp)
                    }
                    let amount = error > 0.002 ? min(0.52,0.008/error) : 0
                    let turnGain:Float = angle > 0.003 ? min(0.42,0.006/angle) : 0
                    if amount > 0 || turnGain > 0 {
                        candidate = rigid(simd_slerp(Q(candidate),fit.2,turnGain),seed+difference*amount)
                        alignment = candidate*arPose.inverse
                        adjusted = true
                        lastDimCorrection = timestamp
                    }
                    quality = fit.1
                    dimStatus = adjusted ? "实测纠偏" : "深度吻合"
                    if error > 0.022 || angle > 0.018 {
                        worldFromAR = alignment
                        return rejectDim(candidate,timestamp)
                    }
                } else {
                    // Do not accept a high ISO visual pose unconditionally.
                    // In weak geometry, check the projected ranges and the
                    // motion prior. Keep bounded stationary drift off walls.
                    let offset = Q(key.pose).inverse.act(seed-translation(key.pose))
                    let seen = DepthLandmarks.overlap(reference:key.grid,current:grid,
                        rotation:Q(key.pose).inverse*Q(candidate),offset:offset,strict:settings.strict)
                    let smooth = simd_distance(previous+guess,seed) < (settings.strict ? 0.022 : 0.045)
                    let staticView = inertia.calibrated && inertia.stationary && settings.acceleration &&
                        simd_angleBetween(orientation,Q(pose)) < 0.003
                    if !seen || !smooth || settings.minimumScore > 0.58 ||
                        simd_angleBetween(orientation,Q(candidate)) > 0.035 {
                        // A very sparse, not-yet-established reference may
                        // collect aligned real returns for the next check.
                        if !established {
                            if timestamp - key.time > 0.55 {
                                // No accepted map or path yet. Discard a bad
                                // cold-start reference after a long dropout.
                                self.key = nil; dimBasis = nil
                            } else if displacement < 0.008 && turn < 0.008 {
                                self.key?.collect(grid,at:candidate,time:timestamp)
                            }
                        }
                        return rejectDim(candidate,timestamp)
                    }
                    if staticView && displacement > 0.0003 {
                        candidate = rigid(orientation,previous)
                        alignment = candidate*arPose.inverse
                        adjusted = true
                    }
                    quality = 0.58
                    dimStatus = "深度复核"
                }
            }
            depthSinceAR = false
            pendingCount = 0
            pendingAR = nil
            worldFromAR = alignment
            if let attitude { worldFromIMU = Q(candidate) * attitude.inverse }
            pose = candidate
            lastGood = timestamp
            if grid.points.count >= 50 {
                let renew = !dim || dimBasis == nil || key == nil || (reversed && !adjusted) ||
                    key.map { simd_distance($0.pose[3],pose[3]) > (quality < 0.64 ? 0.055 : 0.13) ||
                        simd_angleBetween(Q($0.pose),Q(pose)) > (quality < 0.64 ? 0.10 : 0.21) ||
                        ($0.time+1.6 < timestamp && lastDimCorrection+0.3 < timestamp) } == true
                if renew {
                    key = Keyframe(grid: grid, pose: pose, time: timestamp)
                    dimBasis = dim ? worldFromIMU : nil
                } else { key?.collect(grid,at:pose,time:timestamp) }
            }
            return TrackingResult(pose: pose, reliable: true, quality: quality, label: dim ? "视觉＋深度" : "视觉惯性", usedAR:true)
        }
        pendingCount = 0
        pendingAR = nil
        if settings.policy == .visual && !(arPose != nil && worldFromAR == nil && lastGood != nil) {
            return TrackingResult(pose:pose,reliable:false,quality:0,label:"等待视觉定位")
        }
        if lastGood == nil, worldFromAR != nil {
            return TrackingResult(pose: pose, reliable: false, quality: 0, label: "等待重定位")
        }
        guard let attitude else {
            return TrackingResult(pose: pose, reliable: false, quality: 0, label: "定位丢失")
        }
        let originReady = settings.acceleration && inertia.calibrated && inertia.stationary
        if lastGood == nil && (originReady || key == nil || timestamp - (key?.time ?? 0) > 0.3) {
            guard grid.points.lazy.filter({ $0.z < -0.1 && simd_length_squared($0) < 49 }).prefix(50).count == 50 else {
                return TrackingResult(pose: pose, reliable: false, quality: 0, label: "等待深度")
            }
            worldFromIMU = Q(ix: 0, iy: 0, iz: 0, r: 1)
            pose = rigid(attitude, .zero)
            key = Keyframe(grid: grid, pose: pose, time: timestamp)
            if originReady {
                lastGood = timestamp
                depthSinceAR = true
                return TrackingResult(pose:pose,reliable:true,quality:0.68,label:"静止原点")
            }
            return TrackingResult(pose: pose, reliable: false, quality: 0.2, label: "深度初始化")
        }
        guard let worldFromIMU, let key else {
            return TrackingResult(pose: pose, reliable: false, quality: 0, label: "等待重定位")
        }
        let rotation = worldFromIMU * attitude
        let predicted = rigid(rotation, previous)
        var result = key.match(grid, rotation: rotation, guess: previous + guess, maxStep: lastGood == nil ? 0.15 : step,sparse:dim)
        let minimum = settings.strict ? max(0.56,settings.minimumScore) : settings.minimumScore
        let basis = Q(key.pose)
        let relative = basis.inverse*rotation
        let origin = translation(key.pose)
        let relativeGuess = basis.inverse.act(previous+guess-origin)
        if dim && (result?.1 ?? 0) < minimum && timestamp-lastReverse > 0.045 {
            lastReverse = timestamp
            if let back = key.reverse(grid,rotation:rotation,guess:previous+guess,
                                      maxStep:min(0.07,step),minimum:minimum,strict:settings.strict),
               result.map({ simd_distance($0.0,back.0) < 0.024 }) ?? true {
                reversed = true
                result = back
                featureSource = "反向深度匹配"
            }
        }
        if (result?.1 ?? 0) < minimum, let secondary, let drift, timestamp-secondary.time <= 0.15,
           let recent = secondary.match(grid,rotation:rotation,guess:previous+drift,maxStep:0.026,sparse:dim),
           recent.1 >= max(0.59,minimum), simd_angleBetween(recent.2,rotation) < 0.015,
           DepthLandmarks.overlap(reference:key.grid,current:grid,rotation:relative,
                offset:basis.inverse.act(recent.0-origin),strict:settings.strict) {
            result = recent
            featureSource = "惯性＋深度重捕"
        }
        if (result?.1 ?? 0) < max(minimum,0.52), settings.landmarks,
           let match = DepthLandmarks.match(reference:key.grid,current:grid,rotation:relative,guess:relativeGuess) {
            let point = origin+basis.act(match)
            if simd_distance(point,previous) <= step && (drift == nil || simd_distance(previous+guess,point) < 0.085) {
                // A new coarse correspondence can bring ICP back into range.
                let refined = key.match(grid,rotation:rotation,guess:point,maxStep:min(step,0.055),sparse:dim)
                if let refined, refined.1 >= minimum { result = refined }
                else if DepthLandmarks.overlap(reference:key.grid,current:grid,rotation:relative,offset:match,strict:true) {
                    result = (point,0.64,rotation)
                }
                if (result?.1 ?? 0) >= minimum { featureSource = "深度特征" }
            }
        }
        if (result?.1 ?? 0) < minimum, let imageStep, simd_length(imageStep) <= step,
           DepthLandmarks.overlap(reference:key.grid,current:grid,rotation:relative,
               offset:basis.inverse.act(previous+imageStep-origin),strict:true) {
            // Texture can constrain tangential motion on a flat surface.
            // Require matching metric depth in multiple image sectors too.
            result = (previous+imageStep,0.62,rotation)
            featureSource = "图像＋深度"
        }
        // Local loop closure only. Avoid distant look-alike surfaces by
        // requiring proximity, similar orientation and high overlap.
        if settings.localHistory && timestamp - lastRecovery > 0.4 {
            lastRecovery = timestamp
            let near = history.first {
                timestamp - $0.time > 2 &&
                simd_distance(translation($0.pose), previous) < 0.22 &&
                simd_angleBetween(Q($0.pose), rotation) < 0.24
            }
            if let near, let match = near.match(grid, rotation: rotation, guess: previous, maxStep: min(step, 0.10),sparse:dim),
               match.1 > 0.63 {
                if let current = result {
                    // A single old keyframe must not pull an otherwise healthy
                    // pose onto a different edge in a repeated structure.
                    if simd_distance(current.0,match.0) < 0.02 && simd_angleBetween(current.2,match.2) < 0.012 &&
                        match.1 >= current.1 - 0.035 { result = match }
                } else { result = match }
            }
        }
        if dim && (result?.1 ?? 0) < minimum && originReady && timestamp-key.time < 0.55 &&
            simd_distance(previous,origin) < 0.005 && simd_angleBetween(Q(key.pose),rotation) < 0.008 {
            self.key?.collect(grid,at:predicted,time:timestamp)
        }
        if (result?.1 ?? 0) < minimum, let drift, lastGood != nil {
            let offset = basis.inverse.act(previous+drift-origin)
            let supported = DepthLandmarks.overlap(reference:key.grid,current:grid,
                rotation:relative,offset:offset,strict:settings.strict)
            if dim && !supported && (dt > 0.18 || simd_length(drift) > 0.04) {
                // Keep searching around the prediction, but do not drag
                // unverified historical surfaces through the live view.
                dimStatus = "推算未获深度支持"
                return TrackingResult(pose:predicted,reliable:false,quality:0.16,label:"仅姿态 · 暂停叠加")
            }
            return TrackingResult(pose:rigid(rotation,previous+drift),reliable:false,
                quality:supported ? 0.48 : 0.18,label:supported ? "惯性推算 · 深度辅助" : "惯性推算 · 仅预览",
                estimated:true,supported:supported)
        }
        guard let (location, confidence, orientation) = result else {
            // Preserve rotational response, but never integrate this pose.
            return TrackingResult(pose: predicted, reliable: false, quality: 0.2, label: "仅姿态 · 定位弱")
        }
        guard confidence >= minimum, simd_distance(previous,location) <= step else {
            return TrackingResult(pose:predicted,reliable:false,quality:confidence,label:"匹配弱 · 暂停写图")
        }
        if dim, let drift, dt > 0, dt < 0.18 {
            // The depth registration can lock onto an adjacent surface.
            // Reject a sudden shift contradicted by a calibrated motion prior.
            let innovation = simd_distance(previous+drift,location)
            if innovation > 0.022 + 0.22*dt || simd_angleBetween(rotation,orientation) > 0.029 {
                dimStatus = "运动与深度冲突"
                return TrackingResult(pose:predicted,reliable:false,quality:0.18,label:"位移冲突 · 暂停写图")
            }
        }
        pose = rigid(orientation, location)
        self.worldFromIMU = simd_normalize(orientation * attitude.inverse)
        dimBasis = nil
        depthSinceAR = true
        lastGood = timestamp
        // Renew while both views still have useful overlap. A sparse
        // reference can disappear before a full 9 cm baseline is reached.
        let fading = dim && confidence < 0.64
        if reversed || secondary != nil || simd_distance(translation(key.pose), location) > (fading ? 0.045 : 0.09) ||
            simd_angleBetween(Q(key.pose), orientation) > (fading ? 0.09 : 0.19) || confidence < 0.46 {
            if settings.localHistory && timestamp - (history.last?.time ?? -.infinity) > 0.5 {
                history.append(key)
                if history.count > 10 { history.removeFirst() }
            }
            self.key = Keyframe(grid: grid, pose: pose, time: timestamp)
        }
        if dim && self.key?.time != timestamp && timestamp-key.time < 0.55 && confidence >= 0.56 {
            self.key?.collect(grid,at:pose,time:timestamp)
        }
        if let arPose {
            // AR first became normal after a dark start. Bind its frame to
            // the already established world using the simultaneous depth fit.
            worldFromAR = pose * simd_inverse(arPose)
            depthSinceAR = false
        }
        return TrackingResult(pose: pose, reliable: true, quality: confidence, label:featureSource.isEmpty ? "深度惯性" : featureSource)
    }

    private func rejectDim(_ candidate:M4,_ timestamp:Double) -> TrackingResult {
        dimStatus = "深度不一致"
        let preview = timestamp - (lastGood ?? -.infinity) < 0.25 && simd_distance(candidate[3],pose[3]) < 0.08
        return TrackingResult(pose:preview ? candidate : pose,reliable:false,quality:0.20,
                              label:"极暗核验 · 暂停写图",estimated:preview)
    }
}

private func simd_angleBetween(_ a: Q, _ b: Q) -> Float {
    2 * acos(min(1, abs(simd_dot(a.vector, b.vector))))
}

// A bounded index of measured night views. Values are copied to the
// registration queue. They are never rendered as current depth.
struct NightPlaces {
    private struct View {
        let frame:Keyframe
        let attitude:simd_quatf
        var left = false
    }
    struct Hit {
        let id:Double
        let pose:simd_float4x4
        let points:[SIMD3<Float>]
    }
    private var views = [View]()
    var count:Int { views.count }
    var hasReturn:Bool { views.contains { $0.left } }

    mutating func remember(_ grid:DepthGrid, pose:simd_float4x4, attitude:simd_quatf, time:Double) {
        guard grid.width >= 48, grid.height >= 36, grid.points.count == grid.width*grid.height,
              let k = grid.intrinsics, time - (views.last?.frame.time ?? -.infinity) >= 0.55 else { return }
        var known = false
        for i in views.indices {
            let old = views[i].frame.pose
            let distance = simd_distance(old[3],pose[3])
            let turn = simd_angleBetween(Q(old),Q(pose))
            if distance > 0.48 || turn > 0.60 { views[i].left = true }
            if distance < 0.22 && turn < 0.26 { known = true }
        }
        guard !known else { return }
        let step = max(1,(max(grid.width,grid.height)+127)/128)
        let w = grid.width/step, h = grid.height/step
        var points = [SIMD3<Float>]()
        points.reserveCapacity(w*h)
        var valid = 0
        for y in 0..<h {
            for x in 0..<w {
                let p = grid.points[(y*grid.width+x)*step]
                points.append(p)
                if p.z.isFinite { valid += 1 }
            }
        }
        guard valid >= max(160,w*h/5) else { return }
        let small = DepthGrid(width:w,height:h,points:points,triangles:[],intrinsics:k/Float(step))
        if views.count >= 32 { views.removeFirst() }
        views.append(View(frame:Keyframe(grid:small,pose:pose,time:time),attitude:attitude))
    }

    // Find recognizable geometry even if the old position estimate is far
    // away. Ambiguous repeated structures cannot choose an origin.
    func recognize(_ grid:DepthGrid, attitude:simd_quatf, time:Double,
                   lost:Bool, retention:Float) -> Hit? {
        var winner:(frame:Keyframe, pose:simd_float4x4, score:Float)?
        for item in views where lost || item.left {
            let key = item.frame
            guard time-key.time > (lost ? 0.75 : 2),
                  retention == 0 || time-key.time <= Double(retention),
                  simd_angleBetween(item.attitude,attitude) < 0.39 else { continue }
            let heading = Q(key.pose)*item.attitude.inverse*attitude
            guard let result = key.match(grid,rotation:heading,guess:translation(key.pose),maxStep:0.17,sparse:true),
                  result.1 >= 0.60, simd_angleBetween(result.2,heading) < 0.03 else { continue }
            let pose = rigid(result.2,result.0)
            let delta = key.pose.inverse * pose
            guard DepthLandmarks.overlap(reference:key.grid,current:grid,rotation:Q(delta),
                                         offset:translation(delta),strict:true) else { continue }
            if let old = winner {
                if simd_distance(old.pose[3],pose[3]) > 0.08 ||
                    simd_angleBetween(Q(old.pose),Q(pose)) > 0.04 { return nil }
                if result.1 <= old.score { continue }
            }
            winner = (key,pose,result.1)
        }
        guard let winner else { return nil }
        let old = winner.frame
        let points = old.grid.points.compactMap { p -> SIMD3<Float>? in
            guard p.z.isFinite else { return nil }
            let q = old.pose * SIMD4(p,1)
            return SIMD3(q.x,q.y,q.z)
        }
        return Hit(id:old.time,pose:winner.pose,points:points)
    }
}
