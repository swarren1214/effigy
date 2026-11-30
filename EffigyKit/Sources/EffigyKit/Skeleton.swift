import Foundation
import simd

/// The ARKit body joints Effigy streams and fuses. Raw values are ARKit's joint names in
/// `ARSkeletonDefinition.defaultBody3D`. The camera app looks each one up by name once, so
/// the order here (not ARKit's) is the order on the wire and in `.joints` files.
public enum TrackedJoint: String, CaseIterable, Codable, Sendable {
    case hips = "hips_joint"
    case spine2 = "spine_2_joint"
    case spine3 = "spine_3_joint"
    case spine4 = "spine_4_joint"
    case spine5 = "spine_5_joint"
    case spine7 = "spine_7_joint"
    case neck1 = "neck_1_joint"
    case neck3 = "neck_3_joint"
    case neck4 = "neck_4_joint"
    case head = "head_joint"
    case leftEye = "left_eye_joint"
    case rightEye = "right_eye_joint"

    case leftShoulder = "left_shoulder_1_joint"
    case leftArm = "left_arm_joint"
    case leftForearm = "left_forearm_joint"
    case leftHand = "left_hand_joint"
    case leftHandMid = "left_handMidStart_joint"
    case rightShoulder = "right_shoulder_1_joint"
    case rightArm = "right_arm_joint"
    case rightForearm = "right_forearm_joint"
    case rightHand = "right_hand_joint"
    case rightHandMid = "right_handMidStart_joint"

    case leftUpLeg = "left_upLeg_joint"
    case leftLeg = "left_leg_joint"
    case leftFoot = "left_foot_joint"
    case leftToes = "left_toes_joint"
    case leftToesEnd = "left_toesEnd_joint"
    case rightUpLeg = "right_upLeg_joint"
    case rightLeg = "right_leg_joint"
    case rightFoot = "right_foot_joint"
    case rightToes = "right_toes_joint"
    case rightToesEnd = "right_toesEnd_joint"

    public static let count = allCases.count
    public var index: Int { TrackedJoint.allCases.firstIndex(of: self)! }

    public enum Side: Sendable { case left, right, center }
    public var side: Side {
        if rawValue.hasPrefix("left_") { return .left }
        if rawValue.hasPrefix("right_") { return .right }
        return .center
    }

    /// The same joint on the other side of the body (itself for centre joints).
    public var mirrored: TrackedJoint {
        switch side {
        case .center: return self
        case .left: return TrackedJoint(rawValue: "right_" + rawValue.dropFirst(5))!
        case .right: return TrackedJoint(rawValue: "left_" + rawValue.dropFirst(6))!
        }
    }

    /// Bones drawn for overlays and previews (pairs of joints).
    public static let drawnBones: [(TrackedJoint, TrackedJoint)] = [
        (.hips, .spine3), (.spine3, .spine7), (.spine7, .neck1), (.neck1, .head),
        (.spine7, .leftShoulder), (.leftShoulder, .leftArm), (.leftArm, .leftForearm), (.leftForearm, .leftHand),
        (.spine7, .rightShoulder), (.rightShoulder, .rightArm), (.rightArm, .rightForearm), (.rightForearm, .rightHand),
        (.hips, .leftUpLeg), (.leftUpLeg, .leftLeg), (.leftLeg, .leftFoot), (.leftFoot, .leftToes),
        (.hips, .rightUpLeg), (.rightUpLeg, .rightLeg), (.rightLeg, .rightFoot), (.rightFoot, .rightToes)
    ]
}

/// One body pose: a position per tracked joint (metres) and whether the source trusted it.
public struct Pose: Sendable, Equatable {
    public var positions: [Vec3]
    public var tracked: [Bool]

    public init(positions: [Vec3], tracked: [Bool]) {
        precondition(positions.count == TrackedJoint.count && tracked.count == TrackedJoint.count)
        self.positions = positions
        self.tracked = tracked
    }

    public static var empty: Pose {
        Pose(positions: Array(repeating: .zero, count: TrackedJoint.count),
             tracked: Array(repeating: false, count: TrackedJoint.count))
    }

    public subscript(_ j: TrackedJoint) -> Vec3 {
        get { positions[j.index] }
        set { positions[j.index] = newValue }
    }

    public func isTracked(_ j: TrackedJoint) -> Bool { tracked[j.index] }

    public func transformed(by m: simd_float4x4) -> Pose {
        Pose(positions: positions.map { m.transformPoint($0) }, tracked: tracked)
    }

    /// Unit vector from the performer's right side to their left (hips and shoulders averaged).
    public var leftward: Vec3 {
        ((self[.leftUpLeg] - self[.rightUpLeg]) + (self[.leftShoulder] - self[.rightShoulder])).normalized
    }

    public var upward: Vec3 { (self[.spine7] - self[.hips]).normalized }

    /// Unit vector the performer's chest faces.
    public var forward: Vec3 { simd_cross(leftward, upward).normalized }
}

/// The Effigy output skeleton. Bone names match the UE5 Mannequin so Unreal's IK Retargeter
/// recognises it and maps it onto Manny, Quinn and MetaHumans automatically.
/// The rest pose is a T-pose facing +Z with every bone's rest world rotation = identity.
public struct BoneDef: Sendable {
    public enum Secondary: Sendable {
        case lateralHips          // right hip → left hip
        case lateralShoulders     // right shoulder → left shoulder
        case lateralEyes          // right eye → left eye, falls back to shoulders
        case torsoForward
        case bendUpper(child: TrackedJoint, fallback: Fallback)   // the next segment, perpendicular
        case bendLower            // minus the parent's direction, perpendicular
        case footUp               // minus the calf direction
        case inheritParent
    }
    public enum Fallback: Sendable { case torsoForward, torsoBackward }

    public let name: String
    public let parent: Int?
    public let head: TrackedJoint?
    public let tail: TrackedJoint?
    public let restDirection: Vec3
    public let secondary: Secondary
    public let restSecondary: Vec3
    /// Length used when the bone has no tail joint (leaves): metres.
    public let defaultLength: Float
    /// Set on finger bones. ARKit doesn't track fingers, so these are posed from curl values
    /// (Vision's hand pose in the final pass) rather than from joints.
    public var finger: FingerRef? = nil
}

/// Which finger segment a bone is.
public struct FingerRef: Sendable, Equatable {
    public enum Side: String, Sendable, Codable { case left = "l", right = "r" }
    public let side: Side
    /// 0 thumb, 1 index, 2 middle, 3 ring, 4 pinky.
    public let digit: Int
    /// 0 = _01 (proximal) … 2 = _03 (distal).
    public let segment: Int

    public static let digitNames = ["thumb", "index", "middle", "ring", "pinky"]
    /// Segment lengths (metres) for an average adult hand; scaled per performer.
    static let segmentLengths: [[Float]] = [
        [0.040, 0.032, 0.027], [0.045, 0.025, 0.021], [0.050, 0.030, 0.023],
        [0.046, 0.028, 0.022], [0.036, 0.021, 0.019]
    ]
    /// Where each finger's _01 starts, in the hand's rest frame for the left hand:
    /// (along the hand, up, forward). Mirrored in x for the right hand.
    static let knuckles: [Vec3] = [
        Vec3(0.030, -0.012, 0.028), Vec3(0.095, 0, 0.024), Vec3(0.097, 0, 0.004),
        Vec3(0.092, 0, -0.014), Vec3(0.084, -0.004, -0.031)
    ]
    /// Bend at full curl per segment (radians).
    static let maxBend: [[Float]] = [
        [35, 50, 70], [80, 100, 70], [85, 100, 70], [85, 100, 70], [85, 100, 70]
    ].map { $0.map { $0 * .pi / 180 } }

    /// Rest direction: along the hand, the thumb angled forward.
    public var restDirection: Vec3 {
        let x: Float = side == .left ? 1 : -1
        return digit == 0 ? Vec3(0.7 * x, -0.1, 0.7).normalized : Vec3(x, 0, 0)
    }
    /// The axis a finger bends about, in its rest frame: bending carries it toward the palm,
    /// which faces down in the T-pose.
    public var bendAxis: Vec3 { simd_cross(restDirection, Vec3(0, -1, 0)).normalized }
}

public enum EffigySkeleton {
    public static let bones: [BoneDef] = {
        let up = Vec3(0, 1, 0), down = Vec3(0, -1, 0)
        let left = Vec3(1, 0, 0), right = Vec3(-1, 0, 0), fwd = Vec3(0, 0, 1), back = Vec3(0, 0, -1)
        func b(_ n: String, _ p: Int?, _ h: TrackedJoint?, _ t: TrackedJoint?, _ d: Vec3,
               _ s: BoneDef.Secondary, _ rs: Vec3, _ len: Float = 0.1) -> BoneDef {
            BoneDef(name: n, parent: p, head: h, tail: t, restDirection: d, secondary: s, restSecondary: rs, defaultLength: len)
        }
        return [
            b("root", nil, nil, nil, up, .torsoForward, fwd),                                   // 0
            b("pelvis", 0, .hips, .spine2, up, .lateralHips, right),                            // 1
            b("spine_01", 1, .spine2, .spine3, up, .lateralHips, right),                        // 2
            b("spine_02", 2, .spine3, .spine4, up, .lateralHips, right),                        // 3
            b("spine_03", 3, .spine4, .spine5, up, .lateralShoulders, right),                   // 4
            b("spine_04", 4, .spine5, .spine7, up, .lateralShoulders, right),                   // 5
            b("spine_05", 5, .spine7, .neck1, up, .lateralShoulders, right),                    // 6
            b("neck_01", 6, .neck1, .neck3, up, .lateralShoulders, right),                      // 7
            b("neck_02", 7, .neck3, .head, up, .lateralShoulders, right),                       // 8
            b("head", 8, .head, nil, up, .lateralEyes, right, 0.2),                             // 9

            b("clavicle_l", 6, .leftShoulder, .leftArm, left, .torsoForward, fwd),              // 10
            b("upperarm_l", 10, .leftArm, .leftForearm, left, .bendUpper(child: .leftHand, fallback: .torsoForward), fwd), // 11
            b("lowerarm_l", 11, .leftForearm, .leftHand, left, .bendLower, fwd),                // 12
            b("hand_l", 12, .leftHand, .leftHandMid, left, .inheritParent, fwd),                // 13
            b("clavicle_r", 6, .rightShoulder, .rightArm, right, .torsoForward, fwd),           // 14
            b("upperarm_r", 14, .rightArm, .rightForearm, right, .bendUpper(child: .rightHand, fallback: .torsoForward), fwd), // 15
            b("lowerarm_r", 15, .rightForearm, .rightHand, right, .bendLower, fwd),             // 16
            b("hand_r", 16, .rightHand, .rightHandMid, right, .inheritParent, fwd),             // 17

            b("thigh_l", 1, .leftUpLeg, .leftLeg, down, .bendUpper(child: .leftFoot, fallback: .torsoBackward), back), // 18
            b("calf_l", 18, .leftLeg, .leftFoot, down, .bendLower, back),                       // 19
            b("foot_l", 19, .leftFoot, .leftToes, fwd, .footUp, up),                            // 20
            b("ball_l", 20, .leftToes, .leftToesEnd, fwd, .inheritParent, up, 0.06),            // 21
            b("thigh_r", 1, .rightUpLeg, .rightLeg, down, .bendUpper(child: .rightFoot, fallback: .torsoBackward), back), // 22
            b("calf_r", 22, .rightLeg, .rightFoot, down, .bendLower, back),                     // 23
            b("foot_r", 23, .rightFoot, .rightToes, fwd, .footUp, up),                          // 24
            b("ball_r", 24, .rightToes, .rightToesEnd, fwd, .inheritParent, up, 0.06)           // 25
        ] + fingerBones(handL: 13, handR: 17, firstIndex: 26)
    }()

    /// thumb/index/middle/ring/pinky _01…_03, left then right (UE5 Mannequin names). 26…55.
    static func fingerBones(handL: Int, handR: Int, firstIndex: Int) -> [BoneDef] {
        var out: [BoneDef] = []
        for (side, hand) in [(FingerRef.Side.left, handL), (.right, handR)] {
            for digit in 0..<5 {
                for seg in 0..<3 {
                    let ref = FingerRef(side: side, digit: digit, segment: seg)
                    let parent = seg == 0 ? hand : firstIndex + out.count - 1
                    out.append(BoneDef(name: "\(FingerRef.digitNames[digit])_0\(seg + 1)_\(side.rawValue)", parent: parent,
                                       head: nil, tail: nil, restDirection: ref.restDirection, secondary: .inheritParent,
                                       restSecondary: Vec3(0, 0, 1), defaultLength: FingerRef.segmentLengths[digit][seg],
                                       finger: ref))
                }
            }
        }
        return out
    }

    public static func index(of name: String) -> Int? { bones.firstIndex { $0.name == name } }

    public static func children(of i: Int) -> [Int] {
        bones.indices.filter { bones[$0].parent == i }
    }
}
