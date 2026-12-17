import SwiftUI

/// Draft text and test results for the key fields (an ObservableObject: no SwiftUI macro plugin needed).
final class SettingsUIState: ObservableObject {
    @Published var drafts: [ProviderKind: String] = [:]
    @Published var testing: Set<ProviderKind> = []
    @Published var results: [ProviderKind: (ok: Bool, message: String)] = [:]
    @Published var permTick = 0
    @Published var section = 0
}

/// Settings, shown inside the panel: Models & keys, Behavior, Permissions.
struct InlineSettings: View {
    @ObservedObject var settings: SettingsStore
    @ObservedObject var ui: SettingsUIState
    @ObservedObject var session: AgentSession
    private var locked: Bool { session.isRunning }

    var body: some View {
        VStack(spacing: 0) {
            Picker("", selection: $ui.section) {
                Text("Models").tag(0)
                Text("Behavior").tag(1)
                Text("Permissions").tag(2)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .padding(.horizontal, 14).padding(.bottom, 10)
            Rectangle().fill(Brand.hairline).frame(height: 1)
            Group {
                switch ui.section {
                case 0: ModelsTab(settings: settings, ui: ui, locked: locked)
                case 1: BehaviorTab(settings: settings)
                default: PermissionsTab(ui: ui)
                }
            }
            .frame(height: [470, 440, 250][min(2, ui.section)])
        }
    }
}

// MARK: - Models & keys

private struct ModelsTab: View {
    @ObservedObject var settings: SettingsStore
    @ObservedObject var ui: SettingsUIState
    let locked: Bool

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                Text(locked ? "Stop the session to switch models." : "\(Brand.name) listens and acts through one of these. Bring your own key: it stays in your Mac's Keychain and is only sent to that provider.")
                    .font(.system(size: 11.5)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                ForEach(ProviderKind.allCases) { kind in
                    ProviderCard(kind: kind, settings: settings, ui: ui, active: settings.provider == kind, locked: locked)
                }

                VStack(alignment: .leading, spacing: 6) {
                    Text("Planner").font(.system(size: 13, weight: .semibold))
                    TextField("gemini-pro-latest", text: $settings.plannerModel)
                        .textFieldStyle(.roundedBorder)
                    Text("Long tasks are planned with a Gemini text model using your Gemini key. Leave blank for the default.")
                        .font(.system(size: 11.5)).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.vertical, 14)
            .padding(.horizontal, 14)
        }
    }
}

private struct ProviderCard: View {
    let kind: ProviderKind
    @ObservedObject var settings: SettingsStore
    @ObservedObject var ui: SettingsUIState
    let active: Bool
    let locked: Bool

    private var draft: Binding<String> {
        Binding(get: { ui.drafts[kind] ?? "" }, set: { ui.drafts[kind] = $0 })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Text(kind.displayName).font(.system(size: 13, weight: .semibold))
                if active {
                    Text("IN USE").font(.system(size: 9.5, weight: .bold)).foregroundStyle(Brand.accent)
                        .padding(.horizontal, 5).padding(.vertical, 2)
                        .background(Capsule().fill(Brand.accent.opacity(0.12)))
                }
                Spacer()
                status
                if !active {
                    Button("Use") { settings.provider = kind }
                        .controlSize(.small)
                        .disabled(locked)
                }
            }

            HStack(spacing: 8) {
                SecureField(placeholder, text: draft)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit(save)
                Button("Save", action: save)
                    .disabled(draft.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }

            HStack(spacing: 14) {
                Button {
                    test()
                } label: {
                    HStack(spacing: 5) {
                        if ui.testing.contains(kind) { ProgressView().controlSize(.mini) }
                        Text("Test key")
                    }
                }
                .disabled(!settings.hasKey(for: kind) || ui.testing.contains(kind))
                if case .keychain = settings.keySource(for: kind) {
                    Button("Remove", role: .destructive) {
                        settings.setAPIKey("", for: kind)
                        ui.results[kind] = nil
                    }
                }
                Link("Get a key ↗", destination: kind.keyURL)
                Spacer()
            }
            .buttonStyle(.link)
            .font(.system(size: 12))

            if let r = ui.results[kind] {
                Label(r.message, systemImage: r.ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                    .font(.system(size: 11.5))
                    .foregroundStyle(r.ok ? Color.green : Brand.danger)
            }

            HStack(spacing: 8) {
                Text("Model").font(.system(size: 12)).foregroundStyle(.secondary).frame(width: 44, alignment: .leading)
                TextField(kind.defaultModel, text: kind == .openAIRealtime ? $settings.openAIModel : $settings.geminiModel)
                    .textFieldStyle(.roundedBorder)
                Menu {
                    ForEach(kind.suggestedModels, id: \.self) { m in
                        Button(m) { if kind == .openAIRealtime { settings.openAIModel = m } else { settings.geminiModel = m } }
                    }
                } label: { Image(systemName: "chevron.down") }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
            }
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.primary.opacity(0.035)))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous)
            .stroke(active ? Brand.accent.opacity(0.45) : Brand.hairline, lineWidth: 1))
    }

    private var placeholder: String {
        switch settings.keySource(for: kind) {
        case .keychain: return "Paste a new key to replace it"
        case .environment, .none: return "Paste your \(kind.shortName) API key (\(kind.keyHint))"
        }
    }

    @ViewBuilder private var status: some View {
        switch settings.keySource(for: kind) {
        case .keychain(let last4):
            Label("Saved ••••\(last4)", systemImage: "checkmark.seal.fill")
                .font(.system(size: 11.5)).foregroundStyle(.green)
        case .environment:
            Label("From $\(kind.envVar)", systemImage: "terminal")
                .font(.system(size: 11.5)).foregroundStyle(.secondary)
        case .none:
            Label("No key", systemImage: "circle.dashed")
                .font(.system(size: 11.5)).foregroundStyle(.secondary)
        }
    }

    private func save() {
        let k = draft.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !k.isEmpty else { return }
        settings.setAPIKey(k, for: kind)
        ui.drafts[kind] = ""
        test()
    }

    private func test() {
        guard let key = settings.apiKey(for: kind) else { return }
        ui.testing.insert(kind)
        ui.results[kind] = nil
        Task {
            let r = await SettingsStore.testKey(key, kind: kind)
            await MainActor.run {
                ui.testing.remove(kind)
                ui.results[kind] = r
            }
        }
    }
}

// MARK: - Behavior

private struct BehaviorTab: View {
    @ObservedObject var settings: SettingsStore
    var body: some View {
        Form {
            Section {
                Toggle("Show the agent orb as it works", isOn: $settings.showAgentCursor)
                Picker("Action speed", selection: $settings.actionSpeed) {
                    ForEach(ActionSpeed.allCases) { Text($0.displayName).tag($0) }
                }
                Toggle("Ask before sending, deleting, buying or submitting", isOn: $settings.confirmRiskyActions)
            }
            Section {
                Toggle("Speak replies out loud", isOn: $settings.speakReplies)
                Toggle("Show every step in the panel", isOn: $settings.showActivity)
                TextField("Voice", text: $settings.voice,
                          prompt: Text(settings.provider == .openAIRealtime ? "marin, cedar, alloy…" : "Puck, Kore, Charon…"))
            } footer: {
                Text("Off by default: \(Brand.name) works silently and only shows answers to your questions. Everything is in the session log.")
                    .font(.system(size: 11)).foregroundStyle(.secondary)
            }
            Section {
                Toggle("Stream the screen to the model (Gemini)", isOn: $settings.streamScreen)
                LabeledContent("Frames per second") {
                    HStack {
                        Slider(value: $settings.streamFPS, in: 0.5...3, step: 0.5).frame(width: 160)
                        Text(String(format: "%.1f", settings.streamFPS)).monospacedDigit().frame(width: 28)
                    }
                }
                .disabled(!settings.streamScreen)
            } footer: {
                Text("Frames are only sent when the screen changes.").font(.system(size: 11)).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }
}

// MARK: - Permissions

private struct PermissionsTab: View {
    @ObservedObject var ui: SettingsUIState
    var body: some View {
        let _ = ui.permTick
        Form {
            Section {
                row("Accessibility", "Read what's on screen and click, type and scroll.", Permissions.accessibility) {
                    Permissions.requestAccessibility(); Permissions.openSettings("Privacy_Accessibility")
                }
                row("Screen Recording", "See pixels when the accessibility tree isn't enough.", Permissions.screenRecording) {
                    Permissions.requestScreenRecording(); Permissions.openSettings("Privacy_ScreenCapture")
                }
                row("Microphone", "Hear you.", Permissions.microphone) {
                    Permissions.requestMicrophone { _ in ui.permTick += 1 }
                }
            } footer: {
                HStack {
                    Text("If one looks on in System Settings but shows off here, remove \(Brand.name) with −, add it again with +, then relaunch.")
                        .font(.system(size: 11)).foregroundStyle(.secondary)
                    Spacer()
                    Button("Relaunch") { Permissions.relaunch() }
                }
            }
        }
        .formStyle(.grouped)
        .onReceive(Timer.publish(every: 2, on: .main, in: .common).autoconnect()) { _ in
            Permissions.refreshCapture { ui.permTick += 1 }
        }
    }

    private func row(_ name: String, _ why: String, _ on: Bool, fix: @escaping () -> Void) -> some View {
        HStack {
            Image(systemName: on ? "checkmark.circle.fill" : "xmark.circle")
                .foregroundStyle(on ? Color.green : Brand.danger)
            VStack(alignment: .leading, spacing: 2) {
                Text(name)
                Text(why).font(.system(size: 11)).foregroundStyle(.secondary)
            }
            Spacer()
            if !on { Button("Open Settings", action: fix) }
        }
    }
}
