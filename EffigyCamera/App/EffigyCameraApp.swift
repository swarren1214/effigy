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
        Group {
            if !DeviceInfo.bodyTrackingSupported {
                BlockingProblem(title: "This device can't track a body", symbol: "figure.stand",
                                detail: "Effigy Camera needs an iPhone or iPad with an A12 chip or newer (iPhone XS / XR and later).")
            } else if model.cameraDenied {
                BlockingProblem(title: "Camera access is off", symbol: "video.slash",
                                detail: "Effigy Camera uses the camera to track your body. Turn on Camera for Effigy Camera in Settings.",
                                actionTitle: "Open Settings") { model.openAppSettings() }
            } else {
                switch model.linkState {
                case .connected:
                    StreamingView()
                default:
                    PairingView()
                }
            }
        }
        .overlay(alignment: .top) {
            if let toast = model.toast {
                ToastView(toast: toast)
                    .padding(.top, Metrics.small)
                    .transition(.move(edge: .top).combined(with: .opacity))
                    .onTapGesture { withAnimation(.snappy) { model.toast = nil } }
            }
        }
        .sensoryFeedback(trigger: model.toast) { _, new in
            switch new?.kind {
            case .success: return .success
            case .warning: return .warning
            case .error: return .error
            default: return nil
            }
        }
    }
}
