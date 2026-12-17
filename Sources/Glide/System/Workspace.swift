import AppKit
import ApplicationServices

/// Every visible window on screen, with a stable short id (W1, W2…) and where it sits.
/// Lets the model and the user talk about "the top-left window" or "both" for any app.
struct VisibleWindow {
    let id: String
    let cgID: CGWindowID
    let pid: pid_t
    let app: String
    let bundleID: String
    let title: String
    let frame: CGRect          // AX / CG coordinates (top-left origin)
    let region: String         // top_left, right, full, center, …

    var line: String {
        "\(id) \(app)\(title.isEmpty ? "" : " \"\(title.prefix(70))\"") — \(region) (\(Int(frame.minX)),\(Int(frame.minY)) \(Int(frame.width))x\(Int(frame.height)))"
    }
}

enum Workspace {
    private static var ids: [CGWindowID: String] = [:]
    private static var next = 1
    private static let lock = NSLock()

    /// Visible normal windows, front to back. Excludes Glide itself.
    static func windows() -> [VisibleWindow] {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]
        else { return [] }
        let me = ProcessInfo.processInfo.processIdentifier
        lock.lock(); defer { lock.unlock() }
        var out: [VisibleWindow] = []
        for w in list {
            guard (w[kCGWindowLayer as String] as? Int) == 0,
                  let pid = w[kCGWindowOwnerPID as String] as? pid_t, pid != me,
                  let num = w[kCGWindowNumber as String] as? CGWindowID,
                  let b = w[kCGWindowBounds as String] as? [String: CGFloat] else { continue }
            let frame = CGRect(x: b["X"] ?? 0, y: b["Y"] ?? 0, width: b["Width"] ?? 0, height: b["Height"] ?? 0)
            // Skip Stage Manager thumbnails, palettes and other tiny windows.
            guard frame.width >= 220, frame.height >= 160 else { continue }
            let app = NSRunningApplication(processIdentifier: pid)
            guard app?.activationPolicy == .regular else { continue }
            let id: String
            if let known = ids[num] { id = known } else { id = "W\(next)"; next += 1; ids[num] = id }
            out.append(VisibleWindow(id: id, cgID: num, pid: pid,
                                     app: app?.localizedName ?? (w[kCGWindowOwnerName as String] as? String ?? "?"),
                                     bundleID: app?.bundleIdentifier ?? "",
                                     title: (w[kCGWindowName as String] as? String) ?? "",
                                     frame: frame, region: region(of: frame)))
        }
        return out
    }

    /// Where a window sits, in the same words the window action uses.
    static func region(of f: CGRect) -> String {
        guard let full = WindowControl.rect(for: "maximize") else { return "?" }
        let cover = (f.intersection(full).width * f.intersection(full).height) / max(1, full.width * full.height)
        if cover > 0.8 { return "full" }
        let c = CGPoint(x: f.midX, y: f.midY)
        let wide = f.width > full.width * 0.7, tall = f.height > full.height * 0.7
        let left = c.x < full.midX, top = c.y < full.midY
        if tall && !wide { return left ? "left" : "right" }
        if wide && !tall { return top ? "top" : "bottom" }
        if abs(c.x - full.midX) < full.width * 0.12 && abs(c.y - full.midY) < full.height * 0.15 { return "center" }
        return (top ? "top_" : "bottom_") + (left ? "left" : "right")
    }

    static func summary(limit: Int = 10) -> String {
        let ws = windows().prefix(limit)
        guard !ws.isEmpty else { return "Windows on screen: none" }
        return "Windows on screen (front first; target one with window_id):\n" + ws.map { "  " + $0.line }.joined(separator: "\n")
    }

    /// Finds a window by id ("W3") or by screen position ("top_left"), optionally limited to one app.
    static func find(_ spec: String, pid: pid_t? = nil) -> VisibleWindow? {
        let all = windows().filter { pid == nil || $0.pid == pid }
        if spec.uppercased().hasPrefix("W") { return all.first { $0.id == spec.uppercased() } }
        if let exact = all.first(where: { $0.region == spec }) { return exact }
        guard let r = WindowControl.rect(for: spec) else { return nil }
        return all.first { r.contains(CGPoint(x: $0.frame.midX, y: $0.frame.midY)) }
    }

    /// The AX window element for a visible window (matched by frame).
    static func axWindow(_ v: VisibleWindow) -> AXUIElement? {
        let ax = AXUIElementCreateApplication(v.pid)
        let cands = WindowControl.windows(ax)
        if let best = cands.min(by: { dist(WindowControl.frame($0), v.frame) < dist(WindowControl.frame($1), v.frame) }),
           dist(WindowControl.frame(best), v.frame) < 60 { return best }
        // Fall back to the title, or the only window the app has.
        if !v.title.isEmpty, let byTitle = cands.first(where: { w in
            var t: CFTypeRef?
            AXUIElementCopyAttributeValue(w, kAXTitleAttribute as CFString, &t)
            return (t as? String) == v.title
        }) { return byTitle }
        return cands.count == 1 ? cands.first : nil
    }

    private static func dist(_ a: CGRect?, _ b: CGRect) -> CGFloat {
        guard let a else { return .greatestFiniteMagnitude }
        return abs(a.minX - b.minX) + abs(a.minY - b.minY) + abs(a.width - b.width) + abs(a.height - b.height)
    }

    /// Brings one specific window to the front and makes it the key window, without moving it.
    @discardableResult
    static func focus(_ v: VisibleWindow, click: (CGPoint) -> Void) -> Bool {
        guard let app = NSRunningApplication(processIdentifier: v.pid) else { return false }
        app.activate()
        if let w = axWindow(v) {
            AXUIElementSetAttributeValue(w, kAXMainAttribute as CFString, kCFBooleanTrue)
            AXUIElementPerformAction(w, kAXRaiseAction as CFString)
        }
        usleep(120_000)
        // Some apps (Chrome) only switch the key window on a real click: click the title bar strip.
        let ax = AXUIElementCreateApplication(v.pid)
        let focusedFrame = WindowControl.focusedWindow(ax).flatMap(WindowControl.frame)
        if focusedFrame.map({ abs($0.minX - v.frame.minX) + abs($0.minY - v.frame.minY) > 20 }) ?? true {
            click(CGPoint(x: v.frame.midX, y: v.frame.minY + 10))
            usleep(150_000)
        }
        return true
    }
}
