import MetalKit
import MetalPerformanceShaders
import WatchConnectivity

/// A watch request consumes one displayed frame. There is no video queue,
/// persistent image cache or background file transfer.
final class WatchRelay: NSObject, WCSessionDelegate {
    private typealias Reply = ([String: Any]) -> Void
    private struct Request {
        let id = UUID()
        let reply: Reply
    }

    var snap: (() -> Void)?
    private let statusLock = NSLock()
    private var status: [String: Any] = [:]
    private let encoding = DispatchQueue(label: "DarkMesh.watch.jpeg", qos: .userInitiated)

    // Watch callbacks hop to the same main queue as MTKView.draw(in:).
    private var pending: Request?
    private var sampling = false
    private var lastSample: Double = 0
    private var readableUntil: Double = 0
    private var scaler: MPSImageLanczosScale?
    private var thumbnail: MTLTexture?

    override init() {
        super.init()
        guard WCSession.isSupported() else { return }
        WCSession.default.delegate = self
        WCSession.default.activate()
    }

    // Called from the capture queue. Avoid retaining the full path or geometry.
    func update(stats: Stats, options: Options) {
        var fields: [String: Any] = [
            "sensor": stats.sensor, "tracking": stats.tracking, "points": stats.count,
            "busy": stats.scanning, "still": stats.singleFrame, "needsAlignment": stats.needsAlignment, "mode": options.mode.rawValue, "front": options.front,
            "notice": stats.warning.isEmpty ? stats.notice : stats.warning
        ]
        let live = options.mode != .map || stats.firstPerson
        let close = options.mode == .night && options.front && !stats.space
        fields["shutter"] = stats.singleFrame ? "加入空间" : close ? "精扫" : "采集"
        fields["ready"] = !stats.busy && !stats.scanning && !stats.needsAlignment &&
            (stats.singleFrame || close || (live && (stats.reliable || stats.inertialCapture) && !options.paused && (options.mode != .map || stats.space)))
        if live, let distance = stats.distance, distance.isFinite, distance > 0 {
            fields["distance"] = Double(distance)
        }
        statusLock.lock()
        status = fields
        statusLock.unlock()
    }

    private func metadata() -> [String: Any] {
        statusLock.lock()
        var fields = status
        statusLock.unlock()
        fields["time"] = Date().timeIntervalSince1970
        return fields
    }

    func session(_ session: WCSession, activationDidCompleteWith activationState: WCSessionActivationState,
                 error: Error?) {
        if let error { print("DarkMesh Watch: \(error.localizedDescription)") }
        if activationState == .activated {
            describe(session)
            DispatchQueue.main.async {
                WatchNetwork.shared.advertise()
                self.syncPeer(session.receivedApplicationContext)
            }
        }
    }

    func session(_ session: WCSession, didReceiveApplicationContext context: [String:Any]) {
        DispatchQueue.main.async { self.syncPeer(context) }
    }

    private func syncPeer(_ fields:[String:Any]) {
        guard let key = fields["watchPublic"] as? Data,
              !UserDefaults.standard.bool(forKey:"watchLANRevoked") else { return }
        WatchNetwork.shared.trust(key)
    }

    private func describe(_ session: WCSession) {
        print("DarkMesh WC paired=\(session.isPaired) installed=\(session.isWatchAppInstalled) reachable=\(session.isReachable)")
    }

    func sessionWatchStateDidChange(_ session: WCSession) {
        describe(session)
        DispatchQueue.main.async { WatchNetwork.shared.advertise() }
    }
    func sessionReachabilityDidChange(_ session: WCSession) { describe(session) }

    private var sent = 0
    private func logFrame(_ size: Int) {
        sent += 1
        if sent == 1 || sent % 60 == 0 {
            print("DarkMesh WC sent=\(sent) JPEG=\(size)")
        }
    }

    func sessionDidBecomeInactive(_ session: WCSession) {
        DispatchQueue.main.async { [weak self] in
            self?.readableUntil = 0
            self?.finish(nil)
        }
    }

    func sessionDidDeactivate(_ session: WCSession) { session.activate() }

    func session(_ session: WCSession, didReceiveMessage message: [String: Any],
                 replyHandler: @escaping ([String: Any]) -> Void) {
        DispatchQueue.main.async { self.respond(message, replyHandler:replyHandler) }
    }

    func respond(_ message:[String:Any], replyHandler:@escaping ([String:Any])->Void) {
        guard UIApplication.shared.applicationState == .active else {
            replyHandler(["accepted": false, "notice": "请在 iPhone 前台打开 DarkMesh",
                          "time": Date().timeIntervalSince1970])
            return
        }
        switch message["op"] as? String {
        case "snap":
            var fields = metadata()
            let sent = message["time"] as? Double ?? 0
            let fresh = abs(Date().timeIntervalSince1970 - sent) < 2
            let allowed = fresh && snap != nil && fields["ready"] as? Bool == true
            fields["accepted"] = allowed
            if allowed { snap?() }
            replyHandler(fields)
        case "preview":
            // Never build up a backlog when transport is slow.
            guard pending == nil else { replyHandler(metadata()); return }
            let request = Request(reply: replyHandler)
            pending = request
            readableUntil = CACurrentMediaTime() + 1.5
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self, id = request.id] in
                guard let self, self.pending?.id == id else { return }
                self.finish(nil)
            }
        default: replyHandler(["accepted": false])
        }
    }

    private func finish(_ frame: [String: Any]?) {
        guard let request = pending else { return }
        pending = nil
        if UIApplication.shared.applicationState == .active {
            request.reply(frame ?? metadata())
        } else {
            request.reply(["accepted": false, "notice": "请在 iPhone 前台打开 DarkMesh",
                           "time": Date().timeIntervalSince1970])
        }
    }

    /// Set drawable usage *before* MTKView acquires the render pass. Retain the
    /// display-only fast path whenever there is no active watch preview.
    func prepare(_ view: MTKView, now: Double) {
        let displayOnly = now >= readableUntil
        if view.framebufferOnly != displayOnly { view.framebufferOnly = displayOnly }
    }

    /// Scale the completed phone image on the GPU, before presenting. Only
    /// the small shared BGRA texture ever crosses to the CPU for JPEG encoding.
    func sample(_ source: MTLTexture, command: MTLCommandBuffer, now: Double, hot: Bool, scanner: ScannerPreview?) {
        guard let id = pending?.id, !sampling, !source.isFramebufferOnly,
              now - lastSample >= (hot ? 0.25 : 0.125) else { return }
        let device = source.device
        guard MPSSupportsMTLDevice(device) else { finish(nil); return }
        let scale = min(1, (hot ? 224.0 : 304.0) / Double(max(source.width, source.height)))
        let w = max(1, Int((Double(source.width) * scale).rounded()))
        let h = max(1, Int((Double(source.height) * scale).rounded()))
        if thumbnail?.width != w || thumbnail?.height != h {
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: .bgra8Unorm, width: w, height: h, mipmapped: false)
            descriptor.storageMode = .shared
            descriptor.usage = [.shaderRead, .shaderWrite]
            thumbnail = device.makeTexture(descriptor: descriptor)
        }
        if scaler == nil { scaler = MPSImageLanczosScale(device: device) }
        guard let target = thumbnail, let scaler else { finish(nil); return }
        let fields = metadata()
        lastSample = now
        sampling = true
        scaler.encode(commandBuffer: command, sourceTexture: source, destinationTexture: target)
        command.addCompletedHandler { [self] command in
            let complete = command.status == .completed
            encoding.async { [self] in
                var livePixels = 0
                let data = complete ? autoreleasepool { Self.jpeg(target,scanner:scanner,livePixels:&livePixels) } : nil
                let visible = livePixels
                DispatchQueue.main.async { [self] in
                    sampling = false
                    guard pending?.id == id else { return }
                    guard let data, CACurrentMediaTime() - now < 0.6 else { finish(nil); return }
                    var reply = fields
                    if scanner != nil {
                        if sent % 60 == 0 { print("DarkMesh scanner preview livePixels=\(visible)") }
                        if visible == 0 {
                            reply["notice"] = "范围内未测到深度"
                            reply["ready"] = false
                        } else if (reply["notice"] as? String)?.isEmpty == true {
                            let tracking = reply["tracking"] as? String ?? ""
                            reply["notice"] = "实时取景 · " + tracking
                        }
                    }
                    logFrame(data.count)
                    reply["jpeg"] = data
                    finish(reply)
                }
            }
        }
    }

    private static func jpeg(_ texture: MTLTexture, scanner: ScannerPreview?, livePixels: inout Int) -> Data? {
        let w = texture.width, h = texture.height
        let flags = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.noneSkipFirst.rawValue
        guard let canvas = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8,
                                     bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: flags),
              let bytes = canvas.data else { return nil }
        texture.getBytes(bytes, bytesPerRow: canvas.bytesPerRow, from: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0)
        if let scanner {
            livePixels = scanner.blend(into:bytes,width:w,height:h,row:canvas.bytesPerRow)
        }
        guard let image = canvas.makeImage() else { return nil }
        let preview = UIImage(cgImage: image)
        for quality: CGFloat in [0.60, 0.38, 0.20] {
            if let data = preview.jpegData(compressionQuality: quality), data.count <= 32 * 1024 { return data }
        }
        return nil
    }
}
