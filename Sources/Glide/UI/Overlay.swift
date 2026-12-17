import AppKit
import SwiftUI

/// Click-through, capture-excluded window over the main display that shows
/// what the agent is doing: click pulses, highlights, a status pill and approval banners.
final class OverlayModel: ObservableObject {
    struct Mark: Identifiable { let id = UUID(); let rect: CGRect; let label: String }
    struct Pulse: Identifiable { let id = UUID(); let point: CGPoint }
    @Published var active = false
    @Published var marks: [Mark] = []
    @Published var pulses: [Pulse] = []
    @Published var banner: String?
}

final class OverlayController {
    let model = OverlayModel()
    let cursor = AgentCursorModel()
    private var window: NSPanel?

    private func ensureWindow() {
        guard window == nil, let screen = NSScreen.screens.first else { return }
        let w = NSPanel(contentRect: screen.frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        w.level = .screenSaver
        w.backgroundColor = .clear
        w.isOpaque = false
        w.hasShadow = false
        w.ignoresMouseEvents = true
        w.sharingType = .readOnly   // visible in screen recordings / sharing (our own screen capture excludes this app anyway)
        w.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        w.contentView = NSHostingView(rootView: ZStack {
            OverlayView(model: model)
            AgentCursorView(model: cursor)
        })
        w.setFrame(screen.frame, display: true)
        window = w
    }

    func setActive(_ on: Bool) {
        ensureWindow()
        model.active = on
        if on { window?.orderFrontRegardless() } else {
            model.marks.removeAll(); model.pulses.removeAll(); model.banner = nil
            cursor.visible = false
            window?.orderOut(nil)
        }
    }

    func pulse(at p: CGPoint) {
        let pulse = OverlayModel.Pulse(point: p)
        model.pulses.append(pulse)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) { [weak self] in
            self?.model.pulses.removeAll { $0.id == pulse.id }
        }
    }

    func highlight(_ rect: CGRect, label: String) {
        let m = OverlayModel.Mark(rect: rect, label: label)
        model.marks.append(m)
        DispatchQueue.main.asyncAfter(deadline: .now() + 6) { [weak self] in
            self?.model.marks.removeAll { $0.id == m.id }
        }
    }

    func banner(_ text: String?) { model.banner = text }

    // MARK: agent cursor

    /// Glide the agent cursor to `p` (screen points, top-left origin) with a label. Main thread.
    func glide(to p: CGPoint, kind: AgentCursorModel.Kind, label: String, duration: Double = 0.3) {
        ensureWindow()
        let c = cursor
        let now = Date()
        let start = c.visible ? c.position(at: now) : CGPoint(x: p.x - 140, y: p.y - 90)
        c.from = start
        c.to = p
        let dist = hypot(p.x - start.x, p.y - start.y)
        c.moveDuration = dist < 4 ? 0 : min(0.55, max(duration, dist / 2600))
        c.moveStart = now
        c.kind = kind
        c.label = label
        if kind != .drag { c.dragPath = [] }
        c.visible = true
        scheduleHide()
    }

    /// Label change without moving (keys, typing into the focused field, opening apps).
    func say(_ label: String, kind: AgentCursorModel.Kind) {
        guard cursor.visible else { return }
        cursor.label = label
        cursor.kind = kind
        scheduleHide()
    }

    func click() { cursor.clickAt = Date(); scheduleHide() }

    func drag(from a: CGPoint, to b: CGPoint, label: String) {
        cursor.dragPath = [a, b]
        glide(to: b, kind: .drag, label: label, duration: 0.45)
    }

    private func scheduleHide() {
        cursor.hideWork?.cancel()
        let w = DispatchWorkItem { [weak self] in self?.cursor.visible = false; self?.cursor.dragPath = [] }
        cursor.hideWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.0, execute: w)
    }
}

struct OverlayView: View {
    @ObservedObject var model: OverlayModel

    var body: some View {
        ZStack(alignment: .top) {
            if model.active {
                RoundedRectangle(cornerRadius: 10)
                    .strokeBorder(Brand.accent.opacity(0.45), lineWidth: 2)
                    .ignoresSafeArea()
            }

            ForEach(model.marks) { m in
                ZStack(alignment: .topLeading) {
                    RoundedRectangle(cornerRadius: 6)
                        .stroke(Color.yellow, lineWidth: 3)
                        .background(RoundedRectangle(cornerRadius: 6).fill(Color.yellow.opacity(0.12)))
                        .frame(width: max(m.rect.width, 16) + 8, height: max(m.rect.height, 16) + 8)
                    if !m.label.isEmpty {
                        Text(m.label)
                            .font(.system(size: 13, weight: .semibold))
                            .padding(.horizontal, 8).padding(.vertical, 4)
                            .background(Capsule().fill(Color.yellow))
                            .foregroundStyle(.black)
                            .offset(y: -28)
                    }
                }
                .position(x: m.rect.midX, y: m.rect.midY)
            }


            VStack(spacing: 8) {
                if model.active {
                    HStack(spacing: 7) {
                        Circle().fill(Brand.accent).frame(width: 7, height: 7)
                        Text("\(Brand.name) is working").font(.system(size: 12, weight: .semibold))
                        Text("Move the mouse to take over · Esc Esc to stop").font(.system(size: 11.5)).foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 12).padding(.vertical, 6)
                    .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(.regularMaterial))
                    .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).stroke(Brand.hairline, lineWidth: 1))
                }
                if let b = model.banner {
                    Text(b)
                        .font(.system(size: 14, weight: .semibold))
                        .padding(.horizontal, 14).padding(.vertical, 8)
                        .background(Capsule().fill(Color.orange))
                        .foregroundStyle(.white)
                }
            }
            .padding(.top, 34)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }
}
