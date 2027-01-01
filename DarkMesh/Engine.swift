import ARKit
import AVFoundation
import Combine
import UIKit
import os

// Display depth is published first. Map edits and tracking have one
// writer with at most one camera frame in flight.
final class Engine: NSObject, ObservableObject, ARSessionDelegate {
    let model = Dashboard()
    let night = NightFeed()
    private let mappingSlot = DispatchSemaphore(value:1)
    let watch = WatchRelay()
    let worker = DispatchQueue(label:"DarkMesh.capture",qos:.userInitiated)
    let io = DispatchQueue(label:"DarkMesh.projects",qos:.utility)
    private let lock = NSLock(), startTime = CACurrentMediaTime()
    private var latest: SceneState?
    private var subscription: AnyCancellable?
    private let exposure = ExposureControl()
    private var arCamera: AVCaptureDevice?
    private let outdoor = OutdoorAid()
    private var gpsOffset = SIMD3<Float>.zero
    private var visualState = "视觉初始化"
    private var dimGate = DimGate()
    private var insufficientFeatures = false
    private var trackingSamples = 0, trackingValid = 0, dimFrames = 0
    private var fitFrames = 0, corrections = 0, held = 0
    private var depthFrames = 0, reverseFrames = 0, previewFrames = 0
    private var peakDifference:Float = 0
    private var mapCheck = MapRelock()
    private var verifyingVisualSeed = false
    private var places = NightPlaces()
    private weak var placesLayer:Fusion?
    private var checkingPlace:Double?
    private var returnsConfirmed = 0
    private var mapJob: UUID?
    private var lastMatch = -Double.infinity
    private var memory = MemoryPressure()
    private var lastSpaceRead = -Double.infinity
    private var depthCount = 0, depthStart:Double = 0
    private var lastStablePose:Double = 0
    // A session-local reference independent of route recording. Never
    // interpret an anchor restored from another session as this reference.
    private var recoveryAnchor:(id:UUID, local:simd_float4x4)?
    private var currentAR:simd_float4x4?
    private var visualEpoch = 0
    private var pairedRelocks = 0
    private var warningSubscription: AnyCancellable?
    private var budget: Int { o.dynamicCapacity ? Fusion.pointLimit : o.pointBudget }
    private var direct: DirectCapture?
    var usingDirect: Bool { direct != nil }
    private var attemptedFallback = false
    private var lastUsable: Double = 0
    private var active = false, running = false, startStamp: Double = 0
    private var stabilizer = StableDepth()
    private let simplifier = DispatchQueue(label:"DarkMesh.displayMesh", qos:.utility)
    private var displayMesh: Geometry?
    private var displayRevision = 0, displayEpoch = 0
    private var simplifying = false
    private var lastHUD: Double = 0, lastExpiry: Double = 0, lastFusion: Double = 0
    private var noticeEnd: Double = 0, logTime: Double = 0, sensorCount = 0
    private var orientation = UIInterfaceOrientation.portrait
    private var fatalRender = ""
    private var hit: SIMD3<Float>?, lastGrid: DepthGrid?
    private var lastRouteTime: Double = 0, breakPath = false
    var manual = false
    private var hold = false, scanTime: Double = 0
    var spaceFromLocal = matrix_identity_float4x4
    private var localPose = matrix_identity_float4x4
    private var localReliable = false
    private var trackingEpoch = 0
    private var motionReference: MotionReference?
    private var stillReference: MotionReference?
    private let registration = DispatchQueue(label:"DarkMesh.registration", qos:.userInitiated)
    private var registrationCheck = RegistrationCheck()
    private var registrationJob: UUID?
    private var lastAttempt = -Double.infinity
    private var attempts = 0
    private var proposal: FrozenView?
    private var detail: FrozenView?
    private var spaceActive: Bool { stats.space }
    private struct FrozenView {
        let id = UUID()
        let grid: DepthGrid
        let pose: simd_float4x4?
        let epoch: Int
        let range: Float
    }
    private var guide = ReturnGuide()
    private var lastOverlap: Double = 0
    private var routeAnchors: [ARAnchor] = []
    private var routeOrigins: [UUID:simd_float4x4] = [:]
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
        warningSubscription = NotificationCenter.default.publisher(for:UIApplication.didReceiveMemoryWarningNotification)
            .sink { [weak self] _ in
                self?.worker.async { [weak self] in
                    guard let self else { return }
                    self.places = NightPlaces(); self.cancelRelock()
                    self.trimForCapture(self.fusion,incoming:0,warning:true)
                }
            }
        if let stored = UserDefaults.standard.data(forKey:"options"),
           var options = try? JSONDecoder().decode(Options.self,from:stored) {
            if options.mode != .night { options.style = options.tuning.nightStyle }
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
        watch.snap = { [weak self] in
            self?.worker.async { [weak self] in self?.watchShutter() }
        }
        subscription = model.$options.removeDuplicates().dropFirst().sink { [weak self] value in
            UserDefaults.standard.set(try? JSONEncoder().encode(value),forKey:"options")
            self?.worker.async { self?.apply(value) }
        }
    }

    func seconds(_ now: Double) -> Float { Float(now-startTime) }
    func snapshot() -> SceneState? {
        lock.lock(); let snapshot = latest; lock.unlock()
        guard var s = snapshot, s.options.mode == .night, let frame = night.latest() else { return snapshot }
        let world = frame.worldView(previous:s.visualCamera,camera:s.pose,stamp:s.timestamp,reliable:s.reliable)
        s.localNight = world == nil || s.memory.samples.isEmpty
        if let world { s.pose = world }
        else {
            s.reliable = false
            s.inertialPreview = false
            s.inertialCapture = false
        }
        if s.localNight {
            // Render only. Do not mutate the saved choice or publish a
            // guessed transform to the path or map.
            s.options.tuning.source = .live
            if s.options.tuning.liveOpacity <= 0 { s.options.tuning.liveOpacity = 0.9 }
            if s.options.tuning.liveGain <= 0 { s.options.tuning.liveGain = 0.88 }
        }
        s.livePose = frame.pose ?? matrix_identity_float4x4
        s.live = frame.geometry; s.sequence = frame.sequence
        s.lens = frame.lens; s.image = frame.image; s.timestamp = frame.measurement.stamp
        return s
    }
    func renderFailure(_ message: String) {
        worker.async { self.fatalRender = message; self.publish(force:true) }
    }
    func publish(force: Bool = false) {
        let enabled = running && o.mode == .night && !stats.singleFrame && proposal == nil
        let owner:AnyObject = direct.map { $0 as AnyObject } ?? session
        night.configure(source:enabled ? owner : nil,options:o)
        if enabled {
            let hz = night.inputRate()
            if hz > 0 { stats.depthHz = hz }
            if let frame = night.latest(), CACurrentMediaTime()-frame.measurement.stamp < 0.25 {
                stats.distance = frame.measurement.hit.map { simd_length($0) }
                if !scene.reliable { stats.count = frame.measurement.valid }
            }
        }
        stats.needsAlignment = readOnly
        stats.spacePoints = scans.count
        stats.canPromoteMap = !spaceActive && fusion.count > 0 && (manual || scans.count == 0)
        var snapshot = scene
        if let displayMesh { snapshot.memory = displayMesh }
        snapshot.revision = displayRevision
        stats.memoryPoints = scene.memory.samples.count
        stats.memorySpacing = stats.singleFrame ? 0.003 : fusion.voxel
        stats.capacityReached = !stats.singleFrame && fusion.capacityReached && (fusion.count >= budget || scene.memory.indices.count >= budget*9)
        stats.modelFaces = scene.memory.indices.count/3
        stats.renderedFaces = snapshot.memory.indices.count/3
        stats.liveFaces = (enabled ? night.latest()?.geometry.indices.count : nil).map { $0/3 } ?? snapshot.live.indices.count/3
        if stats.singleFrame {
            snapshot.inertialPreview = false
            snapshot.inertialCapture = false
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
            watch.update(stats:stats, options:o)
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
            let live = night.latest()?.measurement
            if let live, live.valid > 0 { lastUsable = max(lastUsable,live.stamp) }
            if running && now-max(lastUsable,startStamp) > 2.5 && !usingDirect && !attemptedFallback {
                attemptedFallback = true
                exposure.reset(); arCamera = nil
                session.pause()
                invalidate("正在切换深度源")
                startStamp = now
                startDirect()
            } else if running && now-max(scene.timestamp,startStamp,live?.stamp ?? 0) > 2.5 {
                invalidate("深度中断")
                stats.warning = usingDirect ? "未收到直连深度 · 重试" : "未收到深度 · 重试或在设置中直连 LiDAR"
            }
            if now-logTime > 4 {
                print("DarkMesh mode=\(o.mode.rawValue) style=\(o.style.rawValue) sensor=\(stats.sensor) frames=\(sensorCount) depth=\(stats.depthSize) hz=\(stats.depthHz) inertial=\(stats.inertialStatus) renderedFPS=\(fps) tracking=\(stats.tracking) policy=\(o.navigation.policy.rawValue) source=\(visualState) score=\(Int(stats.quality*100)) threshold=\(Int(o.navigation.minimumScore*100)) strict=\(o.navigation.strict) budget=\(budget) rolling=\(o.dynamicCapacity) headroomMB=\(stats.availableMB) evicted=\(stats.recycledPoints) exposure=\(stats.exposureStatus) match=\(stats.matchStatus) spacing=\(fusion.voxel) permanent=\(o.permanent) vertices=\(scene.memory.samples.count) live=\(live?.grid.points.count ?? scene.live.samples.count) valid=\(stats.count) faces=\(scene.memory.indices.count/3) pathSamples=\(scene.path.count) check=\(stats.depthCheck) rays=\(trackingValid)/\(trackingSamples) dim=\(dimFrames) fit=\(fitFrames) corrected=\(corrections) held=\(held) depthOK=\(depthFrames) reverse=\(reverseFrames) preview=\(previewFrames) peakMM=\(Int(peakDifference.rounded())) arBound=\(tracker.worldFromAR != nil) anchor=\(recoveryAnchor != nil) recovery=\(stats.recovery) rejoined=\(tracker.rejoinCount) pairedRelocks=\(pairedRelocks) \(night.report()) views=\(places.count) returns=\(returnsConfirmed) thermal=\(ProcessInfo.processInfo.thermalState.rawValue)")
                logTime = now; sensorCount = 0
                dimFrames = 0; fitFrames = 0; corrections = 0; held = 0; peakDifference = 0
                depthFrames = 0; reverseFrames = 0; previewFrames = 0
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
        night.configure(source:nil,options:o)
        scene.visualCamera = nil
        cancelRelock()
        localReliable = false; trackingEpoch += 1
        stats.tracking = label; stats.reliable = false; stats.quality = 0
        stats.resumeAR = false; stats.recovery = ""
        currentAR = nil; visualEpoch += 1
        scene.inertialPreview = false; scene.inertialCapture = false; stats.inertialCapture = false
        depthCount = 0; depthStart = 0; stats.depthHz = 0
        stats.guideBearing = nil
        stats.overlap = nil
        if guide.status != .idle { stats.guideText = "返程暂停 · 等待定位" }
        stats.distance = nil; scene.reliable = false; scene.image = nil
        scene.firstPerson = false
        scene.live = Geometry(); scene.scannerReturns = []; scene.sequence += 1
        stabilizer = StableDepth()
        lastGrid = nil; nearDepth = nil; hit = nil; breakPath = true
        finishScan()
    }

    func stop(keepingMotion: Bool = false) {
        let lostLocalReference = (usingDirect || tracker.canRelock) && tracker.worldFromAR == nil
        running = false
        dimGate = DimGate(); insufficientFeatures = false
        stats.depthCheck = ""; trackingSamples = 0; trackingValid = 0
        exposure.reset(); arCamera = nil
        outdoor.setEnabled(false)
        session.pause()
        direct?.session.stopRunning()
        direct = nil
        registrationJob = nil
        registrationCheck = RegistrationCheck()
        stats.autoAligning = false
        if !keepingMotion {
            places = NightPlaces()
            tracker.stop()
            motionReference = nil
            stillReference = nil
        }
        if lostLocalReference && !keepingMotion {
            if let saved = recoveryAnchor, let old = session.currentFrame?.anchors.first(where:{ $0.identifier == saved.id }) {
                session.remove(anchor:old)
            }
            recoveryAnchor = nil
            tracker.reset()
            if scans.count > 0 || passive.count > 0 {
                if scans.count == 0 { swap(&scans,&passive) }
                readOnly = true
                stats.space = true
                manual = true
                if !stats.singleFrame { refresh() }
            }
        }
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
        tracker.start(magnetic:o.navigation.magnetic)
        outdoor.setEnabled(o.navigation.usesGPS && !o.front)
        attemptedFallback = false
        if o.directDepth {
            startDirect()
        } else {
            session.delegate = self
            session.delegateQueue = night.queue
            let config = ARWorldTrackingConfiguration()
            config.frameSemantics = .sceneDepth
            config.environmentTexturing = .none
            config.initialWorldMap = initialMap
            arCamera = ARWorldTrackingConfiguration.configurableCaptureDeviceForPrimaryCamera
            session.run(config, options: initialMap == nil ? [] : [.resetTracking,.removeExistingAnchors])
            initialMap = nil
        }
        publish(force:true)
    }
    private func startDirect() {
        exposure.reset(); arCamera = nil
        stats.sensor = o.front ? "TrueDepth · 前置" : o.directDepth ? "LiDAR · IMU" : "LiDAR · 自动直连"
        let capture = DirectCapture(front:o.front)
        capture.rejected = { [weak self,weak capture] reason in
            self?.worker.async { [weak self,weak capture] in
                guard let self, self.running, self.direct === capture else { return }
                if self.stats.warning != reason { print("DarkMesh: \(reason)") }
                self.invalidate("深度未标定")
                self.stats.warning = reason
                self.publish()
            }
        }
        direct = capture
        capture.receive = { [weak self,weak capture] depth,lens,time,image in
            guard let self, let capture else { return }
            let prepared = self.night.capture(from:capture,depth:depth,confidence:nil,lens:lens,image:image,visual:nil)
            guard self.mappingSlot.wait(timeout:.now()) == .success else { return }
            self.worker.async { [self] in
                defer { self.mappingSlot.signal() }
                guard self.running, self.direct === capture else { return }
                self.receive(depth,nil,lens,time,image,nil,prepared:prepared)
            }
        }
        do { try capture.start(on:night.queue) }
        catch {
            stop()
            stats.warning = error.localizedDescription
            print("DarkMesh capture unavailable: \(stats.warning)")
        }
    }

    func session(_ session: ARSession, didFailWithError error: Error) {
        worker.async { [self] in handleFailure(session,error:error) }
    }
    private func handleFailure(_ session:ARSession,error:Error) {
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
        worker.async { [self] in
            guard self.session === session, !usingDirect, active else { return }
            invalidate("会话中断")
            publish(force:true)
        }
    }
    func sessionInterruptionEnded(_ session: ARSession) {
        worker.async { [self] in
            guard self.session === session, !usingDirect, active else { return }
            running = false; start()
        }
    }
    func sessionShouldAttemptRelocalization(_ session: ARSession) -> Bool { true }
    func session(_ session: ARSession, didUpdate frame: ARFrame) {
        var prepared:DepthMeasurement?
        if let depth = frame.sceneDepth {
            let camera = frame.camera
            let lens = Lens(camera.intrinsics,camera.imageResolution)
            var pose:simd_float4x4?
            if case .normal = camera.trackingState { pose = camera.transform }
            prepared = night.capture(from:session,depth:depth.depthMap,confidence:depth.confidenceMap,
                                     lens:lens,image:frame.capturedImage,visual:pose)
        }
        guard mappingSlot.wait(timeout:.now()) == .success else { return }
        worker.async { [self,prepared] in
            defer { mappingSlot.signal() }
            process(session,frame:frame,prepared:prepared)
        }
    }
    private func process(_ session:ARSession,frame:ARFrame,prepared:DepthMeasurement?) {
        guard running, !usingDirect, session === self.session else { return }
        let camera = frame.camera
        var pose: simd_float4x4?
        insufficientFeatures = false
        switch camera.trackingState {
        case .normal: pose = camera.transform; visualState = "ARKit 视觉惯性正常"
        case .notAvailable: visualState = "ARKit 暂不可用"
        case .limited(let reason):
            switch reason {
            case .insufficientFeatures: visualState = "视觉特征不足"; insufficientFeatures = true
            case .excessiveMotion: visualState = "移动过快"
            case .initializing: visualState = "视觉初始化"
            case .relocalizing: visualState = "视觉重定位中"
            @unknown default: visualState = "视觉受限"
            }
        }
        if pose == nil && currentAR != nil { visualEpoch += 1 }
        currentAR = pose
        if arCamera == nil { arCamera = ARWorldTrackingConfiguration.configurableCaptureDeviceForPrimaryCamera }
        guard let depth = frame.sceneDepth else {
            let nav = o.navigation
            stats.exposureStatus = exposure.update(device:arCamera,profile:nav.exposure,
                milliseconds:nav.milliseconds,iso:nav.iso,ar:true,timestamp:CACurrentMediaTime())
            stats.trackingDetail = visualState + " · 未收到深度"
            return
        }
        let reference = recoveryAnchor.flatMap { saved in
            frame.anchors.first(where:{ $0.identifier == saved.id })?.transform
        }
        receive(depth.depthMap,depth.confidenceMap,Lens(camera.intrinsics,camera.imageResolution),
                frame.timestamp,frame.capturedImage,pose,reference:reference,prepared:prepared)
        if let pose, scene.reliable, o.navigation.policy != .geometry, o.record, let original = tracker.worldFromAR,
           !scene.path.isEmpty, frame.timestamp-lastCorrection > 1 {
            let alignment = spaceFromLocal * original
            lastCorrection = frame.timestamp
            let index = scene.path.count-1
            if index > (correction.controls.last?.index ?? -16)+12 {
                if routeAnchors.count == 96 {
                    let removed = routeAnchors.removeFirst()
                    routeOrigins[removed.identifier] = nil
                    session.remove(anchor:removed)
                    correction.controls.removeFirst()
                }
                let anchor = ARAnchor(name:"DarkMesh.route",transform:pose)
                session.add(anchor:anchor)
                routeAnchors.append(anchor)
                routeOrigins[anchor.identifier] = alignment
                correction.controls.append(.init(index:index,original:(alignment*pose)[3].xyz))
            }
            var estimates = [UUID:SIMD3<Float>]()
            for anchor in frame.anchors where anchor.name == "DarkMesh.route" {
                estimates[anchor.identifier] = ((routeOrigins[anchor.identifier] ?? alignment) * anchor.transform)[3].xyz
            }
            let locations = routeAnchors.map { estimates[$0.identifier] }
            if correction.apply(locations,to:&scene.path) { recalculateDistance() }
        }
    }

    private func receive(_ depth: CVPixelBuffer,_ confidence: CVPixelBuffer?,_ lens: Lens,
                         _ timestamp: Double,_ image: CVPixelBuffer?,_ arPose: simd_float4x4?,
                         reference:simd_float4x4? = nil,prepared:DepthMeasurement? = nil) {
        let now = prepared?.stamp ?? CACurrentMediaTime()
        let hot = ProcessInfo.processInfo.thermalState.rawValue >= 2
        if depthStart == 0 { depthStart = now; depthCount = 0 }
        else {
            depthCount += 1
            if now-depthStart >= 1 {
                stats.depthHz = Int((Double(depthCount)/(now-depthStart)).rounded())
                depthCount = 0; depthStart = now
            }
        }
        if now-scene.timestamp < (hot || o.quality == .eco ? 0.030 : 0.010) { return }
        guard CVPixelBufferGetPixelFormatType(depth) == kCVPixelFormatType_DepthFloat32 else { return }
        let width = CVPixelBufferGetWidth(depth)
        stats.depthSize = "\(width)×\(CVPixelBufferGetHeight(depth))"
        let tuning = o.tuning
        let sample = prepared ?? DepthMeasurement(depth,confidence:confidence,lens:lens,options:o,
                                                   hot:hot || o.quality == .eco,now:now)
        let grid = sample.grid, center = sample.hit, step = sample.step, validCount = sample.valid
        if validCount > 0 { lastUsable = now }
        var nav = o.navigation
        if hot { nav.landmarks = false }
        if usingDirect && nav.policy == .visual { nav.policy = .hybrid }
        stats.exposureStatus = exposure.update(device:usingDirect ? direct?.camera : arCamera,
            profile:nav.exposure,milliseconds:nav.milliseconds,iso:nav.iso,ar:!usingDirect,timestamp:now)
        let dim = !o.front && nav.darkChecks && nav.policy != .visual &&
            dimGate.observe(product:exposure.exposureProduct,
                            insufficient:!usingDirect && insufficientFeatures,time:now)
        // Rendering may be reduced to one depth ray in nine. Keep the
        // measured rays for tracking without building a second mesh.
        let recovering = !o.front && !usingDirect && nav.policy == .hybrid &&
            !localReliable && tracker.canRelock && !readOnly
        let native = (dim || recovering) && step > 1 && width <= 384 && ProcessInfo.processInfo.thermalState != .critical
        let trackingGrid = native ? lens.grid(depth,confidence:confidence,step:1,
            limit:max(o.visibleLimit,o.captureLimit),confidenceFloor:tuning.confidence,raysOnly:true).0 : grid
        trackingSamples = trackingGrid.points.count
        trackingValid = native ? trackingGrid.points.reduce(0) { $0 + ($1.z.isFinite ? 1 : 0) } : validCount
        var anchorPose:simd_float4x4?
        if !readOnly, let reference, let saved = recoveryAnchor, let arPose {
            anchorPose = saved.local * reference.inverse * arPose
        }
        let result = tracker.update(grid:trackingGrid,arPose:arPose,timestamp:timestamp,front:o.front,
                                    image:!hot ? image : nil,settings:nav,dark:dim,anchorPose:anchorPose)
        if result.reliable && result.usedAR && !readOnly, let arPose, let alignment = tracker.worldFromAR {
            if recoveryAnchor == nil {
                let anchor = ARAnchor(name:"DarkMesh.recovery",transform:arPose)
                session.add(anchor:anchor)
                recoveryAnchor = (anchor.identifier,result.pose)
            } else if let reference {
                recoveryAnchor?.local = alignment * reference
            }
        }
        stats.recovery = readOnly ? "" : tracker.recoveryStatus
        if tracker.resumedFromAnchor {
            trackingEpoch += 1
            print("DarkMesh recovery=anchorVerified strict=\(nav.strict)")
        }
        if dim {
            dimFrames += 1
            if tracker.adjusted { corrections += 1 }
            if result.reliable && !result.usedAR { depthFrames += 1 }
            if tracker.reversed { reverseFrames += 1 }
            if result.estimated && !result.supported { previewFrames += 1 }
            if !result.reliable && !result.supported { held += 1 }
            if let mm = tracker.residualMM {
                fitFrames += 1; peakDifference = max(peakDifference,mm)
            }
            let state = tracker.dimStatus.isEmpty ? "极暗深度匹配" : tracker.dimStatus
            stats.depthCheck = "\(state) · \(trackingValid)/\(trackingSamples)"
        } else { stats.depthCheck = "" }
        let cameraInfo = usingDirect ? (o.front ? "前置深度" : "后置直连") :
            (nav.policy == .geometry ? "已忽略视觉位姿" : visualState)
        scene.visualCamera = result.usedAR ? arPose : nil
        scene.inertialPreview = o.mode != .night && result.estimated && !readOnly && !stats.singleFrame
        scene.inertialCapture = scene.inertialPreview && result.supported && validCount >= 96
        stats.inertialCapture = scene.inertialCapture
        if result.reliable || result.supported { lastStablePose = now }
        stats.resumeAR = nav.policy == .geometry && tracker.canResumeAR && !readOnly &&
            now-lastStablePose > 0.65 && !stats.singleFrame && !result.verifying
        stats.trackingDetail = cameraInfo + (validCount < 50 ? " · 深度不足" : scene.inertialCapture ? " · 仅追加" : result.reliable ? "" : " · 暂停写图")
        stats.inertialStatus = !nav.acceleration ? "惯性推算关闭" : !tracker.calibrated ? "请静止约 0.5 秒校准" :
            (tracker.stationary ? "已校准 · 静止" : "已校准 · 运动") +
            (result.estimated ? String(format:" · 推算 %.1f cm",tracker.displacement*100) : "")
        stats.motionStatus = tracker.lastAttitude == nil ? "等待姿态" :
            (tracker.magneticActive ? "姿态＋磁校正" : "姿态") + (tracker.usedVisual ? " · 灰度匹配" : "")
        if now-lastSpaceRead > 0.5 {
            stats.availableMB = Int(os_proc_available_memory())/MemoryPressure.mb
            lastSpaceRead = now
        }
        scene.lens = lens
        scene.timestamp = now
        if localReliable && !result.reliable { trackingEpoch += 1 }
        localReliable = result.reliable
        localPose = result.pose
        let offset = outdoor.correction(position:localPose[3].xyz,
            reliable:localReliable && !readOnly && !stats.singleFrame && !stats.walking,
            maxAccuracy:nav.accuracy,time:now)
        if nav.usesGPS && !o.front && localReliable && !readOnly {
            spaceFromLocal[3] += spaceFromLocal * SIMD4(offset-gpsOffset,0)
        }
        gpsOffset = offset
        stats.gpsStatus = o.front ? "前置不启用室外辅助" : outdoor.status
        scene.pose = readOnly ? localPose : spaceFromLocal * localPose
        scene.reliable = localReliable && !readOnly
        if scene.reliable, let attitude = tracker.lastAttitude {
            motionReference = MotionReference(pose:scene.pose,attitude:attitude)
        }
        if nav.matchMap && nav.policy != .visual && !readOnly {
            let revisit = o.mode == .night && !o.front && nav.localHistory &&
                placesLayer === fusion && places.hasReturn
            if result.usedAR && (!revisit || !result.reliable) {
                // Never use the most recent map to adjust its own AR pose.
                if mapJob != nil || lastMatch.isFinite { cancelRelock() }
                stats.matchStatus = "视觉追踪正常 · 历史匹配待命"
            } else if !result.verifying && trackingValid >= 96 {
                checkMap(trackingGrid,sourceTime:timestamp,now:now,hot:hot,
                         arPose:nav.policy == .hybrid ? arPose : nil,
                         anchorPose:nav.policy == .hybrid ? anchorPose : nil)
            }
        }
        if stats.autoAligning && readOnly && localReliable && validCount >= 80 {
            tryRegistration(grid, now:now, hot:hot)
        }
        if scene.firstPerson && !scene.reliable && !scene.inertialPreview { scene.firstPerson = false; finishScan() }
        scene.image = o.camera > 0 && (o.mode == .night || (o.mode == .map && scene.firstPerson)) ? image : nil
        if !o.directDepth && usingDirect {
            stats.warning = "已直连 LiDAR · 点此恢复 ARKit"
        } else if o.directDepth && result.label == "等待重定位" {
            stats.warning = ""
            if now > noticeEnd { notice("直连被中断 · 保存后请重建坐标系") }
        } else { stats.warning = "" }
        stats.reliable = scene.reliable
        stats.tracking = stats.autoAligning ? (localReliable ? "自动对齐中" : "自动对齐 · 请持稳") : readOnly ? "待对齐 · 暂停写图" : result.label
        stats.quality = readOnly ? 0 : result.quality
        stats.distance = center.map { simd_length($0) }
        hit = center.map { (scene.pose * SIMD4($0,1)).xyz }
        lastGrid = grid
        scene.scannerReturns = o.mode == .scanner ? grid.points : []
        nearDepth = o.front && o.mode == .night ? depth : nil
        sensorCount += 1
        let forward = -scene.pose[2].xyz
        stats.position = scene.pose[3].xyz
        stats.heading = (atan2(forward.x,-forward.z)*180 / .pi + 360).truncatingRemainder(dividingBy:360)
        stats.pitch = asin(max(-1,min(1,forward.y)))*180 / .pi
        let angle = atan2(scene.pose[0].y,scene.pose[1].y)*180 / Float.pi
        let bias: Float = orientation == .portrait ? 90 : orientation == .landscapeLeft ? 180 : 0
        stats.roll = (angle + bias + 540).truncatingRemainder(dividingBy:360)-180
        if !o.front && !readOnly && !stats.walking && proposal == nil { updatePath(now); updateGuide() }
        if scene.reliable && o.mode == .scanner && o.hud.contains(.overlap) {
            if now-lastOverlap > 0.4 {
                stats.overlap = fusion.overlap(grid,pose:scene.pose,range:o.captureLimit)
                lastOverlap = now
            }
        } else { stats.overlap = nil }
        let time = seconds(now)
        if o.mode == .night, let frame = night.latest() {
            // The independent feed owns these vertices. Avoid retaining
            // a second mesh or pairing a newer frame with an older pose.
            scene.live = Geometry()
            scene.livePose = nil
            scene.sequence = max(0,scene.sequence)
            stats.liveFaces = frame.geometry.indices.count/3
        } else if o.showsLive {
            scene.livePose = nil
            let points = stabilizer.filter(grid,pose:scene.pose,time:now,strength:tuning.smoothing,reliable:scene.reliable)
            let pose = scene.pose
            scene.live.samples = points.map { Sample(position:(pose*SIMD4($0,1)).xyz,time:time) }
            scene.live.indices = grid.triangles
            scene.sequence += 1
        }
        if o.mode == .night {
            let modelOnly = tuning.source == .model
            let interval = max(hot ? 0.8 : 0.1,1.0/Double(tuning.fusionHz))
            let canUpdate = !spaceActive || modelOnly || (tuning.source == .blend && tuning.sharedRefresh)
            if proposal == nil && canUpdate && scene.canScan && (o.memory || modelOnly) && now-lastFusion >= interval {
                lastFusion = now
                if scene.reliable && !o.front && nav.matchMap && nav.localHistory && nav.policy != .visual,
                   let attitude = tracker.lastAttitude, stats.availableMB > 256 {
                    if placesLayer !== fusion { places = NightPlaces(); placesLayer = fusion }
                    places.remember(trackingGrid,pose:scene.pose,attitude:attitude,time:timestamp)
                }
                trimForCapture(fusion,incoming:grid.points.count)
                fusion.integrate(grid,pose:scene.pose,time:time,range:o.captureLimit,
                                 policy:scene.reliable && o.updateNightObjects ? .passive : .accumulate,
                                 weightLimit:Int(tuning.weight),confirmations:Int(tuning.confirmations),budget:budget)
                refresh(continuous:true)
            }
            stats.count = scene.reliable && (spaceActive || modelOnly) ? fusion.count : validCount
            if !scene.reliable && !stats.singleFrame && !readOnly {
                stats.tracking = validCount > 0 ? "局部夜视" : "等待有效深度"
                stats.trackingDetail = cameraInfo + " · " + result.label
                stats.recovery = ""
            }
        } else if hold && scene.canScan && now-scanTime > max(hot ? 0.35 : 0.1,1/Double(tuning.scanHz)) {
            capture(grid,now)
        }
        if proposal == nil && o.retention > 0 && now-lastExpiry > 2 && !readOnly && !stats.singleFrame {
            lastExpiry = now
            let before = fusion.count
            for f in [scans,passive] { f.expire(before:time-o.retention) }
            if before != fusion.count { refresh() }
        }
        publish()
    }

    func refresh(continuous: Bool = false) {
        if !continuous { cancelRelock() }
        scene.memory = fusion.geometry()
        scene.revision += 1
        stats.count = fusion.count
        updateMesh(invalidate:!continuous)
    }

    // The visible LOD owns a matched pair of samples and indices. A newer
    // revision never borrows old indices, even after compaction or erasure.
    private func updateMesh(invalidate:Bool) {
        let fraction = o.tuning.faces
        if invalidate || fraction >= 1 || scene.memory.indices.isEmpty || o.style == .points {
            displayEpoch += 1
            displayMesh = nil
        }
        if displayMesh == nil { displayRevision += 1 }
        guard fraction < 1, !scene.memory.indices.isEmpty, o.style != .points, !simplifying else { return }
        simplifying = true
        let original = scene.memory, epoch = displayEpoch, revision = scene.revision
        simplifier.async { [self] in
            let indices = DisplayMesh.simplify(original, fraction:fraction)
            worker.async { [self] in
                simplifying = false
                if epoch == displayEpoch && o.tuning.faces == fraction {
                    displayMesh = Geometry(samples:original.samples,indices:indices)
                    displayRevision += 1
                    publish()
                }
                if epoch != displayEpoch || scene.revision != revision || o.tuning.faces != fraction {
                    updateMesh(invalidate:false)
                }
            }
        }
    }
    func fit() {
        scene.firstPerson = false
        stats.walking = false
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
        trimForCapture(scans,incoming:grid.points.count)
        scans.integrate(grid, pose: scene.pose, time: seconds(now), range: o.captureLimit,
                        policy: scene.reliable && o.updateMovedObjects ? .rescan : .accumulate,weightLimit:Int(o.tuning.weight),budget:budget)
        scanTime = now
        lastOverlap = 0
        refresh(continuous:true)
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
        routeOrigins.removeAll()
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
        recoveryAnchor = nil; pairedRelocks = 0; lastStablePose = 0
        direct = nil
        readOnly = false
        initialMap = nil
        tracker.reset()
        stats.singleFrame = false; stats.space = false; stats.walking = false
        detail = nil; proposal = nil
        spaceFromLocal = matrix_identity_float4x4
        outdoor.reset(); gpsOffset = .zero
        stats.recycledPoints = 0
        manual = o.mode == .scanner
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
        if old.navigation.acceleration != value.navigation.acceleration {
            tracker.calibrate()
        }
        if old.navigation.acceleration != value.navigation.acceleration || old.navigation.policy != value.navigation.policy {
            scene.inertialCapture = false; scene.inertialPreview = false; stats.inertialCapture = false
            stats.resumeAR = false
        }
        if old.navigation != value.navigation || old.mode != value.mode { cancelRelock() }
        if old.retention != value.retention || !value.navigation.localHistory || !value.navigation.matchMap ||
            old.navigation.magnetic != value.navigation.magnetic || old.memory != value.memory {
            places = NightPlaces(); cancelRelock()
        }
        if running && old.navigation.magnetic != value.navigation.magnetic {
            tracker.configureMotion(value.navigation.magnetic)
        }
        outdoor.setEnabled(running && value.navigation.usesGPS && !value.front)
        if old.showsLive != value.showsLive || old.mode != value.mode {
            scene.livePose = nil
            scene.visualCamera = nil
            stabilizer = StableDepth()
            scene.live = Geometry()
            scene.sequence += 1
        }
        if old.tuning.source != value.tuning.source { lastFusion = -.infinity }
        if old.style != value.style || old.tuning.faces != value.tuning.faces {
            updateMesh(invalidate:old.style != value.style)
        }
        if value.paused || (value.mode != .scanner && !(value.mode == .map && scene.firstPerson)) { finishScan() }
        if value.mode != .map { manual = value.mode == .scanner || spaceActive || readOnly }
        if old.source != value.source {
            resetWorld(); start()
        }
        if old.mode != value.mode {
            scene.scannerReturns = []
            stats.singleFrame = false
            stats.walking = false
            detail = nil
            scene.firstPerson = false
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
        let (grid,_) = scene.lens.grid(buffer,confidence:nil,step:1,limit:o.nearLimit,edgeScale:o.tuning.edge)
        let still = Fusion(closeUp:true)
        let angle: Float = orientation == .portrait ? -.pi/2 : orientation == .landscapeLeft ? .pi : 0
        let transform = simd_float4x4(simd_quatf(angle:angle,axis:[0,0,1]))
        still.integrate(grid,pose:transform,time:seconds(CACurrentMediaTime()),range:o.nearLimit,policy:.accumulate)
        guard still.count >= 20 else { notice("有效深度不足 · 调整物体与屏幕的距离"); return }
        print("DarkMesh TrueDepth single frame: vertices=\(still.count) faces=\(still.geometry().indices.count/3)")
        stillReference = tracker.lastAttitude.map { MotionReference(pose:transform,attitude:$0) }
        detail = FrozenView(grid:grid,pose:scene.reliable ? scene.pose : nil,epoch:trackingEpoch,range:o.nearLimit)
        stats.singleFrame = true
        scene.memory = still.geometry()
        scene.revision += 1
        updateMesh(invalidate:true)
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

    private func watchShutter() {
        guard active, running, proposal == nil, !stats.busy, !hold else { return }
        if stats.singleFrame { handle(.addToSpace); return }
        guard !readOnly else { notice("请对准原场景，等待对齐"); return }
        if o.mode == .night && o.front && !spaceActive { handle(.closeUp); return }
        if o.mode == .scanner || (o.mode == .map && scene.firstPerson && spaceActive) {
            if o.paused { notice("请先恢复扫描"); return }
            handle(.scanStart)
            handle(.scanEnd)
        } else if o.mode == .night && scene.canScan {
            scene.options.mode = .scanner
            scene.options.style = .points
            scene.options.paused = false
            manual = true
            refresh()
            updateInterface()
            handle(.scanStart)
            handle(.scanEnd)
        } else { notice("需要稳定定位和实时视角") }
    }

    private func handle(_ action: Action) {
        switch action {
        case .calibrateMotion:
            tracker.calibrate()
            scene.inertialCapture = false; scene.inertialPreview = false; stats.inertialCapture = false
            stats.inertialStatus = "请静止约 0.5 秒校准"
            notice("保持手机静止 · 正在校准")
        case let .keepSpace(source): switchCamera(to:source)
        case .addToSpace:
            if stats.singleFrame { promoteDetail() }
            else if o.mode == .map && stats.canPromoteMap {
                if !manual { swap(&scans,&passive) }
                activateSpace()
                scene.firstPerson = scene.reliable
                notice("地图已加入空间 · 可漫游或继续扫描")
            }
        case .align: beginAlignment()
        case let .cancelAlignment(id):
            if proposal?.id == id { proposal = nil }
        case let .acceptAlignment(id,transform,rms,overlap):
            acceptAlignment(id,transform,rms,overlap)
        case .walk:
            scene.firstPerson = false
            stats.walking.toggle()
            if stats.walking { notice("拖动转向 · 捏合前进后退 · 手形平移") }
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
            let inTour = o.mode == .map && scene.firstPerson && spaceActive
            guard (!o.paused && o.mode == .scanner) || inTour, !hold, proposal == nil else { return }
            guard scene.canScan, CACurrentMediaTime()-scene.timestamp < 0.3, let grid = lastGrid else {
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
            places = NightPlaces()
            if stats.singleFrame { notice("返回夜视即可退出单帧预览"); return }
            finishScan(); fusion.clear()
            if readOnly && stats.space {
                // The old frame and tracking reference no longer exist.
                resetWorld(); start()
            }
            refresh()
        case .erase:
            guard scene.reliable, CACurrentMediaTime()-scene.timestamp < 0.3, let hit else { notice("准星处无可靠测量"); return }
            places = NightPlaces()
            fusion.erase(center:hit,radius:0.5); refresh()
        case .resetPath: resetPath()
        case .resetAll: resetWorld(); start()
        case .retry:
            // A source handover must preserve the motion reference for a
            // simultaneous geometric alignment when visual tracking returns.
            if usingDirect && !o.directDepth {
                running = false
                exposure.reset()
                direct?.session.stopRunning()
                direct = nil
                invalidate("恢复 ARKit")
                start()
            } else { stop(); start() }
        case let .rotate(d):
            scene.firstPerson = false
            scene.orbit.turn(d, walking:stats.walking)
        case let .pan(d):
            scene.firstPerson = false
            scene.orbit.center += scene.orbit.rotation.act([-Float(d.width),Float(d.height),0]) * (scene.orbit.distance*0.0018)
        case let .zoom(f):
            scene.firstPerson = false
            scene.orbit.zoom(Float(f), walking:stats.walking)
        case .top: stats.walking = false; scene.firstPerson = false; scene.orbit.pitch = -.pi/2; scene.orbit.yaw = 0
        case .fit: fit()
        case .firstPerson:
            if stats.singleFrame || !scene.reliable { notice("需要可靠定位才能使用第一人称"); return }
            finishScan()
            stats.walking = false
            scene.firstPerson.toggle()
        default: project(action)
        }
        publish(force:true)
    }
}

extension Engine {
    func restoreProject(_ geometry: Geometry, path: [SIMD3<Float>], spacing:Float?) {
        stats.space = true
        manual = true
        scans.restore(geometry,spacing:spacing)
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

extension Engine {
    private var deviceAngle: Float {
        orientation == .portrait ? -.pi/2 : orientation == .landscapeLeft ? .pi : 0
    }

    private func updateInterface() {
        let value = scene.options
        DispatchQueue.main.async { [model] in model.options = value }
    }

    private func activateSpace() {
        manual = true
        stats.space = true
        stats.singleFrame = false
        stats.walking = false
        detail = nil
        scene.options.history = true
        scene.options.mode = .map
        scene.options.paused = false
        refresh()
        fit()
        updateInterface()
    }

    private func promoteDetail() {
        guard let view = detail, stats.singleFrame else { return }
        if let pose = view.pose, !readOnly {
            scans.retainFineDetail()
            scans.beginScan()
            trimForCapture(scans,incoming:view.grid.points.count)
            scans.integrate(view.grid,pose:pose,time:seconds(CACurrentMediaTime()),range:view.range,policy:.accumulate,budget:budget)
            scans.endScan()
            if view.epoch != trackingEpoch && o.directDepth {
                readOnly = true
                scene.reliable = false
            }
        } else if scans.count == 0 {
            // An untracked still can establish an isolated reference only.
            // Never infer its relationship to an existing room or path.
            if !scene.path.isEmpty {
                notice("缺少可用位姿 · 请保存单帧后通过三点对齐续扫")
                return
            }
            scans.retainFineDetail()
            scans.restore(scene.memory)
            motionReference = stillReference
            readOnly = true
            stats.autoAligning = motionReference != nil
            scene.reliable = false
        } else {
            notice("定位不稳 · 保留现有地图，请重新对齐后再补扫")
            return
        }
        activateSpace()
        if scene.reliable { scene.firstPerson = true }
        notice(readOnly ? "已建立独立空间 · 对齐后可续扫" : "精扫已加入空间 · 可漫游或继续扫描")
    }

    private func switchCamera(to source: DepthSource) {
        guard source != o.source else { return }
        if stats.singleFrame {
            promoteDetail()
            guard !stats.singleFrame else { return }
        }
        // Carry the displayed layer over. The other layer stays separate.
        // Prefer an existing active scan over replacing it with night memory.
        if scans.count == 0 && passive.count > 0 { swap(&scans,&passive) }
        if scans.count == 0 && !scene.path.isEmpty {
            notice("只有路径，缺少对齐用的点云 · 请先扫描或保存后重置")
            return
        }
        let hasSpace = scans.count > 0
        if !hasSpace {
            scene.options.source = source
            scene.options.mode = .night
            resetWorld()
            updateInterface()
            start()
            return
        }
        generation += 1
        stop(keepingMotion:true)
        session.delegate = nil
        session = ARSession()
        recoveryAnchor = nil; pairedRelocks = 0; lastStablePose = 0
        initialMap = nil
        tracker.reset()
        routeOrigins.removeAll()
        routeAnchors.removeAll()
        correction = RouteCorrection()
        lastCorrection = 0
        proposal = nil; detail = nil
        guide = ReturnGuide()
        stats.guideBearing = nil; stats.guideText = ""
        stats.ruler = ""; scene.marks = []
        spaceFromLocal = matrix_identity_float4x4
        outdoor.reset(); gpsOffset = .zero
        scene.options.source = source
        scene.options.mode = .night
        if scene.options.tuning.source == .model { scene.options.tuning.source = .blend }
        scene.options.history = true
        scene.options.paused = false
        scene.options.style = .points
        stats.space = true; stats.walking = false
        manual = true
        if o.front { scans.retainFineDetail() }
        readOnly = true
        scene.firstPerson = false
        refresh()
        updateInterface()
        start()
        stats.autoAligning = motionReference != nil && scans.count >= 80
        lastAttempt = -.infinity
        attempts = 0
        notice(stats.autoAligning ? "已保留空间 · 请对准刚才扫描的区域并持稳" : "缺少连续姿态 · 可手动对齐")

    }

    private func tryRegistration(_ grid: DepthGrid, now: Double, hot: Bool) {
        guard proposal == nil, registrationJob == nil, !stats.walking,
              o.mode != .map, now-lastAttempt > (hot ? 1.2 : attempts > 8 ? 0.85 : 0.34),
              let seed = motionReference, let attitude = tracker.lastAttitude else { return }
        lastAttempt = now
        attempts += 1
        let id = UUID(), epoch = trackingEpoch, version = generation
        let pose = localPose, guess = seed.seed(attitude), range = o.captureLimit, front = o.front
        let map = scans.geometry().samples
        registrationJob = id
        registration.async { [self] in
            let match = map.count > 500_000
                ? MapRelock.match(grid:grid, range:range, samples:map, seed:guess, front:front)
                : AutoRegistration.match(grid:grid, range:range, reference:map.map(\.position), seed:guess)
            worker.async { [self] in
                guard registrationJob == id else { return }
                registrationJob = nil
                guard version == generation, epoch == trackingEpoch, running, readOnly,
                      stats.autoAligning, proposal == nil, o.mode != .map, !stats.walking,
                      localReliable, range == o.captureLimit, CACurrentMediaTime()-scene.timestamp < 0.35,
                      let match else {
                    registrationCheck = RegistrationCheck()
                    return
                }
                guard registrationCheck.verify(world:match.pose,local:pose,epoch:epoch,
                                               time:now,closeUp:o.front) else {
                    attempts = 0
                    return
                }
                let frozen = FrozenView(grid:grid,pose:pose,epoch:epoch,range:range)
                proposal = frozen
                acceptAlignment(frozen.id,match.pose,match.rms,match.overlap)
                notice(String(format:"自动对齐成功 · 重合 %.0f%% · 可继续补扫",match.overlap*100))
            }
        }
    }

    private func beginAlignment() {
        guard !stats.singleFrame, fusion.count >= 24,
              CACurrentMediaTime()-scene.timestamp < 0.35, let grid = lastGrid else {
            notice("需要历史地图和当前有效深度帧"); return
        }
        let visible = grid.points.filter { $0.z < 0 && -$0.z <= o.captureLimit }
        guard visible.count >= 24 else { notice("请靠近已扫描区域"); return }
        finishScan()
        registrationJob = nil
        registrationCheck = RegistrationCheck()
        let frozen = FrozenView(grid:grid,pose:localReliable ? localPose : nil,epoch:trackingEpoch,range:o.captureLimit)
        proposal = frozen
        let input = AlignmentInput(id:frozen.id,reference:fusion.geometry().samples.map(\.position),
                                   measured:visible,orientationAngle:deviceAngle)
        DispatchQueue.main.async { [model] in model.alignment = input }
    }

    private func acceptAlignment(_ id: UUID,_ transform: simd_float4x4,_ rms: Float,_ overlap: Float) {
        guard let frozen = proposal, frozen.id == id else { notice("场景已切换 · 请重新对齐"); return }
        proposal = nil
        stats.autoAligning = false
        guard rms.isFinite, overlap.isFinite, simd_length(transform[3]).isFinite else { return }
        if !manual { swap(&scans,&passive) }
        if o.front { scans.retainFineDetail() }
        scans.beginScan()
        trimForCapture(scans,incoming:frozen.grid.points.count)
        scans.integrate(frozen.grid,pose:transform,time:seconds(CACurrentMediaTime()),range:frozen.range,policy:.accumulate,budget:budget)
        scans.endScan()
        // Bind the *frozen* local pose, not the pose at confirmation time.
        // After any tracking gap the matched frame is still valid by itself.
        readOnly = true
        scene.reliable = false
        if let frozenPose = frozen.pose, frozen.epoch == trackingEpoch, localReliable,
           CACurrentMediaTime()-scene.timestamp < 0.35 {
            spaceFromLocal = transform * simd_inverse(frozenPose)
            scene.pose = spaceFromLocal * localPose
            scene.reliable = true
            readOnly = false
        }
        breakPath = true
        for anchor in routeAnchors { session.remove(anchor:anchor) }
        routeOrigins.removeAll()
        routeAnchors.removeAll()
        correction = RouteCorrection()
        scene.marks = []; stats.ruler = ""
        activateSpace()
        scene.firstPerson = scene.reliable
        notice(readOnly ? "已加入对齐帧 · 跟踪中断，实时续扫需再次对齐" :
            String(format:"已对齐 · 误差 %.1f cm · 重合 %.0f%%",rms*100,overlap*100))
    }
}

extension Engine {
    private func cancelRelock() {
        mapCheck = MapRelock()
        checkingPlace = nil
        mapJob = nil
        lastMatch = -.infinity
        stats.matchStatus = o.navigation.matchMap ? "等待历史地图" : "历史匹配关闭"
    }

    /// Test the latest measured depth against the accumulated map off the
    /// capture queue. Never apply an answer from a prior layer or camera.
    private func checkMap(_ grid:DepthGrid,sourceTime:Double,now:Double,hot:Bool,
                          arPose:simd_float4x4?,anchorPose:simd_float4x4?) {
        let weak = !localReliable
        let nightView = o.mode == .night && !o.front
        let index = nightView && placesLayer === fusion && o.navigation.localHistory ? places : NightPlaces()
        let retention = o.retention
        if nightView && !weak && !index.hasReturn { return }
        guard mapJob == nil, proposal == nil, !stats.singleFrame, !stats.walking,
              o.mode != .map || scene.firstPerson, fusion.count >= 300,
              now-lastMatch > (weak ? (hot ? 0.68 : 0.36) : hot ? 1.4 : 0.75),
              !weak || tracker.canRelock, let attitude = tracker.lastAttitude,
              stats.availableMB > 192 else { return }
        let token = UUID(), epoch = trackingEpoch, layer = fusion
        let captured = scene.pose, front = o.front, limit = o.captureLimit
        let visualGeneration = visualEpoch
        // Search around the same-session visual candidate as well as
        // around the last depth pose. Only a verified map fit may rebase.
        let visualSeed = weak ? anchorPose.map { spaceFromLocal * $0 } : nil
        let reference = scene.memory.samples
        mapJob = token
        lastMatch = now
        registration.async { [self] in
            // Recognize an independent older view first. For healthy night
            // tracking, avoid searching the entire (recently updated) map.
            let hit = index.recognize(grid,attitude:attitude,time:sourceTime,lost:weak,retention:retention)
            let placeMatch = hit.flatMap { old -> AutoRegistration.Match? in
                if weak {
                    return MapRelock.match(grid:grid,range:limit,samples:reference,seed:old.pose,front:false)
                }
                guard simd_distance(captured[3],old.pose[3]) < 0.12,
                      simd_dot(captured[2],old.pose[2]) > 0.998 else { return nil }
                return AutoRegistration.match(grid:grid,range:limit,reference:old.points,
                                              seed:captured,compareSeed:true)
            }
            let visualMatch = placeMatch == nil ? visualSeed.flatMap {
                MapRelock.match(grid:grid,range:limit,samples:reference,seed:$0,front:front)
            } : nil
            let chosen = placeMatch != nil && weak ? hit?.pose : (visualMatch != nil ? visualSeed : nil)
            let seed = chosen ?? captured
            let match = placeMatch ?? visualMatch ?? (nightView && !weak ? nil :
                MapRelock.match(grid:grid,range:limit,samples:reference,seed:captured,front:front))
            worker.async { [self] in
                guard token == mapJob else { return }
                mapJob = nil
                guard running, !readOnly, trackingEpoch == epoch, layer === fusion,
                      proposal == nil, !stats.walking, !stats.singleFrame,
                      localReliable != weak, o.captureLimit == limit,
                      CACurrentMediaTime()-now < 0.32,
                      simd_distance(captured[3],scene.pose[3]) < (front ? 0.025 : 0.09),
                      simd_dot(captured[2],scene.pose[2]) > 0.994,
                      visualMatch == nil || visualGeneration == visualEpoch else {
                    mapCheck = MapRelock()
                    return
                }
                // Two agreeing corrections must use the same coordinate
                // source. Do not compare an inertial shift with an AR shift.
                let placeID = placeMatch == nil ? nil : hit?.id
                if checkingPlace != placeID || verifyingVisualSeed != (visualMatch != nil) {
                    checkingPlace = placeID
                    mapCheck = MapRelock()
                    verifyingVisualSeed = visualMatch != nil
                }
                guard let shift = mapCheck.verify(match,seed:seed,time:now,front:front,recovering:weak),
                      let match else {
                    stats.matchStatus = match == nil ? (nightView ? "后台识别旧区域" : "未匹配到可靠重叠") : "核验历史重叠"
                    return
                }
                if weak {
                    // Rebase on the verified frozen observation. A fresh depth
                    // fit is still required before a shutter or route write.
                    guard let current = tracker.lastAttitude,
                          abs(simd_dot(current.vector,attitude.vector)) > 0.998 else { return }
                    var paired:simd_float4x4?
                    if let arPose {
                        guard let currentAR, visualGeneration == visualEpoch,
                              simd_distance(arPose[3],currentAR[3]) < 0.065,
                              simd_dot(arPose[2],currentAR[2]) > 0.998 else { return }
                        paired = arPose
                        pairedRelocks += 1
                    }
                    tracker.relock(grid:grid,pose:spaceFromLocal.inverse*match.pose,
                                   timestamp:sourceTime,attitude:attitude,arPose:paired)
                    trackingEpoch += 1
                    if placeID != nil { returnsConfirmed += 1 }
                    stats.matchStatus = "已找回旧区域 · 等待下一帧"
                } else {
                    let distance = simd_length(shift)
                    let limit:Float = front ? 0.0015 : 0.005
                    if distance > (front ? 0.003 : 0.010) {
                        let gain = min(o.navigation.mapStrength,limit/distance)
                        spaceFromLocal[3] += SIMD4(shift*gain,0)
                        if placeID != nil { returnsConfirmed += 1 }
                    }
                    stats.matchStatus = String(format:"历史重合 %.0f%% · 残差 %.1f mm",match.overlap*100,match.rms*1000)
                }
            }
        }
    }

    private func trimForCapture(_ layer:Fusion,incoming:Int,warning:Bool = false) {
        guard o.dynamicCapacity else { return }
        let available = Int(os_proc_available_memory())
        let now = CACurrentMediaTime()
        let amount = memory.removal(enabled:true,points:layer.count,indices:layer.geometry().indices.count,
            incoming:incoming,maxPoints:Fusion.pointLimit,available:available,warning:warning,now:now)
        guard amount > 0 || warning else { return }
        places = NightPlaces()
        cancelRelock()
        let visible = layer === fusion && !stats.singleFrame
        if visible {
            lock.lock(); latest = nil; lock.unlock()
            displayEpoch += 1; displayMesh = nil
            scene.memory = Geometry()
        }
        var freed = layer.evictOldest(amount)
        if warning {
            let other = layer === scans ? passive : scans
            freed += other.evictOldest((other.count+1)/2)
        }
        if visible {
            scene.memory = layer.geometry()
            scene.revision += 1; displayRevision += 1
        }
        guard freed > 0 else { return }
        stats.recycledPoints += freed
        notice("内存回收 · 已清理最早的 \(freed) 点")
    }
}
