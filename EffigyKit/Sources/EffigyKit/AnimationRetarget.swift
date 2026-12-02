import Foundation
import simd

// Imported animations: any human skeleton → Effigy joints → the Effigy skeleton.
//
// Source bones are matched by name (Mixamo, UE5 Mannequin / MetaHuman, Unity humanoid, Rigify,
// 3ds Max Biped, Daz, Character Creator, CMU, ARKit). Their world positions become an Effigy
// `Pose` per frame, the same thing the cameras produce, so imported clips go through the same
// solver, preview, export and Unreal hand-off as captured takes. Joints the source doesn't have
// (eyes, toes, extra spine segments) are carried rigidly by the nearest bone it does have.

/// What a source bone is.
public enum BodyPart: Hashable, Sendable {
    case hips, spine, neck, head
    case clavicle, upperArm, forearm, hand
    case thigh, calf, foot, toe, toeEnd
    /// 0 thumb … 4 pinky.
    case finger(Int)
}

public struct BoneMatch: Equatable, Sendable {
    public var part: BodyPart
    public var side: FingerRef.Side?
    /// Higher wins when several bones match the same part.
    public var priority: Int
}

/// How an import went, shown in the library inspector.
public struct RetargetReport: Codable, Sendable, Equatable {
    public var sourceJoints: Int
    public var matchedBones: Int
    /// Parts Effigy estimated because the source has no bone for them.
    public var estimated: [String]
    public var hasFingers: Bool
    /// Scale applied to reach metres (0.01 when the file is in centimetres).
    public var unitScale: Float

    public init(sourceJoints: Int, matchedBones: Int, estimated: [String], hasFingers: Bool, unitScale: Float) {
        self.sourceJoints = sourceJoints; self.matchedBones = matchedBones; self.estimated = estimated
        self.hasFingers = hasFingers; self.unitScale = unitScale
    }
}

/// An imported clip on Effigy's joints: positions per frame (metres, Y up, facing +Z at rest,
/// starting at the origin with the feet on the floor).
public struct ImportedMotion: Sendable {
    public var fps: Double
    public var poses: [Pose]
    /// Finger bends per frame; nil when the source has no finger bones.
    public var curls: [FingerCurls]?

    public init(fps: Double, poses: [Pose], curls: [FingerCurls]?) {
        self.fps = fps; self.poses = poses; self.curls = curls
    }

    public var duration: Double { Double(max(0, poses.count - 1)) / fps }
}

public enum AnimationRetarget {

    // MARK: Names

    /// "mixamorig:LeftHandIndex1" → ["left", "hand", "index", "1"]; "DEF-upper_arm.L" →
    /// ["def", "upper", "arm", "l"]; "lShldrBend" → ["l", "shldr", "bend"].
    static func tokens(_ name: String) -> [String] {
        var base = Substring(name)
        for sep: Character in [":", "|", "/"] {
            if let k = base.lastIndex(of: sep) { base = base[base.index(after: k)...] }
        }
        let chars = Array(base)
        var out: [String] = []
        var cur = ""
        func flush() { if !cur.isEmpty { out.append(cur.lowercased()); cur = "" } }
        for (i, ch) in chars.enumerated() {
            guard ch.isLetter || ch.isNumber else { flush(); continue }
            if let prev = cur.last {
                let caseBreak = prev.isLowercase && ch.isUppercase
                let digitBreak = prev.isLetter != ch.isLetter
                let acronymEnd = prev.isUppercase && ch.isUppercase && i + 1 < chars.count && chars[i + 1].isLowercase
                if caseBreak || digitBreak || acronymEnd { flush() }
            }
            cur.append(ch)
        }
        flush()
        return out
    }

    static let excludedWords: Set<String> = [
        "twist", "roll", "ik", "pole", "target", "ctrl", "control", "mch", "helper", "corrective", "share",
        "adjust", "dummy", "metacarpal", "carpal", "metatarsal", "metatarsals", "start", "socket", "attach",
        "weapon", "prop", "gun", "jaw", "eye", "eyes", "tongue", "teeth", "brow", "lid", "lip", "cheek",
        "nose", "ear", "mesh", "geo", "camera", "light"
    ]
    static let tipWords: Set<String> = ["end", "tip", "nub", "site", "top"]
    static let noiseWords: Set<String> = [
        "mixamorig", "mixamo", "def", "org", "cc", "base", "bip", "biped", "j", "jnt", "joint", "bn", "b",
        "bone", "sk", "drv", "rig", "deform", "jt", "left", "right", "l", "r"
    ]

    /// What a bone is, from its name alone. Nil for bones Effigy doesn't use (twists, IK,
    /// face, props).
    public static func classify(_ name: String) -> BoneMatch? {
        let all = tokens(name)
        guard !all.isEmpty, !all.contains(where: excludedWords.contains) else { return nil }
        let side: FingerRef.Side?
        if all.contains("left") || all.contains("l") { side = .left }
        else if all.contains("right") || all.contains("r") { side = .right }
        else { side = nil }
        let isTip = all.contains(where: tipWords.contains)

        // Fingers first: "LeftHandIndex1" is a finger, not a hand.
        if let fingerSide = side {
            var digit: Int?
            if all.contains("thumb") { digit = 0 }
            else if all.contains("index") || all.contains("pointer") { digit = 1 }
            else if all.contains("middle") || all.contains("mid") { digit = 2 }
            else if all.contains("ring") { digit = 3 }
            else if all.contains("pinky") || all.contains("little") || all.contains("pinkie") || all.contains("small") { digit = 4 }
            else if let k = all.firstIndex(of: "finger"), k + 1 < all.count,
                    let d = all[k + 1].first?.wholeNumberValue, d <= 4 { digit = d }
            if let digit { return BoneMatch(part: .finger(digit), side: fingerSide, priority: isTip ? 0 : 1) }
        }

        let key = all.filter { !noiseWords.contains($0) && !tipWords.contains($0) && !$0.allSatisfy(\.isNumber) }.joined()
        guard !key.isEmpty else { return nil }

        guard let boneSide = side else {
            guard !isTip else { return nil }
            switch key {
            case "hips", "pelvis": return BoneMatch(part: .hips, side: nil, priority: 3)
            case "hip": return BoneMatch(part: .hips, side: nil, priority: 2)
            case "root", "cog", "center", "centre": return BoneMatch(part: .hips, side: nil, priority: 0)
            case "head": return BoneMatch(part: .head, side: nil, priority: 1)
            default: break
            }
            if key.hasPrefix("neck") { return BoneMatch(part: .neck, side: nil, priority: 1) }
            if ["spine", "chest", "abdomen", "waist", "torso"].contains(where: { key.contains($0) })
                || ["back", "lowerback", "upperback"].contains(key) {
                return BoneMatch(part: .spine, side: nil, priority: 1)
            }
            return nil
        }

        let found: (BodyPart, Int)?
        switch key {
        case "clavicle", "collar", "shoulder", "collarbone": found = (.clavicle, 2)
        case "arm", "upperarm", "uparm", "shldr", "shldrbend", "humerus": found = (.upperArm, 2)
        case "forearm", "lowerarm", "lowarm", "forearmbend", "elbow": found = (.forearm, 2)
        case "hand", "wrist": found = (.hand, 2)
        case "upleg", "upperleg", "thigh", "thighbend", "femur": found = (.thigh, 2)
        case "hip": found = (.thigh, 1)
        case "leg", "lowerleg", "lowleg", "calf", "shin", "knee", "tibia": found = (.calf, 2)
        case "foot", "ankle": found = (.foot, 2)
        case "toe", "toes", "toebase", "ball": found = (isTip ? BodyPart.toeEnd : BodyPart.toe, 2)
        default: found = nil
        }
        guard let found, !isTip || found.0 == .toeEnd else { return nil }
        return BoneMatch(part: found.0, side: boneSide, priority: found.1)
    }

    // MARK: Mapping

    struct Key: Hashable { var part: BodyPart; var side: FingerRef.Side? }

    struct Mapping {
        var single: [Key: Int] = [:]
        var spines: [Int] = []
        var necks: [Int] = []
        /// [side][digit] → joints from knuckle to tip.
        var fingers: [FingerRef.Side: [Int: [Int]]] = [:]
        var matched = 0

        func at(_ part: BodyPart, _ side: FingerRef.Side? = nil) -> Int? { single[Key(part: part, side: side)] }
    }

    static func depths(_ parents: [Int?]) -> [Int] {
        parents.indices.map { i in
            var d = 0
            var p = parents[i]
            while let q = p, d < parents.count { d += 1; p = parents[q] }
            return d
        }
    }

    static func isAncestor(_ a: Int, of b: Int, _ parents: [Int?]) -> Bool {
        var p = parents[b]
        var steps = 0
        while let q = p, steps < parents.count {
            if q == a { return true }
            p = parents[q]
            steps += 1
        }
        return false
    }

    static func map(_ src: SourceAnimation) -> Mapping {
        let depth = depths(src.parents)
        var m = Mapping()
        var best: [Key: (index: Int, priority: Int)] = [:]
        var fingerCandidates: [FingerRef.Side: [Int: [Int]]] = [:]
        for (i, name) in src.joints.enumerated() {
            guard let match = classify(name) else { continue }
            switch match.part {
            case .spine: m.spines.append(i)
            case .neck: m.necks.append(i)
            case .finger(let d):
                if let side = match.side { fingerCandidates[side, default: [:]][d, default: []].append(i) }
            default:
                let key = Key(part: match.part, side: match.side)
                if let cur = best[key] {
                    let better = match.priority > cur.priority
                        || (match.priority == cur.priority && (depth[i] < depth[cur.index]
                            || (depth[i] == depth[cur.index] && name.count < src.joints[cur.index].count)))
                    if better { best[key] = (i, match.priority) }
                } else {
                    best[key] = (i, match.priority)
                }
            }
        }
        m.single = best.mapValues { $0.index }
        m.spines.sort { depth[$0] < depth[$1] }
        m.necks.sort { depth[$0] < depth[$1] }

        // Rigs that name the head "spine.006" (Rigify): the top of the spine is the head.
        if m.at(.head) == nil, m.spines.count >= 3 {
            m.single[Key(part: .head, side: nil)] = m.spines.removeLast()
            if m.necks.isEmpty { m.necks = [m.spines.removeLast()] }
        }
        // Keep only the spine and neck bones that lead to the head (rigs can have others).
        if let head = m.at(.head) {
            let onPath = m.spines.filter { isAncestor($0, of: head, src.parents) }
            if !onPath.isEmpty { m.spines = onPath }
            let necks = m.necks.filter { isAncestor($0, of: head, src.parents) }
            if !necks.isEmpty { m.necks = necks }
        }
        if let hips = m.at(.hips) { m.spines.removeAll { $0 == hips || isAncestor($0, of: hips, src.parents) } }

        // Fingers: the shallowest bone of each finger, then one descendant per level.
        for (side, digits) in fingerCandidates {
            for (d, list) in digits {
                guard let first = list.min(by: { depth[$0] < depth[$1] }) else { continue }
                var chain = [first]
                for j in list.sorted(by: { depth[$0] < depth[$1] }) where j != first {
                    guard isAncestor(first, of: j, src.parents), depth[j] > depth[chain.last!] else { continue }
                    chain.append(j)
                    if chain.count == 4 { break }
                }
                if chain.count >= 2 { m.fingers[side, default: [:]][d] = chain }
            }
        }
        var fingerBones = 0
        for digits in m.fingers.values { for chain in digits.values { fingerBones += chain.count } }
        m.matched = m.single.count + m.spines.count + m.necks.count + fingerBones
        return m
    }

    // MARK: Retarget

    static func rotation(_ m: simd_float4x4) -> simd_quatf {
        let c0 = Vec3(m.columns.0.x, m.columns.0.y, m.columns.0.z).normalized
        let c1 = Vec3(m.columns.1.x, m.columns.1.y, m.columns.1.z).normalized
        var c2 = Vec3(m.columns.2.x, m.columns.2.y, m.columns.2.z).normalized
        if simd_dot(simd_cross(c0, c1), c2) < 0 { c2 = -c2 }
        return simd_quatf(simd_float3x3(c0, c1, c2)).normalized
    }

    static func angle(_ a: Vec3, _ b: Vec3) -> Float {
        guard a.length > 1e-6, b.length > 1e-6 else { return 0 }
        return acos(max(-1, min(1, simd_dot(a.normalized, b.normalized))))
    }

    /// Points at fractions of the way along a polyline.
    static func along(_ pts: [Vec3], _ fractions: [Float]) -> [Vec3] {
        guard pts.count >= 2 else { return fractions.map { _ in pts.first ?? .zero } }
        var lens: [Float] = [0]
        for k in 1..<pts.count { lens.append(lens[k - 1] + simd_distance(pts[k], pts[k - 1])) }
        let total = lens[lens.count - 1]
        guard total > 1e-6 else { return fractions.map { _ in pts[0] } }
        return fractions.map { fr in
            let target = fr * total
            var k = 0
            while k < pts.count - 2 && lens[k + 1] < target { k += 1 }
            let seg = lens[k + 1] - lens[k]
            let w = seg > 1e-6 ? (target - lens[k]) / seg : 0
            return simd_mix(pts[k], pts[k + 1], Vec3(repeating: max(0, min(1, w))))
        }
    }

    static let partNames: [(BodyPart, FingerRef.Side?, String)] = [
        (.hips, nil, "hips"), (.head, nil, "head"),
        (.upperArm, .left, "left upper arm"), (.forearm, .left, "left forearm"), (.hand, .left, "left hand"),
        (.upperArm, .right, "right upper arm"), (.forearm, .right, "right forearm"), (.hand, .right, "right hand"),
        (.thigh, .left, "left thigh"), (.calf, .left, "left calf"), (.foot, .left, "left foot"),
        (.thigh, .right, "right thigh"), (.calf, .right, "right calf"), (.foot, .right, "right foot")
    ]

    public static func toEffigy(_ src: SourceAnimation) throws -> (motion: ImportedMotion, report: RetargetReport) {
        guard src.frames.count >= 1, src.joints.count == src.rest.count else { throw AnimationImportError.noAnimation }
        let m = map(src)
        let missing = partNames.filter { m.at($0.0, $0.1) == nil }.map(\.2)
        guard missing.isEmpty else { throw AnimationImportError.notAHumanSkeleton(missing: missing) }
        let hips = m.at(.hips)!, head = m.at(.head)!
        func need(_ p: BodyPart, _ s: FingerRef.Side) -> Int { m.at(p, s)! }
        let uaL = need(.upperArm, .left), uaR = need(.upperArm, .right)
        let faL = need(.forearm, .left), faR = need(.forearm, .right)
        let hdL = need(.hand, .left), hdR = need(.hand, .right)
        let thL = need(.thigh, .left), thR = need(.thigh, .right)
        let caL = need(.calf, .left), caR = need(.calf, .right)
        let ftL = need(.foot, .left), ftR = need(.foot, .right)
        let clL = m.at(.clavicle, .left), clR = m.at(.clavicle, .right)
        let toL = m.at(.toe, .left), toR = m.at(.toe, .right)
        let teL = m.at(.toeEnd, .left), teR = m.at(.toeEnd, .right)

        // Into Effigy's space: Y up, facing +Z, metres.
        let rawRest = src.rest.map(\.translation)
        let up0 = rawRest[head] - rawRest[hips]
        guard up0.length > 1e-6 else { throw AnimationImportError.notAHumanSkeleton(missing: ["head"]) }
        let q1 = simd_quatf(from: up0.normalized, to: Vec3(0, 1, 0))
        var lateral = q1.act((rawRest[uaL] - rawRest[uaR]) + (rawRest[thL] - rawRest[thR]))
        lateral.y = 0
        var q = q1
        if lateral.length > 1e-6 {
            let fwd = simd_cross(lateral.normalized, Vec3(0, 1, 0))
            q = (simd_quatf(angle: -atan2(fwd.x, fwd.z), axis: Vec3(0, 1, 0)) * q1).normalized
        }
        let height = simd_length(rawRest[head] - (rawRest[ftL] + rawRest[ftR]) / 2)
        var scale: Float = 1
        if height > 300 { scale = 0.001 } else if height > 20 { scale = 0.01 } else if height < 0.4, height > 1e-4 { scale = 1.5 / height }
        var M = simd_float4x4(q)
        M.columns.0 *= scale
        M.columns.1 *= scale
        M.columns.2 *= scale

        let restW = src.rest.map { M * $0 }
        let restP = restW.map(\.translation)
        let restInv = restW.map { rotation($0).inverse }

        // Rest-space points for joints the source doesn't have, attached to a bone it does.
        let eyeL = restP[head] + Vec3(0.032, 0.07, 0.085), eyeR = restP[head] + Vec3(-0.032, 0.07, 0.085)
        let midL = restP[hdL] + (restP[hdL] - restP[faL]).normalized * 0.09
        let midR = restP[hdR] + (restP[hdR] - restP[faR]).normalized * 0.09
        func toeRest(_ foot: Int) -> Vec3 { restP[foot] + Vec3(0, -0.06, 0.13) }

        var estimated: [String] = ["eyes"]
        if clL == nil || clR == nil { estimated.append("clavicles") }
        if m.necks.isEmpty { estimated.append("neck") }
        if m.spines.isEmpty { estimated.append("spine") }
        if toL == nil || toR == nil { estimated.append("toes") }

        // Fingers: rest points (knuckle → tip, padded to four) per side and digit.
        struct Finger { var side: FingerRef.Side; var digit: Int; var chain: [Int]; var restPts: [Vec3]; var restBends: [Float] }
        var fingers: [Finger] = []
        for (side, digits) in m.fingers {
            let hand = side == .left ? hdL : hdR
            for (d, chain) in digits {
                var pts = chain.map { restP[$0] }
                let dir = pts[pts.count - 1] - pts[pts.count - 2]
                let last = pts[pts.count - 1]
                var step: Float = 0.85
                while pts.count < 4 { pts.append(last + dir * step); step += 0.85 }
                let h = restP[hand]
                let bends = [angle(pts[0] - h, pts[1] - pts[0]), angle(pts[1] - pts[0], pts[2] - pts[1]),
                             angle(pts[2] - pts[1], pts[3] - pts[2])]
                fingers.append(Finger(side: side, digit: d, chain: chain, restPts: pts, restBends: bends))
            }
        }

        var poses: [Pose] = []
        var curls: [FingerCurls] = []
        poses.reserveCapacity(src.frames.count)
        for frame in src.frames {
            func P(_ i: Int) -> Vec3 { M.transformPoint(frame[i].translation) }
            func synth(_ i: Int, _ restPoint: Vec3) -> Vec3 {
                let delta = (rotation(M * frame[i]) * restInv[i]).normalized
                return P(i) + delta.act(restPoint - restP[i])
            }
            var p = Pose.empty
            let hipsP = P(hips), headP = P(head)
            let shoulderMid = (P(clL ?? uaL) + P(clR ?? uaR)) / 2
            let neck1 = m.necks.first.map(P) ?? m.spines.last.map(P) ?? shoulderMid
            let spine: [Vec3]
            if m.spines.count == 5 && !m.necks.isEmpty {
                spine = m.spines.map(P)   // UE5 Mannequin / MetaHuman: spine_01…05 are Effigy's joints
            } else {
                spine = along([hipsP] + m.spines.map(P) + [neck1], [0.12, 0.28, 0.44, 0.60, 0.84])
            }
            p[.hips] = hipsP
            p[.spine2] = spine[0]; p[.spine3] = spine[1]; p[.spine4] = spine[2]; p[.spine5] = spine[3]; p[.spine7] = spine[4]
            p[.neck1] = neck1
            if m.necks.count >= 2 {
                p[.neck3] = P(m.necks[1])
                p[.neck4] = simd_mix(p[.neck3], headP, Vec3(repeating: 0.5))
            } else {
                p[.neck3] = simd_mix(neck1, headP, Vec3(repeating: 0.4))
                p[.neck4] = simd_mix(neck1, headP, Vec3(repeating: 0.75))
            }
            p[.head] = headP
            p[.leftEye] = synth(head, eyeL)
            p[.rightEye] = synth(head, eyeR)

            p[.leftShoulder] = clL.map(P) ?? simd_mix(spine[4], P(uaL), Vec3(repeating: 0.25))
            p[.rightShoulder] = clR.map(P) ?? simd_mix(spine[4], P(uaR), Vec3(repeating: 0.25))
            p[.leftArm] = P(uaL); p[.leftForearm] = P(faL); p[.leftHand] = P(hdL); p[.leftHandMid] = synth(hdL, midL)
            p[.rightArm] = P(uaR); p[.rightForearm] = P(faR); p[.rightHand] = P(hdR); p[.rightHandMid] = synth(hdR, midR)

            p[.leftUpLeg] = P(thL); p[.leftLeg] = P(caL); p[.leftFoot] = P(ftL)
            p[.rightUpLeg] = P(thR); p[.rightLeg] = P(caR); p[.rightFoot] = P(ftR)
            p[.leftToes] = toL.map(P) ?? synth(ftL, toeRest(ftL))
            p[.rightToes] = toR.map(P) ?? synth(ftR, toeRest(ftR))
            p[.leftToesEnd] = teL.map(P) ?? (toL.map { synth($0, restP[$0] + Vec3(0, 0, 0.06)) } ?? synth(ftL, toeRest(ftL) + Vec3(0, 0, 0.06)))
            p[.rightToesEnd] = teR.map(P) ?? (toR.map { synth($0, restP[$0] + Vec3(0, 0, 0.06)) } ?? synth(ftR, toeRest(ftR) + Vec3(0, 0, 0.06)))
            p.tracked = Array(repeating: true, count: TrackedJoint.count)
            poses.append(p)

            if !fingers.isEmpty {
                var c = FingerCurls.relaxed
                var bends: [FingerRef.Side: [Float]] = [:]
                for f in fingers {
                    let h = P(f.side == .left ? hdL : hdR)
                    var pts = f.chain.map(P)
                    var k = pts.count
                    while pts.count < 4 { pts.append(synth(f.chain[f.chain.count - 1], f.restPts[k])); k += 1 }
                    let now = [angle(pts[0] - h, pts[1] - pts[0]), angle(pts[1] - pts[0], pts[2] - pts[1]),
                               angle(pts[2] - pts[1], pts[3] - pts[2])]
                    var arr = bends[f.side] ?? [Float](repeating: .nan, count: 15)
                    for s in 0..<3 {
                        // The knuckle (and the whole thumb) is measured from the rest pose; finger
                        // joints are straight when their segments line up.
                        let b = (f.digit == 0 || s == 0) ? now[s] - f.restBends[s] : now[s]
                        arr[f.digit * 3 + s] = max(0, min(FingerRef.maxBend[f.digit][s] * 1.15, b))
                    }
                    bends[f.side] = arr
                }
                if let l = bends[.left] { c.leftBends = l; c.left = TakeProcessor.curls(from: l) }
                if let r = bends[.right] { c.rightBends = r; c.right = TakeProcessor.curls(from: r) }
                curls.append(c)
            }
        }

        // Feet on the floor and the first frame over the origin.
        poses = Cleanup.floorSnap(poses)
        if let o = poses.first?[.hips] {
            let shift = Vec3(-o.x, 0, -o.z)
            poses = poses.map { p in
                var q = p
                q.positions = p.positions.map { $0 + shift }
                return q
            }
        }
        if poses.count == 1 {
            poses.append(poses[0])
            if let c = curls.first { curls.append(c) }
        }
        let motion = ImportedMotion(fps: src.fps, poses: poses, curls: fingers.isEmpty ? nil : curls)
        let report = RetargetReport(sourceJoints: src.joints.count, matchedBones: m.matched, estimated: estimated,
                                    hasFingers: !fingers.isEmpty, unitScale: scale)
        return (motion, report)
    }
}

// MARK: - Edits

/// Changes applied to an imported clip before it's previewed, sent or exported. The source is
/// never changed.
public struct ClipEdits: Codable, Sendable, Equatable {
    /// Playback speed: 2 = twice as fast (half as long).
    public var speed: Double = 1
    /// Seconds into the source.
    public var trimStart: Double = 0
    /// Seconds into the source; nil = the end.
    public var trimEnd: Double?
    public var reverse = false
    /// Swap left and right.
    public var mirror = false
    /// Remove travel across the floor (keeps turning and up/down).
    public var inPlace = false
    /// Move the root bone with the body (off = the pelvis carries all motion).
    public var rootMotion = true

    public static let speedRange: ClosedRange<Double> = 0.1...4

    public init() {}

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = ClipEdits()
        speed = (try? c.decodeIfPresent(Double.self, forKey: .speed)) ?? d.speed
        trimStart = (try? c.decodeIfPresent(Double.self, forKey: .trimStart)) ?? d.trimStart
        trimEnd = (try? c.decodeIfPresent(Double.self, forKey: .trimEnd)) ?? nil
        reverse = (try? c.decodeIfPresent(Bool.self, forKey: .reverse)) ?? d.reverse
        mirror = (try? c.decodeIfPresent(Bool.self, forKey: .mirror)) ?? d.mirror
        inPlace = (try? c.decodeIfPresent(Bool.self, forKey: .inPlace)) ?? d.inPlace
        rootMotion = (try? c.decodeIfPresent(Bool.self, forKey: .rootMotion)) ?? d.rootMotion
    }

    public var isDefault: Bool { self == ClipEdits() }

    public var clampedSpeed: Double { min(Self.speedRange.upperBound, max(Self.speedRange.lowerBound, speed)) }

    /// The part of the source that's used (seconds).
    public func range(sourceDuration: Double) -> ClosedRange<Double> {
        let a = min(max(0, trimStart), sourceDuration)
        let b = min(max(a, trimEnd ?? sourceDuration), sourceDuration)
        return a...b
    }

    public func outputDuration(sourceDuration: Double) -> Double {
        let r = range(sourceDuration: sourceDuration)
        return (r.upperBound - r.lowerBound) / clampedSpeed
    }

    /// Where in the source an output time comes from.
    public func sourceTime(output t: Double, sourceDuration: Double) -> Double {
        let r = range(sourceDuration: sourceDuration)
        let s = reverse ? r.upperBound - t * clampedSpeed : r.lowerBound + t * clampedSpeed
        return min(r.upperBound, max(r.lowerBound, s))
    }
}

public extension ImportedMotion {
    /// The clip with its edits applied, at the source frame rate.
    func edited(_ e: ClipEdits) -> (poses: [Pose], curls: [FingerCurls]?) {
        guard poses.count >= 2 else { return (poses, curls) }
        let n = max(2, Int((e.outputDuration(sourceDuration: duration) * fps + 1e-6).rounded(.down)) + 1)
        var out: [Pose] = []
        var outCurls: [FingerCurls] = []
        out.reserveCapacity(n)
        for k in 0..<n {
            let t = e.sourceTime(output: Double(k) / fps, sourceDuration: duration)
            let x = max(0, min(Double(poses.count - 1), t * fps))
            let a = Int(x.rounded(.down)), b = min(poses.count - 1, a + 1)
            let w = Float(x - Double(a))
            out.append(Self.mix(poses[a], poses[b], w))
            if let curls, !curls.isEmpty {
                outCurls.append(Self.mix(curls[min(a, curls.count - 1)], curls[min(b, curls.count - 1)], w))
            }
        }
        if e.mirror {
            out = out.map(Self.mirrored)
            outCurls = outCurls.map(Self.mirrored)
        }
        if e.inPlace, let o = out.first?[.hips] {
            out = out.map { p in
                let d = Vec3(p[.hips].x - o.x, 0, p[.hips].z - o.z)
                var q = p
                q.positions = p.positions.map { $0 - d }
                return q
            }
        }
        return (out, curls == nil ? nil : outCurls)
    }

    /// Solves the edited clip onto the Effigy skeleton: the same result type as a captured take,
    /// ready to preview, export or send to Unreal.
    func process(_ e: ClipEdits) -> ProcessedTake? {
        let (ps, cs) = edited(e)
        guard ps.count >= 2 else { return nil }
        let rest = SkeletonSolver.measureRest(from: ps)
        var solved: [SolvedFrame] = []
        solved.reserveCapacity(ps.count)
        var prev: SolvedFrame?
        for (i, p) in ps.enumerated() {
            let c: FingerCurls? = cs.flatMap { i < $0.count ? $0[i] : nil }
            let f = SkeletonSolver.solve(pose: p, rest: rest, rootMotion: e.rootMotion, previous: prev, curls: c)
            solved.append(f)
            prev = f
        }
        let contacts = Cleanup.detectContacts(ps, fps: fps)
        let quality = QualityReport(boneStretchCM: 0, footSlideCMPerSecond: Cleanup.footSlide(solved, contacts: contacts, fps: fps),
                                    swapsDropped: 0)
        var take = ProcessedTake(fps: fps, poses: ps, frames: solved, rest: rest, contacts: contacts, quality: quality,
                                 coverage: [:], startMacTime: 0)
        take.curls = cs ?? []
        return take
    }

    static func mix(_ a: Pose, _ b: Pose, _ w: Float) -> Pose {
        guard w > 0 else { return a }
        var p = a
        for j in 0..<TrackedJoint.count {
            p.positions[j] = simd_mix(a.positions[j], b.positions[j], Vec3(repeating: w))
            p.tracked[j] = a.tracked[j] && b.tracked[j]
        }
        return p
    }

    static func mix(_ a: FingerCurls, _ b: FingerCurls, _ w: Float) -> FingerCurls {
        guard w > 0 else { return a }
        func lerp(_ x: [Float], _ y: [Float]) -> [Float] { zip(x, y).map { $0 + ($1 - $0) * w } }
        func lerpOptional(_ x: [Float]?, _ y: [Float]?) -> [Float]? {
            guard let x else { return nil }
            guard let y, y.count == x.count else { return x }
            return lerp(x, y)
        }
        var c = FingerCurls(left: lerp(a.left, b.left), right: lerp(a.right, b.right))
        c.leftBends = lerpOptional(a.leftBends, b.leftBends)
        c.rightBends = lerpOptional(a.rightBends, b.rightBends)
        c.leftSpreads = lerpOptional(a.leftSpreads, b.leftSpreads)
        c.rightSpreads = lerpOptional(a.rightSpreads, b.rightSpreads)
        return c
    }

    /// Left and right swapped, reflected across the body's middle (x = 0).
    static func mirrored(_ p: Pose) -> Pose {
        var q = p
        for j in TrackedJoint.allCases {
            let m = p[j.mirrored]
            q[j] = Vec3(-m.x, m.y, m.z)
            q.tracked[j.index] = p.tracked[j.mirrored.index]
        }
        return q
    }

    static func mirrored(_ c: FingerCurls) -> FingerCurls {
        var m = FingerCurls(left: c.right, right: c.left)
        m.leftBends = c.rightBends
        m.rightBends = c.leftBends
        m.leftSpreads = c.rightSpreads
        m.rightSpreads = c.leftSpreads
        return m
    }
}

// MARK: - File (motion.efm)

public extension ImportedMotion {
    static let magic = Data("EFM1".utf8)

    /// "EFM1", fps, frame count, joint count, then per frame each joint's position and whether
    /// it was tracked; then, when the clip has fingers, per frame the curls and bends.
    func encoded() -> Data {
        var w = BinaryWriter()
        w.bytes(Self.magic)
        w.f64(fps)
        w.u32(UInt32(poses.count))
        w.u16(UInt16(TrackedJoint.count))
        w.u8(curls == nil ? 0 : 1)
        for p in poses {
            for j in 0..<TrackedJoint.count {
                let v = p.positions[j]
                w.f32(v.x); w.f32(v.y); w.f32(v.z)
                w.u8(p.tracked[j] ? 1 : 0)
            }
        }
        if let curls {
            for k in poses.indices {
                let c = k < curls.count ? curls[k] : FingerCurls.relaxed
                for v in c.left.prefix(5) { w.f32(v) }
                for v in c.right.prefix(5) { w.f32(v) }
                let flags: UInt8 = (c.leftBends != nil ? 1 : 0) | (c.rightBends != nil ? 2 : 0)
                w.u8(flags)
                for b in [c.leftBends, c.rightBends] {
                    guard let b else { continue }
                    for s in 0..<15 { w.f32(s < b.count ? b[s] : .nan) }
                }
            }
        }
        return w.data
    }

    init(decoding data: Data) throws {
        var r = BinaryReader(data)
        guard try r.bytes(4) == Self.magic else { throw AnimationImportError.unreadable("the motion file is damaged") }
        let fps = try r.f64()
        let count = Int(try r.u32())
        guard Int(try r.u16()) == TrackedJoint.count else { throw AnimationImportError.unreadable("the motion file is from another version") }
        let hasCurls = try r.u8() == 1
        var poses: [Pose] = []
        poses.reserveCapacity(count)
        for _ in 0..<count {
            var p = Pose.empty
            for j in 0..<TrackedJoint.count {
                p.positions[j] = Vec3(try r.f32(), try r.f32(), try r.f32())
                p.tracked[j] = try r.u8() == 1
            }
            poses.append(p)
        }
        var curls: [FingerCurls]?
        if hasCurls {
            var list: [FingerCurls] = []
            for _ in 0..<count {
                let left = try (0..<5).map { _ in try r.f32() }
                let right = try (0..<5).map { _ in try r.f32() }
                var c = FingerCurls(left: left, right: right)
                let flags = try r.u8()
                if flags & 1 != 0 { c.leftBends = try (0..<15).map { _ in try r.f32() } }
                if flags & 2 != 0 { c.rightBends = try (0..<15).map { _ in try r.f32() } }
                list.append(c)
            }
            curls = list
        }
        self.init(fps: fps > 0 ? fps : 30, poses: poses, curls: curls)
    }
}
