import AppKit
import Combine

struct ChatLine: Identifiable {
    enum Role { case user, assistant, answer, action, system, error }
    let id = UUID()
    let role: Role
    var text: String
}

enum AgentStatus: String {
    case idle = "Idle"
    case connecting = "Connecting…"
    case listening = "Listening"
    case thinking = "Thinking"
    case acting = "Acting"
    case confirming = "Waiting for approval"
}

struct PendingConfirmation: Identifiable {
    let id = UUID()
    let text: String
}

/// Orchestrates provider <-> microphone/speaker <-> screen reader <-> input executor.
/// All @Published state is mutated on the main thread; UI work for actions runs on `exec`.
final class AgentSession: ObservableObject {
    @Published private(set) var status: AgentStatus = .idle
    @Published private(set) var lines: [ChatLine] = []
    @Published private(set) var micLevel: Float = 0
    @Published private(set) var reactionMs: Int?
    @Published private(set) var actionMs: Int?
    @Published private(set) var fastPathMs: Int?
    @Published var confirmation: PendingConfirmation?
    @Published var micMuted = false { didSet { audio.muted = micMuted } }
    /// What the agent is doing right now, in a few words ("Click “Send”"), for the panel. Cleared when idle.
    @Published private(set) var activity = ""

    var isRunning: Bool { status != .idle }

    let settings: SettingsStore
    let overlay: OverlayController

    private var provider: RealtimeProvider?
    private let audio = AudioIO()
    private let reader = ScreenReader()
    private let input = InputController()
    private let capture = ScreenCapture()
    private let exec = DispatchQueue(label: "glide.exec", qos: .userInteractive)
    private let cancelFlag = AtomicFlag()
    private let executing = AtomicFlag()

    private var connected = false
    private var pendingText: [String] = []
    private var liveTask: Task<Void, Never>?
    private var lastFrame: ScreenFrame?
    private var lastSentFingerprint: [UInt8]?
    private var lastContextAt = Date.distantPast
    private var reactionStart: Date?
    /// Last moment the local mic heard voice (for "end of speech -> first action" timing).
    private var lastVoiceAt: Date?
    /// A new user request arrived and its first action hasn't happened yet.
    private var awaitingFirstAction = false
    private var resultSentAt: Date?
    /// Failed action batches since the user's last request (touched only on `exec`).
    private var turnFailures = 0
    /// How often each exact action ran in earlier `act` calls of this request (touched only on `exec`).
    private var turnActionCounts: [String: Int] = [:]
    /// Apps the model has already been briefed on this session (touched only on `exec`).
    private var briefedApps = Set<String>()
    /// Windows already arranged during the current request, so "new window" can reuse the others first.
    private var arrangedWindows: [AXUIElement] = []
    private var lastProbe: StateProbe?
    private var lastStaleNote = ""
    /// True when the current request was typed (typed text is always the user's).
    private var requestIsTyped = false
    /// Continuous scrolling ("keep scrolling until I say stop").
    private var autoScroll: DispatchSourceTimer?
    private let scrollQueue = DispatchQueue(label: "glide.autoscroll")
    /// The last marked screenshot sent to the model (marks and grid cells resolve against it). `exec` only.
    private var lastShot: MarkedShot?
    private var looksInARow = 0
    // Skill recording for the current request (`exec` only).
    private var turnSteps: [[String: String]] = []
    private var turnStepsValid = true
    private var turnBundle: String?
    private var requestBriefed = false
    /// Apps the model has been shown (element list or screenshot) during the current request. `exec` only.
    private var observedThisTurn = Set<pid_t>()
    let memory = TaskMemory()
    private var lastLoggedUser = ""
    private var spokenForRequest = ""
    private var lateAnswerToken = 0
    /// The user's current request, and whether `answer` already showed something for it.
    private var currentRequest = ""
    private var answeredThisTurn = false
    private var lastLoggedAssistant = ""
    private var liveUserLine: UUID?
    private var liveAssistantLine: UUID?
    private var pendingUserText = ""
    private var pendingAssistantText = ""
    private let slog = SessionLog.shared
    private var monitors: [Any] = []
    private var lastEsc = Date.distantPast
    private var targetApp: NSRunningApplication?
    private var appObserver: Any?
    private var confirmSemaphore: DispatchSemaphore?
    private var confirmResult = false
    private var lastRawSnapshot: ScreenSnapshot?

    /// For rendering UI previews (--render-ui) only.
    func setPreview(status: AgentStatus, activity: String, lines: [ChatLine], micLevel: Float, reaction: Int?, confirmation: String?) {
        self.status = status; self.activity = activity; self.lines = lines; self.micLevel = micLevel
        self.reactionMs = reaction
        self.confirmation = confirmation.map { PendingConfirmation(text: $0) }
    }

    init(settings: SettingsStore, overlay: OverlayController) {
        self.settings = settings
        self.overlay = overlay
        appObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] n in
            guard let app = n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  app.processIdentifier != ProcessInfo.processInfo.processIdentifier else { return }
            self?.targetApp = app
        }
        if let f = NSWorkspace.shared.frontmostApplication, f.processIdentifier != getpid() { targetApp = f }
    }

    // MARK: - Session lifecycle

    /// Set while reconnecting after a dropped connection: same log file, same task memory.
    private var reconnecting = false
    private var reconnectAttempts = 0
    private var connectedAt = Date.distantPast

    func start() {
        guard !isRunning else { return }
        let kind = settings.provider
        guard let key = settings.apiKey(for: kind) else {
            log(.error, "Add your \(kind.displayName) key in Settings (or set \(kind.envVar)).")
            return
        }
        if !Permissions.accessibility {
            Permissions.requestAccessibility()
            log(.error, "Grant Accessibility permission (System Settings › Privacy & Security), then start again.")
            return
        }
        let p = ProviderFactory.make(kind)
        p.onEvent = { [weak self] in self?.handle($0) }
        provider = p
        connected = false
        reader.resetRefs()
        exec.async { self.briefedApps.removeAll() }
        status = .connecting
        if !reconnecting { slog.begin(provider: kind.displayName, model: settings.model(for: kind)) }
        log(.system, "\(reconnecting ? "Reconnecting" : "Connecting") to \(kind.displayName) (\(settings.model(for: kind)))…")
        let memoryNote = reconnecting ? "\n\nThe connection was restored mid-session. " + memory.context() : ""
        p.connect(SessionConfig(
            model: settings.model(for: kind),
            apiKey: key,
            instructions: AgentTools.fullInstructions(provider: kind) + memoryNote,
            tools: AgentTools.all,
            voice: settings.voice.isEmpty ? nil : settings.voice,
            speak: settings.speakReplies
        ))
    }

    func stop(reason: String? = nil) {
        stopAutoScroll()
        if !(reason?.hasPrefix("Connection lost") ?? false) { reconnecting = false }   // a real stop cancels any reconnect
        guard isRunning else { return }
        cancelFlag.set(true)
        resolveConfirmation(false)
        provider?.onEvent = nil
        provider?.disconnect()
        provider = nil
        audio.stop()
        liveTask?.cancel(); liveTask = nil
        removeMonitors()
        overlay.setActive(false)
        connected = false
        status = .idle
        micLevel = 0
        pendingText.removeAll()
        flushTranscripts()
        log(.system, reason ?? "Session ended.")
        if !reconnecting { slog.end(reason ?? "stopped by user") }
    }

    func toggle() { isRunning ? stop() : start() }

    /// Typed command. Fast path runs locally; everything else goes to the model with fresh screen context.
    func submit(_ text: String) {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        log(.user, t)
        requestIsTyped = true
        newUserTurn(t)
        currentRequest = t
        memory.newRequest(t)

        if let actions = FastPath.match(t) {
            let t0 = Date()
            exec.async { [weak self] in
                guard let self else { return }
                self.ensureTargetFront()
                let results = actions.map { self.perform($0) }
                let ok = !results.contains { $0.hasPrefix("error") }
                DispatchQueue.main.async {
                    if ok {
                        self.fastPathMs = Int(Date().timeIntervalSince(t0) * 1000)
                        self.log(.action, "⚡ \(results.joined(separator: "; ")) — local, \(self.fastPathMs!) ms")
                    } else {
                        self.sendToModel(t)
                    }
                }
            }
            return
        }
        sendToModel(t)
    }

    private func sendToModel(_ t: String) {
        guard isRunning else {
            pendingText.append(t)
            start()
            return
        }
        guard connected, let provider else { pendingText.append(t); return }
        provider.cancelResponse()
        reactionStart = Date()
        awaitingFirstAction = true
        status = .thinking
        exec.async { [weak self] in
            guard let self else { return }
            let snap = self.reader.snapshot(pid: self.targetPid())
            self.lastRawSnapshot = snap
            self.observedThisTurn.insert(self.targetPid() ?? 0)
            let msg = "\(self.situation(snap, full: true))\nCurrent screen:\n\(snap.text)\(self.appBrief(snap))\(self.requestBrief())\n\nUser request: \(t)"
            self.slog.write("SCREEN", "sent \(snap.nodes.count) elements with typed request")
            DispatchQueue.main.async { provider.sendText(msg) }
            if snap.isThin, Permissions.screenRecording, let f = self.captureNow() {
                provider.sendImage(jpeg: f.jpeg, note: self.imageNote(f))
            }
        }
    }

    // MARK: - Provider events

    private func handle(_ e: ProviderEvent) {
        switch e {
        case .connected:
            guard !connected else { return }
            connected = true
            connectedAt = Date()
            if reconnecting { reconnecting = false; slog.write("EVENT", "reconnected") }
            status = .listening
            overlay.setActive(true)
            installMonitors()
            startAudio()
            startLiveVideo()
            log(.system, "Connected. Talk, or type below. Esc Esc stops.")
            let queued = pendingText; pendingText.removeAll()
            queued.forEach(sendToModel)

        case .disconnected(let why):
            if isRunning {
                // Network drops and server session limits: reconnect quietly (up to 3 times in a row).
                if Date().timeIntervalSince(connectedAt) > 60 { reconnectAttempts = 0 }
                if reconnectAttempts < 3 {
                    reconnectAttempts += 1
                    slog.write("EVENT", "connection lost (\(why ?? "?")): reconnecting, attempt \(reconnectAttempts)")
                    reconnecting = true
                    stop(reason: "Connection lost — reconnecting…")
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                        guard let self, self.reconnecting else { return }
                        self.start()
                    }
                } else {
                    log(.error, "Disconnected\(why.map { ": \($0)" } ?? "").")
                    stop(reason: "Session ended after disconnect.")
                }
            }

        case .error(let msg):
            log(.error, msg)

        case .userSpeechStarted:
            stopAutoScroll()
            slog.write("EVENT", "you started speaking")
            audio.flushPlayback()
            if status != .acting { status = .listening }
            pushScreenContext()

        case .userSpeechStopped:
            slog.write("EVENT", "you stopped speaking")
            reactionStart = Date()
            if status != .acting { status = .thinking }

        case .userTranscript(let t, let final):
            guard !t.isEmpty else { return }
            if liveUserLine == nil { requestIsTyped = false; newUserTurn(t); reactionStart = nil; awaitingFirstAction = true; memory.newRequest(t) }
            else { memory.updateCurrent(t) }
            upsert(&liveUserLine, role: .user, text: t)
            pendingUserText = t
            currentRequest = t
            if final { liveUserLine = nil; flushTranscripts() }

        case .assistantTranscript(let t, let final):
            // The model's own speech is only logged; to tell the user something it must call `answer`.
            if settings.showActivity { upsert(&liveAssistantLine, role: .assistant, text: t) }
            pendingAssistantText = t
            spokenForRequest = t
            // The user asked something and the model only *spoke* the answer (often after its turn ended):
            // once the speech settles for 1.5 s, show it.
            if !answeredThisTurn, Self.looksLikeQuestion(currentRequest) {
                lateAnswerToken += 1
                let token = lateAnswerToken
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                    guard let self, token == self.lateAnswerToken, !self.answeredThisTurn else { return }
                    let spoken = self.spokenForRequest.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard spoken.count > 8, !spoken.lowercased().hasPrefix("done") else { return }
                    self.answeredThisTurn = true
                    self.log(.answer, spoken)
                }
            }
            if final { liveAssistantLine = nil; flushTranscripts() }

        case .assistantAudio(let d):
            if settings.speakReplies { audio.play(pcm16: d) }

        case .toolCall(let call):
            var timing = ""
            if awaitingFirstAction {
                awaitingFirstAction = false
                if let s = reactionStart {   // typed: from Enter to first action
                    reactionMs = Int(Date().timeIntervalSince(s) * 1000)
                    timing = "  (first action \(reactionMs!) ms after you pressed Enter)"
                } else if let v = lastVoiceAt {   // spoken: from the end of your voice to first action
                    let ms = Int(Date().timeIntervalSince(v) * 1000)
                    reactionMs = max(0, ms)
                    timing = ms < 150 ? "  (acted while you were still speaking)" : "  (first action \(ms) ms after you stopped speaking)"
                }
                reactionStart = nil
            } else if let r = resultSentAt {
                timing = "  (next step \(Int(Date().timeIntervalSince(r) * 1000)) ms after last result)"
            }
            flushTranscripts()
            slog.write("TOOL", "\(call.name) \(SessionLog.json(call.arguments))" + timing)
            status = .acting
            run(call)

        case .turnDone:
            liveAssistantLine = nil
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
                if self?.status != .acting { self?.activity = "" }
            }
            // Fallback: the user asked a question but the model only spoke the answer. Show it.
            let spoken = pendingAssistantText.trimmingCharacters(in: .whitespacesAndNewlines)
            if !answeredThisTurn, Self.looksLikeQuestion(currentRequest), spoken.count > 8,
               !spoken.lowercased().hasPrefix("done") {
                answeredThisTurn = true
                log(.answer, spoken)
            }
            flushTranscripts()
            slog.write("EVENT", "model turn done")
            if status != .acting && status != .confirming { status = .listening }
        }
    }

    /// Before the model starts thinking about a new utterance, hand it the current element list
    /// so it usually needs no `look` round trip.
    private func pushScreenContext() {
        guard let provider, Date().timeIntervalSince(lastContextAt) > 1.0 else { return }
        lastContextAt = Date()
        if provider.supportsLiveVideo {
            sendLiveFrame(force: true)
            return
        }
        exec.async { [weak self] in
            guard let self else { return }
            let snap = self.reader.snapshot(pid: self.targetPid())
            self.lastRawSnapshot = snap
            provider.addContext("Current screen (auto-attached):\n\(snap.text)")
        }
    }

    // MARK: - Tool execution

    private func run(_ call: ToolCall) {
        let t0 = Date()
        exec.async { [weak self] in
            guard let self else { return }
            self.cancelFlag.set(false)
            self.executing.set(true)
            let (output, image) = self.execute(call)
            self.executing.set(false)
            DispatchQueue.main.async {
                self.actionMs = Int(Date().timeIntervalSince(t0) * 1000)
                self.slog.write("RESULT", "\(call.name) took \(self.actionMs!) ms" + (image != nil ? " (+screenshot)" : "") + "\n" + SessionLog.clip(output))
                guard let provider = self.provider else { return }
                provider.sendToolResult(call, output: output, image: image)
                self.resultSentAt = Date()
                if self.status == .acting { self.status = .thinking }
            }
        }
    }

    /// Runs on `exec`.
    private func execute(_ call: ToolCall) -> (String, Data?) {
        let args = call.arguments
        // Background speech guard: never act on speech clearly in a language the user doesn't use.
        if ["act", "run_skill"].contains(call.name), !requestIsTyped, !Language.isAllowed(memory.currentRequest) {
            let lang = Language.detect(memory.currentRequest).map { "\($0.code)" } ?? "?"
            logAsync(.action, "🔇 ignored background speech (\(lang)): \(memory.currentRequest.prefix(60))")
            return ("IGNORED: \"\(memory.currentRequest.prefix(60))\" is background speech in another language (\(lang)), not the user. " +
                    "Nothing was done. Do nothing and say nothing.", nil)
        }
        switch call.name {
        case "look":
            looksInARow += 1
            if looksInARow > 3 {
                return ("You have looked \(looksInARow - 1) times in a row. Do not look again: act on what you saw (marks, cells, refs), " +
                        "or use `answer` to tell the user in a few words what is blocking you.", nil)
            }
            let snap = reader.snapshot(pid: targetPid())
            lastRawSnapshot = snap
            let brief = appBrief(snap) + requestBrief()
            observedThisTurn.insert(targetPid() ?? 0)
            let ctx = situation(snap, full: true) + "\n"
            // Zoom: a window, a mark, or an x,y,width,height box, captured magnified with a fine grid.
            var zoomRegion: CGRect?
            if let z = args["zoom"] as? String {
                if let v = Workspace.find(z) { zoomRegion = v.frame }
                else if let p = lastShot?.marks[z] { zoomRegion = CGRect(x: p.x - 160, y: p.y - 100, width: 320, height: 200) }
                else if let p = lastShot?.cell(z), let s = lastShot {
                    let cw = s.region.width / CGFloat(max(1, s.cols)), ch = s.region.height / CGFloat(max(1, s.rows))
                    zoomRegion = CGRect(x: p.x - cw * 1.5, y: p.y - ch * 1.5, width: cw * 3, height: ch * 3)
                }
            } else if let x = num(args["x"]), let y = num(args["y"]), let w = num(args["width"]), let h = num(args["height"]) {
                zoomRegion = CGRect(x: x, y: y, width: w, height: h)
            }
            if let zr = zoomRegion, let shot = captureMarked(region: zr, grid: true) {
                logAsync(.action, "🔍 zoom on \(Int(zr.minX)),\(Int(zr.minY)) \(Int(zr.width))x\(Int(zr.height))")
                return (ctx + "Zoomed view.\n" + shot.note, shot.jpeg)
            }
            let wantImage = (args["with_image"] as? Bool ?? false) || snap.isThin
            if wantImage, let shot = captureMarked(grid: args["grid"] as? Bool) {
                logAsync(.action, "👁 look + marked screenshot")
                return (ctx + snap.text + "\n" + shot.note + brief, shot.jpeg)
            }
            logAsync(.action, "👁 look (\(snap.nodes.count) elements)")
            return (ctx + snap.text + brief, nil)

        case "plan":
            let goal = (args["goal"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? memory.currentRequest
            guard let key = settings.apiKey(for: .geminiLive) else {
                return ("The planner needs a Gemini API key (Settings). Continue step by step without it.", nil)
            }
            let snap = reader.snapshot(pid: targetPid())
            let shot = captureMarked()
            let ctx = situation(snap, full: true) + "\n" + snap.text + appBrief(snap) +
                (NSWorkspace.shared.frontmostApplication.flatMap { AppProfiles.load($0.bundleIdentifier ?? "") }.map { "\n" + $0.line } ?? "") +
                "\nMenus:\n" + (NSWorkspace.shared.frontmostApplication.map { MenuIndex.summary(pid: $0.processIdentifier, maxChars: 3000) } ?? "") +
                (shot.map { "\n" + $0.note } ?? "")
            logAsync(.action, "🧠 planning: \(goal.prefix(80))")
            let t0 = Date()
            let plan = Planner.plan(goal: goal, context: ctx, screenshot: shot?.jpeg, apiKey: key,
                                    models: settings.plannerModel.isEmpty ? Planner.defaultModels : [settings.plannerModel] + Planner.defaultModels)
            slog.write("PLAN", "\(Int(Date().timeIntervalSince(t0) * 1000)) ms\n" + plan)
            if plan.hasPrefix("error") { return (plan + ". Continue step by step on your own, carefully.", nil) }
            return (plan + "\n\nCarry out this plan now, one act call per step or batching safe steps. After each step compare the " +
                    "result's checks with the plan's 'check:'. If a check fails, undo if needed and adapt; don't skip ahead.", nil)

        case "help":
            guard let app = targetApp ?? NSWorkspace.shared.frontmostApplication else { return ("error: no app in front", nil) }
            let q = (args["query"] as? String ?? "").trimmingCharacters(in: .whitespaces)
            guard !q.isEmpty else { return ("error: help needs query", nil) }
            if NSWorkspace.shared.frontmostApplication?.processIdentifier != app.processIdentifier {
                app.activate(); waitUntilFrontmost(app.processIdentifier, timeout: 1.0)
            }
            logAsync(.action, "❓ help search: \(q)")
            return (HelpSearch.run(pid: app.processIdentifier, query: q, typeText: { self.input.type($0) },
                                   pressEsc: { self.input.press(keyCode: 53) }), nil)

        case "run_skill":
            guard let id = args["id"] as? String, let sk = Skills.get(id) else { return ("error: unknown skill", nil) }
            if let app = NSRunningApplication.runningApplications(withBundleIdentifier: sk.bundleID).first,
               NSWorkspace.shared.frontmostApplication?.processIdentifier != app.processIdentifier {
                app.activate(); waitUntilFrontmost(app.processIdentifier, timeout: 1.5)
                targetApp = app
            }
            var snap = reader.snapshot(pid: targetPid())
            var resolved: [[String: Any]] = []
            for st in sk.steps {
                var a: [String: Any] = [:]
                for (k, v) in st where !k.hasPrefix("find_") {
                    a[k] = v == "true" ? true : v == "false" ? false : (Double(v).map { $0 as Any } ?? v)
                    if ["text", "keys", "path", "url", "app", "content", "command", "position"].contains(k) { a[k] = v }
                }
                if let label = st["find_label"] {
                    let role = st["find_role"] ?? ""
                    if let n = snap.nodes.values.first(where: { $0.label == label && $0.role == role }) ?? snap.nodes.values.first(where: { $0.label == label }) {
                        a["ref"] = n.ref
                    } else {
                        Skills.forget(sk.id)
                        return ("Skill \(sk.id) no longer matches the screen (\"\(label)\" not found) and was forgotten. Do the task normally.", nil)
                    }
                }
                resolved.append(a)
            }
            Skills.markUsed(sk.id)
            logAsync(.action, "⚡ replaying skill \(sk.id) (\(resolved.count) steps)")
            // Run it through the normal, verified act path. Element refs are re-resolved per step.
            let (out, img) = execute(ToolCall(id: call.id, name: "act", arguments: ["actions": resolved]))
            snap = reader.last ?? snap
            return ("Replayed skill \(sk.id).\n" + out, img)

        case "menus":
            guard let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier else { return ("error: no app in front", nil) }
            let q = (args["query"] as? String ?? "").trimmingCharacters(in: .whitespaces)
            if q.isEmpty { return ("Menus:\n" + MenuIndex.summary(pid: pid, maxChars: 6000), nil) }
            let hits = MenuIndex.search(pid: pid, query: q).map(\.line)
            return (hits.isEmpty ? "No menu item matches '\(q)'." : hits.joined(separator: "\n"), nil)

        case "act":
            looksInARow = 0
            var actions = (args["actions"] as? [[String: Any]]) ?? []
            if actions.isEmpty, let one = args["actions"] as? [String: Any] { actions = [one] }   // model sent an object, not a list
            guard !actions.isEmpty else { return ("error: no actions", nil) }

            // Repeat blocker: the model sometimes re-sends actions that already worked (cmd+w x6, open_app x25).
            // An exact action already run in an earlier call of this request is skipped, not repeated.
            let sig: ([String: Any]) -> String = { SessionLog.json($0) }
            let limit: ([String: Any]) -> Int = { a in
                switch (a["do"] as? String ?? "").lowercased() {
                case "scroll", "wait": return 50
                case "click", "double_click": return 2
                default: return 1
                }
            }
            // Closing/quitting is done once per request: block it in any later call of the same request.
            let isClose: ([String: Any]) -> Bool = { a in
                let k = (a["do"] as? String ?? "").lowercased()
                let keys = ((a["keys"] as? String) ?? (k == "key" ? a["command"] as? String : nil) ?? "").lowercased()
                let pos = ((a["position"] as? String) ?? (a["command"] as? String) ?? "").lowercased()
                let menuPath = (a["path"] as? String ?? "").lowercased()
                return (k == "key" && (keys.contains("cmd+q") || keys.contains("cmd+w"))) || (k == "window" && pos == "close") ||
                    (k == "menu" && (menuPath.contains("close") || menuPath.contains("quit")))
            }
            if (turnActionCounts["__closed"] ?? 0) > 0, actions.contains(where: isClose) {
                actions.removeAll(where: isClose)
                logAsync(.action, "⏭ blocked a second close/quit in the same request")
                if actions.isEmpty {
                    return ("Already closed for this request, so nothing more was closed. The request is complete. Say \"Done.\" and end your turn.", nil)
                }
            }
            let skipped = actions.filter { (turnActionCounts[sig($0)] ?? 0) >= limit($0) }
            if !skipped.isEmpty {
                actions = actions.filter { (turnActionCounts[sig($0)] ?? 0) < limit($0) }
                logAsync(.action, "⏭ skipped \(skipped.count) repeated action(s)")
                if actions.isEmpty {
                    return ("Already done: these exact actions already ran for this request, so they were NOT repeated. " +
                            "The request is complete. Say \"Done.\" and end your turn. Do not call any tool again until the user asks for something new.", nil)
                }
            }
            // A new-window action opens its own window: a bare ⌘N right before it would make an extra one.
            if actions.contains(where: { ($0["do"] as? String) == "window" && ($0["new_window"] as? Bool) == true }) {
                let before = actions.count
                actions.removeAll { ($0["do"] as? String) == "key" && (($0["keys"] as? String) ?? "").lowercased() == "cmd+n" }
                if actions.count != before { logAsync(.action, "⏭ dropped \(before - actions.count) extra ⌘N (new_window already opens a window)") }
            }
            ensureTargetFront()
            // Explore first: clicking raw coordinates in an app nobody has looked at this request is a blind guess.
            let frontPid = targetPid() ?? 0
            let blind = actions.contains { a in
                let k = (a["do"] as? String ?? "").lowercased()
                return ["click", "double_click", "right_click", "drag"].contains(k) && a["ref"] == nil && a["mark"] == nil && a["x"] != nil
            }
            if blind && !observedThisTurn.contains(frontPid) {
                observedThisTurn.insert(frontPid)
                let snap = reader.snapshot(pid: frontPid)
                lastRawSnapshot = snap
                logAsync(.action, "🛑 blind click blocked: showing the screen first")
                let head = "NOT RUN: you tried to click coordinates in an app you haven't looked at during this request. " +
                    "Here is the screen. Re-issue the actions using refs (or marks / x,y read from this view).\n\n" + situation(snap) + "\n" + snap.text
                if let f = captureMarked() { return (head + "\n" + f.note, f.jpeg) }
                return (head, nil)
            }
            let before = reader.last
            var results: [String] = []
            var warnings = 0
            let canvas = before?.isThin ?? false
            for (i, a) in actions.enumerated() {
                if cancelFlag.isSet {
                    results.append("STOPPED: the user took control. Remaining actions were not run (they can be re-sent). Wait for the user.")
                    break
                }
                // Verify every action: probe the state before and after, and say what actually changed.
                let kindNow = (a["do"] as? String ?? "").lowercased()
                // Visual actions are also checked by pixels of the window they act in: scrolling, drawing, terminals
                // and canvases change pixels without changing any element or text the AX check can see.
                let wantPixels = ["click", "double_click", "right_click", "drag", "key", "type", "scroll"].contains(kindNow)
                let pixRegion = wantPixels ? actionWindowFrame(a) : nil
                let p0 = StateProbe.capture(reader: reader, pixels: pixRegion.flatMap { windowFingerprint($0) })
                let refNode = (a["ref"] as? String).flatMap { reader.node($0) }
                var r = perform(a)
                r += lastStaleNote
                let ran = !(r.hasPrefix("error") || r.hasPrefix("rejected"))
                if ran {
                    turnActionCounts[sig(a), default: 0] += 1       // only actions that really ran count as "done"
                    if isClose(a) { turnActionCounts["__closed"] = 1 }
                    if !["wait", "remember", "write_file", "answer"].contains(kindNow) {
                        usleep(90_000)
                        if kindNow == "scroll" || kindNow == "drag" { usleep(120_000) }   // let smooth scrolling / redraw land
                        let p1 = StateProbe.capture(reader: reader, pixels: pixRegion.flatMap { windowFingerprint($0) })
                        let ch = StateProbe.changes(p0, p1)
                        if ch.isEmpty {
                            let quietOK = ["system", "open_url", "menu", "open_file"].contains(kindNow) || r.hasPrefix("already in front")
                            r += quietOK ? " → (no change seen in the app in front)" : " → ⚠︎ NO VISIBLE CHANGE: this may not have worked"
                            if !quietOK { warnings += 1 }
                        } else {
                            r += " → " + ch.joined(separator: "; ")
                        }
                        if kindNow == "type", p0.focusValue == p1.focusValue, p0.focusValueLength == p1.focusValueLength, p1.focus == p0.focus,
                           !ch.contains("window pixels changed") {
                            r += " ⚠︎ the text did not show up in the focused field"
                            warnings += 1
                        }
                        lastProbe = p1
                    }
                }
                results.append("\(i + 1). \(r)")
                if ran, !r.contains("⚠︎"), let step = Skills.sanitize(a, node: refNode) {
                    turnSteps.append(step)
                    // A skill belongs to the app it acted on, not whatever was in front when the request began.
                    if let app = (a["app"] as? String).flatMap({ AppLauncher.resolve($0).running?.bundleIdentifier })
                        ?? NSWorkspace.shared.frontmostApplication?.bundleIdentifier { turnBundle = app }
                } else { turnStepsValid = false }
                if !ran { break }
                let d = settings.actionSpeed.interActionDelay
                if d > 0, i < actions.count - 1 { usleep(useconds_t(d * 1_000_000)) }
            }
            logAsync(.action, results.joined(separator: "\n"))
            memory.record(results.map { line -> String in
                let l = line.replacingOccurrences(of: #"^\d+\. "#, with: "", options: .regularExpression)
                return String(l.prefix(70))
            }.joined(separator: ", "))
            var stopNote = ""
            if results.contains(where: { $0.contains(". error") || $0.hasPrefix("error") }) || warnings > 0 {
                turnFailures += 1
                if turnFailures >= 2 {
                    stopNote = turnFailures == 2
                        ? "\n\nSTOP GUESSING: this request has failed twice. Call the `plan` tool now (a stronger model will look at the " +
                          "screen and plan it), then follow that plan."
                        : "\n\nSTOP: this request keeps failing even with a plan. Tell the user in under 8 words what you couldn't do, then wait."
                }
            }
            // Mac controls and window moves don't change the app's contents: skip the screen re-read.
            let nonUI: Set<String> = ["system", "window", "wait"]
            if warnings > 0 && stopNote.isEmpty {
                stopNote = "\n\nCHECK: \(warnings) action(s) showed no effect or an unexpected one. Look at the screen; if something unintended " +
                    "changed (menu, dialog, wrong text), use act do=\"undo\" first, then try a DIFFERENT approach. Don't repeat the same action."
            }
            let doneHint = stopNote.isEmpty ? "\n\nIf the user's request is now complete, say \"Done.\" and end your turn. Never repeat an action that succeeded." : ""
            if actions.allSatisfy({ nonUI.contains(($0["do"] as? String ?? "").lowercased()) }) {
                let nowSnap = reader.snapshot(pid: targetPid())
                return ("Results:\n" + results.joined(separator: "\n") + stopNote + doneHint + "\n\n" + situation(nowSnap) + appBrief(nowSnap) + requestBrief(), nil)
            }
            let after = settle(previous: before)
            observedThisTurn.insert(targetPid() ?? 0)
            var out = "Results:\n" + results.joined(separator: "\n") + stopNote + doneHint + "\n\n" + situation(after) + "\n" + ScreenReader.diff(old: before, new: after) + appBrief(after) + requestBrief()
            let wantImage = (args["then_image"] as? Bool ?? false) || after.isThin
            if wantImage, let shot = captureMarked() {
                out += "\n" + shot.note
                return (out, shot.jpeg)
            }
            return (out, nil)

        case "answer":
            let text = (args["text"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return ("error: answer needs text", nil) }
            // Quiet by design: confirmations ("Spotify is now open") are never shown, only answers the user asked for,
            // clarifying questions and short failure notes.
            let lower = text.lowercased()
            let isFailure = ["couldn't", "could not", "can't", "cannot", "failed", "unable", "not found", "no such", "isn't open"].contains { lower.contains($0) }
            if !Self.looksLikeQuestion(memory.currentRequest) && !text.contains("?") && !isFailure {
                slog.write("ANSWER", text + "  (not shown: the user didn't ask for information)")
                return ("Not shown: the user didn't ask a question, and confirmations are never shown. End your turn.", nil)
            }
            DispatchQueue.main.async { self.answeredThisTurn = true; self.log(.answer, text) }
            return ("Shown to the user. Now end your turn.", nil)

        case "highlight":
            var rect: CGRect?
            if let ref = args["ref"] as? String, let n = reader.node(ref) { rect = n.frame }
            else if let x = num(args["x"]), let y = num(args["y"]) {
                rect = CGRect(x: x, y: y, width: num(args["width"]) ?? 40, height: num(args["height"]) ?? 40)
            }
            guard let rect else { return ("error: give ref or x,y", nil) }
            let label = args["label"] as? String ?? ""
            DispatchQueue.main.async { self.overlay.highlight(rect, label: label) }
            return ("highlighted", nil)

        default:
            return ("error: unknown tool \(call.name)", nil)
        }
    }

    /// Execute one action dictionary. Runs on `exec`.
    private func perform(_ a: [String: Any]) -> String {
        var kind = (a["do"] as? String ?? "").lowercased()
        if kind == "click", let t = a["text"] as? String, !t.isEmpty { kind = "type" }   // model meant "type into"
        // Any action can name the window it is meant for ("W3" or "top_left"): bring exactly that one forward first.
        if let spec = (a["window_id"] as? String) ?? (kind == "window" ? nil : a["target"] as? String), kind != "window" {
            guard let v = Workspace.find(spec) else { return "error: no window \(spec). " + Workspace.summary() }
            Workspace.focus(v) { self.input.click(at: $0) }
            targetApp = NSRunningApplication(processIdentifier: v.pid)
            _ = reader.snapshot(pid: v.pid)    // refresh refs for the new window
        }
        if kind == "undo" { return undoLast() }
        let ref = a["ref"] as? String
        var node = ref.flatMap { reader.node($0) }
        var staleNote = ""
        defer { lastStaleNote = staleNote }
        if let ref, node == nil {
            // The page changed since the model saw this ref: re-read and find the same element by role + label.
            _ = reader.snapshot(pid: targetPid())
            if let n = reader.node(ref) ?? reader.resolveStale(ref) {
                node = n
                if n.ref != ref { staleNote = " (ref \(ref) was outdated; used \(n.ref) \"\(n.label.prefix(30))\")" }
            }
        }
        if ref != nil && node == nil && ["click", "double_click", "right_click", "set_value"].contains(kind) {
            return "error: unknown ref \(ref!) — call look to refresh"
        }
        var point: CGPoint? = node.map { CGPoint(x: $0.frame.midX, y: $0.frame.midY) }
        if point == nil, let m = a["mark"] as? String {
            guard let p = lastShot?.marks[m] else { return "error: unknown mark \(m): take a new look with_image" }
            point = p
        }
        if point == nil, let c = a["cell"] as? String {
            guard let p = lastShot?.cell(c) else { return "error: unknown grid cell \(c): look with grid first" }
            point = p
        }
        if point == nil, let x = num(a["x"]), let y = num(a["y"]) {
            let p = CGPoint(x: x, y: y)
            point = (a["space"] as? String == "image") ? (lastFrame?.toScreen(p) ?? p) : p
        }
        let appName = NSWorkspace.shared.frontmostApplication?.localizedName ?? ""
        let what = node.map { "\($0.ref) \"\($0.label.prefix(40))\"" } ?? point.map { "(\(Int($0.x)),\(Int($0.y)))" } ?? ""

        // Safety review.
        if settings.confirmRiskyActions {
            var label = node?.label ?? point.flatMap { ["click", "double_click"].contains(kind) ? Safety.labelAt($0) : nil }
            var text = a["text"] as? String
            var submit = a["submit"] as? Bool ?? false
            if kind == "menu" { label = a["path"] as? String }
            if kind == "delete_file" { text = ((a["path"] as? String ?? "") as NSString).expandingTildeInPath }
            // Quitting or closing with unsaved work loses it: always ask (any app).
            if let front = NSWorkspace.shared.frontmostApplication {
                let keys = ((a["keys"] as? String) ?? (a["command"] as? String) ?? "").lowercased()
                let closing = (kind == "key" && keys.contains("cmd+q")) ||
                    (kind == "window" && ((a["position"] as? String) ?? (a["command"] as? String)) == "close") ||
                    (kind == "key" && keys.contains("cmd+w"))
                if closing, Safety.hasUnsavedWork(pid: front.processIdentifier, onlyFocused: !keys.contains("cmd+q")) {
                    if !confirm("Close \(front.localizedName ?? "the app") with UNSAVED changes") { return "rejected by user: has unsaved changes" }
                }
            }
            if kind == "write_file" {
                let p = ((a["path"] as? String ?? "") as NSString).expandingTildeInPath
                text = p; submit = (a["overwrite"] as? Bool ?? false) && FileManager.default.fileExists(atPath: p)
            }
            if let desc = Safety.review(kind: kind, label: label, keys: a["keys"] as? String,
                                        text: text, submit: submit, app: appName) {
                if !confirm(desc) { return "rejected by user: \(desc)" }
            }
        }

        showCursor(kind: kind, a: a, point: point, node: node)
        switch kind {
        case "click", "double_click", "right_click":
            guard let p = point else { return "error: \(kind) needs ref or x,y" }
            DispatchQueue.main.async { self.overlay.click() }
            if kind == "click", let n = node, n.canPress,
               AXUIElementPerformAction(n.element, kAXPressAction as CFString) == .success {
                return "pressed \(what)"
            }
            input.click(at: p, button: kind == "right_click" ? .right : .left, count: kind == "double_click" ? 2 : 1)
            return "\(kind) \(what)"

        case "type":
            let text = a["text"] as? String ?? ""
            if let n = node {
                if AXUIElementSetAttributeValue(n.element, kAXFocusedAttribute as CFString, kCFBooleanTrue) != .success {
                    input.click(at: CGPoint(x: n.frame.midX, y: n.frame.midY))
                }
                usleep(30_000)
            } else if let p = point {
                input.click(at: p); usleep(30_000)
            }
            // Know where the text will land before typing it.
            let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0
            let axApp = AXUIElementCreateApplication(pid)
            let (focusText, editable) = reader.describeFocus(axApp)
            if node == nil && point == nil && !editable {
                return "error: nothing editable has keyboard focus (focus: \(focusText)). Target the field with ref, or use write_file for file content."
            }
            if a["clear"] as? Bool == true { input.keyCombo("cmd+a"); input.press(keyCode: 51) }
            // Long or multi-line text is pasted: much faster, and editors don't auto-indent / auto-close it.
            if text.count > 40 || text.contains("\n") { paste(text) } else { input.type(text) }
            if a["submit"] as? Bool == true { input.press(keyCode: 36) }
            return "typed \(text.count) chars into \(what.isEmpty ? focusText : what)\(a["submit"] as? Bool == true ? " + Return" : "")"

        case "set_value":
            guard let n = node else { return "error: set_value needs ref" }
            let r = AXUIElementSetAttributeValue(n.element, kAXValueAttribute as CFString, (a["text"] as? String ?? "") as CFString)
            return r == .success ? "set value of \(what)" : "error: element refused set_value (use type)"

        case "key":
            let keys = ((a["keys"] as? String) ?? (a["command"] as? String) ?? "").split(separator: " ").map(String.init)
            guard !keys.isEmpty else { return "error: key needs keys" }
            // Keys go to the named app, never to whatever happens to be in front (cmd+q once quit the wrong app).
            if let name = a["app"] as? String, !name.isEmpty {
                guard let target = AppLauncher.resolve(name).running else { return "error: \(name) is not running (already closed?)" }
                if NSWorkspace.shared.frontmostApplication?.processIdentifier != target.processIdentifier {
                    target.activate()
                    waitUntilFrontmost(target.processIdentifier, timeout: 1.0)
                }
                targetApp = target
            }
            if keys.contains(where: { $0.lowercased() == "cmd+q" }),
               let front = NSWorkspace.shared.frontmostApplication,
               ["com.ashixlab.glide", "com.anthropic.claudefordesktop", "com.apple.Terminal", "com.googlecode.iterm2"].contains(front.bundleIdentifier ?? ""),
               (a["app"] as? String).map({ AppLauncher.resolve($0).running?.processIdentifier != front.processIdentifier }) ?? true {
                return "error: refusing to quit \(front.localizedName ?? "this app") because the user didn't name it"
            }
            for k in keys {
                if !input.keyCombo(k) { return "error: unknown key '\(k)'" }
                usleep(15_000)
            }
            return "pressed \(keys.joined(separator: " "))"

        case "scroll":
            let dir = a["direction"] as? String ?? "down"
            if a["continuous"] as? Bool == true {
                startAutoScroll(direction: dir, speed: a["speed"] as? String ?? "normal", at: point ?? windowCenter())
                return "scrolling \(dir) continuously until the user says stop or speaks (max 90 s)"
            }
            let amount = Int32(num(a["amount"]) ?? 6)
            let (dx, dy): (Int32, Int32) = dir == "up" ? (0, -amount) : dir == "left" ? (-amount, 0) : dir == "right" ? (amount, 0) : (0, amount)
            input.scroll(at: point ?? windowCenter(), dx: dx, dy: dy)
            return "scrolled \(dir) \(amount)"

        case "drag":
            guard let p = point else { return "error: drag needs a start (ref, mark, cell or x,y)" }
            var to: CGPoint
            if let c = a["to_cell"] as? String, let q = lastShot?.cell(c) { to = q }
            else if let m = a["to_mark"] as? String, let q = lastShot?.marks[m] { to = q }
            else if let tx = num(a["to_x"]), let ty = num(a["to_y"]) {
                to = CGPoint(x: tx, y: ty)
                if a["space"] as? String == "image", let f = lastFrame { to = f.toScreen(to) }
            } else { return "error: drag needs to_cell, to_mark or to_x,to_y" }
            input.drag(from: p, to: to)
            return "dragged to (\(Int(to.x)),\(Int(to.y)))"

        case "open_app":
            guard let name = a["app"] as? String, !name.isEmpty else { return "error: open_app needs app" }
            let opened = openApp(name)
            if a["new_window"] as? Bool == true, !opened.hasPrefix("error") {
                return opened + "; " + placeWindow(app: name, position: a["position"] as? String, newWindow: true)
            }
            return opened

        case "open_url":
            guard var s = a["url"] as? String, !s.isEmpty else { return "error: open_url needs url" }
            if !s.contains("://") { s = "https://" + s }
            guard let url = URL(string: s) else { return "error: bad url" }
            // Use the browser the user is working in, not just the system default.
            let browsers = ["com.google.Chrome", "com.brave.Browser", "com.apple.Safari", "company.thebrowser.Browser",
                            "org.mozilla.firefox", "com.microsoft.edgemac", "com.operasoftware.Opera", "com.vivaldi.Vivaldi"]
            let candidates = [NSWorkspace.shared.frontmostApplication, targetApp].compactMap { $0 }
            if let spot = a["in_window"] as? String {
                guard let b = (candidates + NSWorkspace.shared.runningApplications).first(where: { browsers.contains($0.bundleIdentifier ?? "") })
                else { return "error: no browser is open" }
                guard let region = WindowControl.rect(for: spot) else { return "error: unknown window position \(spot)" }
                targetApp = b
                // 1) Ask the browser directly: reliable, no focus games.
                switch BrowserControl.load(s, app: b, region: region) {
                case .ok:
                    return "loading \(s) in the \(spot) \(b.localizedName ?? "browser") window"
                case .notFound:
                    return "error: no \(b.localizedName ?? "browser") window sits at \(spot). Create/arrange windows first."
                case .notAllowed:
                    DispatchQueue.main.async {
                        self.log(.error, "Allow \(Brand.name) to control \(b.localizedName ?? "your browser"): System Settings › Privacy & Security › Automation › Glide.")
                    }
                case .failed:
                    break
                }
                // 2) Fallback: make that window the key window by clicking its title bar, then type the address.
                guard let w = WindowControl.raiseWindow(of: b, at: spot), let f = WindowControl.frame(w) else {
                    return "error: no \(b.localizedName ?? "browser") window at \(spot)"
                }
                waitUntilFrontmost(b.processIdentifier, timeout: 1.0)
                input.click(at: CGPoint(x: f.midX, y: f.minY + 12))
                usleep(150_000)
                _ = input.keyCombo("cmd+l"); usleep(80_000)
                input.type(s); usleep(40_000)
                input.press(keyCode: 36)
                usleep(300_000)
                let ax = AXUIElementCreateApplication(b.processIdentifier)
                let nowFront = WindowControl.focusedWindow(ax).flatMap(WindowControl.frame)
                let landed = nowFront.map { region.contains(CGPoint(x: $0.midX, y: $0.midY)) } ?? false
                return landed ? "typed \(s) into the \(spot) window" : "error: could not focus the \(spot) window; the page may have opened elsewhere"
            }
            if let b = candidates.first(where: { browsers.contains($0.bundleIdentifier ?? "") }), let appURL = b.bundleURL {
                let cfg = NSWorkspace.OpenConfiguration(); cfg.activates = true
                let sem = DispatchSemaphore(value: 0)
                NSWorkspace.shared.open([url], withApplicationAt: appURL, configuration: cfg) { _, _ in sem.signal() }
                _ = sem.wait(timeout: .now() + 2)
                targetApp = b
                usleep(300_000)
                return "opened \(s) in \(b.localizedName ?? "browser")"
            }
            NSWorkspace.shared.open(url)
            waitForFrontmostChange(timeout: 1.5)
            return "opened \(s)"

        case "menu":
            guard let path = (a["path"] as? String) ?? (a["text"] as? String), !path.isEmpty else { return "error: menu needs path like \"File > New File…\"" }
            guard let app = targetApp ?? NSWorkspace.shared.frontmostApplication else { return "error: no app in front" }
            if NSWorkspace.shared.frontmostApplication?.processIdentifier != app.processIdentifier {
                app.activate(); waitUntilFrontmost(app.processIdentifier, timeout: 1.0)
            }
            let r = MenuIndex.press(pid: app.processIdentifier, path: path)
            usleep(200_000)
            return r

        case "write_file":
            guard let raw = a["path"] as? String, !raw.isEmpty else { return "error: write_file needs path" }
            let content = (a["content"] as? String) ?? (a["text"] as? String) ?? ""
            return writeFile(raw, content: content, overwrite: a["overwrite"] as? Bool ?? false)

        case "open_file":
            guard let raw = a["path"] as? String, !raw.isEmpty else { return "error: open_file needs path" }
            let path = (raw as NSString).expandingTildeInPath
            guard FileManager.default.fileExists(atPath: path) else { return "error: no file at \(path)" }
            let cfg = NSWorkspace.OpenConfiguration(); cfg.activates = true
            let sem = DispatchSemaphore(value: 0)
            if let name = a["app"] as? String, let appURL = AppLauncher.resolve(name).url {
                NSWorkspace.shared.open([URL(fileURLWithPath: path)], withApplicationAt: appURL, configuration: cfg) { _, _ in sem.signal() }
            } else {
                NSWorkspace.shared.open(URL(fileURLWithPath: path)); sem.signal()
            }
            _ = sem.wait(timeout: .now() + 3)
            waitForFrontmostChange(timeout: 1.0)
            return "opened \(path)" + ((a["app"] as? String).map { " in \($0)" } ?? "")

        case "create_folder":
            guard let raw = a["path"] as? String, !raw.isEmpty else { return "error: create_folder needs path" }
            let path = ((raw as NSString).expandingTildeInPath as NSString).standardizingPath
            guard path.hasPrefix(FileManager.default.homeDirectoryForCurrentUser.path + "/") else { return "error: only inside your home folder" }
            if FileManager.default.fileExists(atPath: path) { memory.setProject(path); return "folder already exists: \(path)" }
            do { try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true) }
            catch { return "error: \(error.localizedDescription)" }
            memory.setProject(path)
            return "created folder \(path)"

        case "delete_file":
            guard let raw = a["path"] as? String, !raw.isEmpty else { return "error: delete_file needs path" }
            let path = ((raw as NSString).expandingTildeInPath as NSString).standardizingPath
            let home = FileManager.default.homeDirectoryForCurrentUser.path
            guard path.hasPrefix(home + "/"), path != home else { return "error: delete_file only works inside \(home)" }
            guard FileManager.default.fileExists(atPath: path) else { return "error: no file at \(path)" }
            do {
                var out: NSURL?
                try FileManager.default.trashItem(at: URL(fileURLWithPath: path), resultingItemURL: &out)
                return "moved \(path) to the Trash (recoverable)"
            } catch { return "error: could not trash \(path): \(error.localizedDescription)" }

        case "remember":
            guard let lesson = (a["lesson"] as? String) ?? (a["text"] as? String), !lesson.isEmpty else { return "error: remember needs lesson" }
            let app = targetApp ?? NSWorkspace.shared.frontmostApplication
            let id = (a["app"] as? String).flatMap { AppLauncher.resolve($0).running?.bundleIdentifier } ?? app?.bundleIdentifier ?? "general"
            AppKnowledge.remember(String(lesson.prefix(200)), bundleId: id)
            return "remembered for \(id): \(lesson.prefix(200))"

        case "system" where (a["command"] as? String) == "stop_scrolling":
            stopAutoScroll()
            return "stopped scrolling"

        case "system" where (a["command"] as? String) == "show_desktop":
            let req = memory.currentRequest.lowercased()
            guard ["desktop", "home screen", "home", "hide all", "minimise all", "minimize all"].contains(where: { req.contains($0) }) else {
                return "error: refusing show_desktop: the user didn't ask for the desktop. Do only what was asked."
            }
            return SystemControl.run("show_desktop", level: nil, steps: nil)

        case "system":
            guard let c = a["command"] as? String else { return "error: system needs command" }
            return SystemControl.run(c, level: num(a["level"]), steps: num(a["steps"]).map { Int($0) })

        case "window":
            let position = (a["position"] as? String) ?? (a["command"] as? String)
            let newWindow = a["new_window"] as? Bool ?? false
            if let spec = (a["window_id"] as? String) ?? (a["target"] as? String), !newWindow {
                guard let v = Workspace.find(spec), let w = Workspace.axWindow(v) else { return "error: no window \(spec). " + Workspace.summary() }
                guard let position else { return "error: window needs position" }
                if position == "focus" {
                    Workspace.focus(v) { self.input.click(at: $0) }
                    targetApp = NSRunningApplication(processIdentifier: v.pid)
                    return "focused \(v.id) \(v.app)"
                }
                targetApp = NSRunningApplication(processIdentifier: v.pid)
                return "\(v.id): " + WindowControl.place(w, at: position)
            }
            if position == nil && !newWindow {
                return "error: window needs position (\(WindowControl.positions.joined(separator: ", "))) or new_window"
            }
            return placeWindow(app: a["app"] as? String, position: position, newWindow: newWindow)

        case "wait":
            let ms = min(5000, max(0, num(a["ms"]) ?? 500))
            usleep(useconds_t(ms * 1000))
            return "waited \(Int(ms)) ms"

        default:
            return "error: unknown action '\(kind)'"
        }
    }

    /// First time the model sees an app this session: its notes, the user's lessons and its menu commands.
    /// For VS Code the open folder is repeated whenever the window changes. Runs on `exec`.
    private func appBrief(_ snap: ScreenSnapshot) -> String {
        guard let app = NSWorkspace.shared.frontmostApplication, app.processIdentifier != ProcessInfo.processInfo.processIdentifier
        else { return "" }
        let id = app.bundleIdentifier ?? app.localizedName ?? "?"
        let key = id == "com.microsoft.VSCode" ? id + "|" + snap.windowTitle : id
        guard !briefedApps.contains(key) else { return "" }
        briefedApps.insert(key)
        var out = AppKnowledge.context(for: app, windowTitle: snap.windowTitle)
        if !briefedApps.contains(id + "|profile") {
            briefedApps.insert(id + "|profile")
            let prof = AppProfiles.observe(app, snapshot: snap)
            out = prof.line + (prof.uses <= 1 ? " First time using this app: explore (look, menus, help) before acting." : "") + (out.isEmpty ? "" : "\n" + out)
        }
        if !briefedApps.contains(id + "|menus") {
            briefedApps.insert(id + "|menus")
            let menus = MenuIndex.summary(pid: app.processIdentifier)
            if !menus.isEmpty { out += (out.isEmpty ? "" : "\n") + "Menu commands of \(app.localizedName ?? id) (use act do=\"menu\" path=\"Menu > Item\"):\n" + menus }
        }
        return out.isEmpty ? "" : "\n\n" + out
    }

    /// Writes a text file inside the user's home folder. Refuses to overwrite unless asked.
    private func writeFile(_ raw: String, content: String, overwrite: Bool) -> String {
        let path = ((raw as NSString).expandingTildeInPath as NSString).standardizingPath
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        guard path.hasPrefix(home + "/") else { return "error: write_file only writes inside \(home)" }
        let fm = FileManager.default
        if fm.fileExists(atPath: path) && !overwrite { return "error: \(path) already exists (set overwrite:true to replace it)" }
        do {
            try fm.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
            try content.write(toFile: path, atomically: true, encoding: .utf8)
        } catch { return "error: could not write \(path): \(error.localizedDescription)" }
        memory.setProject((path as NSString).deletingLastPathComponent)
        return "wrote \(content.count) chars to \(path)"
    }

    /// Where things stand: windows on screen, the app's state, and (full) the task memory. Runs on `exec`.
    private func situation(_ snap: ScreenSnapshot, full: Bool = false) -> String {
        var parts = [Workspace.summary(limit: 8)]
        if let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier {
            let st = AppState.line(app: pid)
            if !st.isEmpty { parts.append(st) }
        }
        if full {
            let m = memory.context()
            if !m.isEmpty { parts.append(m) }
        }
        return parts.joined(separator: "\n")
    }

    /// Undo the last thing that went wrong, generically: close an open menu/dialog with Esc, otherwise ⌘Z.
    private func undoLast() -> String {
        let p = StateProbe.capture(reader: reader)
        if p.menuOpen || !p.dialog.isEmpty {
            input.press(keyCode: 53)    // Esc
            usleep(150_000)
            return "pressed Esc to close the \(p.menuOpen ? "menu" : "dialog \"\(p.dialog)\"")"
        }
        _ = input.keyCombo("cmd+z")
        usleep(150_000)
        return "pressed ⌘Z (undo) in \(p.frontApp)"
    }

    /// Screenshot for the model with numbered text marks (and a grid for canvas-like screens).
    /// Covers `region` (screen points), by default the target app's window. Runs on `exec`.
    private func captureMarked(region explicit: CGRect? = nil, grid: Bool? = nil, maxWidth: CGFloat = 1280) -> (jpeg: Data, note: String)? {
        guard Permissions.screenRecording else { return nil }
        var region = explicit
        if region == nil, let pid = targetPid() {
            region = WindowControl.focusedWindow(AXUIElementCreateApplication(pid)).flatMap(WindowControl.frame)
        }
        let screen = NSScreen.screens.first?.frame ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
        let r = (region ?? screen).intersection(screen)
        let sem = DispatchSemaphore(value: 0)
        var img: CGImage?
        Task.detached { [capture] in
            img = try? await capture.captureRegion(r, maxWidth: maxWidth)
            sem.signal()
        }
        _ = sem.wait(timeout: .now() + 2.5)
        guard let img else { return nil }
        let useGrid = grid ?? (reader.last?.isThin ?? false)
        let shot = VisionMarks.make(img, region: r, grid: useGrid)
        lastShot = shot
        return (shot.jpeg, shot.note)
    }

    private func startAutoScroll(direction: String, speed: String, at p: CGPoint) {
        stopAutoScroll()
        let (lines, ms): (Int32, Int) = speed == "slow" ? (1, 140) : speed == "fast" ? (4, 60) : (2, 90)
        let dy: Int32 = direction == "up" ? -lines : direction == "down" ? lines : 0
        let dx: Int32 = direction == "left" ? -lines : direction == "right" ? lines : 0
        let started = Date()
        let t = DispatchSource.makeTimerSource(queue: scrollQueue)
        t.schedule(deadline: .now(), repeating: .milliseconds(ms))
        t.setEventHandler { [weak self] in
            guard let self else { return }
            if Date().timeIntervalSince(started) > 90 { self.stopAutoScroll(); return }
            self.input.scroll(at: p, dx: dx, dy: dy)
        }
        autoScroll = t
        t.resume()
    }

    private func stopAutoScroll() {
        autoScroll?.cancel()
        autoScroll = nil
    }

    /// Frame of the window an action works in (its window_id, else the target app's focused window).
    private func actionWindowFrame(_ a: [String: Any]) -> CGRect? {
        if let spec = a["window_id"] as? String, let v = Workspace.find(spec) { return v.frame }
        guard let pid = targetPid() ?? NSWorkspace.shared.frontmostApplication?.processIdentifier else { return nil }
        return WindowControl.focusedWindow(AXUIElementCreateApplication(pid)).flatMap(WindowControl.frame)
    }

    /// 32×20 grey fingerprint of one window region (~30–60 ms). Used to see scrolling, drawing, terminal output.
    private func windowFingerprint(_ region: CGRect) -> [UInt8]? {
        guard Permissions.screenRecording, region.width > 20, region.height > 20 else { return nil }
        let sem = DispatchSemaphore(value: 0)
        var fp: [UInt8]?
        Task.detached { [capture] in
            if let img = try? await capture.captureRegion(region, maxWidth: 480) { fp = ScreenCapture.detailPrint(img) }
            sem.signal()
        }
        _ = sem.wait(timeout: .now() + 0.8)
        return fp
    }

    /// Low-res pixel fingerprint of the main display (for canvas apps, where the element list can't show change).
    private func quickFingerprint() -> [UInt8]? {
        guard Permissions.screenRecording else { return nil }
        let sem = DispatchSemaphore(value: 0)
        var fp: [UInt8]?
        Task.detached { [capture] in
            fp = (try? await capture.capture())?.fingerprint
            sem.signal()
        }
        _ = sem.wait(timeout: .now() + 1)
        return fp
    }

    /// Shows the agent cursor gliding to where the action happens, with a short label, before it runs.
    /// Runs on `exec`; waits for the glide so people can follow it.
    private func showCursor(kind: String, a: [String: Any], point: CGPoint?, node: UINode?) {
        guard settings.showAgentCursor else { return }
        let target = node.map { "“\($0.label.prefix(24))”" } ?? ""
        let screen = NSScreen.screens.first?.frame ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
        // Where each kind of action "happens", so the orb always lands somewhere meaningful.
        let win = actionWindowFrame(a)
        let titleBar = win.map { CGPoint(x: $0.midX, y: $0.minY + 14) } ?? CGPoint(x: screen.midX, y: screen.height * 0.3)
        let menuBar = CGPoint(x: screen.maxX - 190, y: 12)
        let dock = CGPoint(x: screen.midX, y: screen.maxY - 34)
        let nodeFrame = node.map(\.frame).flatMap { $0.width > 0 && $0.height > 0 ? $0 : nil }
        var glide: (CGPoint, AgentCursorModel.Kind, String, CGRect?)?
        switch kind {
        case "click": glide = point.map { ($0, .click, "Click \(target)", nodeFrame) }
        case "double_click": glide = point.map { ($0, .click, "Double-click \(target)", nodeFrame) }
        case "right_click": glide = point.map { ($0, .click, "Right-click \(target)", nodeFrame) }
        case "scroll":
            let dir = a["direction"] as? String ?? "down"
            let arrow = ["up": "↑", "down": "↓", "left": "←", "right": "→"][dir] ?? ""
            glide = (point ?? windowCenter(), .scroll, (a["continuous"] as? Bool == true ? "Scrolling " : "Scroll ") + arrow, nodeFrame ?? win)
        case "type":
            let text = (a["text"] as? String ?? "").replacingOccurrences(of: "\n", with: " ")
            let field = nodeFrame ?? focusedElementFrame()
            glide = (point ?? field.map { CGPoint(x: $0.midX, y: $0.midY) } ?? titleBar, .type,
                     "Type “\(text.prefix(22))\(text.count > 22 ? "…" : "")”", field)
        case "drag":
            if let p = point {
                var to: CGPoint?
                if let c = a["to_cell"] as? String { to = lastShot?.cell(c) }
                else if let m = a["to_mark"] as? String { to = lastShot?.marks[m] }
                else if let x = num(a["to_x"]), let y = num(a["to_y"]) { to = CGPoint(x: x, y: y) }
                if let to {
                    DispatchQueue.main.async { self.activity = "Drag"; self.overlay.glide(to: p, kind: .drag, label: "Drag") }
                    usleep(300_000)
                    DispatchQueue.main.async { self.overlay.drag(from: p, to: to, label: "Drag") }
                    return
                }
            }
        case "key":
            let field = focusedElementFrame()
            glide = (field.map { CGPoint(x: $0.midX, y: $0.midY) } ?? titleBar, .key,
                     Self.prettyKeys((a["keys"] as? String) ?? (a["command"] as? String) ?? ""), field)
        case "menu":
            glide = (CGPoint(x: 120, y: 12), .click, "Menu · " + (a["path"] as? String ?? "").replacingOccurrences(of: " > ", with: " › "), nil)
        case "window":
            let pos = ((a["position"] as? String) ?? (a["command"] as? String) ?? "").replacingOccurrences(of: "_", with: " ")
            let label = (a["new_window"] as? Bool == true) ? "New window → \(pos)" : pos == "close" ? "Close window" : pos == "focus" ? "Bring forward" : "Move window → \(pos)"
            glide = (titleBar, .move, label, win)
        case "open_url":
            let host = URL(string: a["url"] as? String ?? "")?.host ?? "page"
            if let spot = (a["in_window"] as? String) ?? (a["window_id"] as? String), let v = Workspace.find(spot) {
                let bar = CGRect(x: v.frame.minX + 70, y: v.frame.minY + 36, width: max(120, v.frame.width - 140), height: 30)
                glide = (CGPoint(x: bar.midX, y: bar.midY), .type, "Open \(host)", bar)
            } else {
                glide = (titleBar, .move, "Open \(host)", win)
            }
        case "open_app": glide = (dock, .click, "Open \(a["app"] as? String ?? "app")", nil)
        case "open_file": glide = (dock, .click, "Open \(((a["path"] as? String ?? "") as NSString).lastPathComponent)", nil)
        case "write_file": glide = (titleBar, .type, "Write \(((a["path"] as? String ?? "") as NSString).lastPathComponent)", win)
        case "create_folder": glide = (titleBar, .type, "New folder \(((a["path"] as? String ?? "") as NSString).lastPathComponent)", win)
        case "delete_file": glide = (titleBar, .click, "Trash \(((a["path"] as? String ?? "") as NSString).lastPathComponent)", win)
        case "undo": glide = (titleBar, .key, "Undo", win)
        case "set_value": glide = (point ?? nodeFrame.map { CGPoint(x: $0.midX, y: $0.midY) }).map { ($0, .type, "Set \(target)", nodeFrame) }
        case "system":
            let c = (a["command"] as? String ?? "").replacingOccurrences(of: "_", with: " ")
            let level = num(a["level"]).map { " \(Int($0))%" } ?? ""
            glide = (menuBar, .key, c.prefix(1).uppercased() + c.dropFirst() + level, nil)
        default: break
        }
        guard let (p, k, label, _) = glide else { return }
        DispatchQueue.main.async {
            self.activity = label
            self.overlay.glide(to: p, kind: k, label: label)
        }
        // Pointer actions wait for the orb to land so people can follow it; others overlap it.
        usleep(["click", "double_click", "right_click", "type", "scroll", "set_value"].contains(kind) ? 300_000 : 140_000)
    }

    /// Frame of the focused element (where typing goes).
    private func focusedElementFrame() -> CGRect? {
        guard let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier else { return nil }
        let ax = AXUIElementCreateApplication(pid)
        var f: CFTypeRef?
        guard AXUIElementCopyAttributeValue(ax, kAXFocusedUIElementAttribute as CFString, &f) == .success, let f else { return nil }
        var pv: CFTypeRef?, sv: CFTypeRef?
        AXUIElementCopyAttributeValue(f as! AXUIElement, kAXPositionAttribute as CFString, &pv)
        AXUIElementCopyAttributeValue(f as! AXUIElement, kAXSizeAttribute as CFString, &sv)
        guard let pv, let sv else { return nil }
        var pt = CGPoint.zero, sz = CGSize.zero
        AXValueGetValue(pv as! AXValue, .cgPoint, &pt)
        AXValueGetValue(sv as! AXValue, .cgSize, &sz)
        guard sz.width > 2, sz.height > 2 else { return nil }
        return CGRect(origin: pt, size: sz)
    }

    static func prettyKeys(_ k: String) -> String {
        k.split(separator: " ").map { combo in
            combo.split(separator: "+").map { part -> String in
                switch part.lowercased() {
                case "cmd", "command": return "⌘"
                case "shift": return "⇧"
                case "option", "alt", "opt": return "⌥"
                case "ctrl", "control": return "⌃"
                case "return", "enter": return "↩"
                case "escape", "esc": return "⎋"
                case "delete", "backspace": return "⌫"
                case "tab": return "⇥"
                case "space": return "Space"
                default: return part.uppercased()
                }
            }.joined()
        }.joined(separator: " ")
    }

    /// Pastes `text` through the clipboard, then puts the user's clipboard back.
    private func paste(_ text: String) {
        let pb = NSPasteboard.general
        let saved = pb.string(forType: .string)
        pb.clearContents()
        pb.setString(text, forType: .string)
        usleep(30_000)
        _ = input.keyCombo("cmd+v")
        usleep(250_000)
        pb.clearContents()
        if let saved { pb.setString(saved, forType: .string) }
    }

    private func placeWindow(app name: String?, position: String?, newWindow: Bool) -> String {
        var app = targetApp ?? NSWorkspace.shared.frontmostApplication
        if let name, !name.isEmpty {
            guard let r = AppLauncher.resolve(name).running else { return "error: \(name) is not open. open_app it first." }
            app = r
        }
        guard let app else { return "error: no app to arrange" }
        let pid = app.processIdentifier
        let ax = AXUIElementCreateApplication(pid)
        // "N windows" means N in total: reuse a window of this app that this request hasn't placed yet.
        if newWindow, position != nil,
           let spare = WindowControl.windows(ax).first(where: { w in !arrangedWindows.contains(where: { CFEqual($0, w) }) }),
           arrangedWindows.count < WindowControl.windows(ax).count {
            arrangedWindows.append(spare)
            targetApp = app
            return "reused an existing window, " + WindowControl.place(spare, at: position!)
        }
        if newWindow {
            if NSWorkspace.shared.frontmostApplication?.processIdentifier != pid {
                app.activate()
                waitUntilFrontmost(pid, timeout: 1.0)
            }
            let before = WindowControl.windows(ax).count
            _ = input.keyCombo("cmd+n")
            if !AppLauncher.waitFor(pid, timeout: 2, until: { WindowControl.windows(ax).count > before }) {
                return "error: \(app.localizedName ?? "app") did not open a new window"
            }
            usleep(150_000)
        }
        guard let w = WindowControl.focusedWindow(ax) else { return "error: \(app.localizedName ?? "app") has no window" }
        if !arrangedWindows.contains(where: { CFEqual($0, w) }) { arrangedWindows.append(w) }
        targetApp = app
        guard let position else { return "opened a new \(app.localizedName ?? "") window" }
        let r = WindowControl.place(w, at: position)
        return newWindow ? "new window, " + r : r
    }

    private func openApp(_ name: String) -> String {
        let found = AppLauncher.resolve(name)
        let label = found.name
        let wasRunning = found.running != nil
        var app = found.running
        if let r = app, AppLauncher.windowCount(r.processIdentifier) > 0 {
            if NSWorkspace.shared.frontmostApplication?.processIdentifier == r.processIdentifier {
                targetApp = r
                return "already in front: \(label)"
            }
            r.activate()
        } else if let url = found.url {
            // Not running, or running with no window: opening the bundle sends "reopen",
            // which makes Chrome, Safari, Notes etc. create a fresh window.
            app = AppLauncher.open(url: url) ?? app
        } else {
            return "error: no app named '\(name)'. Try the exact app name."
        }
        guard let app else { return "error: could not open \(label)" }
        targetApp = app
        let pid = app.processIdentifier
        let front = AppLauncher.waitFor(pid, timeout: 3) { NSWorkspace.shared.frontmostApplication?.processIdentifier == pid }
        var hasWindow = AppLauncher.waitFor(pid, timeout: 2) { AppLauncher.windowCount(pid) > 0 }
        if !hasWindow, front {
            _ = input.keyCombo("cmd+n")
            hasWindow = AppLauncher.waitFor(pid, timeout: 1.5) { AppLauncher.windowCount(pid) > 0 }
        }
        usleep(120_000)   // let the window's accessibility tree appear
        let verb = wasRunning ? "switched to" : "opened"
        return hasWindow ? "\(verb) \(label) (window ready)" : "\(verb) \(label) (no window yet)"
    }

    private func settle(previous: ScreenSnapshot?) -> ScreenSnapshot {
        usleep(60_000)
        var a = reader.snapshot(pid: targetPid())
        for _ in 0..<8 {
            usleep(70_000)
            let b = reader.snapshot(pid: targetPid())
            if b.lines == a.lines && (previous == nil || b.lines != previous!.lines || b.appName != previous!.appName) { return b }
            if b.lines == a.lines { return b }
            a = b
        }
        return a
    }

    // MARK: - Confirmation

    /// Blocks `exec` until the user approves or rejects (30 s timeout = reject).
    private func confirm(_ text: String) -> Bool {
        let sem = DispatchSemaphore(value: 0)
        DispatchQueue.main.async {
            self.confirmSemaphore = sem
            self.confirmResult = false
            self.confirmation = PendingConfirmation(text: text)
            self.status = .confirming
            self.overlay.banner("Approve? \(text)")
            NSSound(named: "Tink")?.play()
        }
        let timedOut = sem.wait(timeout: .now() + 30) == .timedOut
        var ok = false
        DispatchQueue.main.sync {
            ok = !timedOut && self.confirmResult
            self.confirmation = nil
            self.confirmSemaphore = nil
            self.overlay.banner(nil)
            if self.isRunning { self.status = .acting }
            self.log(.system, ok ? "Approved: \(text)" : "Rejected: \(text)")
        }
        return ok
    }

    func resolveConfirmation(_ approved: Bool) {
        confirmResult = approved
        confirmSemaphore?.signal()
    }

    // MARK: - Audio + live video

    private func startAudio() {
        guard let provider else { return }
        let begin = { [weak self] in
            guard let self else { return }
            do {
                self.audio.onLevel = { [weak self] l in
                    DispatchQueue.main.async {
                        self?.micLevel = l
                        if l > 0.04 { self?.lastVoiceAt = Date() }
                    }
                }
                try self.audio.start(inputRate: provider.inputSampleRate, outputRate: provider.outputSampleRate) { chunk in
                    provider.sendAudio(chunk)
                }
            } catch {
                self.log(.error, "Audio failed: \(error.localizedDescription). You can still type.")
            }
        }
        if Permissions.microphone { begin() }
        else {
            Permissions.requestMicrophone { [weak self] ok in
                if ok { begin() } else { self?.log(.error, "Microphone denied — typing only.") }
            }
        }
    }

    private func startLiveVideo() {
        guard let provider, provider.supportsLiveVideo, settings.streamScreen, Permissions.screenRecording else { return }
        let interval = 1.0 / max(0.2, min(settings.streamFPS, 5))
        liveTask = Task { [weak self] in
            while !Task.isCancelled {
                self?.sendLiveFrame(force: false)
                try? await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
            }
        }
    }

    /// Sends a frame only when the screen actually changed (or when forced).
    private func sendLiveFrame(force: Bool) {
        guard let provider, Permissions.screenRecording else { return }
        Task { [weak self] in
            guard let self, let f = try? await self.capture.capture() else { return }
            if force || ScreenCapture.changed(self.lastSentFingerprint, f.fingerprint) {
                self.lastSentFingerprint = f.fingerprint
                self.lastFrame = f
                provider.sendImage(jpeg: f.jpeg, note: nil)
            }
        }
    }

    /// Synchronous capture for use on `exec`.
    private func captureNow() -> ScreenFrame? {
        guard Permissions.screenRecording else { return nil }
        let sem = DispatchSemaphore(value: 0)
        var frame: ScreenFrame?
        Task.detached { [capture] in
            frame = try? await capture.capture()
            sem.signal()
        }
        _ = sem.wait(timeout: .now() + 2)
        if let frame { lastFrame = frame; lastSentFingerprint = frame.fingerprint }
        return frame
    }

    private func imageNote(_ f: ScreenFrame) -> String {
        "[Screenshot attached: \(Int(f.pixelSize.width))x\(Int(f.pixelSize.height)) px of the main display. Use space=\"image\" for coordinates read from it.]"
    }

    // MARK: - User override + kill switch

    private func installMonitors() {
        removeMonitors()
        let mask: NSEvent.EventTypeMask = [.mouseMoved, .leftMouseDown, .rightMouseDown, .leftMouseDragged, .scrollWheel, .keyDown]
        if let g = NSEvent.addGlobalMonitorForEvents(matching: mask, handler: { [weak self] e in self?.observe(e) }) {
            monitors.append(g)
        }
        if let l = NSEvent.addLocalMonitorForEvents(matching: [.keyDown], handler: { [weak self] e in self?.observe(e); return e }) {
            monitors.append(l)
        }
    }

    private func removeMonitors() {
        monitors.forEach(NSEvent.removeMonitor)
        monitors.removeAll()
    }

    private func observe(_ e: NSEvent) {
        let tag = e.cgEvent?.getIntegerValueField(.eventSourceUserData) ?? 0
        if tag == InputController.agentTag { return }

        if e.type == .keyDown {
            guard e.keyCode == 53 else { return }
            if Date().timeIntervalSince(lastEsc) < 0.6 { stop(reason: "Stopped (Esc Esc).") }
            lastEsc = Date()
            return
        }
        if autoScroll != nil, e.type != .keyDown { stopAutoScroll(); log(.system, "Stopped scrolling.") }
        guard executing.isSet else { return }
        // Fallback in case the tag was not preserved: ignore events at the agent's own cursor spot.
        if let loc = e.cgEvent?.location, Date().timeIntervalSince(input.lastPostTime) < 0.35,
           hypot(loc.x - input.lastPoint.x, loc.y - input.lastPoint.y) < 4 { return }
        if !cancelFlag.isSet {
            cancelFlag.set(true)
            log(.system, "You took control — stopping the current actions.")
        }
    }

    // MARK: - Helpers

    private func targetPid() -> pid_t? {
        if let f = NSWorkspace.shared.frontmostApplication, f.processIdentifier != getpid() { return f.processIdentifier }
        return targetApp?.processIdentifier
    }

    private func ensureTargetFront() {
        guard let f = NSWorkspace.shared.frontmostApplication, f.processIdentifier == getpid(), let t = targetApp else { return }
        t.activate()
        waitUntilFrontmost(t.processIdentifier, timeout: 0.5)
    }

    private func waitUntilFrontmost(_ pid: pid_t, timeout: TimeInterval) {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if NSWorkspace.shared.frontmostApplication?.processIdentifier == pid { return }
            usleep(20_000)
        }
    }

    private func waitForFrontmostChange(timeout: TimeInterval) {
        let start = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if NSWorkspace.shared.frontmostApplication?.processIdentifier != start { usleep(150_000); return }
            usleep(30_000)
        }
    }

    private func windowCenter() -> CGPoint {
        if let s = reader.last, let r = s.header.range(of: #"at \((-?\d+),(-?\d+) (\d+)x(\d+)\)"#, options: .regularExpression) {
            let nums = s.header[r].components(separatedBy: CharacterSet(charactersIn: "-0123456789").inverted)
                .compactMap { Double($0) }
            if nums.count >= 4 { return CGPoint(x: nums[0] + nums[2] / 2, y: nums[1] + nums[3] / 2) }
        }
        let f = NSScreen.screens.first?.frame ?? .zero
        return CGPoint(x: f.midX, y: f.midY)
    }

    private func num(_ v: Any?) -> Double? {
        if let d = v as? Double { return d }
        if let i = v as? Int { return Double(i) }
        if let n = v as? NSNumber { return n.doubleValue }
        if let s = v as? String { return Double(s) }
        return nil
    }

    private func upsert(_ id: inout UUID?, role: ChatLine.Role, text: String) {
        if let cur = id, let i = lines.firstIndex(where: { $0.id == cur }) {
            lines[i].text = text
        } else {
            let line = ChatLine(role: role, text: text)
            lines.append(line)
            id = line.id
        }
        trim()
    }

    func log(_ role: ChatLine.Role, _ text: String) {
        if role == .answer || role == .error || settings.showActivity {
            lines.append(ChatLine(role: role, text: text))
        }
        let tag: String
        switch role {
        case .user: tag = "TYPED"
        case .assistant: tag = "MODEL"
        case .answer: tag = "ANSWER"
        case .action: tag = "ACTION"
        case .system: tag = "EVENT"
        case .error: tag = "ERROR"
        }
        slog.write(tag, text)
        trim()
    }

    private func logAsync(_ role: ChatLine.Role, _ text: String) {
        DispatchQueue.main.async { self.log(role, text) }
    }

    func clearLog() { lines.removeAll() }

    /// Streaming transcripts are written once, when they finish (or the turn moves on).
    private func flushTranscripts() {
        if !pendingUserText.isEmpty, pendingUserText != lastLoggedUser {
            slog.write("YOU SAID", pendingUserText); lastLoggedUser = pendingUserText
        }
        if !pendingAssistantText.isEmpty, pendingAssistantText != lastLoggedAssistant {
            slog.write("MODEL", pendingAssistantText + "  (not shown)"); lastLoggedAssistant = pendingAssistantText
        }
        pendingUserText = ""; pendingAssistantText = ""
    }

    /// Requests that want information back (questions, "check …", "find out …", "how far …").
    static func looksLikeQuestion(_ s: String) -> Bool {
        let t = s.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        if t.hasSuffix("?") { return true }
        let starts = ["what", "how", "who", "which", "when", "where", "why", "is ", "are ", "does ", "do ", "can you tell",
                      "tell me", "show me how many", "count", "check", "find out", "read "]
        if starts.contains(where: { t.hasPrefix($0) }) { return true }
        let inside = [" what is", " what's", " how much", " how many", " how far", " how long", " tell me", " check ",
                      " check what", " distance", " weather", " price of", " views", " find out", " is it ", " which "]
        return inside.contains { t.contains($0) }
    }

    /// A new request from the user: reset the per-request failure counter.
    private func newUserTurn(_ text: String) {
        answeredThisTurn = false
        spokenForRequest = ""
        lateAnswerToken += 1
        let previous = memory.currentRequest
        exec.async {
            self.commitSkill(previousRequest: previous, nextRequest: text)
            self.turnFailures = 0; self.turnActionCounts = [:]; self.arrangedWindows = []; self.observedThisTurn = []; self.looksInARow = 0
            self.turnSteps = []; self.turnStepsValid = true; self.turnBundle = nil; self.requestBriefed = false
        }
    }

    /// Saves the previous request's steps as a skill if they all worked and the user didn't correct them. `exec` only.
    private func commitSkill(previousRequest: String, nextRequest: String) {
        guard turnStepsValid, turnSteps.count >= 2, let bundle = turnBundle, !previousRequest.isEmpty else { return }
        // Only learn from clear, real tasks: several steps, some beyond opening/closing/scrolling, in a sentence
        // that is itself not a correction, a question or a fragment, and that the user didn't correct afterwards.
        let trivialKinds: Set<String> = ["open_app", "system", "window", "answer", "wait", "scroll", "undo"]
        guard turnSteps.contains(where: { !trivialKinds.contains($0["do"] ?? "") }) else { return }
        guard !turnSteps.allSatisfy({ ($0["keys"] ?? "").contains("cmd+w") || ($0["keys"] ?? "").contains("cmd+q") || $0["do"] == "window" }) else { return }
        let prev = previousRequest.lowercased().trimmingCharacters(in: .whitespaces)
        let corrections = ["no", "not ", "wrong", "undo", "didn't", "did not", "that's not", "that is not", "again", "stop", "why",
                           "what is this", "will you", "can you", "okay", "ok ", "hmm", "uh", "euh"]
        guard Skills.words(prev).count >= 3, !corrections.contains(where: { prev.hasPrefix($0) }), !Self.looksLikeQuestion(prev),
              Language.isAllowed(prev) else { return }
        let n = nextRequest.lowercased().trimmingCharacters(in: .whitespaces)
        if corrections.contains(where: { n.hasPrefix($0) }) { return }
        let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundle).first?.localizedName ?? bundle
        Skills.learn(request: previousRequest, bundleID: bundle, app: app, steps: turnSteps)
        slog.write("EVENT", "learned a skill for \(app): \"\(previousRequest.prefix(80))\" (\(turnSteps.count) steps)")
    }

    /// Once per request: skills that worked before for a similar request in the app in front. `exec` only.
    private func requestBrief() -> String {
        guard !requestBriefed else { return "" }
        requestBriefed = true
        let req = memory.currentRequest
        guard !req.isEmpty else { return "" }
        let bundle = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        let found = Skills.matching(req, bundleID: bundle) + (bundle == nil ? [] : Skills.matching(req, bundleID: nil).filter { $0.bundleID != bundle })
        guard !found.isEmpty else { return "" }
        let lines = found.prefix(3).map { sk in
            "  \(sk.id) in \(sk.app) for \"\(sk.request.prefix(60))\": " + sk.steps.map { st in
                [st["do"], st["path"], st["keys"], st["app"], st["url"], st["find_label"].map { "\"\($0)\"" }].compactMap { $0 }.joined(separator: " ")
            }.joined(separator: " → ")
        }
        return "\n\nSkills that worked before for similar requests (replay exactly with run_skill {id}; faster and reliable):\n" + lines.joined(separator: "\n")
    }

    private func trim() { if lines.count > 300 { lines.removeFirst(lines.count - 300) } }
}
