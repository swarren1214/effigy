import AppKit
import EffigyKit
import SwiftUI
import UniformTypeIdentifiers

struct TakesView: View {
    @Environment(AppModel.self) private var model
    @State private var playing = false
    @State private var timer: Timer?

    var body: some View {
        HSplitView {
            List(selection: Binding(get: { model.selectedTake }, set: { model.select($0) })) {
                ForEach(model.takes, id: \.name) { take in
                    HStack(spacing: Metrics.small) {
                        statusIcon(take)
                        VStack(alignment: .leading, spacing: 2) {
                            HStack {
                                Text(take.name).fontWeight(.semibold).lineLimit(1)
                                Spacer()
                                Text(String(repeating: "★", count: take.rating)).foregroundStyle(.yellow).font(.caption)
                            }
                            Text(subtitle(take)).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                    }
                    .padding(.vertical, 2)
                    .tag(take.name)
                }
            }
            .overlay {
                if model.takes.isEmpty {
                    ContentUnavailableView("No takes", systemImage: "film.stack",
                                           description: Text("Takes you record in this session appear here."))
                }
            }
            .frame(minWidth: 200, idealWidth: 230, maxWidth: 300)

            VStack(spacing: 12) {
                if let p = model.processed {
                    ZStack(alignment: .bottom) {
                        if let info = model.selectedTakeInfo {
                            PreviewStage(take: p, info: info, playhead: model.playhead, playing: playing)
                        }
                        transport(p)
                            .padding(.bottom, 16)
                    }
                    TimelineStrip(take: p, cameras: model.cameras, playhead: model.playhead,
                                  handPoses: model.selectedTakeInfo?.handPoses ?? []) { model.playhead = $0 }
                        .frame(height: 30 + CGFloat(p.coverage.count + 2) * 20)
                } else if model.processing {
                    ProgressView("Processing take…").frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if let info = model.selectedTakeInfo, info.status == .failed {
                    ContentUnavailableView {
                        Label("This take couldn't be solved", systemImage: "exclamationmark.triangle")
                    } description: {
                        Text(info.note ?? "No body was tracked.")
                    } actions: {
                        Button("Try Again") { model.select(info.name) }
                        if info.finalPassDone != true {
                            Button("Run Final Pass") { model.runFinalPass(info.name) }
                                .disabled(model.finalPassProgress[info.name] != nil)
                        }
                    }
                } else {
                    ContentUnavailableView("No take selected", systemImage: "film.stack",
                                           description: Text("Record a take on the Live tab, or pick one on the left."))
                }
            }
            .padding(Metrics.content)
            .frame(minWidth: 500)
        }
        .onDisappear { stop() }
    }

    @ViewBuilder private func statusIcon(_ t: TakeInfo) -> some View {
        Group {
            if model.finalPassProgress[t.name] != nil || t.status == .processing || t.status == .receiving {
                ProgressView().controlSize(.mini)
            } else if t.status == .failed {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            } else if t.exportedAs != nil {
                Image(systemName: "paperplane.fill").foregroundStyle(.secondary)
            } else {
                Image(systemName: "film").foregroundStyle(.tertiary)
            }
        }
        .frame(width: 16)
        .help(statusHelp(t))
    }

    private func statusHelp(_ t: TakeInfo) -> String {
        if model.finalPassProgress[t.name] != nil { return "Final pass running" }
        switch t.status {
        case .processing, .receiving: return "Processing"
        case .failed: return t.note ?? "Couldn't be solved"
        default: return t.exportedAs != nil ? "Sent to Unreal" : "Ready"
        }
    }

    private func subtitle(_ t: TakeInfo) -> String {
        var parts: [String] = []
        if let d = t.duration { parts.append(String(format: "%.1f s", d)) }
        parts.append("\(t.devices.count) camera\(t.devices.count == 1 ? "" : "s")")
        switch t.status {
        case .processing: parts.append("processing")
        case .failed: parts.append("failed")
        default: break
        }
        if t.exportedAs != nil { parts.append("in Unreal inbox") }
        return parts.joined(separator: " · ")
    }

    private func plantedBones(_ p: ProcessedTake, _ i: Int) -> Set<Int> {
        var s = Set<Int>()
        if p.contacts.left.contains(where: { $0.contains(i) }), let b = EffigySkeleton.index(of: "foot_l") { s.insert(b) }
        if p.contacts.right.contains(where: { $0.contains(i) }), let b = EffigySkeleton.index(of: "foot_r") { s.insert(b) }
        return s
    }

    private func transport(_ p: ProcessedTake) -> some View {
        HStack(spacing: 6) {
            Button("Previous frame", systemImage: "chevron.left") { step(-1, p) }
            Button(playing ? "Pause" : "Play", systemImage: playing ? "pause.fill" : "play.fill") { playing ? stop() : play(p) }
                .keyboardShortcut(.space, modifiers: [])
            Button("Next frame", systemImage: "chevron.right") { step(1, p) }
            Text(String(format: "%.2f s", Double(model.playhead) / p.fps)).monospacedDigit().padding(.horizontal, 8)
        }
        .labelStyle(.iconOnly)
        .buttonStyle(.borderless)
        .padding(.horizontal, 12).padding(.vertical, 8)
        .glassEffect(.regular, in: .capsule)
    }

    private func step(_ d: Int, _ p: ProcessedTake) {
        stop()
        model.playhead = max(0, min(p.frames.count - 1, model.playhead + d))
    }

    private func play(_ p: ProcessedTake) {
        playing = true
        if model.playhead >= p.frames.count - 1 { model.playhead = 0 }
        let start = Date(), from = model.playhead
        timer = Timer.scheduledTimer(withTimeInterval: 1 / 60, repeats: true) { _ in
            Task { @MainActor in
                let i = from + Int(Date().timeIntervalSince(start) * p.fps)
                if i >= p.frames.count { stop(); model.playhead = p.frames.count - 1 } else { model.playhead = i }
            }
        }
    }

    private func stop() {
        playing = false
        timer?.invalidate()
        timer = nil
    }
}

/// Per-camera coverage bars, foot contacts and the playhead. Click or drag to scrub.
struct TimelineStrip: View {
    var take: ProcessedTake
    var cameras: [CameraState]
    var playhead: Int
    var handPoses: [HandPoseRegion] = []
    var seek: (Int) -> Void

    private var poseFlags: [Bool] {
        (0..<take.frames.count).map { f in handPoses.contains { $0.weight(at: Double(f) / take.fps) > 0.5 } }
    }

    var body: some View {
        let rows: [(String, Color, [Bool])] = coverageRows + [
            ("Left foot", .green, flags(take.contacts.left)),
            ("Right foot", .orange, flags(take.contacts.right))
        ] + (handPoses.isEmpty ? [] : [("Hand poses", .pink, poseFlags)])
        GeometryReader { geo in
            let labelW: CGFloat = 92
            let w = geo.size.width - labelW
            VStack(alignment: .leading, spacing: 6) {
                ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                    HStack(spacing: 0) {
                        Text(row.0).font(.caption).foregroundStyle(.secondary).frame(width: labelW, alignment: .leading)
                        Canvas { ctx, size in
                            ctx.fill(Path(roundedRect: CGRect(origin: .zero, size: size), cornerRadius: 3), with: .color(.white.opacity(0.05)))
                            let n = max(row.2.count, 1)
                            var start: Int?
                            for i in 0...row.2.count {
                                let on = i < row.2.count && row.2[i]
                                if on, start == nil { start = i }
                                if !on, let s = start {
                                    let x0 = CGFloat(s) / CGFloat(n) * size.width, x1 = CGFloat(i) / CGFloat(n) * size.width
                                    ctx.fill(Path(roundedRect: CGRect(x: x0, y: 2, width: max(1, x1 - x0), height: size.height - 4), cornerRadius: 2), with: .color(row.1))
                                    start = nil
                                }
                            }
                        }
                        .frame(height: 14)
                    }
                }
                HStack(spacing: 0) {
                    Spacer().frame(width: labelW)
                    Text("0 s").font(.caption2).foregroundStyle(.secondary)
                    Spacer()
                    Text(String(format: "%.1f s", take.duration)).font(.caption2).foregroundStyle(.secondary)
                }
            }
            .overlay(alignment: .topLeading) {
                let x = labelW + CGFloat(playhead) / CGFloat(max(1, take.frames.count - 1)) * w
                Rectangle().fill(.white).frame(width: 2).offset(x: x - 1).allowsHitTesting(false)
            }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { v in
                let f = (v.location.x - labelW) / max(w, 1)
                seek(max(0, min(take.frames.count - 1, Int(f * CGFloat(take.frames.count - 1)))))
            })
        }
        .padding(Metrics.medium)
        .glassEffect(.regular, in: .rect(cornerRadius: Metrics.cardRadius))
        .accessibilityLabel("Timeline")
    }

    private var coverageRows: [(String, Color, [Bool])] {
        take.coverage.keys.sorted().map { id in
            let cam = cameras.first { $0.id == id }
            return (cam?.name ?? "Camera", CameraColors.color(cam?.colorIndex ?? 0), take.coverage[id] ?? [])
        }
    }

    private func flags(_ ranges: [ClosedRange<Int>]) -> [Bool] {
        var f = [Bool](repeating: false, count: take.frames.count)
        for r in ranges { for i in r where i < f.count { f[i] = true } }
        return f
    }
}

struct TakeInspector: View {
    @Environment(AppModel.self) private var model
    @State private var format: ExportFormat = .glb

    var body: some View {
        if let info = model.selectedTakeInfo {
            Form {
                Section("Take") {
                    LabeledContent("Name", value: info.name)
                    Picker("Rating", selection: Binding(get: { info.rating }, set: { model.setRating($0) })) {
                        Text("—").tag(0)
                        ForEach(1...5, id: \.self) { Text(String(repeating: "★", count: $0)).tag($0) }
                    }
                }
                Section("Cleanup") {
                    cleanupToggle("Smoothing", \.smoothing, slider: \.smoothingStrength)
                    cleanupToggle("Foot locking", \.footLocking, slider: \.footLockStrength)
                    cleanupToggle("Floor snap", \.floorSnap)
                    cleanupToggle("Root motion", \.rootMotion)
                    LabeledContent("Bone lengths", value: model.performer == nil ? "Measured from this take" : "From the T-pose")
                }
                Section {
                    ForEach(info.handPoses ?? []) { region in
                        HandPoseRow(region: region)
                    }
                    Button("Add Hand Pose at Playhead", systemImage: "hand.raised") { model.addHandPose() }
                        .disabled(model.processed == nil)
                } header: {
                    Text("Hands")
                } footer: {
                    Text(info.finalPassDone == true
                         ? "Held poses override the fingers the cameras saw, easing in and out."
                         : "Fingers stay relaxed until the final pass reads them; held poses work either way.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Section("Final pass") {
                    if let p = model.finalPassProgress[info.name] {
                        ProgressView("Checking every frame with Vision…", value: p)
                    } else {
                        if let note = info.finalPassNote {
                            StatusLine(kind: info.finalPassDone == true ? (note.contains("Skipped") ? .warning : .success) : .warning,
                                       text: note)
                        } else {
                            Text("Uses each camera's full recording to fill lost joints and read the fingers.")
                                .font(.callout).foregroundStyle(.secondary)
                        }
                        Button(info.finalPassDone == true ? "Run Final Pass Again" : "Run Final Pass") { model.runFinalPass(info.name) }
                    }
                    if info.audioFile != nil {
                        LabeledContent("Dialogue", value: "Recorded on the Mac")
                    }
                    if let slate = info.faceSlate {
                        LabeledContent("Live Link Face", value: "\(slate), take \(info.faceTake ?? 1)")
                    }
                }
                if model.gemxInstalled || info.gemx != nil {
                    gemxSection(info)
                }
                ForEach(model.depthReports, id: \.cameraName) { depthSection($0) }
                Section("Quality") {
                    if let q = info.quality {
                        qualityRow("Bone stretch before solve", String(format: "%.1f cm", q.boneStretchCM), warn: q.boneStretchCM > 4)
                        qualityRow("Foot slide while planted", String(format: "%.1f cm/s", q.footSlideCMPerSecond), warn: q.footSlideCMPerSecond > 3)
                        qualityRow("Side swaps dropped", "\(q.swapsDropped)", warn: q.swapsDropped > 20)
                    } else {
                        Text(model.processing ? "Measuring…" : "—").foregroundStyle(.secondary)
                    }
                }
                accuracySection(info)
                Section("Export") {
                    LabeledContent("Asset name", value: model.assetName(for: info.name))
                    shotCameraRows(info)
                    if model.settings.retargetToMetaHuman {
                        Picker("On the MetaHuman", selection: Binding(
                            get: { AppModel.retargetMode(info, withCamera: info.shotCameraID != nil) },
                            set: { model.setRetargetMode($0) })) {
                            Text("Match positions").tag(ContactGoals.Mode.positions)
                            Text("Match the pose").tag(ContactGoals.Mode.pose)
                        }
                        .help("Positions: hips and feet stay over yours on the ground, so the shot frames the same. Pose: the plain retarget, where travel scales with the character.")
                    }
                    if let sent = info.exportedAs {
                        StatusLine(kind: .success, text: "Sent to Unreal as \(sent)")
                    }
                    Button(info.exportedAs == nil ? "Send to Unreal" : "Send Again", systemImage: "paperplane") {
                        model.sendSelectedToUnreal()
                    }
                    .buttonStyle(.glassProminent)
                    .disabled(model.processed == nil || model.settings.unrealProjectPath.isEmpty)
                    if model.settings.unrealProjectPath.isEmpty {
                        StatusLine(kind: .warning, text: "Choose your Unreal project to send takes.")
                        SettingsLink { Text("Open Settings…") }
                    } else if model.processed == nil {
                        Text(model.processing ? "Available when processing finishes." : "Nothing to send yet.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Picker("Format", selection: $format) {
                        ForEach(ExportFormat.allCases) { Text($0.title).tag($0) }
                    }
                    Button("Export File…", systemImage: "square.and.arrow.up") { exportFile(info) }
                        .disabled(model.processed == nil)
                }
            }
            .formStyle(.grouped)
        } else {
            ContentUnavailableView("No take selected", systemImage: "slider.horizontal.3")
        }
    }

    /// Which camera's movement and lens go to Unreal as a Cine Camera with this take.
    @ViewBuilder private func shotCameraRows(_ info: TakeInfo) -> some View {
        let choices = AppModel.shotCameraChoices(folder: SessionStore.takeFolder(model.session.name, info.name), info: info)
        if choices.isEmpty {
            Text("No camera to send: this take has no phone recording with lens data yet.")
                .font(.caption).foregroundStyle(.secondary)
        } else {
            Picker("Camera in Unreal", selection: Binding(get: { info.shotCameraID ?? "" },
                                                          set: { model.setShotCamera($0.isEmpty ? nil : $0) })) {
                Text("None").tag("")
                ForEach(choices, id: \.deviceID) { d in Text(d.cameraName).tag(d.deviceID) }
            }
            .help("Rebuilds this camera in the take's Level Sequence: its movement, framing and lens, exactly as filmed.")
            if info.shotCameraID != nil {
                Toggle("Send its video as a reference", isOn: Binding(get: { info.shotPlate != false },
                                                                      set: { model.setShotPlate($0) }))
                Text("The Level Sequence gets a Cine Camera that moves and frames as this camera did. Film in landscape for a game shot.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder private func accuracySection(_ info: TakeInfo) -> some View {
        Section {
            if let acc = model.accuracy {
                LabeledContent("Method", value: acc.method == "multi-view" ? "Measured in \(acc.cameras) cameras" : "Phones' own 3D")
                if let px = acc.reprojectionPX {
                    qualityRow("Lines up with the video", String(format: "%.1f px", px), warn: px > AccuracyReport.Target.reprojectionPX)
                    ForEach(acc.cameraPX.keys.sorted(), id: \.self) { name in
                        let v = acc.cameraPX[name] ?? 0
                        qualityRow("   \(name)", String(format: "%.1f px", v), warn: v > AccuracyReport.Target.reprojectionPX * 1.5)
                    }
                    LabeledContent("Measured frames", value: "\(Int(acc.measuredShare * 100))%")
                }
                qualityRow("Bone steadiness", String(format: "%.2f cm", acc.boneSteadinessCM),
                           warn: acc.boneSteadinessCM > AccuracyReport.Target.boneSteadinessCM)
                qualityRow("Foot slide", String(format: "%.1f cm/s", acc.footSlideCMPerSecond),
                           warn: acc.footSlideCMPerSecond > AccuracyReport.Target.footSlideCMPerSecond)
                if let touch = acc.markerTouchCM {
                    qualityRow("Marker-touch test", String(format: "%.1f cm", touch), warn: touch > AccuracyReport.Target.markerTouchCM)
                }
                heroRows(acc, info)
                if let ref = acc.reference {
                    qualityRow("vs \(ref.source)", String(format: "%.1f cm", ref.meanErrorCM), warn: ref.meanErrorCM > AccuracyReport.Target.referenceCM)
                }
                if acc.method != "multi-view" {
                    StatusLine(kind: .info, text: "Run the final pass with two or more calibrated cameras to measure the body in every camera's video.")
                }
            } else {
                Text(model.processing ? "Measuring…" : "Not measured yet.").foregroundStyle(.secondary)
            }
            Button("Compare With Reference…", systemImage: "ruler") { chooseReference() }
                .disabled(model.processed == nil)
            Button(model.refiningCalibration ? "Refining Calibration…" : "Refine Calibration From This Take", systemImage: "scope") {
                model.refineCalibration(fromTake: info.name)
            }
            .disabled(model.refiningCalibration || info.finalPassDone != true)
        } header: {
            Text("Accuracy")
        } footer: {
            Text("Targets: under 4 px, bones steady within 0.5 cm, feet slide under 1 cm/s. For the marker-touch test, touch the floor marker's centre during the take. Refining uses you as the calibration target and places any Mac camera that isn't calibrated yet.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    /// How much the selfie camera's depth sensor saw of the performer.
    private func depthSection(_ r: DepthReport) -> some View {
        Section {
            LabeledContent("Body joints it could measure") {
                Text("\(Int((r.coverage * 100).rounded()))%").monospacedDigit()
                    .foregroundStyle(r.coverage >= 0.8 ? Color.green : r.coverage >= 0.3 ? Color.orange : Color.red)
            }
            if let d = r.bodyDistance { LabeledContent("Performer's distance", value: String(format: "%.1f m", d)) }
            if let reach = r.reach { LabeledContent("Sensor's reach here", value: String(format: "%.1f m", reach)) }
            LabeledContent("Picture with a reading", value: "\(Int((r.filled * 100).rounded()))%")
            if let gap = r.disagreementCM {
                LabeledContent("Gap to the tracked body", value: String(format: "%.0f cm", gap))
            }
            if r.jointsChecked == 0 {
                StatusLine(kind: .info, text: "No tracked body lined up with the depth readings, so there was nothing to compare.")
            }
        } header: {
            Text("Depth sensor · \(r.cameraName)")
        } footer: {
            Text("\(r.depthFrames) depth readings from the selfie camera. This only measures the sensor; the solve doesn't use depth yet.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    /// GEM-X: a second reading of the shot camera's video, and how its shot match compares.
    private func gemxSection(_ info: TakeInfo) -> some View {
        Section {
            if let p = model.gemxProgress[info.name] {
                ProgressView(model.gemxStage[info.name] ?? "Reading the body with GEM-X…", value: p)
            } else {
                if let g = info.gemx {
                    Toggle("Solve from GEM-X's reading", isOn: Binding(get: { g.use }, set: { model.setUseGemX($0) }))
                    LabeledContent("Read", value: "\(g.frames) frames in \(Int(g.seconds.rounded())) s · \(info.devices.first { $0.deviceID == g.cameraID }?.cameraName ?? "camera")")
                    if let before = g.matchBeforePX {
                        LabeledContent("Shot match without it", value: String(format: "%.1f px typical", before))
                    }
                    if g.use, let now = model.accuracy?.hero, now.measuredFrames > 0, !model.processing {
                        LabeledContent("Shot match with it") {
                            Text(String(format: "%.1f px typical", now.medianPX)).monospacedDigit()
                                .foregroundStyle(g.matchBeforePX.map { now.medianPX < $0 ? Color.green : Color.orange } ?? Color.primary)
                        }
                    }
                } else {
                    Text("Reads the body again from the shot camera's video with NVIDIA GEM-X, then solves the take from that. Run the final pass first so the shot match can be compared.")
                        .font(.callout).foregroundStyle(.secondary)
                }
                Button(info.gemx == nil ? "Run GEM-X" : "Run GEM-X Again") { model.runGemXPass(info.name) }
            }
        } header: {
            Text("GEM-X · experimental")
        } footer: {
            Text("Takes a few minutes and uses this Mac's GPU. Hands still come from the final pass.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    /// The match check for the take's shot camera: numbers, pass or fail, and error over time.
    @ViewBuilder private func heroRows(_ acc: AccuracyReport, _ info: TakeInfo) -> some View {
        if let hero = acc.hero, hero.measuredFrames > 0 {
            LabeledContent("Shot match · \(hero.cameraName)") {
                Label(hero.pass ? "Passed" : "Off target", systemImage: hero.pass ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                    .foregroundStyle(hero.pass ? Color.green : Color.orange)
            }
            qualityRow("   Typical", String(format: "%.1f px", hero.medianPX), warn: hero.medianPX > HeroMatch.targetPX)
            qualityRow("   Worst 5%", String(format: "%.1f px", hero.worstPX), warn: hero.worstPX > HeroMatch.targetPX * 2.5)
            LabeledContent("   Over target", value: "\(hero.framesOver) of \(hero.measuredFrames) frames")
            MatchGraph(values: hero.perFrame, target: HeroMatch.targetPX, playhead: model.playhead)
                .frame(height: 44)
                .accessibilityLabel("Match error over the take, typically \(Int(hero.medianPX.rounded())) pixels")
            if hero.coverage < 0.6 {
                StatusLine(kind: .info, text: "The performer could be checked in only \(Int(hero.coverage * 100))% of this camera's frames.")
            }
        } else if info.shotCameraID != nil {
            StatusLine(kind: .info, text: info.finalPassDone == true
                       ? "The shot camera's video had no body to check the match against."
                       : "Run the final pass to check how closely the character matches the shot camera's video.")
        }
    }

    private func chooseReference() {
        let panel = NSOpenPanel()
        panel.message = "Choose a BVH of the same performance from another system"
        panel.allowedContentTypes = [UTType(filenameExtension: "bvh") ?? .data]
        if panel.runModal() == .OK, let url = panel.url { model.compareWithReference(url) }
    }

    private func qualityRow(_ title: String, _ value: String, warn: Bool) -> some View {
        LabeledContent(title) {
            HStack(spacing: Metrics.xSmall) {
                if warn { Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange) }
                Text(value).monospacedDigit()
            }
        }
        .help(warn ? "Higher than usual — check camera placement and calibration." : "")
    }

    private func cleanupToggle(_ title: String, _ key: WritableKeyPath<CleanupSettings, Bool>,
                               slider: WritableKeyPath<CleanupSettings, Float>? = nil) -> some View {
        let info = model.selectedTakeInfo
        let on = info?.cleanup[keyPath: key] ?? false
        return VStack(alignment: .leading) {
            Toggle(title, isOn: Binding(get: { on }, set: { v in
                guard var c = model.selectedTakeInfo?.cleanup else { return }
                c[keyPath: key] = v
                model.updateCleanup(c)
            }))
            if let slider, on {
                Slider(value: Binding(get: { Double(info?.cleanup[keyPath: slider] ?? 0.5) }, set: { v in
                    guard var c = model.selectedTakeInfo?.cleanup else { return }
                    c[keyPath: slider] = Float(v)
                    model.updateCleanup(c)
                }), in: 0...1) {
                    Text("\(title) strength")
                }
                .labelsHidden()
            }
        }
    }

    private func exportFile(_ info: TakeInfo) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = model.assetName(for: info.name) + "." + format.fileExtension
        if let type = UTType(filenameExtension: format.fileExtension) { panel.allowedContentTypes = [type] }
        if panel.runModal() == .OK, let url = panel.url {
            model.exportSelected(to: url, format: format)
        }
    }
}

extension Array {
    subscript(safe i: Int) -> Element? { indices.contains(i) ? self[i] : nil }
}

/// One held hand pose in the inspector: which hands, which pose, and its time range.
struct HandPoseRow: View {
    @Environment(AppModel.self) private var model
    var region: HandPoseRegion

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Picker("Pose", selection: binding(\.pose)) {
                    ForEach(HandPose.allCases) { Text($0.title).tag($0) }
                }
                .labelsHidden()
                Picker("Hands", selection: binding(\.hands)) {
                    ForEach(HandPoseRegion.Hands.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                .labelsHidden()
                Button("Remove", systemImage: "trash") { model.removeHandPose(region.id) }
                    .labelStyle(.iconOnly).buttonStyle(.borderless)
            }
            HStack(spacing: 6) {
                Text(String(format: "%.2f – %.2f s", region.start, region.end)).monospacedDigit()
                    .font(.callout).foregroundStyle(.secondary)
                Spacer()
                Button("Start Here") { var r = region; r.start = model.playheadSeconds; model.updateHandPose(r) }
                Button("End Here") { var r = region; r.end = model.playheadSeconds; model.updateHandPose(r) }
            }
            .controlSize(.small)
        }
        .padding(.vertical, 2)
    }

    private func binding<T>(_ key: WritableKeyPath<HandPoseRegion, T>) -> Binding<T> {
        Binding(get: { region[keyPath: key] }, set: { v in
            var r = region
            r[keyPath: key] = v
            model.updateHandPose(r)
        })
    }
}

/// Match error per frame as a small line graph, with the target as a dashed line and the
/// playhead marked. Frames that couldn't be measured (negative) break the line.
struct MatchGraph: View {
    var values: [Float]
    var target: Float
    var playhead: Int

    var body: some View {
        Canvas { context, size in
            guard values.count > 1 else { return }
            let top = max(target * 2, (values.max() ?? 0) * 1.1)
            func point(_ i: Int, _ v: Float) -> CGPoint {
                CGPoint(x: CGFloat(i) / CGFloat(values.count - 1) * size.width,
                        y: size.height - CGFloat(min(v, top) / top) * size.height)
            }
            var limit = Path()
            limit.move(to: point(0, target))
            limit.addLine(to: point(values.count - 1, target))
            context.stroke(limit, with: .color(.orange), style: StrokeStyle(lineWidth: 1, dash: [4, 4]))
            var line = Path()
            var drawing = false
            for (i, v) in values.enumerated() {
                if v < 0 { drawing = false; continue }
                if drawing { line.addLine(to: point(i, v)) } else { line.move(to: point(i, v)); drawing = true }
            }
            context.stroke(line, with: .color(.cyan), lineWidth: 1.5)
            let x = CGFloat(min(max(playhead, 0), values.count - 1)) / CGFloat(values.count - 1) * size.width
            var mark = Path()
            mark.move(to: CGPoint(x: x, y: 0))
            mark.addLine(to: CGPoint(x: x, y: size.height))
            context.stroke(mark, with: .color(.primary), lineWidth: 1)
        }
        .background(.quaternary.opacity(0.4), in: .rect(cornerRadius: 6))
    }
}
