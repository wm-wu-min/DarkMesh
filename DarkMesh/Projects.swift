import ARKit

private struct Mapping: Codable {
    let archive: Data
    let columns: [SIMD4<Float>]
    init(_ map: ARWorldMap,_ transform: simd_float4x4) throws {
        archive = try NSKeyedArchiver.archivedData(withRootObject:map,requiringSecureCoding:true)
        columns = (0...3).map { transform[$0] }
    }
    func decode() throws -> (ARWorldMap,simd_float4x4)? {
        guard columns.count == 4, columns.allSatisfy({ simd_length($0).isFinite }),
              let map = try NSKeyedUnarchiver.unarchivedObject(ofClass:ARWorldMap.self,from:archive) else { return nil }
        return (map,simd_float4x4(columns:(columns[0],columns[1],columns[2],columns[3])))
    }
}

extension Engine {
    private func listProjects() {
        io.async { [model] in
            let urls = ProjectStore.list()
            DispatchQueue.main.async { model.projects = urls }
        }
    }
    private func finishIO(_ text: String) {
        worker.async { [self] in stats.busy = false; notice(text) }
    }

    func project(_ action: Action) {
        if case .list = action { listProjects(); return }
        guard !stats.busy else { return }
        let geometry = scene.memory, path = stats.singleFrame ? [] : scene.path, version = generation
        stats.busy = true
        switch action {
        case .export:
            io.async { [self] in
                do {
                    let files = try ProjectStore.export(geometry:geometry,path:path)
                    DispatchQueue.main.async { self.model.share = files }
                    finishIO("已生成 PLY、OBJ 和 CSV")
                } catch { finishIO(error.localizedDescription) }
            }
        case let .save(name):
            let transform = tracker.worldFromAR
            let save: (ARWorldMap?) -> Void = { [self] map in
                io.async { [self] in
                    do {
                        var data: Data?
                        if let map, let transform {
                            let encoder = PropertyListEncoder()
                            encoder.outputFormat = .binary
                            data = try? encoder.encode(Mapping(map,transform))
                        }
                        _ = try ProjectStore.save(name:name,geometry:geometry,path:path,world:data)
                        listProjects()
                        finishIO(data == nil ? "已保存 · 未获得重定位数据" : "已保存 · 包含重定位数据")
                    } catch { finishIO(error.localizedDescription) }
                }
            }
            if !usingDirect, scene.reliable, transform != nil, let frame = session.currentFrame,
               frame.worldMappingStatus == .mapped || frame.worldMappingStatus == .extending {
                session.getCurrentWorldMap { map,_ in save(map) }
            } else { save(nil) }
        case let .load(url):
            io.async { [self] in
                do {
                    let stored = try ProjectStore.load(url)
                    let mapping = stored.world.flatMap { try? PropertyListDecoder().decode(Mapping.self,from:$0).decode() }
                    worker.async { [self] in
                        stats.busy = false
                        guard generation == version else { notice("坐标系已变更，取消加载"); return }
                        scene.options.source = .automatic
                        resetWorld()
                        var g = stored.geometry
                        let time = seconds(CACurrentMediaTime())-4
                        for i in g.samples.indices { g.samples[i].time += time }
                        restoreProject(g, path:stored.path)
                        if let (map,matrix) = mapping {
                            initialMap = map
                            tracker.reset(worldFromAR:matrix)
                        } else { readOnly = true }
                        scene.options.mode = .map
                        scene.options.history = true
                        scene.options.style = .points
                        let settings = scene.options
                        DispatchQueue.main.async { self.model.options = settings }
                        start()
                        notice(readOnly ? "仅查看 · 无重定位数据，新建请重置坐标系" : "请回到保存位置，缓慢环顾以重定位")
                    }
                } catch { finishIO(error.localizedDescription) }
            }
        default: stats.busy = false
        }
    }
}
