import AppKit
import EffigyKit
import SceneKit
import simd

/// Something the take preview can pose from a solved frame.
@MainActor
protocol PreviewCharacter: AnyObject {
    var node: SCNNode { get }
    func apply(_ frame: SolvedFrame, rest: RestSkeleton)
}

private func identityQuat() -> simd_quatf { simd_quatf(ix: 0, iy: 0, iz: 0, r: 1) }

// MARK: - Skeleton

/// The solved skeleton as sticks and joints.
@MainActor
final class SkeletonFigure {
    let node = SCNNode()
    private var sticks: [Int: SCNNode] = [:]
    private var joints: [SCNNode] = []

    init(color: NSColor = .white) {
        let stickMaterial = SCNMaterial()
        stickMaterial.diffuse.contents = color
        stickMaterial.lightingModel = .constant
        stickMaterial.readsFromDepthBuffer = false     // always visible, even inside a character
        let jointMaterial = SCNMaterial()
        jointMaterial.diffuse.contents = NSColor.systemTeal
        jointMaterial.lightingModel = .constant
        jointMaterial.readsFromDepthBuffer = false
        for (i, b) in EffigySkeleton.bones.enumerated() {
            guard let p = b.parent, p != 0 else { continue }
            let finger = b.finger != nil
            let cyl = SCNCylinder(radius: finger ? 0.003 : 0.008, height: 1)
            cyl.materials = [stickMaterial]
            let n = SCNNode(geometry: cyl)
            n.renderingOrder = 100
            node.addChildNode(n)
            sticks[i] = n
        }
        for b in EffigySkeleton.bones {
            let s = SCNSphere(radius: b.finger != nil ? 0.005 : 0.014)
            s.materials = [jointMaterial]
            let n = SCNNode(geometry: s)
            n.renderingOrder = 101
            node.addChildNode(n)
            joints.append(n)
        }
    }

    func apply(positions: [Vec3]) {
        guard positions.count == EffigySkeleton.bones.count else { return }
        for (i, b) in EffigySkeleton.bones.enumerated() {
            joints[i].simdPosition = positions[i]
            joints[i].isHidden = i == 0
            guard let stick = sticks[i], let p = b.parent else { continue }
            let a = positions[p], c = positions[i]
            let d = c - a
            let len = simd_length(d)
            stick.isHidden = len < 1e-4
            guard len >= 1e-4 else { continue }
            stick.simdPosition = (a + c) / 2
            stick.simdScale = Vec3(1, len, 1)
            stick.simdOrientation = simd_quatf(from: Vec3(0, 1, 0), to: d / len)
        }
    }
}

// MARK: - Built-in mannequin

/// A simple body made of capsules, one per bone, posed by the same forward kinematics as the
/// solver. Nothing to load, so it works out of the box.
@MainActor
final class BuiltInMannequin: PreviewCharacter {
    let node = SCNNode()
    private var bones: [SCNNode] = []
    private var parts: [Int: SCNNode] = [:]
    private var builtFor: RestSkeleton?

    init() {}

    private func build(_ rest: RestSkeleton) {
        node.childNodes.forEach { $0.removeFromParentNode() }
        bones = []
        parts = [:]
        let material = SCNMaterial()
        material.diffuse.contents = NSColor(white: 0.72, alpha: 1)
        material.roughness.contents = 0.6
        material.lightingModel = .physicallyBased
        let skel = EffigySkeleton.bones
        for (i, b) in skel.enumerated() {
            let n = SCNNode()
            n.name = b.name
            (b.parent.map { bones[$0] } ?? node).addChildNode(n)
            bones.append(n)
            guard i > 0 else { continue }
            let length = boneLength(i, rest)
            let radius = Self.radius(for: b.name)
            guard length > 0.005, radius > 0 else { continue }
            let capsule = SCNCapsule(capRadius: CGFloat(radius), height: CGFloat(max(length, radius * 2)))
            capsule.materials = [material]
            let part = SCNNode(geometry: capsule)
            part.simdOrientation = simd_quatf(from: Vec3(0, 1, 0), to: b.restDirection)
            part.simdPosition = b.restDirection * (length / 2)
            n.addChildNode(part)
            parts[i] = part
        }
        if let head = EffigySkeleton.index(of: "head") {
            let skull = SCNSphere(radius: 0.105)
            skull.materials = [material]
            let s = SCNNode(geometry: skull)
            s.simdPosition = Vec3(0, 0.1, 0.01)
            bones[head].addChildNode(s)
        }
        builtFor = rest
    }

    private func boneLength(_ i: Int, _ rest: RestSkeleton) -> Float {
        let skel = EffigySkeleton.bones
        if let child = skel.indices.first(where: { skel[$0].parent == i && (skel[$0].head == skel[i].tail && skel[i].tail != nil || (skel[i].finger != nil && skel[$0].finger != nil)) }) {
            return rest.offsets[child].length
        }
        if skel[i].name == "pelvis" { return 0.12 }
        return skel[i].defaultLength * (skel[i].finger != nil ? rest.handScale : 1)
    }

    private static func radius(for name: String) -> Float {
        if name.hasPrefix("thumb") || name.hasPrefix("index") || name.hasPrefix("middle")
            || name.hasPrefix("ring") || name.hasPrefix("pinky") { return 0.009 }
        switch name {
        case "pelvis": return 0.13
        case "spine_01", "spine_02": return 0.12
        case "spine_03", "spine_04", "spine_05": return 0.14
        case "neck_01", "neck_02": return 0.05
        case "head": return 0.0
        case "clavicle_l", "clavicle_r": return 0.045
        case "upperarm_l", "upperarm_r": return 0.05
        case "lowerarm_l", "lowerarm_r": return 0.042
        case "hand_l", "hand_r": return 0.032
        case "thigh_l", "thigh_r": return 0.075
        case "calf_l", "calf_r": return 0.055
        case "foot_l", "foot_r": return 0.045
        case "ball_l", "ball_r": return 0.035
        default: return 0.03
        }
    }

    func apply(_ frame: SolvedFrame, rest: RestSkeleton) {
        if builtFor != rest { build(rest) }
        for (i, n) in bones.enumerated() {
            n.simdOrientation = frame.localRotations[i]
            switch i {
            case 0: n.simdPosition = frame.rootTranslation
            case 1: n.simdPosition = frame.pelvisTranslation
            default: n.simdPosition = rest.offsets[i]
            }
        }
    }
}

// MARK: - Imported character

/// A rigged character loaded from a file (.usdz, .scn, .dae). Bones are matched to Effigy's by
/// name (UE5 Mannequin / MetaHuman names: pelvis, spine_01, upperarm_l, …). The character's bind
/// pose is lined up to Effigy's T-pose bone by bone, so A-pose rigs work too.
@MainActor
final class ImportedCharacter: PreviewCharacter {
    enum LoadError: LocalizedError {
        case noBones(String)
        var errorDescription: String? {
            switch self {
            case .noBones(let f): return "\(f) has no bones named like the UE5 Mannequin or a MetaHuman (pelvis, spine_01, upperarm_l…)."
            }
        }
    }

    let node = SCNNode()
    let name: String
    private let wrapper = SCNNode()
    private var map: [Int: SCNNode] = [:]
    private var bindWorld: [Int: simd_quatf] = [:]
    private var correction: [Int: simd_quatf] = [:]
    private var bindLocal: [(SCNNode, simd_quatf, Vec3)] = []
    private var charPelvisHeight: Float = 1
    private var scaledFor: Float?
    private let content: SCNNode

    init(url: URL) throws {
        name = url.deletingPathExtension().lastPathComponent
        let scene = try SCNScene(url: url, options: [.convertToYUp: true, .convertUnitsToMeters: 1])
        content = SCNNode()
        for child in scene.rootNode.childNodes { content.addChildNode(child) }
        wrapper.addChildNode(content)
        node.addChildNode(wrapper)

        // Find bones by name (exact, or ending in "_name"/":name"/"|name" for prefixed rigs).
        var byName: [String: SCNNode] = [:]
        content.enumerateHierarchy { n, _ in
            guard let raw = n.name?.lowercased() else { return }
            byName[raw] = byName[raw] ?? n
            for sep in [":", "|", "/"] {
                if let last = raw.split(separator: Character(sep)).last { byName[String(last)] = byName[String(last)] ?? n }
            }
        }
        for (i, b) in EffigySkeleton.bones.enumerated() where i > 0 {
            if let n = byName[b.name] { map[i] = n }
        }
        guard map[1] != nil, map.count >= 10 else { throw LoadError.noBones(url.lastPathComponent) }
        content.enumerateHierarchy { n, _ in bindLocal.append((n, n.simdOrientation, n.simdPosition)) }
        alignToEffigy()
    }

    /// Turns the character to face +Z with its left on +X (Effigy's rest frame), then records
    /// each mapped bone's bind orientation and the twist that lines its bind direction up with
    /// the Effigy T-pose.
    private func alignToEffigy() {
        func pos(_ name: String) -> Vec3? { EffigySkeleton.index(of: name).flatMap { map[$0] }?.simdWorldPosition }
        if let l = pos("upperarm_l"), let r = pos("upperarm_r"), let p = pos("pelvis"), let h = pos("head") ?? pos("neck_01"),
           let cur = frameRotation(primary: h - p, secondary: l - r),
           let want = frameRotation(primary: Vec3(0, 1, 0), secondary: Vec3(1, 0, 0)) {
            wrapper.simdOrientation = simd_quatf(want * cur.transpose)
        }
        // Pelvis height above the lowest foot bone, for scaling to the performer.
        if let p = pos("pelvis") {
            let feet = ["foot_l", "foot_r", "ball_l", "ball_r"].compactMap(pos).map(\.y)
            charPelvisHeight = max(0.2, p.y - (feet.min() ?? 0))
        }
        recordBind()
    }

    private func recordBind() {
        bindWorld = [:]
        correction = [:]
        let skel = EffigySkeleton.bones
        for (i, n) in map {
            bindWorld[i] = n.simdWorldOrientation
            // Main child in Effigy's skeleton that the character also has.
            let child = skel.indices.first { c in
                skel[c].parent == i && map[c] != nil &&
                    ((skel[i].tail != nil && skel[c].head == skel[i].tail) || (skel[i].finger != nil && skel[c].finger != nil))
            }
            if let c = child, let cn = map[c] {
                let d = cn.simdWorldPosition - n.simdWorldPosition
                if simd_length(d) > 1e-4 {
                    correction[i] = simd_quatf(from: simd_normalize(d), to: skel[i].restDirection)
                }
            }
        }
    }

    func apply(_ frame: SolvedFrame, rest: RestSkeleton) {
        // Scale so the character's hips are at the performer's height.
        if scaledFor != rest.pelvisHeight {
            for (n, q, p) in bindLocal { n.simdOrientation = q; n.simdPosition = p }
            let s = rest.pelvisHeight / charPelvisHeight
            wrapper.simdScale = Vec3(repeating: s)
            scaledFor = rest.pelvisHeight
            recordBind()
        }
        let world = SkeletonSolver.worldRotations(of: frame)
        // Effigy rest world rotations are identity, so `world[i]` is the change from the T-pose.
        for i in EffigySkeleton.bones.indices {
            guard let n = map[i], let bind = bindWorld[i] else { continue }
            n.simdWorldOrientation = (world[i] * (correction[i] ?? identityQuat()) * bind).normalized
        }
        if let pelvis = map[1], frame.worldPositions.count > 1 {
            pelvis.simdWorldPosition = frame.worldPositions[1]
        }
    }
}
