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

struct Options: Codable, Equatable {
    var mode = Mode.night
    var style = Style.wire
    var pointTint = Tint.mint, wireTint = Tint.mint
    var pointSize: Float = 4, density: Float = 1, lineWidth: Float = 1, complexity: Float = 1
    var brightness: Float = 1, glow: Float = 0.5, displayRange: Float = 6, scanRange: Float = 5
    var speed: Float = 1, retention: Float = 0, camera: Float = 0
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
    var singleFrame = false
    var space = false, needsAlignment = false, walking = false
    var autoAligning = false
    var spacePoints = 0, canPromoteMap = false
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
