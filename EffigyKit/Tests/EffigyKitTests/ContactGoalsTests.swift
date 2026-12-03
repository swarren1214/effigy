import Foundation
import simd
import Testing
@testable import EffigyKit

@Suite struct ContactGoalsTests {
    @Test func goalsFollowTheSolvedBodyFrameForFrame() throws {
        let take = ExportTests().sampleTake()
        let goals = try #require(ContactGoals.build(take: take, mode: .positions))
        #expect(goals.frameCount == take.frames.count)
        #expect(goals.footLeft.count == goals.frameCount && goals.handRight.count == goals.frameCount)
        #expect(goals.fps == take.fps)
        let pelvis = try #require(EffigySkeleton.index(of: "pelvis")), foot = try #require(EffigySkeleton.index(of: "foot_r"))
        let k = 77
        #expect(goals.pelvis[k] == [take.frames[k].worldPositions[pelvis].x, take.frames[k].worldPositions[pelvis].y, take.frames[k].worldPositions[pelvis].z])
        #expect(goals.footRight[k][1] == take.frames[k].worldPositions[foot].y)
        // A leg is a leg: somewhere between half a metre and a bit over one.
        #expect(goals.legLength > 0.5 && goals.legLength < 1.2)
        #expect(goals.footLeftSpans == take.contacts.left.map { [$0.lowerBound, $0.upperBound] })
        #expect(!goals.reference.isEmpty)
        // It reaches the importer as JSON with the names the importer reads.
        let json = try #require(JSONSerialization.jsonObject(with: try goals.encoded()) as? [String: Any])
        for key in ["pelvis", "footLeft", "footRight", "handLeft", "handRight", "handLeftSpans", "handRightSpans", "fps", "reference"] {
            #expect(json[key] != nil, "missing \(key)")
        }
        #expect(json["mode"] as? String == "positions")
    }

    /// 2 s at 60 fps: a hand that stays on a wall while the body walks past it is a contact.
    @Test func aHandThatStaysPutWhileTheBodyMovesIsHeld() {
        let n = 120
        let pelvis = (0..<n).map { Vec3(Float($0) * 0.005, 0.95, 0) }                 // walks 0.6 m
        var hand = (0..<n).map { Vec3(Float($0) * 0.005 + 0.3, 1.2, 0.2) }            // travels with the body…
        for k in 30...90 { hand[k] = Vec3(0.45, 1.3, 0.3) }                           // …except while on the wall
        let spans = ContactGoals.handSpans(hand: hand, pelvis: pelvis, fps: 60)
        #expect(spans.count == 1)
        #expect(spans.first.map { $0.lowerBound >= 29 && $0.lowerBound <= 31 && $0.upperBound == 90 } == true)
    }

    @Test func aStillHandBesideAStillBodyIsLeftToThePose() {
        let n = 120
        let pelvis = Array(repeating: Vec3(0, 0.95, 0), count: n)
        let hand = Array(repeating: Vec3(0.3, 0.8, 0), count: n)
        #expect(ContactGoals.handSpans(hand: hand, pelvis: pelvis, fps: 60).isEmpty)
        // On the floor it counts even when the body is still (kneeling, pushing up).
        let low = Array(repeating: Vec3(0.3, 0.05, 0.4), count: n)
        #expect(ContactGoals.handSpans(hand: low, pelvis: pelvis, fps: 60) == [0...119])
        // A brief pause isn't a contact.
        var brief = (0..<n).map { Vec3(Float($0) * 0.01, 1.2, 0) }
        for k in 50...60 { brief[k] = brief[50] }
        let walking = (0..<n).map { Vec3(Float($0) * 0.01, 0.95, 0) }
        #expect(ContactGoals.handSpans(hand: brief, pelvis: walking, fps: 60).isEmpty)
    }
}
