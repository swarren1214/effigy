import EffigyKit
import SwiftUI

struct LiveWallView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let cams = model.connectedCameras
        if cams.isEmpty {
            ContentUnavailableView {
                Label("No cameras yet", systemImage: "camera.metering.unknown")
            } description: {
                Text("Open Effigy Camera on an iPhone or iPad on the same Wi-Fi, then add it here.")
            } actions: {
                Button("Add a Phone…") { model.setPairingWindow(open: true) }
                    .buttonStyle(.glassProminent)
                    .controlSize(.large)
            }
        } else {
            GeometryReader { geo in
                let columns = cams.count == 1 ? 1 : 2
                let rows = Int(ceil(Double(cams.count) / Double(columns)))
                let h = (geo.size.height - Metrics.content * 2 - CGFloat(rows - 1) * Metrics.medium) / CGFloat(rows)
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: Metrics.medium), count: columns), spacing: Metrics.medium) {
                    ForEach(cams) { cam in
                        CameraTile(camera: cam, recording: model.recordingTake != nil,
                                   weak: !(model.live?.weakJoints[cam.id]?.isEmpty ?? true),
                                   rejected: model.live?.rejected.contains(cam.id) ?? false)
                            .frame(height: max(220, h))
                    }
                }
                .padding(Metrics.content)
            }
        }
    }
}

struct CameraTile: View {
    @Environment(AppModel.self) private var model
    var camera: CameraState
    var recording: Bool
    var weak: Bool
    var rejected: Bool

    private var color: Color { CameraColors.color(camera.colorIndex) }

    var body: some View {
        ZStack {
            Rectangle().fill(Color(white: 0.1))
            if let img = camera.preview {
                Image(decorative: img, scale: 1)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .overlay {
                        ImageSkeletonOverlay(frame: camera.lastFrame, color: color)
                    }
            } else {
                VStack(spacing: Metrics.small) {
                    ProgressView().controlSize(.small)
                    Text(camera.status == nil ? "Connecting…" : "Waiting for video")
                        .font(.callout).foregroundStyle(.secondary)
                }
            }
            VStack {
                HStack {
                    HStack(spacing: Metrics.small) {
                        Circle().fill(color).frame(width: 8, height: 8)
                        Text(camera.name).fontWeight(.semibold)
                        if model.session.heroCameraID == camera.id {
                            Text("Hero").font(.caption.weight(.semibold))
                                .padding(.horizontal, 6).padding(.vertical, 1)
                                .background(color.opacity(0.3), in: .rect(cornerRadius: 5))
                        }
                        Text(camera.placement).foregroundStyle(.secondary)
                    }
                    .chip()
                    Spacer()
                    if recording {
                        Label("REC", systemImage: "record.circle.fill")
                            .foregroundStyle(.red).fontWeight(.semibold)
                            .chip()
                    }
                    Text(stats)
                        .monospacedDigit()
                        .chip()
                }
                Spacer()
                HStack {
                    Label(trackingText, systemImage: trackingColor == .green ? "figure.stand" : "exclamationmark.triangle.fill")
                        .foregroundStyle(trackingColor)
                        .chip()
                    Spacer()
                }
            }
            .font(.callout)
            .padding(Metrics.medium)
        }
        .clipShape(RoundedRectangle(cornerRadius: Metrics.panelRadius))
        .overlay(RoundedRectangle(cornerRadius: Metrics.panelRadius)
            .strokeBorder(recording ? Color.red : Color.white.opacity(0.08), lineWidth: recording ? 3 : 1))
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(camera.name), \(trackingText)")
    }

    private var stats: String {
        guard let s = camera.status else { return "Connecting…" }
        var parts = ["\(Int(s.fps)) fps"]
        if camera.clockUncertaintyMS.isFinite { parts.append(String(format: "±%.0f ms", camera.clockUncertaintyMS)) }
        if s.battery >= 0 { parts.append("\(Int(s.battery * 100))%") }
        return parts.joined(separator: " · ")
    }

    private var trackingText: String {
        guard let s = camera.status else { return "Waiting" }
        if s.paused { return "Paused on the device" }
        if rejected { return "Facing the wrong way — ignored" }
        if !s.bodyTracked { return "No body in view" }
        if s.thermal >= 2 { return "Device is warm" }
        if weak { return "Part of the body hidden" }
        return "Full body tracked"
    }

    private var trackingColor: Color {
        guard let s = camera.status, s.bodyTracked, !s.paused, !rejected else { return .orange }
        return weak || s.thermal >= 2 ? .orange : .green
    }
}

/// Skeleton drawn over a camera preview from the device's normalised image points.
struct ImageSkeletonOverlay: View {
    var frame: SkeletonFrame?
    var color: Color

    var body: some View {
        Canvas { ctx, size in
            guard let f = frame, f.bodyDetected else { return }
            func pt(_ j: TrackedJoint) -> CGPoint {
                let p = f.imagePoints[j.index]
                return CGPoint(x: CGFloat(p.x) * size.width, y: CGFloat(p.y) * size.height)
            }
            var path = Path()
            for (a, b) in TrackedJoint.drawnBones {
                path.move(to: pt(a))
                path.addLine(to: pt(b))
            }
            ctx.stroke(path, with: .color(color), style: StrokeStyle(lineWidth: 3, lineCap: .round, lineJoin: .round))
            for j in TrackedJoint.allCases where j != .leftEye && j != .rightEye {
                let p = pt(j)
                ctx.fill(Path(ellipseIn: CGRect(x: p.x - 3, y: p.y - 3, width: 6, height: 6)),
                         with: .color(f.pose.tracked[j.index] ? .white : .white.opacity(0.3)))
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

struct LiveInspector: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        Form {
            Section("Fused skeleton") {
                SkeletonView3D(positions: model.live?.frame.worldPositions, planted: [])
                    .frame(height: 300)
                    .listRowInsets(EdgeInsets())
            }
            Section {
                LabeledContent("Cameras tracking", value: "\(model.live?.devices ?? 0) of \(model.connectedCameras.count)")
                LabeledContent("Fusion confidence", value: model.live.map { "\(Int($0.confidence * 100))%" } ?? "—")
                LabeledContent("Live delay", value: model.live.map { String(format: "%.0f ms", $0.delayMS) } ?? "—")
                LabeledContent("Clock agreement", value: clockText)
            }
            if let notes = notes, !notes.isEmpty {
                Section {
                    ForEach(notes, id: \.self) { StatusLine(kind: .warning, text: $0) }
                }
            }
            Section("Dialogue and face") {
                if model.settings.audioEnabled {
                    AudioMeter(level: model.audioLevel)
                    if let err = model.audioError { StatusLine(kind: .error, text: err) }
                } else {
                    LabeledContent("Dialogue mic", value: "Off")
                }
                LabeledContent("Live Link Face", value: model.settings.faceEnabled ? (model.settings.faceHost.isEmpty ? "No address" : model.settings.faceHost) : "Off")
                LabeledContent("Live Link to Unreal", value: model.settings.liveLinkEnabled ? "\(model.settings.liveLinkHost):\(model.settings.liveLinkPort)" : "Off")
            }
            Section {
                LabeledContent("Performer", value: model.settings.characterName)
                LabeledContent("Bone lengths", value: model.performer == nil ? "From each take" : "From T-pose")
                LabeledContent("Unreal project", value: model.settings.unrealProjectPath.isEmpty ? "Not set" :
                                (model.settings.unrealProjectPath as NSString).lastPathComponent)
            }
        }
        .formStyle(.grouped)
    }

    private var clockText: String {
        let worst = model.connectedCameras.map(\.clockUncertaintyMS).filter(\.isFinite).max()
        return worst.map { String(format: "%.1f ms", $0) } ?? "—"
    }

    private var notes: [String]? {
        guard let live = model.live else { return nil }
        var out: [String] = []
        for id in live.rejected {
            if let c = model.cameras.first(where: { $0.id == id }) { out.append("\(c.name) saw the body backwards and was left out.") }
        }
        for (id, joints) in live.weakJoints where joints.count > 3 {
            if let c = model.cameras.first(where: { $0.id == id }) {
                out.append("\(c.name) can't see \(joints.count) joints clearly; other cameras are covering.")
            }
        }
        return out
    }
}
