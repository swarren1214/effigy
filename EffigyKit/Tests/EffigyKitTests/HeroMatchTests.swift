import Foundation
import simd
import Testing
@testable import EffigyKit

@Suite struct HeroMatchTests {
    /// A take whose poses are the synthetic scene's true body, moved by `offset`.
    func take(_ scene: Synthetic.Scene, offset: Vec3 = .zero, floorShift: Float = 0) -> ProcessedTake {
        let poses: [Pose] = scene.truth.map { points in
            var p = Pose.empty
            for b in BodyPoint.allCases {
                guard let j = b.joint else { continue }
                p[j] = points[b.rawValue] + offset + Vec3(0, floorShift, 0)
                p.tracked[j.index] = true
            }
            return p
        }
        var t = ProcessedTake(fps: scene.fps, poses: poses, frames: [], rest: RestSkeleton(offsets: [], pelvisHeight: 1),
                              contacts: FootContacts(left: [], right: []),
                              quality: QualityReport(boneStretchCM: 0, footSlideCMPerSecond: 0, swapsDropped: 0),
                              coverage: [:], startMacTime: scene.start)
        t.floorShift = floorShift
        return t
    }

    @Test func aTrueSolvePasses() throws {
        let scene = Synthetic.scene(cameras: 2, noisePX: 1)
        let match = try #require(HeroCheck.measure(take: take(scene), camera: scene.tracks[0], name: "Cam A"))
        #expect(match.pass)
        #expect(match.medianPX < 3)
        #expect(match.measuredFrames == scene.truth.count && match.totalFrames == scene.truth.count)
        #expect(match.framesOver == 0)
        #expect(match.perFrame.count == scene.truth.count)
    }

    @Test func aBodyTenCentimetresOffFails() throws {
        let scene = Synthetic.scene(cameras: 2, noisePX: 1)
        let match = try #require(HeroCheck.measure(take: take(scene, offset: Vec3(0.1, 0, 0)), camera: scene.tracks[0], name: "Cam A"))
        #expect(!match.pass)
        #expect(match.medianPX > 20)
        #expect(match.framesOver == match.measuredFrames)
    }

    @Test func floorSnapDoesNotCountAsAnError() throws {
        let scene = Synthetic.scene(cameras: 2, noisePX: 1)
        let match = try #require(HeroCheck.measure(take: take(scene, floorShift: 0.2), camera: scene.tracks[0], name: "Cam A"))
        #expect(match.pass && match.medianPX < 3)
    }

    @Test func noVideoPointsMeansNoCheck() {
        let scene = Synthetic.scene(cameras: 2)
        var blind = scene.tracks[0]
        blind.keypoints = []
        #expect(HeroCheck.measure(take: take(scene), camera: blind, name: "Cam A") == nil)
    }

    @Test func oldAccuracyReportsStillDecode() throws {
        let old = #"{"method":"fused","cameras":1,"cameraPX":{},"jointPX":{},"boneSteadinessCM":0.2,"footSlideCMPerSecond":0.5,"measuredShare":0}"#
        let report = try JSONDecoder().decode(AccuracyReport.self, from: Data(old.utf8))
        #expect(report.hero == nil)
    }
}
