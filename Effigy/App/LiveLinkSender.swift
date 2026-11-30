import EffigyKit
import Foundation
import Network

/// Streams the fused skeleton to the EffigyLiveLink plugin in Unreal over UDP.
/// Called from LiveEngine's queue only.
final class LiveLinkSender: @unchecked Sendable {
    private var connection: NWConnection?
    private var host = ""
    private var port: UInt16 = 0
    private var sequence: UInt32 = 0
    private var lastSkeleton: Double = 0
    var subject = "Effigy"
    private(set) var packetsSent = 0

    /// Points the sender at Unreal. Empty host turns it off.
    func configure(host: String, port: UInt16, subject: String) {
        self.subject = subject.isEmpty ? "Effigy" : subject
        guard host != self.host || port != self.port else { return }
        connection?.cancel()
        connection = nil
        self.host = host
        self.port = port
        guard !host.isEmpty, let p = NWEndpoint.Port(rawValue: port) else { return }
        let c = NWConnection(host: NWEndpoint.Host(host), port: p, using: .udp)
        c.start(queue: DispatchQueue(label: "effigy.livelink"))
        connection = c
        lastSkeleton = 0
    }

    func send(_ frame: SolvedFrame, rest: RestSkeleton, now: Double) {
        guard let c = connection else { return }
        if now - lastSkeleton > 1 {
            lastSkeleton = now
            c.send(content: LiveLinkPacket.skeleton(subject: subject), completion: .idempotent)
        }
        sequence &+= 1
        c.send(content: LiveLinkPacket.frame(subject: subject, sequence: sequence, seconds: now, frame: frame, rest: rest),
               completion: .idempotent)
        packetsSent += 1
    }
}

/// Drives Epic's Live Link Face app over OSC: start and stop its recording with Effigy's take,
/// and listen for its replies. Epic doesn't fully document these addresses, so they're settings.
final class FaceDeviceController: @unchecked Sendable {
    private var connection: NWConnection?
    private var listener: NWListener?
    private var host = ""
    private var port: UInt16 = 0
    let replyPort: UInt16 = 8001
    var onReply: (@Sendable (String) -> Void)?

    func configure(host: String, port: UInt16) {
        guard host != self.host || port != self.port else { return }
        connection?.cancel()
        connection = nil
        self.host = host
        self.port = port
        guard !host.isEmpty, let p = NWEndpoint.Port(rawValue: port) else { return }
        let c = NWConnection(host: NWEndpoint.Host(host), port: p, using: .udp)
        c.start(queue: DispatchQueue(label: "effigy.face"))
        connection = c
        startListening()
        // Ask the app to send its replies here.
        if let ip = Self.localIPv4() {
            send("/OSCSetSendTarget", [.string(ip), .int(Int32(replyPort))])
        }
    }

    var isConfigured: Bool { connection != nil }

    func send(_ address: String, _ args: [OSC.Argument] = []) {
        guard let c = connection, address.hasPrefix("/") else { return }
        c.send(content: OSC.message(address, args), completion: .idempotent)
    }

    private func startListening() {
        guard listener == nil, let p = NWEndpoint.Port(rawValue: replyPort),
              let l = try? NWListener(using: .udp, on: p) else { return }
        l.newConnectionHandler = { [weak self] conn in
            conn.start(queue: DispatchQueue(label: "effigy.face.reply"))
            func receive() {
                conn.receiveMessage { data, _, _, error in
                    if let data, let msg = OSC.parse(data) {
                        self?.onReply?(([msg.address] + msg.strings).joined(separator: " "))
                    }
                    if error == nil { receive() }
                }
            }
            receive()
        }
        l.start(queue: DispatchQueue(label: "effigy.face.listener"))
        listener = l
    }

    /// This Mac's IPv4 address on the local network (Wi-Fi or Ethernet).
    static func localIPv4() -> String? {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return nil }
        defer { freeifaddrs(ifaddr) }
        var best: String?
        for ptr in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let ifa = ptr.pointee
            guard let addr = ifa.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET) else { continue }
            let name = String(cString: ifa.ifa_name)
            guard name.hasPrefix("en") else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(addr, socklen_t(addr.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
                let ip = String(cString: host)
                if name == "en0" { return ip }
                best = best ?? ip
            }
        }
        return best
    }
}
