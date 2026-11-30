import Foundation
import CryptoKit
import Security

/// Pairing and session keys.
///
/// New pairing (commitment + short code, so a device in the middle can't fake it):
///   1. Device → Mac: hello with commitment = SHA-256(devicePublicKey ‖ nonce).
///   2. Mac → device: its public key (only while "Add a phone" is open on the Mac).
///   3. Device → Mac: reveals its public key and nonce. The Mac checks the commitment.
///   4. Both compute a 6-digit code from SHA-256(macKey ‖ deviceKey). The Mac shows it; the user
///      types it on the device. A man in the middle would have to choose its keys before seeing
///      the other side's, so it matches the code only one time in a million.
///   5. Both derive the pairing key from the X25519 shared secret and prove it with HMACs.
/// Reconnecting: challenge–response with the stored pairing key, then fresh session keys.
public enum Pairing {
    public static func commitment(publicKey: Data, nonce: Data) -> Data {
        Data(SHA256.hash(data: publicKey + nonce))
    }

    public static func shortCode(macKey: Data, deviceKey: Data) -> String {
        let h = SHA256.hash(data: Data("effigy-sas-v1".utf8) + macKey + deviceKey)
        let n = h.prefix(4).reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
        return String(format: "%06u", n % 1_000_000)
    }

    public static func pairingKey(privateKey: Curve25519.KeyAgreement.PrivateKey, peerPublicKey: Data,
                                  macKey: Data, deviceKey: Data) throws -> SymmetricKey {
        let peer = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: peerPublicKey)
        let secret = try privateKey.sharedSecretFromKeyAgreement(with: peer)
        return secret.hkdfDerivedSymmetricKey(using: SHA256.self, salt: macKey + deviceKey,
                                              sharedInfo: Data("effigy-pair-v1".utf8), outputByteCount: 32)
    }

    public static func proof(_ key: SymmetricKey, _ parts: Data...) -> Data {
        var d = Data()
        for p in parts { d.append(p) }
        return Data(HMAC<SHA256>.authenticationCode(for: d, using: key))
    }

    public static func verify(_ proof: Data, key: SymmetricKey, _ parts: Data...) -> Bool {
        var d = Data()
        for p in parts { d.append(p) }
        return HMAC<SHA256>.isValidAuthenticationCode(proof, authenticating: d, using: key)
    }

    public static func randomBytes(_ n: Int) -> Data {
        var d = Data(count: n)
        _ = d.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, n, $0.baseAddress!) }
        return d
    }

    /// Session keys for each direction, fresh per connection.
    public static func sessionKeys(pairingKey: SymmetricKey, macNonce: Data, deviceNonce: Data) -> (macToDevice: SymmetricKey, deviceToMac: SymmetricKey) {
        func derive(_ label: String) -> SymmetricKey {
            HKDF<SHA256>.deriveKey(inputKeyMaterial: pairingKey, salt: macNonce + deviceNonce,
                                   info: Data(label.utf8), outputByteCount: 32)
        }
        return (derive("effigy-m2d-v1"), derive("effigy-d2m-v1"))
    }
}

/// ChaCha20-Poly1305 with an implicit per-direction counter nonce. Frames travel over TCP, so
/// both ends see them in order and never need the nonce on the wire. A replayed, dropped or
/// altered frame fails to open and the connection is closed.
public struct SessionCipher: Sendable {
    private let sendKey: SymmetricKey
    private let receiveKey: SymmetricKey
    private var sendCounter: UInt64 = 0
    private var receiveCounter: UInt64 = 0

    public init(sendKey: SymmetricKey, receiveKey: SymmetricKey) {
        self.sendKey = sendKey
        self.receiveKey = receiveKey
    }

    private static func nonce(_ counter: UInt64) -> ChaChaPoly.Nonce {
        var bytes = Data(repeating: 0, count: 4)
        withUnsafeBytes(of: counter.littleEndian) { bytes.append(contentsOf: $0) }
        return try! ChaChaPoly.Nonce(data: bytes)
    }

    public mutating func seal(_ plaintext: Data) throws -> Data {
        let box = try ChaChaPoly.seal(plaintext, using: sendKey, nonce: Self.nonce(sendCounter))
        sendCounter += 1
        return box.ciphertext + box.tag
    }

    public mutating func open(_ data: Data) throws -> Data {
        guard data.count >= 16 else { throw CryptoKitError.incorrectParameterSize }
        let box = try ChaChaPoly.SealedBox(nonce: Self.nonce(receiveCounter),
                                           ciphertext: data.prefix(data.count - 16),
                                           tag: data.suffix(16))
        let out = try ChaChaPoly.open(box, using: receiveKey)
        receiveCounter += 1
        return out
    }
}

/// Pairing keys live in the Keychain, one item per peer.
public enum PairingKeychain {
    static let service = "com.hearthapps.effigy.pairing"

    public static func save(_ key: SymmetricKey, peer: String) {
        let data = key.withUnsafeBytes { Data($0) }
        let base: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                   kSecAttrService as String: service,
                                   kSecAttrAccount as String: peer]
        SecItemDelete(base as CFDictionary)
        var add = base
        add[kSecValueData as String] = data
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        SecItemAdd(add as CFDictionary, nil)
    }

    public static func load(peer: String) -> SymmetricKey? {
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                kSecAttrService as String: service,
                                kSecAttrAccount as String: peer,
                                kSecReturnData as String: true,
                                kSecMatchLimit as String: kSecMatchLimitOne]
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data else { return nil }
        return SymmetricKey(data: d)
    }

    public static func remove(peer: String) {
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                kSecAttrService as String: service,
                                kSecAttrAccount as String: peer]
        SecItemDelete(q as CFDictionary)
    }
}
