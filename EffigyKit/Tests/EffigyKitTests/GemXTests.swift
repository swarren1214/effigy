import Foundation
import simd
import Testing
@testable import EffigyKit

@Suite struct GemXTests {
    /// A standing figure in GEM-X's joint names, 3 m in front of the camera (which looks down -z).
    static let figure: [String: Vec3] = [
        "Root": Vec3(0, -1, -3), "Hips": Vec3(0, 0, -3), "Spine1": Vec3(0, 0.1, -3), "Spine2": Vec3(0, 0.25, -3),
        "Chest": Vec3(0, 0.4, -3), "Neck1": Vec3(0, 0.5, -3), "Neck2": Vec3(0, 0.56, -3), "Head": Vec3(0, 0.62, -3),
        "LeftEye": Vec3(0.03, 0.68, -2.9), "RightEye": Vec3(-0.03, 0.68, -2.9),
        "LeftShoulder": Vec3(0.05, 0.45, -3), "LeftArm": Vec3(0.2, 0.45, -3), "LeftForeArm": Vec3(0.45, 0.45, -3),
        "LeftHand": Vec3(0.7, 0.45, -3), "LeftHandMiddle1": Vec3(0.78, 0.45, -3),
        "RightShoulder": Vec3(-0.05, 0.45, -3), "RightArm": Vec3(-0.2, 0.45, -3), "RightForeArm": Vec3(-0.45, 0.45, -3),
        "RightHand": Vec3(-0.7, 0.45, -3), "RightHandMiddle1": Vec3(-0.78, 0.45, -3),
        "LeftLeg": Vec3(0.1, -0.05, -3), "LeftShin": Vec3(0.1, -0.5, -3), "LeftFoot": Vec3(0.1, -0.95, -3),
        "LeftToeBase": Vec3(0.1, -1, -2.88), "LeftToeEnd": Vec3(0.1, -1, -2.82),
        "RightLeg": Vec3(-0.1, -0.05, -3), "RightShin": Vec3(-0.1, -0.5, -3), "RightFoot": Vec3(-0.1, -0.95, -3),
        "RightToeBase": Vec3(-0.1, -1, -2.88), "RightToeEnd": Vec3(-0.1, -1, -2.82)
    ]

    static func output(frames: Int = 3, first: Double = 10) -> GemX.Output {
        let names = figure.keys.sorted()
        let flat = names.flatMap { n -> [Float] in let p = figure[n]!; return [p.x, p.y, p.z] }
        return GemX.Output(fps: 30, firstFrameTime: first, jointNames: names, frames: Array(repeating: flat, count: frames))
    }

    static func info(_ orientation: String = "landscapeRight") -> CameraInfo {
        CameraInfo(fx: 1400, fy: 1400, cx: 960, cy: 720, width: 1920, height: 1440, videoStart: 10, orientation: orientation)
    }

    @Test func aStillCameraKeepsTheBodyWhereGemXPutIt() throws {
        let frames = try GemX.frames(from: Self.output(), info: Self.info(), path: .fixed)
        #expect(frames.count == 3)
        let f = try #require(frames.first)
        #expect(f.bodyDetected)
        #expect(f.pose.tracked.allSatisfy { $0 })
        #expect(abs(frames[1].deviceTime - (10 + 1.0 / 30)) < 1e-9)
        #expect(simd_distance(f.pose[.hips], Vec3(0, 0, -3)) < 1e-5)
        // SOMA calls the thigh "LeftLeg" and the calf "LeftShin".
        #expect(simd_distance(f.pose[.leftUpLeg], Vec3(0.1, -0.05, -3)) < 1e-5)
        #expect(simd_distance(f.pose[.leftLeg], Vec3(0.1, -0.5, -3)) < 1e-5)
        #expect(simd_distance(f.pose[.rightHand], Vec3(-0.7, 0.45, -3)) < 1e-5)
        // The spine and neck climb in order between the hips and the head.
        let chain: [TrackedJoint] = [.hips, .spine2, .spine3, .spine4, .spine5, .spine7, .neck1, .neck3, .neck4, .head]
        for (a, b) in zip(chain, chain.dropFirst()) { #expect(f.pose[a].y < f.pose[b].y) }
        #expect(abs(f.pose[.spine4].y - 0.25) < 1e-4)   // halfway up a 0.5 m spine
    }

    @Test func theBodyMovesWithTheCamera() throws {
        // The phone tracked itself 2 m up and turned a quarter turn to its left.
        var m = simd_float4x4(simd_quatf(angle: .pi / 2, axis: Vec3(0, 1, 0)))
        m.columns.3 = SIMD4(0, 2, 0, 1)
        let path = CameraPath(times: [10], transforms: [m])
        let f = try #require(try GemX.frames(from: Self.output(frames: 1), info: Self.info(), path: path).first)
        // 3 m down the camera's -z is now 3 m along world -x.
        #expect(simd_distance(f.pose[.hips], Vec3(-3, 2, 0)) < 1e-4)
        #expect(f.cameraTransform == m)
    }

    @Test func imagePointsFollowHowThePhoneWasHeld() throws {
        let level = try #require(try GemX.frames(from: Self.output(frames: 1), info: Self.info(), path: .fixed).first)
        let head = level.imagePoints[TrackedJoint.head.index], hips = level.imagePoints[TrackedJoint.hips.index]
        #expect(abs(hips.x - 0.5) < 1e-4 && abs(hips.y - 0.5) < 1e-4)
        #expect(head.y < hips.y)                                   // up in the room is up in the picture
        #expect(level.imagePoints[TrackedJoint.leftHand.index].x > 0.5)
        // Held the other way up, the same sensor picture is shown turned half a turn.
        let flipped = try #require(try GemX.frames(from: Self.output(frames: 1), info: Self.info("landscapeLeft"), path: .fixed).first)
        #expect(abs(flipped.imagePoints[TrackedJoint.head.index].y - (1 - head.y)) < 1e-5)
    }

    @Test func aSkeletonWithoutTheNeededJointsIsRefused() {
        var out = Self.output()
        out.jointNames = out.jointNames.map { $0 == "LeftShin" ? "SomethingElse" : $0 }
        #expect(throws: GemX.ImportError.self) { _ = try GemX.frames(from: out, info: Self.info(), path: .fixed) }
    }

    @Test func theJobCarriesTheLensAndTheCameraRotation() throws {
        var m = simd_float4x4(simd_quatf(angle: .pi / 2, axis: Vec3(0, 1, 0)))
        m.columns.3 = SIMD4(1, 2, 3, 1)
        let pose = Pose(positions: Array(repeating: .zero, count: TrackedJoint.count), tracked: Array(repeating: false, count: TrackedJoint.count))
        let frames = (0..<240).map { i in
            SkeletonFrame(seq: UInt32(i), deviceTime: 10 + Double(i) / 240, pose: pose,
                          imagePoints: Array(repeating: .zero, count: TrackedJoint.count), cameraTransform: m, bodyDetected: false)
        }
        let job = GemX.job(video: URL(fileURLWithPath: "/tmp/CamA.mov"), info: Self.info("portrait"), path: frames, duration: 1)
        #expect(job.displayRotation == 90)
        #expect(job.fx == 1400 && job.width == 1920 && job.videoStart == 10)
        #expect(job.times.count == job.rotations.count)
        #expect(job.times.count <= 62 && job.times.count >= 58)     // thinned to about 60 a second
        // Row-major camera-to-world: the camera's x axis (first column) points along world -z.
        let r = try #require(job.rotations.first)
        #expect(abs(r[0]) < 1e-5 && abs(r[3]) < 1e-5 && abs(r[6] + 1) < 1e-5)
        // And it survives the trip to the script and back.
        let back = try JSONDecoder().decode(GemX.Job.self, from: JSONEncoder().encode(job))
        #expect(back == job)
    }

    @Test func framesRoundTripThroughAJointsFile() throws {
        let frames = try GemX.frames(from: Self.output(), info: Self.info(), path: .fixed)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("gemx-\(UUID().uuidString).joints")
        defer { try? FileManager.default.removeItem(at: url) }
        try GemX.write(frames, to: url)
        let read = try JointsFile.read(url)
        #expect(read.count == frames.count)
        #expect(simd_distance(read[0].pose[.head], frames[0].pose[.head]) < 1e-5)
    }
}
