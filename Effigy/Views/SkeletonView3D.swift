import EffigyKit
import simd
import SwiftUI

/// A small perspective view of the Effigy skeleton on a floor grid. Drag to orbit.
struct SkeletonView3D: View {
    var positions: [Vec3]?
    /// Bone indices of feet currently planted (drawn green).
    var planted: Set<Int>
    var path: [Vec3] = []

    @State private var yaw: Float = 0.6
    @State private var dragStart: Float?

    var body: some View {
        Canvas { ctx, size in
            let centre: Vec3 = {
                guard let p = positions, p.count > 1 else { return Vec3(0, 0.9, 0) }
                return Vec3(p[1].x, 0.9, p[1].z)
            }()
            let camDist: Float = 4.2
            let pitch: Float = 0.25
            let rot = simd_quatf(angle: pitch, axis: Vec3(1, 0, 0)) * simd_quatf(angle: -yaw, axis: Vec3(0, 1, 0))
            func project(_ w: Vec3) -> CGPoint? {
                let v = rot.act(w - centre) + Vec3(0, 0, -camDist)
                guard v.z < -0.1 else { return nil }
                let f = Float(min(size.width, size.height)) * 1.4
                return CGPoint(x: CGFloat(Float(size.width) / 2 + v.x / -v.z * f),
                               y: CGFloat(Float(size.height) / 2 - v.y / -v.z * f))
            }
            // Floor grid around the performer.
            var grid = Path()
            let gx = (centre.x * 2).rounded() / 2, gz = (centre.z * 2).rounded() / 2
            for i in -4...4 {
                let o = Float(i) * 0.5
                if let a = project(Vec3(gx + o, 0, gz - 2)), let b = project(Vec3(gx + o, 0, gz + 2)) { grid.move(to: a); grid.addLine(to: b) }
                if let a = project(Vec3(gx - 2, 0, gz + o)), let b = project(Vec3(gx + 2, 0, gz + o)) { grid.move(to: a); grid.addLine(to: b) }
            }
            ctx.stroke(grid, with: .color(.white.opacity(0.08)), lineWidth: 1)

            if path.count > 1 {
                var p = Path()
                for (i, w) in path.enumerated() {
                    guard let s = project(Vec3(w.x, 0, w.z)) else { continue }
                    if i == 0 { p.move(to: s) } else { p.addLine(to: s) }
                }
                ctx.stroke(p, with: .color(.blue.opacity(0.7)), lineWidth: 2)
            }

            guard let pos = positions, pos.count == EffigySkeleton.bones.count else { return }
            var bones = Path()
            for (i, b) in EffigySkeleton.bones.enumerated() {
                guard let p = b.parent, p != 0, let a = project(pos[p]), let c = project(pos[i]) else { continue }
                bones.move(to: a)
                bones.addLine(to: c)
            }
            // Head as a short segment above the neck.
            if let headIdx = EffigySkeleton.index(of: "head"), let a = project(pos[headIdx]),
               let c = project(pos[headIdx] + Vec3(0, 0.18, 0)) {
                bones.move(to: a)
                bones.addLine(to: c)
            }
            ctx.stroke(bones, with: .color(.white), style: StrokeStyle(lineWidth: 3.5, lineCap: .round, lineJoin: .round))
            for i in 1..<pos.count {
                guard let s = project(pos[i]) else { continue }
                let r: CGFloat = planted.contains(i) ? 5 : 2.5
                ctx.fill(Path(ellipseIn: CGRect(x: s.x - r, y: s.y - r, width: 2 * r, height: 2 * r)),
                         with: .color(planted.contains(i) ? .green : .white.opacity(0.8)))
            }
        }
        .background(Color(white: 0.08))
        .clipShape(RoundedRectangle(cornerRadius: 14))
        .gesture(DragGesture().onChanged { v in
            if dragStart == nil { dragStart = yaw }
            yaw = (dragStart ?? 0) + Float(v.translation.width) * 0.01
        }.onEnded { _ in dragStart = nil })
        .accessibilityLabel("Skeleton preview. Drag to turn.")
    }
}
