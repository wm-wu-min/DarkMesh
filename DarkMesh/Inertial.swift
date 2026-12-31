import simd

/// Samples use the gravity-aligned Core Motion frame. The calibrated bias
/// lives in device axes so it rotates with the phone.
struct MotionReading {
    let time: Double
    let attitude: simd_quatf
    let acceleration: SIMD3<Float> // userAcceleration, already in metres/s²
    let rate: Float               // rad/s
}

struct Inertial {
    typealias V = SIMD3<Float>
    private var last: MotionReading?
    private var bias = V.zero, sum = V.zero
    private var quietSince: Double?
    private var count = 0
    private var anchored = false
    private var elapsed: Double = 0
    private var travelled: Float = 0
    private var moved = false
    private(set) var calibrated = false
    private(set) var stationary = false
    private(set) var velocity = V.zero
    private(set) var delta = V.zero
    var timestamp: Double? { last?.time }

    mutating func ingest(_ sample:MotionReading) {
        guard sample.time.isFinite, sample.rate.isFinite, sample.rate >= 0,
              abs(simd_length_squared(sample.attitude.vector)-1) < 0.01,
              simd_length_squared(sample.acceleration) < 225 else { self = Inertial(); return }
        if let last, sample.time <= last.time { return }
        let dt = sample.time - (last?.time ?? sample.time)
        if dt > 0.075 { self = Inertial() }
        let previous = last
        last = sample
        let a = sample.attitude.inverse.act(sample.acceleration)
        let quiet = sample.rate < 0.095 && simd_length(a-bias) < (calibrated ? 0.10 : 0.24)
        if quiet {
            if quietSince == nil { quietSince = sample.time }
            count += 1
            sum += a
            let span = sample.time - (quietSince ?? sample.time)
            if !calibrated, count >= 16, span >= 0.50 {
                let candidate = sum/Float(count)
                if simd_length(candidate) < 0.14 {
                    bias = candidate
                    calibrated = true
                    stationary = true
                    velocity = .zero
                }
            }
            // Constant speed also has zero acceleration. Never declare a
            // moving phone stationary on low acceleration alone.
            if calibrated && span > 0.18 && simd_length(velocity) < 0.035 {
                stationary = true
                velocity = .zero
                if span > 0.5 { bias += (a-bias)*0.003 }
            }
        } else {
            sum = .zero; count = 0; quietSince = nil; stationary = false
        }
        guard calibrated, let previous else { return }
        if stationary && !moved { return }
        moved = true
        elapsed += dt
        if elapsed > 3 || travelled > 1.0 { anchored = false }
        guard !stationary else { return }
        let a0 = previous.acceleration - previous.attitude.act(bias)
        let a1 = sample.acceleration - sample.attitude.act(bias)
        let next = velocity + (a0+a1)*(0.5*Float(dt))
        let step = (velocity+next)*(0.5*Float(dt))
        velocity = next
        travelled += simd_length(step)
        delta += step
        if simd_length(next) > 2.5 { anchored = false }
    }

    /// Only a measured pose or the stationary origin can start the clock.
    /// A prediction must never keep extending its own deadline.
    mutating func anchor(time:Double, measuredVelocity:V?) {
        guard calibrated, let last, abs(time-last.time) < 0.06 else { anchored = false; return }
        if stationary {
            velocity = .zero
        } else if let v = measuredVelocity, simd_length(v) < 2.5 {
            let difference = v-velocity
            if simd_length(difference) < 0.75 { velocity += difference*0.22 }
            else if !anchored { velocity = v }
        } else if !anchored { velocity = .zero }
        delta = .zero
        elapsed = 0; travelled = 0; moved = false
        anchored = true
    }

    func prediction(at time:Double, horizon:Float) -> V? {
        guard calibrated, anchored, let last, abs(last.time-time) < 0.055,
              elapsed <= min(3,Double(horizon)), travelled <= 1 else { return nil }
        return delta
    }
}
