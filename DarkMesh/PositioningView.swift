import SwiftUI

struct PositioningView: View {
    @ObservedObject var model: Dashboard
    private var nav: NavigationSettings { model.options.navigation }
    private var stats: Stats { model.stats }

    private func control(_ label:String,_ value:Binding<Float>,_ range:ClosedRange<Float>,
                         _ step:Float,_ formatted:String) -> some View {
        VStack(spacing:3) {
            LabeledContent(label,value:formatted).monospacedDigit()
            Slider(value:value,in:range,step:step).accessibilityLabel(label).accessibilityValue(formatted)
        }
    }

    private var environment: some View {
        Section {
            Picker("场景",selection:$model.options.navigation.environment) {
                ForEach(TrackingScene.allCases,id:\.self) { Text($0.rawValue).tag($0) }
            }.pickerStyle(.segmented)
            if nav.environment == .outdoor {
                Toggle("GPS · 系统位置辅助",isOn:$model.options.navigation.gps)
                if nav.gps {
                    control("最大水平误差",$model.options.navigation.accuracy,2...10,1,"\(Int(nav.accuracy)) m")
                    Text(stats.gpsStatus).font(.footnote)
                }
            }
            LabeledContent("当前追踪",value:stats.tracking)
            Text(stats.trackingDetail).font(.footnote).foregroundStyle(stats.reliable ? Color.secondary : Color.orange)
            Toggle("主画面显示定位详情",isOn:$model.options.navigation.showDiagnostics)
        } header: { Text("使用环境") } footer: {
            Text(nav.environment == .indoor
                 ? "室内不请求地理位置。定位弱表示无法可靠确定手机在扫描空间内的位置。缓慢回看已扫描的墙角或桌椅，避免只对着一面墙。"
                 : "室外保留全部局部追踪能力。后置模式下，系统位置仅在授权、精度达标且连续移动足够远后缓慢修正水平漂移。无信号时继续本地定位。经纬度不写入项目。")
        }
    }

    private var exposure: some View {
        Section {
            Picker("曝光模式",selection:$model.options.navigation.exposure) {
                ForEach(ExposureProfile.allCases,id:\.self) { Text($0.rawValue).tag($0) }
            }.pickerStyle(.segmented)
            if nav.exposure == .manual {
                control("曝光时间",$model.options.navigation.milliseconds,1...67,1,"\(Int(nav.milliseconds)) ms")
                control("感光度",$model.options.navigation.iso,50...6400,50,"ISO \(Int(nav.iso))")
            }
            Text(stats.exposureStatus).font(.footnote.monospacedDigit())
        } header: { Text("相机与极暗环境") } footer: {
            Text("极暗自适应在弱光时提高曝光补偿，并尝试启用低光增强。手动值受镜头、格式和帧时长限制，以上方实测值为准。过长曝光会拖影，过高 ISO 会放大噪声。没有可见光时请依靠深度与姿态。")
        }
    }

    private var fusion: some View {
        Section {
            Picker("定位来源",selection:$model.options.navigation.policy) {
                ForEach(TrackingPolicy.allCases,id:\.self) { Text($0.rawValue).tag($0) }
            }.pickerStyle(.segmented)
            if model.options.directDepth && nav.policy == .visual {
                Text("直连没有 ARKit 位姿，当前使用深度惯性。请将深度相机切至后置自动。").font(.footnote).foregroundStyle(.orange)
            }
            if nav.policy != .visual || model.options.directDepth {
                Toggle("加速度短时预测",isOn:$model.options.navigation.acceleration)
                Toggle("磁场辅助航向",isOn:$model.options.navigation.magnetic)
                Toggle("邻近关键帧匹配",isOn:$model.options.navigation.localHistory)
                if !model.options.front {
                    Toggle("直连时灰度辅助匹配",isOn:$model.options.navigation.useLuma)
                }
                Text(stats.motionStatus).font(.footnote)
                Toggle("历史点云匹配",isOn:$model.options.navigation.matchMap)
                if nav.matchMap {
                    control("历史纠偏强度",$model.options.navigation.mapStrength,0.05...1,0.05,
                            String(format:"%.0f%%",nav.mapStrength*100))
                    Text(stats.matchStatus).font(.footnote.monospacedDigit())
                }
                control("深度匹配门槛",$model.options.navigation.minimumScore,0.3...0.7,0.05,
                        String(format:"%.0f%%",nav.minimumScore*100))
            }
            Toggle("严格核验后写图",isOn:$model.options.navigation.strict)
        } header: { Text("定位与建图") } footer: {
            Text("自动融合优先使用正常的 ARKit 位姿，恢复时核对深度。深度惯性使用陀螺仪与重力，并用实测表面校正航向和位移。直连灰度只提供匹配初值。磁场受干扰时可关闭磁校正。严格模式要求连续三帧通过，深度门槛至少 56%。")
        }
    }

    var body: some View {
        Form {
            environment
            exposure
            fusion
            Button("恢复室内定位默认值") { model.options.navigation = NavigationSettings() }
        }
        .navigationTitle("定位与极暗环境")
        .navigationBarTitleDisplayMode(.inline)
    }
}
