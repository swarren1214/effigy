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

    var body: some View {
        NavigationStack {
            List {
                Section {
                    if model.macs.isEmpty {
                        ContentUnavailableView {
                            Label("Looking for Macs", systemImage: "desktopcomputer")
                        } description: {
                            Text("Open Effigy on your Mac. Macs on the same Wi-Fi show up here.")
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
                                }
                            }
                        }
                    }
                } header: {
                    Text("Nearby Macs")
                } footer: {
                    if let message = model.message {
                        Text(message).foregroundStyle(.orange)
                    }
                }
            }
            .navigationTitle("Connect to a Mac")
        }
        .sheet(isPresented: Binding(get: { needsCodeFrom != nil }, set: { if !$0 { model.disconnect() } })) {
            codeSheet
                .presentationDetents([.medium])
                .presentationDragIndicator(.visible)
        }
    }

    private var codeSheet: some View {
        VStack(spacing: 20) {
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
                .glassEffect(.regular, in: .rect(cornerRadius: 16))
                .onChange(of: code) { _, new in
                    code = String(new.filter(\.isNumber).prefix(6))
                    codeWrong = false
                }
                .accessibilityLabel("Pairing code")
            if codeWrong {
                Text("That code doesn't match. Check the Mac and try again.")
                    .font(.footnote)
                    .foregroundStyle(.orange)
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
        .padding(24)
        .onAppear {
            code = ""
            codeFocused = true
        }
    }
}
