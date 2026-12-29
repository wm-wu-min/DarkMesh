import Metal
@main enum ShaderTest {
    static func main() throws {
        let device = MTLCreateSystemDefaultDevice()!
        let library = try device.makeLibrary(source: metalSource, options: nil)
        for (v,f) in [("geometryVertex","meshFragment"), ("geometryVertex","dotFragment"),
                      ("filmVertex","filmFragment"), ("traceVertex","traceFragment")] {
            let descriptor = MTLRenderPipelineDescriptor()
            descriptor.vertexFunction = library.makeFunction(name:v)
            descriptor.fragmentFunction = library.makeFunction(name:f)
            descriptor.colorAttachments[0].pixelFormat = .bgra8Unorm
            descriptor.depthAttachmentPixelFormat = .depth32Float
            _ = try device.makeRenderPipelineState(descriptor:descriptor)
            print("OK",f)
        }
    }
}
