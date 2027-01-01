import SwiftUI
import simd

struct Sample { var position: SIMD3<Float>; var time: Float }
struct DepthGrid {
    var width: Int
    var height: Int
    var points: [SIMD3<Float>]
    var triangles: [UInt32]
    // Focal lengths and principal point in the sampled grid, not RGB pixels.
    var intrinsics: SIMD4<Float>? = nil
}
struct Geometry {
    var samples: [Sample] = []
    var indices: [UInt32] = []
}
enum Mode: String, Codable, CaseIterable { case night = "夜视", scanner = "扫描", map = "地图" }
enum Style: String, Codable, CaseIterable { case points = "点云", wire = "线框", solid = "表面", mixed = "混合" }
enum Sweep: String, Codable, CaseIterable { case flash = "瞬时", radial = "扩散", horizontal = "横扫", vertical = "纵扫", fan = "扇形" }
enum Quality: String, Codable, CaseIterable { case eco = "节能", auto = "自动", high = "精细" }
enum Tint: String, Codable, CaseIterable {
    case mint = "青绿", green = "荧光绿", ice = "冰蓝", amber = "琥珀", white = "白"
    var rgb: SIMD3<Float> {
        switch self {
        case .mint: return [0.08, 1, 0.74]
        case .green: return [0.31, 1, 0.12]
        case .ice: return [0.15, 0.76, 1]
        case .amber: return [1, 0.66, 0.12]
        case .white: return [1,1,1]
        }
    }
}
enum HUD: String, Codable, CaseIterable {
    case overlap = "视野实测重合率", cross = "准星", distance = "测距", level = "水平仪", pitch = "俯仰", roll = "横滚", heading = "相对朝向", mode = "模式", fps = "帧率", tracking = "定位", quality = "可信度", count = "点数", range = "扫描范围", travel = "里程与起点", mini = "小地图", sensor = "传感器"
}
enum DepthSource: String, CaseIterable {
    case automatic = "后置 LiDAR · 自动"
    case lidar = "后置 LiDAR · 直连"
    case trueDepth = "前置 TrueDepth · 精扫"
}

enum NightSource: String, Codable, CaseIterable {
    case live = "仅实时", blend = "实时＋模型", model = "仅模型"
}

enum NightPalette: String, Codable, CaseIterable {
    case spectrum = "距离光谱", custom = "自选颜色"
}

struct Tuning: Codable, Equatable {
    var palette = NightPalette.spectrum
    var warm: Float = 0.40, cool: Float = 4.5
    var gridMix: Float = 0.72, gridPitch: Float = 0.065
    var steps = true
    var source: NightSource = .blend
    var liveOpacity: Float = 0.90, modelOpacity: Float = 0.90
    var liveGain: Float = 0.88, modelGain: Float = 0.82
    var modelWeight: Float = 0.68, seam: Float = 0.035
    var smoothing: Float = 0.50, faces: Float = 1
    var saturation: Float = 0.96, cameraRelief: Float = 0.65
    var nearHighlight: Float = 0.45, fading: Float = 0.40
    var fusionHz: Float = 3, weight: Float = 15, confirmations: Float = 3
    var edge: Float = 1, confidence: Int = 1, fps: Int = 0
    var scanHz: Float = 5, flash: Float = 0.6
    var scannerPreview = false
    var sharedRefresh = false
    var nightStyle: Style = .wire, scanStyle: Style = .points
    var mapStyle: Style?
}

enum TrackingScene: String, Codable, CaseIterable {
    case indoor = "室内", outdoor = "室外"
}
enum TrackingPolicy: String, Codable, CaseIterable {
    case hybrid = "自动融合", geometry = "深度惯性", visual = "仅 ARKit"
}
struct NavigationSettings: Codable, Equatable {
    private var dimGuard: Bool?
    var darkChecks: Bool {
        get { dimGuard ?? true }
        set { dimGuard = newValue }
    }
    private var predictionWindow: Float?
    private var usePatches: Bool?
    var horizon:Float {
        get { predictionWindow ?? 1.5 }
        set { predictionWindow = min(3,max(0.5,newValue)) }
    }
    var landmarks:Bool {
        get { usePatches ?? true }
        set { usePatches = newValue }
    }
    var environment = TrackingScene.indoor
    var policy = TrackingPolicy.hybrid
    var acceleration = true, magnetic = true
    var localHistory = true, matchMap = true, useLuma = true
    var strict = false
    var minimumScore:Float = 0.40
    var mapStrength:Float = 0.35
    var gps = true, accuracy:Float = 5
    var exposure = ExposureProfile.system
    var milliseconds:Float = 16, iso:Float = 1200
    var showDiagnostics = false
    var usesGPS:Bool { environment == .outdoor && gps }
}
struct Options: Codable, Equatable {
    private var localization: NavigationSettings?
    var navigation: NavigationSettings {
        get { localization ?? NavigationSettings() }
        set { localization = newValue }
    }
    private var rolling: Bool?
    var dynamicCapacity:Bool {
        get { rolling ?? false }
        set { rolling = newValue }
    }


    // Older preferences have no tuning block. Keep the previous history choice.
    private var adjustments: Tuning?
    var tuning: Tuning {
        get { adjustments ?? Tuning(source:history ? .blend : .live,nightStyle:mode == .night ? style : .wire) }
        set { adjustments = newValue }
    }
    var showsLive: Bool { mode == .night ? tuning.source != .model : mode == .scanner && tuning.scannerPreview }
    var showsModel: Bool { mode == .night ? tuning.source != .live : mode == .map || history }

    mutating func spectrumPreset() {
        let defaults = Tuning()
        tuning.source = .blend
        tuning.palette = .spectrum
        tuning.warm = defaults.warm; tuning.cool = defaults.cool
        tuning.gridMix = defaults.gridMix; tuning.gridPitch = defaults.gridPitch
        tuning.steps = true
        tuning.nightStyle = .wire; style = .wire
        tuning.liveOpacity = defaults.liveOpacity; tuning.modelOpacity = defaults.modelOpacity
        tuning.liveGain = defaults.liveGain; tuning.modelGain = defaults.modelGain
        tuning.saturation = defaults.saturation; tuning.cameraRelief = defaults.cameraRelief
        tuning.nearHighlight = defaults.nearHighlight; tuning.fading = defaults.fading
        tuning.modelWeight = defaults.modelWeight; tuning.seam = defaults.seam
        tuning.smoothing = defaults.smoothing
        lineWidth = 1; brightness = 1; glow = 0.24; camera = 0.18
    }

    mutating func restoreDisplayDefaults() {
        let defaults = Options()
        tuning = Tuning()
        style = mode == .scanner ? .points : .wire
        pointTint = defaults.pointTint; wireTint = defaults.wireTint
        pointSize = defaults.pointSize; density = defaults.density
        lineWidth = defaults.lineWidth; complexity = defaults.complexity
        brightness = defaults.brightness; glow = defaults.glow; camera = 0
        displayRange = defaults.displayRange; scanRange = defaults.scanRange
        nearLimit = defaults.nearLimit; sweep = defaults.sweep
        quality = defaults.quality; speed = defaults.speed
    }
    var mode = Mode.night
    var style = Style.wire
    var pointTint = Tint.mint, wireTint = Tint.mint
    var pointSize: Float = 4, density: Float = 1, lineWidth: Float = 1, complexity: Float = 1
    var brightness: Float = 1, glow: Float = 0.24, displayRange: Float = 6, scanRange: Float = 5
    var speed: Float = 1, retention: Float = 0, camera: Float = 0
    // A timeout and evidence from a rescan are independent policies.
    // Zero has always meant no expiration in saved preferences.
    private var lastDuration: Float?
    private var nightChanges: Bool?
    private var capacity: Int?
    static let minPoints = 240_000, maxPoints = 1_920_000
    static let durations: [Float] = [0,30,60,120,300,600,1800,3600,7200,14400,28800,86400]
    var pointBudget: Int {
        get { min(Self.maxPoints,max(Self.minPoints,capacity ?? 960_000)) }
        set { capacity = min(Self.maxPoints,max(Self.minPoints,newValue)) }
    }
    var permanent: Bool {
        get { retention == 0 }
        set {
            if newValue && retention > 0 { lastDuration = retention }
            retention = newValue ? 0 : lastDuration ?? 600
        }
    }
    var updateNightObjects: Bool {
        get { nightChanges ?? true }
        set { nightChanges = newValue }
    }
    static func durationLabel(_ seconds:Float) -> String {
        if seconds == 0 { return "永久" }
        if seconds < 60 { return "\(Int(seconds)) 秒" }
        if seconds < 3600 { return "\(Int(seconds/60)) 分钟" }
        return "\(Int(seconds/3600)) 小时"
    }
    var sweep = Sweep.radial, quality = Quality.auto
    var memory = true, history = true, record = true, showPath = true, paused = false
    var hud: Set<HUD> = [.overlap,.cross,.distance,.mode,.tracking,.count,.mini,.travel]
    var directDepth = false
    private var frontDepth: Bool?
    private var closeRange: Float?
    var front: Bool { frontDepth == true }
    var source: DepthSource {
        get { front ? .trueDepth : directDepth ? .lidar : .automatic }
        set {
            frontDepth = newValue == .trueDepth
            directDepth = newValue != .automatic
        }
    }
    var nearLimit: Float {
        get { closeRange ?? 0.65 }
        set { closeRange = min(1.0,max(0.25,newValue)) }
    }
    var captureLimit: Float { front ? nearLimit : scanRange }
    var visibleLimit: Float { front ? nearLimit : displayRange }
    // Optional backing keeps preferences written by earlier builds decodable.
    private var replaceOnRescan: Bool?
    var updateMovedObjects: Bool {
        get { replaceOnRescan ?? true }
        set { replaceOnRescan = newValue }
    }
}
struct Stats {
    var depthCheck = "", recovery = ""
    var resumeAR = false
    var inertialCapture = false
    var depthHz = 0, depthSize = "", inertialStatus = "等待运动数据"
    var singleFrame = false
    var space = false, needsAlignment = false, walking = false
    var autoAligning = false
    var spacePoints = 0, canPromoteMap = false
    var exposureStatus = "等待测光", gpsStatus = "未启用", trackingDetail = "等待传感器"
    var motionStatus = "等待姿态", matchStatus = "等待历史地图"
    var availableMB = 0, recycledPoints = 0
    var memoryPoints = 0, memorySpacing: Float = 0
    var capacityReached = false
    var modelFaces = 0, renderedFaces = 0, liveFaces = 0
    var overlap: Float?
    var guideText = ""
    var ruler = ""
    var guideBearing: Float?
    var distance: Float?, pitch: Float = 0, roll: Float = 0, heading: Float = 0
    var fps = 0, count = 0
    var tracking = "初始化", quality: Float = 0, reliable = false, sensor = "LiDAR"
    var travel: Float = 0, fromStart: Float = 0
    var path: [SIMD3<Float>] = [], position = SIMD3<Float>.zero
    var warning = "", notice = "", scanning = false, firstPerson = false
    var extent = "", busy = false
}
enum Action {
    case calibrateMotion
    case keepSpace(DepthSource), addToSpace, align, cancelAlignment(UUID)
    case acceptAlignment(UUID, simd_float4x4, Float, Float), walk
    case closeUp, measure, clearMeasure, guide, scanStart, scanEnd, undo, clear, erase, resetPath, resetAll, retry
    case rotate(CGSize), pan(CGSize), zoom(CGFloat), top, firstPerson, fit
    case list, save(String), load(URL), export
}
class Dashboard: ObservableObject {
    @Published var options = Options()
    @Published var stats = Stats()
    @Published var projects: [URL] = []
    @Published var share: [URL] = []
    @Published var alignment: AlignmentInput?
    var command: (Action) -> Void = { _ in }
}

struct AlignmentInput: Identifiable {
    let id: UUID
    let reference: [SIMD3<Float>]
    let measured: [SIMD3<Float>]
    let orientationAngle: Float
}
