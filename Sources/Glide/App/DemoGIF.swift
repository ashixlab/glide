import AppKit
import SwiftUI

/// `Glide --demo-frames <dir>`: renders a short scripted demo (no real apps are touched) as PNG frames:
/// you ask Glide to open Notes and write a list; the orb flies to the Dock, Notes opens, the list is typed.
/// The real panel is captured off-screen in each state. Turn the frames into a GIF/MP4 with scripts/make-demo.sh.
enum DemoFrames {
    static let size = CGSize(width: 960, height: 600)
    static let fps = 20.0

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
        win.appearance = NSAppearance(named: .darkAqua)
        win.setFrameOrigin(NSPoint(x: -6000, y: -6000))
        win.orderFrontRegardless()

        func capture() -> NSImage {
            RunLoop.current.run(until: Date().addingTimeInterval(0.3))
            RunLoop.current.run(until: Date().addingTimeInterval(0.3))
            let view = win.contentView!
            let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds)!
            view.cacheDisplay(in: view.bounds, to: rep)
            let img = NSImage(size: view.bounds.size, flipped: false) { r in
                NSColor(red: 0.15, green: 0.155, blue: 0.19, alpha: 0.96).setFill()
                let card = NSBezierPath(roundedRect: r, xRadius: PanelWindow.cornerRadius, yRadius: PanelWindow.cornerRadius)
                card.fill()
                card.addClip()
                rep.draw(in: r)
                return true
            }
            return img
        }

        let request = "Open Notes and write a shopping list"
        // Panel states.
        session.setPreview(status: .idle, activity: "", lines: [], micLevel: 0, reaction: nil, confirmation: nil)
        var typing: [NSImage] = []
        for n in [0, 6, 12, 19, 26, 32, request.count] {
            ui.draft = String(request.prefix(n))
            typing.append(capture())
        }
        ui.draft = ""
        session.setPreview(status: .acting, activity: "Open Notes", lines: [], micLevel: 0.2, reaction: 610, confirmation: nil)
        let opening = capture()
        session.setPreview(status: .acting, activity: "Type “Shopping list…”", lines: [], micLevel: 0.1, reaction: 610, confirmation: nil)
        let typingPanel = capture()
        session.setPreview(status: .idle, activity: "", lines: [ChatLine(role: .answer, text: "Added 4 items to a new note in Notes.")],
                           micLevel: 0, reaction: 610, confirmation: nil)
        let done = capture()
        win.orderOut(nil)

        // Layout (top-left origin, points).
        let panelScale: CGFloat = 0.82
        let panelOrigin = CGPoint(x: size.width - PanelView.width * panelScale - 22, y: 40)
        let dockIcons = 6
        let dockY = size.height - 40
        func dockX(_ i: Int) -> CGFloat { size.width / 2 + (CGFloat(i) - CGFloat(dockIcons - 1) / 2) * 58 }
        let notesIcon = CGPoint(x: dockX(2), y: dockY)
        let notesFrame = CGRect(x: 60, y: 70, width: 470, height: 380)
        let bodyPoint = CGPoint(x: notesFrame.minX + 210, y: notesFrame.minY + 120)
        let listText = "Shopping list\n• Milk\n• Eggs\n• Bread\n• Coffee"

        let total = 8.0
        let frames = Int(total * fps)
        let cursor = AgentCursorModel()
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)

        for f in 0..<frames {
            let t = Double(f) / fps
            // Panel image for this moment.
            let panel: NSImage
            switch t {
            case ..<1.6: panel = typing[min(typing.count - 1, Int(t / 1.4 * Double(typing.count - 1)))]
            case ..<2.9: panel = opening
            case ..<6.3: panel = typingPanel
            default: panel = done
            }
            // Orb: path segments (start time, duration, from, to, kind, label).
            cursor.visible = t >= 1.6 && t < 6.6
            let now = Date()
            func move(_ start: Double, _ dur: Double, _ a: CGPoint, _ b: CGPoint, _ kind: AgentCursorModel.Kind, _ label: String) {
                cursor.from = a; cursor.to = b; cursor.moveDuration = dur
                cursor.moveStart = now.addingTimeInterval(-(t - start))
                cursor.kind = kind; cursor.label = label
            }
            let start = CGPoint(x: panelOrigin.x + 30, y: panelOrigin.y + 60)
            if t < 2.9 {
                move(1.6, 0.6, start, notesIcon, .click, "Open Notes")
                cursor.clickAt = now.addingTimeInterval(-(t - 2.3))
            } else {
                move(2.9, 0.55, notesIcon, bodyPoint, .type, "Type “Shopping list…”")
                cursor.clickAt = .distantPast
            }
            let notesOpen = max(0, min(1, (t - 2.4) / 0.35))
            let typed = t < 3.5 ? 0 : min(listText.count, Int((t - 3.5) / 2.4 * Double(listText.count)))

            let scene = DemoScene(panel: panel, panelOrigin: panelOrigin, panelScale: panelScale, cursor: cursor,
                                  notesFrame: notesFrame, notesOpen: notesOpen, noteText: String(listText.prefix(typed)),
                                  caret: typed < listText.count || Int(t * 2) % 2 == 0, dockIcons: dockIcons, dockX: dockX, dockY: dockY,
                                  activeDock: t > 2.4 ? 2 : nil)
                .frame(width: size.width, height: size.height)
                .environment(\.colorScheme, .dark)
            let r = ImageRenderer(content: scene)
            r.scale = 1
            guard let cg = r.cgImage else { continue }
            let url = URL(fileURLWithPath: dir).appendingPathComponent(String(format: "f%04d.png", f))
            let dest = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil)!
            CGImageDestinationAddImage(dest, cg, nil)
            CGImageDestinationFinalize(dest)
        }
        print("wrote \(frames) frames to \(dir)")
        return 0
    }
}

/// A stand-in Mac desktop: wallpaper, menu bar, Dock, a Notes-like window, Glide's panel and the orb.
private struct DemoScene: View {
    let panel: NSImage
    let panelOrigin: CGPoint
    let panelScale: CGFloat
    @ObservedObject var cursor: AgentCursorModel
    let notesFrame: CGRect
    let notesOpen: Double
    let noteText: String
    let caret: Bool
    let dockIcons: Int
    let dockX: (Int) -> CGFloat
    let dockY: CGFloat
    let activeDock: Int?

    private let icons: [(String, Color)] = [
        ("face.smiling", Color(red: 0.25, green: 0.55, blue: 1.0)),
        ("safari", Color(red: 0.2, green: 0.6, blue: 0.95)),
        ("note.text", Color(red: 1.0, green: 0.78, blue: 0.2)),
        ("music.note", Color(red: 0.98, green: 0.3, blue: 0.4)),
        ("message.fill", Color(red: 0.25, green: 0.8, blue: 0.4)),
        ("gearshape.fill", Color(white: 0.55)),
    ]

    var body: some View {
        ZStack(alignment: .topLeading) {
            LinearGradient(colors: [Color(red: 0.10, green: 0.12, blue: 0.30), Color(red: 0.32, green: 0.20, blue: 0.48),
                                    Color(red: 0.75, green: 0.42, blue: 0.48)],
                           startPoint: .topLeading, endPoint: .bottomTrailing)
            menuBar
            if notesOpen > 0 { notes.opacity(notesOpen).scaleEffect(0.94 + 0.06 * notesOpen) }
            dock
            Image(nsImage: panel)
                .resizable()
                .frame(width: panel.size.width * panelScale, height: panel.size.height * panelScale)
                .shadow(color: .black.opacity(0.45), radius: 18, y: 8)
                .offset(x: panelOrigin.x, y: panelOrigin.y)
            AgentCursorView(model: cursor)
        }
    }

    private var menuBar: some View {
        HStack(spacing: 18) {
            Image(systemName: "apple.logo").font(.system(size: 13))
            Text(activeDock == 2 ? "Notes" : "Finder").font(.system(size: 13, weight: .bold))
            ForEach(["File", "Edit", "View", "Window"], id: \.self) { Text($0).font(.system(size: 13)) }
            Spacer()
            GlideMark(size: 16)
            Image(systemName: "wifi").font(.system(size: 12))
            Text("Thu 10:41").font(.system(size: 13))
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 16)
        .frame(width: DemoFrames.size.width, height: 26)
        .background(Color.black.opacity(0.22))
    }

    private var dock: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(Color.white.opacity(0.18))
                .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).stroke(Color.white.opacity(0.25), lineWidth: 1))
                .frame(width: CGFloat(dockIcons) * 58 + 14, height: 62)
                .position(x: DemoFrames.size.width / 2, y: dockY)
            ForEach(0..<dockIcons, id: \.self) { i in
                ZStack {
                    RoundedRectangle(cornerRadius: 11, style: .continuous).fill(icons[i].1.gradient).frame(width: 46, height: 46)
                    Image(systemName: icons[i].0).font(.system(size: 22, weight: .semibold)).foregroundStyle(.white)
                }
                .position(x: dockX(i), y: dockY)
                if activeDock == i {
                    Circle().fill(Color.white.opacity(0.8)).frame(width: 4, height: 4).position(x: dockX(i), y: dockY + 29)
                }
            }
        }
    }

    private var notes: some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 7) {
                    ForEach([Color.red, Color.yellow, Color.green], id: \.self) { Circle().fill($0.opacity(0.85)).frame(width: 11, height: 11) }
                }
                .padding(.bottom, 10)
                Text("iCloud").font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
                Label("Notes", systemImage: "folder").font(.system(size: 12.5))
                    .padding(.horizontal, 8).padding(.vertical, 4)
                    .background(RoundedRectangle(cornerRadius: 6).fill(Color.yellow.opacity(0.35)))
                Label("Recipes", systemImage: "folder").font(.system(size: 12.5)).padding(.horizontal, 8)
                Spacer()
            }
            .padding(14)
            .frame(width: 140, alignment: .leading)
            .background(Color(white: 0.17))
            VStack(alignment: .leading, spacing: 0) {
                Text("Today at 10:41").font(.system(size: 11)).foregroundStyle(.secondary).frame(maxWidth: .infinity)
                    .padding(.top, 14).padding(.bottom, 16)
                (Text(firstLine).font(.system(size: 20, weight: .bold)) + Text(rest).font(.system(size: 14))
                    + Text(caret ? "|" : " ").font(.system(size: 15)).foregroundColor(Color.yellow))
                    .lineSpacing(5)
                Spacer()
            }
            .padding(.horizontal, 24)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(white: 0.12))
        }
        .foregroundStyle(.white)
        .frame(width: notesFrame.width, height: notesFrame.height)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(Color.white.opacity(0.12), lineWidth: 1))
        .shadow(color: .black.opacity(0.45), radius: 24, y: 10)
        .offset(x: notesFrame.minX, y: notesFrame.minY)
    }

    private var firstLine: String { noteText.split(separator: "\n", maxSplits: 1).first.map(String.init) ?? "" }
    private var rest: String {
        guard let i = noteText.firstIndex(of: "\n") else { return "" }
        return String(noteText[i...])
    }
}
