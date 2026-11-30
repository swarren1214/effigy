import EffigyKit
import Foundation
import Network

/// Finds Macs running Effigy on the local network and keeps one connection to the chosen Mac.
final class LinkClient: @unchecked Sendable {
    struct MacService: Identifiable, Hashable {
        var name: String
        var endpoint: NWEndpoint
        var id: String { name }
        static func == (a: MacService, b: MacService) -> Bool { a.name == b.name }
        func hash(into h: inout Hasher) { h.combine(name) }
    }

    /// Called on the connection queue for anything that isn't part of the handshake.
    var onMessage: (@Sendable (ControlMessage) -> Void)?
    var onMacsChanged: (@Sendable ([MacService]) -> Void)?
    var onNeedsCode: (@Sendable (String) -> Void)?
    var onConnected: (@Sendable (String) -> Void)?
    var onDisconnected: (@Sendable (String?) -> Void)?

    private var browser: NWBrowser?
    private(set) var peer: PeerConnection?
    private var handshake: DeviceHandshake?
    private var authenticated = false
    private let lock = NSLock()

    func startBrowsing() {
        let b = NWBrowser(for: .bonjour(type: Wire.serviceType, domain: nil), using: .tcp)
        b.browseResultsChangedHandler = { [weak self] results, _ in
            let macs = results.compactMap { r -> MacService? in
                if case .service(let name, _, _, _) = r.endpoint { return MacService(name: name, endpoint: r.endpoint) }
                return nil
            }.sorted { $0.name < $1.name }
            self?.onMacsChanged?(macs)
        }
        b.start(queue: .main)
        browser = b
    }

    func stopBrowsing() {
        browser?.cancel()
        browser = nil
    }

    func connect(to mac: MacService) {
        disconnect()
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        let params = NWParameters(tls: nil, tcp: tcp)
        params.includePeerToPeer = true
        let conn = NWConnection(to: mac.endpoint, using: params)
        let peer = PeerConnection(connection: conn, label: "mac")
        let ctx = DeviceHandshake.Context(
            makeHello: { paired, commitment in
                DeviceHello(deviceID: DeviceInfo.deviceID, name: DeviceInfo.name, model: DeviceInfo.model,
                            isPad: DeviceInfo.isPad, hasLiDAR: DeviceInfo.hasLiDAR, appVersion: DeviceInfo.appVersion,
                            pairedWithMac: paired, commitment: commitment)
            },
            needsCode: { [weak self] macName in self?.onNeedsCode?(macName) },
            authenticated: { [weak self] _, macName in
                self?.lock.withLock { self?.authenticated = true }
                self?.onConnected?(macName)
            },
            failed: { [weak self] reason in self?.onDisconnected?(reason) }
        )
        let hs = DeviceHandshake(peer: peer, context: ctx)
        lock.withLock {
            self.peer = peer
            self.handshake = hs
            self.authenticated = false
        }
        peer.start { [weak self] event in
            guard let self else { return }
            switch event {
            case .ready:
                break
            case .control(let msg):
                // Answer clock pings right here on the connection queue so the timestamp is fresh.
                if case .ping(let id) = msg {
                    peer.send(.pong(id: id, deviceTime: ProcessInfo.processInfo.systemUptime))
                    return
                }
                if hs.handle(msg) { return }
                if self.lock.withLock({ self.authenticated }) { self.onMessage?(msg) }
            case .closed(let reason):
                self.lock.withLock { self.authenticated = false }
                self.onDisconnected?(reason)
            default:
                break
            }
        }
    }

    func submitCode(_ code: String) -> Bool {
        lock.withLock { handshake }?.submitCode(code) ?? false
    }

    func send(_ msg: ControlMessage) {
        guard lock.withLock({ authenticated }) else { return }
        peer?.send(msg)
    }

    func send(kind: PayloadKind, _ data: Data) {
        guard lock.withLock({ authenticated }) else { return }
        peer?.send(kind: kind, data)
    }

    var pendingBytes: Int { peer?.pendingBytes ?? 0 }

    func disconnect() {
        let p = lock.withLock { () -> PeerConnection? in
            let p = peer
            peer = nil
            handshake = nil
            authenticated = false
            return p
        }
        p?.close()
    }
}
