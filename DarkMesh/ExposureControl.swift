import Foundation
#if os(iOS)
import AVFoundation
#endif

// Use measured exposure in every mode, including automatic metering.
// Hold across transient ARKit state changes without changing camera controls.
struct DimGate {
    private var holdUntil = -Double.infinity
    mutating func observe(product:Float, insufficient:Bool, time:Double) -> Bool {
        if insufficient || (product.isFinite && product >= 30_000) {
            holdUntil = time + 0.7
        }
        return time < holdUntil
    }
}

enum ExposureProfile: String, Codable, CaseIterable {
    case system = "系统自动", lowLight = "极暗自适应", manual = "手动曝光"
}

// The exposure product is a camera-metering heuristic, not a lux reading.
// Separate thresholds and two successive observations avoid toggling on noise.
struct ExposureMeter {
    private(set) var dark = false
    private var changes = 0

    mutating func observe(milliseconds: Float, iso: Float, offset: Float) -> Bool {
        guard milliseconds.isFinite, iso.isFinite, milliseconds > 0, iso > 0 else { return dark }
        let product = milliseconds * iso
        let low = dark ? product > 3_000 || offset < -0.5 : product >= 7_000 || offset < -1.25
        changes = low == dark ? 0 : changes + 1
        if changes >= 2 { dark = low; changes = 0 }
        return dark
    }

    static func manual(milliseconds: Float, iso: Float, ar: Bool, frame: Double,
                       minimum: Double, maximum: Double, minISO: Float, maxISO: Float)
        -> (seconds: Double, iso: Float, clipped: Bool)? {
        guard milliseconds.isFinite, iso.isFinite, milliseconds > 0, iso > 0,
              minimum.isFinite, maximum.isFinite, minimum > 0, frame.isFinite,
              minISO.isFinite, maxISO.isFinite, minISO > 0, minISO <= maxISO else { return nil }
        let ceiling = min(frame,maximum,ar ? 1.0/30 : 1.0/15)
        guard minimum <= ceiling else { return nil }
        let requested = Double(milliseconds)/1000
        let duration = min(ceiling,max(minimum,requested))
        let sensitivity = min(maxISO,max(minISO,iso))
        return (duration,sensitivity,abs(requested-duration) > 0.00001 || iso != sensitivity)
    }
}

#if os(iOS)
/// Call on the serial capture queue. Relinquish our overrides before pausing
/// the source. No frame-rate property is written, including in manual mode.
final class ExposureControl {
    private var camera: AVCaptureDevice?
    private var mode = ExposureProfile.system
    private var meter = ExposureMeter()
    private var originalBias: Float?
    private var enabledBoost = false
    private var lockedExposure = false
    private var last = -Double.infinity
    private var status = "等待相机"
    private(set) var exposureProduct: Float = 0

    func reset() {
        if let camera { _ = release(camera) }
        self.camera = nil
        exposureProduct = 0
        mode = .system
        meter = ExposureMeter()
        last = -.infinity
    }

    private func release(_ device: AVCaptureDevice) -> Bool {
        guard lockedExposure || enabledBoost || originalBias != nil else { return true }
        do {
            try device.lockForConfiguration()
            defer { device.unlockForConfiguration() }
            if lockedExposure && device.isExposureModeSupported(.continuousAutoExposure) {
                device.exposureMode = .continuousAutoExposure
            }
            if enabledBoost && device.isLowLightBoostSupported {
                device.automaticallyEnablesLowLightBoostWhenAvailable = false
            }
            if let bias = originalBias, bias >= device.minExposureTargetBias,
               bias <= device.maxExposureTargetBias {
                device.setExposureTargetBias(bias,completionHandler:nil)
            }
            lockedExposure = false
            originalBias = nil
            enabledBoost = false
            return true
        } catch { return false }
    }

    func update(device: AVCaptureDevice?, profile: ExposureProfile, milliseconds: Float,
                iso: Float, ar: Bool, timestamp: Double) -> String {
        if camera !== device || mode != profile {
            if let camera, !release(camera), camera === device { return "等待恢复自动曝光" }
            lockedExposure = false; originalBias = nil; enabledBoost = false
            camera = device; mode = profile
            meter = ExposureMeter()
            last = -.infinity
        }
        guard let device, device.isConnected else { exposureProduct = 0; return "相机未开放曝光控制" }
        if timestamp >= last && timestamp-last < (profile == .manual ? 0.15 : 0.35) { return status }
        last = timestamp
        let actualMS = Float(device.exposureDuration.seconds*1000)
        let actualISO = device.iso
        exposureProduct = actualMS > 0 && actualISO > 0 ? actualMS*actualISO : 0
        let reading = actualMS.isFinite && actualISO.isFinite && actualMS > 0 && actualISO > 0
            ? String(format:"%.1f ms · ISO %.0f",actualMS,actualISO) : "等待测光"
        let state: String
        switch profile {
        case .system: state = "系统"
        case .lowLight:
            if meter.observe(milliseconds:actualMS,iso:actualISO,offset:device.exposureTargetOffset) {
                state = boost(device,ar:ar)
            } else {
                state = release(device) ? "自动测光" : "等待恢复自动曝光"
            }
        case .manual:
            state = apply(device,milliseconds:milliseconds,iso:iso,ar:ar)
        }
        status = state + " · " + reading
        return status
    }

    private func boost(_ device: AVCaptureDevice, ar: Bool) -> String {
        // Keep the automatic exposure loop active across sudden light changes.
        if originalBias != nil || enabledBoost {
            return device.isLowLightBoostEnabled ? "低光增强" : originalBias != nil ? "曝光补偿" : "低光待机"
        }
        do {
            try device.lockForConfiguration()
            defer { device.unlockForConfiguration() }
            if device.isLowLightBoostSupported && !device.automaticallyEnablesLowLightBoostWhenAvailable {
                device.automaticallyEnablesLowLightBoostWhenAvailable = true
                enabledBoost = true
            }
            let base = device.exposureTargetBias
            let bias = min(device.maxExposureTargetBias, base + (ar ? 1 : 1.33))
            if device.exposureMode == .continuousAutoExposure, base.isFinite, bias.isFinite,
               bias > base, bias >= device.minExposureTargetBias {
                originalBias = base
                device.setExposureTargetBias(bias,completionHandler:nil)
                return "曝光补偿"
            }
            if device.isLowLightBoostEnabled { return "低光增强" }
            return enabledBoost ? "低光待机" : "系统曝光受限"
        } catch { return "相机忙，等待重试" }
    }

    private func apply(_ device: AVCaptureDevice, milliseconds: Float, iso: Float, ar: Bool) -> String {
        do {
            try device.lockForConfiguration()
            defer { device.unlockForConfiguration() }
            let format = device.activeFormat
            let frame = device.activeVideoMaxFrameDuration
            guard device.isExposureModeSupported(.custom),
                  device.isExposureModeSupported(.continuousAutoExposure),
                  let value = ExposureMeter.manual(milliseconds:milliseconds,iso:iso,ar:ar,
                    frame:frame.seconds,minimum:format.minExposureDuration.seconds,
                    maximum:format.maxExposureDuration.seconds,minISO:format.minISO,maxISO:format.maxISO)
            else { return fallback(device) }
            // Clamp a second time with exact rational bounds after conversion.
            let requested = CMTime(seconds:value.seconds,preferredTimescale:1_000_000_000)
            let time = min(frame,min(format.maxExposureDuration,max(format.minExposureDuration,requested)))
            if #available(iOS 27.0, *), !format.supportsExposureModeCustom(
                lensAperture:AVCaptureDevice.currentLensAperture,duration:time,iso:value.iso) {
                return fallback(device)
            }
            if !lockedExposure || device.exposureMode != .custom ||
                abs(device.exposureDuration.seconds-time.seconds) > 0.0001 ||
                abs(device.iso-value.iso) > max(1,value.iso*0.02) {
                device.setExposureModeCustom(duration:time,iso:value.iso,completionHandler:nil)
                lockedExposure = true
            }
            return value.clipped ? "手动 · 已限幅" : "手动"
        } catch { return "相机忙，等待重试" }
    }

    // Called while holding the device lock.
    private func fallback(_ device: AVCaptureDevice) -> String {
        if lockedExposure && device.isExposureModeSupported(.continuousAutoExposure) {
            device.exposureMode = .continuousAutoExposure
            lockedExposure = false
        }
        return "手动不可用"
    }
}
#endif
