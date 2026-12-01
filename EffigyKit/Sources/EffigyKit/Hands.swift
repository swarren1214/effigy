import Foundation
import simd

/// How far each finger is curled, 0 = straight, 1 = fist. Index 0 thumb … 4 pinky.
public struct FingerCurls: Codable, Sendable, Equatable {
    public var left: [Float]
    public var right: [Float]
    /// Per-segment bends (15, radians, digit × 3 + segment) and spreads (5, radians) from
    /// multi-camera hand solving; nil when only curls are known. NaN = segment not seen.
    public var leftBends: [Float]?
    public var rightBends: [Float]?
    public var leftSpreads: [Float]?
    public var rightSpreads: [Float]?

    public init(left: [Float], right: [Float]) {
        self.left = left; self.right = right
    }

    /// A loose, natural hand: what Effigy shows when no camera saw the hands.
    public static let relaxedValue: Float = 0.25
    public static let relaxed = FingerCurls(left: Array(repeating: relaxedValue, count: 5),
                                            right: Array(repeating: relaxedValue, count: 5))

    /// A measured bend for one segment, when known.
    public func bend(_ side: FingerRef.Side, _ digit: Int, _ segment: Int) -> Float? {
        guard let b = side == .left ? leftBends : rightBends, digit * 3 + segment < b.count else { return nil }
        let v = b[digit * 3 + segment]
        return v.isNaN ? nil : v
    }

    public func spread(_ side: FingerRef.Side, _ digit: Int) -> Float? {
        guard let s = side == .left ? leftSpreads : rightSpreads, digit < s.count, !s[digit].isNaN else { return nil }
        return s[digit]
    }

    public func value(_ side: FingerRef.Side, _ digit: Int) -> Float {
        let v = side == .left ? left : right
        return digit < v.count ? v[digit] : Self.relaxedValue
    }
}

/// One hand seen by one camera at one moment (from Vision's hand pose).
public struct HandSample: Codable, Sendable, Equatable {
    /// Device clock, same as the skeleton frames.
    public var deviceTime: Double
    public var side: FingerRef.Side
    public var curls: [Float]
    /// Per finger, 0…1: how much to trust each curl (Vision's point confidence).
    public var confidence: [Float]

    public init(deviceTime: Double, side: FingerRef.Side, curls: [Float], confidence: [Float]) {
        self.deviceTime = deviceTime; self.side = side; self.curls = curls; self.confidence = confidence
    }
}

/// <Cam>.hands.json, written by the final pass next to the camera's .joints.
public struct HandsFile: Codable, Sendable {
    public var version = 1
    public var samples: [HandSample]

    public init(samples: [HandSample]) { self.samples = samples }

    public static func read(_ url: URL) -> [HandSample] {
        guard let d = try? Data(contentsOf: url), let f = try? JSONDecoder().decode(HandsFile.self, from: d) else { return [] }
        return f.samples
    }

    public func write(to url: URL) throws {
        try JSONEncoder().encode(self).write(to: url, options: .atomic)
    }
}

public enum HandCurl {
    /// Curl of one finger from its image points, base to tip (thumb: MP, IP, TIP; other
    /// fingers: MCP, PIP, DIP, TIP). A straight finger's base-to-tip distance equals the sum of
    /// its segments; a curled one's is much shorter. Points must be in a space with square
    /// pixels (scale x by the image's aspect ratio first).
    public static func curl(_ points: [SIMD2<Float>], thumb: Bool) -> Float? {
        guard points.count >= 3 else { return nil }
        var path: Float = 0
        for i in 1..<points.count { path += simd_distance(points[i], points[i - 1]) }
        guard path > 1e-4 else { return nil }
        let ratio = simd_distance(points.first!, points.last!) / path
        // A full fist brings the ratio to ~0.35 for fingers; the thumb only bends to ~0.65.
        let range: Float = thumb ? 0.35 : 0.65
        return min(1, max(0, (1 - ratio) / range))
    }

    /// Resamples hand samples from several cameras onto output frames (Mac clock), blends
    /// cameras by confidence, fills short gaps and smooths. Frames no camera saw stay relaxed.
    /// - Parameter tracks: per camera, samples with their Mac-clock times.
    public static func resample(_ tracks: [[(time: Double, sample: HandSample)]], start: Double, fps: Double,
                                count: Int) -> [FingerCurls] {
        guard count > 0 else { return [] }
        let window = 0.6 / fps + 0.02
        // values[side][digit][frame], NaN where nothing was seen.
        var values: [[[Float]]] = Array(repeating: Array(repeating: Array(repeating: .nan, count: count), count: 5), count: 2)
        for (s, side) in [FingerRef.Side.left, .right].enumerated() {
            let perTrack = tracks.map { $0.filter { $0.sample.side == side }.sorted { $0.time < $1.time } }
            var cursors = Array(repeating: 0, count: perTrack.count)
            for f in 0..<count {
                let t = start + Double(f) / fps
                var sum = Array(repeating: Float(0), count: 5), weight = Array(repeating: Float(0), count: 5)
                for (k, samples) in perTrack.enumerated() where !samples.isEmpty {
                    while cursors[k] + 1 < samples.count && abs(samples[cursors[k] + 1].time - t) <= abs(samples[cursors[k]].time - t) {
                        cursors[k] += 1
                    }
                    let near = samples[cursors[k]]
                    guard abs(near.time - t) <= window else { continue }
                    for d in 0..<5 where d < near.sample.curls.count {
                        let w = d < near.sample.confidence.count ? near.sample.confidence[d] : 0.5
                        guard w > 0.2 else { continue }
                        sum[d] += near.sample.curls[d] * w
                        weight[d] += w
                    }
                }
                for d in 0..<5 where weight[d] > 0 { values[s][d][f] = sum[d] / weight[d] }
            }
        }
        // Fill gaps: interpolate across up to half a second, otherwise ease toward relaxed.
        let maxGap = Int(fps * 0.5)
        for s in 0..<2 {
            for d in 0..<5 {
                values[s][d] = fillGaps(values[s][d], maxGap: maxGap)
                values[s][d] = smooth(values[s][d], sigma: Float(fps) * 0.04)
            }
        }
        return (0..<count).map { f in
            FingerCurls(left: (0..<5).map { values[0][$0][f] }, right: (0..<5).map { values[1][$0][f] })
        }
    }

    static func fillGaps(_ v: [Float], maxGap: Int) -> [Float] {
        var out = v
        let relaxed = FingerCurls.relaxedValue
        var i = 0
        while i < out.count {
            guard out[i].isNaN else { i += 1; continue }
            var j = i
            while j < out.count && out[j].isNaN { j += 1 }
            let before = i > 0 ? out[i - 1] : nil
            let after = j < out.count ? out[j] : nil
            let gap = j - i
            for k in i..<j {
                if let a = before, let b = after, gap <= maxGap {
                    let w = Float(k - i + 1) / Float(gap + 1)
                    out[k] = a + (b - a) * w
                } else {
                    // Long gap or an end: ease from the known value toward relaxed over ~10 frames.
                    let fromStart = Float(k - i + 1), fromEnd = Float(j - k)
                    if let a = before, fromStart < fromEnd || after == nil {
                        out[k] = relaxed + (a - relaxed) * max(0, 1 - fromStart / 10)
                    } else if let b = after {
                        out[k] = relaxed + (b - relaxed) * max(0, 1 - fromEnd / 10)
                    } else {
                        out[k] = relaxed
                    }
                }
            }
            i = j
        }
        return out
    }

    static func smooth(_ v: [Float], sigma: Float) -> [Float] {
        guard sigma > 0.5, v.count > 2 else { return v }
        let r = Int((sigma * 3).rounded(.up))
        let kernel = (-r...r).map { exp(-Float($0 * $0) / (2 * sigma * sigma)) }
        return v.indices.map { i in
            var s: Float = 0, w: Float = 0
            for (k, o) in (-r...r).enumerated() {
                let j = min(v.count - 1, max(0, i + o))
                s += v[j] * kernel[k]; w += kernel[k]
            }
            return s / w
        }
    }
}
