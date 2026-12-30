import SwiftUI
import MetalKit

@main struct DarkMeshApp: App {
    @StateObject private var engine = Engine()
    @Environment(\.scenePhase) private var phase
    var body: some Scene {
        WindowGroup {
            ZStack {
                Color.black.ignoresSafeArea()
                Surface(engine:engine).ignoresSafeArea()
                Interface(model:engine.model)
            }
            .preferredColorScheme(.dark)
            .statusBarHidden()
            .persistentSystemOverlays(.hidden)
            .onChange(of: phase, initial: true) {
                UIApplication.shared.isIdleTimerDisabled = phase == .active
                WatchNetwork.shared.attach(engine.watch,active:phase == .active)
                if phase != .inactive { engine.activate(phase == .active) }
            }
        }
    }
}

private struct Surface: UIViewRepresentable {
    let engine: Engine
    class Coordinator { var renderer: Renderer? }
    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeUIView(context: Context) -> MTKView {
        let view = MTKView()
        view.backgroundColor = .black
        view.clearColor = MTLClearColorMake(0,0,0,1)
        view.depthStencilPixelFormat = .depth32Float
        view.isUserInteractionEnabled = false
        guard let device = MTLCreateSystemDefaultDevice() else {
            engine.renderFailure("Metal 不可用")
            return view
        }
        view.device = device
        do {
            context.coordinator.renderer = try Renderer(engine,device)
            view.delegate = context.coordinator.renderer
        } catch { engine.renderFailure(error.localizedDescription) }
        return view
    }
    func updateUIView(_ view: MTKView, context: Context) {}
}
