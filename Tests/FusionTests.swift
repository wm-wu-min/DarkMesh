// Standalone macOS test executable, outside the application target.
// xcrun swiftc -O DarkMesh/{Types,Fusion,Archive}.swift Tests/FusionTests.swift -o /tmp/fusion-tests && /tmp/fusion-tests
import Foundation
import simd

@main
enum FusionTests {
    private static let identity = matrix_identity_float4x4
    static func grid(_ distance: Float, side n: Int = 5) -> DepthGrid {
        var points: [SIMD3<Float>] = []
        var triangles: [UInt32] = []
        for y in 0..<n {
            for x in 0..<n {
                let a = UInt32(points.count), w = UInt32(n)
                points.append([Float(x-n/2)*0.05*distance, Float(n/2-y)*0.05*distance, -distance])
                if x < n-1, y < n-1 {
                    triangles += [a, a+w, a+1, a+1, a+w, a+w+1]
                }
            }
        }
        return DepthGrid(width: n, height: n, points: points, triangles: triangles)
    }

    static func main() throws {
        let fusion = Fusion(), frame = grid(1)
        fusion.integrate(frame, pose: identity, time: 5, range: 0.5)
        precondition(fusion.count == 0)
        fusion.integrate(frame, pose: identity, time: 5, range: 3)
        precondition(fusion.overlap(frame,pose:identity,range:3) == 1)
        precondition(fusion.overlap(frame,pose:identity,range:0.5) == nil)
        precondition(fusion.overlap(grid(2),pose:identity,range:3) == 0)
        fusion.integrate(frame, pose: identity, time: 6, range: 3)
        precondition(fusion.count == 25 && fusion.geometry().indices.count == 96)
        precondition(fusion.geometry().samples.allSatisfy { $0.time == 6 })
        var pose = identity
        pose.columns.3.x = 3
        fusion.beginScan()
        fusion.integrate(frame, pose: pose, time: 7, range: 3)
        fusion.integrate(frame, pose: identity, time: 8, range: 3)
        fusion.endScan()
        precondition(fusion.count == 50 && fusion.canUndo)
        fusion.undo()
        precondition(fusion.count == 25 && !fusion.canUndo)
        precondition(fusion.geometry().samples.allSatisfy { $0.time == 6 })
        fusion.integrate(frame, pose: pose, time: 10, range: 3)
        fusion.erase(center: [3, 0, -1], radius: 0.02)
        let mesh = fusion.geometry()
        precondition(mesh.samples.count == 49)
        precondition(mesh.indices.count == 174 && mesh.indices.allSatisfy { $0 < 49 })
        fusion.expire(before: 9)
        precondition(fusion.count == 24 && fusion.geometry().indices.count == 78)
        fusion.clear()
        fusion.integrate(frame, pose: identity, time: 10, range: 3)
        for t in 11...13 {
            fusion.integrate(grid(2), pose: identity, time: Float(t), range: 3)
        }
        precondition(fusion.count == 41) // Erode only nine confirmed interior rays.
        fusion.restore(mesh)
        precondition(fusion.count == 49)
        try archive(mesh)
        print("PASS fusion, pose, undo, expiry, erasure, visibility, project round trip, export")
    }

    static func archive(_ mesh: Geometry) throws {
        let path: [SIMD3<Float>] = [.zero, .init(repeating: .nan), [1, 2, 3]]
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }
        let blob = Data([1,2,3,4])
        let url = try ProjectStore.save(name: "../房间一", geometry: mesh, path: path, world: blob, directory: dir)
        let loaded = try ProjectStore.load(url)
        precondition(loaded.world == blob && loaded.path.count == 3 && loaded.path[1].x.isNaN)
        precondition(loaded.geometry.indices == mesh.indices)
        precondition(loaded.geometry.samples.first?.time == -4 && loaded.geometry.samples.last?.time == 0)
        precondition(loaded.geometry.samples.map(\.position) == mesh.samples.map(\.position))
        let urls = try ProjectStore.export(geometry: mesh, path: path)
        defer { try? fm.removeItem(at: urls[0].deletingLastPathComponent()) }
        let ply = try Data(contentsOf: urls[0])
        let header = ply.range(of: Data("end_header\n".utf8))!
        precondition(ply.count-header.upperBound == mesh.samples.count * 12)
        let obj = try String(contentsOf: urls[1], encoding: .utf8)
        precondition(obj.split(separator: "\n").filter { $0.hasPrefix("f ") }.count == mesh.indices.count / 3)
        let csv = try String(contentsOf: urls[2], encoding: .utf8)
        precondition(csv.contains("2,1,1.0,2.0,3.0"))
        try Data(repeating: 0, count: 23).write(to: url)
        precondition((try? ProjectStore.load(url)) == nil)
    }
}
