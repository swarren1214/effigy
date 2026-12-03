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
    @State private var showInfo = false
    @State private var confirmDisconnect = false
    @State private var controlsHidden = false

    /// Where the controls sit: the end of the device the home indicator is on, the same end as
    /// the Camera app's shutter, so they never share space with the picture.
    enum ControlsEdge { case bottom, left, right }

    var body: some View {
        GeometryReader { geo in
            let insets = geo.safeAreaInsets
            // Measured edge to edge (under the notch and home indicator too).
            GeometryReader { full in screen(size: full.size, insets: insets) }
                .ignoresSafeArea()
                .onAppear { updateOrientation(geo.size) }
                .onChange(of: geo.size) { _, s in updateOrientation(s) }
        }
        .background(Color.black.ignoresSafeArea())
        .persistentSystemOverlays(.hidden)
        .statusBarHidden()
    }

    // MARK: Layout

    private func controlsEdge(_ size: CGSize) -> ControlsEdge {
        guard size.width > size.height else { return .bottom }
        return model.interfaceOrientation == .landscapeLeft ? .left : .right
    }

    /// The part of the screen the picture may use. Showing the whole picture keeps it clear of
    /// the controls and of the Dynamic Island; filling the screen puts it under them.
    private func pictureRect(size: CGSize, insets: EdgeInsets, edge: ControlsEdge, thickness: CGFloat) -> CGRect {
        guard !model.previewFill else { return CGRect(origin: .zero, size: size) }
        switch edge {
        case .bottom:
            return CGRect(x: 0, y: insets.top, width: size.width, height: max(1, size.height - insets.top - thickness))
        case .right:
            return CGRect(x: insets.leading, y: 0, width: max(1, size.width - insets.leading - thickness), height: size.height)
        case .left:
            return CGRect(x: thickness, y: 0, width: max(1, size.width - insets.trailing - thickness), height: size.height)
        }
    }

    private func screen(size: CGSize, insets: EdgeInsets) -> some View {
        let edge = controlsEdge(size)
        let thickness: CGFloat = edge == .bottom ? 108 + insets.bottom : 100
        let picture = pictureRect(size: size, insets: insets, edge: edge, thickness: thickness)
        return ZStack(alignment: .topLeading) {
            Color.black
            cameraStage(in: picture.size)
                .contentShape(Rectangle())
                .onTapGesture { toggleControls() }
                .accessibilityElement()
                .accessibilityLabel("Camera picture")
                .accessibilityHint(controlsHidden ? "Double tap to show the controls" : "Double tap to hide the controls")
                .accessibilityAddTraits(.isButton)
                .offset(x: picture.minX, y: picture.minY)

            banner
                .padding(.top, 10 + (model.previewFill && edge == .bottom ? insets.top : 0))
                .frame(width: picture.width, height: picture.height, alignment: .top)
                .offset(x: picture.minX, y: picture.minY)
                .opacity(controlsHidden ? 0 : 1)
                .allowsHitTesting(false)

            rail(edge: edge, thickness: thickness, insets: insets)
                .frame(width: size.width, height: size.height)
                .opacity(controlsHidden ? 0 : 1)
                .allowsHitTesting(!controlsHidden)
        }
        .frame(width: size.width, height: size.height)
    }

    private func toggleControls() {
        withAnimation(.snappy) { controlsHidden.toggle() }
        if controlsHidden { model.show(.info, "Controls hidden. Tap the picture to bring them back.") }
    }

    /// The camera image and its skeleton, either filling its area (edges cropped) or fitted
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
        let recording = model.recordingTake != nil
        return ZStack {
            CameraPreview(session: model.capture.session)
            SkeletonOverlay(frame: model.lastFrame, color: CameraColors.color(model.colorIndex), imageAspect: aspect)
                .scaleEffect(x: model.previewMirrored ? -1 : 1, y: 1)
                .allowsHitTesting(false)
            // Only while nobody is tracked and nothing is being recorded, so it never sits on a shot.
            FramingGuide()
                .padding(.horizontal, stage.width * (stage.width > stage.height ? 0.3 : 0.14))
                .padding(.vertical, stage.height * 0.08)
                .opacity(model.status.bodyTracked || recording ? 0 : 1)
                .allowsHitTesting(false)
            // The tally: visible from across the room.
            Rectangle()
                .strokeBorder(.red, lineWidth: 3)
                .opacity(recording ? 1 : 0)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
        .frame(width: stage.width, height: stage.height)
        .frame(width: safe.width, height: safe.height)
        .clipped()
    }

    private func updateOrientation(_ size: CGSize) {
        let scene = UIApplication.shared.connectedScenes.first as? UIWindowScene
        model.setInterfaceOrientation(scene?.effectiveGeometry.interfaceOrientation ?? (size.width > size.height ? .landscapeRight : .portrait))
    }

    // MARK: Controls

    /// Camera name and tracking at one end, record in the middle, everything else behind "more".
    private func rail(edge: ControlsEdge, thickness: CGFloat, insets: EdgeInsets) -> some View {
        let vertical = edge != .bottom
        let stack = vertical ? AnyLayout(VStackLayout(spacing: Metrics.small)) : AnyLayout(HStackLayout(spacing: Metrics.small))
        return ZStack {
            stack {
                identity(vertical: vertical)
                Spacer(minLength: 0)
                moreButton
            }
            recordControl
        }
        .padding(.top, vertical ? Metrics.content : Metrics.small)
        .padding(.bottom, vertical ? max(Metrics.content, insets.bottom) : Metrics.small + insets.bottom)
        .padding(.horizontal, vertical ? Metrics.small : Metrics.large)
        .frame(width: vertical ? thickness : nil, height: vertical ? nil : thickness)
        .frame(maxWidth: .infinity, maxHeight: .infinity,
               alignment: edge == .bottom ? .bottom : edge == .left ? .leading : .trailing)
    }

    private func identity(vertical: Bool) -> some View {
        let tracked = model.status.bodyTracked
        let stack = vertical ? AnyLayout(VStackLayout(spacing: Metrics.small)) : AnyLayout(HStackLayout(spacing: Metrics.small))
        return stack {
            HStack(spacing: 6) {
                Circle().fill(CameraColors.color(model.colorIndex)).frame(width: 9, height: 9)
                Text(model.cameraName)
                    .font(.footnote.weight(.semibold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
            }
            .padding(.horizontal, 10).padding(.vertical, 7)
            .glassEffect(.regular, in: .capsule)
            .accessibilityElement(children: .combine)

            Image(systemName: tracked ? "figure.stand" : "figure.walk")
                .font(.subheadline.weight(.semibold))
                .frame(width: 36, height: 36)
                .glassEffect(.regular.tint(tracked ? .green : .orange), in: .circle)
                .accessibilityLabel(tracked ? "Full body in frame" : "Step into view")
        }
    }

    /// Starts and stops the take on every camera, through the Mac.
    private var recordControl: some View {
        let recording = model.recordingTake != nil
        return VStack(spacing: 6) {
            Button {
                model.toggleRecording()
            } label: {
                ZStack {
                    Circle().fill(.black.opacity(0.25))
                    Circle().strokeBorder(.white, lineWidth: 4)
                    if model.recordRequest != nil {
                        ProgressView().tint(.white)
                    } else if recording {
                        RoundedRectangle(cornerRadius: 7).fill(.red).frame(width: 28, height: 28)
                    } else {
                        Circle().fill(.red).padding(7)
                    }
                }
                .frame(width: 68, height: 68)
                .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .disabled(model.recordRequest != nil)
            .sensoryFeedback(.impact, trigger: recording)
            .accessibilityLabel(recording ? "Stop recording" : "Record")
            .accessibilityHint("Starts and stops every camera")

            Group {
                if let started = model.recordingStarted {
                    Text(timerInterval: started...Date.distantFuture, countsDown: false)
                        .accessibilityLabel("Recording time")
                } else {
                    Text("0:00").hidden()
                }
            }
            .font(.footnote.weight(.semibold))
            .monospacedDigit()
            .padding(.horizontal, Metrics.small).padding(.vertical, 2)
            .background(.red.opacity(recording ? 1 : 0), in: .capsule)
        }
    }

    private var moreButton: some View {
        Button {
            showInfo = true
        } label: {
            Image(systemName: "ellipsis")
                .font(.body.weight(.semibold))
                .frame(width: 44, height: 44)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .glassEffect(.regular, in: .circle)
        .overlay(alignment: .topTrailing) {
            if attention != nil {
                Circle().fill(.orange).frame(width: 10, height: 10).accessibilityHidden(true)
            }
        }
        .accessibilityLabel("Status and settings")
        .popover(isPresented: $showInfo) { infoPanel }
    }

    // MARK: Things that need attention

    private struct Attention {
        var text: String
        var symbol: String
        var tint: Color
    }

    /// The one thing worth showing over the picture right now, if anything.
    private var attention: Attention? {
        if model.calibrating {
            return model.status.markerSeen
                ? Attention(text: "Floor marker seen", symbol: "checkmark.circle", tint: .green)
                : Attention(text: "Point at the floor marker", symbol: "viewfinder", tint: .orange)
        }
        if model.status.thermal >= 3 {
            return Attention(text: "This device is hot. Tracking may slow down.", symbol: "thermometer.high", tint: .red)
        }
        if model.status.battery >= 0, model.status.battery < 0.15, !model.status.charging {
            return Attention(text: "Battery low. Plug in before the next take.", symbol: "battery.25percent", tint: .orange)
        }
        if model.status.thermal == 2 {
            return Attention(text: "This device is warm. Keep it out of direct sun.", symbol: "thermometer.medium", tint: .orange)
        }
        return nil
    }

    @ViewBuilder private var banner: some View {
        if let a = attention {
            Label {
                Text(a.text)
            } icon: {
                Image(systemName: a.symbol).foregroundStyle(a.tint)
            }
            .font(.footnote.weight(.semibold))
            .chip()
        } else if let sending = model.sending {
            Label("Sending \(sending)" + (model.sendProgress.map { " · \(Int($0 * 100))%" } ?? ""), systemImage: "arrow.up.circle")
                .font(.footnote.weight(.semibold))
                .monospacedDigit()
                .chip()
        }
    }

    // MARK: Status and settings

    private var macName: String {
        if case .connected(let n) = model.linkState { return n }
        return "Mac"
    }

    private var stateLine: String {
        if let take = model.recordingTake { return "Recording \(take)" }
        if let sending = model.sending { return "Sending \(sending) to the Mac…" }
        return "Ready · record here, on another camera or on the Mac"
    }

    private var infoPanel: some View {
        @Bindable var model = model
        return VStack(alignment: .leading, spacing: Metrics.medium) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Streaming to \(macName)").font(.headline)
                Text(stateLine).font(.subheadline).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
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
            Divider()
            LabeledContent("Picture") {
                Picker("Picture", selection: $model.previewFill) {
                    Text("Whole").tag(false)
                    Text("Fill").tag(true)
                }
                .pickerStyle(.segmented)
                .frame(width: 170)
                .accessibilityHint("Whole shows everything the camera records. Fill crops the edges.")
            }
            LabeledContent("Camera") { cameraMenu }
            Text(DeviceInfo.isPad
                 ? "Tap the picture to hide the controls. Keep Effigy Camera full screen."
                 : "Tap the picture to hide the controls. Full video is also saved on this phone.")
                .font(.footnote).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Button("Disconnect", systemImage: "xmark", role: .destructive) {
                if model.recordingTake != nil || model.sending != nil { confirmDisconnect = true } else { model.disconnect() }
            }
            .buttonStyle(.glass)
            .frame(maxWidth: .infinity)
            .accessibilityHint("Stops streaming to the Mac")
            .confirmationDialog(disconnectTitle, isPresented: $confirmDisconnect, titleVisibility: .visible) {
                Button("Disconnect", role: .destructive) { model.disconnect() }
                Button("Keep Connected", role: .cancel) {}
            } message: {
                Text(disconnectMessage)
            }
        }
        .padding(Metrics.content + 2)
        .frame(width: 340)
        .presentationCompactAdaptation(.popover)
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
                Text("The rear camera tracks best (ARKit). The selfie camera lets you see yourself: it tracks with Vision, records its depth sensor, and can't see the floor marker.")
            }
        } label: {
            Label(model.currentCameraOption?.lens ?? "Camera", systemImage: "camera")
                .font(.subheadline.weight(.semibold))
                .lineLimit(1)
        }
        .disabled(model.recordingTake != nil)
        .accessibilityLabel("Camera: \(model.currentCameraOption?.title ?? "default")")
        .accessibilityHint(model.recordingTake != nil ? "Unavailable while recording" : "Choose the lens and video mode")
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
    var body: some View {
        RoundedRectangle(cornerRadius: 28)
            .strokeBorder(style: StrokeStyle(lineWidth: 2, dash: [8, 10]))
            .foregroundStyle(.white.opacity(0.4))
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
