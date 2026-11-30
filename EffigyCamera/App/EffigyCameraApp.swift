import SwiftUI

@main
struct EffigyCameraApp: App {
    @State private var model = CameraModel()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(model)
                .preferredColorScheme(.dark)
                .onChange(of: scenePhase) { _, phase in
                    model.scenePhaseChanged(active: phase == .active)
                }
        }
    }
}

struct RootView: View {
    @Environment(CameraModel.self) private var model

    var body: some View {
        switch model.linkState {
        case .connected:
            StreamingView()
        default:
            PairingView()
        }
    }
}
