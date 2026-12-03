import Foundation
import simd
import Testing
@testable import EffigyKit

@Suite struct DepthTests {
    static let lens = CameraLens(fx: 300, fy: 300, cx: 160, cy: 120, width: 320, height: 240)

    /// A body standing `distance` metres in front of a still camera at the origin.
    static func track(distance: Float, frames: Int = 5) -> [SkeletonFrame] {
        var pose = Pose.empty
        for (i, j) in DepthCheck.joints.enumerated() {
            pose[j] = Vec3(Float(i % 4) * 0.05 - 0.08, Float(i / 4) * 0.05 - 0.08, -distance)
            pose.tracked[j.index] = true
        }
        return (0..<frames).map { k in
            SkeletonFrame(seq: UInt32(k), deviceTime: 50 + Double(k) / 15, pose: pose,
                          imagePoints: Array(repeating: .zero, count: TrackedJoint.count),
                          cameraTransform: matrix_identity_float4x4, bodyDetected: true)
        }
    }

    static func wall(_ metres: Float, frames: Int = 5) -> [DepthFrame] {
        (0..<frames).map { k in
            DepthFrame(deviceTime: 50 + Double(k) / 15, width: 320, height: 240,
                       millimetres: Array(repeating: UInt16(metres * 1000), count: 320 * 240))
        }
    }

    @Test func aBodyInReachIsMeasured() {
        let r = DepthCheck.measure(name: "Cam A", lens: Self.lens, depth: Self.wall(0.8), track: Self.track(distance: 0.8))
        #expect(r.depthFrames == 5)
        #expect(r.jointsChecked == DepthCheck.joints.count * 5)
        #expect(r.coverage == 1)
        #expect(abs((r.bodyDistance ?? 0) - 0.8) < 1e-3)
        #expect((r.disagreementCM ?? 99) < 0.5)
        #expect(abs(r.filled - 1) < 1e-6)
        #expect(abs((r.reach ?? 0) - 0.8) < 1e-3)
    }

    @Test func aBodyOutOfReachShowsAsNoCoverage() {
        let r = DepthCheck.measure(name: "Cam A", lens: Self.lens, depth: Self.wall(0), track: Self.track(distance: 3))
        #expect(r.jointsChecked > 0)
        #expect(r.jointsWithDepth == 0 && r.coverage == 0)
        #expect(r.disagreementCM == nil && r.reach == nil)
        #expect(abs((r.bodyDistance ?? 0) - 3) < 1e-3)
        #expect(r.filled == 0)
    }

    @Test func aWrongReadingShowsAsAGap() {
        let r = DepthCheck.measure(name: "Cam A", lens: Self.lens, depth: Self.wall(1.0), track: Self.track(distance: 0.8))
        #expect(abs((r.disagreementCM ?? 0) - 20) < 0.5)
    }

    @Test func depthFilesRoundTrip() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("depth-\(UUID().uuidString).depth")
        defer { try? FileManager.default.removeItem(at: url) }
        let writer = try DepthFileWriter(url: url, lens: Self.lens)
        var mm = Array(repeating: UInt16(0), count: 320 * 240)
        mm[5] = 812; mm[320 * 100 + 7] = 4000
        writer.append(time: 12.5, millimetres: mm)
        writer.append(time: 12.6, millimetres: mm)
        writer.append(time: 12.7, millimetres: [1, 2, 3])          // wrong size: ignored
        writer.close()
        let file = try DepthFile.read(url)
        #expect(file.lens.fx == 300 && file.lens.width == 320 && file.lens.height == 240)
        #expect(file.frames.count == 2)
        #expect(file.frames[1].deviceTime == 12.6)
        #expect(file.frames[0].metres(x: 5, y: 0) == 0.812)
        #expect(file.frames[0].metres(x: 7, y: 100) == 4)
        #expect(file.frames[0].metres(x: 6, y: 0) == nil)
        #expect(file.frames[0].metres(x: 400, y: 0) == nil)
    }

    @Test func theTurnIsReadFromHowArkitDrawsThePicture() {
        // Rear camera held upright: the sensor's right edge is drawn at the bottom.
        #expect(CameraTurn.upright(a: 0, b: 1, c: -1, d: 0) == (90, false))
        // Level, home indicator on the right: drawn as it is.
        #expect(CameraTurn.upright(a: 1, b: 0, c: 0, d: 1) == (0, false))
        #expect(CameraTurn.upright(a: -1, b: 0, c: 0, d: -1) == (180, false))
        // A mirrored selfie picture that is otherwise unturned.
        #expect(CameraTurn.upright(a: -1, b: 0, c: 0, d: 1) == (0, true))
        // Mirrored and turned a quarter turn.
        #expect(CameraTurn.upright(a: 0, b: 1, c: 1, d: 0) == (90, true))
        #expect(CameraTurn.orientationName(degrees: 90) == "portrait")
        #expect(CameraTurn.orientationName(degrees: 0) == "landscapeRight")
    }

    @Test func turnedPointsComeBackToTheSensor() {
        // Up in the upright picture is the sensor's left when the phone is held upright.
        #expect(CameraTurn.toSensor(Vec3(0, 1, -2), degrees: 90) == Vec3(-1, 0, -2))
        #expect(CameraTurn.toSensor(Vec3(1, 0, -2), degrees: 180) == Vec3(-1, 0, -2))
        #expect(CameraTurn.toSensor(Vec3(0, 1, -2), degrees: 270) == Vec3(1, 0, -2))
        // The sensor's top-right corner ends up bottom-right after a quarter turn clockwise.
        #expect(CameraTurn.toUpright(SIMD2(1, 0), degrees: 90) == SIMD2(1, 1))
        // And the two agree with CameraInfo's own names for the turn.
        for name in ["portrait", "landscapeLeft", "portraitUpsideDown", "landscapeRight"] {
            let info = CameraInfo(fx: 1, fy: 1, cx: 0, cy: 0, width: 1, height: 1, videoStart: 0, orientation: name)
            #expect(CameraTurn.orientationName(degrees: Int(info.displayRotation)) == name)
        }
    }
}
