import Foundation
import simd

/// The One Euro filter (Casiez et al. 2012): heavy smoothing when a point is nearly still, light
/// smoothing when it moves fast, so idles stop jittering and swings stay sharp. Used live.
public struct OneEuroFilter: Sendable {
    public var minCutoff: Float
    public var beta: Float
    public var derivativeCutoff: Float

    private var lastValue: Vec3?
    private var lastDerivative = Vec3.zero
    private var lastTime: Double?

    public init(minCutoff: Float = 1.2, beta: Float = 0.6, derivativeCutoff: Float = 1.0) {
        self.minCutoff = minCutoff
        self.beta = beta
        self.derivativeCutoff = derivativeCutoff
    }

    private static func alpha(cutoff: Float, dt: Float) -> Float {
        let tau = 1 / (2 * .pi * cutoff)
        return 1 / (1 + tau / dt)
    }

    public mutating func filter(_ value: Vec3, time: Double) -> Vec3 {
        guard let prev = lastValue, let t0 = lastTime, time > t0 else {
            lastValue = value
            lastTime = time
            return value
        }
        let dt = Float(time - t0)
        let d = (value - prev) / dt
        let ad = Self.alpha(cutoff: derivativeCutoff, dt: dt)
        lastDerivative = ad * d + (1 - ad) * lastDerivative
        let cutoff = minCutoff + beta * lastDerivative.length
        let a = Self.alpha(cutoff: cutoff, dt: dt)
        let out = a * value + (1 - a) * prev
        lastValue = out
        lastTime = time
        return out
    }

    public mutating func reset() {
        lastValue = nil
        lastTime = nil
        lastDerivative = .zero
    }
}

/// One Euro filters for every joint of a pose.
public struct PoseFilter: Sendable {
    private var filters: [OneEuroFilter]

    public init(minCutoff: Float = 1.2, beta: Float = 0.6) {
        filters = Array(repeating: OneEuroFilter(minCutoff: minCutoff, beta: beta), count: TrackedJoint.count)
    }

    public mutating func filter(_ pose: Pose, time: Double) -> Pose {
        var out = pose
        for i in 0..<TrackedJoint.count {
            out.positions[i] = filters[i].filter(pose.positions[i], time: time)
        }
        return out
    }
}

public enum OfflineSmoothing {
    /// Zero-phase smoothing for a whole take: each frame is a Gaussian-weighted average of its
    /// neighbours on both sides, with the window narrowed where a joint moves fast so swings keep
    /// their snap. `strength` 0…1 maps to a base sigma of 0…4 frames.
    public static func smooth(_ poses: [Pose], fps: Double, strength: Float) -> [Pose] {
        guard strength > 0.01, poses.count > 2 else { return poses }
        let baseSigma = 4 * strength
        var out = poses
        for j in 0..<TrackedJoint.count {
            let xs = poses.map { $0.positions[j] }
            for i in xs.indices {
                // Local speed (m/s) from central differences.
                let a = xs[max(0, i - 1)], b = xs[min(xs.count - 1, i + 1)]
                let speed = (b - a).length * Float(fps) / 2
                let sigma = max(0.5, baseSigma / (1 + speed / 1.5))
                let radius = Int(ceil(sigma * 2.5))
                var sum = Vec3.zero
                var wsum: Float = 0
                for k in max(0, i - radius)...min(xs.count - 1, i + radius) {
                    let d = Float(k - i)
                    let w = exp(-(d * d) / (2 * sigma * sigma)) * (poses[k].tracked[j] ? 1 : 0.2)
                    sum += w * xs[k]
                    wsum += w
                }
                if wsum > 0 { out[i].positions[j] = sum / wsum }
            }
        }
        return out
    }
}
