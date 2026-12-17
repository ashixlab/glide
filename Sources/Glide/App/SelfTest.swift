import AppKit

/// `Glide --selftest`: checks the local pieces (no API key needed) and prints timings.
enum SelfTest {
    static func run() -> Int32 {
        var failures = 0
        func check(_ name: String, _ ok: Bool, _ detail: String = "") {
            print("\(ok ? "PASS" : "FAIL")  \(name)\(detail.isEmpty ? "" : " — \(detail)")")
            if !ok { failures += 1 }
        }

        print("== Permissions ==")
        print("accessibility=\(Permissions.accessibility) screenRecording=\(Permissions.screenRecording) microphone=\(Permissions.microphone)")

        print("\n== Fast path ==")
        let cases: [(String, String?)] = [
            ("open Safari", "open_app"), ("go to github.com", "open_url"), ("https://openai.com", "open_url"),
            ("scroll down", "scroll"), ("new tab", "key"), ("write an email to my boss about the launch", nil),
        ]
        for (input, expected) in cases {
            let got = FastPath.match(input)?.first?["do"] as? String
            check("fastpath '\(input)'", got == expected, "got \(got ?? "model")")
        }

        print("\n== Tool schemas ==")
        for t in AgentTools.all {
            check("openai schema \(t.name)", JSON.encode(["type": "function", "name": t.name, "parameters": t.parameters]) != nil)
            let g = GeminiLiveProvider.geminiSchema(t.parameters)
            let json = JSON.encode(g) ?? ""
            check("gemini schema \(t.name)", !json.isEmpty && !json.contains("\"type\":\"object\"") && !json.contains("\"type\":\"string\""))
        }

        print("\n== Safety rules ==")
        check("risky: click Send", Safety.review(kind: "click", label: "Send", keys: nil, text: nil, submit: false, app: "Mail") != nil)
        check("risky: enter in Messages", Safety.review(kind: "key", keys: "enter", app: "Messages") != nil)
        check("safe: click Bold", Safety.review(kind: "click", label: "Bold", keys: nil, text: nil, submit: false, app: "Pages") == nil)
        check("safe: enter in Safari", Safety.review(kind: "key", keys: "enter", app: "Safari") == nil)

        print("\n== Key parser ==")
        let input = InputController()
        for k in ["cmd+shift+t", "enter", "down", "cmd+,", "f5", "option+left"] {
            check("key '\(k)'", parse(k), "")
        }
        _ = input

        if Permissions.accessibility {
            print("\n== Accessibility snapshot (frontmost app) ==")
            let reader = ScreenReader()
            var times: [Double] = []
            var snap: ScreenSnapshot?
            for _ in 0..<5 {
                let t0 = Date(); snap = reader.snapshot(); times.append(Date().timeIntervalSince(t0) * 1000)
            }
            if let snap {
                print(snap.header)
                snap.lines.prefix(15).forEach { print("  " + $0) }
                if snap.lines.count > 15 { print("  … \(snap.lines.count - 15) more") }
                print(String(format: "snapshot ms: first %.1f, median %.1f, elements %d, ~%d tokens",
                             times[0], times.sorted()[2], snap.nodes.count, snap.text.count / 4))
            }
        } else {
            print("\n(skip AX snapshot: this process is not trusted for Accessibility)")
        }

        if Permissions.screenRecording {
            print("\n== Screen capture ==")
            let cap = ScreenCapture()
            let sem = DispatchSemaphore(value: 0)
            Task.detached {
                for i in 0..<3 {
                    let t0 = Date()
                    if let f = try? await cap.capture() {
                        print(String(format: "capture %d: %.1f ms, %dx%d, %d KB", i, Date().timeIntervalSince(t0) * 1000,
                                     Int(f.pixelSize.width), Int(f.pixelSize.height), f.jpeg.count / 1024))
                    } else { print("capture \(i) failed") }
                }
                sem.signal()
            }
            sem.wait()
        } else {
            print("(skip screen capture: no Screen Recording permission)")
        }

        // App names: loose spoken names resolve to the real app.
        for (spoken, want) in [("chrome", "Google Chrome"), ("calculator", "Calculator"), ("settings", "System Settings")] {
            let got = AppLauncher.resolve(spoken).name
            check("app name '\(spoken)'", got == want, got)
        }

        // Window tiling: the four quarters cover the usable screen without overlapping.
        if let tl = WindowControl.rect(for: "top_left"), let br = WindowControl.rect(for: "bottom_right"),
           let full = WindowControl.rect(for: "maximize") {
            check("window quarters", abs(tl.width * 2 - full.width) < 1 && abs(br.maxX - full.maxX) < 1 && abs(br.maxY - full.maxY) < 1 && !tl.intersects(br),
                  "tl=\(tl) br=\(br)")
        }
        check("system unknown command", SystemControl.run("explode", level: nil, steps: nil).hasPrefix("error"))
        check("system volume readable", SystemControl.currentVolume() != nil, "\(SystemControl.currentVolume().map(String.init) ?? "nil")")

        // Questions vs commands (decides whether a spoken reply may be shown).
        check("question detected", AgentSession.looksLikeQuestion("How many views does this video have?") && AgentSession.looksLikeQuestion("what is on screen"))
        check("command not a question", !AgentSession.looksLikeQuestion("close all four tabs") && !AgentSession.looksLikeQuestion("open chrome"))

        // App knowledge: notes exist for VS Code, lessons round-trip.
        check("vscode notes", AppKnowledge.notes["com.microsoft.VSCode"]?.contains("write_file") == true)
        AppKnowledge.remember("selftest lesson", bundleId: "com.ashixlab.glide.selftest")
        check("lesson saved", AppKnowledge.lessons("com.ashixlab.glide.selftest").contains("selftest lesson"))
        AppKnowledge.forget(bundleId: "com.ashixlab.glide.selftest")

        // Workspace: window positions are named the way the window action names them.
        if let tl = WindowControl.rect(for: "top_left"), let r = WindowControl.rect(for: "right"), let full = WindowControl.rect(for: "maximize") {
            check("region names", Workspace.region(of: tl) == "top_left" && Workspace.region(of: r) == "right" && Workspace.region(of: full) == "full",
                  "\(Workspace.region(of: tl)) \(Workspace.region(of: r)) \(Workspace.region(of: full))")
        }

        // Risk by effect: hard-to-undo actions need approval, exploring doesn't.
        check("risk: delete_file asks", Safety.review(kind: "delete_file", text: "/tmp/x", app: "Code") != nil)
        check("risk: menu Delete asks", Safety.review(kind: "menu", label: "Edit > Delete", app: "Finder") != nil)
        check("risk: Don't Save asks", Safety.review(kind: "click", label: "Don't Save", app: "TextEdit") != nil)
        check("risk: look/scroll free", Safety.review(kind: "scroll", app: "Finder") == nil && Safety.review(kind: "menu", label: "View > Show Sidebar", app: "Finder") == nil)

        // Skills: similar requests match, different ones don't; sanitize drops position-only steps.
        check("skill similarity", Skills.similarity("export the video as mp4", "export this video as an mp4 file") >= 0.5 &&
              Skills.similarity("export the video as mp4", "open chrome") < 0.2)
        check("skill sanitize", Skills.sanitize(["do": "key", "keys": "cmd+s"], node: nil)?["keys"] == "cmd+s" &&
              Skills.sanitize(["do": "click", "x": 10, "y": 20], node: nil) == nil)

        // Background speech: other languages are ignored, the user's English/Hindi/Hinglish and commands pass.
        for t in ["Agora carregar o livro de notas.", "Tornei-me cardiólogo.", "找我找我找我。", "Calei-me todo. Não, reverse engineering não."] {
            check("background ignored: \(t.prefix(20))", !Language.isAllowed(t))
        }
        for t in ["Open a four different Chrome tab.", "Hier, open edits.", "ठीक है। Name it as a test folder.", "Bhai Chrome khol do", "close karo", "Scroll up."] {
            check("user speech kept: \(t.prefix(20))", Language.isAllowed(t))
        }
        check("info requests", AgentSession.looksLikeQuestion("In weather application check that what is the weather of last 10") &&
              AgentSession.looksLikeQuestion("search the distance from Paris to Lyon") && !AgentSession.looksLikeQuestion("open chrome"))

        // App names: exact names win over fuzzy ones.
        check("app exact long name", AppLauncher.resolve("Claude Code URL Handler").name == "Claude Code URL Handler",
              AppLauncher.resolve("Claude Code URL Handler").name)
        check("app 'claude' is Claude", AppLauncher.resolve("claude").name == "Claude", AppLauncher.resolve("claude").name)
        check("app 'edits' is Edits", AppLauncher.resolve("edits").name == "Edits", AppLauncher.resolve("edits").name)

        // Pixel check: a thin drawn circle counts, a blinking caret doesn't.
        func canvas(_ draw: (CGContext) -> Void) -> CGImage {
            let ctx = CGContext(data: nil, width: 1261, height: 923, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            ctx.setFillColor(.white); ctx.fill(CGRect(x: 0, y: 0, width: 1261, height: 923))
            draw(ctx)
            return ctx.makeImage()!
        }
        let blank = ScreenCapture.detailPrint(canvas { _ in })
        let circle = ScreenCapture.detailPrint(canvas { c in
            c.setStrokeColor(CGColor(gray: 0.1, alpha: 1)); c.setLineWidth(2); c.strokeEllipse(in: CGRect(x: 500, y: 400, width: 100, height: 100)) })
        let caret = ScreenCapture.detailPrint(canvas { c in
            c.setFillColor(CGColor(gray: 0, alpha: 1)); c.fill(CGRect(x: 300, y: 300, width: 1, height: 18)) })
        check("pixels: thin circle seen", ScreenCapture.detailChanged(blank, circle))
        check("pixels: caret ignored", !ScreenCapture.detailChanged(blank, caret))

        // Session log: write a short fake session and read it back.
        let slog = SessionLog()
        slog.begin(provider: "SelfTest", model: "none")
        slog.write("YOU SAID", "open calculator")
        slog.write("TOOL", "act " + SessionLog.json(["actions": [["do": "open_app", "app": "Calculator"]]]))
        slog.write("RESULT", "act took 12 ms\n1. opened Calculator")
        slog.end("self-test")
        Thread.sleep(forTimeInterval: 0.3)
        let logText = slog.currentFile.flatMap { try? String(contentsOf: $0, encoding: .utf8) } ?? ""
        check("session log written", logText.contains("YOU SAID") && logText.contains("open_app") && logText.contains("session ended"),
              slog.currentFile?.path ?? "no file")
        if let f = slog.currentFile { try? FileManager.default.removeItem(at: f) }

        print("\n\(failures == 0 ? "ALL PASSED" : "\(failures) FAILED")")
        return failures == 0 ? 0 : 1
    }

    private static func parse(_ combo: String) -> Bool {
        let parts = combo.lowercased().split(separator: "+").map(String.init)
        guard let last = parts.last, InputController.keyCodes[last] != nil else { return false }
        return parts.dropLast().allSatisfy { ["cmd", "shift", "option", "alt", "ctrl", "control", "fn"].contains($0) }
    }
}
