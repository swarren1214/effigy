import EffigyKit
import simd
import SwiftUI

struct CalibrationView: View {
    @Environment(AppModel.self) private var model
    @State private var confirmReset = false

    var body: some View {
        let cal = model.calibration
        HStack(alignment: .top, spacing: Metrics.content) {
            VStack(alignment: .leading, spacing: Metrics.medium) {
                Text("Line up the cameras").font(.title2.bold())
                Text("Three steps, about a minute. Calibration is saved with the session until a camera moves.")
                    .foregroundStyle(.secondary)
                StepCard(number: 1, title: "Floor marker",
                         detail: "Lay the printed marker flat in the middle of the space. Every camera needs to see it.",
                         done: cal.markerDone, active: cal.markerActive, progress: nil,
                         actionTitle: cal.markerActive ? "Finish" : "Start") {
                    cal.markerActive ? cal.finishMarker() : cal.startMarker()
                }
                StepCard(number: 2, title: "Walk a slow loop",
                         detail: "Walk around the marker at a normal pace, keeping your whole body in view of at least two cameras.",
                         done: cal.walkDone, active: cal.walkActive, progress: cal.walkActive ? cal.progress : nil,
                         actionTitle: "Start", disabled: !cal.markerDone || model.connectedCameras.count < 2) {
                    cal.startWalk()
                }
                StepCard(number: 3, title: "Hold a T-pose",
                         detail: "Arms straight out for two seconds. Sets bone lengths for this performer.",
                         done: cal.tposeDone || model.performer != nil, active: cal.tposeActive,
                         progress: cal.tposeActive ? cal.progress : nil, actionTitle: "Start",
                         disabled: model.connectedCameras.isEmpty) {
                    cal.startTPose()
                }
                if let msg = cal.message {
                    StatusLine(kind: cal.messageKind, text: msg)
                        .padding(.horizontal, Metrics.xSmall)
                }
                if model.connectedCameras.isEmpty {
                    StatusLine(kind: .warning, text: "Connect your cameras before calibrating.")
                } else if model.connectedCameras.count < 2 {
                    StatusLine(kind: .info, text: "The walk step needs two or more cameras. With one camera, do steps 1 and 3.")
                }
                Spacer()
                HStack {
                    Button("Print Floor Marker…", systemImage: "printer") { cal.printMarker() }
                        .help("Print the 20 cm marker. Check it measures exactly 20 cm after printing.")
                    Spacer()
                    Button("Start Over…") { confirmReset = true }
                }
            }
            .frame(width: 320)
            .confirmationDialog("Start calibration over?", isPresented: $confirmReset) {
                Button("Start Over", role: .destructive) { cal.reset() }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("The current calibration stays in use until you finish the new one.")
            }

            VStack(spacing: Metrics.content) {
                RoomMap()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                Table(cal.rows) {
                    TableColumn("Camera") { row in
                        HStack {
                            Circle().fill(color(row.id)).frame(width: 8, height: 8)
                            Text(name(row.id))
                        }
                    }
                    TableColumn("Marker") { row in
                        Text(row.done ? "Seen" : (row.sightings > 0 ? "\(row.sightings) sightings" : "—"))
                    }
                    TableColumn("Steadiness") { row in
                        Text(row.jitterCM.map { String(format: "%.1f cm", $0) } ?? "—")
                    }
                    TableColumn("Walk fit") { row in
                        Text(row.walkFitCM.map { String(format: "%.1f cm", $0) } ?? "—")
                    }
                    TableColumn("Status") { row in
                        let s = status(row)
                        Text(s.0).foregroundStyle(s.1)
                    }
                }
                .frame(height: 180)
                .clipShape(RoundedRectangle(cornerRadius: Metrics.cardRadius))
            }
        }
        .padding(Metrics.content)
    }

    private func name(_ id: String) -> String { model.cameras.first { $0.id == id }?.name ?? "?" }
    private func color(_ id: String) -> Color { CameraColors.color(model.cameras.first { $0.id == id }?.colorIndex ?? 0) }

    private func status(_ row: CalibrationController.DeviceRow) -> (String, Color) {
        if let w = row.walkFitCM, w > 3 { return ("Off by \(String(format: "%.1f", w)) cm — check placement", .orange) }
        if row.done { return ("Good", .green) }
        if model.calibration.markerActive { return ("Measuring", .secondary) }
        return ("Not calibrated", .secondary)
    }
}

struct StepCard: View {
    var number: Int
    var title: String
    var detail: String
    var done: Bool
    var active: Bool
    var progress: Double?
    var actionTitle: String
    var disabled = false
    var action: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: Metrics.medium) {
            ZStack {
                Circle().fill(done ? Color.green : (active ? Color.accentColor : Color.secondary.opacity(0.25)))
                    .frame(width: 28, height: 28)
                if done {
                    Image(systemName: "checkmark").font(.caption.bold()).foregroundStyle(.black)
                } else {
                    Text("\(number)").font(.callout.bold())
                }
            }
            .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 6) {
                Text(title).font(.headline)
                Text(detail).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                if let progress {
                    ProgressView(value: progress)
                }
                Button(done && !active ? "Run Again" : actionTitle, action: action)
                    .buttonStyle(.glass)
                    .disabled(disabled || (active && progress != nil))
                    .padding(.top, 2)
            }
        }
        .padding(Metrics.medium + 2)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassEffect(active ? .regular.tint(.accentColor) : .regular, in: .rect(cornerRadius: Metrics.cardRadius))
        .opacity(disabled && !done ? 0.6 : 1)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Step \(number), \(title)\(done ? ", done" : "")")
    }
}

/// Top-down view of the capture space: the marker at the centre, each camera where calibration
/// puts it, and the walk path.
struct RoomMap: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        Canvas { ctx, size in
            let scale = min(size.width, size.height) / 7   // 7 m across
            let c = CGPoint(x: size.width / 2, y: size.height / 2)
            func map(_ v: Vec3) -> CGPoint { CGPoint(x: c.x + CGFloat(v.x) * scale, y: c.y + CGFloat(v.z) * scale) }
            var grid = Path()
            for i in -3...3 {
                let o = CGFloat(i) * scale
                grid.move(to: CGPoint(x: c.x + o, y: 0)); grid.addLine(to: CGPoint(x: c.x + o, y: size.height))
                grid.move(to: CGPoint(x: 0, y: c.y + o)); grid.addLine(to: CGPoint(x: size.width, y: c.y + o))
            }
            ctx.stroke(grid, with: .color(.white.opacity(0.06)), lineWidth: 1)
            let m = CGFloat(Calibration.markerSize) * scale
            ctx.stroke(Path(CGRect(x: c.x - m / 2, y: c.y - m / 2, width: m, height: m)), with: .color(.white), lineWidth: 2)

            let walk = model.calibration.walkPath
            if walk.count > 1 {
                var p = Path()
                p.move(to: map(walk[0]))
                for w in walk.dropFirst() { p.addLine(to: map(w)) }
                ctx.stroke(p, with: .color(.blue), lineWidth: 2)
            }
            for cam in model.connectedCameras {
                guard let f = cam.lastFrame else { continue }
                let cal = model.calibrations[cam.id]?.worldToShared ?? matrix_identity_float4x4
                let pos = cal.transformPoint(f.cameraTransform.translation)
                let look = cal.transformDirection(f.cameraTransform.transformDirection(Vec3(0, 0, -1)))
                let p = map(pos)
                let color = CameraColors.color(cam.colorIndex)
                var cone = Path()
                let dir = CGVector(dx: CGFloat(look.x), dy: CGFloat(look.z))
                let len = hypot(dir.dx, dir.dy)
                if len > 0.01 {
                    let d = CGVector(dx: dir.dx / len, dy: dir.dy / len)
                    let side = CGVector(dx: -d.dy, dy: d.dx)
                    let reach: CGFloat = scale * 1.2
                    cone.move(to: p)
                    cone.addLine(to: CGPoint(x: p.x + d.dx * reach + side.dx * reach * 0.5, y: p.y + d.dy * reach + side.dy * reach * 0.5))
                    cone.addLine(to: CGPoint(x: p.x + d.dx * reach - side.dx * reach * 0.5, y: p.y + d.dy * reach - side.dy * reach * 0.5))
                    cone.closeSubpath()
                    ctx.fill(cone, with: .color(color.opacity(0.15)))
                }
                ctx.fill(Path(ellipseIn: CGRect(x: p.x - 8, y: p.y - 8, width: 16, height: 16)), with: .color(color))
                ctx.draw(Text(cam.name).font(.callout.bold()), at: CGPoint(x: p.x, y: p.y - 18))
            }
            if let hips = model.live?.pose[.hips] {
                let p = map(hips)
                ctx.fill(Path(ellipseIn: CGRect(x: p.x - 6, y: p.y - 6, width: 12, height: 12)), with: .color(.white))
            }
        }
        .panel()
        .overlay(alignment: .topLeading) {
            Text("Room, from above").font(.caption.weight(.semibold)).foregroundStyle(.secondary).padding(Metrics.medium)
        }
        .accessibilityLabel("Top-down map of the cameras around the floor marker")
    }
}
