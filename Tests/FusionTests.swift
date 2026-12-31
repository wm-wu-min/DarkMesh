// Standalone macOS test executable, outside the application target.
// xcrun swiftc -O DarkMesh/{Types,ExposureControl,Fusion,MemoryPressure,Archive}.swift Tests/FusionTests.swift -o /tmp/fusion-tests && /tmp/fusion-tests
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
        return DepthGrid(width: n, height: n, points: points, triangles: triangles,
                         intrinsics: [20,20,Float(n/2),Float(n/2)])
    }

    static func main() throws {
        try rescan()
        try largeSpace()
        try pressure()
        rollingCapture()
        try preferences()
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

    static func rescan() throws {
        let f = Fusion()
        var old = grid(1)
        // Keep only a 3x3 foreground patch. The surrounding wall is seen later.
        for i in old.points.indices where i%5 == 0 || i%5 == 4 || i/5 == 0 || i/5 == 4 {
            old.points[i] = .init(repeating:.nan)
        }
        f.integrate(old, pose: identity, time: 1, range: 3, policy: .rescan)
        let patch = f.geometry()
        precondition(f.count == 9 && patch.indices.count == 24)
        let wall = grid(2)
        func apply(_ g: DepthGrid, _ policy: Fusion.UpdatePolicy, _ range: Float = 3) {
            f.integrate(g, pose: identity, time: 2, range: range, policy: policy)
        }
        func oldPoints() -> Int { f.geometry().samples.filter { $0.position.z == -1 }.count }
        for _ in 0..<5 { apply(wall,.accumulate) }
        precondition(oldPoints() == 9 && f.count == 34)
        f.restore(patch)
        f.beginScan()
        apply(wall,.rescan)
        f.endScan()
        precondition(f.count == 25 && oldPoints() == 0 && f.geometry().indices.count == 96)
        precondition(f.geometry().indices.allSatisfy { $0 < 25 })
        f.undo()
        precondition(patch.indices == f.geometry().indices && oldPoints() == 9)
        apply(grid(0.6),.rescan) // nearer object occludes the old one
        precondition(oldPoints() == 9)
        f.restore(patch)
        apply(wall,.rescan,1.5)
        precondition(oldPoints() == 9)
        apply(grid(1.04),.rescan)
        precondition(oldPoints() == 9)
        var gap = wall
        gap.points[12] = .init(repeating:.nan)
        f.restore(patch)
        apply(gap,.rescan)
        precondition(oldPoints() == 5) // center plus its four uncertain neighbors
        f.restore(patch)
        var pose = identity
        pose.columns.3.x = 4
        f.integrate(wall,pose:pose,time:2,range:3,policy:.rescan)
        precondition(oldPoints() == 9)
        // One manual capture must check the tail, even beyond the night-mode budget.
        var distant = (0..<20_100).map { Sample(position:[Float($0)*0.03+5,0,-1],time:0) }
        distant.append(contentsOf:patch.samples)
        f.restore(Geometry(samples:distant))
        apply(wall,.rescan)
        precondition(oldPoints() == 20_100 && f.count == 20_125)
        // Move the camera laterally: only the visible part can be removed.
        f.restore(patch)
        pose.columns.3.x = 0.05
        f.integrate(wall,pose:pose,time:2,range:3,policy:.rescan)
        precondition(oldPoints() == 3)
        print("PASS single rescan, accumulation, faces, undo, missing returns, occlusion, camera motion and large maps")
    }

    static func largeSpace() throws {
        var settings = Options()
        precondition(settings.permanent && settings.pointBudget == 960_000)
        settings.retention = 7200
        settings.permanent = true
        precondition(settings.retention == 0 && settings.updateMovedObjects && settings.updateNightObjects)
        settings.updateMovedObjects = false
        settings.pointBudget = 1_920_000
        var restored = try JSONDecoder().decode(Options.self,from:JSONEncoder().encode(settings))
        precondition(restored.permanent && !restored.updateMovedObjects && restored.updateNightObjects)
        restored.permanent = false
        precondition(restored.retention == 7200 && restored.pointBudget == 1_920_000)
        restored.updateNightObjects = false
        restored.updateMovedObjects = true
        restored.permanent = true
        precondition(restored.updateMovedObjects && !restored.updateNightObjects)
        print("PASS permanent memory and independent active/night rescan policies")

        // Each real application path still receives only hardware frames.
        // Here 18 translated test patches exceed the old 240k limit.
        let frame = grid(0.6,side:128)
        var pose = identity
        let layer = Fusion()
        func add(_ x:Int,_ limit:Int) {
            pose.columns.3.x = Float(x)*6
            layer.integrate(frame,pose:pose,time:Float(x*3600),range:4,policy:.accumulate,budget:limit)
        }
        for i in 0..<18 { add(i,960_000) }
        let full = layer.geometry()
        precondition(full.samples.count > 240_000 && layer.voxel == 0.025)
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at:dir,withIntermediateDirectories:true)
        defer { try? fm.removeItem(at:dir) }
        let url = try ProjectStore.save(name:"Large",geometry:full,path:[],world:nil,directory:dir)
        let copy = try ProjectStore.load(url).geometry
        precondition(copy.samples.count == full.samples.count && copy.indices == full.indices)
        layer.beginScan()
        add(18,240_000)
        layer.endScan()
        let merged = layer.geometry()
        precondition(layer.count <= 240_000 && layer.voxel > 0.025 && !layer.capacityReached)
        let rooms = Set(merged.samples.map { Int(($0.position.x/6).rounded()) })
        precondition(rooms == Set(0...18))
        var surfaced = Set<Int>()
        for i in stride(from:0,to:merged.indices.count,by:3) {
            let ids = merged.indices[i..<(i+3)]
            let x = ids.map { Int((merged.samples[Int($0)].position.x/6).rounded()) }
            precondition(x[0] == x[1] && x[1] == x[2])
            surfaced.insert(x[0])
        }
        precondition(surfaced == rooms)
        let reloaded = Fusion()
        reloaded.restore(merged,spacing:layer.voxel)
        precondition(reloaded.voxel == layer.voxel && reloaded.count == layer.count)
        layer.undo()
        precondition(layer.voxel == 0.025 && layer.count == full.samples.count)
        precondition(layer.geometry().indices == full.indices)
        print("PASS large archive, coarsening, 19 disconnected regions, faces and undo · \(full.samples.count) -> \(merged.samples.count)")

        let bounded = Fusion()
        let one = DepthGrid(width:1,height:1,points:[[0,0,-1]],triangles:[])
        for i in 0..<4 {
            pose.columns.3.x = Float(i)
            bounded.integrate(one,pose:pose,time:Float(i),range:3,policy:.accumulate,budget:3)
        }
        precondition(bounded.capacityReached && bounded.geometry().samples.map(\.position.x) == [0,1,2])
        bounded.integrate(one,pose:pose,time:5,range:3,policy:.accumulate,budget:4)
        precondition(!bounded.capacityReached && bounded.count == 4)
        bounded.expire(before:2)
        precondition(bounded.count == 2)
        bounded.clear()
        precondition(bounded.voxel == 0.025 && bounded.count == 0)
        print("PASS hard capacity preserves prior regions, budget growth, explicit expiry and clear")
    }

    static func pressure() throws {
        let f = Fusion()
        let patch = DepthGrid(width:2,height:2,
            points:[[0,0,-1],[0.101,0,-1],[0,0.1,-1],[0.101,0.1,-1]],
            triangles:[0,1,2,1,3,2])
        func insert(_ points:[SIMD3<Float>], _ stamp:Float) {
            f.integrate(DepthGrid(width:points.count,height:1,points:points,triangles:[]),
                        pose:identity,time:stamp,range:3,policy:.accumulate)
        }
        f.integrate(patch,pose:identity,time:1,range:3)
        insert([patch.points[1]],2)
        insert([patch.points[0]],3) // The oldest acquired voxel now has the newest timestamp.
        f.beginScan()
        let before = f.geometry()
        precondition(f.evictOldest(-1) == 0 && f.evictOldest(0) == 0 && f.canUndo)
        precondition(f.evictOldest(1) == 1 && !f.canUndo)
        precondition(before.samples.count == 4 && before.indices.count == 6)
        precondition(f.geometry().samples.map(\.time) == [2,1,1])
        precondition(f.geometry().indices == [0,2,1])
        f.beginScan() // Pressure release cannot start a second checkpoint during a hold.
        precondition(!f.canUndo)
        insert([[0.11,0,-1]],4)
        precondition(f.count == 3 && abs(f.geometry().samples[0].position.x-0.104) < 0.00001)
        f.endScan()
        f.beginScan()
        precondition(f.canUndo)
        precondition(f.evictOldest(Int.max) == 3 && f.count == 0 && !f.canUndo)
        f.endScan()
        f.integrate(patch,pose:identity,time:5,range:3)
        precondition(f.count == 4 && f.geometry().indices == patch.triangles)
        print("PASS FIFO recovery, incident faces, weighted fusion, active hold and undo invalidation")

        precondition(Fusion.pointLimit*MemoryLayout<Sample>.stride < 256*1024*1024)
        precondition(Fusion.indexLimit*4 < 256*1024*1024)
        let hi:UInt32 = 1 << 21
        // The original bit-packed key collapsed the first two faces.
        let keys: Set = [FaceKey(0,hi+1,hi+2), FaceKey(hi,hi+1,hi+2), FaceKey(hi+1,hi,hi+2)]
        precondition(keys.count == 2)
        let n = Int(hi)+3
        let indices:[UInt32] = [0,hi+1,hi+2,hi,hi+1,hi+2]
        let large = Geometry(samples:Array(repeating:Sample(position:[0,0,-1],time:4),count:n),indices:indices)
        let fm = FileManager.default
        let url = try ProjectStore.save(name:"Extended",geometry:large,path:[],world:nil,directory:fm.temporaryDirectory)
        defer { try? fm.removeItem(at:url) }
        let copy = try ProjectStore.load(url)
        precondition(copy.geometry.indices == indices && copy.geometry.samples.count == n)
        print("PASS DKM1 beyond 2^21 points, full-width face identities and buffer bounds")

        let sample = Sample(position:[0,0,-1],time:0)
        let many = Geometry(samples:Array(repeating:sample,count:100_000))
        let files = try ProjectStore.export(geometry:many,path:[])
        defer { try? fm.removeItem(at:files[0].deletingLastPathComponent()) }
        let ply = try Data(contentsOf:files[0])
        let header = ply.range(of:Data("end_header\n".utf8))!
        precondition(ply.count == header.upperBound + many.samples.count*12)
        let obj = try String(contentsOf:files[1],encoding:.utf8)
        precondition(obj.hasSuffix("p 100000\n") && obj.split(separator:"\n").count == 200_002)
        print("PASS chunked mesh and cloud export across buffer boundaries")
    }

    static func rollingCapture() {
        let patch = grid(0.6,side:128)
        let layer = Fusion()
        var pressure = MemoryPressure()
        func add(_ index:Int) {
            var pose = identity
            pose[3].x = Float(index%16)*6
            pose[3].z = Float(index/16)*6
            layer.integrate(patch,pose:pose,time:Float(index),range:4,policy:.accumulate)
        }
        for frame in 0..<132 { add(frame) }
        let count = layer.count, size = patch.points.count
        precondition(count == size*132 && count > (1<<21))
        precondition(layer.geometry().indices.count == 132*patch.triangles.count)
        add(0)
        layer.beginScan()
        let removal = pressure.removal(enabled:true,points:count,indices:layer.geometry().indices.count,
                                      incoming:size,maxPoints:Fusion.pointLimit,
                                      available:560*MemoryPressure.mb,warning:false,now:133)
        precondition(removal == 33*size && layer.evictOldest(removal) == removal)
        precondition(!layer.canUndo && layer.geometry().samples.first?.time == 33)
        add(132)
        layer.endScan()
        let remainder = layer.geometry()
        precondition(layer.count == 100*size && remainder.samples.last?.time == 132)
        precondition(remainder.indices.count == 100*patch.triangles.count)
        precondition(remainder.indices.max() == UInt32(layer.count-1))
        print("PASS rolling capture \(count) points, reclaimed \(removal), resumed at \(layer.count) with \(remainder.indices.count/3) faces")
    }

    static func preferences() throws {
        var options = Options()
        options.scanRange = 3.25
        let legacy = try JSONEncoder().encode(options)
        var decoded = try JSONDecoder().decode(Options.self,from:legacy)
        precondition(decoded.updateMovedObjects && decoded.scanRange == 3.25)
        decoded.updateMovedObjects = false
        let restored = try JSONDecoder().decode(Options.self,from:JSONEncoder().encode(decoded))
        precondition(!restored.updateMovedObjects && restored.scanRange == 3.25)
        var front = restored
        front.source = .trueDepth
        front.nearLimit = 0.45
        let settings = try JSONDecoder().decode(Options.self,from:JSONEncoder().encode(front))
        precondition(settings.front && settings.directDepth && settings.captureLimit == 0.45)
        front.source = .automatic
        precondition(!front.directDepth && front.captureLimit == 3.25)
        let patch = DepthGrid(width:2,height:1,points:[[0,0,-0.30],[0.006,0,-0.30]],triangles:[])
        let detail = Fusion(closeUp:true), room = Fusion()
        for f in [detail,room] { f.integrate(patch,pose:identity,time:0,range:0.4) }
        precondition(detail.count == 2 && room.count == 1)
        print("PASS close-range fusion resolution and sensor settings")
        print("PASS previous preferences and persistent rescan toggle")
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
