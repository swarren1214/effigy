import Foundation
import simd

/// <Cam>.camera.json, written by the phone when a recording starts: what's needed to draw the
/// solved skeleton (or a character) exactly over that camera's video.
public struct CameraInfo: Codable, Sendable, Equatable {
    /// Pinhole intrinsics for the recorded video, in pixels (ARKit's camera.intrinsics, which
    /// describe the image in the sensor's landscape orientation — the same as the video).
    public var fx: Float
    public var fy: Float
    public var cx: Float
    public var cy: Float
    public var width: Int
    public var height: Int
    /// Device time of the video's first frame (video time 0).
    public var videoStart: Double
    /// How the phone was held: "portrait", "portraitUpsideDown", "landscapeLeft", "landscapeRight".
    public var orientation: String
    /// "vision" when the device tracked the body with Apple's Vision instead of ARKit (the
    /// selfie camera); nil = ARKit.
    public var tracker: String?
    /// True for a front (selfie) camera.
    public var front: Bool?

    public init(fx: Float, fy: Float, cx: Float, cy: Float, width: Int, height: Int, videoStart: Double, orientation: String) {
        self.fx = fx; self.fy = fy; self.cx = cx; self.cy = cy; self.width = width; self.height = height
        self.videoStart = videoStart; self.orientation = orientation
    }

    public init(intrinsics k: simd_float3x3, width: Int, height: Int, videoStart: Double, orientation: String) {
        // Column-major: k[0][0] = fx, k[1][1] = fy, k[2][0] = cx, k[2][1] = cy.
        self.init(fx: k[0][0], fy: k[1][1], cx: k[2][0], cy: k[2][1], width: width, height: height,
                  videoStart: videoStart, orientation: orientation)
    }

    /// Degrees to turn the (landscape, sensor-oriented) video clockwise so it appears upright.
    public var displayRotation: Double {
        switch orientation {
        case "portrait": return 90
        case "landscapeLeft": return 180
        case "portraitUpsideDown": return 270
        default: return 0
        }
    }

    /// OpenGL-style projection matching the video exactly (camera looks down -Z, +Y up, as in
    /// ARKit and SceneKit). Column-major.
    public func projection(near: Float = 0.05, far: Float = 100) -> simd_float4x4 {
        let w = Float(width), h = Float(height)
        return simd_float4x4(rows: [
            SIMD4(2 * fx / w, 0, 1 - 2 * cx / w, 0),
            SIMD4(0, 2 * fy / h, 2 * cy / h - 1, 0),
            SIMD4(0, 0, -(far + near) / (far - near), -2 * far * near / (far - near)),
            SIMD4(0, 0, -1, 0)
        ])
    }

    /// Pixel position (x right, y down, in the video's own orientation) of a point given in
    /// camera space. Nil behind the camera.
    public func pixel(ofCameraPoint p: Vec3) -> SIMD2<Float>? {
        guard p.z < -1e-3 else { return nil }
        return SIMD2(fx * p.x / -p.z + cx, fy * -p.y / -p.z + cy)
    }

    public static func read(_ url: URL) -> CameraInfo? {
        guard let d = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(CameraInfo.self, from: d)
    }

    public func write(to url: URL) throws {
        try JSONEncoder().encode(self).write(to: url, options: .atomic)
    }
}

extension ClockMapping {
    /// The device time that maps to a Mac time (inverse of `macTime(forDevice:)`).
    public func deviceTime(forMac t: Double) -> Double {
        (t - offset + drift * anchor) / (1 + drift)
    }
}

/// Where a camera was, over time, from its recorded skeleton frames.
public struct CameraPath: Sendable {
    public var times: [Double]
    public var transforms: [simd_float4x4]

    public init(times: [Double], transforms: [simd_float4x4]) {
        self.times = times
        self.transforms = transforms
    }

    /// A camera that never moves (a Mac webcam): its own space is its camera space.
    public static var fixed: CameraPath { CameraPath(times: [0], transforms: [matrix_identity_float4x4]) }

    public init(frames: [SkeletonFrame]) {
        times = frames.map(\.deviceTime)
        transforms = frames.map(\.cameraTransform)
    }

    /// The camera's ARKit-world transform nearest to device time t.
    public func transform(at t: Double) -> simd_float4x4? {
        guard !times.isEmpty else { return nil }
        var lo = 0, hi = times.count - 1
        while lo < hi {
            let mid = (lo + hi) / 2
            if times[mid] < t { lo = mid + 1 } else { hi = mid }
        }
        if lo > 0, abs(times[lo - 1] - t) < abs(times[lo] - t) { lo -= 1 }
        return transforms[lo]
    }
}
