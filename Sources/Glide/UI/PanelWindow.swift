import AppKit
import SwiftUI

/// Glide's panel window: borderless, rounded, translucent, floating, and draggable by its header.
/// We draw our own corners so nothing gets clipped by a system title bar.
final class PanelWindow: NSPanel {
    static let cornerRadius: CGFloat = 16
    private let effect = NSVisualEffectView()

    init<Content: View>(rootView: Content, width: CGFloat) {
        super.init(contentRect: NSRect(x: 0, y: 0, width: width, height: 200),
                   styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        isFloatingPanel = true
        level = .floating
        hidesOnDeactivate = false
        becomesKeyOnlyIfNeeded = true
        backgroundColor = .clear
        isOpaque = false
        hasShadow = true
        sharingType = .none
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

        effect.material = .popover
        effect.blendingMode = .behindWindow
        effect.state = .active
        effect.maskImage = Self.roundedMask(radius: Self.cornerRadius)
        effect.wantsLayer = true

        let host = NSHostingView(rootView: rootView)
        host.sizingOptions = []   // the app sizes the window to the content, keeping the top edge put
        host.translatesAutoresizingMaskIntoConstraints = true
        host.autoresizingMask = [.width, .height]
        host.frame = effect.bounds
        effect.addSubview(host)

        // A hairline edge so the panel reads as a card on any background.
        let border = BorderView(radius: Self.cornerRadius)
        border.autoresizingMask = [.width, .height]
        border.frame = effect.bounds
        effect.addSubview(border)

        contentView = effect
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    /// Resize to `height`, keeping the top edge where it is.
    func fit(height: CGFloat) {
        let h = height.rounded()
        var f = frame
        guard h > 40, abs(f.height - h) > 0.5 else { return }
        f.origin.y += f.height - h
        f.size.height = h
        setFrame(f, display: true, animate: false)
        invalidateShadow()
    }

    private static func roundedMask(radius: CGFloat) -> NSImage {
        let edge = radius * 2 + 1
        let img = NSImage(size: NSSize(width: edge, height: edge), flipped: false) { r in
            NSColor.black.setFill()
            NSBezierPath(roundedRect: r, xRadius: radius, yRadius: radius).fill()
            return true
        }
        img.capInsets = NSEdgeInsets(top: radius, left: radius, bottom: radius, right: radius)
        img.resizingMode = .stretch
        return img
    }

    private final class BorderView: NSView {
        let radius: CGFloat
        init(radius: CGFloat) { self.radius = radius; super.init(frame: .zero) }
        required init?(coder: NSCoder) { fatalError() }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func draw(_ dirtyRect: NSRect) {
            let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: radius - 0.5, yRadius: radius - 0.5)
            path.lineWidth = 1
            NSColor.labelColor.withAlphaComponent(0.12).setStroke()
            path.stroke()
        }
    }
}
