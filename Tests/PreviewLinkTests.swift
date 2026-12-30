import Foundation
import CryptoKit

@main enum PreviewLinkTests {
    static func main() throws {
        let watch = PreviewLink(key:.init()), phone = PreviewLink(key:.init())
        let a = try watch.secret(phone.publicKey), b = try phone.secret(watch.publicKey)
        precondition(PreviewLink.code(a) == PreviewLink.code(b))
        let id = UUID().uuidString
        let request = try PreviewLink.seal(["op":"preview","id":id],a,reply:false)
        let allowed = try PreviewLink.open(request,b,reply:false)
        precondition(allowed["id"] as? String == id)
        let frame = Data(repeating:7,count:32768)
        let reply = try PreviewLink.seal(["jpeg":frame,"id":id],b,reply:true)
        let result = try PreviewLink.open(reply,a,reply:true)
        precondition(result["jpeg"] as? Data == frame && result["id"] as? String == id)
        precondition((try? PreviewLink.open(request,a,reply:true)) == nil)
        precondition((try? PreviewLink.open(reply,SymmetricKey(size:.bits256),reply:true)) == nil)
        var modified = reply
        modified[100] ^= 1
        precondition((try? PreviewLink.open(modified,a,reply:true)) == nil)
        for ip in ["10.0.0.1","192.168.0.2","172.16.0.2","172.31.255.254","169.254.1.2"] {
            precondition(PreviewLink.privateAddress(ip))
        }
        for ip in ["","127.0.0.1","8.8.8.8","172.15.1.2","172.32.1.2","10.1.1.01","10.1.1.2/path"] {
            precondition(!PreviewLink.privateAddress(ip))
        }
        print("PASS preview pairing, authenticated request/reply, JPEG payload and LAN address filters")
    }
}
