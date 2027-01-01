import AVFoundation
import QuartzCore
import simd

// The capture queue owns filter history. The render and mapping queues
// exchange only immutable frames and never wait for each other's processing.
struct DepthMeasurement {
    let grid:DepthGrid
    let hit:SIMD3<Float>?
    let step:Int
    let valid:Int
    let stamp:Double

    init(_ depth:CVPixelBuffer, confidence:CVPixelBuffer?, lens:Lens, options o:Options,
         hot:Bool, now:Double) {
        let target:Float = o.front ? (hot ? 160 : 320) :
            (hot ? 92 : o.quality == .high || o.mode == .scanner ? 256 : 150)
        let factor:Float = o.style == .points ? 1 : o.complexity
        step = max(1,Int((Float(CVPixelBufferGetWidth(depth))/(target*sqrt(factor))).rounded()))
        let t = o.tuning
        (grid,hit) = lens.grid(depth,confidence:confidence,step:step,limit:max(o.visibleLimit,o.captureLimit),
                               confidenceFloor:t.confidence,edgeScale:t.edge,
                               stepSupport:o.mode == .night && t.steps && !o.front)
        valid = grid.points.reduce(0) { $0 + ($1.z.isFinite ? 1 : 0) }
        stamp = now
    }
}

struct NightFrame {
    let measurement:DepthMeasurement
    let geometry:Geometry
    let pose:simd_float4x4?
    let lens:Lens
    let image:CVPixelBuffer?
    let sequence:Int

    // Only reproject a recent, verified history layer with a small, continuous
    // visual delta. The current depth mesh has its own matching camera pose.
    func worldView(previous:simd_float4x4?, camera:simd_float4x4, stamp:Double,
                   reliable:Bool) -> simd_float4x4? {
        guard reliable, measurement.valid > 0 else { return nil }
        let lag = measurement.stamp-stamp
        if lag == 0 { return camera }
        guard lag > 0, lag < 0.075, let previous, let pose else { return nil }
        let delta = previous.inverse * pose
        guard simd_length_squared(delta[3]-SIMD4<Float>(0,0,0,1)) < 0.0064,
              delta[0].x+delta[1].y+delta[2].z > 2.98 else { return nil }
        return camera * delta
    }
}

final class NightFeed {
    let queue = DispatchQueue(label:"DarkMesh.liveDepth",qos:.userInteractive)
    private let lock = NSLock()
    private var source:ObjectIdentifier?
    private var options = Options()
    private var generation = 0
    private var newest:NightFrame?
    private var produced = 0, presented = 0, solo = 0
    private var renderedSequence = 0
    private var inputStart:Double = 0, inputCount = 0, hz = 0
    // Used only on queue.
    private var filter = StableDepth()
    private var filterGeneration = -1
    private var last = -Double.infinity
    private var id = -2

    func configure(source active:AnyObject?, options value:Options) {
        let key = active.map { ObjectIdentifier($0) }
        lock.lock(); defer { lock.unlock() }
        if source != key || (key != nil && value != options) {
            generation += 1
            newest = nil
            if source != key { inputStart = 0; inputCount = 0; hz = 0 }
        }
        options = value
        source = key
    }

    func latest() -> NightFrame? {
        lock.lock(); defer { lock.unlock() }
        return newest
    }

    func didPresent(sequence:Int, localOnly:Bool) {
        lock.lock(); defer { lock.unlock() }
        if renderedSequence != sequence {
            presented += 1
            if localOnly { solo += 1 }
            renderedSequence = sequence
        }
    }

    func report() -> String {
        lock.lock(); defer { lock.unlock() }
        defer { produced = 0; presented = 0; solo = 0 }
        return "nightFrames=\(produced) shown=\(presented) localOnly=\(solo) inputHz=\(hz)"
    }

    func inputRate() -> Int {
        lock.lock(); defer { lock.unlock() }
        return hz
    }

    @discardableResult
    func capture(from owner:AnyObject, depth:CVPixelBuffer, confidence:CVPixelBuffer?, lens:Lens,
                 image:CVPixelBuffer?, visual:simd_float4x4?) -> DepthMeasurement? {
        let now = CACurrentMediaTime()
        lock.lock()
        guard source == ObjectIdentifier(owner) else { lock.unlock(); return nil }
        let o = options, epoch = generation
        if inputStart == 0 { inputStart = now }
        else {
            inputCount += 1
            if now-inputStart >= 1 {
                hz = Int((Double(inputCount)/(now-inputStart)).rounded())
                inputStart = now; inputCount = 0
            }
        }
        lock.unlock()
        if epoch != filterGeneration {
            filter = StableDepth(); filterGeneration = epoch; last = -.infinity
        }
        let hot = ProcessInfo.processInfo.thermalState.rawValue >= 2 || o.quality == .eco
        guard now-last >= (hot ? 0.030 : 0.010),
              CVPixelBufferGetPixelFormatType(depth) == kCVPixelFormatType_DepthFloat32 else { return nil }
        last = now
        let sample = DepthMeasurement(depth,confidence:confidence,lens:lens,options:o,hot:hot,now:now)
        let camera = o.navigation.policy == .geometry ? nil : visual
        let local = camera ?? matrix_identity_float4x4
        // Short temporal reprojection only moves a valid sample along its
        // measured ray. Missing returns always remain unknown.
        let points = filter.filter(sample.grid,pose:local,time:now,strength:o.tuning.smoothing,
                                   reliable:camera != nil)
        let vertices = points.map { p -> Sample in
            let v = local * SIMD4(p,1)
            return Sample(position:[v.x,v.y,v.z],time:0)
        }
        id -= 1
        let frame = NightFrame(measurement:sample,
            geometry:Geometry(samples:vertices,indices:sample.grid.triangles),
            pose:camera,lens:lens,image:o.camera > 0 ? image : nil,sequence:id)
        lock.lock(); defer { lock.unlock() }
        guard generation == epoch else { return nil }
        newest = frame
        produced += 1
        return sample
    }
}
