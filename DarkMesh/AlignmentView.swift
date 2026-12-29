import SwiftUI
import simd

private typealias Landmark = SIMD3<Float>
private let savedColor = Color(red: 0.28, green: 1, blue: 0.77)
private let capturedColor = Color(red: 1, green: 0.69, blue: 0.23)

/// Keep full-resolution data for hit testing and limit the number of
/// dots in each interactive preview. No pixels are generated across gaps.
private struct PickingCloud {
    let points: [Landmark]
    let center: Landmark
    let span: Float
    let rotation: simd_quatf

    init(_ points: [Landmark], angle: Float = 0) {
        self.points = points.filter { simd_length_squared($0).isFinite }
        var low = Landmark(repeating: .infinity), high = -low
        for p in self.points {
            low = simd_min(low, p)
            high = simd_max(high, p)
        }
        center = self.points.isEmpty ? .zero : (low + high) * 0.5
        span = self.points.isEmpty ? 1 : max(0.015, simd_length(high - low))
        rotation = simd_quatf(angle: angle, axis: [0,0,1])
    }
}

private struct PickCamera {
    var pan = CGSize.zero
    var yaw: Float = 0
    var pitch: Float = 0
    var zoom: CGFloat = 1

    mutating func drag(_ delta: CGSize, panning: Bool) {
        if panning {
            pan.width += delta.width
            pan.height += delta.height
        } else {
            yaw += Float(delta.width) * 0.009
            pitch = min(1.57, max(-1.57, pitch + Float(delta.height) * 0.009))
        }
    }

    mutating func magnify(_ amount: CGFloat) {
        let scale = min(80, max(0.2, zoom * amount))
        pan.width *= scale / zoom
        pan.height *= scale / zoom
        zoom = scale
    }
}

private struct PickProjection {
    let center: Landmark
    let rotation: simd_float3x3
    let scale: Float
    let offset: Landmark
    let size: CGSize
    let span: Float
    let zoom: CGFloat

    init(_ cloud: PickingCloud, size: CGSize, camera: PickCamera) {
        self.size = size
        self.center = cloud.center
        self.span = cloud.span
        self.zoom = camera.zoom
        let pitch = simd_quatf(angle: camera.pitch, axis: [1,0,0])
        let yaw = simd_quatf(angle: camera.yaw, axis: [0,1,0])
        rotation = simd_float3x3(pitch * yaw * cloud.rotation)
        scale = Float(min(size.width, size.height) * camera.zoom) * 0.94 / cloud.span
        offset = [Float(size.width * 0.5 + camera.pan.width), Float(size.height * 0.5 + camera.pan.height), 0]
    }

    @inline(__always)
    func project(_ p: Landmark) -> Landmark {
        let v = rotation * (p-center)
        return offset + v * Landmark(scale, -scale, 1)
    }

    /// Prefer a visible surface among samples at nearly the same pixel.
    func pick(_ points: [Landmark], at location: CGPoint) -> Landmark? {
        let x = Float(location.x), y = Float(location.y)
        var nearest: Float = 14
        var hits = [(Landmark, Float, Float)]()
        for p in points {
            let q = project(p)
            let dx = q.x - x, dy = q.y - y
            let r2 = dx*dx + dy*dy
            guard r2 <= 196 else { continue }
            let r = sqrt(r2)
            nearest = min(nearest, r)
            if r <= nearest + 2 { hits.append((p, r, q.z)) }
        }
        let front = hits.lazy.filter { $0.1 <= nearest + 2 }.map { $0.2 }.max()
        guard let front else { return nil }
        let tolerance = min(0.015, span * 0.01)
        return hits.lazy.filter { $0.1 <= nearest + 2 && $0.2 >= front - tolerance }
            .min { $0.1 < $1.1 }?.0
    }

    func draw(_ points: [Landmark], color: Color, in context: inout GraphicsContext) {
        var near = Path(), far = Path()
        let budget = Int(min(95000, 14500 * max(1, zoom)))
        // A fractional stride avoids resonance with regular depth map rows.
        let count = min(budget, points.count)
        let w = Float(size.width), h = Float(size.height)
        for i in 0..<count {
            let q = project(points[i * points.count / count])
            guard q.x >= 0, q.x <= w, q.y >= 0, q.y <= h else { continue }
            let r = CGRect(x: CGFloat(q.x)-0.8, y: CGFloat(q.y)-0.8, width: 1.6, height: 1.6)
            if q.z > 0 { near.addRect(r) } else { far.addRect(r) }
        }
        context.fill(far, with: .color(color.opacity(0.45)))
        context.fill(near, with: .color(color.opacity(0.93)))
    }
}

private struct CloudPicker: View {
    let title: String
    let color: Color
    let cloud: PickingCloud
    let overlay: PickingCloud?
    let selection: [Landmark]
    let add: (Landmark) -> Void
    let undo: () -> Void

    @State private var camera = PickCamera()
    @State private var panning = false
    @GestureState private var dragging = CGSize.zero
    @GestureState private var pinching: CGFloat = 1
    @State private var missed = false

    private var currentCamera: PickCamera {
        var c = camera
        c.drag(dragging, panning: panning)
        c.magnify(pinching)
        return c
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                Text(title).foregroundStyle(color)
                if overlay == nil { Text("  \(selection.count)/3").monospacedDigit() }
                Spacer(minLength: 0)
                if overlay == nil {
                    Button { undo(); missed = false } label: {
                        Image(systemName:"arrow.uturn.backward").frame(width:40,height:40)
                    }.disabled(selection.isEmpty).accessibilityLabel("撤销最后一个点")
                }
                Button { panning.toggle() } label: {
                    Image(systemName:panning ? "hand.draw.fill" : "rotate.3d")
                        .foregroundStyle(panning ? color : .white).frame(width:40,height:40)
                }.accessibilityLabel(panning ? "切换到旋转" : "切换到平移")
                Button { camera = PickCamera(); missed = false } label: {
                    Image(systemName:"viewfinder").frame(width:40,height:40)
                }.accessibilityLabel("重置视角")
            }.padding(.horizontal,8).font(.subheadline.bold())

            GeometryReader { proxy in
                let projection = PickProjection(cloud, size: proxy.size, camera: currentCamera)
                Canvas { context, _ in
                    projection.draw(cloud.points, color: color, in: &context)
                    if let overlay { projection.draw(overlay.points, color: capturedColor, in: &context) }
                    for (index, p) in selection.enumerated() {
                        let q = projection.project(p)
                        let c = CGPoint(x: CGFloat(q.x), y: CGFloat(q.y))
                        let circle = Path(ellipseIn: CGRect(x:c.x-10,y:c.y-10,width:20,height:20))
                        context.fill(circle,with:.color(.black))
                        context.stroke(circle,with:.color(.white),lineWidth:1.3)
                        context.draw(Text("\(index+1)").font(.caption.bold()).foregroundColor(.white), at:c)
                    }
                }
                .contentShape(Rectangle())
                .gesture(SpatialTapGesture().onEnded { event in
                    guard overlay == nil && selection.count < 3 else { return }
                    guard let p = projection.pick(cloud.points, at: event.location) else {
                        missed = true
                        return
                    }
                    missed = false
                    add(p)
                })
                .simultaneousGesture(DragGesture(minimumDistance: 5)
                    .updating($dragging) { value, state, _ in state = value.translation }
                    .onEnded { camera.drag($0.translation, panning: panning) })
                .simultaneousGesture(MagnifyGesture()
                    .updating($pinching) { value, state, _ in state = value.magnification }
                    .onEnded { camera.magnify($0.magnification) })
                .overlay(alignment:.bottomLeading) {
                    Text(missed ? "未选中，请点在实测点上" : panning ? "拖动平移" : "拖动旋转")
                        .font(.caption2).padding(5).background(.black.opacity(0.8))
                        .foregroundStyle(missed ? capturedColor : Color.secondary)
                        .allowsHitTesting(false)
                }
            }
        }
        .background(Color(white:0.045))
        .clipShape(RoundedRectangle(cornerRadius:12))
        .overlay(RoundedRectangle(cornerRadius:12).stroke(color.opacity(0.32),lineWidth:0.7))
    }
}

private struct AlignmentPreview {
    let transform: simd_float4x4
    let rms: Float
    let overlap: Float
    let overlay: PickingCloud
}

struct AlignmentView: View {
    let input: AlignmentInput
    let submit: (simd_float4x4, Float, Float) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var history: PickingCloud?
    @State private var live: PickingCloud?
    @State private var local: [Landmark] = []
    @State private var world: [Landmark] = []
    @State private var preview: AlignmentPreview?
    @State private var working = false
    @State private var failure: String?

    var body: some View {
        GeometryReader { proxy in
            let wide = proxy.size.width > proxy.size.height
            VStack(spacing:8) {
                HStack {
                    Button("取消") { dismiss() }.frame(minHeight:36)
                    Spacer()
                    Text(preview == nil ? "三点对齐" : "检查重叠").bold()
                    Spacer()
                    Button(preview == nil ? "清空" : "重选") {
                        if preview == nil { local.removeAll(); world.removeAll() }
                        preview = nil
                        failure = nil
                    }.disabled(working).frame(minHeight:36)
                }.font(.subheadline)

                if let preview, let history {
                    Text(String(format:"误差 %.1f cm   ·   重叠 %.0f%%",preview.rms*100,preview.overlap*100))
                        .font(.caption.monospacedDigit())
                    CloudPicker(title:"青色为历史 · 橙色为当前", color:savedColor,
                                cloud:history, overlay:preview.overlay, selection:[],add:{ _ in },undo:{})
                } else if let history, let live {
                    Text(failure ?? "保持手机稳定，在两幅图按相同顺序点选三个不共线的固定特征。双指缩放，点旋转图标切换平移。")
                        .font(.caption).foregroundStyle(failure == nil ? Color.secondary : capturedColor)
                        .frame(maxWidth:.infinity, alignment:.leading)
                    let layout = wide ? AnyLayout(HStackLayout(spacing:8)) : AnyLayout(VStackLayout(spacing:8))
                    layout {
                        CloudPicker(title:"历史地图",color:savedColor,cloud:history,overlay:nil,selection:world,
                                    add:{ world.append($0); failure = nil },undo:{ _ = world.popLast(); failure = nil })
                        CloudPicker(title:"当前快照",color:capturedColor,cloud:live,overlay:nil,selection:local,
                                    add:{ local.append($0); failure = nil },undo:{ _ = local.popLast(); failure = nil })
                    }.disabled(working)
                } else {
                    Spacer()
                    ProgressView().tint(savedColor)
                    Spacer()
                }

                Button {
                    if let preview {
                        submit(preview.transform,preview.rms,preview.overlap)
                        dismiss()
                    } else { solve() }
                } label: {
                    Group {
                        if working { ProgressView().tint(.black) }
                        else { Text(preview == nil ? "预览对齐" : "对齐并加入此帧").font(.headline) }
                    }.frame(maxWidth:.infinity,minHeight:44)
                        .background(savedColor,in:RoundedRectangle(cornerRadius:12)).foregroundStyle(.black)
                }
                .opacity(ready ? 1 : 0.35)
                .disabled(!ready)
            }.padding(.horizontal,12).padding(.bottom,6)
        }
        .background(Color.black.ignoresSafeArea())
        .preferredColorScheme(.dark).tint(savedColor)
        .task {
            let data = input
            let clouds = await Task.detached(priority:.userInitiated) {
                (PickingCloud(data.reference), PickingCloud(data.measured,angle:data.orientationAngle))
            }.value
            history = clouds.0
            live = clouds.1
        }
    }

    private var ready: Bool { world.count == 3 && local.count == 3 && !working }

    private func solve() {
        guard ready, let history, let live else { return }
        working = true
        let a = local, b = world
        Task {
            defer { working = false }
            do {
                preview = try await Task.detached(priority:.userInitiated) {
                    let solution = try Alignment.solve(local:a,world:b,measured:live.points,reference:history.points)
                    let overlay = live.points.map { p -> Landmark in
                        let v = solution.transform * SIMD4(p,1)
                        return [v.x,v.y,v.z]
                    }
                    return AlignmentPreview(transform:solution.transform,rms:solution.rms,overlap:solution.overlap,
                                            overlay:PickingCloud(overlay))
                }.value
            } catch {
                failure = error.localizedDescription
            }
        }
    }
}
