import ARKit
import EffigyKit
import SceneKit
import SwiftUI

/// Camera colours, the same four used on the Mac (Cam A–D).
enum CameraColors {
    static let all: [Color] = [Color(red: 0.30, green: 0.62, blue: 1.0), Color(red: 1.0, green: 0.62, blue: 0.04),
                               Color(red: 0.37, green: 0.88, blue: 0.48), Color(red: 0.84, green: 0.55, blue: 1.0)]
    static func color(_ i: Int) -> Color { all[((i % all.count) + all.count) % all.count] }
}

struct StreamingView: View {
    @Environment(CameraModel.self) private var model
    @Environment(\.horizontalSizeClass) private var hSize
    @State private var confirmDisconnect = false

    var body: some View {
        GeometryReader { geo in
            let landscape = geo.size.width > geo.size.height
            ZStack {
                Color.black.ignoresSafeArea()
                // Measured edge to edge (under the notch and home indicator too).
                GeometryReader { full in cameraStage(in: full.size) }
                    .ignoresSafeArea()
                FramingGuide(tracked: model.status.bodyTracked)
                    .padding(.horizontal, landscape ? geo.size.width * 0.3 : 60)
                    .padding(.vertical, 90)
                    .allowsHitTesting(false)

                if model.recordingTake != nil {
                    RoundedRectangle(cornerRadius: 0)
                        .strokeBorder(.red, lineWidth: 4)
                        .ignoresSafeArea()
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }

                VStack(alignment: .trailing, spacing: Metrics.small) {
                    topBar
                    HStack(spacing: Metrics.small) {
                        cameraMenu
                        fillButton
                    }
                    Spacer()
                }
                .padding(Metrics.content)

                if DeviceInfo.isPad && landscape {
                    HStack {
                        Spacer()
                        statusPanel
                            .frame(width: 360)
                            .padding(Metrics.content)
                    }
                } else {
                    VStack {
                        Spacer()
                        statusPanel.padding(Metrics.small)
                    }
                }
            }
            .confirmationDialog(disconnectTitle, isPresented: $confirmDisconnect, titleVisibility: .visible) {
                Button("Disconnect", role: .destructive) { model.disconnect() }
                Button("Keep Connected", role: .cancel) {}
            } message: {
                Text(disconnectMessage)
            }
            .onAppear { updateOrientation(geo.size) }
            .onChange(of: geo.size) { _, s in updateOrientation(s) }
        }
    }

    /// The camera image and its skeleton, either filling the screen (edges cropped) or fitted
    /// whole inside it (letterboxed). Both layers share one frame so the skeleton stays on the body.
    /// The camera image and its skeleton, either filling the screen (edges cropped) or fitted
    /// whole inside it (letterboxed). One view tree for both modes: switching only changes its
    /// frame, so ARKit's camera view is never torn down and rebuilt while the session runs
    /// (rebuilding it on the toggle crashed the app).
    private func cameraStage(in size: CGSize) -> some View {
        let sensorAspect = model.currentCameraOption?.aspect ?? 4.0 / 3.0
        let aspect = model.interfaceOrientation.isPortrait ? 1 / sensorAspect : sensorAspect
        let safe = CGSize(width: max(1, size.width), height: max(1, size.height))
        let fitted = safe.width / safe.height > aspect
            ? CGSize(width: safe.height * aspect, height: safe.height)
            : CGSize(width: safe.width, height: safe.width / aspect)
        let stage = model.previewFill ? safe : fitted
        return ZStack {
            CameraPreview(session: model.capture.session)
            SkeletonOverlay(frame: model.lastFrame, color: CameraColors.color(model.colorIndex), imageAspect: aspect)
                .allowsHitTesting(false)
        }
        .frame(width: stage.width, height: stage.height)
        .frame(width: safe.width, height: safe.height)
        .clipped()
    }

    private var cameraMenu: some View {
        Menu {
            let lenses = Dictionary(grouping: model.cameraOptions, by: \.lens)
            ForEach(lenses.keys.sorted(), id: \.self) { lens in
                Section(lens) {
                    ForEach(lenses[lens] ?? []) { option in
                        Button {
                            model.selectCamera(option)
                        } label: {
                            if option.id == model.currentCameraOption?.id {
                                Label("\(option.width)×\(option.height) · \(option.fps) fps", systemImage: "checkmark")
                            } else {
                                Text("\(option.width)×\(option.height) · \(option.fps) fps")
                            }
                        }
                    }
                }
            }
            Section {
                Text("Body tracking only works with the rear camera. Other lenses appear here when this device can track with them.")
            }
        } label: {
            Label(model.currentCameraOption?.lens ?? "Camera", systemImage: "camera")
                .font(.subheadline.weight(.semibold))
        }
        .disabled(model.recordingTake != nil)
        .chip()
        .accessibilityLabel("Camera: \(model.currentCameraOption?.title ?? "default")")
        .accessibilityHint(model.recordingTake != nil ? "Unavailable while recording" : "Choose the lens and video mode")
    }

    private var fillButton: some View {
        Button {
            model.previewFill.toggle()
        } label: {
            Image(systemName: model.previewFill ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
                .font(.subheadline.weight(.semibold))
                .frame(width: 20, height: 20)
        }
        .buttonStyle(.plain)
        .chip()
        .accessibilityLabel(model.previewFill ? "Fit the whole camera image" : "Fill the screen")
    }

    private func updateOrientation(_ size: CGSize) {
        let scene = UIApplication.shared.connectedScenes.first as? UIWindowScene
        model.setInterfaceOrientation(scene?.effectiveGeometry.interfaceOrientation ?? (size.width > size.height ? .landscapeRight : .portrait))
    }

    private var topBar: some View {
        HStack(spacing: Metrics.small + 2) {
            HStack(spacing: Metrics.small) {
                Circle().fill(CameraColors.color(model.colorIndex)).frame(width: 10, height: 10)
                Text(model.cameraName).fontWeight(.semibold)
            }
            .chip()

            if let started = model.recordingStarted {
                HStack(spacing: 8) {
                    Circle().fill(.white).frame(width: 8, height: 8)
                    Text(timerInterval: started...Date.distantFuture, countsDown: false)
                        .monospacedDigit()
                }
                .font(.subheadline.weight(.semibold))
                .padding(.horizontal, 14).padding(.vertical, Metrics.small)
                .background(.red, in: .capsule)
                .accessibilityLabel("Recording")
            }
            Spacer()
            Label(model.status.bodyTracked ? "Full body in frame" : "Step into view",
                  systemImage: model.status.bodyTracked ? "figure.stand" : "figure.walk")
                .font(.subheadline)
                .padding(.horizontal, Metrics.medium).padding(.vertical, 6)
                .glassEffect(.regular.tint(model.status.bodyTracked ? .green : .orange), in: .capsule)
        }
    }

    private var macName: String {
        if case .connected(let n) = model.linkState { return n }
        return "Mac"
    }

    private var statusPanel: some View {
        VStack(alignment: .leading, spacing: Metrics.medium + 2) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Streaming to \(macName)").font(.headline)
                    if let take = model.recordingTake {
                        Text("Recording \(take) · controlled by the Mac").font(.subheadline).foregroundStyle(.secondary)
                    } else if let sending = model.sending {
                        Text("Sending \(sending) to the Mac…").font(.subheadline).foregroundStyle(.secondary)
                    } else {
                        Text("Ready · the Mac starts and stops recording").font(.subheadline).foregroundStyle(.secondary)
                    }
                }
                Spacer()
                Button("Disconnect", systemImage: "xmark") {
                    if model.recordingTake != nil || model.sending != nil { confirmDisconnect = true } else { model.disconnect() }
                }
                .labelStyle(.iconOnly)
                .buttonStyle(.glass)
                .accessibilityHint("Stops streaming to the Mac")
            }
            if let p = model.sendProgress {
                ProgressView(value: p) {
                    Text("Sending full-quality video").font(.footnote)
                } currentValueLabel: {
                    Text("\(Int(p * 100))%").font(.footnote).monospacedDigit()
                }
            }
            Grid(horizontalSpacing: 12) {
                GridRow {
                    stat("Frame rate", "\(Int(model.status.fps)) fps")
                    stat("Joints", "\(model.status.trackedJoints) of \(TrackedJoint.count)")
                    stat("Battery", model.status.battery < 0 ? "—" : "\(Int(model.status.battery * 100))%",
                 color: model.status.battery >= 0 && model.status.battery < 0.15 && !model.status.charging ? .orange : .primary)
                    stat("Heat", heatText, color: model.status.thermal >= 2 ? .orange : .green)
                }
            }
            if model.calibrating {
                Label(model.status.markerSeen ? "Floor marker seen" : "Point at the floor marker",
                      systemImage: model.status.markerSeen ? "checkmark.circle" : "viewfinder")
                    .font(.subheadline)
                    .foregroundStyle(model.status.markerSeen ? .green : .orange)
            }
            if model.status.thermal >= 3 {
                StatusLine(kind: .error, text: "This device is hot. Tracking may slow down — give it shade or a break.")
            } else if model.status.thermal == 2 {
                StatusLine(kind: .warning, text: "This device is warm. Keep it out of direct sun.")
            }
            if model.status.battery >= 0, model.status.battery < 0.15, !model.status.charging {
                StatusLine(kind: .warning, text: "Battery low. Plug in before the next take.")
            }
            if DeviceInfo.isPad {
                Text("Keep Effigy Camera full screen. Split View or Stage Manager pauses tracking.")
                    .font(.footnote).foregroundStyle(.secondary)
            } else if !model.status.charging {
                Text("Plug in for long sessions. Recording also saves full video on this phone.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
        .padding(Metrics.content + 2)
        .glassEffect(.regular, in: .rect(cornerRadius: Metrics.panelRadius))
    }

    private var disconnectTitle: String {
        model.recordingTake != nil ? "Disconnect while recording?" : "Disconnect while sending?"
    }

    private var disconnectMessage: String {
        model.recordingTake != nil
            ? "The take stops on this device and is saved here, but the Mac won't get it."
            : "The Mac won't get this take's full-quality video. Its live recording is kept."
    }

    private var heatText: String {
        switch model.status.thermal {
        case 0, 1: return "Normal"
        case 2: return "Warm"
        default: return "Hot"
        }
    }

    private func stat(_ title: String, _ value: String, color: Color = .primary) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Text(value).font(.subheadline.weight(.semibold)).foregroundStyle(color)
        }
    }
}

/// Dashed outline showing where the performer's whole body should be.
struct FramingGuide: View {
    var tracked: Bool
    var body: some View {
        RoundedRectangle(cornerRadius: 28)
            .strokeBorder(style: StrokeStyle(lineWidth: 2, dash: [8, 10]))
            .foregroundStyle(.white.opacity(tracked ? 0.18 : 0.4))
            .accessibilityHidden(true)
    }
}

/// Draws the tracked skeleton over the camera image. Points arrive normalised to the oriented
/// camera image; ARKit's preview aspect-fills its view, so map through the same crop (when the
/// view already has the image's shape, as in Fit, the crop is nothing).
struct SkeletonOverlay: View {
    var frame: SkeletonFrame?
    var color: Color
    /// Width ÷ height of the camera image as shown (portrait or landscape).
    var imageAspect: CGFloat

    var body: some View {
        Canvas { ctx, size in
            guard let f = frame, f.bodyDetected else { return }
            let imgAspect = imageAspect
            let viewAspect = size.width / size.height
            var drawW = size.width, drawH = size.height
            if viewAspect > imgAspect { drawH = size.width / imgAspect } else { drawW = size.height * imgAspect }
            let ox = (size.width - drawW) / 2, oy = (size.height - drawH) / 2
            func pt(_ j: TrackedJoint) -> CGPoint {
                let p = f.imagePoints[j.index]
                return CGPoint(x: ox + CGFloat(p.x) * drawW, y: oy + CGFloat(p.y) * drawH)
            }
            var path = Path()
            for (a, b) in TrackedJoint.drawnBones {
                path.move(to: pt(a))
                path.addLine(to: pt(b))
            }
            ctx.stroke(path, with: .color(color), style: StrokeStyle(lineWidth: 4, lineCap: .round, lineJoin: .round))
            for j in TrackedJoint.allCases where j != .leftEye && j != .rightEye {
                let p = pt(j)
                let r: CGFloat = 4
                ctx.fill(Path(ellipseIn: CGRect(x: p.x - r, y: p.y - r, width: 2 * r, height: 2 * r)),
                         with: .color(f.pose.tracked[j.index] ? .white : .white.opacity(0.35)))
            }
        }
        .accessibilityHidden(true)
    }
}

/// The live camera feed, rendered by ARKit from the shared session.
struct CameraPreview: UIViewRepresentable {
    let session: ARSession

    func makeUIView(context: Context) -> ARSCNView {
        let view = ARSCNView(frame: .zero)
        view.session = session
        view.automaticallyUpdatesLighting = false
        view.rendersCameraGrain = false
        view.scene = SCNScene()
        return view
    }

    func updateUIView(_ uiView: ARSCNView, context: Context) {}
}
