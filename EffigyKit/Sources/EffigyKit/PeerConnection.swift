import Foundation
import Network

/// A framed, optionally encrypted TCP connection used by both apps.
/// Outer frame: [UInt32 big-endian length][UInt8 flag][body]. Before the handshake finishes, only
/// plaintext control messages are allowed; afterwards every frame is encrypted and carries a
/// one-byte PayloadKind inside.
public final class PeerConnection: @unchecked Sendable {
    public enum Event: Sendable {
        case ready
        case control(ControlMessage)
        case skeleton(SkeletonFrame)
        case preview(Data)
        case fileChunk(FileChunkHeader, Data)
        case closed(String?)
    }

    public let connection: NWConnection
    private let queue: DispatchQueue
    private var cipher: SessionCipher?
    private var onEvent: (@Sendable (Event) -> Void)?
    private var closed = false
    /// Bytes queued but not yet sent; the camera drops preview frames when this grows.
    public private(set) var pendingBytes = 0
    private static let maxFrame = 8 * 1024 * 1024

    public init(connection: NWConnection, label: String) {
        self.connection = connection
        self.queue = DispatchQueue(label: "effigy.peer.\(label)")
    }

    public func start(_ handler: @escaping @Sendable (Event) -> Void) {
        onEvent = handler
        connection.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                self.onEvent?(.ready)
                self.readHeader()
            case .failed(let e):
                self.finish(e.localizedDescription)
            case .cancelled:
                self.finish(nil)
            case .waiting(let e):
                self.finish(e.localizedDescription)
            default:
                break
            }
        }
        connection.start(queue: queue)
    }

    /// Switches to encrypted frames. Call on both ends right after authentication succeeds, from
    /// inside the event handler (it runs on this connection's queue), so the switch is queued
    /// after any plaintext reply and before the next frame is read.
    public func enableEncryption(_ c: SessionCipher) {
        queue.async { self.cipher = c }
    }

    public func close() {
        connection.cancel()
    }

    private func finish(_ reason: String?) {
        guard !closed else { return }
        closed = true
        onEvent?(.closed(reason))
        connection.cancel()
    }

    // MARK: Sending

    public func send(_ message: ControlMessage) {
        guard let json = try? JSONEncoder().encode(message) else { return }
        queue.async {
            if self.cipher == nil {
                self.write(flag: Wire.plaintextFlag, body: json)
            } else {
                self.writeEncrypted(kind: .control, body: json)
            }
        }
    }

    public func send(kind: PayloadKind, _ body: Data) {
        queue.async {
            guard self.cipher != nil else { return }
            self.writeEncrypted(kind: kind, body: body)
        }
    }

    private func writeEncrypted(kind: PayloadKind, body: Data) {
        var plain = Data([kind.rawValue])
        plain.append(body)
        guard let sealed = try? cipher?.seal(plain) else { return }
        write(flag: Wire.encryptedFlag, body: sealed)
    }

    private func write(flag: UInt8, body: Data) {
        var frame = Data()
        let len = UInt32(body.count + 1).bigEndian
        withUnsafeBytes(of: len) { frame.append(contentsOf: $0) }
        frame.append(flag)
        frame.append(body)
        pendingBytes += frame.count
        let size = frame.count
        connection.send(content: frame, completion: .contentProcessed { [weak self] error in
            guard let self else { return }
            self.pendingBytes -= size
            if let error { self.finish(error.localizedDescription) }
        })
    }

    // MARK: Receiving

    private func readHeader() {
        connection.receive(minimumIncompleteLength: 4, maximumLength: 4) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let error { return self.finish(error.localizedDescription) }
            guard let data, data.count == 4 else { return self.finish(isComplete ? nil : "Short read") }
            let len = Int(data.withUnsafeBytes { UInt32(bigEndian: $0.loadUnaligned(as: UInt32.self)) })
            guard len > 0, len <= Self.maxFrame else { return self.finish("Bad frame length") }
            self.readBody(len)
        }
    }

    private func readBody(_ len: Int) {
        connection.receive(minimumIncompleteLength: len, maximumLength: len) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let error { return self.finish(error.localizedDescription) }
            guard let data, data.count == len else { return self.finish(isComplete ? nil : "Short read") }
            self.handle(frame: data)
            if !self.closed { self.readHeader() }
        }
    }

    private func handle(frame: Data) {
        let flag = frame[frame.startIndex]
        let body = frame.dropFirst()
        if flag == Wire.plaintextFlag {
            // Plaintext is only for the handshake.
            guard cipher == nil else { return finish("Unexpected plaintext") }
            guard let msg = try? JSONDecoder().decode(ControlMessage.self, from: Data(body)) else { return finish("Bad message") }
            onEvent?(.control(msg))
            return
        }
        guard var c = cipher else { return finish("Encrypted frame before handshake") }
        guard let plain = try? c.open(Data(body)) else { return finish("Could not decrypt") }
        cipher = c
        guard let kindByte = plain.first, let kind = PayloadKind(rawValue: kindByte) else { return }
        let payload = Data(plain.dropFirst())
        switch kind {
        case .control:
            if let msg = try? JSONDecoder().decode(ControlMessage.self, from: payload) { onEvent?(.control(msg)) }
        case .skeleton:
            if let f = try? SkeletonFrame(decoding: payload) { onEvent?(.skeleton(f)) }
        case .preview:
            onEvent?(.preview(payload))
        case .fileChunk:
            if let (h, d) = try? Wire.decodeFileChunk(payload) { onEvent?(.fileChunk(h, d)) }
        }
    }
}
