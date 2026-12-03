import EffigyKit
import Foundation
import Network
import simd

/// One authenticated camera. Lives on its connection's queue; the hub forwards what the UI needs.
final class DeviceLink: @unchecked Sendable {
    let hello: DeviceHello
    let peer: PeerConnection
    var id: String { hello.deviceID }

    private let lock = NSLock()
    private var _clock = ClockSync()
    private var pingSent: [UInt32: Double] = [:]
    private var nextPing: UInt32 = 0

    // Files arriving after a take (take folder URL is set by the hub before asking for them).
    var receiveFolder: URL?
    private var openFiles: [String: FileHandle] = [:]

    init(hello: DeviceHello, peer: PeerConnection) {
        self.hello = hello
        self.peer = peer
    }

    var clock: ClockSync { lock.withLock { _clock } }

    func sendPing() {
        let id: UInt32 = lock.withLock {
            nextPing &+= 1
            pingSent[nextPing] = monotonicNow()
            if pingSent.count > 50 { pingSent = pingSent.filter { $0.key > nextPing &- 50 } }
            return nextPing
        }
        peer.send(.ping(id: id))
    }

    func receivedPong(id: UInt32, deviceTime: Double) {
        let now = monotonicNow()
        lock.withLock {
            guard let sent = pingSent.removeValue(forKey: id) else { return }
            _clock.add(.init(macSend: sent, deviceTime: deviceTime, macReceive: now))
        }
    }

    func macTime(forDevice t: Double) -> Double { lock.withLock { _clock.macTime(forDevice: t) } }

    /// Appends a file chunk to the take folder. Returns true when the file is complete.
    func write(chunk header: FileChunkHeader, data: Data) -> Bool {
        guard let folder = receiveFolder else { return false }
        let safe = (header.file as NSString).lastPathComponent
        let url = folder.appendingPathComponent(safe)
        if header.offset == 0 {
            openFiles[safe]?.closeFile()
            FileManager.default.createFile(atPath: url.path, contents: nil)
            openFiles[safe] = try? FileHandle(forWritingTo: url)
        }
        guard let h = openFiles[safe] else { return false }
        try? h.seek(toOffset: UInt64(header.offset))
        try? h.write(contentsOf: data)
        if header.offset + Int64(data.count) >= header.total {
            try? h.close()
            openFiles[safe] = nil
            return true
        }
        return false
    }

    func closeFiles() {
        for (_, h) in openFiles { try? h.close() }
        openFiles.removeAll()
    }
}

/// Advertises the Mac over Bonjour, accepts camera connections, runs pairing, and fans the
/// cameras' traffic out to the app model.
final class DeviceHub: @unchecked Sendable {
    enum Event: @unchecked Sendable {
        case pairingCode(code: String, deviceName: String)
        case connected(DeviceLink)
        case disconnected(String, reason: String?)
        case rejected(String)
        case status(String, DeviceStatus)
        case skeleton(String, SkeletonFrame, macTime: Double)
        case preview(String, Data)
        case marker(String, simd_float4x4)
        case takeFinished(String, take: String, files: [TakeFileInfo])
        case fileReceived(String, take: String, file: String)
        case listenerFailed(String)
        /// A problem the device reported (e.g. it couldn't start recording).
        case deviceError(String, String)
        /// The record button was pressed on a camera.
        case recordRequest(String, start: Bool)
    }

    let macID: String
    let macName: String
    var onEvent: (@Sendable (Event) -> Void)?
    /// Set by the UI while the "Add a phone" sheet is open.
    var pairingWindowOpen: Bool {
        get { lock.withLock { _pairingOpen } }
        set { lock.withLock { _pairingOpen = newValue } }
    }

    private let lock = NSLock()
    private var _pairingOpen = false
    private var listener: NWListener?
    private var links: [String: DeviceLink] = [:]
    private var pending: [ObjectIdentifier: (PeerConnection, MacHandshake)] = [:]
    private var pingTimer: DispatchSourceTimer?
    private let queue = DispatchQueue(label: "effigy.hub")

    init(macID: String, macName: String) {
        self.macID = macID
        self.macName = macName
    }

    var connected: [DeviceLink] { lock.withLock { Array(links.values) } }

    func start() {
        do {
            let tcp = NWProtocolTCP.Options()
            tcp.noDelay = true
            let params = NWParameters(tls: nil, tcp: tcp)
            params.includePeerToPeer = true
            let l = try NWListener(using: params)
            l.service = NWListener.Service(name: macName, type: Wire.serviceType)
            l.newConnectionHandler = { [weak self] conn in self?.accept(conn) }
            l.stateUpdateHandler = { [weak self] state in
                if case .failed(let e) = state { self?.onEvent?(.listenerFailed(e.localizedDescription)) }
            }
            l.start(queue: queue)
            listener = l
        } catch {
            onEvent?(.listenerFailed(error.localizedDescription))
        }
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 0.5, repeating: 0.5)
        t.setEventHandler { [weak self] in
            for link in self?.connected ?? [] { link.sendPing() }
        }
        t.resume()
        pingTimer = t
    }

    func broadcast(_ msg: ControlMessage) {
        for link in connected { link.peer.send(msg) }
    }

    func send(_ msg: ControlMessage, to id: String) {
        lock.withLock { links[id] }?.peer.send(msg)
    }

    func link(_ id: String) -> DeviceLink? { lock.withLock { links[id] } }

    func forget(_ id: String) {
        PairingKeychain.remove(peer: id)
        lock.withLock { links[id] }?.peer.close()
    }

    private func accept(_ conn: NWConnection) {
        let peer = PeerConnection(connection: conn, label: "device")
        let key = ObjectIdentifier(peer)
        let ctx = MacHandshake.Context(
            macID: macID, macName: macName,
            pairingWindowOpen: { [weak self] in self?.pairingWindowOpen ?? false },
            showCode: { [weak self] code, hello in self?.onEvent?(.pairingCode(code: code, deviceName: hello.name)) },
            authenticated: { [weak self] hello in self?.authenticated(hello, peer: peer, key: key) },
            failed: { [weak self] reason in self?.onEvent?(.rejected(reason)) }
        )
        let hs = MacHandshake(peer: peer, context: ctx)
        lock.withLock { pending[key] = (peer, hs) }
        peer.start { [weak self] event in
            guard let self else { return }
            switch event {
            case .ready:
                hs.begin()
            case .control(let msg):
                if !hs.isDone {
                    hs.handle(msg)
                    return
                }
                self.handleControl(msg, from: peer)
            case .skeleton(let f):
                guard let link = self.linkFor(peer) else { return }
                self.onEvent?(.skeleton(link.id, f, macTime: link.macTime(forDevice: f.deviceTime)))
            case .preview(let d):
                guard let link = self.linkFor(peer) else { return }
                self.onEvent?(.preview(link.id, d))
            case .fileChunk(let h, let d):
                guard let link = self.linkFor(peer) else { return }
                if link.write(chunk: h, data: d) { self.onEvent?(.fileReceived(link.id, take: h.take, file: h.file)) }
            case .closed(let reason):
                self.closed(peer, key: key, reason: reason)
            }
        }
    }

    private func linkFor(_ peer: PeerConnection) -> DeviceLink? {
        lock.withLock { links.values.first { $0.peer === peer } }
    }

    private func authenticated(_ hello: DeviceHello, peer: PeerConnection, key: ObjectIdentifier) {
        let link = DeviceLink(hello: hello, peer: peer)
        let old: DeviceLink? = lock.withLock {
            pending[key] = nil
            let o = links[hello.deviceID]
            links[hello.deviceID] = link
            return o
        }
        if let old, old.peer !== peer { old.peer.close() }
        onEvent?(.connected(link))
    }

    private func handleControl(_ msg: ControlMessage, from peer: PeerConnection) {
        guard let link = linkFor(peer) else { return }
        switch msg {
        case .pong(let id, let t):
            link.receivedPong(id: id, deviceTime: t)
        case .status(let s):
            onEvent?(.status(link.id, s))
        case .markerSighting(let m):
            onEvent?(.marker(link.id, matrixFromFloats(m)))
        case .takeFinished(let take, let files):
            onEvent?(.takeFinished(link.id, take: take, files: files))
        case .fileDone(let take, let file):
            onEvent?(.fileReceived(link.id, take: take, file: file))
        case .error(let text):
            onEvent?(.deviceError(link.id, text))
        case .requestRecording(let start):
            onEvent?(.recordRequest(link.id, start: start))
        default:
            break
        }
    }

    private func closed(_ peer: PeerConnection, key: ObjectIdentifier, reason: String?) {
        let id: String? = lock.withLock {
            pending[key] = nil
            guard let entry = links.first(where: { $0.value.peer === peer }) else { return nil }
            links[entry.key] = nil
            entry.value.closeFiles()
            return entry.key
        }
        if let id { onEvent?(.disconnected(id, reason: reason)) }
    }
}
