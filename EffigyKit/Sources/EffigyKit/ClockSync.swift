import Foundation

/// Maps one device's clock (ARKit frame timestamps = seconds of device uptime) onto the Mac's
/// clock, from ping/pong round trips.
///
/// Each sample: the Mac sends at `macSend`, the device stamps `deviceTime` on receipt, the Mac
/// receives the reply at `macReceive`. Assuming a symmetric path, the device time corresponds to
/// the midpoint of the round trip. Samples with the shortest round trips are the least delayed,
/// so the estimator fits offset + drift through the best quarter of a sliding window.
public struct ClockSync: Sendable {
    public struct Sample: Sendable {
        public var macSend: Double
        public var deviceTime: Double
        public var macReceive: Double
        public var rtt: Double { macReceive - macSend }
        public var macMid: Double { (macSend + macReceive) / 2 }
        public init(macSend: Double, deviceTime: Double, macReceive: Double) {
            self.macSend = macSend; self.deviceTime = deviceTime; self.macReceive = macReceive
        }
    }

    private var samples: [Sample] = []
    private let window = 60
    /// mac = deviceTime + offset + drift * (deviceTime - anchor)
    public private(set) var offset: Double = 0
    public private(set) var drift: Double = 0
    public private(set) var anchorTime: Double = 0
    public private(set) var isSynced = false
    /// Estimated uncertainty of the mapping (seconds): half the best round trip plus fit residual.
    public private(set) var uncertainty: Double = .infinity

    public init() {}

    public mutating func add(_ s: Sample) {
        guard s.rtt >= 0, s.rtt < 0.5 else { return }
        samples.append(s)
        if samples.count > window { samples.removeFirst(samples.count - window) }
        refit()
    }

    private mutating func refit() {
        let best = samples.sorted { $0.rtt < $1.rtt }.prefix(max(3, samples.count / 4))
        guard !best.isEmpty else { return }
        anchorTime = best.map(\.deviceTime).reduce(0, +) / Double(best.count)
        let xs = best.map { $0.deviceTime - anchorTime }
        let ys = best.map { $0.macMid - $0.deviceTime }
        let n = Double(best.count)
        let mx = xs.reduce(0, +) / n, my = ys.reduce(0, +) / n
        let sxx = zip(xs, xs).map { ($0 - mx) * ($1 - mx) }.reduce(0, +)
        let sxy = zip(xs, ys).map { ($0 - mx) * ($1 - my) }.reduce(0, +)
        // Drift needs ~20 s of spread to mean anything; until then assume none.
        let spread = (xs.max() ?? 0) - (xs.min() ?? 0)
        drift = (sxx > 0 && spread > 20) ? max(-1e-4, min(1e-4, sxy / sxx)) : 0
        offset = my - drift * mx
        let residuals = zip(xs, ys).map { abs($1 - (offset + drift * $0)) }
        uncertainty = (best.map(\.rtt).min() ?? 0) / 2 + (residuals.max() ?? 0)
        isSynced = samples.count >= 5
    }

    /// Converts a device timestamp to Mac time.
    public func macTime(forDevice t: Double) -> Double {
        t + offset + drift * (t - anchorTime)
    }
}

/// The Mac's monotonic clock in seconds (same timebase on every call, unaffected by wall-clock changes).
public func monotonicNow() -> Double {
    Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) / 1e9
}
