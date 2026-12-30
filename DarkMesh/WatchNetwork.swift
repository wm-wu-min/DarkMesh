import SwiftUI
import WatchConnectivity

/// Listener and authorization state are confined to the main queue.
final class WatchNetwork: ObservableObject {
    static let shared = WatchNetwork()
    let identity = PreviewLink.device()
    private let server = LANServer()
    private(set) var active = false
    private weak var relay: WatchRelay?
    @Published private(set) var address: String?
    @Published private(set) var error: String?
    @Published private(set) var pendingCode: String?
    @Published private(set) var paired = UserDefaults.standard.data(forKey:"watchPublic")
    @Published var enabled = UserDefaults.standard.object(forKey:"watchLAN") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(enabled, forKey:"watchLAN")
            listen()
        }
    }
    private var pendingKey:Data?
    private var seen = [String:Date]()
    private var lastInvite = Date.distantPast
    private var lastHello = Date.distantPast

    private init() {
        server.status = { [weak self] ip, error in
            guard let self, self.enabled, self.active else { return }
            self.address = ip
            self.error = error
            self.advertise()
        }
        server.receive = { [weak self] data, reply in
            guard let self else { reply(nil); return }
            self.receive(data,reply)
        }
    }

    func attach(_ relay:WatchRelay, active:Bool) {
        self.relay = relay
        self.active = active
        listen()
    }

    private func listen() {
        if enabled && active {
            server.start()
        } else {
            server.stop()
            address = nil
            clearInvite()
        }
    }

    func advertise() {
        guard enabled, active, let address, WCSession.isSupported() else { return }
        let session = WCSession.default
        guard session.activationState == .activated, session.isPaired, session.isWatchAppInstalled else { return }
        try? session.updateApplicationContext(["host":address,"phonePublic":identity.publicKey])
    }

    func trust(_ peer:Data) {
        guard peer.count == 32 else { return }
        paired = peer
        UserDefaults.standard.set(peer,forKey:"watchPublic")
        clearInvite()
    }

    func allow() {
        if let pendingKey, Date().timeIntervalSince(lastInvite) < 60 { trust(pendingKey) }
        else { clearInvite() }
    }

    func forget() {
        UserDefaults.standard.set(true,forKey:"watchLANRevoked")
        paired = nil
        UserDefaults.standard.removeObject(forKey:"watchPublic")
        clearInvite()
    }

    private func clearInvite() {
        pendingKey = nil
        pendingCode = nil
    }

    private func receive(_ body:Data,_ reply:@escaping (Data?) -> Void) {
        guard enabled, active, let relay, body.count >= 32 else { reply(nil); return }
        let peer = Data(body.prefix(32))
        if body.count == 32 || peer != paired {
            // The first contact discloses only the phone's public key. An
            // untrusted address alone never authorizes a frame or a shutter.
            if peer != paired, Date().timeIntervalSince(lastHello) > 0.65 {
                lastHello = Date()
                if (pendingKey == nil || Date().timeIntervalSince(lastInvite) > 60),
                   let secret = try? identity.secret(peer) {
                    pendingKey = peer
                    pendingCode = PreviewLink.code(secret)
                    lastInvite = Date()
                }
            }
            reply(identity.publicKey)
            return
        }
        guard let secret = try? identity.secret(peer),
              let fields = try? PreviewLink.open(Data(body.dropFirst(32)),secret,reply:false),
              let request = fields["id"] as? String, request.count == 36,
              let instant = fields["time"] as? Double,
              abs(Date().timeIntervalSince1970-instant) < 5, seen[request] == nil else { reply(nil); return }
        seen = seen.filter { Date().timeIntervalSince($0.value) < 12 }
        guard seen.count < 200 else { reply(nil); return }
        seen[request] = Date()
        relay.respond(fields) { [weak self] response in
            guard let self, self.active, self.enabled, self.paired == peer else { reply(nil); return }
            var result = response
            result["id"] = request
            reply(try? PreviewLink.seal(result,secret,reply:true))
        }
    }
}

struct WatchNetworkSettings: View {
    @ObservedObject var network = WatchNetwork.shared
    var body: some View {
        Section {
            Toggle("手表 Wi-Fi 备用连接",isOn:$network.enabled)
            if network.enabled {
                if let ip = network.address {
                    LabeledContent("手机地址") { Text(ip).monospacedDigit().textSelection(.enabled) }
                } else { Text(network.error ?? "等待 Wi-Fi 地址").foregroundStyle(.secondary) }
                if let code = network.pendingCode {
                    Text("仅在自己的手表显示相同数字时允许")
                    Text(code).font(.title2.monospacedDigit().bold())
                    Button("数字一致，允许此手表") { network.allow() }
                }
                if network.paired != nil {
                    Button("取消当前手表的局域网授权", role:.destructive) { network.forget() }
                }
            }
        } header: { Text("Apple Watch") }
        footer: { Text("配对通道不可用时自动尝试同一 Wi-Fi。首次无法同步地址时，在手表点 Wi-Fi 并输入这里的地址，再核对数字。仅在手机前台提供加密预览和快门。") }
    }
}
