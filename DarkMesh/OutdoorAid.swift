import Foundation
import simd

/// Horizontal correction only. Positions are camera centres in the same local
/// frame, before applying this term. Core Location never supplies a pose.
struct OutdoorDrift {
    typealias V = SIMD2<Float>
    private struct Pair {
        let local: V, eastNorth: V, accuracy: Float, time: Double
    }
    private struct Pose {
        let p: V, time: Double
    }
    private var history: [Pose] = []
    private var calibration: [Pair] = []
    private var last: Pair?
    private var rotation: V?
    private var baseLocal = V.zero, baseGeo = V.zero
    private var residuals: [V] = []
    private var offset = V.zero, remaining = V.zero
    private var lastSeen = -Double.infinity
    private(set) var status = "等待室外定位"
    var result: SIMD3<Float> { [offset.x,0,offset.y] }

    // Preserve continuity when service is disabled or an anchor expires.
    mutating func pause(_ label: String) {
        if !history.isEmpty { history.removeAll(keepingCapacity:true) }
        if !calibration.isEmpty { calibration.removeAll(keepingCapacity:true) }
        last = nil
        rotation = nil
        residuals.removeAll(keepingCapacity:true)
        remaining = .zero
        status = label
    }

    mutating func track(position: SIMD3<Float>, reliable: Bool, time: Double) {
        guard reliable, time.isFinite, simd_length_squared(position).isFinite else {
            pause("本地定位弱 · 暂停辅助")
            return
        }
        let p = V(position.x,position.z)
        if let prev = history.last {
            let dt = Float(time-prev.time)
            let travelled = simd_distance(prev.p,p)
            if dt < 0 || dt > 0.6 || travelled > 0.15+4*dt {
                pause("本地轨迹中断 · 重新校准")
            } else if let last, time-last.time > 4 {
                pause("室外定位过期")
            } else if let last, time-last.time <= 2, dt > 0, travelled > 0.08*dt {
                // 1 cm/s, at most 0.6% of movement. Do not move a stationary
                // scanner to chase GPS noise, even when residuals are large.
                let norm = simd_length(remaining)
                if norm > 0.00001 {
                    let step = remaining*(min(norm,0.01*dt,0.006*travelled)/norm)
                    let candidate = offset+step
                    offset = candidate / max(1,simd_length(candidate)/0.45)
                    remaining -= step
                }
            }
        }
        history.append(Pose(p:p,time:time))
        if history.count > 360 { history.removeFirst(60) }
    }

    mutating func fix(eastNorth: V, accuracy: Float, maxAccuracy: Float, time: Double) {
        guard time.isFinite, time > lastSeen else { return }
        lastSeen = time
        guard let now = history.last, time <= now.time+0.05, now.time-time <= 2,
              let i = history.lastIndex(where:{ $0.time <= time }) else {
            remaining = .zero
            status = "等待同步定位"
            return
        }
        guard simd_length_squared(eastNorth).isFinite, accuracy > 0,
              maxAccuracy.isFinite, accuracy <= min(10,maxAccuracy) else {
            pause("室外精度不足")
            return
        }
        let before = history[i], after = history[min(i+1,history.count-1)]
        let fraction = Float((time-before.time)/max(0.001,after.time-before.time))
        let p = before.p + (after.p-before.p)*min(1,fraction)
        let sample = Pair(local:p,eastNorth:eastNorth,accuracy:accuracy,time:time)
        let label = String(format:"±%.1f m",accuracy)
        if let last {
            let dt = Float(time-last.time)
            if dt < 0.5 { return }
            let motion = simd_distance(p,last.local)
            if simd_distance(eastNorth,last.eastNorth) > motion + max(3,accuracy+last.accuracy) {
                pause("室外定位跳变 · 暂停辅助")
                return
            }
            if motion < 0.35 {
                remaining = .zero
                status = "等待移动 · "+label
                return
            }
        }
        last = sample
        guard let r = rotation else {
            calibration.append(sample)
            if calibration.count > 60 { calibration.removeFirst() }
            status = "等待长距离校准 · "+label
            if calibration.count >= 8 { calibrate() }
            return
        }
        let d = eastNorth-baseGeo
        let estimated = baseLocal + V(r.x*d.x-r.y*d.y,r.y*d.x+r.x*d.y)
        let error = estimated - p - offset
        guard simd_length(error) <= max(6,accuracy*2.5) else {
            pause("室外与本地不符 · 重新校准")
            return
        }
        residuals.append(error)
        if residuals.count > 5 { residuals.removeFirst() }
        status = "水平辅助 · "+label
        remaining = .zero
        guard residuals.count == 5 else { return }
        let mean = residuals.reduce(.zero,+)/5
        let magnitude = simd_length(mean)
        let deadband = max(0.9,accuracy)
        guard magnitude > deadband,
              residuals.allSatisfy({ simd_dot($0,mean) > 0 && simd_distance($0,mean) < deadband }) else { return }
        remaining = mean*((magnitude-deadband)/magnitude)*0.12
    }

    private mutating func calibrate() {
        // Solve a planar rigid fit, with no scale or altitude adjustment.
        let n = Float(calibration.count)
        let lc = calibration.reduce(V.zero) { $0+$1.local } / n
        let gc = calibration.reduce(V.zero) { $0+$1.eastNorth } / n
        let uncertainty = calibration.reduce(Float(0)) { $0+$1.accuracy } / n
        var covariance = V.zero, localPower: Float = 0, geoPower: Float = 0
        for pair in calibration {
            let a = pair.local-lc, b = pair.eastNorth-gc
            covariance += V(simd_dot(a,b),b.x*a.y-b.y*a.x)
            localPower += simd_length_squared(a)
            geoPower += simd_length_squared(b)
        }
        let baseline = max(6,uncertainty*2)
        guard min(localPower,geoPower) >= n*baseline*baseline else { return }
        let agreement = simd_length(covariance)
        guard agreement > 0.96*sqrt(localPower*geoPower),
              (localPower+geoPower-2*agreement)/n < max(1,uncertainty*uncertainty) else { return }
        rotation = covariance/agreement
        baseGeo = gc
        baseLocal = lc+offset
        calibration.removeAll(keepingCapacity:true)
    }
}

#if os(iOS)
import CoreLocation
import QuartzCore

/// CLLocationManager and the geographic origin live only on the main thread.
/// The capture queue receives relative metres and monotonic sample times.
final class OutdoorAid: NSObject, CLLocationManagerDelegate {
    private struct Fix {
        let displacement: SIMD2<Float>, accuracy: Float, time: Double
    }
    private let lock = NSLock()
    private var enabled = false
    private var service: String? = "室外定位已关闭"
    private var pending: Fix?
    private var drift = OutdoorDrift()
    private var accuracyLimit: Float?
    private var manager: CLLocationManager?
    private var origin: CLLocationCoordinate2D?

    var status: String {
        lock.lock(); defer { lock.unlock() }
        return service ?? drift.status
    }

    func setEnabled(_ value: Bool) {
        lock.lock()
        guard enabled != value else { lock.unlock(); return }
        enabled = value
        pending = nil
        let message = value ? "等待授权" : "室外定位已关闭"
        service = message
        drift.pause(message)
        lock.unlock()
        DispatchQueue.main.async { [weak self] in self?.syncService() }
    }

    func reset() {
        lock.lock()
        pending = nil
        drift = OutdoorDrift()
        lock.unlock()
    }

    func correction(position: SIMD3<Float>, reliable: Bool, maxAccuracy: Float, time: Double) -> SIMD3<Float> {
        lock.lock(); defer { lock.unlock() }
        guard enabled, service == nil else { return drift.result }
        if accuracyLimit != maxAccuracy {
            drift.pause("等待室外定位")
            accuracyLimit = maxAccuracy
        }
        drift.track(position:position,reliable:reliable,time:time)
        if let fix = pending, fix.time <= time {
            pending = nil
            if reliable {
                drift.fix(eastNorth:fix.displacement,accuracy:fix.accuracy,maxAccuracy:maxAccuracy,time:fix.time)
            }
        }
        return drift.result
    }

    private func suspend(_ message: String) {
        lock.lock(); defer { lock.unlock() }
        guard enabled else { return }
        service = message
        drift.pause(message)
        pending = nil
    }

    private func syncService() {
        lock.lock(); let active = enabled; lock.unlock()
        if !active {
            manager?.stopUpdatingLocation()
            manager?.delegate = nil
            manager = nil
            origin = nil
            return
        }
        if manager == nil {
            let location = CLLocationManager()
            manager = location
            location.desiredAccuracy = kCLLocationAccuracyBest
            location.distanceFilter = kCLDistanceFilterNone
            location.pausesLocationUpdatesAutomatically = false
            location.delegate = self
            if location.authorizationStatus == .notDetermined { location.requestWhenInUseAuthorization() }
        }
        guard let manager else { return }
        switch manager.authorizationStatus {
        case .authorizedWhenInUse, .authorizedAlways:
            guard manager.accuracyAuthorization == .fullAccuracy else {
                manager.stopUpdatingLocation()
                origin = nil
                suspend("需开启精确位置")
                return
            }
            suspend("等待室外定位")
            manager.startUpdatingLocation()
        case .notDetermined: suspend("等待授权")
        default:
            manager.stopUpdatingLocation()
            origin = nil
            suspend("未获定位权限")
        }
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        if manager === self.manager { syncService() }
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        guard manager === self.manager else { return }
        suspend((error as? CLError)?.code == .denied ? "未获定位权限" : "室外定位不可用")
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard manager === self.manager, let location = locations.last,
              manager.authorizationStatus == .authorizedWhenInUse ||
              manager.authorizationStatus == .authorizedAlways else { return }
        let age = -location.timestamp.timeIntervalSinceNow
        guard age >= -0.05, age <= 2, location.horizontalAccuracy > 0,
              location.horizontalAccuracy <= 10, CLLocationCoordinate2DIsValid(location.coordinate),
              location.sourceInformation?.isSimulatedBySoftware != true,
              manager.accuracyAuthorization == .fullAccuracy else {
            suspend("室外定位过期或精度不足")
            return
        }
        let point = location.coordinate
        let base = origin ?? point
        origin = base
        let metres = 6_371_000.0 * Double.pi / 180
        let lon = (point.longitude-base.longitude).remainder(dividingBy:360)
        let east = lon * cos(base.latitude * .pi / 180) * metres
        let north = (point.latitude-base.latitude)*metres
        lock.lock(); defer { lock.unlock() }
        guard enabled else { return }
        pending = Fix(displacement:[Float(east),Float(north)],accuracy:Float(location.horizontalAccuracy),
                      time:CACurrentMediaTime()-age)
        service = nil
    }
}
#endif
