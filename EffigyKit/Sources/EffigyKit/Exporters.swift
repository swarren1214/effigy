import Foundation
import simd

public enum ExportFormat: String, Codable, CaseIterable, Sendable, Identifiable {
    case glb, bvh
    public var id: String { rawValue }
    public var title: String {
        switch self {
        case .glb: return "glTF binary (.glb) — Unreal"
        case .bvh: return "BVH — Blender, MotionBuilder"
        }
    }
    public var fileExtension: String { rawValue }
}

public enum Exporter {
    public static func write(_ take: ProcessedTake, name: String, format: ExportFormat, to url: URL) throws {
        switch format {
        case .glb: try GLBWriter.data(for: take, name: name).write(to: url)
        case .bvh: try BVHWriter.text(for: take).write(to: url, atomically: true, encoding: .utf8)
        }
    }
}

/// Length used to draw each bone (metres): distance to its main child, or the bone's default.
func drawLength(_ i: Int, rest: RestSkeleton) -> Float {
    let bones = EffigySkeleton.bones
    if let child = bones.indices.first(where: { bones[$0].parent == i && bones[i].tail != nil && bones[$0].head == bones[i].tail }) {
        return rest.offsets[child].length
    }
    if bones[i].finger != nil, let child = bones.indices.first(where: { bones[$0].parent == i && bones[$0].finger != nil }) {
        return rest.offsets[child].length
    }
    if bones[i].finger != nil { return bones[i].defaultLength * rest.handScale }
    return bones[i].defaultLength
}

// MARK: - glTF binary

/// Writes a .glb with the Effigy skeleton, a simple skinned stick-figure mesh (so Unreal and
/// Blender have something to show and a skeleton to import) and the take as one animation.
/// glTF is Y-up, metres, character facing +Z — the same conventions Effigy uses internally.
public enum GLBWriter {

    public static func data(for take: ProcessedTake, name: String) throws -> Data {
        let bones = EffigySkeleton.bones
        let rest = take.rest
        let restWorld = rest.restWorldPositions
        var bin = Data()
        var bufferViews: [[String: Any]] = []
        var accessors: [[String: Any]] = []

        func addView(_ d: Data, target: Int? = nil) -> Int {
            while bin.count % 4 != 0 { bin.append(0) }
            var v: [String: Any] = ["buffer": 0, "byteOffset": bin.count, "byteLength": d.count]
            if let target { v["target"] = target }
            bin.append(d)
            bufferViews.append(v)
            return bufferViews.count - 1
        }
        func floatData(_ xs: [Float]) -> Data { xs.withUnsafeBufferPointer { Data(buffer: $0) } }
        func addAccessor(floats: [Float], type: String, count: Int, target: Int? = nil, minMax: Bool = false) -> Int {
            let view = addView(floatData(floats), target: target)
            var a: [String: Any] = ["bufferView": view, "componentType": 5126, "count": count, "type": type]
            if minMax {
                let comps = floats.count / max(count, 1)
                var mn = [Float](repeating: .greatestFiniteMagnitude, count: comps)
                var mx = [Float](repeating: -.greatestFiniteMagnitude, count: comps)
                for (i, f) in floats.enumerated() { mn[i % comps] = min(mn[i % comps], f); mx[i % comps] = max(mx[i % comps], f) }
                a["min"] = mn.map(Double.init)
                a["max"] = mx.map(Double.init)
            }
            accessors.append(a)
            return accessors.count - 1
        }

        // Nodes: one per bone, rest offsets as translations, identity rest rotations.
        var nodes: [[String: Any]] = bones.enumerated().map { i, b in
            var n: [String: Any] = ["name": b.name]
            let t = i == 1 ? rest.offsets[1] : rest.offsets[i]
            if t.length > 0 { n["translation"] = [Double(t.x), Double(t.y), Double(t.z)] }
            let kids = EffigySkeleton.children(of: i)
            if !kids.isEmpty { n["children"] = kids }
            return n
        }

        // Stick-figure mesh: an elongated octahedron per bone, skinned 100% to that bone.
        var positions: [Float] = [], normals: [Float] = [], joints: [UInt8] = [], weights: [Float] = []
        for (i, b) in bones.enumerated() where i > 0 {
            let len = drawLength(i, rest: rest)
            guard len > 0.005 else { continue }
            let h = restWorld[i]
            let d = b.restDirection
            let t = h + d * len
            let side1 = (abs(d.y) > 0.9 ? Vec3(1, 0, 0) : Vec3(0, 1, 0)).perpendicular(to: d).normalized
            let side2 = simd_cross(d, side1)
            let r = max(0.008, min(0.03, len * 0.12))
            let mid = h + d * (len * 0.2)
            let ring = [mid + side1 * r, mid + side2 * r, mid - side1 * r, mid - side2 * r]
            for k in 0..<4 {
                let a = ring[k], c = ring[(k + 1) % 4]
                for tri in [[h, c, a], [t, a, c]] {
                    let n = simd_cross(tri[1] - tri[0], tri[2] - tri[0]).normalized
                    for v in tri {
                        positions += [v.x, v.y, v.z]
                        normals += [n.x, n.y, n.z]
                        joints += [UInt8(i), 0, 0, 0]
                        weights += [1, 0, 0, 0]
                    }
                }
            }
        }
        let vertexCount = positions.count / 3
        let posAcc = addAccessor(floats: positions, type: "VEC3", count: vertexCount, target: 34962, minMax: true)
        let nrmAcc = addAccessor(floats: normals, type: "VEC3", count: vertexCount, target: 34962)
        let jointView = addView(Data(joints), target: 34962)
        accessors.append(["bufferView": jointView, "componentType": 5121, "count": vertexCount, "type": "VEC4"])
        let jntAcc = accessors.count - 1
        let wgtAcc = addAccessor(floats: weights, type: "VEC4", count: vertexCount, target: 34962)

        // Inverse bind matrices: rest pose is pure translation, so the inverse is -restWorld.
        var ibm: [Float] = []
        for p in restWorld {
            ibm += [1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, -p.x, -p.y, -p.z, 1]
        }
        let ibmAcc = addAccessor(floats: ibm, type: "MAT4", count: bones.count)

        // Animation.
        let n = take.frames.count
        let times = (0..<n).map { Float(Double($0) / take.fps) }
        let timeAcc = addAccessor(floats: times, type: "SCALAR", count: n, minMax: true)
        var samplers: [[String: Any]] = []
        var channels: [[String: Any]] = []
        func addChannel(node: Int, path: String, output: Int) {
            samplers.append(["input": timeAcc, "output": output, "interpolation": "LINEAR"])
            channels.append(["sampler": samplers.count - 1, "target": ["node": node, "path": path]])
        }
        for i in bones.indices {
            var q: [Float] = []
            q.reserveCapacity(n * 4)
            for f in take.frames { let r = f.localRotations[i]; q += [r.imag.x, r.imag.y, r.imag.z, r.real] }
            addChannel(node: i, path: "rotation", output: addAccessor(floats: q, type: "VEC4", count: n))
        }
        var rootT: [Float] = [], pelvisT: [Float] = []
        for f in take.frames {
            rootT += [f.rootTranslation.x, f.rootTranslation.y, f.rootTranslation.z]
            pelvisT += [f.pelvisTranslation.x, f.pelvisTranslation.y, f.pelvisTranslation.z]
        }
        addChannel(node: 0, path: "translation", output: addAccessor(floats: rootT, type: "VEC3", count: n))
        addChannel(node: 1, path: "translation", output: addAccessor(floats: pelvisT, type: "VEC3", count: n))

        let meshNode = nodes.count
        nodes.append(["name": "\(name)_Mesh", "mesh": 0, "skin": 0])

        let json: [String: Any] = [
            "asset": ["version": "2.0", "generator": "Effigy"],
            "scene": 0,
            "scenes": [["name": name, "nodes": [0, meshNode]]],
            "nodes": nodes,
            "meshes": [["name": "EffigyStick", "primitives": [[
                "attributes": ["POSITION": posAcc, "NORMAL": nrmAcc, "JOINTS_0": jntAcc, "WEIGHTS_0": wgtAcc],
                "material": 0
            ]]]],
            "materials": [["name": "M_EffigyStick", "pbrMetallicRoughness": ["baseColorFactor": [0.85, 0.87, 0.92, 1.0], "metallicFactor": 0.0, "roughnessFactor": 0.6]]],
            "skins": [["name": "Effigy", "joints": Array(bones.indices), "inverseBindMatrices": ibmAcc, "skeleton": 0]],
            "animations": [["name": name, "samplers": samplers, "channels": channels]],
            "buffers": [["byteLength": bin.count]],
            "bufferViews": bufferViews,
            "accessors": accessors
        ]
        var jsonData = try JSONSerialization.data(withJSONObject: json, options: [.sortedKeys])
        while jsonData.count % 4 != 0 { jsonData.append(0x20) }
        while bin.count % 4 != 0 { bin.append(0) }

        var w = BinaryWriter()
        w.u32(0x4654_6C67)                                   // "glTF"
        w.u32(2)
        w.u32(UInt32(12 + 8 + jsonData.count + 8 + bin.count))
        w.u32(UInt32(jsonData.count)); w.u32(0x4E4F_534A); w.bytes(jsonData)   // JSON
        w.u32(UInt32(bin.count)); w.u32(0x004E_4942); w.bytes(bin)             // BIN
        return w.data
    }
}

// MARK: - BVH

public enum BVHWriter {
    /// BVH in centimetres. Rotation channels are written Z Y X, which matches Effigy's
    /// X-then-Y-then-Z Euler decomposition (R = Rz · Ry · Rx).
    public static func text(for take: ProcessedTake) -> String {
        let bones = EffigySkeleton.bones
        let rest = take.rest
        var out = "HIERARCHY\n"
        // BVH motion rows list channels in the order the hierarchy declares joints (depth
        // first), which isn't bone-index order once the fingers are in.
        var order: [Int] = []
        func fmt(_ v: Float) -> String { String(format: "%.4f", v) }
        func writeBone(_ i: Int, depth: Int) {
            let pad = String(repeating: "  ", count: depth)
            order.append(i)
            let o = (i == 1 ? rest.offsets[1] : rest.offsets[i]) * 100
            out += pad + (i == 0 ? "ROOT " : "JOINT ") + bones[i].name + "\n" + pad + "{\n"
            out += pad + "  OFFSET \(fmt(o.x)) \(fmt(o.y)) \(fmt(o.z))\n"
            if i <= 1 {
                out += pad + "  CHANNELS 6 Xposition Yposition Zposition Zrotation Yrotation Xrotation\n"
            } else {
                out += pad + "  CHANNELS 3 Zrotation Yrotation Xrotation\n"
            }
            let kids = EffigySkeleton.children(of: i)
            if kids.isEmpty {
                let end = bones[i].restDirection * drawLength(i, rest: rest) * 100
                out += pad + "  End Site\n" + pad + "  {\n" + pad + "    OFFSET \(fmt(end.x)) \(fmt(end.y)) \(fmt(end.z))\n" + pad + "  }\n"
            }
            for k in kids { writeBone(k, depth: depth + 1) }
            out += pad + "}\n"
        }
        writeBone(0, depth: 0)

        // Continuous Euler curves per bone.
        let eulers: [[Vec3]] = bones.indices.map { i in
            EulerXYZ.unwrap(take.frames.map { EulerXYZ.degrees(from: $0.localRotations[i]) })
        }
        out += "MOTION\nFrames: \(take.frames.count)\nFrame Time: \(String(format: "%.6f", 1 / take.fps))\n"
        for (f, frame) in take.frames.enumerated() {
            var row: [String] = []
            for i in order {
                if i == 0 { let t = frame.rootTranslation * 100; row += [fmt(t.x), fmt(t.y), fmt(t.z)] }
                if i == 1 { let t = frame.pelvisTranslation * 100; row += [fmt(t.x), fmt(t.y), fmt(t.z)] }
                let e = eulers[i][f]
                row += [fmt(e.z), fmt(e.y), fmt(e.x)]
            }
            out += row.joined(separator: " ") + "\n"
        }
        return out
    }
}
