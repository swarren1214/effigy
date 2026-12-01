import Foundation
import simd

/// A camera's lens: pinhole intrinsics plus two radial distortion terms, in pixels of the
/// recorded video (sensor orientation). Starts from ARKit's intrinsics; calibration (Phase D)
/// refines the focal length and distortion.
public struct CameraLens: Codable, Sendable, Equatable {
    public var fx: Float
    public var fy: Float
    public var cx: Float
    public var cy: Float
    public var k1: Float
    public var k2: Float
    public var width: Int
    public var height: Int

    public init(fx: Float, fy: Float, cx: Float, cy: Float, k1: Float = 0, k2: Float = 0, width: Int, height: Int) {
        self.fx = fx; self.fy = fy; self.cx = cx; self.cy = cy; self.k1 = k1; self.k2 = k2
        self.width = width; self.height = height
    }

    /// From a recording's camera info, with any calibration refinements applied.
    public init(info: CameraInfo, calibration: DeviceCalibration? = nil) {
        let s = calibration?.focalScale ?? 1
        self.init(fx: info.fx * s, fy: info.fy * s, cx: info.cx, cy: info.cy,
                  k1: calibration?.k1 ?? 0, k2: calibration?.k2 ?? 0, width: info.width, height: info.height)
    }

    /// Normalised image coordinates (x right, y down, on the plane one unit in front) of a point in
    /// camera space (camera looks down -Z, +Y up). Nil behind the camera.
    @inline(__always) public static func normalized(_ p: Vec3) -> SIMD2<Float>? {
        guard p.z < -1e-4 else { return nil }
        return SIMD2(p.x / -p.z, -p.y / -p.z)
    }

    /// Pixel of a camera-space point, with distortion.
    public func project(_ p: Vec3) -> SIMD2<Float>? {
        guard let n = Self.normalized(p) else { return nil }
        return pixel(ofNormalized: n)
    }

    public func pixel(ofNormalized n: SIMD2<Float>) -> SIMD2<Float> {
        let r2 = simd_length_squared(n)
        let d = 1 + k1 * r2 + k2 * r2 * r2
        return SIMD2(fx * n.x * d + cx, fy * n.y * d + cy)
    }

    /// The undistorted normalised coordinates of a pixel (inverts the distortion iteratively).
    public func normalized(ofPixel u: SIMD2<Float>) -> SIMD2<Float> {
        let distorted = SIMD2((u.x - cx) / fx, (u.y - cy) / fy)
        guard k1 != 0 || k2 != 0 else { return distorted }
        var n = distorted
        for _ in 0..<6 {
            let r2 = simd_length_squared(n)
            n = distorted / (1 + k1 * r2 + k2 * r2 * r2)
        }
        return n
    }
}

/// One camera at one moment: its lens and where it is.
public struct CameraSnapshot: Sendable {
    public var id: String
    public var lens: CameraLens
    /// Camera space → shared space.
    public var cameraToShared: simd_float4x4
    /// Shared space → camera space.
    public var sharedToCamera: simd_float4x4

    public init(id: String, lens: CameraLens, cameraToShared: simd_float4x4) {
        self.id = id
        self.lens = lens
        self.cameraToShared = cameraToShared
        self.sharedToCamera = cameraToShared.rigidInverse
    }

    public var position: Vec3 { cameraToShared.translation }

    public func project(_ p: Vec3) -> SIMD2<Float>? { lens.project(sharedToCamera.transformPoint(p)) }

    public func depth(of p: Vec3) -> Float { -sharedToCamera.transformPoint(p).z }
}

/// Where Vision's normalised points land in the recorded (sensor-oriented) video.
public enum SensorMapping {
    /// Vision reports points normalised to the image as it was oriented for detection, with the
    /// origin at the bottom left. The video is stored in the sensor's landscape orientation;
    /// `orientation` is how the phone was held ("portrait", "landscapeLeft", …), which decides how
    /// the image was turned for detection (portrait = turned 90° clockwise to be upright).
    public static func sensorPixel(_ n: SIMD2<Float>, orientation: String, width: Int, height: Int) -> SIMD2<Float> {
        let w = Float(width), h = Float(height)
        switch orientation {
        case "portrait":            // image turned 90° clockwise for detection
            return SIMD2((1 - n.y) * w, (1 - n.x) * h)
        case "portraitUpsideDown":  // turned 90° counter-clockwise
            return SIMD2(n.y * w, n.x * h)
        case "landscapeLeft":       // turned 180°
            return SIMD2((1 - n.x) * w, n.y * h)
        default:                    // already upright
            return SIMD2(n.x * w, (1 - n.y) * h)
        }
    }
}
