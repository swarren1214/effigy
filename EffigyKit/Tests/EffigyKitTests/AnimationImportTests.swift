import Foundation
import simd
import Testing
@testable import EffigyKit

@Suite struct AnimationImportTests {

    @Test func namesFromCommonRigs() {
        func part(_ n: String) -> BodyPart? { AnimationRetarget.classify(n)?.part }
        func side(_ n: String) -> FingerRef.Side? { AnimationRetarget.classify(n)?.side }
        // Mixamo
        #expect(part("mixamorig:Hips") == .hips)
        #expect(part("mixamorig:LeftArm") == .upperArm && side("mixamorig:LeftArm") == .left)
        #expect(part("mixamorig:LeftForeArm") == .forearm)
        #expect(part("mixamorig:LeftShoulder") == .clavicle)
        #expect(part("mixamorig:RightUpLeg") == .thigh && side("mixamorig:RightUpLeg") == .right)
        #expect(part("mixamorig:RightLeg") == .calf)
        #expect(part("mixamorig:LeftToeBase") == .toe)
        #expect(part("mixamorig:LeftToe_End") == .toeEnd)
        #expect(part("mixamorig:LeftHandIndex2") == .finger(1))
        #expect(part("mixamorig:HeadTop_End") == nil)
        #expect(part("mixamorig:Spine1") == .spine)
        // UE5 Mannequin / MetaHuman
        #expect(part("pelvis") == .hips)
        #expect(part("upperarm_l") == .upperArm && side("upperarm_l") == .left)
        #expect(part("lowerarm_r") == .forearm && side("lowerarm_r") == .right)
        #expect(part("upperarm_twist_01_l") == nil)
        #expect(part("ik_foot_root") == nil)
        #expect(part("ball_l") == .toe)
        #expect(part("index_metacarpal_l") == nil)
        #expect(part("thumb_02_r") == .finger(0))
        #expect(part("neck_02") == .neck)
        // CMU, Biped, Daz, Unity, Rigify
        #expect(part("LHipJoint") == .thigh && AnimationRetarget.classify("LHipJoint")!.priority < AnimationRetarget.classify("LeftUpLeg")!.priority)
        #expect(part("Bip01 L Calf") == .calf)
        #expect(part("Bip01 R Finger11") == .finger(1))
        #expect(part("lShldrBend") == .upperArm)
        #expect(part("lShldrTwist") == nil)
        #expect(part("LeftLowerLeg") == .calf)
        #expect(part("DEF-upper_arm.L") == .upperArm && side("DEF-upper_arm.L") == .left)
        #expect(part("DEF-thigh.R.001") == .thigh)
        #expect(part("left_toesEnd_joint") == .toeEnd)
    }

    /// Effigy's own exports read back as the same motion.
    func roundTrip(_ src: SourceAnimation, _ take: ProcessedTake) throws {
        let (motion, report) = try AnimationRetarget.toEffigy(src)
        #expect(abs(motion.fps - take.fps) < 0.5)
        #expect(abs(motion.poses.count - take.frames.count) <= 1)
        #expect(report.hasFingers)
        let checks: [(TrackedJoint, String)] = [(.head, "head"), (.leftHand, "hand_l"), (.rightFoot, "foot_r"),
                                                (.leftForearm, "lowerarm_l"), (.spine7, "spine_05"), (.rightArm, "upperarm_r")]
        var worst: Float = 0
        for f in stride(from: 0, to: min(motion.poses.count, take.frames.count), by: 7) {
            let w = take.frames[f].worldPositions
            for (j, bone) in checks {
                let ours = motion.poses[f][j] - motion.poses[f][.hips]
                let theirs = w[EffigySkeleton.index(of: bone)!] - w[1]
                worst = max(worst, simd_distance(ours, theirs))
            }
        }
        #expect(worst < 0.01, "worst joint error \(worst) m")
    }

    @Test func bvhRoundTrip() throws {
        let take = ExportTests().sampleTake()
        let src = try BVHAnimationReader.parse(BVHWriter.text(for: take), name: "Wave")
        #expect(src.joints.contains("hand_l"))
        try roundTrip(src, take)
    }

    @Test func glbRoundTrip() throws {
        let take = ExportTests().sampleTake()
        let data = try GLBWriter.data(for: take, name: "Wave")
        let anims = try GLTFAnimationReader.parse(data, baseURL: nil, name: "Wave")
        #expect(anims.count == 1)
        try roundTrip(anims[0], take)
    }

    @Test func notAHumanIsRefused() throws {
        let text = """
        HIERARCHY
        ROOT Door
        {
          OFFSET 0 0 0
          CHANNELS 3 Zrotation Xrotation Yrotation
          End Site
          {
            OFFSET 0 10 0
          }
        }
        MOTION
        Frames: 2
        Frame Time: 0.033333
        0 0 0
        0 10 0
        """
        let src = try BVHAnimationReader.parse(text, name: "Door")
        #expect(throws: AnimationImportError.self) { try AnimationRetarget.toEffigy(src) }
    }

    func motion() throws -> ImportedMotion {
        let take = ExportTests().sampleTake()
        return try AnimationRetarget.toEffigy(BVHAnimationReader.parse(BVHWriter.text(for: take), name: "Wave")).motion
    }

    @Test func speedTrimAndReverse() throws {
        let m = try motion()
        var e = ClipEdits()
        e.speed = 2
        let fast = m.edited(e).poses
        #expect(abs(fast.count - (m.poses.count + 1) / 2) <= 1)
        e = ClipEdits()
        e.trimStart = 0.5
        e.trimEnd = 1.0
        #expect(abs(e.outputDuration(sourceDuration: m.duration) - 0.5) < 1e-9)
        e.reverse = true
        let back = m.edited(e).poses
        #expect(simd_distance(back[0][.leftHand], m.poses[Int(1.0 * m.fps)][.leftHand]) < 1e-4)
    }

    @Test func mirrorAndInPlace() throws {
        let m = try motion()
        var e = ClipEdits()
        e.mirror = true
        let mirrored = m.edited(e).poses
        let a = m.poses[30][.leftHand], b = mirrored[30][.rightHand]
        #expect(simd_distance(Vec3(-a.x, a.y, a.z), b) < 1e-4)
        e = ClipEdits()
        e.inPlace = true
        let still = m.edited(e).poses
        let h0 = still[0][.hips], h1 = still[still.count - 1][.hips]
        #expect(abs(h0.x - h1.x) < 1e-4 && abs(h0.z - h1.z) < 1e-4)
        #expect(m.process(e)?.frames.count == still.count)
    }

    @Test func motionFileRoundTrip() throws {
        let m = try motion()
        let back = try ImportedMotion(decoding: m.encoded())
        #expect(back.poses == m.poses)
        #expect(back.fps == m.fps)
        #expect(back.curls?.count == m.curls?.count)
    }

    @Test func oldEditsDecode() throws {
        let e = try JSONDecoder().decode(ClipEdits.self, from: Data(#"{"speed": 1.5}"#.utf8))
        #expect(e.speed == 1.5 && e.rootMotion && !e.mirror)
    }
}
