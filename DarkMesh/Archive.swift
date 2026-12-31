import Foundation
import simd
#if os(iOS)
import os
#endif

/// DarkMesh v1. Little-endian, metres, right-handed, Y up. No Swift struct
/// padding on disk. World data is the optional opaque ARWorldMap archive.
struct ProjectStore {
    private static let magic: UInt32 = 0x314d4b44 // DKM1
    private static let maxWorld = 128 * 1024 * 1024
    private static let maxPath = 500_000

    private enum Issue: LocalizedError {
        case invalid, size, memory
        var errorDescription: String? {
            switch self {
            case .invalid: return "项目格式错误、版本不兼容或文件已损坏。"
            case .size: return "项目超出本机安全加载范围。"
            case .memory: return "当前可用内存不足，请释放内存后重试。"
            }
        }
    }

    private static func checkMemory(_ bytes: Int) throws {
        #if os(iOS) && !targetEnvironment(simulator)
        guard bytes + 128*1024*1024 < os_proc_available_memory() else { throw Issue.memory }
        #endif
    }

    private static func folder() throws -> URL {
        let fm = FileManager.default
        let url = try fm.url(for: .documentDirectory, in: .userDomainMask,
                             appropriateFor: nil, create: true).appendingPathComponent("DarkMesh", isDirectory: true)
        try fm.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    static func list() -> [URL] {
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: folder(), includingPropertiesForKeys: [.contentModificationDateKey],
            options: .skipsHiddenFiles
        ) else { return [] }
        func date(_ url: URL) -> Date {
            (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
        }
        return urls.filter { $0.pathExtension == "darkmesh" }.sorted { date($0) > date($1) }
    }

    static func save(name: String, geometry: Geometry, path: [SIMD3<Float>], world: Data?, directory: URL? = nil) throws -> URL {
        let n = geometry.samples.count, m = geometry.indices.count, w = world?.count ?? 0
        guard n <= Fusion.pointLimit, m <= Fusion.indexLimit, path.count <= maxPath, w <= maxWorld else {
            throw Issue.size
        }
        let base = name.components(separatedBy: CharacterSet(charactersIn: "/:\\").union(.controlCharacters))
            .joined(separator: "_").trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: ".")))
        let date = DateFormatter()
        date.locale = Locale(identifier: "en_US_POSIX")
        date.dateFormat = "yyyy-MM-dd HH-mm-ss"
        let prefix = String(base.unicodeScalars.prefix(42))
        let filename = "\(prefix.isEmpty ? "DarkMesh" : prefix) \(date.string(from: Date())) \(UUID().uuidString.prefix(5)).darkmesh"
        let url = try (directory ?? folder()).appendingPathComponent(filename)
        let size = 20 + n*16 + m*4 + path.count*12 + w
        try checkMemory(size)
        var data = Data(capacity: size)
        for value in [magic, UInt32(n), UInt32(m), UInt32(path.count), UInt32(w)] { data.write32(value) }
        for s in geometry.samples { data.writePoint(s.position); data.write32(s.time.bitPattern) }
        for i in geometry.indices { data.write32(i) }
        for p in path { data.writePoint(p) }
        if let world { data.append(world) }
        try data.write(to: url, options: .atomic)
        return url
    }

    static func load(_ url: URL) throws -> (geometry: Geometry, path: [SIMD3<Float>], world: Data?) {
        let attrs = try url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
        guard attrs.isRegularFile == true, let size = attrs.fileSize, size >= 20 else { throw Issue.invalid }
        guard size <= maxWorld + Fusion.pointLimit*16 + Fusion.indexLimit*4 + maxPath*12 + 20 else { throw Issue.size }
        // mappedIfSafe may still fall back to reading the entire file.
        try checkMemory(size)
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        guard data.count >= 20 else { throw Issue.invalid }
        return try data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            var offset = 0
            func read() -> UInt32 {
                defer { offset += 4 }
                return UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: offset, as: UInt32.self))
            }
            func scalar() -> Float { Float(bitPattern: read()) }
            func point() -> SIMD3<Float> { SIMD3(scalar(), scalar(), scalar()) }
            guard read() == magic else { throw Issue.invalid }
            let n = Int(read()), m = Int(read()), k = Int(read()), w = Int(read())
            guard n <= Fusion.pointLimit, m <= Fusion.indexLimit, k <= maxPath, w <= maxWorld,
                  m % 3 == 0, bytes.count == 20 + n*16 + m*4 + k*12 + w else { throw Issue.invalid }
            // Check again with the validated header before reserving arrays.
            // Allow for CPU/GPU geometry, voxel lookup, path and ARWorldMap
            // decoding while the old active project is still resident.
            let geometryBytes = n * MemoryLayout<Sample>.stride + m*4
            try checkMemory(geometryBytes*2 + n*48 + k*32 + w*3)
            var geometry = Geometry()
            var path = [SIMD3<Float>]()
            geometry.samples.reserveCapacity(n)
            geometry.indices.reserveCapacity(m)
            path.reserveCapacity(k)
            var newest = -Float.infinity
            for _ in 0..<n {
                let p = point(), t = scalar()
                guard simd_length_squared(p) < 4e8, abs(t) < 1e12 else { throw Issue.invalid }
                newest = max(newest, t)
                geometry.samples.append(Sample(position: p, time: t))
            }
            for i in geometry.samples.indices { geometry.samples[i].time -= newest }
            for _ in 0..<m {
                let idx = read()
                guard idx < UInt32(n) else { throw Issue.invalid }
                geometry.indices.append(idx)
            }
            for _ in 0..<k {
                let p = point()
                guard simd_length_squared(p) < 4e8 || p.x.isNaN else { throw Issue.invalid }
                path.append(p)
            }
            return (geometry, path, w > 0 ? data.subdata(in: offset..<bytes.count) : nil)
        }
    }

    /// Separate per-export directory so a subsequent share cannot overwrite
    /// files still being read by an earlier activity controller.
    static func export(geometry: Geometry, path: [SIMD3<Float>]) throws -> [URL] {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("DarkMesh-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        var complete = false
        defer { if !complete { try? fm.removeItem(at:dir) } }
        let ply = dir.appendingPathComponent("DarkMesh.ply")
        let obj = dir.appendingPathComponent("DarkMesh.obj")
        let csv = dir.appendingPathComponent("Path.csv")
        // Files stay private to this unique directory until all writes finish.
        // Stream in chunks so a large OBJ doesn't require a second map-sized
        // allocation (and another copy when converting the text to UTF-8).
        let chunk = 1 << 20
        func output(_ url:URL) throws -> FileHandle {
            try Data().write(to:url)
            return try FileHandle(forWritingTo:url)
        }
        let plyFile = try output(ply)
        defer { try? plyFile.close() }
        let objFile = try output(obj)
        defer { try? objFile.close() }
        let csvFile = try output(csv)
        defer { try? csvFile.close() }
        func flush(_ text:inout String, to file:FileHandle) throws {
            try file.write(contentsOf:Data(text.utf8))
            text.removeAll(keepingCapacity:true)
        }
        let header = """
        ply
        format binary_little_endian 1.0
        comment DarkMesh metres Y-up
        element vertex \(geometry.samples.count)
        property float x
        property float y
        property float z
        end_header

        """
        var cloud = Data(header.utf8)
        var model = "# DarkMesh metres Y-up\no Scan\n"
        for sample in geometry.samples {
            let p = sample.position
            cloud.writePoint(p)
            model += "v \(p.x) \(p.y) \(p.z)\n"
            if cloud.count >= chunk {
                try plyFile.write(contentsOf:cloud)
                cloud.removeAll(keepingCapacity:true)
            }
            if model.utf8.count >= chunk { try flush(&model,to:objFile) }
        }
        try plyFile.write(contentsOf:cloud)
        let faces = geometry.indices
        for i in stride(from: 0, to: faces.count, by: 3) {
            model += "f \(faces[i]+1) \(faces[i+1]+1) \(faces[i+2]+1)\n"
            if model.utf8.count >= chunk { try flush(&model,to:objFile) }
        }
        if faces.isEmpty {
            for i in geometry.samples.indices {
                model += "p \(i+1)\n"
                if model.utf8.count >= chunk { try flush(&model,to:objFile) }
            }
        }
        try flush(&model,to:objFile)
        var track = "index,segment,x_m,y_m,z_m\n"
        var section = 0
        for (i, p) in path.enumerated() {
            guard simd_length_squared(p).isFinite else { section += 1; continue }
            track += "\(i),\(section),\(p.x),\(p.y),\(p.z)\n"
            if track.utf8.count >= chunk { try flush(&track,to:csvFile) }
        }
        try flush(&track,to:csvFile)
        complete = true
        return [ply, obj, csv]
    }
}

private extension Data {
    mutating func write32(_ value: UInt32) {
        Swift.withUnsafeBytes(of: value.littleEndian) { append(contentsOf: $0) }
    }
    mutating func writePoint(_ p: SIMD3<Float>) {
        write32(p.x.bitPattern)
        write32(p.y.bitPattern)
        write32(p.z.bitPattern)
    }
}
