import simd

@main enum ScannerPreviewTests {
    static func main() {
        let w = 8, h = 6, row = w*4+8
        var pixels = [UInt8](repeating:0,count:row*h)
        var camera = matrix_identity_float4x4
        camera[2] = [0,0,-0.95,-1]
        camera[3] = [0,0,-0.035,0]
        let missing = SIMD3<Float>(repeating:.nan)
        let grid:[SIMD3<Float>] = [missing,[0,0,-1],[0,0,-0.2],[-0.5,0.5,-1],
            [0,0,0.4],[0,0,-3],[2,0,-1]]
        let preview = ScannerPreview(returns:grid,camera:camera,range:2)
        let count = pixels.withUnsafeMutableBytes {
            preview.blend(into:$0.baseAddress!,width:w,height:h,row:row)
        }
        let center = row*3+16, left = row+8
        precondition(count == 2 && pixels[center+2] > pixels[center])
        precondition(pixels[left] > pixels[left+2] && pixels[left+3] == 255)
        precondition(pixels.filter { $0 != 0 }.count == 8)
        pixels[center+1] = 255
        let unknown = ScannerPreview(returns:[missing],camera:camera,range:2)
        let old = pixels
        let none = pixels.withUnsafeMutableBytes {
            unknown.blend(into:$0.baseAddress!,width:w,height:h,row:row)
        }
        precondition(none == 0 && old == pixels)
        let portrait = simd_float4x4(simd_quatf(angle:-.pi/2,axis:[0,0,1])) * camera
        let rotated = ScannerPreview(returns:[[-0.5,0.5,-1]],camera:portrait,range:2)
        pixels.withUnsafeMutableBytes { raw in
            _ = rotated.blend(into:raw.baseAddress!,width:w,height:h,row:row)
        }
        precondition(pixels[center+1] == 255 && pixels[row+6*4+3] == 255)
        print("PASS watch scanner aiming on empty map, near occlusion, holes, range, row stride and rotation")
    }
}
