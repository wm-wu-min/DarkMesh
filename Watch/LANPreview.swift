import Foundation
import CryptoKit

/// Use watchOS URL loading so the system can select a local Wi-Fi route.
final class LANPreview: NSObject, URLSessionTaskDelegate {
    let identity = PreviewLink.device()
    private(set) var host = UserDefaults.standard.string(forKey:"dmHost") ?? ""
    private var phone = UserDefaults.standard.data(forKey:"dmPeer")
    private var generation = 0
    private lazy var client: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.requestCachePolicy = .reloadIgnoringLocalCacheData
        c.httpShouldSetCookies = false
        c.urlCache = nil
        c.allowsCellularAccess = false
        c.timeoutIntervalForRequest = 1.5
        c.timeoutIntervalForResource = 2.5
        return URLSession(configuration:c,delegate:self,delegateQueue:.main)
    }()

    func setHost(_ value:String, peer:Data? = nil) {
        guard PreviewLink.privateAddress(value) else { return }
        generation += 1
        if host != value || peer != nil {
            phone = peer
            UserDefaults.standard.set(peer,forKey:"dmPeer")
        }
        host = value
        UserDefaults.standard.set(value,forKey:"dmHost")
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    func request(_ op: String, completion:@escaping ([String:Any])->Void) {
        guard PreviewLink.privateAddress(host), let url = URL(string:"http://\(host):48732/dm") else {
            completion(["notice":"点 Wi-Fi 输入手机地址"]); return
        }
        let key = phone.flatMap { try? identity.secret($0) }
        let id = UUID().uuidString
        let version = generation
        var body = identity.publicKey
        if let key {
            let fields:[String:Any] = ["id":id,"time":Date().timeIntervalSince1970,"op":op]
            guard let sealed = try? PreviewLink.seal(fields,key,reply:false) else { completion([:]); return }
            body.append(sealed)
        } else if op != "preview" { completion([:]); return }
        var request = URLRequest(url:url)
        request.httpMethod = "POST"
        request.setValue("application/octet-stream",forHTTPHeaderField:"Content-Type")
        request.httpBody = body
        client.dataTask(with:request) { [weak self] data, response, error in
            DispatchQueue.main.async {
                guard let self, version == self.generation else { completion([:]); return }
                guard let data, data.count <= 48*1024,
                      let http = response as? HTTPURLResponse, http.statusCode == 200 else {
                    if let error { print("DarkMesh LAN: \(error.localizedDescription)") }
                    completion(["notice":"Wi-Fi 未连接，检查手机地址"]); return
                }
                if data.count == 32, let shared = try? self.identity.secret(data) {
                    self.phone = data
                    UserDefaults.standard.set(data,forKey:"dmPeer")
                    let code = PreviewLink.code(shared)
                    completion(["notice":"在手机设置确认 \(code)"]); return
                }
                guard let key, let fields = try? PreviewLink.open(data,key,reply:true),
                      fields["id"] as? String == id else {
                    completion(["notice":"请重新核对手机地址"]); return
                }
                completion(fields)
            }
        }.resume()
    }
}
