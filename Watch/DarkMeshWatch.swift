import SwiftUI
import WatchKit
import WatchConnectivity

@main
struct DarkMeshWatch: App {
    @StateObject private var monitor = PreviewMonitor()
    @Environment(\.scenePhase) private var phase

    var body: some Scene {
        WindowGroup {
            Viewfinder(monitor:monitor)
                .onChange(of:phase, initial:true) {
                    monitor.run(phase == .active)
                }
        }
    }
}

private final class PreviewMonitor: NSObject, ObservableObject, WCSessionDelegate {
    @Published var picture: UIImage?
    @Published var status = "连接 iPhone…"
    @Published var tracking = ""
    @Published var distance = "—"
    @Published var source = ""
    @Published var shutter = "采集"
    @Published var enabled = false
    @Published var sending = false
    let lan = LANPreview()
    private var useLAN = false
    private var retryPaired = 0.0
    private var received = 0
    private var intervalStart = 0.0
    private var pulse: Timer?
    private var inFlight: UUID?
    private var started = 0.0, lastFrame = 0.0, nextPoll = 0.0
    private var session: WCSession?
    private var now: Double { ProcessInfo.processInfo.systemUptime }

    override init() {
        super.init()
        guard WCSession.isSupported() else { status = "无法使用配对服务"; return }
        session = .default
        session?.delegate = self
        session?.activate()
    }

    func run(_ active: Bool) {
        pulse?.invalidate()
        pulse = nil
        inFlight = nil
        picture = nil
        enabled = false
        sending = false
        nextPoll = 0
        received = 0
        intervalStart = now
        print("DarkMesh Watch active=\(active)")
        guard active else { return }
        pulse = Timer.scheduledTimer(withTimeInterval:0.13, repeats:true) { [weak self] _ in self?.poll() }
        poll()
    }

    func session(_ session: WCSession, activationDidCompleteWith activationState: WCSessionActivationState,
                 error: Error?) {
        print("DarkMesh Watch session=\(activationState.rawValue), error=\(String(describing:error))")
        DispatchQueue.main.async { [weak self] in
            if let error { self?.status = error.localizedDescription }
            if activationState == .activated, let self {
                try? session.updateApplicationContext(["watchPublic":self.lan.identity.publicKey])
                self.sync(session.receivedApplicationContext)
            }
            self?.poll()
        }
    }

    func session(_ session:WCSession,didReceiveApplicationContext fields:[String:Any]) {
        DispatchQueue.main.async { self.sync(fields) }
    }

    private func sync(_ fields:[String:Any]) {
        guard let host = fields["host"] as? String,
              let peer = fields["phonePublic"] as? Data, peer.count == 32 else { return }
        lan.setHost(host,peer:peer)
        nextPoll = 0
    }

    func connect(_ address:String) {
        lan.setHost(address)
        inFlight = nil
        nextPoll = 0
        retryPaired = now+20
        poll()
    }

    func sessionReachabilityDidChange(_ session: WCSession) {
        print("DarkMesh Watch reachable=\(session.isReachable)")
        DispatchQueue.main.async { [weak self] in
            if session.isReachable { self?.retryPaired = 0 }
            self?.poll()
        }
    }

    private func unavailable(_ message: String) {
        if picture != nil { print("DarkMesh Watch preview paused") }
        status = message
        picture = nil
        enabled = false
    }

    private func poll() {
        guard pulse != nil, let session else { return }
        if picture != nil && now-lastFrame > 1.6 { unavailable("画面已中断") }
        let paired = session.activationState == .activated && session.isReachable
        if !paired && lan.host.isEmpty {
            unavailable("点 Wi-Fi 输入手机地址")
            return
        }
        if inFlight != nil && now-started > 2 {
            inFlight = nil
            retryPaired = now+15
            unavailable("等待 iPhone 响应")
        }
        guard inFlight == nil, now >= nextPoll else { return }
        started = now
        let token = UUID()
        inFlight = token
        useLAN = !paired || (!lan.host.isEmpty && retryPaired > now)
        if useLAN {
            lan.request("preview") { [weak self] fields in self?.receive(fields,token) }
            return
        }
        session.sendMessage(["op":"preview"], replyHandler:{ [weak self] fields in
            DispatchQueue.main.async { self?.receive(fields,token) }
        }, errorHandler:{ [weak self] error in
            print("DarkMesh preview error \(error.localizedDescription)")
            DispatchQueue.main.async {
                guard self?.inFlight == token else { return }
                self?.retryPaired = (self?.now ?? 0) + 15
                self?.receive([:],token)
            }
        })
    }

    private func receive(_ fields: [String:Any], _ id: UUID) {
        guard inFlight == id else { return }
        inFlight = nil
        let notice = fields["notice"] as? String ?? ""
        guard now-started < 1.6, let data = fields["jpeg"] as? Data,
              let image = UIImage(data:data) else {
            unavailable(notice.isEmpty ? "等待手机画面" : notice)
            nextPoll = now+0.45
            return
        }
        // A reachable WCSession may still time out. Don't drop a working
        // Wi-Fi stream to probe it. Retry on a reachability change or outage.
        if useLAN { retryPaired = now + 8 }
        let front = fields["front"] as? Bool == true
        let still = fields["still"] as? Bool == true
        let mode = fields["mode"] as? String ?? ""
        source = (front ? "前置" : "后置") + " · " + (useLAN ? "Wi-Fi" : still ? "单帧" : mode)
        if let meters = fields["distance"] as? Double, !still {
            distance = front ? String(format:"%.1f cm",meters*100) : String(format:"%.2f m",meters)
        } else { distance = "—" }
        tracking = notice.isEmpty ? fields["tracking"] as? String ?? "" : notice
        shutter = still ? "加入空间" : front && mode == "夜视" ? "精扫" : "采集"
        enabled = fields["ready"] as? Bool ?? (fields["busy"] as? Bool != true && fields["needsAlignment"] as? Bool != true)
        if let label = fields["shutter"] as? String { shutter = label }
        received += 1
        if picture == nil || now-intervalStart > 5 {
            print("DarkMesh Watch decoded=\(received) interval=\(now-intervalStart) size=\(image.size) source=\(source) JPEG=\(data.count)")
            intervalStart = now
            received = 0
        }
        lastFrame = now
        picture = image
    }

    func capture() {
        guard let session, (useLAN || session.isReachable), enabled, !sending, picture != nil else { return }
        sending = true
        if useLAN {
            lan.request("snap") { [weak self] reply in
                self?.sending = false
                WKInterfaceDevice.current().play(reply["accepted"] as? Bool == true ? .click : .failure)
            }
            return
        }
        // A remote shutter is never queued for later delivery or retried.
        session.sendMessage(["op":"snap","time":Date().timeIntervalSince1970], replyHandler:{ reply in
            DispatchQueue.main.async {
                self.sending = false
                WKInterfaceDevice.current().play(reply["accepted"] as? Bool == true ? .click : .failure)
            }
        },errorHandler:{ _ in
            DispatchQueue.main.async {
                self.sending = false
                WKInterfaceDevice.current().play(.failure)
            }
        })
    }
}

private struct Viewfinder: View {
    @ObservedObject var monitor: PreviewMonitor
    @State private var fit = false
    @State private var entering = false
    private let mint = Color(red:0.33,green:1,blue:0.8)

    var body: some View {
        GeometryReader { proxy in
            let w = proxy.size.width, h = proxy.size.height
            ZStack {
                Color.black
                if let picture = monitor.picture {
                    Image(uiImage:picture).resizable().aspectRatio(contentMode:fit ? .fit : .fill)
                        .frame(width:w,height:h).clipped()
                        .contentShape(Rectangle()).onTapGesture { fit.toggle() }
                        .accessibilityLabel("手机实测预览，轻点切换全图")
                    Image(systemName:"plus").font(.caption2).shadow(radius:2).allowsHitTesting(false)
                    VStack(spacing:2) {
                        HStack(spacing:5) {
                            Circle().fill(mint).frame(width:5,height:5)
                            Text(monitor.source)
                            Spacer(minLength:2)
                            Text(monitor.distance).monospacedDigit()
                        }.font(.system(size:11,weight:.semibold))
                            .padding(.horizontal,6).padding(.vertical,3).background(.black.opacity(0.75),in:Capsule())
                        Spacer(minLength:0)
                        Text(monitor.tracking).font(.system(size:11)).lineLimit(1).minimumScaleFactor(0.65)
                            .padding(.horizontal,6).background(.black.opacity(0.8),in:Capsule())
                        Button { monitor.capture() } label: {
                            Label(monitor.shutter,systemImage:"camera.fill")
                                .font(.system(size:13, weight:.bold)).foregroundStyle(.black)
                                .frame(maxWidth:.infinity,minHeight:34).background(mint,in:Capsule())
                        }.buttonStyle(.plain).frame(width:min(w-24,116))
                            .disabled(!monitor.enabled || monitor.sending)
                            .opacity(monitor.enabled && !monitor.sending ? 1 : 0.4)
                    }.padding(.horizontal,5)
                } else {
                    VStack(spacing:9) {
                        Text("DARKMESH").font(.system(size:12,weight:.bold,design:.monospaced)).tracking(1.4).foregroundStyle(mint)
                        Text(monitor.status).foregroundStyle(.secondary).font(.footnote)
                            .multilineTextAlignment(.center).fixedSize(horizontal:false,vertical:true)
                        Button { entering = true } label: {
                            Label("Wi-Fi",systemImage:"wifi").font(.headline)
                        }.tint(mint).frame(maxHeight:42)
                    }.padding(5)
                }
            }.frame(width:w,height:h).clipped()
        }
        .sheet(isPresented:$entering) {
            AddressEntry(current:monitor.lan.host) { monitor.connect($0) }
        }
    }
}
