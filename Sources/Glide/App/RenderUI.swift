import AppKit
import SwiftUI

/// `Glide --render-ui <dir>`: renders the panel in a few states and the agent cursor to PNGs,
/// so the design can be checked without showing anything on screen.
enum RenderUI {
    @MainActor
    static func run(dir: String) -> Int32 {
        SettingsStore.previewMode = true
        let settings = SettingsStore()
        let session = AgentSession(settings: settings, overlay: OverlayController())
        let ui = PanelUIState()
        ui.staticFeed = true
        ui.previewHasKey = true
        let backdrop = LinearGradient(colors: [Color(red: 0.12, green: 0.13, blue: 0.2), Color(red: 0.25, green: 0.2, blue: 0.35)],
                                      startPoint: .topLeading, endPoint: .bottomTrailing)
        func save(_ name: String, _ view: some View, size: CGSize, dark: Bool = true) {
            let r = ImageRenderer(content: view.frame(width: size.width, height: size.height)
                .environment(\.colorScheme, dark ? .dark : .light))
            r.scale = 2
            guard let img = r.cgImage else { print("render failed: \(name)"); return }
            let url = URL(fileURLWithPath: dir).appendingPathComponent(name + ".png")
            let dest = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil)!
            CGImageDestinationAddImage(dest, img, nil)
            CGImageDestinationFinalize(dest)
            print("wrote \(url.path)")
        }
        // Panel previews: use --snapshot-ui (real controls). This renders the agent orb only.
        // Cursor mid-glide over a fake window, with a click burst and a chip.
        let cm = AgentCursorModel()
        cm.visible = true
        cm.from = CGPoint(x: 120, y: 120); cm.to = CGPoint(x: 360, y: 230)
        cm.moveStart = Date().addingTimeInterval(-0.62); cm.moveDuration = 0.3
        cm.kind = .click; cm.label = "Click “Send”"; cm.clickAt = Date().addingTimeInterval(-0.15)
        let fakeWindow = ZStack(alignment: .topLeading) {
            Color(white: 0.96)
            RoundedRectangle(cornerRadius: 8).fill(Color.blue).frame(width: 90, height: 32).position(x: 360, y: 230)
            Text("Send").foregroundStyle(.white).font(.system(size: 13, weight: .semibold)).position(x: 360, y: 230)
            AgentCursorView(model: cm)
        }
        save("cursor-click", fakeWindow, size: CGSize(width: 520, height: 340), dark: false)

        let fm = AgentCursorModel()
        fm.visible = true; fm.from = CGPoint(x: 80, y: 280); fm.to = CGPoint(x: 440, y: 80)
        fm.moveStart = Date().addingTimeInterval(-0.2); fm.moveDuration = 0.4
        fm.kind = .type; fm.label = "Type “hello world”"
        save("cursor-flight", ZStack(alignment: .topLeading) { Color(white: 0.96); AgentCursorView(model: fm) },
             size: CGSize(width: 520, height: 340), dark: false)

        let tm = AgentCursorModel()
        tm.visible = true; tm.from = CGPoint(x: 80, y: 280); tm.to = CGPoint(x: 260, y: 150)
        tm.moveStart = Date().addingTimeInterval(-1); tm.moveDuration = 0.3
        tm.kind = .type; tm.label = "Type “hello world”"
        save("cursor-type", ZStack(alignment: .topLeading) {
            Color(white: 0.96)
            RoundedRectangle(cornerRadius: 6).fill(.white).overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.gray.opacity(0.4)))
                .frame(width: 340, height: 32).position(x: 260, y: 150)
            AgentCursorView(model: tm)
        }, size: CGSize(width: 520, height: 340), dark: false)

        let dm = AgentCursorModel()
        dm.visible = true; dm.from = CGPoint(x: 140, y: 120); dm.to = CGPoint(x: 380, y: 250)
        dm.moveStart = Date().addingTimeInterval(-1); dm.moveDuration = 0.3
        dm.kind = .drag; dm.label = "Drag"; dm.dragPath = [CGPoint(x: 140, y: 120), CGPoint(x: 380, y: 250)]
        save("cursor-drag", ZStack(alignment: .topLeading) { Color.white; AgentCursorView(model: dm) },
             size: CGSize(width: 520, height: 340), dark: false)
        return 0
    }
}

/// `Glide --snapshot-ui <dir>`: builds the real panel window off-screen (real text fields, buttons and
/// layout, unlike ImageRenderer) and saves each state as a PNG, composited on a desktop-like backdrop.
enum SnapshotUI {
    @MainActor
    static func run(dir: String) -> Int32 {
        SettingsStore.previewMode = true
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let settings = SettingsStore()
        settings.provider = .geminiLive
        let session = AgentSession(settings: settings, overlay: OverlayController())
        let ui = PanelUIState()
        ui.previewHasKey = true
        let win = PanelWindow(rootView: PanelView(session: session, settings: settings, ui: ui), width: PanelView.width)
        ui.onHeight = { h in win.fit(height: h) }
        win.setFrameOrigin(NSPoint(x: -6000, y: -6000))   // off every screen
        win.orderFrontRegardless()

        func settle() { RunLoop.current.run(until: Date().addingTimeInterval(0.35)) }
        func shot(_ name: String, dark: Bool) {
            win.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            settle(); settle()
            guard let view = win.contentView,
                  let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(view.bounds.width * 2), pixelsHigh: Int(view.bounds.height * 2),
                                             bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                             colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return }
            rep.size = view.bounds.size   // 2× pixels for crisp screenshots
            view.cacheDisplay(in: view.bounds, to: rep)
            let pad: CGFloat = 24
            let size = NSSize(width: view.bounds.width + pad * 2, height: view.bounds.height + pad * 2)
            let out = NSImage(size: size, flipped: false) { r in
                (dark ? NSColor(red: 0.13, green: 0.14, blue: 0.19, alpha: 1) : NSColor(white: 0.88, alpha: 1)).setFill()
                r.fill()
                // Stand-in for the window material, which cacheDisplay can't capture.
                (dark ? NSColor(white: 0.16, alpha: 1) : NSColor(white: 0.97, alpha: 1)).setFill()
                let card = NSBezierPath(roundedRect: NSRect(x: pad, y: pad, width: view.bounds.width, height: view.bounds.height),
                                        xRadius: PanelWindow.cornerRadius, yRadius: PanelWindow.cornerRadius)
                card.fill()
                card.addClip()
                rep.draw(in: NSRect(x: pad, y: pad, width: view.bounds.width, height: view.bounds.height))
                return true
            }
            guard let big = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width * 2), pixelsHigh: Int(size.height * 2),
                                             bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                             colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return }
            big.size = size
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: big)
            out.draw(in: NSRect(origin: .zero, size: size))
            NSGraphicsContext.restoreGraphicsState()
            guard let png = big.representation(using: .png, properties: [:]) else { return }
            let url = URL(fileURLWithPath: dir).appendingPathComponent("\(name).png")
            try? png.write(to: url)
            print("wrote \(url.path)  (\(Int(view.bounds.width))×\(Int(view.bounds.height)))")
        }

        session.setPreview(status: .idle, activity: "", lines: [], micLevel: 0, reaction: nil, confirmation: nil)
        shot("idle", dark: true)
        shot("idle-light", dark: false)
        session.setPreview(status: .acting, activity: "Move window → left", lines: [
            ChatLine(role: .answer, text: "The Golden Gate Bridge is about 2.7 km long, end to end."),
            ChatLine(role: .answer, text: "The video has 1.2M views."),
        ], micLevel: 0.25, reaction: 940, confirmation: nil)
        shot("acting", dark: true)
        session.setPreview(status: .confirming, activity: "", lines: [], micLevel: 0, reaction: 1210,
                           confirmation: "Move ~/Desktop/test folder/index.html to the Trash")
        shot("approval", dark: true)
        session.setPreview(status: .idle, activity: "", lines: [], micLevel: 0, reaction: nil, confirmation: nil)
        ui.previewHasKey = false; ui.objectWillChange.send()
        shot("setup", dark: true)
        ui.previewHasKey = true
        ui.showSettings = true
        for (i, n) in ["models", "behavior", "permissions"].enumerated() {
            ui.settingsUI.section = i
            shot("settings-\(n)", dark: true)
        }
        ui.settingsUI.section = 0
        shot("settings-models-light", dark: false)
        win.orderOut(nil)
        return 0
    }
}

/// `Glide --render-icon <file.png>`: the 1024×1024 app icon (an orb with its comet tail on a deep blue tile).
enum AppIconRender {
    @MainActor
    static func run(path: String) -> Int32 {
        let icon = ZStack {
            // macOS icon grid: an 824-pt rounded tile centred on a 1024 canvas.
            RoundedRectangle(cornerRadius: 185, style: .continuous)
                .fill(LinearGradient(colors: [Color(red: 0.09, green: 0.11, blue: 0.27), Color(red: 0.20, green: 0.16, blue: 0.45)],
                                     startPoint: .top, endPoint: .bottom))
                .overlay(RoundedRectangle(cornerRadius: 185, style: .continuous)
                    .fill(RadialGradient(colors: [Brand.accent.opacity(0.45), .clear], center: UnitPoint(x: 0.62, y: 0.4),
                                         startRadius: 10, endRadius: 420)))
                .frame(width: 824, height: 824)
                .shadow(color: .black.opacity(0.35), radius: 18, y: 10)
            // Comet tail.
            Capsule()
                .fill(LinearGradient(colors: [Brand.accent2.opacity(0), Brand.accent.opacity(0.95)], startPoint: .leading, endPoint: .trailing))
                .frame(width: 440, height: 120)
                .rotationEffect(.degrees(-32))
                .offset(x: -95, y: 70)
            // Orb.
            Circle().fill(RadialGradient(colors: [Brand.accent.opacity(0.75), .clear], center: .center, startRadius: 40, endRadius: 230))
                .frame(width: 460, height: 460).offset(x: 110, y: -70)
            Circle().fill(.white).frame(width: 190, height: 190)
                .overlay(Circle().stroke(Brand.gradient, lineWidth: 46))
                .shadow(color: Brand.accent, radius: 30)
                .offset(x: 110, y: -70)
        }
        .frame(width: 1024, height: 1024)
        let r = ImageRenderer(content: icon)
        r.scale = 1
        guard let cg = r.cgImage else { return 1 }
        let dest = CGImageDestinationCreateWithURL(URL(fileURLWithPath: path) as CFURL, "public.png" as CFString, 1, nil)!
        CGImageDestinationAddImage(dest, cg, nil)
        CGImageDestinationFinalize(dest)
        print("wrote \(path)")
        return 0
    }
}
