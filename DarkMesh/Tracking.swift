import Foundation
import simd
#if os(iOS)
import CoreMotion
#endif

struct TrackingResult {
    var pose: simd_float4x4
    var reliable: Bool
    var quality: Float     // UI heuristic, not a calibrated error bound
    var label: String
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
    private var history: [(Double, Q)] = []

    func start() {
        guard manager.isDeviceMotionAvailable, !manager.isDeviceMotionActive else { return }
        queue.maxConcurrentOperationCount = 1
        manager.deviceMotionUpdateInterval = 0.01
        manager.startDeviceMotionUpdates(using: .xArbitraryZVertical, to: queue) { [weak self] sample, _ in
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
            self.lock.lock()
            self.history.append((sample.timestamp, attitude))
            if self.history.count > 50 { self.history.removeFirst(10) }
            self.lock.unlock()
        }
    }

    func stop() {
        manager.stopDeviceMotionUpdates()
        lock.lock()
        history.removeAll()
        lock.unlock()
    }

    func at(_ t: Double) -> Q? {
        lock.lock()
        defer { lock.unlock() }
        guard let end = history.last, let start = history.first,
              t >= start.0 - 0.025, t <= end.0 + 0.04 else { return nil }
        guard let i = history.lastIndex(where: { $0.0 <= t }) else { return start.1 }
        if i + 1 == history.count { return end.1 }
        let (t0, a) = history[i], (t1, b) = history[i+1]
        guard t1 > t0, t1 - t0 < 0.08 else { return nil }
        return simd_slerp(a, b, Float((t - t0) / (t1 - t0)))
    }
}
#endif

/// Registration in a previous camera's coordinate system. The gyro constrains
/// all three rotation axes. Point-to-plane ICP solves just the translation.
/// Keep a keyframe instead of accumulating jitter between neighboring frames.
private struct Keyframe {
    let grid: DepthGrid
    let pose: M4
    let time: Double

    init(grid: DepthGrid, pose: M4, time: Double) {
        self.grid = DepthGrid(width: grid.width, height: grid.height, points: grid.points, triangles: [])
        self.pose = pose
        self.time = time
    }

    // Recover grid projection from the actual back-projected depth rays, so
    // downsampling and intrinsics changes don't need a camera-specific model.
    private func projection() -> SIMD4<Float>? {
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

    func match(_ current: DepthGrid, rotation: Q, guess: V3, maxStep: Float) -> (V3, Float)? {
        guard let k = projection() else { return nil }
        let inverse = Q(pose).inverse
        let relative = inverse * rotation
        let origin = translation(pose)
        var t = inverse.act(guess - origin)
        let step = max(1, Int(sqrt(Double(current.points.count) / 800)))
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
        var score: Float = 0
        for iteration in 0..<4 {
            var hessian = simd_float3x3(diagonal: .zero)
            var gradient = V3.zero
            var total: Float = 0, error: Float = 0
            let limit: Float = iteration == 0 ? 0.18 : 0.085
            for p in points {
                let q = p + t
                guard q.z < -0.1 else { continue }
                let x = k.z - k.x * q.x / q.z + 0.5
                let y = k.w + k.y * q.y / q.z + 0.5
                guard x >= 1, x < Float(w-1), y >= 1, y < Float(h-1) else { continue }
                let i = Int(y) * w + Int(x)
                let center = grid.points[i]
                guard abs(center.z - q.z) < limit else { continue }
                let dx = grid.points[i+1] - grid.points[i-1]
                let dy = grid.points[i+w] - grid.points[i-w]
                let span = min(0.32, 6 * -q.z / min(k.x, k.y) + 0.025)
                guard simd_length_squared(dx) < span * span, simd_length_squared(dy) < span * span else { continue }
                let n = simd_normalize(simd_cross(dx, dy))
                let d = simd_dot(center - q, n)
                guard abs(d) < limit else { continue }
                let weight = min(1, 0.025 / max(abs(d), 0.0001))
                let a = weight * n
                hessian += simd_float3x3(a * n.x, a * n.y, a * n.z)
                gradient += a * d
                error += abs(d) * weight
                total += weight
            }
            let fraction = total / Float(points.count)
            guard total >= 35, fraction > 0.35 else { return nil }
            // A single wall cannot constrain lateral motion. Reject degenerate
            // geometry instead of treating the unobserved directions as zero.
            let condition = simd_determinant(hessian) / (total * total * total)
            guard condition > 0.00055 else { return nil }
            let shift = simd_inverse(hessian) * gradient
            guard simd_length(shift) < 0.18 else { return nil }
            t += shift
            let residual = error / total
            score = min(0.79, 0.25 + fraction * 0.5 + min(0.1, condition * 10) - residual * 4)
            if iteration == 3 || simd_length(shift) < 0.001 {
                guard residual < 0.030, simd_length(shift) < 0.016 else { return nil }
                break
            }
        }
        let location = origin + Q(pose).act(t)
        guard simd_distance(location, guess) < maxStep else { return nil }
        return (location, score)
    }
}

/// Call on one capture queue. Clients must gate map and route writes on reliable.
final class Tracker {
    #if os(iOS)
    private let imu = Attitudes()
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

    func start() {
        #if os(iOS)
        imu.start()
        #endif
    }

    func stop() {
        #if os(iOS)
        imu.stop()
        #endif
        // A restarted xArbitraryZVertical reference has a new yaw. Only a
        // known AR transform can re-establish that relation in an old world.
        lastAttitude = nil
        worldFromIMU = nil
        if lastGood == nil { key = nil }
    }

    func reset(worldFromAR: simd_float4x4? = nil) {
        self.worldFromAR = worldFromAR
        pose = matrix_identity_float4x4
        lastAttitude = nil
        worldFromIMU = nil
        key = nil
        history.removeAll()
        lastGood = nil
        lastRecovery = -.infinity
        pendingAR = nil
        pendingCount = 0
    }

    func update(grid: DepthGrid, arPose: simd_float4x4?, timestamp: Double, front: Bool = false) -> TrackingResult {
        #if os(iOS)
        // The front optical axis points out of the display. Flip the rear
        // basis about the sensor's horizontal axis for unmirrored frames.
        let attitude = imu.at(timestamp).map { front ? $0 * Q(angle:.pi,axis:[1,0,0]) : $0 }
        #else
        let attitude: Q? = nil
        #endif
        return estimate(grid: grid, arPose: arPose, timestamp: timestamp, attitude: attitude)
    }

    // Kept distinct from the hardware reader for deterministic regression tests.
    func estimate(grid: DepthGrid, arPose: simd_float4x4?, timestamp: Double, attitude: simd_quatf?) -> TrackingResult {
        lastAttitude = attitude
        let dt = Float(max(0, timestamp - (lastGood ?? timestamp)))
        let step = min(0.35, 0.045 + dt * 2.8)
        let previous = translation(pose)
        if let arPose, worldFromAR != nil || lastGood == nil {
            let alignment = worldFromAR ?? matrix_identity_float4x4
            let candidate = alignment * arPose
            // Drop an isolated AR jump. Sustained, internally coherent normal
            // tracking can still recover after true ARKit relocalization.
            if lastGood != nil && (simd_distance(previous, translation(candidate)) > step ||
                    simd_angleBetween(Q(pose), Q(candidate)) > min(1.0, 0.18 + dt * 9)) {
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
                history.removeAll()
            }
            pendingCount = 0
            pendingAR = nil
            worldFromAR = alignment
            if let attitude { worldFromIMU = Q(candidate) * attitude.inverse }
            pose = candidate
            lastGood = timestamp
            if grid.points.count >= 50 {
                key = Keyframe(grid: grid, pose: pose, time: timestamp)
            }
            return TrackingResult(pose: pose, reliable: true, quality: 0.95, label: "视觉惯性")
        }
        pendingCount = 0
        pendingAR = nil
        if lastGood == nil, worldFromAR != nil {
            return TrackingResult(pose: pose, reliable: false, quality: 0, label: "等待重定位")
        }
        guard let attitude else {
            return TrackingResult(pose: pose, reliable: false, quality: 0, label: "定位丢失")
        }
        if lastGood == nil && (key == nil || timestamp - (key?.time ?? 0) > 0.3) {
            guard grid.points.lazy.filter({ $0.z < -0.1 && simd_length_squared($0) < 49 }).prefix(50).count == 50 else {
                return TrackingResult(pose: pose, reliable: false, quality: 0, label: "等待深度")
            }
            worldFromIMU = Q(ix: 0, iy: 0, iz: 0, r: 1)
            pose = rigid(attitude, .zero)
            key = Keyframe(grid: grid, pose: pose, time: timestamp)
            return TrackingResult(pose: pose, reliable: false, quality: 0.2, label: "深度初始化")
        }
        guard let worldFromIMU, let key else {
            return TrackingResult(pose: pose, reliable: false, quality: 0, label: "等待重定位")
        }
        let rotation = worldFromIMU * attitude
        let predicted = rigid(rotation, previous)
        var result = key.match(grid, rotation: rotation, guess: previous, maxStep: lastGood == nil ? 0.15 : step)
        // Local loop closure only. Avoid distant look-alike surfaces by
        // requiring proximity, similar orientation and high overlap.
        if timestamp - lastRecovery > 0.4 {
            lastRecovery = timestamp
            let near = history.first {
                timestamp - $0.time > 2 &&
                simd_distance(translation($0.pose), previous) < 0.22 &&
                simd_angleBetween(Q($0.pose), rotation) < 0.24
            }
            if let near, let match = near.match(grid, rotation: rotation, guess: previous, maxStep: min(step, 0.10)),
               match.1 > 0.63 {
                result = match
            }
        }
        guard let (location, confidence) = result else {
            // Preserve rotational response, but never integrate this pose.
            return TrackingResult(pose: predicted, reliable: false, quality: 0.2, label: "仅姿态 · 定位弱")
        }
        pose = rigid(rotation, location)
        lastGood = timestamp
        if simd_distance(translation(key.pose), location) > 0.09 ||
            simd_angleBetween(Q(key.pose), rotation) > 0.19 || confidence < 0.46 {
            if timestamp - (history.last?.time ?? -.infinity) > 0.5 {
                history.append(key)
                if history.count > 10 { history.removeFirst() }
            }
            self.key = Keyframe(grid: grid, pose: pose, time: timestamp)
        }
        if let arPose {
            // AR first became normal after a dark start. Bind its frame to
            // the already established world using the simultaneous depth fit.
            worldFromAR = pose * simd_inverse(arPose)
            self.worldFromIMU = rotation * attitude.inverse
        }
        return TrackingResult(pose: pose, reliable: true, quality: confidence, label: "深度惯性")
    }
}

private func simd_angleBetween(_ a: Q, _ b: Q) -> Float {
    2 * acos(min(1, abs(simd_dot(a.vector, b.vector))))
}
