import simd

/// Render an ephemeral aiming layer into the small BGRA thumbnail only.
/// Coordinates stay in the current optical frame, independent of localization.
struct ScannerPreview {
    let returns: [SIMD3<Float>]
    let camera: simd_float4x4
    let range: Float

    @discardableResult
    func blend(into bytes: UnsafeMutableRawPointer, width: Int, height: Int, row: Int) -> Int {
        guard width > 0, height > 0, row >= 4 * width, range.isFinite, range > 0 else { return 0 }
        var z = [Float](repeating:.infinity,count:width*height)
        let sx = Float(width)*0.5, sy = Float(height)*0.5
        for point in returns {
            let depth = -point.z
            guard depth > 0, depth <= range else { continue }
            let projected = camera * SIMD4(point,1)
            guard projected.w > 0, projected.z >= 0, projected.z <= projected.w else { continue }
            let u = projected.x/projected.w, v = projected.y/projected.w
            guard abs(u) < 1, abs(v) < 1 else { continue }
            let x = min(width-1,Int((1+u)*sx)), y = min(height-1,Int((1-v)*sy))
            let index = y*width+x
            z[index] = min(z[index],depth)
        }
        var count = 0
        for y in 0..<height {
            let line = bytes.advanced(by:y*row).assumingMemoryBound(to:UInt8.self)
            for x in 0..<width {
                let d = z[y*width+x]
                guard d.isFinite else { continue }
                let intensity = 1 - 0.67 * min(1,d/range)
                let base = x*4
                // Cyan live returns, warm near highlights. Keep brighter
                // captured points visible in the phone's original color.
                let near = d < min(0.45,range*0.38)
                line[base] = max(line[base],UInt8((near ? 50 : 205)*intensity))
                line[base+1] = max(line[base+1],UInt8((near ? 167 : 164)*intensity))
                line[base+2] = max(line[base+2],UInt8((near ? 240 : 32)*intensity))
                line[base+3] = 255
                count += 1
            }
        }
        return count
    }
}
