import SwiftUI

/// View-local state kept in an ObservableObject (works without the SwiftUI macro plugin).
final class PanelUIState: ObservableObject {
    @Published var draft = ""
    @Published var permTick = 0
    @Published var setupKind: ProviderKind?
    @Published var setupDraft = ""
    @Published var setupBusy = false
    @Published var setupError: String?
    /// Render without a ScrollView (UI previews only: ImageRenderer can't draw scroll views).
    var staticFeed = false
    /// Previews only: pretend a key is (or isn't) saved.
    var previewHasKey: Bool?
    @Published var showSettings = false
    /// Settings live inside the panel (no second window).
    func openSettings() { showSettings = true }
    /// Set by the app: hides the panel.
    var close: () -> Void = {}
    /// Set by the app: the panel's window follows the content's height.
    var onHeight: (CGFloat) -> Void = { _ in }
    let settingsUI = SettingsUIState()
}

/// The panel is a command bar that grows only as much as it needs to:
/// a voice orb and a text field, then whatever is relevant right now (setup, live status,
/// an approval, answers, or a few suggestions), then a slim footer.
struct PanelView: View {
    @ObservedObject var session: AgentSession
    @ObservedObject var settings: SettingsStore
    @ObservedObject var ui: PanelUIState

    static let width: CGFloat = 400

    var body: some View {
        VStack(spacing: 0) {
            header
            if ui.showSettings {
                InlineSettings(settings: settings, ui: ui.settingsUI, session: session)
            } else {
                commandBar
                body2
                footer
            }
        }
        .frame(width: Self.width)
        .fixedSize(horizontal: false, vertical: true)
        .background(alignment: .top) {
            // A soft brand tint behind the header so the panel isn't plain grey.
            LinearGradient(colors: [Brand.accent.opacity(0.16), Brand.accent2.opacity(0.06), .clear],
                           startPoint: .top, endPoint: .bottom)
                .frame(height: 150)
        }
        .modifier(HeightReporter(enabled: !ui.staticFeed, report: ui.onHeight))
    }

    // MARK: header (drag to move the panel)

    private var header: some View {
        HStack(spacing: 8) {
            if ui.showSettings {
                Button { ui.showSettings = false } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "chevron.left").font(.system(size: 11, weight: .bold))
                        Text("Back").font(.system(size: 12.5, weight: .medium))
                    }
                    .foregroundStyle(Brand.accent)
                }
                .buttonStyle(.plain)
                Spacer()
                Text("Settings").font(.system(size: 13, weight: .semibold))
                Spacer()
                Color.clear.frame(width: 48, height: 1)
            } else {
                GlideMark(size: 22)
                Text(Brand.name).font(.system(size: 15, weight: .bold, design: .rounded))
                Spacer()
                HeaderIcon(name: "gearshape", help: "Settings") { ui.openSettings() }
            }
            HeaderIcon(name: "xmark", help: "Hide (click the menu-bar icon to show again)") { ui.close() }
        }
        .padding(.leading, 14).padding(.trailing, 10)
        .frame(height: 44)
        .background(WindowDragArea())
    }

    @ViewBuilder private var body2: some View {
        let needsKey = !(ui.previewHasKey ?? settings.hasKey(for: settings.provider))
        if needsKey {
            Hairline()
            KeySetup(settings: settings, ui: ui)
        } else {
            permissionsStrip
            if session.isRunning || !session.activity.isEmpty { Hairline(); liveStrip }
            if let c = session.confirmation { Hairline(); approval(c) }
            if !session.lines.isEmpty {
                Hairline()
                answers
            } else if !session.isRunning && session.confirmation == nil {
                suggestions
            }
        }
    }

    // MARK: command bar

    private var commandBar: some View {
        HStack(spacing: 12) {
            VoiceOrb(running: session.isRunning, muted: session.micMuted,
                     level: session.isRunning && !session.micMuted ? session.micLevel : 0,
                     action: session.toggle)
                .keyboardShortcut(.space, modifiers: .option)
            TextField(session.isRunning ? "Listening… or type here" : "Ask \(Brand.name) to do something", text: $ui.draft)
                .textFieldStyle(.plain)
                .font(.system(size: 15))
                .onSubmit(send)
            if ui.draft.isEmpty {
                Keycap(text: "⌥ Space")
            } else {
                Button(action: send) {
                    Image(systemName: "arrow.up").font(.system(size: 11, weight: .bold)).foregroundStyle(.white)
                        .frame(width: 22, height: 22).background(Circle().fill(Brand.accent))
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.leading, 6).padding(.trailing, 10)
        .frame(height: 52)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color.primary.opacity(0.06)))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(Color.primary.opacity(0.08), lineWidth: 1))
        .padding(.horizontal, 12).padding(.bottom, 12)
    }

    // MARK: live status

    private var liveStrip: some View {
        HStack(spacing: 9) {
            StatusDot(color: statusColor, live: session.status != .idle)
            Text(statusText)
                .font(.system(size: 12.5, weight: .medium))
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 8)
            if session.isRunning {
                PillButton(title: session.micMuted ? "Unmute" : "Mute") { session.micMuted.toggle() }
                PillButton(title: "Stop", tint: Brand.danger) { session.toggle() }
            }
        }
        .padding(.horizontal, 16)
        .frame(height: 40)
    }

    private var statusText: String {
        if !session.activity.isEmpty { return session.activity }
        switch session.status {
        case .idle: return "Done"
        case .connecting: return "Connecting to \(settings.provider.shortName)…"
        case .listening: return session.micMuted ? "Mic muted" : "Listening"
        case .thinking: return "Thinking…"
        case .acting: return "Working…"
        case .confirming: return "Waiting for your OK"
        }
    }

    private var statusColor: Color {
        switch session.status {
        case .idle: return .secondary
        case .connecting, .confirming: return .orange
        case .listening: return .green
        case .thinking, .acting: return Brand.accent
        }
    }

    // MARK: approval

    private func approval(_ c: PendingConfirmation) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("Allow this?", systemImage: "hand.raised.fill")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.orange)
            Text(c.text).font(.system(size: 13)).fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                Spacer()
                Button("Don't") { session.resolveConfirmation(false) }
                    .keyboardShortcut(.cancelAction)
                Button("Allow") { session.resolveConfirmation(true) }
                    .keyboardShortcut(.defaultAction)
                    .tint(Brand.accent)
            }
            .controlSize(.large)
        }
        .padding(16)
    }

    // MARK: answers

    private var answers: some View {
        let rows = VStack(alignment: .leading, spacing: 8) {
            ForEach(session.lines.reversed()) { line in AnswerCard(line: line) }
        }
        .padding(.horizontal, 12).padding(.vertical, 12)

        return VStack(spacing: 0) {
            if ui.staticFeed { rows } else {
                ScrollView { rows }.frame(maxHeight: 300)
            }
            HStack {
                Spacer()
                Button("Clear") { session.clearLog() }
                    .buttonStyle(.plain).font(.system(size: 11.5)).foregroundStyle(.secondary)
            }
            .padding(.horizontal, 16).padding(.bottom, 8)
        }
    }

    // MARK: suggestions

    private var suggestions: some View {
        FlowLayout(spacing: 7) {
            ForEach(Self.exampleItems, id: \.text) { item in
                SuggestionChip(icon: item.icon, tint: item.tint, text: item.text) { session.submit(item.text) }
            }
        }
        .padding(.horizontal, 14).padding(.bottom, 14).padding(.top, 2)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    static let exampleItems: [(icon: String, tint: Color, text: String)] = [
        ("rectangle.split.2x2.fill", Color(red: 0.22, green: 0.44, blue: 1.0), "Four Chrome windows in the corners"),
        ("speaker.wave.2.fill", Color(red: 1.0, green: 0.55, blue: 0.15), "Volume to 40%"),
        ("arrow.down.circle.fill", Color(red: 0.2, green: 0.75, blue: 0.45), "Keep scrolling"),
        ("chevron.left.forwardslash.chevron.right", Color(red: 0.6, green: 0.38, blue: 1.0), "Open my project in VS Code"),
    ]

    // MARK: permissions

    @ViewBuilder private var permissionsStrip: some View {
        let _ = ui.permTick
        let missing: [(String, () -> Void)] = [
            Permissions.accessibility ? nil : ("Accessibility", { Permissions.requestAccessibility(); Permissions.openSettings("Privacy_Accessibility") }),
            Permissions.screenRecording ? nil : ("Screen Recording", { Permissions.requestScreenRecording(); Permissions.openSettings("Privacy_ScreenCapture") }),
            Permissions.microphone ? nil : ("Microphone", { Permissions.requestMicrophone { _ in ui.permTick += 1 } }),
        ].compactMap { $0 }
        if !missing.isEmpty {
            Hairline()
            VStack(alignment: .leading, spacing: 8) {
                Label("Turn on \(missing.map(\.0).joined(separator: ", "))", systemImage: "lock.shield")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(.orange)
                Text("Already on? Remove \(Brand.name) in System Settings with −, add it again with +, then relaunch.")
                    .font(.system(size: 11.5)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 6) {
                    ForEach(missing, id: \.0) { item in
                        PillButton(title: item.0) { item.1(); DispatchQueue.main.asyncAfter(deadline: .now() + 2) { ui.permTick += 1 } }
                    }
                    Spacer()
                    PillButton(title: "Relaunch") { Permissions.relaunch() }
                }
            }
            .padding(.horizontal, 16).padding(.vertical, 12)
            .background(Color.orange.opacity(0.06))
            .onReceive(Timer.publish(every: 2, on: .main, in: .common).autoconnect()) { _ in
                Permissions.refreshCapture { ui.permTick += 1 }
            }
        }
    }

    // MARK: footer

    private var modelLabel: some View {
        HStack(spacing: 5) {
            Circle().fill(Color.green).frame(width: 6, height: 6)
            Text(settings.provider.shortName).font(.system(size: 11.5, weight: .semibold))
            Text(settings.model(for: settings.provider)).font(.system(size: 11)).foregroundStyle(.secondary)
                .lineLimit(1)
        }
    }

    private var footer: some View {
        HStack(spacing: 6) {
            providerMenu
            Spacer()
            if let r = session.reactionMs {
                Text(String(format: "%.1fs", Double(r) / 1000))
                    .font(.system(size: 11).monospacedDigit()).foregroundStyle(.tertiary)
                    .help("Time from when you stopped talking to the first action")
            }
            FooterIcon(name: "doc.text.magnifyingglass", help: "Session logs") { NSWorkspace.shared.open(SessionLog.dir) }
        }
        .padding(.horizontal, 12)
        .frame(height: 34)
        .background(Color.primary.opacity(0.035))
        .overlay(alignment: .top) { Hairline() }
    }

    /// Shows the model in use; click to change it (Settings › Models).
    private var providerMenu: some View {
        Button {
            ui.settingsUI.section = 0
            ui.openSettings()
        } label: { modelLabel }
        .buttonStyle(.plain)
        .help("Change model or API key")
    }

    private func send() {
        let t = ui.draft
        guard !t.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        ui.draft = ""
        session.submit(t)
    }
}

/// Reports the content height so the window can follow it (skipped in off-screen previews).
private struct HeightReporter: ViewModifier {
    let enabled: Bool, report: (CGFloat) -> Void
    func body(content: Content) -> some View {
        if enabled {
            content
                .background(GeometryReader { g in Color.clear.preference(key: HeightKey.self, value: g.size.height) })
                .onPreferenceChange(HeightKey.self) { report($0) }
        } else {
            content
        }
    }
}

private struct HeightKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

// MARK: - First-run key setup

/// Shown in the panel until the selected provider has a key: pick a provider, paste, done.
private struct KeySetup: View {
    @ObservedObject var settings: SettingsStore
    @ObservedObject var ui: PanelUIState

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Connect a model").font(.system(size: 14, weight: .semibold))
                Text("\(Brand.name) runs on your own API key. It stays in your Keychain and is only sent to the provider you pick.")
                    .font(.system(size: 12)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Picker("", selection: $settings.provider) {
                ForEach(ProviderKind.allCases) { Text($0.shortName).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            HStack(spacing: 8) {
                SecureField("Paste your \(settings.provider.shortName) key", text: $ui.setupDraft)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit(save)
                Button(action: save) {
                    if ui.setupBusy { ProgressView().controlSize(.small) } else { Text("Connect") }
                }
                .buttonStyle(.borderedProminent)
                .tint(Brand.accent)
                .disabled(ui.setupDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || ui.setupBusy)
            }
            if let e = ui.setupError {
                Label(e, systemImage: "exclamationmark.triangle.fill")
                    .font(.system(size: 11.5)).foregroundStyle(Brand.danger)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Link("Get an API key ↗", destination: settings.provider.keyURL)
                Spacer()
                Button("More options") { ui.openSettings() }.buttonStyle(.link)
            }
            .font(.system(size: 12))
        }
        .padding(16)
    }

    private func save() {
        let key = ui.setupDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return }
        let kind = settings.provider
        ui.setupBusy = true
        ui.setupError = nil
        Task {
            let r = await SettingsStore.testKey(key, kind: kind)
            await MainActor.run {
                ui.setupBusy = false
                // Save unless the provider said the key is wrong; quota/network problems shouldn't block setup.
                if r.ok || !r.message.hasPrefix("Key was rejected") {
                    settings.setAPIKey(key, for: kind)
                    ui.setupDraft = ""
                    if !r.ok { ui.setupError = "Saved. " + r.message }
                } else {
                    ui.setupError = r.message
                }
            }
        }
    }
}

// MARK: - Pieces

/// The voice button is the Glide orb: calm when idle, filled and breathing with your voice when listening.
private struct VoiceOrb: View {
    let running: Bool, muted: Bool, level: Float, action: () -> Void
    var body: some View {
        Button(action: action) {
            let l = CGFloat(min(1, level * 3.5))
            ZStack {
                if running && !muted {
                    Circle().fill(Brand.accent.opacity(0.22)).frame(width: 36 + 12 * l, height: 36 + 12 * l)
                    Circle().fill(Brand.gradient).frame(width: 36, height: 36)
                    LevelBars(level: level)
                } else {
                    Circle().fill(muted ? AnyShapeStyle(Color.primary.opacity(0.12)) : AnyShapeStyle(Brand.gradient))
                        .frame(width: 36, height: 36)
                        .shadow(color: Brand.accent.opacity(muted ? 0 : 0.45), radius: 6, y: 2)
                    Image(systemName: muted ? "mic.slash.fill" : "mic.fill")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(muted ? Color.secondary : Color.white)
                }
            }
            .frame(width: 46, height: 46)
            .animation(.easeOut(duration: 0.12), value: l)
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .help(running ? "Stop listening (⌥Space)" : "Start listening (⌥Space)")
    }
}

private struct LevelBars: View {
    let level: Float
    var body: some View {
        let l = CGFloat(min(1, level * 3.5))
        HStack(spacing: 2.5) {
            ForEach(0..<3, id: \.self) { i in
                Capsule().fill(Color.white).frame(width: 3, height: 5 + l * [8, 13, 9][i])
            }
        }
    }
}

private struct StatusDot: View {
    let color: Color, live: Bool
    var body: some View {
        TimelineView(.animation(minimumInterval: 1 / 30, paused: !live)) { ctx in
            let beat = live ? (sin(ctx.date.timeIntervalSinceReferenceDate * 4) + 1) / 2 : 0
            ZStack {
                Circle().fill(color.opacity(0.25 * beat)).frame(width: 14, height: 14)
                Circle().fill(color).frame(width: 7, height: 7)
            }
        }
        .frame(width: 14, height: 14)
    }
}

private struct Keycap: View {
    let text: String
    var body: some View {
        Text(text)
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 7).padding(.vertical, 3)
            .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color.primary.opacity(0.06)))
            .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).stroke(Color.primary.opacity(0.1), lineWidth: 0.5))
    }
}

private struct Hairline: View {
    var body: some View { Rectangle().fill(Brand.hairline).frame(height: 1) }
}

/// Hover state without @State (the SwiftUI macro plugin isn't available with Command Line Tools).
private final class Hover: ObservableObject { @Published var on = false }

private struct SuggestionChip: View {
    let icon: String, tint: Color, text: String, action: () -> Void
    @StateObject private var hover = Hover()
    var body: some View {
        Button(action: action) {
            HStack(spacing: 7) {
                Image(systemName: icon).font(.system(size: 10, weight: .bold)).foregroundStyle(.white)
                    .frame(width: 20, height: 20)
                    .background(Circle().fill(tint))
                Text(text).font(.system(size: 12.5, weight: .medium)).lineLimit(1).fixedSize()
            }
            .padding(.leading, 4).padding(.trailing, 11).frame(height: 28)
            .background(Capsule().fill(hover.on ? tint.opacity(0.16) : Color.primary.opacity(0.06)))
            .overlay(Capsule().stroke(hover.on ? tint.opacity(0.45) : Color.primary.opacity(0.07), lineWidth: 1))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .onHover { hover.on = $0 }
    }
}

private struct PillButton: View {
    let title: String
    var tint: Color = .primary
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            Text(title).font(.system(size: 11.5, weight: .medium)).foregroundStyle(tint)
                .padding(.horizontal, 9).frame(height: 22)
                .background(Capsule().fill(tint.opacity(0.09)))
        }
        .buttonStyle(.plain)
    }
}

private struct HeaderIcon: View {
    let name: String, help: String, action: () -> Void
    @StateObject private var hover = Hover()
    var body: some View {
        Button(action: action) {
            Image(systemName: name).font(.system(size: 12, weight: .semibold)).foregroundStyle(.secondary)
                .frame(width: 26, height: 26)
                .background(Circle().fill(Color.primary.opacity(hover.on ? 0.1 : 0)))
        }
        .buttonStyle(.plain).help(help)
        .onHover { hover.on = $0 }
    }
}

/// Dragging here moves the panel (SwiftUI views don't move borderless windows on their own).
struct WindowDragArea: NSViewRepresentable {
    final class DragView: NSView {
        override var mouseDownCanMoveWindow: Bool { true }
        override func mouseDown(with event: NSEvent) { window?.performDrag(with: event) }
    }
    func makeNSView(context: Context) -> NSView { DragView() }
    func updateNSView(_ nsView: NSView, context: Context) {}
}

private struct FooterIcon: View {
    let name: String, help: String, action: () -> Void
    var body: some View {
        Button(action: action) {
            Image(systemName: name).font(.system(size: 12)).foregroundStyle(.secondary).frame(width: 24, height: 24)
        }
        .buttonStyle(.plain).help(help)
    }
}

private struct AnswerCard: View {
    let line: ChatLine
    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: icon).font(.system(size: 12, weight: .semibold)).foregroundStyle(color).frame(width: 16).padding(.top, 1)
            Text(line.text)
                .font(line.role == .action ? .system(size: 12, design: .monospaced) : .system(size: 13.5))
                .foregroundStyle(line.role == .system ? Color.secondary : Color.primary)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12).padding(.vertical, 10)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.primary.opacity(line.role == .answer ? 0.05 : 0.03)))
    }
    private var icon: String {
        switch line.role {
        case .answer: return "sparkle"
        case .error: return "exclamationmark.triangle.fill"
        case .user: return "person.fill"
        case .assistant: return "text.bubble"
        case .action: return "bolt.fill"
        case .system: return "info.circle"
        }
    }
    private var color: Color {
        switch line.role {
        case .answer: return Brand.accent
        case .error: return Brand.danger
        default: return .secondary
        }
    }
}

/// Wraps chips onto new lines.
struct FlowLayout: Layout {
    var spacing: CGFloat = 8
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxW = proposal.width ?? 400
        var x: CGFloat = 0, y: CGFloat = 0, rowH: CGFloat = 0, widest: CGFloat = 0
        for v in subviews {
            let s = v.sizeThatFits(.unspecified)
            if x > 0 && x + s.width > maxW { x = 0; y += rowH + spacing; rowH = 0 }
            x += s.width + spacing; rowH = max(rowH, s.height); widest = max(widest, x - spacing)
        }
        return CGSize(width: min(maxW, widest), height: y + rowH)
    }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX, y = bounds.minY, rowH: CGFloat = 0
        for v in subviews {
            let s = v.sizeThatFits(.unspecified)
            if x > bounds.minX && x + s.width > bounds.maxX { x = bounds.minX; y += rowH + spacing; rowH = 0 }
            v.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(s))
            x += s.width + spacing; rowH = max(rowH, s.height)
        }
    }
}
