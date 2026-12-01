import Foundation
import simd

/// The fixed proportions of one performer on the Effigy skeleton.
public struct RestSkeleton: Codable, Sendable, Equatable {
    /// Local translation of each bone's head in its parent's frame (metres), indexed like
    /// `EffigySkeleton.bones`. Rest rotations are all identity.
    public var offsets: [Vec3]
    /// Height of the pelvis above the floor in the rest pose (metres).
    public var pelvisHeight: Float

    public init(offsets: [Vec3], pelvisHeight: Float) {
        self.offsets = offsets
        self.pelvisHeight = pelvisHeight
        placeFingers()
    }

    private enum CodingKeys: String, CodingKey { case offsets, pelvisHeight }

    /// Performers measured before fingers existed have 26 offsets; the fingers are added here.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        offsets = try c.decode([Vec3].self, forKey: .offsets)
        pelvisHeight = try c.decode(Float.self, forKey: .pelvisHeight)
        placeFingers()
    }

    /// Hand size relative to an average adult, from the forearm length.
    public var handScale: Float {
        guard let h = EffigySkeleton.index(of: "hand_l"), h < offsets.count else { return 1 }
        return min(1.3, max(0.7, offsets[h].length / 0.26))
    }

    /// Finger offsets come from fixed proportions scaled to the performer: ARKit doesn't see
    /// fingers, and Vision's 2D hand points don't give reliable lengths.
    mutating func placeFingers() {
        let bones = EffigySkeleton.bones
        if offsets.count < bones.count { offsets += Array(repeating: .zero, count: bones.count - offsets.count) }
        let s = handScale
        for (i, b) in bones.enumerated() {
            guard let f = b.finger else { continue }
            if f.segment == 0 {
                var k = FingerRef.knuckles[f.digit]
                if f.side == .right { k.x = -k.x }
                offsets[i] = k * s
            } else {
                offsets[i] = f.restDirection * FingerRef.segmentLengths[f.digit][f.segment - 1] * s
            }
        }
    }

    /// Rest-pose world position of every bone head (pelvis placed at `pelvisHeight`).
    public var restWorldPositions: [Vec3] {
        var out = Array(repeating: Vec3.zero, count: offsets.count)
        for (i, bone) in EffigySkeleton.bones.enumerated() {
            if let p = bone.parent { out[i] = out[p] + offsets[i] } else { out[i] = offsets[i] }
        }
        return out
    }
}

/// One solved frame on the Effigy skeleton.
public struct SolvedFrame: Sendable {
    /// Local rotation per bone, relative to its parent.
    public var localRotations: [simd_quatf]
    /// Root position on the floor (metres) — zero unless root motion is on.
    public var rootTranslation: Vec3
    /// Pelvis local translation relative to the root (metres).
    public var pelvisTranslation: Vec3
    /// World position of every bone head after forward kinematics (for previews and metrics).
    public var worldPositions: [Vec3]
}

public enum SkeletonSolver {

    // MARK: Rest skeleton

    /// Measures a performer's proportions from a set of poses (a T-pose, or a whole take).
    public static func measureRest(from poses: [Pose]) -> RestSkeleton {
        let bones = EffigySkeleton.bones
        var offsets = Array(repeating: Vec3.zero, count: bones.count)

        // Bone lengths: median distance from head to tail over all frames that track both.
        func length(_ i: Int) -> Float {
            let b = bones[i]
            guard let h = b.head, let t = b.tail else { return b.defaultLength }
            let ds = poses.filter { $0.isTracked(h) && $0.isTracked(t) }.map { simd_distance($0[h], $0[t]) }
            return ds.median() ?? b.defaultLength
        }
        let lengths = bones.indices.map(length)

        for (i, bone) in bones.enumerated() where bone.finger == nil {
            guard let parent = bone.parent else { continue }
            let parentBone = bones[parent]
            if parentBone.tail != nil, parentBone.tail == bone.head {
                // Main child: sits at the end of the parent along the parent's rest direction.
                offsets[i] = parentBone.restDirection * lengths[parent]
            } else if let h = bone.head, let ph = parentBone.head {
                // Side child (thighs off the pelvis, clavicles off the chest): measure the offset
                // in the parent's own frame and take the median.
                var samples: [Vec3] = []
                for pose in poses where pose.isTracked(h) && pose.isTracked(ph) {
                    guard let r = worldRotation(of: parent, in: pose, parentRotation: nil, previous: nil) else { continue }
                    samples.append(r.transpose * (pose[h] - pose[ph]))
                }
                offsets[i] = samples.componentMedian() ?? .zero
            }
        }
        // Symmetrise left/right side offsets so the skeleton isn't lopsided from noise.
        for (li, lb) in bones.enumerated() where lb.name.hasSuffix("_l") && lb.finger == nil {
            guard let ri = EffigySkeleton.index(of: String(lb.name.dropLast(2)) + "_r") else { continue }
            let l = offsets[li], r = offsets[ri]
            let avg = Vec3((abs(l.x) + abs(r.x)) / 2, (l.y + r.y) / 2, (l.z + r.z) / 2)
            offsets[li] = Vec3(l.x >= 0 ? avg.x : -avg.x, avg.y, avg.z)
            offsets[ri] = Vec3(r.x >= 0 ? avg.x : -avg.x, avg.y, avg.z)
        }
        // Pelvis height = thigh + calf + ankle height, from the rest offsets.
        let thigh = EffigySkeleton.index(of: "thigh_l")!, calf = EffigySkeleton.index(of: "calf_l")!
        let foot = EffigySkeleton.index(of: "foot_l")!
        let ankleHeight: Float = 0.08
        let pelvisHeight = -offsets[thigh].y + offsets[calf].length + offsets[foot].length + ankleHeight
        offsets[1] = Vec3(0, max(0.5, pelvisHeight), 0)
        return RestSkeleton(offsets: offsets, pelvisHeight: max(0.5, pelvisHeight))
    }

    // MARK: Per-frame solve

    /// Solves one pose onto the skeleton. `previous` supplies rotations for bones whose joints
    /// are missing or degenerate this frame, so the skeleton holds still instead of snapping.
    public static func solve(pose: Pose, rest: RestSkeleton, rootMotion: Bool, previous: SolvedFrame?,
                             curls: FingerCurls? = nil) -> SolvedFrame {
        let bones = EffigySkeleton.bones
        var world = Array(repeating: simd_quatf(ix: 0, iy: 0, iz: 0, r: 1), count: bones.count)

        // Root: on the floor under the pelvis, turned to face where the hips face.
        let hips = pose[.hips]
        var rootT = Vec3.zero
        if rootMotion {
            rootT = Vec3(hips.x, 0, hips.z)
            let f = pose.forward
            let yaw = atan2(f.x, f.z)
            world[0] = simd_quatf(angle: yaw, axis: Vec3(0, 1, 0))
        }
        let hands = curls ?? .relaxed
        for i in 1..<bones.count {
            let parentRot = world[bones[i].parent!]
            if let f = bones[i].finger {
                // Fingers: bend each segment toward the palm by the finger's curl.
                let curl = hands.value(f.side, f.digit)
                let bend = hands.bend(f.side, f.digit, f.segment) ?? curl * FingerRef.maxBend[f.digit][f.segment]
                var local = simd_quatf(angle: bend, axis: f.bendAxis)
                if f.segment == 0, let spread = hands.spread(f.side, f.digit) {
                    // Spread turns the finger about the palm's normal (+Y rest for the left
                    // hand, -Y for the right, matching how HandSolver measures it).
                    let normal = Vec3(0, f.side == .left ? 1 : -1, 0)
                    local = simd_quatf(angle: max(-0.5, min(0.5, spread)), axis: normal) * local
                }
                world[i] = (parentRot * local).normalized
                continue
            }
            if let r = worldRotation(of: i, in: pose, parentRotation: parentRot, previous: previous.map { worldRotations(of: $0)[i] }) {
                world[i] = simd_quatf(r)
            } else if let prev = previous {
                world[i] = parentRot * prev.localRotations[i]
            } else {
                world[i] = parentRot
            }
            world[i] = world[i].normalized
        }
        // Joint limits (Phase E): no twists or bends a body can't make.
        for i in 2..<bones.count where bones[i].finger == nil {
            let p = bones[i].parent!
            let local = (simd_inverse(world[p]) * world[i]).normalized
            let limited = JointLimits.clamp(local, boneIndex: i)
            if simd_dot(local.vector, limited.vector) < 0.99999 {
                // Re-derive this bone and everything under it from the limited rotation.
                let delta = world[p] * limited * simd_inverse(world[i])
                for k in i..<bones.count where isDescendant(k, of: i) { world[k] = (delta * world[k]).normalized }
            }
        }
        // Keep quaternions in one hemisphere frame to frame (avoids sign flips in curves).
        var local = bones.indices.map { i -> simd_quatf in
            guard let p = bones[i].parent else { return world[i] }
            return (simd_inverse(world[p]) * world[i]).normalized
        }
        if let prev = previous {
            for i in local.indices where simd_dot(local[i].vector, prev.localRotations[i].vector) < 0 {
                local[i] = simd_quatf(vector: -local[i].vector)
            }
        }
        let pelvisLocal = simd_inverse(world[0]).act(hips - rootT)
        var frame = SolvedFrame(localRotations: local, rootTranslation: rootT, pelvisTranslation: pelvisLocal, worldPositions: [])
        frame.worldPositions = forwardKinematics(frame, rest: rest)
        return frame
    }

    static func isDescendant(_ k: Int, of i: Int) -> Bool {
        var c: Int? = k
        while let n = c {
            if n == i { return true }
            c = EffigySkeleton.bones[n].parent
        }
        return false
    }

    public static func worldRotations(of frame: SolvedFrame) -> [simd_quatf] {
        var world = frame.localRotations
        for (i, b) in EffigySkeleton.bones.enumerated() {
            if let p = b.parent { world[i] = (world[p] * frame.localRotations[i]).normalized }
        }
        return world
    }

    public static func forwardKinematics(_ frame: SolvedFrame, rest: RestSkeleton) -> [Vec3] {
        let bones = EffigySkeleton.bones
        var rot = Array(repeating: simd_quatf(ix: 0, iy: 0, iz: 0, r: 1), count: bones.count)
        var pos = Array(repeating: Vec3.zero, count: bones.count)
        for (i, b) in bones.enumerated() {
            guard let p = b.parent else {
                rot[i] = frame.localRotations[i]
                pos[i] = frame.rootTranslation
                continue
            }
            rot[i] = rot[p] * frame.localRotations[i]
            let offset = (i == 1) ? frame.pelvisTranslation : rest.offsets[i]
            pos[i] = pos[p] + rot[p].act(offset)
        }
        return pos
    }

    /// The world rotation of bone `i` that turns its rest frame (direction + secondary axis)
    /// into the frame measured in `pose`. Nil when the joints are missing or degenerate.
    static func worldRotation(of i: Int, in pose: Pose, parentRotation: simd_quatf?, previous: simd_quatf?) -> simd_float3x3? {
        let bone = EffigySkeleton.bones[i]
        guard let head = bone.head else { return nil }

        // Primary direction.
        var dir: Vec3
        if let tail = bone.tail {
            guard pose.isTracked(head) || pose.isTracked(tail) else { return nil }
            dir = pose[tail] - pose[head]
        } else {
            // Leaf without a tail joint (head): continue the parent's direction.
            dir = pose[head] - pose[.neck3]
        }
        guard dir.length > 1e-4 else { return nil }
        dir = dir.normalized

        // Secondary axis.
        var sec: Vec3
        switch bone.secondary {
        case .lateralHips:
            sec = pose[.rightUpLeg] - pose[.leftUpLeg]
        case .lateralShoulders:
            sec = pose[.rightShoulder] - pose[.leftShoulder]
        case .lateralEyes:
            sec = pose[.rightEye] - pose[.leftEye]
            if !(pose.isTracked(.rightEye) && pose.isTracked(.leftEye)) || sec.perpendicular(to: dir).length < 0.01 {
                sec = pose[.rightShoulder] - pose[.leftShoulder]
            }
        case .torsoForward:
            sec = pose.forward
        case .bendUpper(let child, let fallback):
            let lower = pose[child] - pose[bone.tail!]
            sec = lower.normalized.perpendicular(to: dir)
            if sec.length < 0.15 {   // nearly straight limb: the bend plane is undefined
                sec = fallback == .torsoForward ? pose.forward : -pose.forward
            }
        case .bendLower:
            let parentBone = EffigySkeleton.bones[bone.parent!]
            let parentDir = (pose[parentBone.tail!] - pose[parentBone.head!]).normalized
            sec = (-parentDir).perpendicular(to: dir)
            if sec.length < 0.15, let pr = parentRotation {
                sec = pr.act(EffigySkeleton.bones[bone.parent!].restSecondary)
            }
        case .footUp:
            let parentBone = EffigySkeleton.bones[bone.parent!]
            sec = -(pose[parentBone.tail!] - pose[parentBone.head!])
        case .inheritParent:
            guard let pr = parentRotation else { return nil }
            sec = pr.act(EffigySkeleton.bones[bone.parent!].restSecondary)
        }

        guard let cur = frameRotation(primary: dir, secondary: sec),
              let rst = frameRotation(primary: bone.restDirection, secondary: bone.restSecondary) else {
            return nil
        }
        return cur * rst.transpose
    }
}
