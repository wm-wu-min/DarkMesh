import SwiftUI

struct SourcePicker: View {
    @Binding var options: Options

    var body: some View {
        Picker("夜视来源",selection:$options.tuning.source) {
            ForEach(NightSource.allCases,id:\.self) { Text($0.rawValue).tag($0) }
        }.pickerStyle(.segmented).accessibilityIdentifier("nightSource")
    }
}

struct PalettePicker: View {
    @Binding var options: Options
    var body: some View {
        Picker("夜视着色",selection:$options.tuning.palette) {
            ForEach(NightPalette.allCases,id:\.self) { Text($0.rawValue).tag($0) }
        }
    }
}

extension Options {
    var chosenStyle: Style {
        get { style }
        set {
            style = newValue
            switch mode {
            case .night: tuning.nightStyle = newValue
            case .scanner: tuning.scanStyle = newValue
            case .map: tuning.mapStyle = newValue
            }
        }
    }

    mutating func choose(_ next:Mode) {
        let preferences = tuning
        if mode == .night { tuning.nightStyle = style }
        switch next {
        case .night: style = tuning.nightStyle
        case .scanner: style = preferences.scanStyle
        case .map: style = preferences.mapStyle ?? style
        }
        mode = next
    }
}

private enum Control: String, CaseIterable {
    case model = "模型不透明度", live = "实时不透明度", balance = "重叠区模型占比"
    case camera = "相机实景", protection = "实景透出", tint = "几何饱和度"
    case modelGain = "模型亮度", liveGain = "实时亮度", faces = "模型面数", smoothing = "实时防抖"
    case brightness = "整体亮度", glow = "发光", near = "近处高亮", fade = "远距衰减"
    case seam = "深度容差", fusion = "模型更新", weight = "融合权重上限", misses = "移除前确认"
    case edge = "跨边连线阈值", hz = "连续扫描", flash = "新点高亮"
    case warm = "近端红色", cool = "远端淡紫", pitch = "网纹间距", lattice = "空间网纹占比"
    case line = "线条粗细", size = "点大小", density = "点密度", detail = "采样细节"

    var path: WritableKeyPath<Options,Float> {
        switch self {
        case .warm: return \.tuning.warm
        case .cool: return \.tuning.cool
        case .pitch: return \.tuning.gridPitch
        case .lattice: return \.tuning.gridMix
        case .model: return \.tuning.modelOpacity
        case .live: return \.tuning.liveOpacity
        case .balance: return \.tuning.modelWeight
        case .camera: return \.camera
        case .protection: return \.tuning.cameraRelief
        case .tint: return \.tuning.saturation
        case .modelGain: return \.tuning.modelGain
        case .liveGain: return \.tuning.liveGain
        case .faces: return \.tuning.faces
        case .smoothing: return \.tuning.smoothing
        case .brightness: return \.brightness
        case .glow: return \.glow
        case .near: return \.tuning.nearHighlight
        case .fade: return \.tuning.fading
        case .seam: return \.tuning.seam
        case .fusion: return \.tuning.fusionHz
        case .weight: return \.tuning.weight
        case .misses: return \.tuning.confirmations
        case .edge: return \.tuning.edge
        case .hz: return \.tuning.scanHz
        case .flash: return \.tuning.flash
        case .line: return \.lineWidth
        case .size: return \.pointSize
        case .density: return \.density
        case .detail: return \.complexity
        }
    }

    var range: ClosedRange<Float> {
        switch self {
        case .warm: return 0.1...1.5
        case .cool: return 1.6...8
        case .pitch: return 0.02...0.18
        case .modelGain,.liveGain: return 0.1...1.6
        case .brightness: return 0.2...2
        case .smoothing: return 0...0.85
        case .faces: return 0.1...1
        case .seam: return 0.005...0.10
        case .fusion: return 1...8
        case .weight: return 1...32
        case .misses: return 2...8
        case .edge: return 0.4...1.2
        case .hz: return 1...10
        case .line: return 0.5...3
        case .size: return 1...10
        case .density,.detail: return 0.2...1
        default: return 0...1
        }
    }

    var step:Float {
        switch self {
        case .seam,.pitch: return 0.005
        case .warm,.cool: return 0.05
        case .weight,.misses,.fusion,.hz: return 1
        case .size,.line: return 0.1
        case .faces,.smoothing,.detail: return 0.05
        default: return 0.01
        }
    }

    func label(_ o: Options) -> String {
        let x = o[keyPath:path]
        switch self {
        case .pitch: return String(format:"%.1f mm",x*(o.front ? 150 : 1000))
        case .warm: return String(format:"%.2f m",o.front ? 0.10 + x*0.08 : x)
        case .cool: return String(format:"%.2f m",x)
        case .seam: return String(format:"%.1f mm",x*(o.front ? 400 : 1000))
        case .fusion,.hz: return "\(Int(x.rounded())) 次/秒"
        case .weight: return "\(Int(x.rounded()))"
        case .misses: return "\(Int(x.rounded())) 次"
        case .size,.line: return String(format:"%.1f px",x)
        default: return "\(Int((x*100).rounded()))%"
        }
    }
}

private struct TuneSlider: View {
    @Binding var options: Options
    let item: Control
    var body: some View {
        VStack(spacing:2) {
            HStack {
                Text(item.rawValue)
                Spacer()
                Text(item.label(options)).font(.system(.subheadline,design:.monospaced)).foregroundStyle(.secondary)
            }
            Slider(value:$options[dynamicMember:item.path],in:item.range,step:item.step)
                .accessibilityLabel(item.rawValue).accessibilityValue(item.label(options))
        }
    }
}

/// In-place tuning keeps the Metal preview visible while the slider moves.
struct LiveControls: View {
    @Binding var options: Options
    let done: () -> Void
    @State private var selected: Control = .balance
    private let mint = Color(red:0.31,green:1,blue:0.80)
    private var items: [Control] {
        var result: [Control] = []
        if options.showsLive && options.showsModel { result.append(.balance) }
        if options.mode == .night {
            if options.tuning.palette == .spectrum { result += options.front ? [.warm] : [.warm,.cool] }
            if options.style == .mixed || options.style == .wire { result += [.pitch,.lattice] }
        }
        if options.showsModel { result += [.model,.modelGain] }
        if options.showsLive { result += [.live,.liveGain,.smoothing] }
        if options.mode != .scanner { result += [.camera,.protection] }
        result += [.tint,.brightness,.glow]
        if options.style != .points { result += [.faces,.line] }
        if options.style == .points || options.style == .mixed { result += [.density,.size] }
        return result
    }

    var body: some View {
        let choice = items.contains(selected) ? selected : items[0]
        VStack(spacing:6) {
            HStack(spacing:8) {
                if options.mode == .night { SourcePicker(options:$options) }
                else { Text("画面微调").bold(); Spacer() }
                Button(action:done) {
                    Image(systemName:"checkmark.circle.fill").font(.title2).foregroundStyle(mint)
                        .frame(width:44,height:44).contentShape(Rectangle())
                }.accessibilityLabel("完成调节")
            }
            ScrollView(.horizontal,showsIndicators:false) {
                HStack(spacing:6) {
                    ForEach(items,id:\.self) { control in
                        Button { selected = control } label: {
                            Text(control.rawValue).font(.caption.weight(.semibold))
                                .foregroundStyle(choice == control ? .black : .white)
                                .padding(.horizontal,11).frame(height:33)
                                .background(choice == control ? mint : .white.opacity(0.12),in:Capsule())
                        }
                    }
                }
            }
            TuneSlider(options:$options,item:choice).id(choice).font(.subheadline)
        }
        .padding(.horizontal,14).padding(.vertical,9)
        .background(.black.opacity(0.94),in:RoundedRectangle(cornerRadius:19))
        .overlay(RoundedRectangle(cornerRadius:19).stroke(mint.opacity(0.33)))
        .frame(maxWidth:440)
    }
}

struct MemorySettings: View {
    @ObservedObject var model: Dashboard
    @State private var pendingBudget: Double?
    @State private var pendingTime: Double?

    private var budget: Binding<Double> {
        Binding(get: { pendingBudget ?? Double(model.options.pointBudget) / 10_000 },
                set: { pendingBudget = $0 })
    }
    private var duration: Binding<Double> {
        Binding(get: { pendingTime ?? Double(Options.durations.firstIndex(of:model.options.retention) ?? 5) },
                set: { pendingTime = $0 })
    }
    private func commitBudget() {
        if let pendingBudget {
            model.options.pointBudget = Int(pendingBudget.rounded())*10_000
            self.pendingBudget = nil
        }
    }
    private func commitTime() {
        if let pendingTime {
            model.options.retention = Options.durations[Int(pendingTime.rounded())]
            self.pendingTime = nil
        }
    }

    var body: some View {
        let amount = Int(budget.wrappedValue.rounded())
        let stats = model.stats
        Section {
            Toggle("永久保留",isOn:$model.options.permanent)
                .accessibilityIdentifier("permanentMemory")
            if !model.options.permanent {
                let label = Options.durationLabel(Options.durations[Int(duration.wrappedValue.rounded())])
                VStack {
                    LabeledContent("保留时长",value:label)
                    Slider(value:duration,in:1...Double(Options.durations.count-1),step:1) { editing in
                        if !editing { commitTime() }
                    }.accessibilityLabel("保留时长").accessibilityValue(label)
                }
            }
            Toggle("不限点数 · 内存不足时滚动清理",isOn:$model.options.dynamicCapacity)
                .accessibilityIdentifier("dynamicBudget")
            if model.options.dynamicCapacity {
                LabeledContent("当前层",value:"\(stats.memoryPoints) 点")
                LabeledContent("应用可用内存估计",value:"\(stats.availableMB) MB")
                LabeledContent("累计回收",value:"\(stats.recycledPoints) 点")
                Text("不受 192 万点限制。内存紧张时会清除最早采集的点及相关面，并释放对应撤销缓存。永久保留仅关闭计时，不能阻止内存回收。").font(.footnote).foregroundStyle(.orange)
            } else {
                VStack(spacing:5) {
                    LabeledContent("每层点云容量",value:"\(amount) 万点")
                    Slider(value:budget,in:24...192,step:12) { editing in
                        if !editing { commitBudget() }
                    }.accessibilityLabel("每层点云容量").accessibilityValue("\(amount) 万点")
                    ProgressView(value:min(1,Double(stats.memoryPoints)/Double(amount*10_000)))
                    HStack {
                        Text("已用 \(stats.memoryPoints) 点")
                        Spacer()
                        Text(String(format:"体素 %.1f mm",stats.memorySpacing*1000))
                    }.font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }
                if stats.memoryPoints > amount*10_000 {
                    Text("低于当前用量，下次写入将合并邻近点，细节无法自动恢复。").foregroundStyle(.orange)
                } else if stats.capacityReached {
                    Text("新区域超出容量，请调高上限后补扫。").foregroundStyle(.orange)
                }
            }
        } header: { Text("空间记忆") } footer: {
            Text(model.options.dynamicCapacity
                 ? "每层仍受 Metal 缓冲区安全上限（700 万点或 2100 万面）约束，接近时也会滚动清理。系统仍可能终止应用。重要扫描请手动保存。"
                 : "永久保留让当前空间不按时间过期。达到容量时合并邻近点以保留整体范围，细节会减少。容量越高，占用内存越多。退出应用前需手动保存项目。")
        }
        .onDisappear { commitBudget(); commitTime() }
        Section {
            Toggle("复扫更新旧物体",isOn:$model.options.updateMovedObjects)
                .accessibilityIdentifier("rescanChanges")
            Toggle("夜视更新旧物体",isOn:$model.options.updateNightObjects)
            TuneSlider(options:$model.options,item:.misses).disabled(!model.options.updateNightObjects)
        } header: { Text("场景变化") } footer: {
            Text("与保留时长无关。复扫时，新的深度能确认物体已移走才会清理旧位置。夜视需要多次确认。关闭对应开关可同时保留新旧位置。")
        }
    }
}

struct VisionSettings: View {
    @ObservedObject var model: Dashboard
    @State private var reset = false

    private func sliders(_ items:[Control]) -> some View {
        ForEach(items,id:\.self) { item in TuneSlider(options:$model.options,item:item) }
    }

    var body: some View {
        Form {
            NavigationLink("定位与极暗环境") { PositioningView(model:model) }
            MemorySettings(model:model)
            Section {
                SourcePicker(options:$model.options)
                sliders([.live,.model,.liveGain,.modelGain,.balance,.seam])
            } header: { Text("夜视图层") } footer: {
                Text("同一表面按占比混合，超过容差后优先显示近处。仅模型会在定位可靠时持续更新当前模型，包括已加入的共享空间。")
            }
            Section {
                PalettePicker(options:$model.options)
                if model.options.tuning.palette == .spectrum {
                    LinearGradient(colors:[.red,.orange,.yellow,.green,.cyan,.blue,.purple,Color(red:0.81,green:0.78,blue:1)],startPoint:.leading,endPoint:.trailing)
                        .frame(height:6).clipShape(Capsule()).accessibilityHidden(true)
                    sliders(model.options.front ? [.warm] : [.warm,.cool])
                    if model.options.front {
                        LabeledContent("远端跟随精扫范围",value:String(format:"%.2f m",model.options.nearLimit))
                    }
                }
                sliders([.lattice,.pitch])
                Toggle("阶面衔接",isOn:$model.options.tuning.steps)
            } header: { Text("夜视光谱与线框") } footer: {
                Text("距离越近，颜色越暖。空间网纹仅覆盖定位可靠的实测面，调至零可查看原始三角边。阶面衔接会核对采样点之间的深度，缺测和突变处保持断开。")
            }
            Section {
                sliders([.camera,.protection,.tint,.near,.fade,.brightness,.glow])
            } header: { Text("实景与色彩") } footer: {
                Text("调高实景透出可减轻彩色线条对相机画面的遮挡。将几何饱和度调到零可使用灰度显示。")
            }
            Section {
                sliders([.faces])
                let stats = model.stats
                LabeledContent("模型三角面",value:"\(stats.renderedFaces) / \(stats.modelFaces)")
                LabeledContent("实时三角面",value:"\(stats.liveFaces)")
                sliders([.detail,.edge,.smoothing])
                Picker("深度置信度",selection:$model.options.tuning.confidence) {
                    Text("中及以上").tag(1)
                    Text("仅高").tag(2)
                }
            } header: { Text("几何与深度") } footer: {
                Text("面数是显示目标，保留轮廓时可能高于设定，原始模型不变。点云模式不简化三角面。采样细节和连线阈值会影响后续建图。防抖只影响实时显示。置信度仅在 ARKit 提供置信图时生效。")
            }
            Section {
                sliders([.fusion,.weight])
                Toggle("混合夜视更新共享空间",isOn:$model.options.tuning.sharedRefresh)
            } header: { Text("空间融合") } footer: {
                Text("权重越大，老位置越稳定，跟随变化越慢。共享空间默认由主动扫描更新，开启后混合夜视也会写入。")
            }
            Section {
                Toggle("手机扫描时实时取景",isOn:$model.options.tuning.scannerPreview)
                sliders([.hz,.flash])
                Picker("目标刷新率",selection:$model.options.tuning.fps) {
                    Text("自动").tag(0)
                    Text("30 Hz").tag(30)
                    Text("60 Hz").tag(60)
                    Text("120 Hz").tag(120)
                }
            } header: { Text("采集与性能") } footer: {
                Text("扫描取景不写入地图，按下快门才采集。调整连扫频率不会改变扫描动画速度。实际频率受传感器、屏幕和温度限制。")
            }
            Button("恢复显示与采样默认值") { reset = true }
        }
        .navigationTitle("高级调节").navigationBarTitleDisplayMode(.inline)
        .alert("恢复显示与采样默认值？",isPresented:$reset) {
            Button("恢复") { model.options.restoreDisplayDefaults() }
            Button("取消",role:.cancel) {}
        } message: { Text("保留镜头、项目、路径、记忆时限和复扫策略。") }
    }
}
