// Synthetic tests only. swiftc -O DarkMesh/{Types,ExposureControl,Alignment,Fusion,Archive}.swift Tests/AlignmentTests.swift -o .build/testAlignment
import Foundation
import simd

@main enum AlignmentTests {
    typealias P = SIMD3<Float>
    static func rejected(_ body: () throws -> Alignment.Solution) {
        do { _ = try body(); preconditionFailure("Ambiguous transform accepted") }
        catch { precondition(!error.localizedDescription.isEmpty) }
    }

    static func check(_ depth: Float) throws {
        let q = simd_quatf(angle:2.84,axis:simd_normalize(P(1,-2,3)))
        let shift = P(1.5,0.25,-3.25)
        func map(_ p: P) -> P { q.act(p)+shift }
        let step = depth*0.028
        var cloud = [P]()
        for j in -10...10 {
            for i in -13...13 {
                let dx = Float(i)*step, dy = Float(j)*step
                let z = -depth + max(dx,0)*0.35 + min(dy,0)*0.2
                cloud.append([dx,dy,z])
            }
        }
        let from = [cloud[0], cloud[25],cloud[510]]
        let to = from.map(map)
        let surface = cloud.map(map)
        let unknown = P(repeating:.nan)
        let fit = try Alignment.solve(local:from,world:to,measured:cloud+[unknown],reference:surface+[unknown])
        precondition(fit.rms < 0.00001 && fit.overlap == 1)
        precondition(abs(simd_determinant(fit.transform)-1) < 0.00001)
        for (i,p) in cloud.enumerated() {
            precondition(simd_distance(fit.transform * SIMD4(p,1),SIMD4(surface[i],1)) < 0.00002)
        }
        // A later camera pose must use the transform at freeze time. Verify
        // that the registered scene can be continued, saved and reopened.
        let frozen = simd_float4x4(simd_quatf(angle:0.8,axis:[0,1,0]))
        let worldFromLocal = fit.transform * frozen.inverse
        var next = frozen
        next.columns.3 = SIMD4(0.025,0,0,1)
        let nextPose = worldFromLocal * next
        precondition(simd_distance(nextPose.columns.3,fit.transform.columns.3) > 0.024)
        let layer = Fusion()
        layer.restore(Geometry(samples:surface.map { Sample(position:$0,time:0) }))
        layer.retainFineDetail()
        let grid = DepthGrid(width:27,height:21,points:cloud,triangles:[0,1,27])
        let oldCount = layer.count
        layer.beginScan()
        layer.integrate(grid,pose:nextPose,time:1,range:5,policy:.accumulate)
        layer.endScan()
        precondition(layer.count > oldCount && layer.detailed)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:true)
        defer { try? FileManager.default.removeItem(at:dir) }
        let file = try ProjectStore.save(name:"Alignment",geometry:layer.geometry(),path:[shift],world:nil,directory:dir)
        let reopened = try ProjectStore.load(file)
        precondition(reopened.geometry.samples.count == layer.count && reopened.path == [shift])
        layer.undo()
        precondition(layer.count == oldCount)
        let bias = P(0.2,-0.1,0.18)*step
        let outside = [P](repeating:[0,1,-5],count:100)
        let adjusted = try Alignment.solve(local:from,world:to.map { $0+bias },
                                          measured:cloud+outside,reference:surface)
        precondition(adjusted.overlap > 0.8 && adjusted.overlap < 0.9)
        precondition(simd_distance(adjusted.transform[3],SIMD4(shift,1)) < 0.0001)

        rejected { try Alignment.solve(local:[from[0],from[0],from[1]],world:to,measured:cloud,reference:surface) }
        rejected { try Alignment.solve(local:[from[0],from[1],unknown],world:to,measured:cloud,reference:surface) }
        rejected { try Alignment.solve(local:from,world:to.map { $0*1.6 },measured:cloud,reference:surface) }
        rejected { try Alignment.solve(local:from,world:to,measured:cloud,reference:surface.map { $0+P(4,2,1) }) }
        rejected { try Alignment.solve(local:from,world:to,measured:[P](repeating:from[0],count:500),reference:surface) }
        rejected { try Alignment.solve(local:from,world:to,measured:[unknown],reference:surface) }
        rejected { try Alignment.solve(local:from,world:to,measured:cloud,reference:[unknown]) }
    }

    static func main() throws {
        try check(0.3)
        try check(2.0)
        print("PASS rigid alignment, near and room scale, refinement and false-match gates")
    }
}
