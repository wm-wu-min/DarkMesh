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
    private var active = false, running = false, startStamp: Double = 0
    private var lastHUD: Double = 0, lastExpiry: Double = 0, lastFusion: Double = 0
    private var noticeEnd: Double = 0, logTime: Double = 0, sensorCount = 0
    private var orientation = UIInterfaceOrientation.portrait
    private var fatalRender = ""
    private var hit: SIMD3<Float>?, lastGrid: DepthGrid?
    private var lastRouteTime: Double = 0, breakPath = false
    private var manual = false, hold = false, scanTime: Double = 0
    let tracker = Tracker()
    let passive = Fusion(), scans = Fusion()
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
            options.mode = .night
            options.paused = false
            model.options = options
            scene.options = options
        }
        model.command = { [weak self] action in
            self?.worker.async { self?.handle(action) }
        }
        subscription = model.$options.removeDuplicates().sink { [weak self] value in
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
        lock.lock(); latest = scene; lock.unlock()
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
            if running && now-max(scene.timestamp,startStamp) > 2 {
                invalidate("深度中断")
                stats.warning = o.directDepth ? "未收到直连深度 · 重试" : "未收到深度 · 重试或在设置中直连 LiDAR"
            }
            if now-logTime > 4 {
                print("DarkMesh sensor=\(stats.sensor) frames=\(sensorCount) renderedFPS=\(fps) tracking=\(stats.tracking) vertices=\(fusion.count) thermal=\(ProcessInfo.processInfo.thermalState.rawValue)")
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
        stats.distance = nil; scene.reliable = false; scene.image = nil
        scene.live = Geometry(); scene.sequence += 1
        lastGrid = nil; hit = nil; breakPath = true
        finishScan()
    }

    func stop() {
        running = false
        session.pause()
        direct?.session.stopRunning()
        tracker.stop()
        invalidate("已暂停")
        publish(force:true)
    }

    func start() {
        guard active, !running else { return }
        stats.warning = ""
        stats.sensor = o.directDepth ? "LiDAR · IMU" : "LiDAR · ARKit"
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
        if o.directDepth {
            let capture = DirectCapture()
            direct = capture
            capture.receive = { [weak self,weak capture] depth,lens,time,image in
                guard let self, self.running, self.direct === capture else { return }
                self.receive(depth,nil,lens,time,image,nil)
            }
            do { try capture.start(on:worker) }
            catch { stop(); stats.warning = error.localizedDescription }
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
    func session(_ session: ARSession, didFailWithError error: Error) {
        guard self.session === session else { return }
        stop()
        stats.warning = error.localizedDescription
        publish(force:true)
    }
    func sessionWasInterrupted(_ session: ARSession) {
        guard self.session === session else { return }
        invalidate("会话中断")
        publish(force:true)
    }
    func sessionInterruptionEnded(_ session: ARSession) {
        guard self.session === session else { return }
        running = false; start()
    }
    func sessionShouldAttemptRelocalization(_ session: ARSession) -> Bool { true }
    func session(_ session: ARSession, didUpdate frame: ARFrame) {
        guard running, !o.directDepth, session === self.session, let depth = frame.sceneDepth else { return }
        let camera = frame.camera
        var pose: simd_float4x4?
        if case .normal = camera.trackingState { pose = camera.transform }
        receive(depth.depthMap,depth.confidenceMap,Lens(camera.intrinsics,camera.imageResolution),
                frame.timestamp,frame.capturedImage,pose)
    }

    private func receive(_ depth: CVPixelBuffer,_ confidence: CVPixelBuffer?,_ lens: Lens,
                         _ timestamp: Double,_ image: CVPixelBuffer?,_ arPose: simd_float4x4?) {
        let now = CACurrentMediaTime()
        let hot = ProcessInfo.processInfo.thermalState.rawValue >= 2
        if now-scene.timestamp < (hot || o.quality == .eco ? 0.030 : 0.010) { return }
        guard CVPixelBufferGetPixelFormatType(depth) == kCVPixelFormatType_DepthFloat32 else { return }
        let width = CVPixelBufferGetWidth(depth)
        let target: Float = hot || o.quality == .eco ? 92 : o.quality == .high || o.mode == .scanner ? 256 : 150
        let factor = o.style == .points ? 1 : o.complexity
        let step = max(1,Int((Float(width)/(target*sqrt(factor))).rounded()))
        let (grid,center) = lens.grid(depth,confidence:confidence,step:step,limit:max(o.displayRange,o.scanRange))
        let result = tracker.update(grid:grid,arPose:arPose,timestamp:timestamp)
        scene.lens = lens
        scene.timestamp = now
        scene.pose = result.pose
        scene.reliable = result.reliable && !readOnly
        scene.image = o.camera > 0 && o.mode == .night ? image : nil
        stats.warning = ""
        stats.reliable = scene.reliable
        stats.tracking = readOnly ? "历史地图 · 只读" : result.label
        stats.quality = readOnly ? 0 : result.quality
        stats.distance = center.map { simd_length($0) }
        hit = center.map { (scene.pose * SIMD4($0,1)).xyz }
        lastGrid = grid
        sensorCount += 1
        let forward = -scene.pose[2].xyz
        stats.position = scene.pose[3].xyz
        stats.heading = (atan2(forward.x,-forward.z)*180 / .pi + 360).truncatingRemainder(dividingBy:360)
        stats.pitch = asin(max(-1,min(1,forward.y)))*180 / .pi
        let angle = atan2(scene.pose[0].y,scene.pose[1].y)*180 / Float.pi
        let bias: Float = orientation == .portrait ? 90 : orientation == .landscapeLeft ? 180 : 0
        stats.roll = (angle + bias + 540).truncatingRemainder(dividingBy:360)-180
        updatePath(now)
        let time = seconds(now)
        if o.mode == .night {
            scene.live.samples = grid.points.map { Sample(position:(scene.pose*SIMD4($0,1)).xyz,time:time) }
            scene.live.indices = grid.triangles
            scene.sequence += 1
            if scene.reliable && o.memory && now-lastFusion > (hot ? 1.0 : 0.35) {
                lastFusion = now
                passive.integrate(grid,pose:scene.pose,time:time,range:o.scanRange)
                refresh()
            }
            stats.count = grid.points.reduce(0) { $0 + ($1.z.isFinite ? 1 : 0) }
        } else if hold && scene.reliable && now-scanTime > max(hot ? 0.35 : 0.1,0.24/Double(o.speed)) {
            capture(grid,now)
        }
        if o.retention > 0 && now-lastExpiry > 2 && !readOnly {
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
        stats.extent = scene.orbit.fit(scene.memory,path:scene.path)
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
        scans.integrate(grid,pose:scene.pose,time:seconds(now),range:o.scanRange)
        scanTime = now
        refresh()
    }
    private func finishScan() {
        if hold { scans.endScan() }
        hold = false
    }
    func resetWorld() {
        generation += 1
        stop()
        session.delegate = nil
        session = ARSession()
        direct = nil
        readOnly = false
        initialMap = nil
        tracker.reset()
        scans.clear(); passive.clear()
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
        if value.mode != .map { manual = value.mode == .scanner }
        if old.directDepth != value.directDepth {
            resetWorld(); start()
        }
        if old.mode != value.mode {
            refresh()
            if value.mode == .map { fit() }
            if value.mode != .night { scene.live = Geometry(); scene.image = nil }
        }
        publish(force:true)
    }

    private func handle(_ action: Action) {
        switch action {
        case .scanStart:
            guard !o.paused, o.mode == .scanner, !hold else { return }
            guard scene.reliable, CACurrentMediaTime()-scene.timestamp < 0.3, let grid = lastGrid else {
                notice("定位不稳，未写入 · 请缓慢对准有立体细节的区域"); return
            }
            guard grid.points.contains(where: { $0.z < 0 && -$0.z <= o.scanRange }) else {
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
        case .clear: finishScan(); fusion.clear(); refresh()
        case .erase:
            guard scene.reliable, let hit else { notice("准星处无可靠测量"); return }
            fusion.erase(center:hit,radius:0.5); refresh()
        case .resetPath: scene.path = []; stats.travel = 0; stats.fromStart = 0
        case .resetAll: resetWorld(); start()
        case .retry: stop(); start()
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
            if !scene.reliable { notice("需要可靠定位才能使用第一人称"); return }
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
        stats.travel = zip(path,path.dropFirst()).reduce(0) {
            let d = simd_distance($1.0,$1.1)
            return $0 + (d.isFinite ? d : 0)
        }
        refresh()
        fit()
    }
}
