import AppKit
import SwiftUI

// MARK: - Notices

/// Something Effigy tells you about: a success, a heads-up, or a problem. Shown as a stack of
/// cards at the bottom right of the window. Successes and info fade on their own; warnings stay
/// a little longer; errors stay until you dismiss them.
struct Notice: Identifiable, Equatable {
    enum Kind: Equatable {
        case success, info, warning, error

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

        /// Seconds before it hides itself; nil stays until dismissed.
        var lifetime: Double? {
            switch self {
            case .success, .info: return 5
            case .warning: return 10
            case .error: return nil
            }
        }
    }

    let id = UUID()
    var kind: Kind
    var title: String
    var detail: String?
    var action: NoticeAction?
}

/// What a notice's button does.
enum NoticeAction: Equatable {
    case addPhone
    case openSettings
    case showInFinder(URL)
    case openTake(String)
    case runFinalPass(String)
    case reprocess(String)
    case installUpdate

    var title: String {
        switch self {
        case .addPhone: return "Add a Phone…"
        case .openSettings: return "Open Settings…"
        case .showInFinder: return "Show in Finder"
        case .openTake: return "Open Take"
        case .runFinalPass: return "Try Again"
        case .reprocess: return "Try Again"
        case .installUpdate: return "Relaunch to Update"
        }
    }
}

extension AppModel {
    /// Shows a notice. A notice with the same title replaces the older one rather than stacking.
    func notify(_ kind: Notice.Kind, _ title: String, _ detail: String? = nil, action: NoticeAction? = nil) {
        notices.removeAll { $0.title == title }
        let notice = Notice(kind: kind, title: title, detail: detail, action: action)
        withAnimation(.snappy) { notices.append(notice) }
        if notices.count > 4 { notices.removeFirst(notices.count - 4) }
        AccessibilityNotification.Announcement(detail.map { "\(title). \($0)" } ?? title).post()
        if let life = kind.lifetime {
            let id = notice.id
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(life))
                self?.dismiss(id)
            }
        }
    }

    func dismiss(_ id: UUID) {
        withAnimation(.snappy) { notices.removeAll { $0.id == id } }
    }

    func perform(_ action: NoticeAction, openSettings: OpenSettingsAction) {
        switch action {
        case .addPhone: setPairingWindow(open: true)
        case .openSettings: openSettings()
        case .showInFinder(let url): NSWorkspace.shared.activateFileViewerSelecting([url])
        case .openTake(let take):
            mode = .takes
            select(take)
        case .runFinalPass(let take): runFinalPass(take)
        case .reprocess(let take):
            mode = .takes
            select(take)
        case .installUpdate: updater.installAndRelaunch()
        }
    }
}

/// The notice cards, newest at the bottom.
struct NoticeStack: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        VStack(alignment: .trailing, spacing: Metrics.small) {
            ForEach(model.notices) { notice in
                NoticeCard(notice: notice,
                           onAction: { a in model.perform(a, openSettings: openSettings); model.dismiss(notice.id) },
                           onClose: { model.dismiss(notice.id) })
                    .transition(.move(edge: .trailing).combined(with: .opacity))
            }
        }
        .padding(Metrics.content)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
    }
}

struct NoticeCard: View {
    var notice: Notice
    var onAction: (NoticeAction) -> Void
    var onClose: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: Metrics.medium) {
            Image(systemName: notice.kind.symbol)
                .font(.title3)
                .foregroundStyle(notice.kind.tint)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: Metrics.xSmall) {
                Text(notice.title).font(.callout.weight(.semibold))
                if let detail = notice.detail {
                    Text(detail).font(.callout).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                }
                if let action = notice.action {
                    Button(action.title) { onAction(action) }
                        .buttonStyle(.glass)
                        .controlSize(.small)
                        .padding(.top, Metrics.xSmall)
                }
            }
            Spacer(minLength: 0)
            Button("Dismiss", systemImage: "xmark", action: onClose)
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .foregroundStyle(.secondary)
                .help("Dismiss")
        }
        .padding(Metrics.medium)
        .frame(width: 360, alignment: .leading)
        .glassEffect(.regular, in: .rect(cornerRadius: Metrics.cardRadius))
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Shared look

/// Spacing and shapes used across the app, so screens line up with each other.
enum Metrics {
    static let xSmall: CGFloat = 4
    static let small: CGFloat = 8
    static let medium: CGFloat = 12
    /// Padding around a screen's content.
    static let content: CGFloat = 16
    static let large: CGFloat = 24
    /// Video tiles, previews, maps.
    static let panelRadius: CGFloat = 14
    /// Cards and notices.
    static let cardRadius: CGFloat = 12
}

extension View {
    /// A capsule label floating over video or a canvas.
    func chip() -> some View {
        padding(.horizontal, Metrics.medium)
            .padding(.vertical, 6)
            .glassEffect(.regular, in: .capsule)
    }

    /// A dark panel for video, previews and maps.
    func panel() -> some View {
        background(Color(white: 0.08))
            .clipShape(RoundedRectangle(cornerRadius: Metrics.panelRadius))
            .overlay(RoundedRectangle(cornerRadius: Metrics.panelRadius).strokeBorder(.white.opacity(0.06)))
    }
}

/// An inline status line in a form: an icon in the right colour plus text.
struct StatusLine: View {
    var kind: Notice.Kind
    var text: String

    var body: some View {
        Label {
            Text(text).fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: kind.symbol).foregroundStyle(kind.tint)
        }
        .font(.callout)
    }
}
