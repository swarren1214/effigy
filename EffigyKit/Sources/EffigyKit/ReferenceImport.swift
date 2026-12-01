import Foundation
import simd

/// How a take compares with a reference capture of the same performance (a suit, another
/// system's export).
public struct ReferenceComparison: Codable, Sendable, Equatable {
    public var source: String
    /// Mean joint position error after aligning the two (cm).
    public var meanErrorCM: Float
    public var jointErrorCM: [String: Float]
    /// Seconds the reference was shifted to line up in time.
    public var timeOffset: Double
    public var framesCompared: Int
}

/// Reads a BVH file into joint positions over time and compares it with a take.
public enum ReferenceImport {
    public enum ImportError: LocalizedError {
        case unreadable, noMotion, tooFewJoints
        public var errorDescription: String? {
            switch self {
            case .unreadable: return "That file isn't a BVH file Effigy can read."
            case .noMotion: return "The BVH file has no motion frames."
            case .tooFewJoints: return "Couldn't match enough of its joints to Effigy's (hips, knees, ankles, shoulders, elbows, wrists)."
            }
        }
    }

    struct Joint {
        var name: String
        var parent: Int?
        var offset: Vec3
        var channels: [String]
        var channelStart: Int
    }

    /// Positions (metres, Y up) per frame per Effigy joint the file has, and its frame time.
    public struct Motion: Sendable {
        public var frameTime: Double
        public var frames: [[TrackedJoint: Vec3]]
    }

    /// Common BVH joint names → the Effigy joint they correspond to.
    static let names: [String: TrackedJoint] = {
        var m: [String: TrackedJoint] = [:]
        func add(_ j: TrackedJoint, _ ns: String...) { for n in ns { m[n.lowercased()] = j } }
        add(.hips, "hips", "pelvis", "root")
        add(.leftUpLeg, "leftupleg", "leftthigh", "thigh_l", "lefthip", "l_hip")
        add(.leftLeg, "leftleg", "leftshin", "calf_l", "leftknee", "l_knee")
        add(.leftFoot, "leftfoot", "foot_l", "leftankle", "l_ankle")
        add(.rightUpLeg, "rightupleg", "rightthigh", "thigh_r", "righthip", "r_hip")
        add(.rightLeg, "rightleg", "rightshin", "calf_r", "rightknee", "r_knee")
        add(.rightFoot, "rightfoot", "foot_r", "rightankle", "r_ankle")
        add(.leftArm, "leftarm", "upperarm_l", "leftshoulder2", "l_shoulder")
        add(.leftForearm, "leftforearm", "lowerarm_l", "leftelbow", "l_elbow")
        add(.leftHand, "lefthand", "hand_l", "leftwrist", "l_wrist")
        add(.rightArm, "rightarm", "upperarm_r", "rightshoulder2", "r_shoulder")
        add(.rightForearm, "rightforearm", "lowerarm_r", "rightelbow", "r_elbow")
        add(.rightHand, "righthand", "hand_r", "rightwrist", "r_wrist")
        add(.head, "head")
        add(.neck1, "neck", "neck_01", "neck1")
        return m
    }()

    public static func read(_ url: URL) throws -> Motion {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { throw ImportError.unreadable }
        let tokens = text.split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "\n" || $0 == "\r" }).map(String.init)
        var i = 0
        func next() -> String? { guard i < tokens.count else { return nil }; defer { i += 1 }; return tokens[i] }
        guard next()?.uppercased() == "HIERARCHY" else { throw ImportError.unreadable }
        var joints: [Joint] = []
        var stack: [Int] = []
        var channelCount = 0
        var pendingName: String?
        var inEndSite = false
        while let t = next() {
            switch t.uppercased() {
            case "ROOT", "JOINT":
                pendingName = next()
            case "END":
                _ = next()     // "Site"
                inEndSite = true
            case "{":
                if inEndSite { stack.append(-1) } else {
                    joints.append(Joint(name: pendingName ?? "joint\(joints.count)", parent: stack.last(where: { $0 >= 0 }),
                                        offset: .zero, channels: [], channelStart: channelCount))
                    stack.append(joints.count - 1)
                }
            case "}":
                if stack.popLast() == -1 { inEndSite = false }
            case "OFFSET":
                let v = Vec3(Float(next() ?? "") ?? 0, Float(next() ?? "") ?? 0, Float(next() ?? "") ?? 0)
                if let top = stack.last, top >= 0, !inEndSite { joints[top].offset = v }
            case "CHANNELS":
                let n = Int(next() ?? "") ?? 0
                var ch: [String] = []
                for _ in 0..<n { ch.append(next() ?? "") }
                if let top = stack.last, top >= 0 {
                    joints[top].channels = ch
                    joints[top].channelStart = channelCount
                    channelCount += n
                }
            case "MOTION":
                break
            case "FRAMES:":
                guard let n = Int(next() ?? ""), n > 0 else { throw ImportError.noMotion }
                _ = next(); _ = next()          // "Frame" "Time:"
                let frameTime = Double(next() ?? "") ?? (1.0 / 30)
                var frames: [[TrackedJoint: Vec3]] = []
                frames.reserveCapacity(n)
                for _ in 0..<n {
                    var values = [Float](repeating: 0, count: channelCount)
                    for c in 0..<channelCount { values[c] = Float(next() ?? "") ?? 0 }
                    frames.append(positions(joints, values))
                }
                return normalise(Motion(frameTime: frameTime, frames: frames))
            default:
                break
            }
        }
        throw ImportError.noMotion
    }

    static func positions(_ joints: [Joint], _ v: [Float]) -> [TrackedJoint: Vec3] {
        var world = [simd_float4x4](repeating: matrix_identity_float4x4, count: joints.count)
        var out: [TrackedJoint: Vec3] = [:]
        for (k, j) in joints.enumerated() {
            var t = j.offset
            var r = simd_quatf(ix: 0, iy: 0, iz: 0, r: 1)
            for (c, name) in j.channels.enumerated() {
                let value = v[j.channelStart + c]
                switch name.lowercased() {
                case "xposition": t.x = value
                case "yposition": t.y = value
                case "zposition": t.z = value
                case "xrotation": r = r * simd_quatf(angle: value * .pi / 180, axis: Vec3(1, 0, 0))
                case "yrotation": r = r * simd_quatf(angle: value * .pi / 180, axis: Vec3(0, 1, 0))
                case "zrotation": r = r * simd_quatf(angle: value * .pi / 180, axis: Vec3(0, 0, 1))
                default: break
                }
            }
            let local = simd_float4x4(rotation: r, translation: t)
            world[k] = j.parent.map { world[$0] * local } ?? local
            if let tj = names[j.name.lowercased()] ?? names[j.name.lowercased().replacingOccurrences(of: "mixamorig:", with: "")] {
                out[tj] = world[k].translation
            }
        }
        return out
    }

    /// Converts centimetres to metres when the file is clearly in centimetres.
    static func normalise(_ m: Motion) -> Motion {
        let hipsY = m.frames.compactMap { $0[.hips]?.y }.median() ?? 1
        guard hipsY > 10 else { return m }
        return Motion(frameTime: m.frameTime, frames: m.frames.map { $0.mapValues { $0 * 0.01 } })
    }

    /// Lines the reference up with the take in time (by matching overall joint speed) and in
    /// space (best rigid fit over every frame), then measures joint position error.
    public static func compare(_ ref: Motion, source: String, poses: [Pose], fps: Double) -> ReferenceComparison? {
        guard !ref.frames.isEmpty, poses.count > 10 else { return nil }
        let joints = TrackedJoint.allCases.filter { j in ref.frames.first?[j] != nil }
        guard joints.count >= 6 else { return nil }
        // Resample the reference to the take's frame rate.
        let refDuration = Double(ref.frames.count) * ref.frameTime
        let n = Int(refDuration * fps)
        let resampled: [[TrackedJoint: Vec3]] = (0..<n).map { k in
            let idx = min(ref.frames.count - 1, Int(Double(k) / fps / ref.frameTime))
            return ref.frames[idx]
        }
        func speed(_ a: [TrackedJoint: Vec3]?, _ b: [TrackedJoint: Vec3]?) -> Float {
            guard let a, let b else { return 0 }
            return joints.reduce(0) { s, j in s + simd_distance(a[j] ?? .zero, b[j] ?? .zero) }
        }
        let ourSpeed = (1..<poses.count).map { k in joints.reduce(Float(0)) { $0 + simd_distance(poses[k][$1], poses[k - 1][$1]) } }
        let refSpeed = (1..<max(2, resampled.count)).map { k in speed(k < resampled.count ? resampled[k] : nil, resampled[safeIndex: k - 1]) }
        // Best lag within ±5 s.
        let maxLag = Int(5 * fps)
        var bestLag = 0, bestScore = -Float.infinity
        for lag in -maxLag...maxLag {
            var s: Float = 0, c = 0
            for k in ourSpeed.indices {
                let r = k + lag
                guard r >= 0, r < refSpeed.count else { continue }
                s += ourSpeed[k] * refSpeed[r]; c += 1
            }
            if c > ourSpeed.count / 3, s / Float(c) > bestScore { bestScore = s / Float(c); bestLag = lag }
        }
        // Rigid fit over all matched frames.
        var from: [Vec3] = [], to: [Vec3] = []
        var pairs: [(Int, Int)] = []
        for k in poses.indices {
            let r = k + bestLag
            guard r >= 0, r < resampled.count else { continue }
            pairs.append((k, r))
            for j in joints { if let q = resampled[r][j] { from.append(q); to.append(poses[k][j]) } }
        }
        guard from.count >= 3, let fit = RigidFit.fit(from: from, to: to) else { return nil }
        var perJoint: [String: [Float]] = [:]
        var all: [Float] = []
        for (k, r) in pairs {
            for j in joints {
                guard let q = resampled[r][j] else { continue }
                let e = simd_distance(fit.apply(q), poses[k][j]) * 100
                perJoint[j.rawValue, default: []].append(e)
                all.append(e)
            }
        }
        guard !all.isEmpty else { return nil }
        return ReferenceComparison(source: source, meanErrorCM: all.reduce(0, +) / Float(all.count),
                                   jointErrorCM: perJoint.mapValues { $0.reduce(0, +) / Float($0.count) },
                                   timeOffset: Double(bestLag) / fps, framesCompared: pairs.count)
    }
}

extension Array {
    subscript(safeIndex i: Int) -> Element? { indices.contains(i) ? self[i] : nil }
}
