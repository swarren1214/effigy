import SwiftUI

struct PairingView: View {
    @Environment(CameraModel.self) private var model
    @State private var code = ""
    @State private var codeWrong = false
    @FocusState private var codeFocused: Bool

    private var needsCodeFrom: String? {
        if case .needsCode(let name) = model.linkState { return name }
        return nil
    }

    private var isConnecting: Bool {
        if case .connecting = model.linkState { return true }
        return false
    }

    var body: some View {
        NavigationStack {
            List {
                if let name = model.reconnectingTo {
                    Section {
                        HStack(spacing: Metrics.medium) {
                            ProgressView()
                            Text("Reconnecting to \(name)…").font(.subheadline)
                            Spacer()
                            Button("Stop") { model.stopReconnecting() }.font(.subheadline)
                        }
                    }
                } else if let message = model.message {
                    Section {
                        StatusLine(kind: .warning, text: message)
                            .font(.subheadline)
                    }
                }
                Section {
                    if model.macs.isEmpty {
                        ContentUnavailableView {
                            Label("Looking for Macs", systemImage: "desktopcomputer")
                        } description: {
                            Text("Open Effigy on your Mac. Macs on the same Wi-Fi show up here.")
                        } actions: {
                            ProgressView()
                        }
                    }
                    ForEach(model.macs) { mac in
                        Button {
                            model.connect(mac)
                        } label: {
                            HStack {
                                Label(mac.name, systemImage: "desktopcomputer")
                                Spacer()
                                if case .connecting(let name) = model.linkState, name == mac.name {
                                    ProgressView()
                                } else {
                                    Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)
                                }
                            }
                            .padding(.vertical, Metrics.xSmall)
                        }
                        .disabled(isConnecting)
                    }
                } header: {
                    Text("Nearby Macs")
                } footer: {
                    Text("Not seeing your Mac? Both need to be on the same Wi-Fi, and Local Network access must be on for Effigy Camera in Settings → Privacy & Security.")
                }
            }
            .navigationTitle("Connect to a Mac")
        }
        // Only a swipe-down while the code is still being asked for cancels pairing. The sheet also
        // closes by itself once the code is accepted; that must not drop the new connection.
        .sheet(isPresented: Binding(get: { needsCodeFrom != nil }, set: { shown in
            if !shown, needsCodeFrom != nil { model.disconnect() }
        })) {
            codeSheet
                .presentationDetents([.medium])
                .presentationDragIndicator(.visible)
        }
    }

    private var codeSheet: some View {
        VStack(spacing: Metrics.large - 4) {
            Text("Enter the code on your Mac")
                .font(.title2.bold())
                .multilineTextAlignment(.center)
            Text("\(needsCodeFrom ?? "Your Mac") is showing a 6-digit code. You only do this once per Mac.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            TextField("000000", text: $code)
                .keyboardType(.numberPad)
                .textContentType(.oneTimeCode)
                .font(.system(size: 34, weight: .semibold, design: .rounded).monospacedDigit())
                .multilineTextAlignment(.center)
                .focused($codeFocused)
                .padding(.vertical, 10)
                .glassEffect(.regular, in: .rect(cornerRadius: Metrics.cardRadius))
                .onChange(of: code) { _, new in
                    code = String(new.filter(\.isNumber).prefix(6))
                    codeWrong = false
                }
                .accessibilityLabel("Pairing code")
            if codeWrong {
                StatusLine(kind: .error, text: "That code doesn't match. Check the code on the Mac and try again.")
            }
            HStack {
                Button("Cancel", role: .cancel) { model.disconnect() }
                    .buttonStyle(.glass)
                    .controlSize(.large)
                Button("Pair") {
                    if !model.submitCode(code) { codeWrong = true }
                }
                .buttonStyle(.glassProminent)
                .controlSize(.large)
                .disabled(code.count != 6)
            }
        }
        .padding(Metrics.large)
        .sensoryFeedback(.error, trigger: codeWrong) { _, new in new }
        .onAppear {
            code = ""
            codeFocused = true
        }
    }
}
