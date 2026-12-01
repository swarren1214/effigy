import SwiftUI

/// Spacing and shapes shared by every screen of Effigy Camera.
enum Metrics {
    static let xSmall: CGFloat = 4
    static let small: CGFloat = 8
    static let medium: CGFloat = 12
    static let content: CGFloat = 16
    static let large: CGFloat = 24
    /// The status panel and sheets.
    static let panelRadius: CGFloat = 24
    static let cardRadius: CGFloat = 16
}

extension CameraModel.Toast.Kind {
    var symbol: String {
        switch self {
        case .success: return "checkmark.circle.fill"
        case .info: return "info.circle.fill"
        case .warning: return "exclamationmark.triangle.fill"
        case .error: return "xmark.octagon.fill"
        }
    }

    var tint: Color {
        switch self {
        case .success: return .green
        case .info: return .accentColor
        case .warning: return .orange
        case .error: return .red
        }
    }
}

extension View {
    /// A capsule label floating over the camera image.
    func chip() -> some View {
        padding(.horizontal, 14)
            .padding(.vertical, Metrics.small)
            .glassEffect(.regular, in: .capsule)
    }
}

/// The toast at the top of the screen.
struct ToastView: View {
    var toast: CameraModel.Toast

    var body: some View {
        Label {
            Text(toast.text).fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: toast.kind.symbol).foregroundStyle(toast.kind.tint)
        }
        .font(.subheadline.weight(.semibold))
        .padding(.horizontal, Metrics.content)
        .padding(.vertical, Metrics.medium)
        .glassEffect(.regular, in: .rect(cornerRadius: Metrics.cardRadius))
        .padding(.horizontal, Metrics.content)
        .accessibilityElement(children: .combine)
    }
}

/// A one-line status with an icon, for inline warnings.
struct StatusLine: View {
    var kind: CameraModel.Toast.Kind
    var text: String

    var body: some View {
        Label {
            Text(text).fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: kind.symbol).foregroundStyle(kind.tint)
        }
        .font(.footnote)
    }
}

/// Full-screen blocker for problems that stop the app working at all.
struct BlockingProblem: View {
    var title: String
    var symbol: String
    var detail: String
    var actionTitle: String?
    var action: (() -> Void)?

    var body: some View {
        ContentUnavailableView {
            Label(title, systemImage: symbol)
        } description: {
            Text(detail)
        } actions: {
            if let actionTitle, let action {
                Button(actionTitle, action: action)
                    .buttonStyle(.glassProminent)
                    .controlSize(.large)
            }
        }
    }
}
