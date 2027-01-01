import MetalKit
import SwiftUI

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

private final class LayerSurface {
    let color: MTLTexture, depth: MTLTexture
    init?(_ device: MTLDevice, width:Int, height:Int) {
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat:.bgra8Unorm,width:width,height:height,mipmapped:false)
        d.usage = [.renderTarget,.shaderRead]
        d.storageMode = .private
        guard let color = device.makeTexture(descriptor:d) else { return nil }
        self.color = color
        d.pixelFormat = .depth32Float
        guard let depth = device.makeTexture(descriptor:d) else { return nil }
        self.depth = depth
    }
    func pass() -> MTLRenderPassDescriptor {
        let p = MTLRenderPassDescriptor()
        let c = p.colorAttachments[0]!
        c.texture = color; c.loadAction = .clear; c.storeAction = .store
        c.clearColor = MTLClearColorMake(0,0,0,0)
        p.depthAttachment.texture = depth
        p.depthAttachment.loadAction = .clear
        p.depthAttachment.storeAction = .store
        p.depthAttachment.clearDepth = 1
        return p
    }
}

final class Renderer: NSObject, MTKViewDelegate {
    let engine: Engine
    private let device: MTLDevice, queue: MTLCommandQueue
    private let mesh, dots, film, trace: MTLRenderPipelineState
    private let compose: MTLRenderPipelineState
    private var layers = [LayerSurface]()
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
            c.isBlendingEnabled = vertex != "geometryVertex"
            c.sourceRGBBlendFactor = vertex == "composeVertex" ? .one : .sourceAlpha
            c.destinationRGBBlendFactor = .oneMinusSourceAlpha
            c.destinationAlphaBlendFactor = .oneMinusSourceAlpha
            return try device.makeRenderPipelineState(descriptor:d)
        }
        mesh = try pipeline("geometryVertex","meshFragment")
        dots = try pipeline("geometryVertex","dotFragment")
        film = try pipeline("filmVertex","filmFragment")
        compose = try pipeline("composeVertex","composeFragment")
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
              let cmd = queue.makeCommandBuffer() else {
            slots.signal(); return
        }
        let orientation = view.window?.windowScene?.interfaceOrientation ?? .portrait
        let o = state.options
        let map = o.mode == .map, orbit = map && !state.firstPerson
        let current = now-state.timestamp < 0.35
        let thermal = ProcessInfo.processInfo.thermalState
        let t = o.tuning
        let maxFPS = view.window?.screen.maximumFramesPerSecond ?? 60
        let preference = t.fps == 0 ? (o.quality == .high && map ? maxFPS : 60) : t.fps
        let rate = o.quality == .eco || thermal.rawValue >= 2 ? 30 : min(maxFPS,preference)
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
        u.gain = [t.liveGain,t.modelGain,o.mode == .night ? 1 : 0,t.flash]
        u.color = [t.saturation,t.cameraRelief,t.nearHighlight,t.fading]
        u.eye = state.pose[3]
        if o.mode == .night {
            if t.palette == .spectrum {
                u.spectrum.x = o.front ? 0.10 + t.warm * 0.08 : t.warm
                u.spectrum.y = o.front ? o.nearLimit : t.cool
            }
            u.spectrum.z = state.reliable ? t.gridMix : 0
            u.spectrum.w = o.front ? t.gridPitch * 0.15 : t.gridPitch
        }
        func bind(_ encoder:MTLRenderCommandEncoder) {
            encoder.setVertexBytes(&u,length:MemoryLayout<Params>.stride,index:2)
            encoder.setFragmentBytes(&u,length:MemoryLayout<Params>.stride,index:2)
        }
        func drawShape(_ shape: GPUShape, kind: Float, surface:LayerSurface) {
            guard let encoder = cmd.makeRenderCommandEncoder(descriptor:surface.pass()) else { return }
            defer { encoder.endEncoding() }
            encoder.setDepthStencilState(depth)
            guard let vertices = shape.vertices else { return }
            encoder.setVertexBuffer(vertices,offset:0,index:0)
            encoder.setVertexBuffer(shape.faces ?? vertices,offset:0,index:1)
            u.mode = [0,o.density,kind,0]
            if shape.faces != nil && o.style != .points {
                u.mode.x = o.style == .wire ? 1 : o.style == .solid ? 2 : 3
                encoder.setRenderPipelineState(mesh)
                bind(encoder)
                encoder.drawPrimitives(type:.triangle,vertexStart:0,vertexCount:shape.elements)
            }
            if o.style == .points || o.style == .mixed || shape.faces == nil {
                u.mode.x = 0
                encoder.setRenderPipelineState(dots)
                bind(encoder)
                encoder.drawPrimitives(type:.point,vertexStart:0,vertexCount:shape.count)
            }
        }
        let showLive = o.showsLive && current && t.liveOpacity > 0 && !state.live.samples.isEmpty
        let showModel = o.showsModel && (orbit || ((state.reliable || state.inertialPreview) && current)) &&
            t.modelOpacity > 0 && !state.memory.samples.isEmpty
        if (!o.showsModel && !state.localNight) || state.memory.samples.isEmpty ||
            (!showModel && memory.revision != state.revision) {
            memory = GPUShape()
        }
        if !o.showsLive { live = GPUShape() }
        let count = (showLive ? 1 : 0) + (showModel ? 1 : 0)
        let w = drawable.texture.width, h = drawable.texture.height
        if let first = layers.first, first.color.width != w || first.color.height != h { layers.removeAll() }
        if (!o.showsLive || !o.showsModel) && !state.localNight && layers.count == 2 { layers.removeLast() }
        while layers.count < count {
            guard let surface = LayerSurface(device,width:w,height:h) else {
                engine.renderFailure("图层显存不足，请降低画质")
                slots.signal(); return
            }
            layers.append(surface)
        }
        if showLive {
            live.upload(state.live,state.sequence,device)
            let globalVP = u.vp, globalEye = u.eye
            if let pose = state.livePose {
                u.vp = camera * pose.inverse
                u.eye = pose[3]
            }
            drawShape(live,kind:0,surface:layers[0])
            u.vp = globalVP; u.eye = globalEye
        }
        if showModel {
            memory.upload(state.memory,state.revision,device)
            drawShape(memory,kind:map ? 3 : o.mode == .night ? 1 : 2,surface:layers[count-1])
        }
        guard let encoder = cmd.makeRenderCommandEncoder(descriptor:pass) else { slots.signal(); return }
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
            bind(encoder)
            encoder.drawPrimitives(type:.triangle,vertexStart:0,vertexCount:3)
            cmd.addCompletedHandler { _ in withExtendedLifetime((y,c,image)) {} }
        }
        encoder.setDepthStencilState(overlay)
        if count > 0 {
            u.layers = [showLive ? t.liveOpacity : 0,showModel ? t.modelOpacity : 0,
                        t.modelWeight,o.front ? t.seam * 0.4 : t.seam]
            encoder.setRenderPipelineState(compose)
            encoder.setFragmentTexture(layers[0].color,index:0)
            encoder.setFragmentTexture(layers[0].depth,index:1)
            encoder.setFragmentTexture(layers[count-1].color,index:2)
            encoder.setFragmentTexture(layers[count-1].depth,index:3)
            bind(encoder)
            encoder.drawPrimitives(type:.triangle,vertexStart:0,vertexCount:3)
        }
        if orbit || (state.reliable && current) {
            encoder.setRenderPipelineState(trace)
            bind(encoder)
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
        if showLive && current && state.livePose != nil {
            engine.night.didPresent(sequence:state.sequence,localOnly:state.localNight)
        }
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
