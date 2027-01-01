import Metal
import simd
@main enum ShaderTest {
    static func main() throws {
        let device = MTLCreateSystemDefaultDevice()!
        let library = try device.makeLibrary(source: metalSource, options: nil)
        for (v,f) in [("geometryVertex","meshFragment"), ("geometryVertex","dotFragment"),
                      ("composeVertex","composeFragment"), ("filmVertex","filmFragment"), ("traceVertex","traceFragment")] {
            let descriptor = MTLRenderPipelineDescriptor()
            descriptor.vertexFunction = library.makeFunction(name:v)
            descriptor.fragmentFunction = library.makeFunction(name:f)
            descriptor.colorAttachments[0].pixelFormat = .bgra8Unorm
            descriptor.depthAttachmentPixelFormat = .depth32Float
            if f == "composeFragment" {
                let color = descriptor.colorAttachments[0]!
                color.isBlendingEnabled = true
                color.sourceRGBBlendFactor = .one
                color.destinationRGBBlendFactor = .oneMinusSourceAlpha
                color.destinationAlphaBlendFactor = .oneMinusSourceAlpha
            }
            let pipeline = try device.makeRenderPipelineState(descriptor:descriptor)
            if f == "dotFragment" { checkSpectrum(device,pipeline) }
            if f == "composeFragment" { checkComposition(device,pipeline) }
            print("OK",f)
        }
    }

    // One row of measured distances, all at the same clip depth. Hue must
    // depend on radial distance to the translated eye, not on clip Z.
    static func checkSpectrum(_ device: MTLDevice,_ pipeline: MTLRenderPipelineState) {
        struct Vertex { var position:SIMD3<Float>; var time:Float = 0 }
        let samples = (0...12).map { i in Vertex(position:[1.4 + Float(i)*4.1/12,0,0]) }
        let vertices = device.makeBuffer(bytes:samples,length:MemoryLayout<Vertex>.stride*samples.count)!
        let queue = device.makeCommandQueue()!
        let command = queue.makeCommandBuffer()!
        let pass = MTLRenderPassDescriptor()
        func target(_ format:MTLPixelFormat) -> MTLTexture {
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat:format,width:13,height:1,mipmapped:false)
            d.storageMode = .private
            d.usage = .renderTarget
            return device.makeTexture(descriptor:d)!
        }
        let color = target(.bgra8Unorm)
        pass.colorAttachments[0].texture = color
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        pass.depthAttachment.texture = target(.depth32Float)
        let encoder = command.makeRenderCommandEncoder(descriptor:pass)!
        var u = Params()
        u.vp[0,0] = 24/13/4.1
        u.vp[3] = [-12/13 - 1.4*u.vp[0,0],0,0.5,1]
        u.eye = [1,0,0,1]; u.spectrum = [0.4,4.5,0,0]
        u.mode.y = 1; u.effect = [6,1,0,0]; u.point.w = 1/1.4
        u.gain.x = 1; u.color.x = 1
        encoder.setRenderPipelineState(pipeline)
        for i in 0...1 { encoder.setVertexBuffer(vertices,offset:0,index:i) }
        encoder.setVertexBytes(&u,length:MemoryLayout<Params>.stride,index:2)
        encoder.setFragmentBytes(&u,length:MemoryLayout<Params>.stride,index:2)
        encoder.drawPrimitives(type:.point,vertexStart:0,vertexCount:13)
        encoder.endEncoding()
        let readback = device.makeBuffer(length:256,options:.storageModeShared)!
        let blit = command.makeBlitCommandEncoder()!
        blit.copy(from:color,sourceSlice:0,sourceLevel:0,sourceOrigin:MTLOriginMake(0,0,0),
                  sourceSize:MTLSizeMake(13,1,1),to:readback,destinationOffset:0,
                  destinationBytesPerRow:256,destinationBytesPerImage:256)
        blit.endEncoding()
        command.commit(); command.waitUntilCompleted()
        precondition(command.status == .completed)
        func expect(_ index:Int,_ expected:SIMD3<Float>) {
            let p = readback.contents().assumingMemoryBound(to:UInt8.self) + 4*index
            let rgb = SIMD3<Float>(Float(p[2]),Float(p[1]),Float(p[0]))/255
            precondition(simd_abs(rgb-expected).max() < 0.03,"distance index \(index) produced \(rgb)")
        }
        expect(0,[1,0,0]); expect(1,[1,0.3675,0]); expect(3,[0.8975,1,0])
        expect(5,[0.1625,1,0]); expect(8,[0,1,0.94]); expect(12,[0.81,0.78,1])
        print("OK Metal spectrum pixels · near red through green and cyan to far lavender")
    }

    // Render known premultiplied layer colors through the production shader.
    // Test textures stay in this Mac harness and never enter the capture path.
    static func checkComposition(_ device: MTLDevice,_ pipeline: MTLRenderPipelineState) {
        let queue = device.makeCommandQueue()!
        func texture(_ format: MTLPixelFormat) -> MTLTexture {
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat:format,width:4,height:4,mipmapped:false)
            d.storageMode = .private
            d.usage = [.renderTarget,.shaderRead]
            return device.makeTexture(descriptor:d)!
        }
        let inputs = (0..<4).map { texture($0.isMultiple(of:2) ? .bgra8Unorm : .depth32Float) }
        let output = texture(.bgra8Unorm), outputZ = texture(.depth32Float)
        let readback = device.makeBuffer(length:256*4,options:.storageModeShared)!
        let black = MTLClearColorMake(0,0,0,1), white = MTLClearColorMake(1,1,1,1)
        let red = MTLClearColorMake(1,0,0,1), green = MTLClearColorMake(0,1,0,1)

        func check(_ name:String,_ live:Double?,_ model:Double?,_ expected:SIMD3<Float>,
                   opacity:SIMD2<Float> = [1,1],camera:Bool = false,relief:Float = 0,night:Bool = false) {
            let command = queue.makeCommandBuffer()!
            func clear(_ color:MTLTexture,_ depth:MTLTexture,_ rgb:MTLClearColor,_ metres:Double?) -> MTLRenderCommandEncoder {
                let pass = MTLRenderPassDescriptor()
                let c = pass.colorAttachments[0]!
                c.texture = color; c.loadAction = .clear; c.storeAction = .store
                c.clearColor = metres == nil ? MTLClearColorMake(0,0,0,0) : rgb
                let z = pass.depthAttachment!
                z.texture = depth; z.loadAction = .clear; z.storeAction = .store
                z.clearDepth = metres.map { 1000 / 999.965 * (1 - 0.035 / $0) } ?? 1
                return command.makeRenderCommandEncoder(descriptor:pass)!
            }
            clear(inputs[0],inputs[1],red,live).endEncoding()
            clear(inputs[2],inputs[3],green,model).endEncoding()
            let encoder = clear(output,outputZ,camera ? white : black,1000)
            var params = Params()
            params.layers = [opacity.x,opacity.y,0.68,0.035]
            params.effect.w = camera ? 1 : 0
            params.color.y = relief
            params.gain.z = night ? 1 : 0
            encoder.setRenderPipelineState(pipeline)
            encoder.setFragmentBytes(&params,length:MemoryLayout<Params>.stride,index:2)
            for (i,input) in inputs.enumerated() { encoder.setFragmentTexture(input,index:i) }
            encoder.drawPrimitives(type:.triangle,vertexStart:0,vertexCount:3)
            encoder.endEncoding()
            let blit = command.makeBlitCommandEncoder()!
            blit.copy(from:output,sourceSlice:0,sourceLevel:0,sourceOrigin:MTLOriginMake(0,0,0),
                      sourceSize:MTLSizeMake(4,4,1),to:readback,destinationOffset:0,
                      destinationBytesPerRow:256,destinationBytesPerImage:1024)
            blit.endEncoding()
            command.commit()
            command.waitUntilCompleted()
            precondition(command.status == .completed,"\(name) GPU error \(String(describing:command.error))")
            let bytes = readback.contents().assumingMemoryBound(to:UInt8.self)
            for y in 0..<4 {
                for x in 0..<4 {
                    let p = bytes + y*256 + x*4
                    let rgb = SIMD3<Float>(Float(p[2]),Float(p[1]),Float(p[0])) / 255
                    precondition(simd_abs(rgb-expected).max() < 2/255,"\(name) RGB \(rgb), expected \(expected)")
                }
            }
        }
        check("live 1 cm nearer",0.99,1,[0.32,0.68,0])
        check("model 1 cm nearer",1.01,1,[0.32,0.68,0])
        check("live occludes model",0.8,1,[1,0,0])
        check("model occludes live",1.2,1,[0,1,0])
        check("night moved object",1.2,1,[1,0,0],night:true)
        check("night new foreground",0.8,1,[1,0,0],night:true)
        check("night agreed layer mixing",1.01,1,[0.32,0.68,0],night:true)
        check("live only",1,0.8,[1,0,0],opacity:[1,0])
        check("model only",0.8,1,[0,1,0],opacity:[0,1])
        check("independent opacity",1,1,[0.16,0.17,0],opacity:[0.5,0.25])
        check("camera relief",1,nil,[1,0.65,0.65],camera:true,relief:0.65)
        check("model over camera",nil,1,[0.25,1,0.25],opacity:[1,0.75],camera:true)
        check("unknown region",nil,nil,[1,1,1],camera:true)
        print("OK Metal composition pixels · depth band, occlusion, opacity, layers and camera")
    }
}
