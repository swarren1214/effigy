import Foundation
import simd
import CoreGraphics

/// Per-device placement in the shared space. The shared space is the floor marker's frame:
/// origin at the marker's centre, Y up (the floor normal), X and Z along the marker's edges.
public struct DeviceCalibration: Codable, Sendable {
    public var deviceID: String
    /// Maps the device's ARKit world coordinates into the shared space.
    public var worldToShared: simd_float4x4
    /// When the marker was last seen, and how far (cm) its readings wandered while measured.
    public var markerSeenAt: Date?
    public var markerJitterCM: Float
    /// Residual after walk refinement (cm), nil until a walk has been fitted.
    public var walkFitCM: Float?
    /// Lens refinements from body calibration (Phase D): focal-length multiplier and radial
    /// distortion. Nil until refined.
    public var focalScale: Float?
    public var k1: Float?
    public var k2: Float?
    /// Median reprojection error after body calibration (pixels).
    public var reprojectionPX: Float?

    public init(deviceID: String, worldToShared: simd_float4x4, markerSeenAt: Date?, markerJitterCM: Float, walkFitCM: Float?) {
        self.deviceID = deviceID
        self.worldToShared = worldToShared
        self.markerSeenAt = markerSeenAt
        self.markerJitterCM = markerJitterCM
        self.walkFitCM = walkFitCM
    }

    public static func uncalibrated(_ id: String) -> DeviceCalibration {
        DeviceCalibration(deviceID: id, worldToShared: matrix_identity_float4x4, markerSeenAt: nil, markerJitterCM: 0, walkFitCM: nil)
    }
}

extension DeviceCalibration {
    enum CodingKeys: String, CodingKey { case deviceID, worldToShared, markerSeenAt, markerJitterCM, walkFitCM, focalScale, k1, k2, reprojectionPX }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        deviceID = try c.decode(String.self, forKey: .deviceID)
        worldToShared = matrixFromFloats(try c.decode([Float].self, forKey: .worldToShared))
        markerSeenAt = try c.decodeIfPresent(Date.self, forKey: .markerSeenAt)
        markerJitterCM = try c.decode(Float.self, forKey: .markerJitterCM)
        walkFitCM = try c.decodeIfPresent(Float.self, forKey: .walkFitCM)
        focalScale = try c.decodeIfPresent(Float.self, forKey: .focalScale)
        k1 = try c.decodeIfPresent(Float.self, forKey: .k1)
        k2 = try c.decodeIfPresent(Float.self, forKey: .k2)
        reprojectionPX = try c.decodeIfPresent(Float.self, forKey: .reprojectionPX)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(deviceID, forKey: .deviceID)
        try c.encode(floats(of: worldToShared), forKey: .worldToShared)
        try c.encodeIfPresent(markerSeenAt, forKey: .markerSeenAt)
        try c.encode(markerJitterCM, forKey: .markerJitterCM)
        try c.encodeIfPresent(walkFitCM, forKey: .walkFitCM)
        try c.encodeIfPresent(focalScale, forKey: .focalScale)
        try c.encodeIfPresent(k1, forKey: .k1)
        try c.encodeIfPresent(k2, forKey: .k2)
        try c.encodeIfPresent(reprojectionPX, forKey: .reprojectionPX)
    }
}

/// Column-major 16 floats ⇄ matrix, for JSON and the wire.
public func floats(of m: simd_float4x4) -> [Float] {
    [m.columns.0, m.columns.1, m.columns.2, m.columns.3].flatMap { [$0.x, $0.y, $0.z, $0.w] }
}

public func matrixFromFloats(_ f: [Float]) -> simd_float4x4 {
    guard f.count == 16 else { return matrix_identity_float4x4 }
    return simd_float4x4(SIMD4(f[0], f[1], f[2], f[3]), SIMD4(f[4], f[5], f[6], f[7]),
                         SIMD4(f[8], f[9], f[10], f[11]), SIMD4(f[12], f[13], f[14], f[15]))
}

public enum Calibration {

    /// Averages several marker sightings (ARImageAnchor transforms in device world space) and
    /// returns the transform from the device's world into the marker's frame, plus jitter (cm).
    /// ARKit's image anchor lies in its own X–Z plane with Y as the image normal (up off the floor).
    public static func fromMarker(sightings: [simd_float4x4]) -> (worldToShared: simd_float4x4, jitterCM: Float)? {
        guard !sightings.isEmpty else { return nil }
        let positions = sightings.map(\.translation)
        let centre = positions.componentMedian()!
        // Average the in-plane heading (marker +X axis) and use gravity-aligned up.
        var heading = Vec3.zero
        for m in sightings { heading += m.transformDirection(Vec3(1, 0, 0)) }
        heading.y = 0
        guard heading.length > 1e-3 else { return nil }
        let x = heading.normalized
        let y = Vec3(0, 1, 0)
        let z = simd_cross(x, y)
        let markerToWorld = simd_float4x4(
            SIMD4<Float>(x, 0), SIMD4<Float>(y, 0), SIMD4<Float>(z, 0), SIMD4<Float>(centre, 1)
        )
        let jitter = positions.map { simd_distance($0, centre) }.median() ?? 0
        return (markerToWorld.rigidInverse, jitter * 100)
    }

    /// Walk refinement: finds the yaw + horizontal shift that best overlays `moving`'s hip path on
    /// `reference`'s (both already in shared space, same timestamps). Returns the correction to
    /// pre-multiply onto the moving device's worldToShared, and the RMS residual in cm.
    public static func fitYawTranslation(reference: [Vec3], moving: [Vec3]) -> (correction: simd_float4x4, rmsCM: Float)? {
        let n = min(reference.count, moving.count)
        guard n >= 30 else { return nil }
        let a = reference.prefix(n).map { SIMD2<Float>($0.x, $0.z) }
        let b = moving.prefix(n).map { SIMD2<Float>($0.x, $0.z) }
        let ca = a.reduce(.zero, +) / Float(n), cb = b.reduce(.zero, +) / Float(n)
        var sxx: Float = 0, sxy: Float = 0
        for (p, q) in zip(a, b) {
            let u = q - cb, v = p - ca
            sxx += u.x * v.x + u.y * v.y
            sxy += u.x * v.y - u.y * v.x
        }
        // Rotation in the X–Z plane taking b onto a. Positive angle here rotates X toward Z.
        let theta = atan2(sxy, sxx)
        let c = cos(theta), s = sin(theta)
        func rot(_ v: SIMD2<Float>) -> SIMD2<Float> { SIMD2(c * v.x - s * v.y, s * v.x + c * v.y) }
        let t = ca - rot(cb)
        var err: Float = 0
        for (p, q) in zip(a, b) { let d = rot(q) + t - p; err += simd_length_squared(d) }
        let rms = sqrt(err / Float(n)) * 100
        // In 3D, rotating X toward Z is a rotation about -Y.
        let m = simd_float4x4.yawTranslation(yaw: -theta, translation: Vec3(t.x, 0, t.y))
        return (m, rms)
    }

    /// Dimensions of the printed marker (metres). The marker image is square.
    public static let markerSize: Float = 0.20
}

/// The floor marker: a high-contrast, asymmetric pattern ARKit tracks reliably. Generated in
/// code so the Mac (for printing) and the camera app (for detection) always use the same image.
public enum FloorMarker {
    public static let pixelSize = 1024

    public static func makeImage() -> CGImage? {
        let n = pixelSize
        guard let ctx = CGContext(data: nil, width: n, height: n, bitsPerComponent: 8, bytesPerRow: n,
                                  space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return nil }
        ctx.setFillColor(gray: 1, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: n, height: n))
        ctx.setFillColor(gray: 0, alpha: 1)
        // Thick black border.
        let b = CGFloat(n) * 0.08
        ctx.fill(CGRect(x: 0, y: 0, width: CGFloat(n), height: b))
        ctx.fill(CGRect(x: 0, y: CGFloat(n) - b, width: CGFloat(n), height: b))
        ctx.fill(CGRect(x: 0, y: 0, width: b, height: CGFloat(n)))
        ctx.fill(CGRect(x: CGFloat(n) - b, y: 0, width: b, height: CGFloat(n)))
        // A deterministic 8×8 grid of blocks (fixed seed), asymmetric so orientation is unique.
        var seed: UInt64 = 0x5EED_E1F1_6A11
        func next() -> UInt64 { seed = seed &* 6364136223846793005 &+ 1442695040888963407; return seed >> 33 }
        let inner = CGFloat(n) - 2 * b * 1.5
        let cell = inner / 8
        let origin = b * 1.5
        for r in 0..<8 {
            for c in 0..<8 where next() % 2 == 0 {
                ctx.fill(CGRect(x: origin + CGFloat(c) * cell, y: origin + CGFloat(r) * cell, width: cell, height: cell))
            }
        }
        // Orientation key: a solid block in one corner of the inner area.
        ctx.fill(CGRect(x: origin, y: origin, width: cell * 2, height: cell * 2))
        return ctx.makeImage()
    }
}
