import Foundation
import simd

/// A skeleton animation made by another tool, as a world transform per joint per frame.
/// Readers produce this; `AnimationRetarget` turns it into Effigy poses.
public struct SourceAnimation: Sendable {
    public var name: String
    /// "BVH", "glTF" …
    public var format: String
    public var joints: [String]
    public var parents: [Int?]
    /// Rest (bind) pose world transform per joint.
    public var rest: [simd_float4x4]
    /// World transform per joint, per frame.
    public var frames: [[simd_float4x4]]
    public var fps: Double

    public var duration: Double { Double(max(0, frames.count - 1)) / fps }
}

public enum AnimationImportError: LocalizedError, Equatable {
    case unreadable(String)
    case noAnimation
    case notAHumanSkeleton(missing: [String])
    case unsupported(String)

    public var errorDescription: String? {
        switch self {
        case .unreadable(let why): return "Effigy couldn't read the file: \(why)."
        case .noAnimation: return "The file has no animation in it."
        case .notAHumanSkeleton(let missing):
            return "Couldn't find a human skeleton in it (no \(missing.prefix(4).joined(separator: ", "))). Effigy matches bones by name — Mixamo, UE Mannequin, MetaHuman, Unity, Rigify, Biped, Daz and CMU names all work."
        case .unsupported(let ext): return "Effigy can't read .\(ext) files."
        }
    }
}

/// Reads the formats Effigy understands natively.
public enum AnimationFile {
    /// Read without help. Other formats (FBX, USD, DAE) are converted to .glb first.
    public static let nativeExtensions: Set<String> = ["bvh", "glb", "gltf"]

    /// A frame rate from key spacing, snapped to a common rate when it's within 3%; otherwise
    /// the exact rate.
    static func snapFPS(_ raw: Double) -> Double {
        guard raw.isFinite, raw > 0 else { return 30 }
        let common: [Double] = [24, 25, 30, 48, 50, 60, 90, 120]
        if let snap = common.min(by: { abs($0 - raw) < abs($1 - raw) }), abs(snap - raw) / raw < 0.03 { return snap }
        return raw
    }

    public static func read(_ url: URL) throws -> [SourceAnimation] {
        switch url.pathExtension.lowercased() {
        case "bvh": return [try BVHAnimationReader.read(url)]
        case "glb", "gltf": return try GLTFAnimationReader.read(url)
        default: throw AnimationImportError.unsupported(url.pathExtension.lowercased())
        }
    }
}

// MARK: - BVH

public enum BVHAnimationReader {
    public static func read(_ url: URL) throws -> SourceAnimation {
        let text: String
        if let t = try? String(contentsOf: url, encoding: .utf8) {
            text = t
        } else if let t = try? String(contentsOf: url, encoding: .isoLatin1) {
            text = t
        } else {
            throw AnimationImportError.unreadable("it isn't a text file")
        }
        return try parse(text, name: url.deletingPathExtension().lastPathComponent)
    }

    struct Joint {
        var name: String
        var parent: Int?
        var offset: Vec3
        var channels: [String]
        var channelStart: Int
    }

    /// End Sites become joints named "<parent>_End" so finger and toe tips can be used.
    public static func parse(_ text: String, name: String) throws -> SourceAnimation {
        let tokens = text.split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "\n" || $0 == "\r" })
        var i = 0
        func next() -> Substring? {
            guard i < tokens.count else { return nil }
            defer { i += 1 }
            return tokens[i]
        }
        guard next().map({ $0.replacingOccurrences(of: "\u{FEFF}", with: "").uppercased() }) == "HIERARCHY" else { throw AnimationImportError.unreadable("it doesn't start with HIERARCHY") }

        var joints: [Joint] = []
        var stack: [Int] = []
        var channelCount = 0
        var pendingName: String?
        hierarchy: while let t = next() {
            switch t.uppercased() {
            case "ROOT", "JOINT":
                pendingName = next().map(String.init)
            case "END":
                _ = next()   // "Site"
                let parentName = stack.last.map { joints[$0].name } ?? "joint"
                pendingName = parentName + "_End"
            case "{":
                joints.append(Joint(name: pendingName ?? "joint\(joints.count)", parent: stack.last, offset: .zero,
                                    channels: [], channelStart: channelCount))
                stack.append(joints.count - 1)
                pendingName = nil
            case "}":
                _ = stack.popLast()
            case "OFFSET":
                let v = Vec3(Float(next() ?? "") ?? 0, Float(next() ?? "") ?? 0, Float(next() ?? "") ?? 0)
                if let top = stack.last { joints[top].offset = v }
            case "CHANNELS":
                let n = Int(next() ?? "") ?? 0
                var ch: [String] = []
                for _ in 0..<n { ch.append(String(next() ?? "").lowercased()) }
                if let top = stack.last {
                    joints[top].channels = ch
                    joints[top].channelStart = channelCount
                    channelCount += n
                }
            case "MOTION":
                break hierarchy
            default:
                break
            }
        }
        guard !joints.isEmpty else { throw AnimationImportError.unreadable("it has no joints") }

        // "Frames: N" then "Frame Time: t".
        var frameCount = 0
        while let t = next() {
            if t.lowercased().hasPrefix("frames") {
                var v = next()
                if v == ":" { v = next() }
                frameCount = Int(v ?? "") ?? 0
                break
            }
        }
        guard frameCount > 0 else { throw AnimationImportError.noAnimation }
        var frameTime = 1.0 / 30
        while let t = next() {
            if t.lowercased().hasPrefix("time") {
                var v = next()
                if v == ":" { v = next() }
                frameTime = Double(v ?? "") ?? frameTime
                break
            }
        }
        if !(frameTime > 0.001 && frameTime < 1) { frameTime = 1.0 / 30 }

        let restLocal = joints.map { simd_float4x4(rotation: simd_quatf(ix: 0, iy: 0, iz: 0, r: 1), translation: $0.offset) }
        let rest = world(restLocal, joints)

        var frames: [[simd_float4x4]] = []
        frames.reserveCapacity(frameCount)
        var values = [Float](repeating: 0, count: channelCount)
        for _ in 0..<frameCount {
            guard tokens.count - i >= channelCount else { break }   // a truncated last frame
            for c in 0..<channelCount { values[c] = Float(tokens[i + c]) ?? 0 }
            i += channelCount
            var local: [simd_float4x4] = []
            local.reserveCapacity(joints.count)
            for j in joints {
                var t = j.offset
                var r = simd_quatf(ix: 0, iy: 0, iz: 0, r: 1)
                for (c, name) in j.channels.enumerated() {
                    let v = values[j.channelStart + c]
                    switch name {
                    case "xposition": t.x = v
                    case "yposition": t.y = v
                    case "zposition": t.z = v
                    case "xrotation": r = r * simd_quatf(angle: v * .pi / 180, axis: Vec3(1, 0, 0))
                    case "yrotation": r = r * simd_quatf(angle: v * .pi / 180, axis: Vec3(0, 1, 0))
                    case "zrotation": r = r * simd_quatf(angle: v * .pi / 180, axis: Vec3(0, 0, 1))
                    default: break
                    }
                }
                local.append(simd_float4x4(rotation: r.normalized, translation: t))
            }
            frames.append(world(local, joints))
        }
        guard frames.count >= 1 else { throw AnimationImportError.noAnimation }
        if frames.count == 1 { frames.append(frames[0]) }
        return SourceAnimation(name: name, format: "BVH", joints: joints.map(\.name), parents: joints.map(\.parent),
                               rest: rest, frames: frames, fps: AnimationFile.snapFPS(1 / frameTime))
    }

    /// Parents always come before children in a BVH, so one pass is enough.
    static func world(_ local: [simd_float4x4], _ joints: [Joint]) -> [simd_float4x4] {
        var out = local
        for (k, j) in joints.enumerated() {
            if let p = j.parent { out[k] = out[p] * local[k] }
        }
        return out
    }
}

// MARK: - glTF / GLB

public enum GLTFAnimationReader {
    public static func read(_ url: URL) throws -> [SourceAnimation] {
        let data: Data
        do { data = try Data(contentsOf: url) } catch { throw AnimationImportError.unreadable(error.localizedDescription) }
        return try parse(data, baseURL: url.deletingLastPathComponent(), name: url.deletingPathExtension().lastPathComponent)
    }

    /// One `SourceAnimation` per glTF animation that moves at least a few nodes.
    public static func parse(_ data: Data, baseURL: URL?, name: String) throws -> [SourceAnimation] {
        let (json, bin) = try split(data)
        let doc = try Document(json: json, bin: bin, baseURL: baseURL)
        let nodeCount = doc.nodes.count
        guard nodeCount > 0 else { throw AnimationImportError.unreadable("it has no nodes") }

        // Hierarchy and a parents-first order.
        var parents = [Int?](repeating: nil, count: nodeCount)
        for (i, n) in doc.nodes.enumerated() {
            for c in (n["children"] as? [Int]) ?? [] where c >= 0 && c < nodeCount { parents[c] = i }
        }
        var order: [Int] = []
        var visited = [Bool](repeating: false, count: nodeCount)
        func visit(_ i: Int) {
            guard !visited[i] else { return }
            visited[i] = true
            order.append(i)
            for c in (doc.nodes[i]["children"] as? [Int]) ?? [] where c >= 0 && c < nodeCount { visit(c) }
        }
        for i in 0..<nodeCount where parents[i] == nil { visit(i) }
        for i in 0..<nodeCount { visit(i) }

        let names = doc.nodes.enumerated().map { i, n in (n["name"] as? String) ?? "node\(i)" }
        let base = doc.nodes.map(NodeTRS.init)
        func worlds(_ trs: [NodeTRS]) -> [simd_float4x4] {
            var out = [simd_float4x4](repeating: matrix_identity_float4x4, count: nodeCount)
            for i in order {
                let local = trs[i].matrix
                out[i] = parents[i].map { out[$0] * local } ?? local
            }
            return out
        }
        let rest = worlds(base)

        let animations = (doc.json["animations"] as? [[String: Any]]) ?? []
        guard !animations.isEmpty else { throw AnimationImportError.noAnimation }
        var out: [SourceAnimation] = []
        for (a, anim) in animations.enumerated() {
            let samplerDefs = (anim["samplers"] as? [[String: Any]]) ?? []
            var samplers: [Int: Sampler] = [:]
            var channels: [(node: Int, path: String, sampler: Int)] = []
            for ch in (anim["channels"] as? [[String: Any]]) ?? [] {
                guard let s = ch["sampler"] as? Int, s >= 0, s < samplerDefs.count,
                      let target = ch["target"] as? [String: Any], let node = target["node"] as? Int,
                      node >= 0, node < nodeCount, let path = target["path"] as? String,
                      ["translation", "rotation", "scale"].contains(path) else { continue }
                if samplers[s] == nil {
                    let def = samplerDefs[s]
                    guard let input = def["input"] as? Int, let output = def["output"] as? Int,
                          let times = try? doc.floats(input).values, !times.isEmpty,
                          let values = try? doc.floats(output) else { continue }
                    samplers[s] = Sampler(times: times, values: values.values, comps: values.comps,
                                          interpolation: (def["interpolation"] as? String) ?? "LINEAR")
                }
                channels.append((node, path, s))
            }
            let movedNodes = Set(channels.filter { $0.path == "rotation" }.map(\.node))
            guard movedNodes.count >= 5 else { continue }

            let used = Set(channels.map(\.sampler)).compactMap { samplers[$0] }
            let start = used.compactMap { $0.times.first }.min() ?? 0
            let end = used.compactMap { $0.times.last }.max() ?? 0
            let fps = frameRate(used)
            let count = max(2, Int((Double(end - start) * fps).rounded()) + 1)
            var frames: [[simd_float4x4]] = []
            frames.reserveCapacity(count)
            for f in 0..<count {
                let t = min(end, start + Float(Double(f) / fps))
                var trs = base
                for ch in channels {
                    guard let s = samplers[ch.sampler] else { continue }
                    let v = s.sample(at: t, rotation: ch.path == "rotation")
                    switch ch.path {
                    case "translation" where v.count >= 3: trs[ch.node].t = Vec3(v[0], v[1], v[2])
                    case "rotation" where v.count >= 4: trs[ch.node].r = simd_quatf(ix: v[0], iy: v[1], iz: v[2], r: v[3]).normalized
                    case "scale" where v.count >= 3: trs[ch.node].s = Vec3(v[0], v[1], v[2])
                    default: break
                    }
                    trs[ch.node].matrixOverride = nil
                }
                frames.append(worlds(trs))
            }
            let animName = (anim["name"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                ?? (animations.count == 1 ? name : "\(name) \(a + 1)")
            out.append(SourceAnimation(name: animName, format: "glTF", joints: names, parents: parents,
                                       rest: rest, frames: frames, fps: fps))
        }
        guard !out.isEmpty else { throw AnimationImportError.noAnimation }
        return out
    }

    /// The key spacing most channels use, snapped to a common rate.
    static func frameRate(_ samplers: [Sampler]) -> Double {
        var gaps: [Float] = []
        for s in samplers where s.times.count > 2 {
            for k in 1..<min(s.times.count, 200) { gaps.append(s.times[k] - s.times[k - 1]) }
        }
        guard let g = gaps.filter({ $0 > 1e-4 }).median(), g > 0 else { return 30 }
        // glTF keys are resampled, so any whole rate in a sensible range will do.
        return max(10, min(120, AnimationFile.snapFPS(1 / Double(g)).rounded()))
    }

    struct NodeTRS {
        var t = Vec3.zero
        var r = simd_quatf(ix: 0, iy: 0, iz: 0, r: 1)
        var s = Vec3(1, 1, 1)
        var matrixOverride: simd_float4x4?

        init(_ node: [String: Any]) {
            if let m = node["matrix"] as? [Double], m.count == 16 {
                let f = m.map(Float.init)
                matrixOverride = simd_float4x4(SIMD4(f[0], f[1], f[2], f[3]), SIMD4(f[4], f[5], f[6], f[7]),
                                               SIMD4(f[8], f[9], f[10], f[11]), SIMD4(f[12], f[13], f[14], f[15]))
            }
            if let v = node["translation"] as? [Double], v.count == 3 { t = Vec3(Float(v[0]), Float(v[1]), Float(v[2])) }
            if let v = node["rotation"] as? [Double], v.count == 4 {
                r = simd_quatf(ix: Float(v[0]), iy: Float(v[1]), iz: Float(v[2]), r: Float(v[3])).normalized
            }
            if let v = node["scale"] as? [Double], v.count == 3 { s = Vec3(Float(v[0]), Float(v[1]), Float(v[2])) }
        }

        var matrix: simd_float4x4 {
            if let m = matrixOverride { return m }
            var m = simd_float4x4(r)
            m.columns.0 *= s.x
            m.columns.1 *= s.y
            m.columns.2 *= s.z
            m.columns.3 = SIMD4(t.x, t.y, t.z, 1)
            return m
        }
    }

    struct Sampler {
        var times: [Float]
        var values: [Float]
        var comps: Int
        var interpolation: String

        /// Value at time `t`. CUBICSPLINE keys carry (in-tangent, value, out-tangent); the
        /// value is used and interpolated linearly.
        func sample(at t: Float, rotation: Bool) -> [Float] {
            let cubic = interpolation == "CUBICSPLINE"
            let stride = cubic ? comps * 3 : comps
            let keys = min(times.count, values.count / max(1, stride))
            guard keys > 0 else { return [] }
            func value(_ k: Int) -> [Float] {
                let o = k * stride + (cubic ? comps : 0)
                return Array(values[o..<(o + comps)])
            }
            if t <= times[0] || keys == 1 { return value(0) }
            if t >= times[keys - 1] { return value(keys - 1) }
            var lo = 0, hi = keys - 1
            while hi - lo > 1 {
                let mid = (lo + hi) / 2
                if times[mid] <= t { lo = mid } else { hi = mid }
            }
            if interpolation == "STEP" { return value(lo) }
            let span = times[hi] - times[lo]
            let w = span > 0 ? (t - times[lo]) / span : 0
            let a = value(lo), b = value(hi)
            if rotation && comps == 4 {
                let qa = simd_quatf(ix: a[0], iy: a[1], iz: a[2], r: a[3])
                let qb = simd_quatf(ix: b[0], iy: b[1], iz: b[2], r: b[3])
                let q = simd_slerp(qa, qb, w)
                return [q.imag.x, q.imag.y, q.imag.z, q.real]
            }
            return (0..<comps).map { a[$0] + (b[$0] - a[$0]) * w }
        }
    }

    /// The JSON and binary chunks of a .glb, or the JSON of a .gltf.
    static func split(_ data: Data) throws -> ([String: Any], Data?) {
        var r = BinaryReader(data)
        if data.count >= 20, (try? r.u32()) == 0x4654_6C67 {
            _ = try r.u32()          // version
            _ = try r.u32()          // total length
            var json: [String: Any]?
            var bin: Data?
            while r.remaining >= 8 {
                let len = Int(try r.u32())
                let type = try r.u32()
                guard r.remaining >= len else { break }
                let chunk = try r.bytes(len)
                if type == 0x4E4F_534A {
                    json = (try? JSONSerialization.jsonObject(with: chunk)) as? [String: Any]
                } else if type == 0x004E_4942 {
                    bin = chunk
                }
            }
            guard let json else { throw AnimationImportError.unreadable("its glTF header is damaged") }
            return (json, bin)
        }
        guard let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            throw AnimationImportError.unreadable("it isn't glTF")
        }
        return (json, nil)
    }

    struct Document {
        var json: [String: Any]
        var nodes: [[String: Any]]
        var buffers: [Data]
        var views: [[String: Any]]
        var accessors: [[String: Any]]

        init(json: [String: Any], bin: Data?, baseURL: URL?) throws {
            self.json = json
            nodes = (json["nodes"] as? [[String: Any]]) ?? []
            views = (json["bufferViews"] as? [[String: Any]]) ?? []
            accessors = (json["accessors"] as? [[String: Any]]) ?? []
            var bufs: [Data] = []
            for b in (json["buffers"] as? [[String: Any]]) ?? [] {
                if let uri = b["uri"] as? String {
                    if uri.hasPrefix("data:"), let comma = uri.firstIndex(of: ",") {
                        bufs.append(Data(base64Encoded: String(uri[uri.index(after: comma)...])) ?? Data())
                    } else if let baseURL {
                        let file = baseURL.appendingPathComponent(uri.removingPercentEncoding ?? uri)
                        guard let d = try? Data(contentsOf: file) else {
                            throw AnimationImportError.unreadable("its data file \(file.lastPathComponent) is missing")
                        }
                        bufs.append(d)
                    } else {
                        bufs.append(Data())
                    }
                } else {
                    bufs.append(bin ?? Data())
                }
            }
            buffers = bufs
        }

        /// An accessor's elements as floats (normalized integers scaled to 0…1 or -1…1).
        func floats(_ index: Int) throws -> (values: [Float], comps: Int) {
            guard index >= 0, index < accessors.count else { throw AnimationImportError.unreadable("an accessor is missing") }
            let a = accessors[index]
            let count = (a["count"] as? Int) ?? 0
            let comps: Int
            switch (a["type"] as? String) ?? "SCALAR" {
            case "VEC2": comps = 2
            case "VEC3": comps = 3
            case "VEC4", "MAT2": comps = 4
            case "MAT3": comps = 9
            case "MAT4": comps = 16
            default: comps = 1
            }
            let type = (a["componentType"] as? Int) ?? 5126
            let normalized = (a["normalized"] as? Bool) ?? false
            let size: Int
            switch type {
            case 5120, 5121: size = 1
            case 5122, 5123: size = 2
            default: size = 4
            }
            guard let viewIndex = a["bufferView"] as? Int, viewIndex >= 0, viewIndex < views.count else {
                return ([Float](repeating: 0, count: count * comps), comps)
            }
            let view = views[viewIndex]
            let bufferIndex = (view["buffer"] as? Int) ?? 0
            guard bufferIndex >= 0, bufferIndex < buffers.count else { throw AnimationImportError.unreadable("a buffer is missing") }
            let buffer = buffers[bufferIndex]
            let start = ((view["byteOffset"] as? Int) ?? 0) + ((a["byteOffset"] as? Int) ?? 0)
            let stride = (view["byteStride"] as? Int) ?? (comps * size)
            var out = [Float](repeating: 0, count: count * comps)
            buffer.withUnsafeBytes { raw in
                for e in 0..<count {
                    for c in 0..<comps {
                        let off = start + e * stride + c * size
                        guard off >= 0, off + size <= raw.count else { continue }
                        let v: Float
                        switch type {
                        case 5120:
                            let x = Float(raw.loadUnaligned(fromByteOffset: off, as: Int8.self))
                            v = normalized ? max(x / 127, -1) : x
                        case 5121:
                            let x = Float(raw.loadUnaligned(fromByteOffset: off, as: UInt8.self))
                            v = normalized ? x / 255 : x
                        case 5122:
                            let x = Float(raw.loadUnaligned(fromByteOffset: off, as: Int16.self))
                            v = normalized ? max(x / 32767, -1) : x
                        case 5123:
                            let x = Float(raw.loadUnaligned(fromByteOffset: off, as: UInt16.self))
                            v = normalized ? x / 65535 : x
                        case 5125:
                            v = Float(raw.loadUnaligned(fromByteOffset: off, as: UInt32.self))
                        default:
                            v = raw.loadUnaligned(fromByteOffset: off, as: Float.self)
                        }
                        out[e * comps + c] = v
                    }
                }
            }
            return (out, comps)
        }
    }
}
