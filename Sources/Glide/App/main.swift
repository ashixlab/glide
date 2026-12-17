import AppKit
import Carbon.HIToolbox
import SwiftUI

/// Menu-bar app: a floating, non-activating panel (so the app you are controlling
/// keeps focus), a global ⌥Space hotkey to start/stop, and the overlay.
final class AppDelegate: NSObject, NSApplicationDelegate {
    let settings = SettingsStore()
    let overlay = OverlayController()
    lazy var session = AgentSession(settings: settings, overlay: overlay)
    let panelUI = PanelUIState()
    private var statusItem: NSStatusItem!
    private var panel: PanelWindow!
    private var hotKey: HotKey?

    @objc func openSettings() {
        panelUI.showSettings = true
        panel.orderFrontRegardless()
        panel.makeKey()
    }

    @objc func openLogs() {
        try? FileManager.default.createDirectory(at: SessionLog.dir, withIntermediateDirectories: true)
        NSWorkspace.shared.open(SessionLog.dir)
    }

    func applicationDidFinishLaunching(_ note: Notification) {
        NSApp.setActivationPolicy(.accessory)
        Migration.fromFreefall()
        PermissionDiagnostics.run()
        Permissions.refreshCapture()
        VisionMarks.warmUp()

        panel = PanelWindow(rootView: PanelView(session: session, settings: settings, ui: panelUI), width: PanelView.width)
        panelUI.close = { [weak self] in self?.panel.orderOut(nil) }
        panelUI.onHeight = { [weak self] h in DispatchQueue.main.async { self?.panel.fit(height: h) } }
        if let screen = NSScreen.main {
            let f = screen.visibleFrame
            panel.setFrame(NSRect(x: f.maxX - PanelView.width - 20, y: f.maxY - 20 - 200, width: PanelView.width, height: 200), display: false)
        }
        panel.orderFrontRegardless()

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let b = statusItem.button {
            b.image = NSImage(systemSymbolName: "smallcircle.filled.circle", accessibilityDescription: Brand.name)
            b.action = #selector(statusClicked)
            b.target = self
            b.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }

        hotKey = HotKey(keyCode: UInt32(kVK_Space), modifiers: UInt32(optionKey)) { [weak self] in
            self?.session.toggle()
        }
    }

    @objc private func statusClicked() {
        if NSApp.currentEvent?.type == .rightMouseUp {
            let menu = NSMenu()
            menu.addItem(withTitle: session.isRunning ? "Stop session" : "Start session", action: #selector(toggleSession), keyEquivalent: "")
            menu.addItem(withTitle: "Show panel", action: #selector(showPanel), keyEquivalent: "")
            menu.addItem(withTitle: "Settings…", action: #selector(openSettings), keyEquivalent: ",")
            menu.addItem(withTitle: "Open session logs", action: #selector(openLogs), keyEquivalent: "")
            menu.addItem(.separator())
            menu.addItem(withTitle: "Quit \(Brand.name)", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
            menu.items.forEach { if $0.action != #selector(NSApplication.terminate(_:)) { $0.target = self } }
            statusItem.menu = menu
            statusItem.button?.performClick(nil)
            statusItem.menu = nil
        } else {
            panel.isVisible ? panel.orderOut(nil) : panel.orderFrontRegardless()
        }
    }

    @objc private func toggleSession() { session.toggle() }
    @objc private func showPanel() { panel.orderFrontRegardless() }

    func applicationWillTerminate(_ notification: Notification) { session.stop() }
}

/// Global hotkey via Carbon (no extra permission needed).
final class HotKey {
    private static var handlers: [UInt32: () -> Void] = [:]
    private static var installed = false
    private var ref: EventHotKeyRef?
    private let id: UInt32

    init(keyCode: UInt32, modifiers: UInt32, handler: @escaping () -> Void) {
        id = UInt32(HotKey.handlers.count + 1)
        HotKey.handlers[id] = handler
        if !HotKey.installed {
            var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
            InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
                var hk = EventHotKeyID()
                GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                                  nil, MemoryLayout<EventHotKeyID>.size, nil, &hk)
                DispatchQueue.main.async { HotKey.handlers[hk.id]?() }
                return noErr
            }, 1, &spec, nil, nil)
            HotKey.installed = true
        }
        let hkID = EventHotKeyID(signature: OSType(0x474C4445), id: id) // 'GLDE'
        RegisterEventHotKey(keyCode, modifiers, hkID, GetApplicationEventTarget(), 0, &ref)
    }

    deinit { if let ref { UnregisterEventHotKey(ref) } }
}

if CommandLine.arguments.contains("--selftest") { exit(SelfTest.run()) }
if CommandLine.arguments.contains("--cursor-demo") {
    // Draws the agent cursor gliding between a few points for ~6 s. Visual only: no mouse, keys or app changes.
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    let overlay = OverlayController()
    overlay.setActive(true)
    let s = NSScreen.screens.first!.frame
    let stops: [(CGPoint, AgentCursorModel.Kind, String)] = [
        (CGPoint(x: s.width * 0.30, y: s.height * 0.35), .click, "Click “Send”"),
        (CGPoint(x: s.width * 0.62, y: s.height * 0.42), .type, "Typing “hello”"),
        (CGPoint(x: s.width * 0.45, y: s.height * 0.62), .scroll, "Scroll ↓"),
    ]
    for (i, st) in stops.enumerated() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4 + Double(i) * 1.6) {
            overlay.glide(to: st.0, kind: st.1, label: st.2, duration: 0.45)
            if st.1 == .click { DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { overlay.click() } }
            // Capture just a small area around this stop (our own overlay included) to check it renders.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.52) {
                let r = CGRect(x: st.0.x - 120, y: st.0.y - 70, width: 300, height: 170)
                Task.detached {
                    let logURL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/Glide/cursor-demo.log")
                    let img: CGImage
                    do { img = try await ScreenCapture().captureRegion(r, maxWidth: 600, includeSelf: true) }
                    catch { try? "stop \(i): capture failed: \(error) | screenRecording=\(CGPreflightScreenCaptureAccess())\n".write(to: logURL, atomically: true, encoding: .utf8); return }
                    try? "stop \(i): captured \(img.width)x\(img.height)\n".write(to: logURL, atomically: true, encoding: .utf8)
                    let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/Glide/cursor-demo-\(i).png")
                    if let d = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil) {
                        CGImageDestinationAddImage(d, img, nil); CGImageDestinationFinalize(d)
                    }
                }
            }
        }
    }
    DispatchQueue.main.asyncAfter(deadline: .now() + 6) { exit(0) }
    app.run()
}
if let i = CommandLine.arguments.firstIndex(of: "--render-ui"), i + 1 < CommandLine.arguments.count {
    let dir = CommandLine.arguments[i + 1]
    exit(MainActor.assumeIsolated { RenderUI.run(dir: dir) })
}
if let i = CommandLine.arguments.firstIndex(of: "--snapshot-ui"), i + 1 < CommandLine.arguments.count {
    let dir = CommandLine.arguments[i + 1]
    exit(MainActor.assumeIsolated { SnapshotUI.run(dir: dir) })
}
if let i = CommandLine.arguments.firstIndex(of: "--render-icon"), i + 1 < CommandLine.arguments.count {
    let path = CommandLine.arguments[i + 1]
    exit(MainActor.assumeIsolated { AppIconRender.run(path: path) })
}
if let i = CommandLine.arguments.firstIndex(of: "--demo-frames"), i + 1 < CommandLine.arguments.count {
    let dir = CommandLine.arguments[i + 1]
    exit(MainActor.assumeIsolated { DemoFrames.run(dir: dir) })
}
if let i = CommandLine.arguments.firstIndex(of: "--eval") {
    exit(Eval.run(filter: i + 1 < CommandLine.arguments.count ? CommandLine.arguments[i + 1] : nil))
}
if let i = CommandLine.arguments.firstIndex(of: "--plan-test"), i + 1 < CommandLine.arguments.count {
    // `Glide --plan-test "goal"` with GEMINI_API_KEY set: asks the planner about a VS Code screen.
    let ctx = """
    Windows on screen: W1 Code "Welcome — test folder" — full
    Keyboard focus: textarea "Chat Input" in "Copilot Chat"
    App profile: Code is a code editor; panels: Explorer, Editor, Chat; menus: Code, File, Edit, Selection, View, Go, Run, Terminal, Window, Help.
    VS Code open folder: ~/Desktop/test folder
    Menus: File: New Text File ⌘N; Open Folder…; Save ⌘S | Terminal: New Terminal ⌃⇧`; Run Task…
    """
    let t0 = Date()
    let r = Planner.plan(goal: CommandLine.arguments[i + 1], context: ctx, screenshot: nil,
                         apiKey: ProcessInfo.processInfo.environment["GEMINI_API_KEY"] ?? "")
    print(r); print("planner took \(Int(Date().timeIntervalSince(t0) * 1000)) ms")
    exit(r.hasPrefix("error") ? 1 : 0)
}
if CommandLine.arguments.contains("--knowledge-test") {
    // Run via `open -n dist/Glide.app --args --knowledge-test` so it has Glide's Accessibility permission.
    var out = ["== knowledge test \(Date())", "accessibility: \(AXIsProcessTrusted())"]
    let reader = ScreenReader()
    for id in ["com.apple.finder", "com.microsoft.VSCode", "com.google.Chrome"] {
        guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: id).first else { out.append("\(id): not running"); continue }
        let t0 = Date()
        let entries = MenuIndex.entries(pid: app.processIdentifier, fresh: true)
        let ms = Int(Date().timeIntervalSince(t0) * 1000)
        out.append("\(id): \(entries.count) menu items in \(ms) ms")
        out.append("  sample: " + entries.prefix(6).map(\.line).joined(separator: " | "))
        out.append("  search 'new file': " + MenuIndex.search(pid: app.processIdentifier, query: "new file", limit: 4).map(\.line).joined(separator: " | "))
        let t1 = Date()
        let snap = reader.snapshot(pid: app.processIdentifier)
        out.append("  snapshot: \(snap.nodes.count) elements in \(Int(Date().timeIntervalSince(t1) * 1000)) ms; focus: \(snap.focus) editable=\(snap.focusEditable); window: \(snap.windowTitle)")
        if id == "com.microsoft.VSCode" { out.append("  open folder: \(AppKnowledge.vscodeFolder(windowTitle: snap.windowTitle) ?? "unknown")") }
    }
    let tw = Date()
    out.append(Workspace.summary())
    out.append("workspace read in \(Int(Date().timeIntervalSince(tw) * 1000)) ms")
    let tp = Date()
    let probe = StateProbe.capture(reader: reader)
    out.append("probe in \(Int(Date().timeIntervalSince(tp) * 1000)) ms: front=\(probe.frontApp) title=\(probe.windowTitle) focus=\(probe.focus) dialog=\(probe.dialog)")
    if let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier { out.append("state line: " + AppState.line(app: pid)) }
    // Vision marks on the front window.
    let cap = ScreenCapture()
    if let front = Workspace.windows().max(by: { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height }) {
        var img: CGImage?
        var finished = false
        let tc = Date()
        Task.detached { img = try? await cap.captureRegion(front.frame); finished = true }
        while !finished && Date().timeIntervalSince(tc) < 4 { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
        if let img {
            let capMs = Int(Date().timeIntervalSince(tc) * 1000)
            let tv = Date()
            _ = VisionMarks.make(img, region: front.frame, grid: false)     // cold run (model load)
            out.append("vision cold run: \(Int(Date().timeIntervalSince(tv) * 1000)) ms")
            let tv2 = Date()
            let shot = VisionMarks.make(img, region: front.frame, grid: true)
            out.append("vision warm run: \(Int(Date().timeIntervalSince(tv2) * 1000)) ms")
            out.append("vision: captured \(img.width)x\(img.height) in \(capMs) ms; \(shot.marks.count) marks in \(Int(Date().timeIntervalSince(tv) * 1000)) ms; grid \(shot.cols)x\(shot.rows); cell B2 -> \(shot.cell("B2").map { "\(Int($0.x)),\(Int($0.y))" } ?? "nil")")
            out.append("  " + shot.note.prefix(600))
            try? shot.jpeg.write(to: FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/Glide/marked-test.jpg"))
        } else { out.append("vision: capture failed") }
    }
    // Pixel check cost: small capture of the front window.
    if let w = Workspace.windows().first {
        var times: [Int] = []
        for _ in 0..<3 {
            var done = false
            let t = Date()
            Task.detached { _ = try? await cap.captureRegion(w.frame, maxWidth: 320); done = true }
            while !done && Date().timeIntervalSince(t) < 2 { RunLoop.main.run(until: Date().addingTimeInterval(0.005)) }
            times.append(Int(Date().timeIntervalSince(t) * 1000))
        }
        out.append("pixel check capture (320 px) of \(w.id): \(times.map(String.init).joined(separator: ", ")) ms")
    }
    // Phase 4: profile only (no Help search here: it would take over the screen).
    if let finder = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.finder").first {
        out.append(AppProfiles.observe(finder, snapshot: reader.snapshot(pid: finder.processIdentifier)).line)
    }
    let log = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/Glide/knowledge-test.log")
    try? (out.joined(separator: "\n") + "\n").write(to: log, atomically: true, encoding: .utf8)
    exit(0)
}
if CommandLine.arguments.contains("--audio-test") {
    // Starts the mic + speaker path exactly as a session does, for 2 s, and reports.
    let io = AudioIO()
    var bytes = 0, peak: Float = 0
    io.onLevel = { peak = max(peak, $0) }
    do {
        try io.start(inputRate: 16_000, outputRate: 24_000) { bytes += $0.count }
        io.play(pcm16: Data(count: 24_000))   // 0.5 s of silence through the speaker path
        RunLoop.current.run(until: Date().addingTimeInterval(2))
        print("audio OK: echoCancelling=\(io.echoCancelling) captured=\(bytes) bytes (~\(bytes / 32000) s at 16 kHz) peak=\(String(format: "%.3f", peak))")
        io.stop()
        exit(bytes > 0 ? 0 : 1)
    } catch {
        print("audio FAILED: \(error)")
        exit(1)
    }
}
if let i = CommandLine.arguments.firstIndex(of: "--live-test") {
    exit(LiveTest.run(i + 1 < CommandLine.arguments.count ? CommandLine.arguments[i + 1] : "gemini"))
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.run()
