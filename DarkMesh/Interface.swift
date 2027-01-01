import AVFoundation
import SwiftUI
import UIKit

private let phosphor = Color(red: 0.31, green: 1, blue: 0.80)
private let amber = Color(red: 1, green: 0.76, blue: 0.34)
private let instrument = Font.system(size: 11, weight: .medium, design: .monospaced)

private extension View {
    func panel(_ radius: CGFloat = 14) -> some View {
        background(.black.opacity(0.82), in: RoundedRectangle(cornerRadius: radius))
            .overlay(RoundedRectangle(cornerRadius: radius).stroke(.white.opacity(0.18), lineWidth: 0.6))
    }
}

private struct Glyph: View {
    let icon: String
    let label: String
    var active = false
    var body: some View {
        Image(systemName: icon).font(.system(size: 17, weight: .medium))
            .foregroundStyle(active ? phosphor : .white)
            .frame(width: 44, height: 44).contentShape(Rectangle())
            .accessibilityLabel(label)
    }
}

private struct Sight: View {
    let distance: Float?
    let cross: Bool
    let level: Bool
    let roll: Double
    let closeUp: Bool

    var body: some View {
        ZStack {
            if level {
                HStack(spacing: 66) {
                    ForEach(0..<2) { _ in Rectangle().frame(width: 42, height: 1) }
                }.foregroundStyle(phosphor.opacity(0.7)).rotationEffect(.degrees(-roll))
            }
            if cross {
                ForEach(0..<4) { index in
                    Capsule().frame(width: 1.5, height: 9)
                        .offset(y: -14).rotationEffect(.degrees(Double(index) * 90))
                }
                Circle().frame(width: 3, height: 3)
            }
            if let d = distance {
                Text(d.isFinite && d > 0
                    ? (closeUp ? String(format:"%.1f cm", d*100) : String(format: "%.2f m", d))
                    : (closeUp ? "— cm" : "— m"))
                    .font(.system(size: 14, weight: .semibold, design: .monospaced))
                    .foregroundStyle(d > 0 && d < 0.55 ? amber : .white)
                    .padding(.horizontal, 9).padding(.vertical, 4)
                    .background(.black.opacity(0.74), in: Capsule())
                    .offset(y: 42)
            }
        }
        .foregroundStyle(phosphor).shadow(color: .black, radius: 2)
        .allowsHitTesting(false).accessibilityHidden(true)
    }
}

private struct ActivityView: UIViewControllerRepresentable {
    let files: [URL]
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: files, applicationActivities: nil)
    }
    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}

private struct RouteInset: View {
    let stats: Stats
    let showPath: Bool

    var body: some View {
        Canvas { context, size in
            let r = size.width / 2
            let center = CGPoint(x: r, y: r)
            let scale = r / 5
            func plot(_ p: SIMD3<Float>) -> CGPoint {
                let v = p - stats.position
                return CGPoint(x: r + CGFloat(v.x) * scale, y: r + CGFloat(v.z) * scale)
            }
            let ring = Path(ellipseIn: CGRect(origin: .zero, size: size))
            context.fill(ring, with: .color(.black.opacity(0.76)))
            context.clip(to: ring)
            context.stroke(ring, with: .color(.white.opacity(0.52)), lineWidth: 1.5)
            context.stroke(Path(ellipseIn: CGRect(x: r / 2, y: r / 2, width: r, height: r)),
                           with: .color(.white.opacity(0.24)), style: StrokeStyle(lineWidth: 1, dash: [2, 4]))
            if showPath {
                var line = Path()
                var move = true
                for p in stats.path {
                    guard p.x.isFinite && p.z.isFinite else { move = true; continue }
                    if move { line.move(to: plot(p)) } else { line.addLine(to: plot(p)) }
                    move = false
                }
                context.stroke(line, with: .color(amber), lineWidth: 1.8)
                if let start = stats.path.first, start.x.isFinite {
                    let origin = plot(start)
                    context.fill(Path(ellipseIn: CGRect(x: origin.x-3, y: origin.y-3, width: 6, height: 6)), with: .color(amber))
                }
            }
            context.translateBy(x: center.x, y: center.y)
            context.rotate(by: .degrees(Double(stats.heading)))
            var arrow = Path()
            arrow.move(to: CGPoint(x: 0, y: -10))
            arrow.addLine(to: CGPoint(x: 6, y: 7))
            arrow.addLine(to: CGPoint(x: 0, y: 4))
            arrow.addLine(to: CGPoint(x: -6, y: 7))
            arrow.closeSubpath()
            context.fill(arrow, with: .color(stats.reliable ? phosphor : .gray))
        }
        .frame(width: 78, height: 78)
        .overlay(alignment: .bottom) {
            Text("5 m").font(.system(size: 9, design: .monospaced)).padding(.bottom, 4)
        }
        .accessibilityLabel("轨迹小地图，半径五米")
    }
}

private struct MapGestures: View {
    var panning: Bool
    var send: (Action) -> Void
    @State private var offset = CGSize.zero
    @State private var zoom: CGFloat = 1
    @GestureState private var dragging = false
    @GestureState private var pinching = false

    var body: some View {
        Color.clear.contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 2)
                .updating($dragging) { _, state, _ in state = true }
                .onChanged { event in
                    let size = event.translation
                    let delta = CGSize(width: size.width - offset.width, height: size.height - offset.height)
                    if !pinching { send(panning ? .pan(delta) : .rotate(delta)) }
                    offset = size
                })
            .simultaneousGesture(MagnifyGesture()
                .updating($pinching) { _, state, _ in state = true }
                .onChanged { event in
                    send(.zoom(event.magnification / zoom))
                    zoom = event.magnification
                })
            .onChange(of: dragging) { if !dragging { offset = .zero } }
            .onChange(of: pinching) { if !pinching { zoom = 1 } }
            .onTapGesture(count: 2) { send(.fit) }
            .accessibilityHidden(true)
    }
}

private struct Shutter: View {
    let scanning: Bool
    var send: (Action) -> Void
    @GestureState private var pressed = false
    @State private var active = false

    private func end() {
        guard active else { return }
        active = false
        send(.scanEnd)
    }

    var body: some View {
        ZStack {
            Circle().fill(.black)
            Circle().strokeBorder(phosphor, lineWidth: 2)
            Circle().fill(phosphor.opacity(active || scanning ? 0.48 : 0.14)).padding(5)
            Image(systemName: "viewfinder.circle").font(.system(size: 32, weight: .light))
                .foregroundStyle(phosphor)
        }
        .frame(width: 64, height: 64).contentShape(Circle())
        .gesture(DragGesture(minimumDistance: 0)
            .updating($pressed) { _, state, _ in state = true }
            .onChanged { _ in
                if !active { active = true; send(.scanStart) }
            }
            .onEnded { _ in end() })
        .onChange(of: pressed) { if !pressed { end() } }
        .onDisappear { end() }
        .accessibilityElement().accessibilityLabel("扫描，长按连续采集")
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { send(.scanStart); send(.scanEnd) }
    }
}

private enum Panel: String, Identifiable {
    case settings = "设备设置", projects = "扫描项目", layers = "图层及空间管理"
    var id: String { rawValue }
}

private enum Confirm: String, Identifiable {
    case clear = "清空扫描结果", erase = "清除准星周围 0.5 米", resetPath = "重置轨迹", resetAll = "重建坐标系并清空项目"
    var id: String { rawValue }
    var action: Action {
        switch self {
        case .clear: return .clear
        case .erase: return .erase
        case .resetPath: return .resetPath
        case .resetAll: return .resetAll
        }
    }
}

private enum LayerTask {
    case tune
    case run(Action)
    case ask(Confirm)
}

struct Interface: View {
    @State private var pendingLayerTask: LayerTask?
    @ObservedObject var model: Dashboard
    @State private var sheet: Panel?
    @State private var confirm: Confirm?
    @State private var panning = false
    @State private var tuning = false
    private var o: Options { model.options }
    private var s: Stats { model.stats }
    private var inMap: Bool { o.mode == .map }
    private var scanning: Bool { o.mode == .scanner }
    private var send: (Action) -> Void { model.command }
    private func has(_ item: HUD) -> Bool { o.hud.contains(item) }

    var body: some View {
        ZStack {
            if inMap && !s.firstPerson {
                MapGestures(panning: panning, send: send).ignoresSafeArea()
            } else {
                Sight(distance: has(.distance) ? s.distance ?? .nan : nil, cross: has(.cross),
                      level: has(.level), roll: Double(s.roll), closeUp:o.front)
                    .frame(maxWidth: .infinity, maxHeight: .infinity).ignoresSafeArea()
            }
            GeometryReader { proxy in
                let compact = proxy.size.width > proxy.size.height
                VStack(spacing: 6) {
                    header
                    HStack(alignment: .top) {
                        readings
                        Spacer(minLength: 8)
                        if has(.mini) && !inMap && !o.front {
                            Button { choose(.map) } label: {
                                RouteInset(stats: s, showPath: o.showPath)
                            }
                        }
                    }
                    Spacer(minLength: 0)
                }
                VStack(spacing: 7) {
                    Spacer(minLength: 0)
                    if tuning {
                        LiveControls(options:$model.options) { tuning = false }
                    } else {
                    feedback
                    if compact {
                        HStack(spacing: 12) {
                            modes
                            if o.mode != .night { actionBar }
                        }
                    } else {
                        if o.mode != .night { actionBar }
                        modes
                    }
                    }
                }.frame(maxWidth: .infinity)
            }
            .padding(.horizontal, 14).padding(.vertical, 6)
        }
        .buttonStyle(.plain).foregroundStyle(.white).tint(phosphor)
        .fullScreenCover(item: $model.alignment) { input in
            AlignmentView(input: input) { transform, rms, overlap in
                send(.acceptAlignment(input.id, transform, rms, overlap))
            }
            .onDisappear { send(.cancelAlignment(input.id)) }
        }
        .sheet(item: $sheet, onDismiss: finishPanel) { panel in
            ControlPanel(model: model, panel: panel) { task in
                pendingLayerTask = task
                sheet = nil
            }
            .preferredColorScheme(.dark).tint(phosphor)
            .presentationContentInteraction(.scrolls)
        }
        .sheet(isPresented: Binding(get: { !model.share.isEmpty && sheet == nil }, set: {
            if !$0 { model.share = [] }
        })) { ActivityView(files: model.share) }
        .confirmationDialog("操作无法撤销", isPresented: Binding(
            get: { confirm != nil }, set: { if !$0 { confirm = nil } }
        ), titleVisibility: .visible, presenting: confirm) { item in
            Button(item.rawValue, role: .destructive) { send(item.action) }
            Button("取消", role: .cancel) {}
        }
    }

    // Wait for the sheet to close before presenting a confirmation or alignment.
    private func finishPanel() {
        guard let task = pendingLayerTask else { return }
        pendingLayerTask = nil
        switch task {
        case .tune: tuning = true
        case .run(let action): send(action)
        case .ask(let item): confirm = item
        }
    }

    private var header: some View {
        HStack(spacing: 6) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Image(systemName: "scope").foregroundStyle(phosphor)
                    Text("DARKMESH").tracking(1.8)
                    if has(.mode) { Text(o.mode.rawValue).foregroundStyle(phosphor) }
                }.font(.system(size: 13, weight: .bold, design: .monospaced))
                if has(.tracking) || !s.reliable || has(.quality) {
                    HStack(spacing: 5) {
                        Circle().frame(width: 6, height: 6)
                        if has(.tracking) || !s.reliable { Text(s.tracking) }
                        if has(.quality) { Text(String(format: "%.0f%%", s.quality * 100)) }
                    }.font(instrument).foregroundStyle(s.reliable ? phosphor : amber)
                }
            }.lineLimit(1).minimumScaleFactor(0.72).shadow(color: .black, radius: 2)
            Spacer(minLength: 0)
            HStack(spacing: 0) {
                Button { sheet = .layers } label: {
                    Glyph(icon: "square.3.layers.3d", label: Panel.layers.rawValue)
                }.accessibilityIdentifier("openLayers")
                Button { model.options.showPath.toggle() } label: {
                    Glyph(icon: "point.topleft.down.to.point.bottomright.curvepath", label: "轨迹", active: o.showPath)
                }
                Button { sheet = .projects } label: { Glyph(icon: "folder", label: "项目") }
                Button { sheet = .settings } label: { Glyph(icon: "slider.horizontal.3", label: "设置") }
            }.panel()
        }
    }

    private var readings: some View {
        VStack(alignment: .leading, spacing: 4) {
            if s.singleFrame {
                Text("单帧预览 · 可加入空间").foregroundStyle(amber)
            } else if o.front {
                Text(String(format:"前置 TrueDepth · ≤ %.0f cm",o.nearLimit*100)).foregroundStyle(phosphor)
            } else if has(.sensor) { Text(s.sensor) }
            if o.navigation.showDiagnostics && !s.singleFrame {
                Text("\(o.navigation.policy.rawValue) · \(s.trackingDetail)")
                if !s.depthCheck.isEmpty { Text(s.depthCheck) }
                if o.navigation.acceleration && o.navigation.policy != .visual { Text(s.inertialStatus) }
                Text(s.exposureStatus)
                if o.navigation.matchMap { Text(s.matchStatus) }
                if o.navigation.usesGPS { Text(s.gpsStatus) }
            }
            if (s.space || s.walking) && !s.singleFrame {
                Text(s.walking ? "自由漫游 · 虚拟视角" : s.autoAligning ? "自动匹配 · 请对准已扫区域" : s.needsAlignment ? "空间待对齐" : s.firstPerson ? "相机漫游" : "共享空间")
                    .foregroundStyle(s.needsAlignment ? amber : phosphor)
            }
            if !s.reliable && !inMap && !s.path.isEmpty && !has(.travel) { Text("定位不稳 · 路径暂停").foregroundStyle(amber) }
            if has(.count) || has(.fps) {
                HStack(spacing: 9) {
                    if has(.count) { Text("\(s.count) PTS") }
                    if has(.fps) { Text("\(s.fps) FPS · 深度 \(s.depthHz) Hz") }
                }
            }
            if o.mode == .night && has(.mode) {
                Text(!s.reliable && !s.singleFrame ? "实时深度" : o.tuning.source.rawValue).foregroundStyle(phosphor)
            }
            if scanning && has(.mode) {
                Text(o.updateMovedObjects ? "复扫更新" : "保留历史").foregroundStyle(phosphor)
            }
            if scanning && has(.overlap), let fraction = s.overlap {
                Text(String(format:"视野重合 %.0f%%",fraction*100)).foregroundStyle(phosphor)
            }
            if has(.range) && !o.front { Text(String(format: "扫描 %.1f m", o.scanRange)) }
            if has(.travel) && !o.front {
                Text(String(format: "路径 %.1f  起点 %.1f m", s.travel, s.fromStart)).foregroundStyle(amber)
                if !s.reliable && !s.path.isEmpty { Text("定位不稳 · 轨迹可能中断").foregroundStyle(amber) }
            }
            HStack(spacing: 7) {
                if has(.heading) { Text(String(format: "向 %.0f°", s.heading)) }
                if has(.pitch) { Text(String(format: "仰 %.0f°", s.pitch)) }
                if has(.roll) { Text(String(format: "滚 %.0f°", s.roll)) }
            }
            if inMap { Text(s.extent); Text("空白区域未知").foregroundStyle(amber) }
        }.font(instrument).shadow(color: .black, radius: 2).allowsHitTesting(false)
    }

    @ViewBuilder private var feedback: some View {
        if !s.ruler.isEmpty {
            HStack(spacing:0) {
                Button { send(.measure) } label: {
                    Label(s.ruler,systemImage:"ruler").font(.caption.bold()).padding(.leading,12).frame(height:44)
                }.disabled(inMap)
                Button { send(.clearMeasure) } label: { Glyph(icon:"xmark.circle",label:"清除测量") }
            }.foregroundStyle(.cyan).panel()
        }
        if !s.guideText.isEmpty {
            Button { send(.guide) } label: {
                HStack(spacing: 8) {
                    if let angle = s.guideBearing {
                        Image(systemName:"arrow.up").rotationEffect(.degrees(Double(angle)))
                    }
                    VStack(alignment:.leading,spacing:2) {
                        Text(s.guideText).font(.caption.bold())
                        Text("仅指示历史轨迹 · 请确认前方安全").font(.system(size:10))
                    }
                    Image(systemName:"xmark.circle")
                }.foregroundStyle(amber).padding(9).panel()
            }
        }
        if s.singleFrame || (inMap && s.canPromoteMap && !s.walking && !s.firstPerson) {
            Button { send(.addToSpace) } label: {
                Label("加入空间", systemImage:"square.stack.3d.up.fill")
                    .font(.subheadline.bold()).foregroundStyle(.black)
                    .padding(.horizontal,20).frame(height:44).background(phosphor,in:Capsule())
            }
        } else if s.needsAlignment && !s.walking {
            Button { send(.align) } label: {
                Label(s.autoAligning ? "改用手动对齐" : "三点对齐并补扫",systemImage:"scope")
                    .font(.subheadline.bold()).foregroundStyle(.black)
                    .padding(.horizontal,18).frame(height:44).background(phosphor,in:Capsule())
            }
        }
        if o.front && o.mode == .night && !s.needsAlignment {
            Button { send(.closeUp) } label: {
                Label("单帧精扫",systemImage:"camera.metering.center.weighted")
                    .font(.subheadline.bold()).foregroundStyle(.black)
                    .padding(.horizontal,20).frame(height:44).background(phosphor,in:Capsule())
            }.disabled(s.busy)
        }
        if s.busy { ProgressView().tint(phosphor) }
        if !s.warning.isEmpty {
            let denied = AVCaptureDevice.authorizationStatus(for: .video) == .denied
            Button {
                if denied, let url = URL(string: UIApplication.openSettingsURLString) {
                    UIApplication.shared.open(url)
                } else {
                    send(.retry)
                }
            } label: {
                HStack { Text(s.warning); Image(systemName: denied ? "gearshape" : "arrow.clockwise") }
                    .font(.caption).foregroundStyle(amber).padding(10).panel()
            }
        } else if s.resumeAR && o.navigation.policy == .geometry && !inMap {
            Button {
                model.options.navigation.policy = .hybrid
            } label: {
                Label("视觉追踪可用 · 切回自动融合",systemImage:"viewfinder")
                    .font(.caption).foregroundStyle(amber).padding(10).panel()
            }
        } else if !s.recovery.isEmpty && !inMap && !s.singleFrame && s.notice.isEmpty {
            Label(s.recovery,systemImage:"viewfinder")
                .font(.caption).foregroundStyle(amber).padding(9).panel()
        } else if o.mode == .night && o.tuning.source == .model && !s.reliable && !s.inertialCapture {
            Text("历史对齐后自动切回模型").font(.caption).foregroundStyle(amber).padding(8).panel()
        } else if s.capacityReached && s.notice.isEmpty {
            Text("容量已满 · 保留旧地图，调高容量后补扫").font(.caption).foregroundStyle(amber).padding(8).panel()
        } else if !s.notice.isEmpty || scanning {
            Text(!s.notice.isEmpty ? s.notice : o.paused ? "已暂停" : s.scanning ? "采集中" : "轻触扫描 · 长按连续采集")
                .font(.caption).foregroundStyle(phosphor).shadow(color: .black, radius: 2)
        } else if inMap && s.firstPerson && s.space {
            Text(s.scanning ? "正在补扫" : "相机漫游 · 轻触补扫，长按连续采集")
                .font(.caption).foregroundStyle(phosphor).shadow(color:.black,radius:2)
        } else if inMap && !s.firstPerson {
            Text(s.walking ? "拖动转向 · 捏合前进后退" : panning ? "拖动平移 · 双指缩放" : "拖动旋转 · 双指缩放")
                .font(.caption).foregroundStyle(.secondary).shadow(color: .black, radius: 2)
        }
    }

    @ViewBuilder private var actionBar: some View {
        if scanning {
            HStack(spacing: 16) {
                Button { send(.undo) } label: { Glyph(icon: "arrow.uturn.backward", label: "撤销上次扫描").panel(22) }
                if o.paused {
                    Button { model.options.paused = false } label: {
                        Glyph(icon: "play.fill", label: "继续扫描", active: true).frame(width: 64, height: 64).panel(32)
                    }
                    Button { confirm = .clear } label: { Glyph(icon: "trash", label: "清空扫描").panel(22) }
                } else {
                    Shutter(scanning: s.scanning, send: send)
                    Button { model.options.paused = true } label: {
                        Glyph(icon: "pause", label: "暂停").panel(22)
                    }
                }
            }
        } else if inMap && s.firstPerson && s.space {
            HStack(spacing: 10) {
                Button { send(.firstPerson) } label: { Glyph(icon:"map",label:"返回全图") }
                Button { model.options.camera = o.camera > 0 ? 0 : 0.65 } label: {
                    Glyph(icon:"camera",label:"相机实景叠加",active:o.camera > 0)
                }
                Shutter(scanning:s.scanning,send:send)
                Button { send(.undo) } label: { Glyph(icon:"arrow.uturn.backward",label:"撤销补扫") }
                Button { send(.align) } label: { Glyph(icon:"scope",label:"重新对齐") }
            }.panel()
        } else if inMap {
            HStack(spacing: 4) {
                Button { panning.toggle() } label: {
                    Glyph(icon: panning ? "hand.draw" : "rotate.3d", label: "平移或旋转", active: panning)
                }
                Button { send(.top) } label: { Glyph(icon: "square.grid.3x3", label: "俯视") }
                Button { panning = false; send(.walk) } label: {
                    Glyph(icon:"figure.walk",label:"自由漫游",active:s.walking)
                }
                if !s.singleFrame {
                    Button { send(.firstPerson) } label: { Glyph(icon: "eye", label: "第一人称", active: s.firstPerson) }
                }
                Button { send(.fit) } label: { Glyph(icon: "viewfinder", label: "查看全图") }
            }.panel()
        }
    }

    private func choose(_ mode: Mode) {
        guard mode != o.mode else { return }
        model.options.choose(mode)
        panning = false
    }

    private var modes: some View {
        HStack(spacing: 2) {
            ForEach(Mode.allCases, id: \.self) { mode in
                let selected = mode == o.mode
                Button { choose(mode) } label: {
                    HStack(spacing: 6) {
                        Image(systemName: mode == .night ? "moon" : mode == .scanner ? "viewfinder" : "map")
                        Text(mode.rawValue)
                    }.font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(selected ? .black : .white)
                    .frame(maxWidth: .infinity, minHeight: 43)
                    .background(selected ? phosphor : .clear, in: RoundedRectangle(cornerRadius: 10))
                    .contentShape(Rectangle())
                }.accessibilityAddTraits(selected ? .isSelected : [])
            }
        }.padding(4).panel().frame(maxWidth: 338)
    }
}

private struct ControlPanel: View {
    @ObservedObject var model: Dashboard
    let panel: Panel
    let selectLayer: (LayerTask) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var switching = false
    @State private var pendingSource = DepthSource.automatic
    @State private var opening: URL?

    var body: some View {
        NavigationStack {
            Form {
                switch panel {
                case .layers: layers
                case .settings: settings
                case .projects: projects
                }
            }
            .navigationTitle(panel.rawValue).navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } }
            }
        }
        .onAppear { if panel == .projects { model.command(.list) } }
        .alert("切换深度相机", isPresented: $switching) {
            Button("保留空间并切换") {
                model.command(.keepSpace(pendingSource))
                dismiss()
            }
            Button("切换并重置", role: .destructive) {
                var options = model.options
                options.source = pendingSource
                options.mode = .night
                options.paused = false
                options.style = pendingSource == .trueDepth ? .points : .wire
                model.options = options
                dismiss()
            }
            Button("取消", role: .cancel) {}
        } message: { Text("保留空间会优先使用主动扫描地图，若为空则使用夜视记忆。切换后自动匹配同一区域。保持手机稳定，匹配成功即可补扫。选择重置会清除未保存数据。") }
        .alert("加载后将替换当前地图与路径", isPresented: Binding(
            get: { opening != nil }, set: { if !$0 { opening = nil } }
        ), presenting: opening) { url in
            Button("加载", role: .destructive) { dismiss(); model.command(.load(url)) }
            Button("取消", role: .cancel) {}
        } message: { url in Text(url.deletingPathExtension().lastPathComponent) }
    }

    @ViewBuilder private var layers: some View {
        let options = model.options
        let stats = model.stats
        let inMap = options.mode == .map
        let scanning = options.mode == .scanner
        Section("显示方式") {
            Picker("显示方式", selection: $model.options.chosenStyle) {
                ForEach(Style.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }.pickerStyle(.segmented)
            if options.mode == .night {
                SourcePicker(options:$model.options)
                PalettePicker(options:$model.options)
                Button { model.options.spectrumPreset() } label: {
                    Label("光谱线框 · 低亮实景",systemImage:"rainbow")
                }.accessibilityIdentifier("spectrumPreset")
            } else if scanning {
                Toggle("显示已扫描模型", isOn:$model.options.history)
                Toggle("手机实时取景", isOn:$model.options.tuning.scannerPreview)
            }
            Button { selectLayer(.tune) } label: { Label("边看边调", systemImage:"slider.horizontal.2.square") }
            NavigationLink("高级调节") { VisionSettings(model:model) }
            if options.mode == .night || stats.firstPerson {
            Toggle("相机实景叠加", isOn: Binding(
                get: { model.options.camera > 0 }, set: { model.options.camera = $0 ? 0.65 : 0 }
            ))
            }
            if scanning || (stats.firstPerson && stats.space) {
                Toggle("复扫更新旧物体", isOn: $model.options.updateMovedObjects)
            }
        }
        Section("扫描与测量") {
            Button { selectLayer(.run(.keepSpace(options.front ? .automatic : .trueDepth))) } label: {
                Label(options.front ? "切至后置 · 自动对齐" : "切至前置 · 自动对齐", systemImage:"camera.rotate")
            }
            if !stats.singleFrame && (stats.space || scanning || inMap) {
                Button { selectLayer(.run(.align)) } label: { Label("三点对齐并补扫", systemImage: "scope") }
            }
            if !inMap {
                Button { selectLayer(.run(.measure)) } label: { Label("两点测量 · 标记准星", systemImage: "ruler") }
            }
            if !stats.ruler.isEmpty { Button("清除测量") { selectLayer(.run(.clearMeasure)) } }
            if !options.front {
                Button { selectLayer(.run(.guide)) } label: {
                    Label(stats.guideText.isEmpty ? "沿轨迹返程" : "结束返程", systemImage: "arrow.uturn.backward.circle")
                }
            }
        }
        Section("空间管理") {
            if !inMap { Button(Confirm.erase.rawValue) { selectLayer(.ask(.erase)) } }
            Button(Confirm.resetPath.rawValue) { selectLayer(.ask(.resetPath)) }
            if !stats.singleFrame {
                Button(Confirm.clear.rawValue, role: .destructive) { selectLayer(.ask(.clear)) }
            }
            Button(Confirm.resetAll.rawValue, role: .destructive) { selectLayer(.ask(.resetAll)) }
                .accessibilityIdentifier("resetSpace")
        }
    }

    @ViewBuilder private var projects: some View {
        Section {
            if model.stats.singleFrame {
                Text("此处保存单帧模型。需要连续建模时，请先回到预览并点「加入空间」。").font(.caption)
            } else if model.stats.space {
                Text("共享空间 · \(model.stats.spacePoints) 点").foregroundStyle(phosphor)
            }
            TextField("项目名称", text: $name)
            Button { dismiss(); model.command(.save(name)) } label: { Label("保存空间副本", systemImage: "square.and.arrow.down") }
            Button { dismiss(); model.command(.export) } label: { Label("导出点云、网格与路径", systemImage: "square.and.arrow.up") }
        } header: { Text("当前项目 · \(model.stats.count) 点") }
          footer: { Text("项目保存在本机。导出的几何和路径可能暴露室内布局，请谨慎分享。") }
          .disabled(model.stats.busy)
        Section("本机项目") {
            if model.projects.isEmpty {
                Text("尚未保存项目").foregroundStyle(.secondary)
            }
            ForEach(model.projects, id: \.self) { url in
                HStack {
                    Button { opening = url } label: {
                        Label(url.deletingPathExtension().lastPathComponent, systemImage: "cube")
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }.buttonStyle(.borderless)
                    ShareLink(item: url) { Image(systemName: "square.and.arrow.up") }.buttonStyle(.borderless)
                }
            }
        }.disabled(model.stats.busy)
    }

    private func slider(_ name: String, _ binding: Binding<Float>, _ range: ClosedRange<Float>, _ units: String = "") -> some View {
        VStack(spacing: 2) {
            HStack {
                Text(name)
                Spacer()
                Text(String(format: "%.2f", binding.wrappedValue) + units).monospacedDigit().foregroundStyle(.secondary)
            }
            Slider(value: binding, in: range, step: 0.05).accessibilityLabel(name)
        }
    }

    private func select<T: RawRepresentable & CaseIterable & Hashable>(_ title: String, _ value: Binding<T>) -> some View where T.RawValue == String {
        Picker(title, selection: value) {
            ForEach(Array(T.allCases), id: \.self) { item in
                Text(item.rawValue).tag(item)
            }
        }
    }

    private var hud: some View {
        Form {
            ForEach(HUD.allCases, id: \.self) { item in
                Toggle(item.rawValue, isOn: Binding(get: { model.options.hud.contains(item) }, set: { enabled in
                    if enabled { model.options.hud.insert(item) }
                    else { model.options.hud.remove(item) }
                }))
            }
        }.navigationTitle("抬头显示")
    }

    @ViewBuilder private var settings: some View {
        Section {
            NavigationLink("高级调节") { VisionSettings(model:model) }
            NavigationLink("定位与极暗环境") { PositioningView(model:model) }
            NavigationLink("抬头显示") { hud }
            select("性能偏好", $model.options.quality)
            Picker("深度相机", selection: Binding(
                get: { model.options.source }, set: { source in
                    if source != model.options.source { pendingSource = source; switching = true }
                }
            )) {
                ForEach(DepthSource.allCases,id: \.self) { source in Text(source.rawValue).tag(source) }
            }
            if model.options.front {
                slider("前置精扫距离", $model.options.nearLimit, 0.25...1, " m")
            }
        } footer: {
            Text(model.options.front
                 ? "物体朝向屏幕上方的前置镜头。建议先试 20–50 cm。在夜视中点单帧精扫，或切到扫描进行多角度融合。建图只使用深度，不读取 Face ID 身份信息。"
                 : "默认使用 ARKit。极暗时可尝试直连。选择前置 TrueDepth 可精扫小物体。空白区域代表未知，请勿依赖本应用判断通行安全。")
        }
        WatchNetworkSettings()
        Section("空间与路径") {
            if model.options.tuning.source == .model {
                Label("仅模型 · 未对齐时显示实时深度",systemImage:"arrow.triangle.2.circlepath")
                    .font(.footnote).foregroundStyle(.secondary)
            } else { Toggle("空间记忆", isOn: $model.options.memory) }
            Toggle("扫描显示已采集模型", isOn: $model.options.history)
            Picker("记忆保留", selection: $model.options.retention) {
                ForEach(Options.durations,id:\.self) { Text(Options.durationLabel($0)).tag($0) }
            }
            if !model.options.front {
                Toggle("记录路径", isOn: $model.options.record)
                Toggle("显示路径", isOn: $model.options.showPath)
                Button(model.stats.guideText.isEmpty ? "沿轨迹返程" : "结束返程") {
                    model.command(.guide)
                    dismiss()
                }
            }
        }
        Section {
            Toggle("复扫更新旧物体", isOn: $model.options.updateMovedObjects)
        } header: {
            Text("主动扫描")
        } footer: {
            Text(model.options.updateMovedObjects
                 ? "复扫更新 · 当新扫描测到旧物体后方的表面时，移除已腾空位置的旧点和网格。被遮挡或没有深度的区域会保留。"
                 : "保留历史 · 新扫描叠加到原地图，物体移动前后的轮廓都会保留。仍遵循记忆时限设置。")
        }
        Section("扫描") {
            select("扫描动画", $model.options.sweep)
            slider("扫描速度", $model.options.speed, 0.25...3, "×")
            if !model.options.front { slider("扫描范围", $model.options.scanRange, 0.5...8, " m") }
        }
        Section("显示") {
            SourcePicker(options:$model.options)
            PalettePicker(options:$model.options)
            select("渲染方式", $model.options.chosenStyle)
            if !model.options.front { slider("显示距离", $model.options.displayRange, 0.5...8, " m") }
            slider("亮度", $model.options.brightness, 0.2...2)
            slider("发光", $model.options.glow, 0...1)
            slider("摄像头混合", $model.options.camera, 0...1)
        }
        Section("点云") {
            select("自选颜色", $model.options.pointTint)
                .onChange(of:model.options.pointTint) { _,_ in
                    if model.options.mode == .night { model.options.tuning.palette = .custom }
                }
            slider("大小", $model.options.pointSize, 1...10)
            slider("密度", $model.options.density, 0.2...1)
        }
        Section("网格") {
            select("自选线框颜色", $model.options.wireTint)
                .onChange(of:model.options.wireTint) { _,_ in
                    if model.options.mode == .night { model.options.tuning.palette = .custom }
                }
            slider("线条粗细", $model.options.lineWidth, 0.5...3)
            slider("采样细节", $model.options.complexity, 0.2...1)
        }
    }
}
