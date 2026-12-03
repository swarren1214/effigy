import CryptoKit
import Foundation
import simd
import Testing
@testable import EffigyKit

/// A T-pose facing +Z, 1.8 m performer, matching the Effigy rest conventions.
func tPose(yaw: Float = 0, shift: Vec3 = .zero) -> Pose {
    var p = Pose.empty
    let pts: [TrackedJoint: Vec3] = [
        .hips: Vec3(0, 1.0, 0), .spine2: Vec3(0, 1.08, 0), .spine3: Vec3(0, 1.16, 0), .spine4: Vec3(0, 1.24, 0),
        .spine5: Vec3(0, 1.32, 0), .spine7: Vec3(0, 1.45, 0), .neck1: Vec3(0, 1.50, 0), .neck3: Vec3(0, 1.56, 0),
        .neck4: Vec3(0, 1.60, 0), .head: Vec3(0, 1.65, 0), .leftEye: Vec3(0.03, 1.72, 0.08), .rightEye: Vec3(-0.03, 1.72, 0.08),
        .leftShoulder: Vec3(0.04, 1.45, 0), .leftArm: Vec3(0.18, 1.45, 0), .leftForearm: Vec3(0.46, 1.45, 0),
        .leftHand: Vec3(0.72, 1.45, 0), .leftHandMid: Vec3(0.80, 1.45, 0),
        .leftUpLeg: Vec3(0.10, 0.95, 0), .leftLeg: Vec3(0.10, 0.52, 0), .leftFoot: Vec3(0.10, 0.08, 0),
        .leftToes: Vec3(0.10, 0.02, 0.14), .leftToesEnd: Vec3(0.10, 0.02, 0.20)
    ]
    let q = simd_quatf(angle: yaw, axis: Vec3(0, 1, 0))
    for j in TrackedJoint.allCases {
        let src: Vec3
        if let v = pts[j] { src = v } else {
            let m = pts[j.mirrored]!
            src = Vec3(-m.x, m.y, m.z)
        }
        p[j] = q.act(src) + shift
        p.tracked[j.index] = true
    }
    return p
}

func close(_ a: Vec3, _ b: Vec3, _ tol: Float = 1e-3) -> Bool { simd_distance(a, b) < tol }
func angle(_ q: simd_quatf) -> Float { abs(q.normalized.angle).truncatingRemainder(dividingBy: 2 * .pi) }

@Suite struct MathTests {
    @Test func eulerRoundTrip() {
        for e in [Vec3(10, 20, 30), Vec3(-80, 45, 170), Vec3(0, 89, 0), Vec3(120, -30, -60)] {
            let q = EulerXYZ.quaternion(fromDegrees: e)
            let back = EulerXYZ.quaternion(fromDegrees: EulerXYZ.degrees(from: q))
            #expect(abs(simd_dot(q.vector, back.vector)) > 0.9999)
        }
    }

    @Test func unwrapRemovesJumps() {
        let out = EulerXYZ.unwrap([Vec3(170, 0, 0), Vec3(-175, 0, 0)])
        #expect(abs(out[1].x - 185) < 1e-3)
    }

    @Test func rigidInverse() {
        let m = simd_float4x4.yawTranslation(yaw: 0.7, translation: Vec3(1, 2, 3))
        let p = Vec3(0.3, -0.2, 5)
        #expect(close(m.rigidInverse.transformPoint(m.transformPoint(p)), p))
    }
}

@Suite struct SolverTests {
    @Test func tPoseSolvesToIdentity() {
        let pose = tPose()
        let rest = SkeletonSolver.measureRest(from: [pose])
        let f = SkeletonSolver.solve(pose: pose, rest: rest, rootMotion: false, previous: nil)
        for name in ["pelvis", "spine_01", "spine_03", "upperarm_l", "lowerarm_l", "upperarm_r", "thigh_l", "calf_r"] {
            let i = EffigySkeleton.index(of: name)!
            #expect(angle(f.localRotations[i]) < 0.02, "\(name) should be at rest")
        }
        // Forward kinematics lands the hands where the pose has them.
        let handL = EffigySkeleton.index(of: "hand_l")!
        #expect(close(f.worldPositions[handL], pose[.leftHand], 0.02))
    }

    @Test func turningTheBodyTurnsThePelvis() {
        let rest = SkeletonSolver.measureRest(from: [tPose()])
        let f = SkeletonSolver.solve(pose: tPose(yaw: .pi / 2), rest: rest, rootMotion: false, previous: nil)
        let pelvis = f.localRotations[1]
        let fwd = pelvis.act(Vec3(0, 0, 1))
        #expect(close(fwd, Vec3(1, 0, 0), 0.02))
    }

    @Test func bentElbowBendsForward() {
        var pose = tPose()
        // Forearm folded forward 90°.
        pose[.leftHand] = pose[.leftForearm] + Vec3(0, 0, 0.26)
        pose[.leftHandMid] = pose[.leftHand] + Vec3(0, 0, 0.08)
        let rest = SkeletonSolver.measureRest(from: [tPose()])
        let f = SkeletonSolver.solve(pose: pose, rest: rest, rootMotion: false, previous: nil)
        let hand = EffigySkeleton.index(of: "hand_l")!
        #expect(close(f.worldPositions[hand], pose[.leftHand], 0.03))
    }
}

@Suite struct FusionTests {
    @Test func averagesAgreeingDevices() {
        let a = CameraObservation(deviceID: "A", pose: tPose(shift: Vec3(0.01, 0, 0)), cameraPosition: Vec3(0, 1.2, 3))
        let b = CameraObservation(deviceID: "B", pose: tPose(shift: Vec3(-0.01, 0, 0)), cameraPosition: Vec3(3, 1.2, 0))
        let r = Fusion.fuse([a, b], reference: nil)!
        #expect(r.rejected.isEmpty)
        #expect(close(r.pose[.hips], Vec3(0, 1, 0), 0.015))
    }

    @Test func rejectsMirroredDevice() {
        let good1 = CameraObservation(deviceID: "A", pose: tPose(), cameraPosition: Vec3(0, 1.2, 3))
        let good2 = CameraObservation(deviceID: "B", pose: tPose(), cameraPosition: Vec3(3, 1.2, 0))
        let flipped = CameraObservation(deviceID: "C", pose: tPose(yaw: .pi), cameraPosition: Vec3(0, 1.2, -3))
        let r = Fusion.fuse([good1, good2, flipped], reference: nil)!
        #expect(r.rejected == ["C"])
    }
}

@Suite struct CalibrationTests {
    @Test func walkFitRecoversYawAndShift() {
        let path = (0..<200).map { i -> Vec3 in
            let t = Float(i) / 30
            return Vec3(cos(t) * 1.2, 1, sin(t * 0.7) * 0.9)
        }
        let truth = simd_float4x4.yawTranslation(yaw: 0.3, translation: Vec3(0.2, 0, -0.1))
        let moved = path.map { truth.rigidInverse.transformPoint($0) }
        let fit = Calibration.fitYawTranslation(reference: path, moving: moved)!
        #expect(fit.rmsCM < 0.1)
        let p = moved[50]
        #expect(close(fit.correction.transformPoint(p), path[50], 0.002))
    }

    @Test func markerFrameIsGravityAligned() {
        let anchor = simd_float4x4.yawTranslation(yaw: 0.5, translation: Vec3(1, -1.4, 2))
        let (m, jitter) = Calibration.fromMarker(sightings: [anchor, anchor])!
        #expect(jitter < 0.01)
        #expect(close(m.transformPoint(Vec3(1, -1.4, 2)), .zero))
        #expect(close(m.transformDirection(Vec3(0, 1, 0)), Vec3(0, 1, 0)))
    }
}

@Suite struct ClockTests {
    @Test func estimatesOffset() {
        var c = ClockSync()
        for i in 0..<30 {
            let send = Double(i) * 0.5
            let oneWay = 0.002 + Double(i % 5) * 0.001
            c.add(.init(macSend: send, deviceTime: send + oneWay - 100, macReceive: send + 2 * oneWay))
        }
        #expect(c.isSynced)
        #expect(abs(c.macTime(forDevice: 50) - 150) < 0.001)
    }
}

@Suite struct WireTests {
    @Test func skeletonFrameRoundTrip() throws {
        let f = SkeletonFrame(seq: 7, deviceTime: 123.456, pose: tPose(), imagePoints: Array(repeating: SIMD2(0.5, 0.25), count: TrackedJoint.count),
                              cameraTransform: simd_float4x4.yawTranslation(yaw: 1, translation: Vec3(1, 2, 3)), bodyDetected: true)
        let g = try SkeletonFrame(decoding: f.encoded())
        #expect(g.seq == 7 && g.deviceTime == 123.456 && g.bodyDetected)
        #expect(close(g.pose[.leftHand], f.pose[.leftHand], 1e-6))
        #expect(close(g.cameraTransform.translation, Vec3(1, 2, 3), 1e-6))
    }

    @Test func controlMessagesEncode() throws {
        let m = ControlMessage.startTake(take: "SwordSlash_01")
        let d = try JSONEncoder().encode(m)
        if case .startTake(let t) = try JSONDecoder().decode(ControlMessage.self, from: d) { #expect(t == "SwordSlash_01") } else { Issue.record("wrong case") }
    }

    /// A camera's record button asks the Mac; the Mac can refuse with a reason.
    @Test func recordRequestMessagesEncode() throws {
        let ask = try JSONEncoder().encode(ControlMessage.requestRecording(start: true))
        if case .requestRecording(let start) = try JSONDecoder().decode(ControlMessage.self, from: ask) { #expect(start) } else { Issue.record("wrong case") }
        let no = try JSONEncoder().encode(ControlMessage.recordRefused(reason: "busy"))
        if case .recordRefused(let why) = try JSONDecoder().decode(ControlMessage.self, from: no) { #expect(why == "busy") } else { Issue.record("wrong case") }
        // An app from before this message existed drops it instead of failing the connection.
        #expect((try? JSONDecoder().decode(ControlMessage.self, from: Data(#"{"notAMessageYet":{}}"#.utf8))) == nil)
    }

    @Test func cipherRoundTripAndTamper() throws {
        let k1 = SymmetricKeyFactory.make(), k2 = SymmetricKeyFactory.make()
        var a = SessionCipher(sendKey: k1, receiveKey: k2)
        var b = SessionCipher(sendKey: k2, receiveKey: k1)
        let sealed = try a.seal(Data("hello".utf8))
        #expect(try b.open(sealed) == Data("hello".utf8))
        var bad = try a.seal(Data("again".utf8))
        bad[bad.startIndex] ^= 1
        #expect(throws: (any Error).self) { try b.open(bad) }
    }

    @Test func shortCodeIsSixDigits() {
        let c = Pairing.shortCode(macKey: Data([1, 2, 3]), deviceKey: Data([4, 5, 6]))
        #expect(c.count == 6 && c.allSatisfy(\.isNumber))
    }
}

enum SymmetricKeyFactory { static func make() -> SymmetricKey { SymmetricKey(size: .bits256) } }

@Suite struct ExportTests {
    /// Builds a short synthetic take (arms waving, a step) and writes sample files to
    /// build/test-output/ so they can be opened in Blender as a check.
    func sampleTake() -> ProcessedTake {
        var frames: [SkeletonFrame] = []
        for i in 0..<120 {
            let t = Float(i) / 60
            var p = tPose(shift: Vec3(0, 0, t * 0.3))
            let lift = sin(t * 4) * 0.3
            p[.leftHand] = p[.leftForearm] + simd_quatf(angle: lift, axis: Vec3(0, 0, 1)).act(Vec3(0.26, 0, 0))
            p[.leftHandMid] = p[.leftHand] + (p[.leftHand] - p[.leftForearm]).normalized * 0.08
            frames.append(SkeletonFrame(seq: UInt32(i), deviceTime: Double(i) / 60, pose: p,
                                        imagePoints: Array(repeating: .zero, count: TrackedJoint.count),
                                        cameraTransform: simd_float4x4.yawTranslation(yaw: 0, translation: Vec3(0, 1.2, 3)), bodyDetected: true))
        }
        let track = DeviceTrack(deviceID: "A", frames: frames, clock: .identity, calibration: .uncalibrated("A"))
        return TakeProcessor.process(tracks: [track], settings: CleanupSettings(), rest: nil)!
    }

    @Test func glbIsValid() throws {
        let take = sampleTake()
        let data = try GLBWriter.data(for: take, name: "A_Test_Wave_01")
        var r = BinaryReader(data)
        #expect(try r.u32() == 0x4654_6C67)
        #expect(try r.u32() == 2)
        #expect(Int(try r.u32()) == data.count)
        let jsonLen = Int(try r.u32())
        _ = try r.u32()
        let json = try JSONSerialization.jsonObject(with: try r.bytes(jsonLen)) as! [String: Any]
        #expect((json["nodes"] as! [Any]).count == EffigySkeleton.bones.count + 1)
        try write(data, "sample.glb")
        try write(Data(BVHWriter.text(for: take).utf8), "sample.bvh")
    }

    func write(_ d: Data, _ name: String) throws {
        let dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../../build/test-output").standardizedFileURL
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try d.write(to: dir.appendingPathComponent(name))
    }
}

@Suite struct Phase3And4Tests {
    @Test func unrealBasisChange() {
        // Effigy forward (+Z) is Unreal forward (+X); Effigy up (+Y) is Unreal up (+Z); metres → cm.
        #expect(close(LiveLinkPacket.toUnreal(Vec3(0, 0, 1)), Vec3(100, 0, 0)))
        #expect(close(LiveLinkPacket.toUnreal(Vec3(0, 1, 0)), Vec3(0, 0, 100)))
        // A 90° turn to the character's left in Effigy is a turn to the left in Unreal too.
        let q = simd_quatf(angle: .pi / 2, axis: Vec3(0, 1, 0))
        let fwd = q.act(Vec3(0, 0, 1))
        let ue = LiveLinkPacket.toUnreal(q).act(LiveLinkPacket.toUnreal(Vec3(0, 0, 1)))
        #expect(close(ue, LiveLinkPacket.toUnreal(fwd), 1e-3))
    }

    @Test func liveLinkPacketsHaveHeader() {
        let s = LiveLinkPacket.skeleton(subject: "Effigy")
        #expect(Array(s.prefix(4)) == Array("EFLL".utf8))
        let rest = SkeletonSolver.measureRest(from: [tPose()])
        let f = SkeletonSolver.solve(pose: tPose(), rest: rest, rootMotion: false, previous: nil)
        let d = LiveLinkPacket.frame(subject: "Effigy", sequence: 1, seconds: 2, frame: f, rest: rest)
        // header 4+2+1+1+6, seq 4, time 8, count 2, 26 bones × 28 bytes
        #expect(d.count == 14 + 4 + 8 + 2 + EffigySkeleton.bones.count * 28)
    }

    @Test func oscRoundTrip() {
        let m = OSC.message("/RecordStart", [.string("SwordSlash"), .int(3)])
        #expect(m.count % 4 == 0)
        let p = OSC.parse(m)
        #expect(p?.address == "/RecordStart")
        #expect(p?.strings == ["SwordSlash"])
    }

    @Test func rigidFitRecoversTransform() {
        let pts = [Vec3(0, 0, 0), Vec3(1, 0, 0), Vec3(0, 1, 0), Vec3(0, 0, 1), Vec3(0.3, 0.7, -0.2)]
        let q = simd_quatf(angle: 0.8, axis: Vec3(0.2, 1, 0.3).normalized)
        let t = Vec3(0.5, -1, 2)
        let moved = pts.map { q.act($0) + t }
        let fit = RigidFit.fit(from: pts, to: moved)!
        #expect(fit.rmsMetres < 1e-4)
        #expect(close(fit.apply(Vec3(2, 2, 2)), q.act(Vec3(2, 2, 2)) + t, 1e-3))
    }

    @Test func secondOpinionFillsLostJoints() {
        var arkit = tPose()
        arkit.tracked[TrackedJoint.leftHand.index] = false
        arkit[.leftHand] = Vec3(9, 9, 9)                 // garbage where ARKit lost it
        // Vision's view: same body, different frame of reference.
        let q = simd_quatf(angle: 1.1, axis: Vec3(0, 1, 0))
        var other: [TrackedJoint: Vec3] = [:]
        for j in [TrackedJoint.hips, .spine4, .neck1, .leftArm, .leftForearm, .leftHand, .rightArm, .rightForearm] {
            other[j] = q.act(tPose()[j]) + Vec3(3, 0, 1)
        }
        let merged = SecondOpinion.merge(arkit: arkit, other: other)!
        #expect(merged.1 == 1)
        #expect(close(merged.0[.leftHand], tPose()[.leftHand], 1e-3))
    }
}

@Suite struct FingerTests {
    @Test func skeletonHasMannequinFingers() {
        #expect(EffigySkeleton.bones.count == 56)
        #expect(Set(EffigySkeleton.bones.map(\.name)).count == 56)
        let i = EffigySkeleton.index(of: "index_02_r")!
        #expect(EffigySkeleton.bones[i].parent == EffigySkeleton.index(of: "index_01_r"))
        #expect(EffigySkeleton.bones[EffigySkeleton.index(of: "thumb_01_l")!].parent == EffigySkeleton.index(of: "hand_l"))
    }

    @Test func curlsBendFingersTowardThePalm() {
        let rest = SkeletonSolver.measureRest(from: [tPose()])
        let tip = EffigySkeleton.index(of: "index_03_l")!
        let open = SkeletonSolver.solve(pose: tPose(), rest: rest, rootMotion: false, previous: nil,
                                        curls: FingerCurls(left: [0, 0, 0, 0, 0], right: [0, 0, 0, 0, 0]))
        let fist = SkeletonSolver.solve(pose: tPose(), rest: rest, rootMotion: false, previous: nil,
                                        curls: FingerCurls(left: [1, 1, 1, 1, 1], right: [1, 1, 1, 1, 1]))
        // Palms face down in the T-pose: a fist pulls the fingertip down and back toward the wrist.
        #expect(fist.worldPositions[tip].y < open.worldPositions[tip].y - 0.02)
        #expect(fist.worldPositions[tip].x < open.worldPositions[tip].x)
        // Open fingers carry on past the hand.
        let hand = EffigySkeleton.index(of: "hand_l")!
        #expect(open.worldPositions[tip].x > open.worldPositions[hand].x + 0.1)
        // Right hand mirrors the left.
        let tipR = EffigySkeleton.index(of: "index_03_r")!
        #expect(abs(fist.worldPositions[tipR].y - fist.worldPositions[tip].y) < 1e-3)
    }

    @Test func curlFromImagePoints() {
        let straight = [SIMD2<Float>(0, 0), SIMD2(0.04, 0), SIMD2(0.07, 0), SIMD2(0.09, 0)]
        let bent = [SIMD2<Float>(0, 0), SIMD2(0.04, 0), SIMD2(0.04, 0.03), SIMD2(0.02, 0.03)]
        #expect(HandCurl.curl(straight, thumb: false)! < 0.01)
        #expect(HandCurl.curl(bent, thumb: false)! > 0.6)
    }

    @Test func oldPerformersGainFingers() throws {
        let rest = SkeletonSolver.measureRest(from: [tPose()])
        var json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(rest)) as! [String: Any]
        json["offsets"] = Array((json["offsets"] as! [Any]).prefix(26))
        let decoded = try JSONDecoder().decode(RestSkeleton.self, from: JSONSerialization.data(withJSONObject: json))
        #expect(decoded.offsets.count == 56)
        #expect(decoded == rest)
    }

    @Test func resampleBlendsAndFills() {
        let s1 = HandSample(deviceTime: 0, side: .left, curls: [1, 1, 1, 1, 1], confidence: [1, 1, 1, 1, 1])
        let s2 = HandSample(deviceTime: 0, side: .left, curls: [0, 0, 0, 0, 0], confidence: [1, 1, 1, 1, 1])
        let track = [(time: 0.0, sample: s1), (time: 0.2, sample: s2)]
        let out = HandCurl.resample([track], start: 0, fps: 60, count: 60)
        #expect(out.count == 60)
        #expect(out[0].left[1] > 0.7)
        #expect(out[6].left[1] > 0.2 && out[6].left[1] < out[0].left[1])                // interpolating down
        #expect(abs(out[59].left[1] - FingerCurls.relaxedValue) < 0.05)                   // eased back to relaxed
        #expect(abs(out[30].right[0] - FingerCurls.relaxedValue) < 1e-4)                  // never seen
    }
}

@Suite struct HandPoseTests {
    @Test func heldPoseOverridesAndEases() {
        let region = HandPoseRegion(hands: .right, pose: .fist, start: 1, end: 2, blend: 0.2)
        #expect(region.weight(at: 1.5) == 1)
        #expect(region.weight(at: 0.5) == 0)
        #expect(region.weight(at: 0.9) > 0 && region.weight(at: 0.9) < 1)
        let out = HandPoseTrack.apply([region], to: [], frames: 180, fps: 60)
        #expect(out.count == 180)
        #expect(out[90].right == HandPose.fist.curls)                         // fully held at 1.5 s
        #expect(out[90].left == FingerCurls.relaxed.left)                     // other hand untouched
        #expect(out[10].right == FingerCurls.relaxed.right)                   // before the region
    }

    @Test func takeInfoWithoutPosesStillDecodes() throws {
        let info = TakeInfo(name: "T", createdAt: Date(), macStartTime: 0, devices: [])
        var json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(info)) as! [String: Any]
        json.removeValue(forKey: "handPoses")
        let decoded = try JSONDecoder().decode(TakeInfo.self, from: JSONSerialization.data(withJSONObject: json))
        #expect(decoded.handPoses == nil)
    }
}

@Suite struct PreviewMathTests {
    @Test func projectionMatchesPixels() {
        let info = CameraInfo(fx: 1400, fy: 1400, cx: 950, cy: 730, width: 1920, height: 1440, videoStart: 0, orientation: "portrait")
        let p = Vec3(0.3, -0.2, -2.5)
        let px = info.pixel(ofCameraPoint: p)!
        let clip = info.projection() * SIMD4<Float>(p, 1)
        let ndc = SIMD2<Float>(clip.x / clip.w, clip.y / clip.w)
        let u = (ndc.x + 1) / 2 * 1920, v = (1 - ndc.y) / 2 * 1440
        #expect(abs(u - px.x) < 0.01 && abs(v - px.y) < 0.01)
        #expect(info.displayRotation == 90)
    }

    @Test func clockRoundTrips() {
        let m = ClockMapping(offset: 1234.5, drift: 2e-5, anchor: 100)
        let device = 160.25
        #expect(abs(m.deviceTime(forMac: m.macTime(forDevice: device)) - device) < 1e-9)
    }
}

@Suite struct AccuracyPlanTests {
    @Test func lensRoundTripsWithDistortion() {
        let lens = CameraLens(fx: 1400, fy: 1400, cx: 950, cy: 720, k1: -0.08, k2: 0.01, width: 1920, height: 1440)
        let p = Vec3(0.4, -0.3, -2)
        let u = lens.project(p)!
        let n = lens.normalized(ofPixel: u)
        #expect(simd_distance(n, CameraLens.normalized(p)!) < 1e-4)
    }

    @Test func visionPointsMapBackToSensorPixels() {
        // Portrait: the sensor image was turned 90° clockwise for Vision.
        let w = 1920, h = 1440
        let sensor = SIMD2<Float>(500, 300)
        let nx = (Float(h) - sensor.y) / Float(h), ny = 1 - sensor.x / Float(w)
        let back = SensorMapping.sensorPixel(SIMD2(nx, ny), orientation: "portrait", width: w, height: h)
        #expect(simd_distance(back, sensor) < 1e-3)
        let up = SensorMapping.sensorPixel(SIMD2(sensor.x / Float(w), 1 - sensor.y / Float(h)), orientation: "landscapeRight", width: w, height: h)
        #expect(simd_distance(up, sensor) < 1e-3)
    }

    @Test func triangulationRecoversPointsAndDropsAWrongCamera() {
        let scene = Synthetic.scene(cameras: 4, seconds: 0.5, noisePX: 1, wrongCamera: 2)
        let frames = MultiView.triangulate(scene.tracks, start: 0, fps: scene.fps, count: scene.truth.count)
        var errs: [Float] = []
        for (t, f) in frames.enumerated() {
            for (i, p) in f.points.prefix(BodyPoint.count).enumerated() {
                guard let p else { continue }
                errs.append(simd_distance(p, scene.truth[t][i]))
            }
        }
        #expect(errs.count > scene.truth.count * 15)
        #expect((errs.median() ?? 1) < 0.01)
    }

    @Test func takeSolverKeepsBonesSteadyAndPointsClose() {
        let scene = Synthetic.scene(cameras: 3, seconds: 1, noisePX: 2)
        let frames = MultiView.triangulate(scene.tracks, start: 0, fps: scene.fps, count: scene.truth.count)
        let solved = TakeSolver.solve(frames)
        var errs: [Float] = []
        for (t, pts) in solved.points.enumerated() {
            for i in 0..<BodyPoint.count { if let p = pts[i] { errs.append(simd_distance(p, scene.truth[t][i])) } }
        }
        #expect((errs.median() ?? 1) < 0.01)
        #expect(solved.medianErrorPX < 4)
    }

    @Test func bundleAdjustCorrectsAMovedCamera() {
        var scene = Synthetic.scene(cameras: 4, seconds: 2, noisePX: 0.5)
        let nudge = simd_float4x4(rotation: simd_quatf(angle: 0.02, axis: simd_normalize(Vec3(0.3, 1, 0.2))), translation: Vec3(0.03, -0.02, 0.04))
        scene.tracks[1].calibration.worldToShared = nudge
        let out = BundleAdjust.refine(scene.tracks, start: 0, fps: scene.fps, count: scene.truth.count, fixed: "cam0", rounds: 3)
        let r = out.results.first { $0.deviceID == "cam1" }!
        #expect(r.afterPX < r.beforePX)
        #expect(r.afterPX < 2)
    }

    @Test func webcamIsPlacedFromTheOtherCameras() {
        let scene = Synthetic.scene(cameras: 4, seconds: 2, noisePX: 0.5)
        let phones = Array(scene.tracks.prefix(3))
        let frames = MultiView.triangulate(phones, start: 0, fps: scene.fps, count: scene.truth.count)
        let pts = TakeSolver.solve(frames).points
        // The fourth camera arrives with no idea where it is: its path is its own camera space.
        var webcam = scene.tracks[3]
        let truePose = webcam.path.transforms[0]
        webcam.path = .fixed
        webcam.calibration = .uncalibrated(webcam.deviceID)
        let placed = BundleAdjust.place(webcam, points: pts, start: 0, fps: scene.fps)
        #expect(placed != nil)
        #expect((placed?.1 ?? 99) < 3)
        if let p = placed {
            #expect(simd_distance(p.0.calibration.worldToShared.translation, truePose.translation) < 0.1)
        }
    }

    @Test func jointLimitsClampTwist() {
        let i = EffigySkeleton.index(of: "calf_l")!
        let axis = EffigySkeleton.bones[i].restDirection
        let twisted = simd_quatf(angle: 1.5, axis: axis)
        let limited = JointLimits.clamp(twisted, boneIndex: i)
        let (_, twist) = JointLimits.swingTwist(limited, axis: axis)
        #expect(abs(2 * acos(min(1, abs(twist.real)))) <= 25 * .pi / 180 + 1e-3)
    }

    @Test func straightHandHasNoBend() {
        var pts = [Vec3?](repeating: nil, count: HandPoint.count)
        pts[HandPoint.wrist.rawValue] = .zero
        for (d, chain) in HandPoint.fingers.enumerated() {
            let z = Float(d - 2) * 0.02
            for (s, p) in chain.enumerated() { pts[p.rawValue] = Vec3(0.09 + Float(s) * 0.03, 0, z) }
        }
        let r = HandSolver.solve(pts)!
        for d in 1..<5 { #expect(r.bends[d * 3 + 1] < 0.05) }
    }

    @Test func keypointsFileRoundTrips() throws {
        var f = KeypointFrame(deviceTime: 12.5)
        f.body[3] = SIMD3(10, 20, 0.8)
        f.rightHand[4] = SIMD3(5, 6, 0.5)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("t-\(UUID()).keypoints")
        try KeypointsFile.write([f], to: url)
        #expect(try KeypointsFile.read(url) == [f])
    }

    @Test func referenceComparesWithItself() throws {
        let bvh = """
        HIERARCHY
        ROOT Hips
        {
          OFFSET 0 100 0
          CHANNELS 6 Xposition Yposition Zposition Zrotation Xrotation Yrotation
          JOINT LeftUpLeg { OFFSET 10 0 0 CHANNELS 3 Zrotation Xrotation Yrotation
            JOINT LeftLeg { OFFSET 0 -45 0 CHANNELS 3 Zrotation Xrotation Yrotation
              JOINT LeftFoot { OFFSET 0 -45 0 CHANNELS 3 Zrotation Xrotation Yrotation End Site { OFFSET 0 0 10 } } } }
          JOINT RightUpLeg { OFFSET -10 0 0 CHANNELS 3 Zrotation Xrotation Yrotation
            JOINT RightLeg { OFFSET 0 -45 0 CHANNELS 3 Zrotation Xrotation Yrotation
              JOINT RightFoot { OFFSET 0 -45 0 CHANNELS 3 Zrotation Xrotation Yrotation End Site { OFFSET 0 0 10 } } } }
          JOINT Head { OFFSET 0 60 0 CHANNELS 3 Zrotation Xrotation Yrotation End Site { OFFSET 0 10 0 } }
        }
        MOTION
        Frames: 3
        Frame Time: 0.5
        0 100 0 0 0 0  0 0 0  0 0 0  0 0 0  0 0 0  0 0 0  0 0 0  0 0 0
        0 100 0 0 0 0  0 20 0  0 0 0  0 0 0  0 -20 0  0 0 0  0 0 0  0 0 0
        0 100 0 0 0 0  0 40 0  0 0 0  0 0 0  0 -40 0  0 0 0  0 0 0  0 0 0
        """
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("r-\(UUID()).bvh")
        try bvh.write(to: url, atomically: true, encoding: .utf8)
        let m = try ReferenceImport.read(url)
        #expect(m.frames.count == 3)
        #expect(abs((m.frames[0][.hips]?.y ?? 0) - 1.0) < 1e-4)          // centimetres became metres
        #expect(abs((m.frames[0][.leftFoot]?.y ?? 0) - 0.1) < 1e-4)
    }
}
