import Foundation
import CryptoKit

private func label(_ s: String) -> Data { Data(s.utf8) }

/// The Mac's side of pairing and authentication for one connection. Feed it every control
/// message from inside the PeerConnection event handler; it answers on the connection itself.
public final class MacHandshake: @unchecked Sendable {
    public struct Context: Sendable {
        public var macID: String
        public var macName: String
        /// True while the user has "Add a phone" open.
        public var pairingWindowOpen: @Sendable () -> Bool
        /// Show this code on the Mac for the device being paired.
        public var showCode: @Sendable (String, DeviceHello) -> Void
        public var authenticated: @Sendable (DeviceHello) -> Void
        public var failed: @Sendable (String) -> Void

        public init(macID: String, macName: String, pairingWindowOpen: @escaping @Sendable () -> Bool,
                    showCode: @escaping @Sendable (String, DeviceHello) -> Void,
                    authenticated: @escaping @Sendable (DeviceHello) -> Void,
                    failed: @escaping @Sendable (String) -> Void) {
            self.macID = macID; self.macName = macName; self.pairingWindowOpen = pairingWindowOpen
            self.showCode = showCode; self.authenticated = authenticated; self.failed = failed
        }
    }

    private let peer: PeerConnection
    private let ctx: Context
    private var hello: DeviceHello?
    private var macPrivate: Curve25519.KeyAgreement.PrivateKey?
    private var devicePublic: Data?
    private var key: SymmetricKey?
    private var macNonce = Data()
    public private(set) var isDone = false

    public init(peer: PeerConnection, context: Context) {
        self.peer = peer
        self.ctx = context
    }

    public func begin() {
        peer.send(.macHello(macID: ctx.macID, macName: ctx.macName))
    }

    /// Returns true when the message was part of the handshake.
    @discardableResult
    public func handle(_ msg: ControlMessage) -> Bool {
        switch msg {
        case .hello(let h):
            hello = h
            if h.pairedWithMac, let k = PairingKeychain.load(peer: h.deviceID) {
                key = k
                challenge()
            } else if h.commitment != nil, ctx.pairingWindowOpen() {
                let priv = Curve25519.KeyAgreement.PrivateKey()
                macPrivate = priv
                peer.send(.pairChallenge(macID: ctx.macID, macName: ctx.macName, publicKey: priv.publicKey.rawRepresentation))
            } else {
                reject(h.pairedWithMac ? "This Mac doesn't know this device any more. Pair it again."
                                       : "On the Mac, click Add a phone, then try again.")
            }
            return true

        case .pairReveal(let pub, let nonce):
            guard let h = hello, let priv = macPrivate, let commit = h.commitment,
                  Pairing.commitment(publicKey: pub, nonce: nonce) == commit else {
                reject("Pairing failed. Try again.")
                return true
            }
            let macPub = priv.publicKey.rawRepresentation
            devicePublic = pub
            key = try? Pairing.pairingKey(privateKey: priv, peerPublicKey: pub, macKey: macPub, deviceKey: pub)
            ctx.showCode(Pairing.shortCode(macKey: macPub, deviceKey: pub), h)
            return true

        case .pairConfirm(let proof):
            guard let h = hello, let k = key, let priv = macPrivate, let dev = devicePublic,
                  Pairing.verify(proof, key: k, label("dev-confirm"), priv.publicKey.rawRepresentation, dev) else {
                reject("The code didn't match. Try again.")
                return true
            }
            PairingKeychain.save(k, peer: h.deviceID)
            peer.send(.pairAccepted(proof: Pairing.proof(k, label("mac-confirm"), priv.publicKey.rawRepresentation, dev)))
            challenge()
            return true

        case .authResponse(let deviceNonce, let proof):
            guard let h = hello, let k = key,
                  Pairing.verify(proof, key: k, label("auth-dev"), macNonce, deviceNonce) else {
                reject("This device couldn't prove it was paired. Pair it again.")
                return true
            }
            peer.send(.authAccepted(proof: Pairing.proof(k, label("auth-mac"), macNonce, deviceNonce)))
            let keys = Pairing.sessionKeys(pairingKey: k, macNonce: macNonce, deviceNonce: deviceNonce)
            peer.enableEncryption(SessionCipher(sendKey: keys.macToDevice, receiveKey: keys.deviceToMac))
            isDone = true
            ctx.authenticated(h)
            return true

        default:
            return false
        }
    }

    private func challenge() {
        macNonce = Pairing.randomBytes(32)
        peer.send(.authChallenge(macID: ctx.macID, macName: ctx.macName, nonce: macNonce))
    }

    private func reject(_ reason: String) {
        peer.send(.pairRejected(reason: reason))
        ctx.failed(reason)
        // Give the message a moment to leave before closing.
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.5) { [peer] in peer.close() }
    }
}

/// The camera's side of pairing and authentication.
public final class DeviceHandshake: @unchecked Sendable {
    public struct Context: Sendable {
        public var makeHello: @Sendable (_ paired: Bool, _ commitment: Data?) -> DeviceHello
        /// A new pairing started: ask the user for the code shown on the Mac.
        public var needsCode: @Sendable (_ macName: String) -> Void
        public var authenticated: @Sendable (_ macID: String, _ macName: String) -> Void
        public var failed: @Sendable (String) -> Void

        public init(makeHello: @escaping @Sendable (Bool, Data?) -> DeviceHello,
                    needsCode: @escaping @Sendable (String) -> Void,
                    authenticated: @escaping @Sendable (String, String) -> Void,
                    failed: @escaping @Sendable (String) -> Void) {
            self.makeHello = makeHello; self.needsCode = needsCode; self.authenticated = authenticated; self.failed = failed
        }
    }

    private let peer: PeerConnection
    private let ctx: Context
    private let lock = NSLock()
    private let privateKey = Curve25519.KeyAgreement.PrivateKey()
    private let nonce = Pairing.randomBytes(32)
    private var macID = ""
    private var macName = ""
    private var macPublic: Data?
    private var key: SymmetricKey?
    private var expectedCode: String?

    public init(peer: PeerConnection, context: Context) {
        self.peer = peer
        self.ctx = context
    }

    private var devicePublic: Data { privateKey.publicKey.rawRepresentation }

    @discardableResult
    public func handle(_ msg: ControlMessage) -> Bool {
        lock.lock(); defer { lock.unlock() }
        switch msg {
        case .macHello(let id, let name):
            macID = id
            macName = name
            key = PairingKeychain.load(peer: id)
            let commitment = key == nil ? Pairing.commitment(publicKey: devicePublic, nonce: nonce) : nil
            peer.send(.hello(ctx.makeHello(key != nil, commitment)))
            return true

        case .pairChallenge(_, let name, let macPub):
            macName = name
            macPublic = macPub
            expectedCode = Pairing.shortCode(macKey: macPub, deviceKey: devicePublic)
            key = try? Pairing.pairingKey(privateKey: privateKey, peerPublicKey: macPub, macKey: macPub, deviceKey: devicePublic)
            peer.send(.pairReveal(publicKey: devicePublic, nonce: nonce))
            ctx.needsCode(name)
            return true

        case .pairAccepted(let proof):
            guard let k = key, let macPub = macPublic,
                  Pairing.verify(proof, key: k, label("mac-confirm"), macPub, devicePublic) else {
                fail("The Mac couldn't confirm the pairing. Try again.")
                return true
            }
            PairingKeychain.save(k, peer: macID)
            return true

        case .pairRejected(let reason):
            if reason.contains("Pair it again") { PairingKeychain.remove(peer: macID) }
            fail(reason)
            return true

        case .authChallenge(_, _, let macNonce):
            guard let k = key else {
                fail("This device isn't paired with that Mac.")
                return true
            }
            let deviceNonce = Pairing.randomBytes(32)
            pendingNonces = (macNonce, deviceNonce)
            peer.send(.authResponse(nonce: deviceNonce, proof: Pairing.proof(k, label("auth-dev"), macNonce, deviceNonce)))
            return true

        case .authAccepted(let proof):
            guard let k = key, let nonces = pendingNonces,
                  Pairing.verify(proof, key: k, label("auth-mac"), nonces.0, nonces.1) else {
                fail("The Mac couldn't prove it was the one you paired with.")
                return true
            }
            let keys = Pairing.sessionKeys(pairingKey: k, macNonce: nonces.0, deviceNonce: nonces.1)
            peer.enableEncryption(SessionCipher(sendKey: keys.deviceToMac, receiveKey: keys.macToDevice))
            ctx.authenticated(macID, macName)
            return true

        default:
            return false
        }
    }

    private var pendingNonces: (Data, Data)?

    /// The user typed the code shown on the Mac. Returns false when it doesn't match.
    public func submitCode(_ code: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        let digits = code.filter(\.isNumber)
        guard let expected = expectedCode, let k = key, let macPub = macPublic else { return false }
        guard digits == expected else { return false }
        peer.send(.pairConfirm(proof: Pairing.proof(k, label("dev-confirm"), macPub, devicePublic)))
        return true
    }

    private func fail(_ reason: String) {
        ctx.failed(reason)
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) { [peer] in peer.close() }
    }
}
