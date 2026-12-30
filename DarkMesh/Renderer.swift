import MetalKit
import SwiftUI

private struct Params {
    var vp = matrix_identity_float4x4, sweep = matrix_identity_float4x4
    var point = SIMD4<Float>.zero, wire = SIMD4<Float>.zero
    var effect = SIMD4<Float>.zero, timing = SIMD4<Float>.zero
    var mode = SIMD4<Float>.zero, crop = SIMD4<Float>.zero
    var optics = SIMD4<Float>.zero
}

private struct GPUShape {
    var vertices: MTLBuffer?, faces: MTLBuffer?
    var count = 0, elements = 0, revision = -1
    mutating func upload(_ g: Geometry, _ id: Int, _ device: MTLDevice) {
        guard revision != id else { return }
        revision = id
        count = g.samples.count
        elements = g.indices.count
        vertices = count == 0 ? nil : device.makeBuffer(bytes:g.samples, length:count*MemoryLayout<Sample>.stride)
        faces = elements == 0 ? nil : device.makeBuffer(bytes:g.indices,length:elements*4)
    }
}

final class Renderer: NSObject, MTKViewDelegate {
    let engine: Engine
    private let device: MTLDevice, queue: MTLCommandQueue
    private let mesh, dots, film, trace: MTLRenderPipelineState
    private let depth, overlay: MTLDepthStencilState
    private var cache: CVMetalTextureCache?
    private var live = GPUShape(), memory = GPUShape()
    private var frames = 0, last = CACurrentMediaTime()
    private let slots = DispatchSemaphore(value: 3)

    init(_ engine: Engine, _ device: MTLDevice) throws {
        self.engine = engine
        self.device = device
        queue = device.makeCommandQueue()!
        let library = try device.makeLibrary(source:metalSource,options:nil)
        func pipeline(_ vertex: String,_ fragment: String) throws -> MTLRenderPipelineState {
            let d = MTLRenderPipelineDescriptor()
            d.vertexFunction = library.makeFunction(name:vertex)
            d.fragmentFunction = library.makeFunction(name:fragment)
            d.depthAttachmentPixelFormat = .depth32Float
            let c = d.colorAttachments[0]!
            c.pixelFormat = .bgra8Unorm
            c.isBlendingEnabled = true
            c.sourceRGBBlendFactor = .sourceAlpha
            c.destinationRGBBlendFactor = .oneMinusSourceAlpha
            c.destinationAlphaBlendFactor = .oneMinusSourceAlpha
            return try device.makeRenderPipelineState(descriptor:d)
        }
        mesh = try pipeline("geometryVertex","meshFragment")
        dots = try pipeline("geometryVertex","dotFragment")
        film = try pipeline("filmVertex","filmFragment")
        trace = try pipeline("traceVertex","traceFragment")
        let d = MTLDepthStencilDescriptor()
        d.depthCompareFunction = .lessEqual
        d.isDepthWriteEnabled = true
        depth = device.makeDepthStencilState(descriptor:d)!
        d.depthCompareFunction = .always
        d.isDepthWriteEnabled = false
        overlay = device.makeDepthStencilState(descriptor:d)!
        super.init()
        CVMetalTextureCacheCreate(nil,nil,device,nil,&cache)
    }

    private func texture(_ buffer: CVPixelBuffer, _ plane: Int) -> CVMetalTexture? {
        guard let cache, CVPixelBufferGetPlaneCount(buffer) > plane else { return nil }
        var ref: CVMetalTexture?
        CVMetalTextureCacheCreateTextureFromImage(nil,cache,buffer,nil,plane == 0 ? .r8Unorm : .rg8Unorm,
            CVPixelBufferGetWidthOfPlane(buffer,plane),CVPixelBufferGetHeightOfPlane(buffer,plane),plane,&ref)
        return ref
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}
    func draw(in view: MTKView) {
        let now = CACurrentMediaTime()
        guard let state = engine.snapshot(), slots.wait(timeout:.now()) == .success else { return }
        engine.watch.prepare(view, now: now)
        guard let pass = view.currentRenderPassDescriptor, let drawable = view.currentDrawable,
              let cmd = queue.makeCommandBuffer(), let encoder = cmd.makeRenderCommandEncoder(descriptor:pass) else {
            slots.signal(); return
        }
        let orientation = view.window?.windowScene?.interfaceOrientation ?? .portrait
        let o = state.options
        let map = o.mode == .map, orbit = map && !state.firstPerson
        let current = now-state.timestamp < 0.35
        let thermal = ProcessInfo.processInfo.thermalState
        let rate = o.quality == .eco || thermal.rawValue >= 2 ? 30 :
            (o.quality == .high && map ? (view.window?.screen.maximumFramesPerSecond ?? 60) : 60)
        if view.preferredFramesPerSecond != rate { view.preferredFramesPerSecond = rate }
        let aspect = Float(view.drawableSize.width / max(1,view.drawableSize.height))
        let (camera,crop) = projection(state.lens,aspect,orientation)
        var u = Params()
        u.vp = camera*simd_inverse(state.pose)
        if orbit {
            var lens = Lens()
            lens.aspect = aspect
            lens.fy = 0.85 * min(1,aspect)
            lens.fx = lens.fy/aspect
            u.vp = projection(lens,aspect,.landscapeRight).0 * state.orbit.view
        }
        u.crop = crop
        u.sweep = camera * state.scanView
        u.point = SIMD4(o.pointTint.rgb,o.pointSize)
        u.wire = SIMD4(o.wireTint.rgb,o.lineWidth)
        u.effect = [map ? 1000 : o.visibleLimit,o.brightness,o.glow,0]
        u.timing = [engine.seconds(now),o.speed,Float(Sweep.allCases.firstIndex(of:o.sweep) ?? 0),0]
        func bind() {
            encoder.setVertexBytes(&u,length:MemoryLayout<Params>.stride,index:2)
            encoder.setFragmentBytes(&u,length:MemoryLayout<Params>.stride,index:2)
        }
        if (o.mode == .night || (map && !orbit && state.reliable)), current, o.camera > 0, let image = state.image,
           let y = texture(image,0),let c = texture(image,1) {
            u.effect.w = o.camera
            // Color and geometry must sample the same calibrated ray.
            if let calibration = state.lens.correction, (2...1024).contains(calibration.table.count) {
                let c = calibration.center, size = calibration.dimensions
                u.optics = [c.x,c.y,size.x,size.y]
                u.timing.w = Float(calibration.table.count)
                calibration.table.withUnsafeBytes {
                    encoder.setFragmentBytes($0.baseAddress!,length:$0.count,index:3)
                }
            } else {
                var empty: Float = 0
                encoder.setFragmentBytes(&empty,length:4,index:3)
            }
            encoder.setRenderPipelineState(film)
            encoder.setFragmentTexture(CVMetalTextureGetTexture(y),index:0)
            encoder.setFragmentTexture(CVMetalTextureGetTexture(c),index:1)
            bind()
            encoder.drawPrimitives(type:.triangle,vertexStart:0,vertexCount:3)
            cmd.addCompletedHandler { _ in withExtendedLifetime((y,c,image)) {} }
        }
        encoder.setDepthStencilState(depth)
        func drawShape(_ shape: GPUShape, kind: Float) {
            guard let vertices = shape.vertices else { return }
            encoder.setVertexBuffer(vertices,offset:0,index:0)
            encoder.setVertexBuffer(shape.faces ?? vertices,offset:0,index:1)
            u.mode = [0,o.density,kind,0]
            if shape.faces != nil && o.style != .points {
                u.mode.x = o.style == .wire ? 1 : o.style == .solid ? 2 : 3
                encoder.setRenderPipelineState(mesh)
                bind()
                encoder.drawPrimitives(type:.triangle,vertexStart:0,vertexCount:shape.elements)
            }
            if o.style == .points || o.style == .mixed || shape.faces == nil {
                u.mode.x = 0
                encoder.setRenderPipelineState(dots)
                bind()
                encoder.drawPrimitives(type:.point,vertexStart:0,vertexCount:shape.count)
            }
        }
        if o.mode == .night && current {
            live.upload(state.live,state.sequence,device)
            drawShape(live,kind:0)
        }
        if orbit || (state.reliable && current) {
            if map || o.history {
                memory.upload(state.memory,state.revision,device)
                if o.mode == .night { encoder.setDepthBias(0.00045,slopeScale:1,clamp:0.001) }
                drawShape(memory,kind:map ? 3 : o.mode == .night ? 1 : 2)
            }
            encoder.setDepthBias(0,slopeScale:0,clamp:0)
            encoder.setDepthStencilState(overlay)
            encoder.setRenderPipelineState(trace)
            bind()
            renderRoute(state,encoder,orbit)
        }
        encoder.endEncoding()
        if orbit || current {
            let preview = o.mode == .scanner ? ScannerPreview(returns:state.scannerReturns,
                camera:camera, range:o.captureLimit) : nil
            engine.watch.sample(drawable.texture, command:cmd, now:now, hot:thermal.rawValue >= 2, scanner:preview)
        }
        cmd.present(drawable)
        cmd.addCompletedHandler { [slots] _ in slots.signal() }
        cmd.commit()
        frames += 1
        if now-last >= 0.75 {
            engine.report(Int((Double(frames)/(now-last)).rounded()),orientation)
            frames = 0; last = now
        }
    }

    private func renderRoute(_ state: SceneState,_ encoder: MTLRenderCommandEncoder,_ orbit: Bool) {
        var points: [SIMD4<Float>] = []
        let offset: SIMD3<Float> = orbit ? .zero : [0,0.82,0]
        if state.options.showPath {
            var previous: SIMD3<Float>?
            for p in state.path {
                if p.x.isNaN { previous = nil; continue }
                if let previous { points.append(SIMD4(previous-offset,0)); points.append(SIMD4(p-offset,0)) }
                previous = p
            }
        }
        if orbit && state.reliable {
            let p = state.pose[3].xyz, f = -state.pose[2].xyz, x = state.pose[0].xyz
            let scale = state.orbit.distance*0.04
            for sign: Float in [-1,1] {
                points.append(SIMD4(p + f*scale,2)); points.append(SIMD4(p+x*scale*sign*0.45,2))
            }
        }
        if state.marks.count == 2 {
            points.append(SIMD4(state.marks[0],3))
            points.append(SIMD4(state.marks[1],3))
        }
        let lines = points.count
        if state.marks.count == 1 { points.append(SIMD4(state.marks[0],3)) }
        if state.options.showPath,let start = state.path.first { points.append(SIMD4(start-offset,1)) }
        if orbit && state.reliable { points.append(SIMD4(state.pose[3].xyz,2)) }
        guard !points.isEmpty,let buffer = device.makeBuffer(bytes:points,length:points.count*16) else { return }
        encoder.setVertexBuffer(buffer,offset:0,index:0)
        if lines > 0 {
            encoder.drawPrimitives(type:.line,vertexStart:0,vertexCount:lines)
            encoder.drawPrimitives(type:.point,vertexStart:0,vertexCount:lines)
        }
        if points.count > lines { encoder.drawPrimitives(type:.point,vertexStart:lines,vertexCount:points.count-lines) }
    }
}
