import Foundation
import simd

/// Packets the Mac sends to the EffigyLiveLink Unreal plugin over UDP.
///
/// Little-endian. Header: "EFLL" (4 bytes), UInt16 version, UInt8 kind, UInt8 subject-name length,
/// subject name (UTF-8).
///   kind 1 (skeleton): UInt16 bone count, then per bone UInt8 name length, name, Int16 parent.
///   kind 2 (frame):    UInt32 sequence, Float64 seconds, UInt16 bone count, then per bone
///                      translation (3 × Float32, cm) and rotation (4 × Float32, x y z w).
/// Transforms are bone-local and already in Unreal's space: Z up, X forward, Y right, centimetres.
public enum LiveLinkPacket {
    public static let magic: [UInt8] = Array("EFLL".utf8)
    public static let version: UInt16 = 1
    public static let defaultPort: UInt16 = 54_321

    /// Effigy (Y up, facing +Z, left = +X, metres) → Unreal (Z up, X forward, Y right, cm).
    public static func toUnreal(_ v: Vec3) -> Vec3 { Vec3(v.z, -v.x, v.y) * 100 }

    /// The same basis change for a rotation. The change flips handedness, so the axis is mapped
    /// and negated while the angle is kept.
    public static func toUnreal(_ q: simd_quatf) -> simd_quatf {
        simd_quatf(ix: -q.imag.z, iy: q.imag.x, iz: -q.imag.y, r: q.real)
    }

    private static func header(kind: UInt8, subject: String) -> BinaryWriter {
        var w = BinaryWriter()
        w.bytes(Data(magic))
        w.u16(version)
        w.u8(kind)
        let s = Data(subject.utf8.prefix(255))
        w.u8(UInt8(s.count))
        w.bytes(s)
        return w
    }

    public static func skeleton(subject: String) -> Data {
        var w = header(kind: 1, subject: subject)
        let bones = EffigySkeleton.bones
        w.u16(UInt16(bones.count))
        for b in bones {
            let n = Data(b.name.utf8)
            w.u8(UInt8(n.count))
            w.bytes(n)
            w.u16(UInt16(bitPattern: Int16(b.parent ?? -1)))
        }
        return w.data
    }

    public static func frame(subject: String, sequence: UInt32, seconds: Double, frame: SolvedFrame, rest: RestSkeleton) -> Data {
        var w = header(kind: 2, subject: subject)
        w.u32(sequence)
        w.f64(seconds)
        let bones = EffigySkeleton.bones
        w.u16(UInt16(bones.count))
        for i in bones.indices {
            let t: Vec3
            switch i {
            case 0: t = frame.rootTranslation
            case 1: t = frame.pelvisTranslation
            default: t = rest.offsets[i]
            }
            let ut = toUnreal(t)
            let uq = toUnreal(frame.localRotations[i])
            w.f32(ut.x); w.f32(ut.y); w.f32(ut.z)
            w.f32(uq.imag.x); w.f32(uq.imag.y); w.f32(uq.imag.z); w.f32(uq.real)
        }
        return w.data
    }
}

/// Minimal OSC 1.0 message encoding (string, int32 and float32 arguments), used to drive
/// Epic's Live Link Face app.
public enum OSC {
    public enum Argument: Sendable, Equatable {
        case string(String)
        case int(Int32)
        case float(Float)
    }

    static func padded(_ s: String) -> Data {
        var d = Data(s.utf8)
        d.append(0)
        while d.count % 4 != 0 { d.append(0) }
        return d
    }

    public static func message(_ address: String, _ args: [Argument] = []) -> Data {
        var d = padded(address)
        var tags = ","
        var body = Data()
        for a in args {
            switch a {
            case .string(let s): tags += "s"; body.append(padded(s))
            case .int(let i): tags += "i"; withUnsafeBytes(of: i.bigEndian) { body.append(contentsOf: $0) }
            case .float(let f): tags += "f"; withUnsafeBytes(of: f.bitPattern.bigEndian) { body.append(contentsOf: $0) }
            }
        }
        d.append(padded(tags))
        d.append(body)
        return d
    }

    /// Reads the address and string arguments of an incoming message (enough for confirmations).
    public static func parse(_ data: Data) -> (address: String, strings: [String])? {
        func readString(_ at: inout Int) -> String? {
            guard let end = data[at...].firstIndex(of: 0) else { return nil }
            let s = String(decoding: data[at..<end], as: UTF8.self)
            at = end + 1
            while (at - data.startIndex) % 4 != 0 { at += 1 }
            return s
        }
        var i = data.startIndex
        guard let address = readString(&i), address.hasPrefix("/") else { return nil }
        guard i < data.endIndex, let tags = readString(&i), tags.hasPrefix(",") else { return (address, []) }
        var strings: [String] = []
        for t in tags.dropFirst() {
            switch t {
            case "s": if let s = readString(&i) { strings.append(s) }
            case "i", "f": i += 4
            default: break
            }
        }
        return (address, strings)
    }
}
