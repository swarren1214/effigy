import AppKit
import AVFoundation
import EffigyKit
import SceneKit
import SwiftUI
import UniformTypeIdentifiers

/// Which layers the take preview shows.
struct PreviewLayers: Equatable {
    var video = true
    var skeleton = true
    var character = false
}

/// Everything needed to show one camera's recording under the solve.
struct CameraFootage {
    var deviceID: String
    var name: String
    var colorIndex: Int
    var video: URL
    var info: CameraInfo
    var path: CameraPath
    var clock: ClockMapping
}

/// The take preview: any mix of the camera's video, the solved skeleton and a character. With
/// video on, the 3D layers are drawn through that camera's lens so they sit on the performer;
/// with video off, it's a free 3D view you can orbit.
struct PreviewStage: View {
    @Environment(AppModel.self) private var model
    var take: ProcessedTake
    var info: TakeInfo
    var playhead: Int
    var playing: Bool

    @State private var footage: [CameraFootage] = []
    @State private var player = AVPlayer()
    @State private var loadedFor: String?

    var body: some View {
        @Bindable var model = model
        let cam = footage.first { $0.deviceID == model.previewCameraID } ?? footage.first
        let showVideo = model.previewLayers.video && cam != nil
        GeometryReader { geo in
            ZStack {
                Color(white: 0.08)
                if showVideo, let cam {
                    lensView(cam, in: geo.size)
                } else {
                    stage(camera: nil)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: Metrics.panelRadius))
        }
        .overlay(alignment: .topLeading) { layerBar(cam) }
        .task(id: info.name) { await loadFootage() }
        .onChange(of: playhead) { syncVideo(cam) }
        .onChange(of: playing) { syncVideo(cam) }
        .onChange(of: cam?.deviceID) { switchVideo(cam) }
        .onChange(of: showVideo) { syncVideo(cam) }
    }

    // MARK: Layers

    /// Video and 3D, both in the video's own (sensor) orientation, turned upright together.
    private func lensView(_ cam: CameraFootage, in size: CGSize) -> some View {
        let rot = cam.info.displayRotation
        let swapped = rot == 90 || rot == 270
        let w = CGFloat(cam.info.width), h = CGFloat(cam.info.height)
        let aspect = swapped ? h / w : w / h
        let fit = size.width / size.height > aspect ? CGSize(width: size.height * aspect, height: size.height)
                                                    : CGSize(width: size.width, height: size.width / aspect)
        let inner = swapped ? CGSize(width: fit.height, height: fit.width) : fit
        return ZStack {
            PlayerLayerView(player: player)
            stage(camera: cam)
        }
        .frame(width: inner.width, height: inner.height)
        .rotationEffect(.degrees(rot))
        .frame(width: size.width, height: size.height)
    }

    private func stage(camera: CameraFootage?) -> some View {
        let frame = take.frames[safe: playhead]
        var lens: (CameraInfo, simd_float4x4)?
        if let cam = camera, let frame {
            let deviceTime = cam.clock.deviceTime(forMac: take.startMacTime + Double(playhead) / take.fps)
            if let t = cam.path.transform(at: deviceTime) {
                let toShared = model.calibrations[cam.deviceID]?.worldToShared ?? matrix_identity_float4x4
                lens = (cam.info, toShared * t)
            }
        }
        return SceneStage(frame: frame, rest: take.rest, layers: model.previewLayers, lens: lens,
                          characterPath: model.settings.previewCharacterPath,
                          characterError: { model.notify(.warning, "Couldn't use that character", $0, action: nil) })
    }

    private func layerBar(_ cam: CameraFootage?) -> some View {
        @Bindable var model = model
        return HStack(spacing: 10) {
            Toggle("Video", systemImage: "video", isOn: $model.previewLayers.video)
                .disabled(footage.isEmpty)
                .help(footage.isEmpty ? "No camera video in this take yet — it arrives when each phone finishes sending." : "Show the camera's recording")
            if model.previewLayers.video, footage.count > 1 {
                Picker("Camera", selection: Binding(get: { cam?.deviceID ?? "" }, set: { model.previewCameraID = $0 })) {
                    ForEach(footage, id: \.deviceID) { f in Text(f.name).tag(f.deviceID) }
                }
                .labelsHidden()
                .fixedSize()
            }
            Toggle("Skeleton", systemImage: "figure.stand", isOn: $model.previewLayers.skeleton)
            Toggle("Character", systemImage: "person.fill", isOn: $model.previewLayers.character)
            if model.previewLayers.character {
                CharacterMenu()
                .fixedSize()
            }
        }
        .toggleStyle(.button)
        .controlSize(.small)
        .chip()
        .padding(Metrics.medium)
    }

    // MARK: Footage

    private func loadFootage() async {
        let folder = SessionStore.takeFolder(model.session.name, info.name)
        let devices = info.devices
        let found: [CameraFootage] = await Task.detached(priority: .userInitiated) {
            devices.compactMap { d -> CameraFootage? in
                let stem = d.cameraName.replacingOccurrences(of: " ", with: "")
                let video = folder.appendingPathComponent("\(stem).mov")
                guard FileManager.default.fileExists(atPath: video.path),
                      let ci = CameraInfo.read(folder.appendingPathComponent("\(stem).camera.json")),
                      let joints = AppModel.bestJoints(in: folder, device: d),
                      let frames = try? JointsFile.read(joints) else { return nil }
                return CameraFootage(deviceID: d.deviceID, name: d.cameraName, colorIndex: d.colorIndex, video: video,
                                     info: ci, path: CameraPath(frames: frames), clock: d.clock)
            }
        }.value
        footage = found
        loadedFor = nil
        switchVideo(found.first { $0.deviceID == model.previewCameraID } ?? found.first)
    }

    private func switchVideo(_ cam: CameraFootage?) {
        guard let cam else { player.replaceCurrentItem(with: nil); loadedFor = nil; return }
        guard loadedFor != cam.video.path else { return }
        player.replaceCurrentItem(with: AVPlayerItem(url: cam.video))
        player.isMuted = true
        loadedFor = cam.video.path
        syncVideo(cam)
    }

    /// Video time for the playhead: Mac clock → the phone's clock → seconds into its video.
    private func videoTime(_ cam: CameraFootage) -> Double {
        cam.clock.deviceTime(forMac: take.startMacTime + Double(playhead) / take.fps) - cam.info.videoStart
    }

    private func syncVideo(_ cam: CameraFootage?) {
        guard let cam, model.previewLayers.video else { player.pause(); return }
        let target = CMTime(seconds: max(0, videoTime(cam)), preferredTimescale: 600)
        if playing {
            if player.rate == 0 {
                player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero)
                player.play()
            } else if abs(player.currentTime().seconds - target.seconds) > 0.12 {
                player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero)
            }
        } else {
            player.pause()
            if abs(player.currentTime().seconds - target.seconds) > 0.001 {
                player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero)
            }
        }
    }
}

/// AVPlayerLayer filling the view (the parent already sizes it to the video's aspect).
struct PlayerLayerView: NSViewRepresentable {
    var player: AVPlayer

    func makeNSView(context: Context) -> NSView {
        let v = NSView()
        v.wantsLayer = true
        let layer = AVPlayerLayer(player: player)
        layer.videoGravity = .resizeAspect
        v.layer = layer
        return v
    }

    func updateNSView(_ v: NSView, context: Context) {
        (v.layer as? AVPlayerLayer)?.player = player
    }
}

/// The SceneKit layer: skeleton and character, through a recorded camera's lens or orbitable.
struct SceneStage: NSViewRepresentable {
    /// `previewCharacterPath` value for the capsule figure.
    static let simpleMannequin = "mannequin"
    var frame: SolvedFrame?
    var rest: RestSkeleton
    var layers: PreviewLayers
    /// Camera intrinsics and its pose in shared space; nil for the free 3D view.
    var lens: (CameraInfo, simd_float4x4)?
    var characterPath: String
    var characterError: (String) -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> SCNView {
        let v = SCNView()
        v.scene = context.coordinator.scene
        v.autoenablesDefaultLighting = true
        v.antialiasingMode = .multisampling4X
        v.wantsLayer = true
        v.layer?.isOpaque = false
        v.rendersContinuously = false
        return v
    }

    func updateNSView(_ v: SCNView, context: Context) {
        let c = context.coordinator
        c.ensureCharacter(path: characterPath, onError: characterError)
        c.skeleton.node.isHidden = !layers.skeleton
        c.characterNode.isHidden = !layers.character
        if let frame {
            if layers.skeleton { c.skeleton.apply(positions: frame.worldPositions) }
            if layers.character { c.character?.apply(frame, rest: rest) }
        }
        if let lens {
            c.floor.isHidden = true
            v.backgroundColor = .clear
            c.scene.background.contents = NSColor.clear
            c.lensCamera.camera?.projectionTransform = SCNMatrix4(lens.0.projection())
            c.lensCamera.simdTransform = lens.1
            v.pointOfView = c.lensCamera
            v.allowsCameraControl = false
            c.characterNode.opacity = 0.85
        } else {
            c.floor.isHidden = false
            v.backgroundColor = NSColor(white: 0.08, alpha: 1)
            c.scene.background.contents = NSColor(white: 0.08, alpha: 1)
            if v.pointOfView == nil || v.pointOfView === c.lensCamera { v.pointOfView = c.orbitCamera }
            v.allowsCameraControl = true
            c.characterNode.opacity = 1
            if let p = frame?.worldPositions[safe: 1] { c.follow(p) }
        }
    }

    @MainActor
    final class Coordinator {
        let scene = SCNScene()
        let skeleton = SkeletonFigure()
        let characterNode = SCNNode()
        let floor = SCNNode()
        let lensCamera = SCNNode()
        let orbitCamera = SCNNode()
        var character: PreviewCharacter?
        private var characterLoadedFrom: String?
        private var lastFollow = Vec3(0, 0, 0)

        init() {
            lensCamera.camera = SCNCamera()
            let cam = SCNCamera()
            cam.zNear = 0.05
            cam.fieldOfView = 40
            orbitCamera.camera = cam
            orbitCamera.simdPosition = Vec3(2.2, 1.6, 3.6)
            orbitCamera.simdLook(at: Vec3(0, 0.9, 0))
            scene.rootNode.addChildNode(lensCamera)
            scene.rootNode.addChildNode(orbitCamera)
            scene.rootNode.addChildNode(characterNode)
            scene.rootNode.addChildNode(skeleton.node)
            buildFloor()
            scene.rootNode.addChildNode(floor)
        }

        func ensureCharacter(path: String, onError: (String) -> Void) {
            guard characterLoadedFrom != path || character == nil else { return }
            characterLoadedFrom = path
            characterNode.childNodes.forEach { $0.removeFromParentNode() }
            var loaded: PreviewCharacter = BuiltInMannequin()
            if path != SceneStage.simpleMannequin {
                // "" = the bundled character (Quaternius Universal Base Characters, CC0).
                let url = path.isEmpty ? Bundle.main.url(forResource: "PreviewCharacter", withExtension: "usdz")
                                       : URL(fileURLWithPath: path)
                if let url {
                    do {
                        loaded = try ImportedCharacter(url: url)
                    } catch {
                        onError("\(error.localizedDescription) Showing the simple mannequin instead.")
                    }
                }
            }
            character = loaded
            characterNode.addChildNode(loaded.node)
        }

        /// Keeps the orbit camera's target on the performer as they move around the room.
        func follow(_ pelvis: Vec3) {
            let target = Vec3(pelvis.x, 0, pelvis.z)
            let delta = target - lastFollow
            guard simd_length(delta) > 0.001 else { return }
            orbitCamera.simdPosition += delta
            lastFollow = target
        }

        private func buildFloor() {
            var verts: [SCNVector3] = []
            for i in -10...10 {
                let o = CGFloat(i) * 0.5
                verts += [SCNVector3(o, 0, -5), SCNVector3(o, 0, 5), SCNVector3(-5, 0, o), SCNVector3(5, 0, o)]
            }
            let source = SCNGeometrySource(vertices: verts)
            let indices = (0..<Int32(verts.count)).map { $0 }
            let element = SCNGeometryElement(indices: indices, primitiveType: .line)
            let geo = SCNGeometry(sources: [source], elements: [element])
            let m = SCNMaterial()
            m.diffuse.contents = NSColor(white: 1, alpha: 0.12)
            m.lightingModel = .constant
            geo.materials = [m]
            floor.geometry = geo
        }
    }
}

/// Which character the previews show: the bundled one, the simple capsule figure, or a file.
struct CharacterMenu: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let path = model.settings.previewCharacterPath
        Menu(path.isEmpty ? "Character" : path == SceneStage.simpleMannequin ? "Mannequin"
             : URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent) {
            Button("Built-in Character") { set("") }
            Button("Simple Mannequin") { set(SceneStage.simpleMannequin) }
            Divider()
            Button("Load Character…") { choose() }
        }
        .fixedSize()
    }

    private func set(_ path: String) {
        model.settings.previewCharacterPath = path
        model.saveSettings()
    }

    private func choose() {
        let panel = NSOpenPanel()
        panel.message = "Choose a rigged character (.usdz, .scn or .dae) with UE5 Mannequin or MetaHuman bone names"
        panel.allowedContentTypes = ["usdz", "usd", "usdc", "scn", "dae"].compactMap { UTType(filenameExtension: $0) }
        if panel.runModal() == .OK, let url = panel.url { set(url.path) }
    }
}
