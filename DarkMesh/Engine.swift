import ARKit
import AVFoundation
import Combine
import UIKit

// Capture, tracker, map edits and commands share one writer. Metal consumes an
// immutable copy outside this queue and never waits for registration or I/O.
final class Engine: NSObject, ObservableObject, ARSessionDelegate {
    let model = Dashboard()
    let worker = DispatchQueue(label:"DarkMesh.capture",qos:.userInitiated)
    let io = DispatchQueue(label:"DarkMesh.projects",qos:.utility)
    private let lock = NSLock(), startTime = CACurrentMediaTime()
    private var latest: SceneState?
    private var subscription: AnyCancellable?
    private var direct: DirectCapture?
    var usingDirect: Bool { direct != nil }
    private var attemptedFallback = false
    private var lastUsable: Double = 0
    private var active = false, running = false, startStamp: Double = 0
    private var lastHUD: Double = 0, lastExpiry: Double = 0, lastFusion: Double = 0
    private var noticeEnd: Double = 0, logTime: Double = 0, sensorCount = 0
    private var orientation = UIInterfaceOrientation.portrait
    private var fatalRender = ""
    private var hit: SIMD3<Float>?, lastGrid: DepthGrid?
    private var lastRouteTime: Double = 0, breakPath = false
    private var manual = false, hold = false, scanTime: Double = 0
    private var guide = ReturnGuide()
    private var lastOverlap: Double = 0
    private var routeAnchors: [ARAnchor] = []
    private var correction = RouteCorrection()
    private var lastCorrection: Double = 0
    let tracker = Tracker()
    var passive = Fusion(), scans = Fusion()
    private var nearDepth: CVPixelBuffer?
    var fusion: Fusion { manual ? scans : passive }
    var session = ARSession()
    var scene = SceneState(), stats = Stats()
    var o: Options { scene.options }
    var readOnly = false, initialMap: ARWorldMap?
    var generation = 0

    override init() {
        super.init()
        if let stored = UserDefaults.standard.data(forKey:"options"),
           var options = try? JSONDecoder().decode(Options.self,from:stored) {
            if options.mode != .night { options.style = .wire }
            if !UserDefaults.standard.bool(forKey:"overlapMigrated") { options.hud.insert(.overlap) }
            options.mode = .night
            options.paused = false
            model.options = options
            scene.options = options
        }
        // Optional field-test launch selects the actual front camera. Do not
        // overwrite the user's saved source just by launching from Xcode.
        if CommandLine.arguments.contains("--front-depth") {
            model.options.source = .trueDepth
            model.options.style = .points
            scene.options = model.options
        }
        if o.front { scans = Fusion(closeUp:true); passive = Fusion(closeUp:true) }
        UserDefaults.standard.set(true,forKey:"overlapMigrated")
        model.command = { [weak self] action in
            self?.worker.async { self?.handle(action) }
        }
        subscription = model.$options.removeDuplicates().dropFirst().sink { [weak self] value in
            UserDefaults.standard.set(try? JSONEncoder().encode(value),forKey:"options")
            self?.worker.async { self?.apply(value) }
        }
    }

    func seconds(_ now: Double) -> Float { Float(now-startTime) }
    func snapshot() -> SceneState? { lock.lock(); defer { lock.unlock() }; return latest }
    func renderFailure(_ message: String) {
        worker.async { self.fatalRender = message; self.publish(force:true) }
    }
    func publish(force: Bool = false) {
        var snapshot = scene
        if stats.singleFrame {
            snapshot.path = []
            snapshot.marks = []
            snapshot.reliable = false
        }
        lock.lock(); latest = snapshot; lock.unlock()
        let now = CACurrentMediaTime()
        if force || now-lastHUD >= 0.1 {
            lastHUD = now
            if now > noticeEnd { stats.notice = "" }
            if !fatalRender.isEmpty { stats.warning = fatalRender }
            stats.firstPerson = scene.firstPerson
            stats.path = scene.path
            stats.scanning = hold
            let value = stats
            DispatchQueue.main.async { [model] in model.stats = value }
        }
    }
    func notice(_ message: String) {
        noticeEnd = CACurrentMediaTime()+3.2
        stats.notice = message
        publish(force:true)
    }

    func report(_ fps: Int,_ orientation: UIInterfaceOrientation) {
        worker.async { [self] in
            stats.fps = fps
            self.orientation = orientation
            let now = CACurrentMediaTime()
            if running && now-max(lastUsable,startStamp) > 2.5 && !usingDirect && !attemptedFallback {
                attemptedFallback = true
                session.pause()
                invalidate("正在切换深度源")
                startStamp = now
                startDirect()
            } else if running && now-max(scene.timestamp,startStamp) > 2.5 {
                invalidate("深度中断")
                stats.warning = usingDirect ? "未收到直连深度 · 重试" : "未收到深度 · 重试或在设置中直连 LiDAR"
            }
            if now-logTime > 4 {
                print("DarkMesh mode=\(o.mode.rawValue) style=\(o.style.rawValue) sensor=\(stats.sensor) frames=\(sensorCount) renderedFPS=\(fps) tracking=\(stats.tracking) vertices=\(scene.memory.samples.count) live=\(scene.live.samples.count) valid=\(stats.count) faces=\(scene.memory.indices.count/3) pathSamples=\(scene.path.count) thermal=\(ProcessInfo.processInfo.thermalState.rawValue)")
                logTime = now; sensorCount = 0
            }
            publish()
        }
    }

    func activate(_ enabled: Bool) {
        worker.async { [self] in
            active = enabled
            if enabled { start() } else { stop() }
        }
    }

    func invalidate(_ label: String) {
        stats.tracking = label; stats.reliable = false; stats.quality = 0
        stats.guideBearing = nil
        stats.overlap = nil
        if guide.status != .idle { stats.guideText = "返程暂停 · 等待定位" }
        stats.distance = nil; scene.reliable = false; scene.image = nil
        scene.live = Geometry(); scene.sequence += 1
        lastGrid = nil; nearDepth = nil; hit = nil; breakPath = true
        finishScan()
    }

    func stop() {
        running = false
        session.pause()
        direct?.session.stopRunning()
        direct = nil
        tracker.stop()
        invalidate("已暂停")
        publish(force:true)
    }

    func start() {
        guard active, !running else { return }
        stats.warning = ""
        stats.sensor = o.source.rawValue
        let auth = AVCaptureDevice.authorizationStatus(for:.video)
        if auth == .notDetermined {
            AVCaptureDevice.requestAccess(for:.video) { [weak self] _ in
                self?.worker.async { self?.start() }
            }
            return
        }
        guard auth == .authorized else {
            stats.warning = "需要相机授权 · 前往设置"
            invalidate("相机不可用"); publish(force:true); return
        }
        guard ARWorldTrackingConfiguration.supportsFrameSemantics(.sceneDepth) || o.directDepth else {
            stats.warning = "此设备不支持 ARKit 场景深度"
            invalidate("LiDAR 不可用"); publish(force:true); return
        }
        startStamp = CACurrentMediaTime()
        running = true
        tracker.start()
        attemptedFallback = false
        if o.directDepth {
            startDirect()
        } else {
            session.delegate = self
            session.delegateQueue = worker
            let config = ARWorldTrackingConfiguration()
            config.frameSemantics = .sceneDepth
            config.environmentTexturing = .none
            config.initialWorldMap = initialMap
            session.run(config, options: initialMap == nil ? [] : [.resetTracking,.removeExistingAnchors])
            initialMap = nil
        }
        publish(force:true)
    }
    private func startDirect() {
        stats.sensor = o.front ? "TrueDepth · 前置" : o.directDepth ? "LiDAR · IMU" : "LiDAR · 自动直连"
        let capture = DirectCapture(front:o.front)
        capture.rejected = { [weak self,weak capture] reason in
            guard let self, self.running, self.direct === capture else { return }
            if self.stats.warning != reason { print("DarkMesh: \(reason)") }
            self.invalidate("深度未标定")
            self.stats.warning = reason
            self.publish()
        }
        direct = capture
        capture.receive = { [weak self,weak capture] depth,lens,time,image in
            guard let self, self.running, self.direct === capture else { return }
            self.receive(depth,nil,lens,time,image,nil)
        }
        do { try capture.start(on:worker) }
        catch {
            stop()
            stats.warning = error.localizedDescription
            print("DarkMesh capture unavailable: \(stats.warning)")
        }
    }

    func session(_ session: ARSession, didFailWithError error: Error) {
        guard self.session === session, !usingDirect, active else { return }
        if !attemptedFallback && AVCaptureDevice.authorizationStatus(for:.video) == .authorized {
            attemptedFallback = true
            invalidate("ARKit 不可用")
            startStamp = CACurrentMediaTime()
            startDirect()
        } else {
            stop()
            stats.warning = error.localizedDescription
        }
        publish(force:true)
    }
    func sessionWasInterrupted(_ session: ARSession) {
        guard self.session === session, !usingDirect, active else { return }
        invalidate("会话中断")
        publish(force:true)
    }
    func sessionInterruptionEnded(_ session: ARSession) {
        guard self.session === session, !usingDirect, active else { return }
        running = false; start()
    }
    func sessionShouldAttemptRelocalization(_ session: ARSession) -> Bool { true }
    func session(_ session: ARSession, didUpdate frame: ARFrame) {
        guard running, !usingDirect, session === self.session, let depth = frame.sceneDepth else { return }
        let camera = frame.camera
        var pose: simd_float4x4?
        if case .normal = camera.trackingState { pose = camera.transform }
        receive(depth.depthMap,depth.confidenceMap,Lens(camera.intrinsics,camera.imageResolution),
                frame.timestamp,frame.capturedImage,pose)
        if let pose, scene.reliable, o.record, let alignment = tracker.worldFromAR,
           !scene.path.isEmpty, frame.timestamp-lastCorrection > 1 {
            lastCorrection = frame.timestamp
            let index = scene.path.count-1
            if index > (correction.controls.last?.index ?? -16)+12 {
                if routeAnchors.count == 96 {
                    session.remove(anchor:routeAnchors.removeFirst())
                    correction.controls.removeFirst()
                }
                let anchor = ARAnchor(name:"DarkMesh.route",transform:pose)
                session.add(anchor:anchor)
                routeAnchors.append(anchor)
                correction.controls.append(.init(index:index,original:(alignment*pose)[3].xyz))
            }
            var estimates = [UUID:SIMD3<Float>]()
            for anchor in frame.anchors where anchor.name == "DarkMesh.route" {
                estimates[anchor.identifier] = (alignment * anchor.transform)[3].xyz
            }
            let locations = routeAnchors.map { estimates[$0.identifier] }
            if correction.apply(locations,to:&scene.path) { recalculateDistance() }
        }
    }

    private func receive(_ depth: CVPixelBuffer,_ confidence: CVPixelBuffer?,_ lens: Lens,
                         _ timestamp: Double,_ image: CVPixelBuffer?,_ arPose: simd_float4x4?) {
        let now = CACurrentMediaTime()
        let hot = ProcessInfo.processInfo.thermalState.rawValue >= 2
        if now-scene.timestamp < (hot || o.quality == .eco ? 0.030 : 0.010) { return }
        guard CVPixelBufferGetPixelFormatType(depth) == kCVPixelFormatType_DepthFloat32 else { return }
        let width = CVPixelBufferGetWidth(depth)
        let lowPower = hot || o.quality == .eco
        let target: Float = o.front ? (lowPower ? 160 : 320) :
            (lowPower ? 92 : o.quality == .high || o.mode == .scanner ? 256 : 150)
        let factor = o.style == .points ? 1 : o.complexity
        let step = max(1,Int((Float(width)/(target*sqrt(factor))).rounded()))
        let (grid,center) = lens.grid(depth,confidence:confidence,step:step,limit:max(o.visibleLimit,o.captureLimit))
        let validCount = grid.points.reduce(0) { $0 + ($1.z.isFinite ? 1 : 0) }
        if validCount > 0 { lastUsable = now }
        let result = tracker.update(grid:grid,arPose:arPose,timestamp:timestamp,front:o.front)
        scene.lens = lens
        scene.timestamp = now
        scene.pose = result.pose
        scene.reliable = result.reliable && !readOnly
        scene.image = o.camera > 0 && o.mode == .night ? image : nil
        if !o.directDepth && usingDirect {
            stats.warning = "已直连 LiDAR · 点此恢复 ARKit"
        } else if o.directDepth && result.label == "等待重定位" {
            stats.warning = ""
            if now > noticeEnd { notice("直连被中断 · 保存后请重建坐标系") }
        } else { stats.warning = "" }
        stats.reliable = scene.reliable
        stats.tracking = readOnly ? "历史地图 · 只读" : result.label
        stats.quality = readOnly ? 0 : result.quality
        stats.distance = center.map { simd_length($0) }
        hit = center.map { (scene.pose * SIMD4($0,1)).xyz }
        lastGrid = grid
        nearDepth = o.front && o.mode == .night ? depth : nil
        sensorCount += 1
        let forward = -scene.pose[2].xyz
        stats.position = scene.pose[3].xyz
        stats.heading = (atan2(forward.x,-forward.z)*180 / .pi + 360).truncatingRemainder(dividingBy:360)
        stats.pitch = asin(max(-1,min(1,forward.y)))*180 / .pi
        let angle = atan2(scene.pose[0].y,scene.pose[1].y)*180 / Float.pi
        let bias: Float = orientation == .portrait ? 90 : orientation == .landscapeLeft ? 180 : 0
        stats.roll = (angle + bias + 540).truncatingRemainder(dividingBy:360)-180
        if !o.front { updatePath(now); updateGuide() }
        if scene.reliable && o.mode == .scanner && o.hud.contains(.overlap) {
            if now-lastOverlap > 0.4 {
                stats.overlap = fusion.overlap(grid,pose:scene.pose,range:o.captureLimit)
                lastOverlap = now
            }
        } else { stats.overlap = nil }
        let time = seconds(now)
        if o.mode == .night {
            scene.live.samples = grid.points.map { Sample(position:(scene.pose*SIMD4($0,1)).xyz,time:time) }
            scene.live.indices = grid.triangles
            scene.sequence += 1
            if scene.reliable && o.memory && now-lastFusion > (hot ? 1.0 : 0.35) {
                lastFusion = now
                passive.integrate(grid,pose:scene.pose,time:time,range:o.captureLimit)
                refresh()
            }
            stats.count = validCount
        } else if hold && scene.reliable && now-scanTime > max(hot ? 0.35 : 0.1,0.24/Double(o.speed)) {
            capture(grid,now)
        }
        if o.retention > 0 && now-lastExpiry > 2 && !readOnly && !stats.singleFrame {
            lastExpiry = now
            let before = fusion.count
            for f in [scans,passive] { f.expire(before:time-o.retention) }
            if before != fusion.count { refresh() }
        }
        publish()
    }

    func refresh() {
        scene.memory = fusion.geometry()
        scene.revision += 1
        stats.count = fusion.count
    }
    func fit() {
        scene.firstPerson = false
        stats.extent = scene.orbit.fit(scene.memory,path:stats.singleFrame ? [] : scene.path)
        if stats.singleFrame {
            scene.orbit.yaw = 0; scene.orbit.pitch = 0
        }
        if !scene.memory.samples.isEmpty {
            stats.extent += " · " + String(scene.memory.indices.count/3) + " 面"
        }
    }

    private func updatePath(_ now: Double) {
        if let start = scene.path.first { stats.fromStart = simd_distance(start,stats.position) }
        guard scene.reliable, o.record else { breakPath = true; return }
        guard now-lastRouteTime >= 0.08, scene.path.count < 100_000 else { return }
        if let last = scene.path.last {
            let d = simd_distance(stats.position,last)
            guard d > 0.075 else { return }
            if breakPath || d > 0.65 || now-lastRouteTime > 2 && d > 0.35 {
                scene.path.append(.init(repeating:.nan))
            } else { stats.travel += d }
        }
        lastRouteTime = now
        scene.path.append(stats.position)
        breakPath = false
    }

    private func capture(_ grid: DepthGrid,_ now: Double) {
        scene.scanView = scene.pose.inverse
        scans.integrate(grid, pose: scene.pose, time: seconds(now), range: o.captureLimit,
                        policy: o.updateMovedObjects ? .rescan : .accumulate)
        scanTime = now
        lastOverlap = 0
        refresh()
    }
    private func finishScan() {
        if hold { scans.endScan() }
        hold = false
    }
    private func updateGuide() {
        guide.update(position:stats.position,heading:stats.heading,reliable:scene.reliable && abs(stats.pitch)<75)
        stats.guideBearing = nil
        switch guide.status {
        case .idle: stats.guideText = ""
        case .guiding:
            stats.guideText = String(format:"循迹返程 · 约 %.1f m",guide.remaining)
            stats.guideBearing = guide.bearing
        case .uncertain: stats.guideText = "返程暂停 · 请确认定位与轨迹"
        case .reached: stats.guideText = "已接近记录起点"
        case .gap: stats.guideText = "轨迹不足或中断 · 停止指引"
        }
    }

    private func resetPath() {
        guide = ReturnGuide()
        updateGuide()
        for anchor in routeAnchors { session.remove(anchor:anchor) }
        routeAnchors.removeAll()
        correction = RouteCorrection()
        scene.path = []
        stats.travel = 0; stats.fromStart = 0
    }

    func resetWorld() {
        generation += 1
        stop()
        resetPath()
        session.delegate = nil
        session = ARSession()
        direct = nil
        readOnly = false
        initialMap = nil
        tracker.reset()
        stats.singleFrame = false
        scans = Fusion(closeUp:o.front); passive = Fusion(closeUp:o.front)
        scene.marks = []; stats.ruler = ""
        scene.path = []
        stats.travel = 0; stats.fromStart = 0
        scene.firstPerson = false
        scene.pose = matrix_identity_float4x4
        refresh()
    }

    private func apply(_ value: Options) {
        let old = o
        scene.options = value
        if value.paused || value.mode != .scanner { finishScan() }
        if value.mode != .map { manual = value.mode == .scanner || readOnly }
        if old.source != value.source {
            resetWorld(); start()
        }
        if old.mode != value.mode {
            stats.singleFrame = false
            refresh()
            if value.mode == .map { fit() }
            if value.mode != .night { scene.live = Geometry(); scene.image = nil }
        }
        publish(force:true)
    }

    // A one-shot model uses its own optical frame. It never writes an
    // untracked pose into the multi-view map or includes a world-space route.
    private func closeUp() {
        guard o.front, o.mode == .night, let buffer = nearDepth,
              CACurrentMediaTime()-scene.timestamp < 0.35 else {
            notice("等待新鲜的前置深度帧"); return
        }
        let (grid,_) = scene.lens.grid(buffer,confidence:nil,step:1,limit:o.nearLimit)
        let still = Fusion(closeUp:true)
        let angle: Float = orientation == .portrait ? -.pi/2 : orientation == .landscapeLeft ? .pi : 0
        let transform = simd_float4x4(simd_quatf(angle:angle,axis:[0,0,1]))
        still.integrate(grid,pose:transform,time:seconds(CACurrentMediaTime()),range:o.nearLimit,policy:.accumulate)
        guard still.count >= 20 else { notice("有效深度不足 · 调整物体与屏幕的距离"); return }
        print("DarkMesh TrueDepth single frame: vertices=\(still.count) faces=\(still.geometry().indices.count/3)")
        stats.singleFrame = true
        scene.memory = still.geometry()
        scene.revision += 1
        stats.count = still.count
        scene.live = Geometry()
        nearDepth = nil
        scene.options.mode = .map
        scene.options.style = .points
        fit()
        let settings = scene.options
        DispatchQueue.main.async { [model] in
            model.options = settings
            UIImpactFeedbackGenerator(style:.medium).impactOccurred()
        }
        notice("单帧模型 · 可旋转查看，点文件夹保存")
    }

    private func handle(_ action: Action) {
        switch action {
        case .closeUp: closeUp()
        case .measure:
            guard scene.reliable, CACurrentMediaTime()-scene.timestamp < 0.22, let hit,
                  o.mode != .map, let distance = stats.distance, distance <= o.visibleLimit else {
                notice("需要稳定定位和准星处的实时深度"); return
            }
            if scene.marks.count == 2 { scene.marks.removeAll() }
            scene.marks.append(hit)
            if let first = scene.marks.first, scene.marks.count == 2 {
                stats.ruler = o.front
                    ? String(format:"两点 %.1f cm · 高差 %.1f cm",simd_distance(first,hit)*100,abs(first.y-hit.y)*100)
                    : String(format:"两点 %.2f m · 高差 %.2f m",simd_distance(first,hit),abs(first.y-hit.y))
            } else { stats.ruler = "已标记 A · 瞄准后点此标记 B" }
            DispatchQueue.main.async { UIImpactFeedbackGenerator(style:.light).impactOccurred() }
        case .clearMeasure: scene.marks = []; stats.ruler = ""
        case .guide:
            if guide.status == .idle {
                guard scene.reliable && scene.path.count >= 2 else { notice("需要可靠定位和连续轨迹"); return }
                guide.begin(scene.path)
            } else { guide = ReturnGuide() }
            updateGuide()
        case .scanStart:
            if !o.history { notice("历史显示已关闭 · 可在图层中开启") }
            guard !o.paused, o.mode == .scanner, !hold else { return }
            guard scene.reliable, CACurrentMediaTime()-scene.timestamp < 0.3, let grid = lastGrid else {
                notice("定位不稳，未写入 · 请缓慢对准有立体细节的区域"); return
            }
            guard grid.points.contains(where: { $0.z < 0 && -$0.z <= o.captureLimit }) else {
                notice("范围内没有有效深度"); return
            }
            scans.beginScan(); hold = true
            capture(grid,CACurrentMediaTime())
            DispatchQueue.main.async { UIImpactFeedbackGenerator(style:.light).impactOccurred() }
        case .scanEnd: finishScan()
        case .undo:
            finishScan()
            guard scans.canUndo else { notice("没有可撤销的扫描"); return }
            scans.undo(); refresh()
        case .clear:
            if stats.singleFrame { notice("返回夜视即可退出单帧预览"); return }
            finishScan(); fusion.clear(); refresh()
        case .erase:
            guard scene.reliable, CACurrentMediaTime()-scene.timestamp < 0.3, let hit else { notice("准星处无可靠测量"); return }
            fusion.erase(center:hit,radius:0.5); refresh()
        case .resetPath: resetPath()
        case .resetAll: resetWorld(); start()
        case .retry:
            // A source handover must preserve the motion reference for a
            // simultaneous geometric alignment when visual tracking returns.
            if usingDirect && !o.directDepth {
                running = false
                direct?.session.stopRunning()
                direct = nil
                invalidate("恢复 ARKit")
                start()
            } else { stop(); start() }
        case let .rotate(d):
            scene.firstPerson = false
            scene.orbit.yaw -= Float(d.width)*0.007
            scene.orbit.pitch = max(-1.57,min(1.57,scene.orbit.pitch-Float(d.height)*0.007))
        case let .pan(d):
            scene.firstPerson = false
            scene.orbit.center += scene.orbit.rotation.act([-Float(d.width),Float(d.height),0]) * (scene.orbit.distance*0.0018)
        case let .zoom(f):
            scene.firstPerson = false
            scene.orbit.distance = min(500,max(0.12,scene.orbit.distance/Float(f)))
        case .top: scene.firstPerson = false; scene.orbit.pitch = -.pi/2; scene.orbit.yaw = 0
        case .fit: fit()
        case .firstPerson:
            if stats.singleFrame || !scene.reliable { notice("需要可靠定位才能使用第一人称"); return }
            scene.firstPerson.toggle()
        default: project(action)
        }
        publish(force:true)
    }
}

extension Engine {
    func restoreProject(_ geometry: Geometry, path: [SIMD3<Float>]) {
        manual = true
        scans.restore(geometry)
        scene.path = path
        recalculateDistance()
        refresh()
        fit()
    }
    func recalculateDistance() {
        let path = scene.path
        stats.travel = zip(path,path.dropFirst()).reduce(0) {
            let d = simd_distance($1.0,$1.1)
            return $0 + (d.isFinite ? d : 0)
        }
    }
}
