import Foundation
import simd
import Testing
@testable import EffigyKit

@Suite struct ShotCameraTests {
    /// A camera 3 m in front of the performer at 1.2 m, walking sideways 1 m over 2 s while
    /// turning 20°, sampled at 30 fps (so the 60 fps take has to interpolate).
    func path() -> CameraPath {
        let times = (0...60).map { Double($0) / 30 }
        let transforms = times.map { t -> simd_float4x4 in
            let s = Float(t / 2)
            return simd_float4x4(rotation: simd_quatf(angle: s * 20 * .pi / 180, axis: Vec3(0, 1, 0)),
                                 translation: Vec3(s, 1.2, 3))
        }
        return CameraPath(times: times, transforms: transforms)
    }

    func info(_ orientation: String = "landscapeRight") -> CameraInfo {
        CameraInfo(fx: 1450, fy: 1440, cx: 960, cy: 540, width: 1920, height: 1080, videoStart: -0.25, orientation: orientation)
    }

    @Test func interpolatesBetweenRecordedFrames() {
        let p = path()
        let mid = p.interpolated(at: 1.0 + 1.0 / 60)!       // halfway between two 30 fps samples
        #expect(abs(mid.translation.x - (0.5 + 1.0 / 120)) < 1e-4)
        #expect(close(p.interpolated(at: -5)!.translation, Vec3(0, 1.2, 3)))
        #expect(close(p.interpolated(at: 99)!.translation, Vec3(1, 1.2, 3)))
    }

    @Test func followsTheTakeFrameForFrame() throws {
        let take = ExportTests().sampleTake()
        let cam = try #require(ShotCamera.build(name: "Cam A", path: path(), info: info(), clock: .identity,
                                               calibration: .uncalibrated("A"), take: take))
        #expect(cam.frameCount == take.frames.count)
        #expect(cam.fps == take.fps)
        // Frame 60 is one second in: half the move, 10° of the turn, lifted by the floor snap.
        let p = cam.positions[60], f = cam.forwards[60], u = cam.ups[60]
        #expect(close(Vec3(p[0], p[1], p[2]), Vec3(0.5, 1.2 + take.floorShift, 3), 1e-3))
        let turn = simd_quatf(angle: 10 * .pi / 180, axis: Vec3(0, 1, 0))
        #expect(close(Vec3(f[0], f[1], f[2]), turn.act(Vec3(0, 0, -1)), 1e-3))
        #expect(close(Vec3(u[0], u[1], u[2]), Vec3(0, 1, 0), 1e-3))
        // Lens: the phone's horizontal field of view on a 36 mm filmback.
        #expect(abs(cam.focalLengthMM - 1450 * 36 / 1920) < 1e-3)
        #expect(abs(cam.sensorHeightMM - 36 * 1080 / 1920) < 1e-3)
        #expect(abs(cam.videoOffsetSeconds - 0.25) < 1e-9)
        #expect(abs(cam.travel - 1) < 0.01)
        // Reference points are the solved body's own positions.
        let pelvis = try #require(cam.reference.first { $0.chain.last == "pelvis" })
        #expect(pelvis.chain == ["root", "pelvis"])
        let w = take.frames[pelvis.frames[1]].worldPositions[1]
        #expect(close(Vec3(pelvis.positions[1][0], pelvis.positions[1][1], pelvis.positions[1][2]), w))
        // Survives the trip to disk.
        #expect(try JSONDecoder().decode(ShotCamera.self, from: cam.encoded()) == cam)
    }

    @Test func portraitTurnsTheImageUpright() throws {
        let take = ExportTests().sampleTake()
        let cam = try #require(ShotCamera.build(name: "Cam A", path: path(), info: info("portrait"), clock: .identity,
                                               calibration: .uncalibrated("A"), take: take))
        #expect(cam.width == 1080 && cam.height == 1920)
        #expect(abs(cam.focalLengthMM - 1440 * 36 / 1080) < 1e-3)
        let u = cam.ups[0]
        #expect(close(Vec3(u[0], u[1], u[2]), Vec3(-1, 0, 0), 1e-3))     // the sensor's left edge is the top
    }

    @Test func aCameraThatMissedTheTakeIsRefused() {
        let take = ExportTests().sampleTake()
        let late = CameraPath(times: [1.7, 1.8, 1.9], transforms: Array(repeating: matrix_identity_float4x4, count: 3))
        #expect(ShotCamera.build(name: "Cam B", path: late, info: info(), clock: .identity,
                                 calibration: .uncalibrated("B"), take: take) == nil)
    }

    @Test func oldTakesHaveNoShotCamera() throws {
        var info = TakeInfo(name: "T", createdAt: Date(timeIntervalSince1970: 0), macStartTime: 0, devices: [])
        #expect(info.shotCameraID == nil && info.shotPlate == nil)
        info.shotCameraID = "A"
        let back = try JSONDecoder().decode(TakeInfo.self, from: JSONEncoder().encode(info))
        #expect(back.shotCameraID == "A")
    }
}
