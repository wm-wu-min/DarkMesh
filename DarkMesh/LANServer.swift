import Darwin
import Foundation
import Network

/// Foreground transport only. The owner authenticates each opaque request
/// and supplies the sealed reply. All state and callbacks run on main.
final class LANServer {
    var receive: ((Data, @escaping (Data?) -> Void) -> Void)?
    var status: ((String?, String?) -> Void)?

    private var monitor: NWPathMonitor?
    private var listener: NWListener?
    private var lan: WiFi?
    private var clients = [ObjectIdentifier: NWConnection]()

    func start() {
        if monitor != nil { refresh(); return }
        let watcher = NWPathMonitor(requiredInterfaceType: .wifi)
        monitor = watcher
        watcher.pathUpdateHandler = { [weak self, weak watcher] _ in
            guard let self, let watcher, self.monitor === watcher else { return }
            self.refresh()
        }
        watcher.start(queue: .main)
        refresh()
    }

    func stop() {
        guard let monitor else { return }
        monitor.cancel()
        self.monitor = nil
        lan = nil
        close()
        status?(nil, nil)
    }

    private func close() {
        listener?.cancel()
        listener = nil
        for connection in clients.values { connection.cancel() }
        clients.removeAll()
    }

    private func refresh() {
        guard let wifi = WiFi.current() else {
            close()
            lan = nil
            status?(nil, "请让 iPhone 连接 Wi-Fi")
            return
        }
        guard lan != wifi || listener == nil else { return }
        close()
        lan = wifi
        let parameters = NWParameters.tcp
        // Explicit Wi-Fi binding would exclude requests proxied by the phone
        // back to its own address over lo0. Check both endpoints on acceptance.
        parameters.prohibitedInterfaceTypes = [.cellular, .wiredEthernet, .other]
        (parameters.defaultProtocolStack.internetProtocol as? NWProtocolIP.Options)?.version = .v4
        parameters.allowLocalEndpointReuse = true
        do {
            let server = try NWListener(using: parameters, on: 48732)
            listener = server
            server.stateUpdateHandler = { [weak self, weak server] state in
                guard let self, let server, self.listener === server else { return }
                switch state {
                case .ready: self.status?(wifi.address.debugDescription, nil)
                case .waiting(let error): self.status?(nil, error.localizedDescription)
                case .failed(let error):
                    self.close()
                    self.status?(nil, error.localizedDescription)
                default: break
                }
            }
            server.newConnectionHandler = { [weak self, weak server] connection in
                guard let self, let server, self.listener === server,
                      self.clients.count < 4, wifi.allows(connection.endpoint) else {
                    connection.cancel()
                    return
                }
                self.accept(connection, wifi)
            }
            server.start(queue: .main)
        } catch {
            status?(nil, error.localizedDescription)
        }
    }

    private func accept(_ connection: NWConnection, _ wifi: WiFi) {
        clients[ObjectIdentifier(connection)] = connection
        connection.stateUpdateHandler = { [weak self, weak connection] state in
            guard let self, let connection, self.active(connection) else { return }
            switch state {
            case .ready:
                guard let path = connection.currentPath, wifi.allows(path) else {
                    self.end(connection)
                    return
                }
                connection.stateUpdateHandler = nil
                self.read(connection, Data())
            case .cancelled, .failed: self.end(connection)
            default: break
            }
        }
        connection.start(queue: .main)
        // One absolute deadline covers partial headers, body, capture and send.
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self, weak connection] in
            if let connection { self?.end(connection) }
        }
    }

    private func active(_ connection: NWConnection) -> Bool {
        clients[ObjectIdentifier(connection)] != nil
    }

    private func end(_ connection: NWConnection) {
        clients.removeValue(forKey: ObjectIdentifier(connection))
        connection.cancel()
    }

    private func read(_ connection: NWConnection, _ prefix: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 6144 - prefix.count) {
            [weak self, weak connection] chunk, _, eof, error in
            guard let self, let connection, self.active(connection) else { return }
            guard let chunk, !chunk.isEmpty, error == nil else { self.end(connection); return }
            let bytes = prefix + chunk
            switch LANRequest.parse(bytes) {
            case .more where !eof: self.read(connection, bytes)
            case .invalid, .more: self.reply(connection, "400 Bad Request")
            case .body(let body):
                guard let receive = self.receive else { self.reply(connection, "403 Forbidden"); return }
                receive(body) { [weak self, weak connection] data in
                    DispatchQueue.main.async { [weak self, weak connection] in
                        guard let self, let connection, self.active(connection) else { return }
                        if let data { self.reply(connection, "200 OK", data) }
                        else { self.reply(connection, "403 Forbidden") }
                    }
                }
            }
        }
    }

    private func reply(_ connection: NWConnection, _ code: String, _ data: Data = Data()) {
        let header = "HTTP/1.1 \(code)\r\nContent-Length: \(data.count)\r\n" +
            "Content-Type: application/octet-stream\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n"
        connection.send(content: Data(header.utf8) + data, completion: .contentProcessed {
            [weak self, weak connection] _ in
            if let connection { self?.end(connection) }
        })
    }

    private struct WiFi: Equatable {
        let address: IPv4Address
        let mask: UInt32

        static func current() -> WiFi? {
            var list: UnsafeMutablePointer<ifaddrs>?
            guard getifaddrs(&list) == 0, let first = list else { return nil }
            defer { freeifaddrs(first) }
            for entry in sequence(first: first, next: { $0.pointee.ifa_next }) {
                let item = entry.pointee
                guard String(cString: item.ifa_name) == "en0", item.ifa_flags & UInt32(IFF_UP) != 0,
                      let ip = item.ifa_addr, ip.pointee.sa_family == AF_INET,
                      let netmask = item.ifa_netmask else { continue }
                var raw = ip.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr }
                let mask = netmask.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr }
                guard raw != 0, mask != 0, let address = IPv4Address(Data(bytes: &raw, count: 4)) else { continue }
                return WiFi(address: address, mask: mask)
            }
            return nil
        }

        func allows(_ endpoint: NWEndpoint) -> Bool {
            guard case .hostPort(.ipv4(let peer), _) = endpoint else { return false }
            if peer.isLoopback { return true }
            let remote = peer.rawValue.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }
            let local = address.rawValue.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }
            return (remote & mask) == (local & mask)
        }

        func allows(_ path: NWPath) -> Bool {
            guard case .hostPort(.ipv4(let local), _)? = path.localEndpoint else { return false }
            if path.usesInterfaceType(.loopback) {
                return local.isLoopback || local.rawValue == address.rawValue
            }
            return path.usesInterfaceType(.wifi) && local.rawValue == address.rawValue
        }
    }
}

/// Only accept a single length-delimited POST, never chunked or pipelined.
private enum LANRequest {
    case more, invalid, body(Data)
    static func parse(_ bytes: Data) -> LANRequest {
        guard let split = bytes.range(of: Data("\r\n\r\n".utf8)) else {
            return bytes.count < 4096 ? .more : .invalid
        }
        guard split.upperBound <= 4096,
              let text = String(data: bytes[..<split.lowerBound], encoding: .ascii) else { return .invalid }
        let lines = text.components(separatedBy: "\r\n")
        guard lines.first == "POST /dm HTTP/1.1" || lines.first == "POST /dm HTTP/1.0" else { return .invalid }
        var length: Int?
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":"), colon != line.startIndex,
                  line[..<colon].allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }),
                  line.utf8.allSatisfy({ (32...126).contains($0) || $0 == 9 }) else { return .invalid }
            switch line[..<colon].lowercased() {
            case "content-length":
                let number = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                guard length == nil, number.allSatisfy(\.isNumber),
                      let value = Int(number), (1...2048).contains(value) else { return .invalid }
                length = value
            case "transfer-encoding", "content-encoding": return .invalid
            default: break
            }
        }
        guard let length, bytes.count <= split.upperBound + length else { return .invalid }
        return bytes.count == split.upperBound + length ? .body(Data(bytes.suffix(length))) : .more
    }
}
