import CryptoKit
import Foundation
import Network
import Security

struct Keychain {
    let service: String

    init(service: String = "jp.signage.app") { self.service = service }

    func read(_ key: String) throws -> Data? {
        var query = item(key)
        query[kSecReturnData as String] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        try check(status)
        return result as? Data
    }

    func write(_ data: Data, to key: String) throws {
        let query = item(key)
        let value = [kSecValueData as String: data]
        let updated = SecItemUpdate(query as CFDictionary, value as CFDictionary)
        if updated == errSecItemNotFound {
            try check(SecItemAdd(query.merging(value) { _, new in new } as CFDictionary, nil))
        } else {
            try check(updated)
        }
    }

    func delete(_ key: String) throws {
        let status = SecItemDelete(item(key) as CFDictionary)
        if status != errSecItemNotFound { try check(status) }
    }

    private func item(_ key: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: key]
    }

    fileprivate func check(_ status: OSStatus) throws {
        guard status == errSecSuccess else {
            let details = SecCopyErrorMessageString(status, nil) as String? ?? "\(status)"
            throw SignageError("Keychain にアクセスできません。\(details)")
        }
    }
}

struct TLSIdentity {
    let identity: sec_identity_t
    let fingerprint: String

    static func load(in keychain: Keychain, host: UUID) throws -> Self {
        let name = "Signage \(host.uuidString)"
        let tag = Data((keychain.service + ".tls." + host.uuidString).utf8)
        let certificateKey = "certificate.\(host.uuidString)"
        let certificate: SecCertificate
        if let saved = try keychain.read(certificateKey) {
            guard let parsed = SecCertificateCreateWithData(nil, saved as CFData) else {
                throw SignageError("ホスト証明書を読み込めません。")
            }
            certificate = parsed
        } else {
            var error: Unmanaged<CFError>?
            let privateKey: SecKey
            let keyQuery = [
                kSecClass as String: kSecClassKey, kSecAttrApplicationTag as String: tag,
                kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom, kSecReturnRef as String: true
            ] as CFDictionary
            var existing: CFTypeRef?
            let status = SecItemCopyMatching(keyQuery, &existing)
            if status == errSecSuccess, let existing {
                privateKey = existing as! SecKey
            } else {
                if status != errSecItemNotFound { try keychain.check(status) }
                guard let generated = SecKeyCreateRandomKey([
                    kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom,
                    kSecAttrKeySizeInBits as String: 256,
                    kSecPrivateKeyAttrs as String: [
                        kSecAttrIsPermanent as String: true, kSecAttrApplicationTag as String: tag
                    ]
                ] as CFDictionary, &error) else {
                    throw failure(error, "ホストの TLS 鍵を作成できません。")
                }
                privateKey = generated
            }
            let data = try certificateData(key: privateKey, name: name)
            guard let parsed = SecCertificateCreateWithData(nil, data as CFData) else {
                throw SignageError("ホスト証明書を作成できません。")
            }
            certificate = parsed
            let add = SecItemAdd([
                kSecClass as String: kSecClassCertificate,
                kSecValueRef as String: certificate,
                kSecAttrLabel as String: name
            ] as CFDictionary, nil)
            if add != errSecDuplicateItem { try keychain.check(add) }
            try keychain.write(data, to: certificateKey)
        }

        var result: SecIdentity?
        try keychain.check(SecIdentityCreateWithCertificate(nil, certificate, &result))
        guard let result, let identity = sec_identity_create(result) else {
            throw SignageError("ホストの TLS ID を読み込めません。")
        }
        return Self(identity: identity, fingerprint: pin(certificate))
    }

    static func parameters(identity: Self? = nil, fingerprint: String? = nil) -> NWParameters {
        let tls = NWProtocolTLS.Options()
        let config = tls.securityProtocolOptions
        sec_protocol_options_set_min_tls_protocol_version(config, .TLSv13)
        if let identity { sec_protocol_options_set_local_identity(config, identity.identity) }
        if let fingerprint {
            sec_protocol_options_set_peer_authentication_required(config, true)
            sec_protocol_options_set_verify_block(config, { _, trust, complete in
                let secTrust = sec_trust_copy_ref(trust).takeRetainedValue()
                let chain = SecTrustCopyCertificateChain(secTrust) as? [SecCertificate]
                complete(chain?.first.map { Self.pin($0) == fingerprint } ?? false)
            }, .global(qos: .userInitiated))
        }
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 15
        tcp.keepaliveInterval = 5
        tcp.keepaliveCount = 3
        return NWParameters(tls: tls, tcp: tcp)
    }

    static func normalizePin(_ input: String) -> String? {
        let value = input.lowercased().filter { !$0.isWhitespace && $0 != ":" }
        return value.utf8.count == 64 && value.utf8.allSatisfy {
            (48...57).contains($0) || (97...102).contains($0)
        } ? value : nil
    }

    static func randomBytes(_ count: Int) throws -> Data {
        var bytes = [UInt8](repeating: 0, count: count)
        guard SecRandomCopyBytes(kSecRandomDefault, count, &bytes) == errSecSuccess else {
            throw SignageError("安全な乱数を取得できません。")
        }
        return Data(bytes)
    }

    private static func pin(_ certificate: SecCertificate) -> String {
        SHA256.hash(data: SecCertificateCopyData(certificate) as Data).map { String(format: "%02x", $0) }.joined()
    }

    private static func failure(_ error: Unmanaged<CFError>?, _ fallback: String) -> Error {
        if let error { return error.takeRetainedValue() as Error }
        return SignageError(fallback)
    }

    // A self-signed X.509 leaf for a private, out-of-band TLS pin. Security signs the DER.
    private static func certificateData(key: SecKey, name: String) throws -> Data {
        var error: Unmanaged<CFError>?
        guard let publicKey = SecKeyCopyPublicKey(key),
              let external = SecKeyCopyExternalRepresentation(publicKey, &error) as Data? else {
            throw failure(error, "ホストの公開鍵を取得できません。")
        }
        let sha256ECDSA = DER.sequence(DER.oid([0x2a, 0x86, 0x48, 0xce, 0x3d, 0x04, 0x03, 0x02]))
        let commonName = DER.sequence(DER.value(0x31, DER.sequence(DER.oid([0x55, 0x04, 0x03]), DER.value(0x0c, Data(name.utf8)))))
        let ec = DER.sequence(DER.oid([0x2a, 0x86, 0x48, 0xce, 0x3d, 0x02, 0x01]),
                              DER.oid([0x2a, 0x86, 0x48, 0xce, 0x3d, 0x03, 0x01, 0x07]))
        let date = DateFormatter()
        date.locale = Locale(identifier: "en_US_POSIX")
        date.timeZone = TimeZone(secondsFromGMT: 0)
        date.dateFormat = "yyyyMMddHHmmss'Z'"
        let now = Date()
        let dates = DER.sequence(DER.value(0x18, Data(date.string(from: now.addingTimeInterval(-86400)).utf8)),
                                 DER.value(0x18, Data(date.string(from: now.addingTimeInterval(86400 * 365 * 10)).utf8)))
        let serial = Data([1]) + (try randomBytes(15))
        let serverAuth = DER.sequence(DER.oid([0x2b, 0x06, 0x01, 0x05, 0x05, 0x07, 0x03, 0x01]))
        let extensions = DER.value(0xa3, DER.sequence(
            DER.sequence(DER.oid([0x55, 0x1d, 0x25]), DER.value(0x04, serverAuth)),
            DER.sequence(DER.oid([0x55, 0x1d, 0x0f]), DER.value(0x01, Data([0xff])), DER.value(0x04, DER.value(0x03, Data([7, 0x80]))))
        ))
        let body = DER.sequence(DER.value(0xa0, DER.value(0x02, Data([2]))),
                                DER.value(0x02, serial), sha256ECDSA, commonName,
                                dates, commonName, DER.sequence(ec, DER.value(0x03, Data([0]) + external)), extensions)
        guard let signature = SecKeyCreateSignature(key, .ecdsaSignatureMessageX962SHA256, body as CFData, &error) else {
            throw failure(error, "ホスト証明書に署名できません。")
        }
        return DER.sequence(body, sha256ECDSA, DER.value(0x03, Data([0]) + (signature as Data)))
    }
}

private enum DER {
    static func value(_ tag: UInt8, _ data: Data) -> Data {
        if data.count < 128 { return Data([tag, UInt8(data.count)]) + data }
        var count = data.count
        var bytes: [UInt8] = []
        while count > 0 {
            bytes.insert(UInt8(count & 255), at: 0)
            count >>= 8
        }
        return Data([tag, 0x80 | UInt8(bytes.count)] + bytes) + data
    }

    static func sequence(_ parts: Data...) -> Data { value(0x30, parts.reduce(into: Data()) { $0.append($1) }) }
    static func oid(_ bytes: [UInt8]) -> Data { value(0x06, Data(bytes)) }
}

struct ClientCredential: Codable, Identifiable {
    var id: UUID
    var name: String
    var token: String
}

struct TrustedHost: Codable, Identifiable {
    var id: UUID
    var name: String
    var pin: String
    var token: String
    var manualAddress: String?
    var port: UInt16
}

struct PairingCode {
    let value: String
    let expires: Date
    private(set) var remaining = 5

    static func issue(at now: Date = Date()) -> PairingCode {
        var rng = SystemRandomNumberGenerator()
        let number = Int.random(in: 0...999999, using: &rng)
        return PairingCode(value: String(format: "%06d", number), expires: now.addingTimeInterval(120))
    }

    mutating func accept(_ attempt: String, at now: Date = Date()) -> Bool {
        guard now < expires, remaining > 0 else { return false }
        remaining -= 1
        guard attempt == value else { return false }
        remaining = 0
        return true
    }
}
