import Foundation
import CryptoKit
import Security

/// Only public keys and the phone's LAN address can cross the pairing channel.
/// Private keys remain device-local. Each response is bound to one request.
struct PreviewLink {
    typealias Key = Curve25519.KeyAgreement.PrivateKey
    let key: Key
    var publicKey: Data { key.publicKey.rawRepresentation }

    static func device() -> PreviewLink {
        let item: [String:Any] = [
            kSecClass as String:kSecClassGenericPassword,
            kSecAttrService as String:"DarkMesh.LAN.v1",
            kSecAttrAccount as String:"identity"
        ]
        var query = item
        query[kSecReturnData as String] = true
        var result: CFTypeRef?
        if SecItemCopyMatching(query as CFDictionary,&result) == errSecSuccess,
           let bytes = result as? Data, let saved = try? Key(rawRepresentation:bytes) {
            return PreviewLink(key:saved)
        }
        let fresh = Key()
        var attributes = item
        attributes[kSecValueData as String] = fresh.rawRepresentation
        attributes[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        SecItemAdd(attributes as CFDictionary,nil)
        return PreviewLink(key:fresh)
    }

    func secret(_ peer:Data) throws -> SymmetricKey {
        let publicKey = try Curve25519.KeyAgreement.PublicKey(rawRepresentation:peer)
        let agreement = try key.sharedSecretFromKeyAgreement(with:publicKey)
        return agreement.hkdfDerivedSymmetricKey(using:SHA256.self,
            salt:Data("DarkMesh/preview/v1".utf8),sharedInfo:Data(),outputByteCount:32)
    }

    static func code(_ secret:SymmetricKey) -> String {
        let digest = HMAC<SHA256>.authenticationCode(for:Data("confirm".utf8),using:secret)
        let value = digest.prefix(4).reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
        return String(format:"%06u",value % 1_000_000)
    }

    static func seal(_ fields:[String:Any], _ secret:SymmetricKey, reply:Bool) throws -> Data {
        let raw = try PropertyListSerialization.data(fromPropertyList:fields,format:.binary,options:0)
        let box = try AES.GCM.seal(raw,using:secret,authenticating:Data([reply ? 1 : 0]))
        return box.combined!
    }

    static func open(_ data:Data, _ secret:SymmetricKey, reply:Bool) throws -> [String:Any] {
        let box = try AES.GCM.SealedBox(combined:data)
        let raw = try AES.GCM.open(box,using:secret,authenticating:Data([reply ? 1 : 0]))
        guard let fields = try PropertyListSerialization.propertyList(from:raw,format:nil) as? [String:Any]
        else { throw CocoaError(.fileReadCorruptFile) }
        return fields
    }

    static func privateAddress(_ host:String) -> Bool {
        let parts = host.split(separator:".",omittingEmptySubsequences:false)
        let octets = parts.compactMap { UInt8($0) }
        guard octets.count == 4, octets.map({String($0)}).joined(separator:".") == host else { return false }
        return octets[0] == 10 || (octets[0] == 192 && octets[1] == 168)
            || (octets[0] == 172 && (16...31).contains(octets[1]))
            || (octets[0] == 169 && octets[1] == 254)
    }
}
