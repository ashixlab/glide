import AppKit
import ApplicationServices

/// A cheap (~5–20 ms) picture of "what state is the Mac in", taken before and after every action,
/// so each result says what actually changed instead of assuming success. Works for any app.
struct StateProbe {
    var frontPid: pid_t = 0
    var frontApp = ""
    var windowTitle = ""
    var windowFrame: CGRect = .zero
    var windowCount = 0
    var focus = ""
    var focusValue = ""            // first 400 chars of the focused element's value
    var focusValueLength = 0
    var dialog = ""                // sheet/dialog title if one is open
    var menuOpen = false
    var visibleWindows = 0
    var windowTitles: [String: String] = [:]   // W-id -> title, for every visible window
    var pixels: [UInt8]?           // low-res fingerprint, only for canvas apps

    static func capture(reader: ScreenReader, pixels: [UInt8]? = nil) -> StateProbe {
        var p = StateProbe()
        guard let app = NSWorkspace.shared.frontmostApplication else { return p }
        p.frontPid = app.processIdentifier
        p.frontApp = app.localizedName ?? ""
        let ax = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(ax, 0.3)
        let wins = WindowControl.windows(ax)
        p.windowCount = wins.count
        if let w = WindowControl.focusedWindow(ax) {
            p.windowTitle = string(w, kAXTitleAttribute)
            p.windowFrame = WindowControl.frame(w) ?? .zero
            p.dialog = AppState.dialog(in: w)
        }
        let (f, _) = reader.describeFocus(ax)
        p.focus = f
        var fe: CFTypeRef?
        if AXUIElementCopyAttributeValue(ax, kAXFocusedUIElementAttribute as CFString, &fe) == .success, let fe {
            var v: CFTypeRef?
            AXUIElementCopyAttributeValue(fe as! AXUIElement, kAXValueAttribute as CFString, &v)
            if let s = v as? String { p.focusValue = String(s.prefix(400)); p.focusValueLength = s.count }
            var role: CFTypeRef?
            AXUIElementCopyAttributeValue(fe as! AXUIElement, kAXRoleAttribute as CFString, &role)
            p.menuOpen = (role as? String) == "AXMenu" || (role as? String) == "AXMenuItem"
        }
        let ws = Workspace.windows()
        p.visibleWindows = ws.count
        for w in ws { p.windowTitles[w.id] = w.title }
        p.pixels = pixels
        return p
    }

    /// Human-readable list of what changed between two probes.
    static func changes(_ a: StateProbe, _ b: StateProbe) -> [String] {
        var out: [String] = []
        if a.frontPid != b.frontPid { out.append("now in front: \(b.frontApp)") }
        if a.windowTitle != b.windowTitle && a.frontPid == b.frontPid { out.append("window title: \"\(b.windowTitle.prefix(60))\"") }
        if a.windowFrame != b.windowFrame && a.frontPid == b.frontPid && a.windowTitle == b.windowTitle { out.append("window moved/resized") }
        if a.windowCount != b.windowCount && a.frontPid == b.frontPid { out.append("windows of app: \(a.windowCount)→\(b.windowCount)") }
        if a.visibleWindows != b.visibleWindows { out.append("visible windows: \(a.visibleWindows)→\(b.visibleWindows)") }
        // Titles of other windows (e.g. a background video's "Audio playing" disappearing after pause).
        for (id, t) in b.windowTitles where a.windowTitles[id] != nil && a.windowTitles[id] != t {
            if a.frontPid == b.frontPid && t == b.windowTitle { continue }
            out.append("\(id) title: \"\(t.prefix(50))\"")
        }
        if a.dialog != b.dialog { out.append(b.dialog.isEmpty ? "dialog closed" : "dialog open: \(b.dialog)") }
        if a.menuOpen != b.menuOpen { out.append(b.menuOpen ? "a menu is open" : "menu closed") }
        if a.focus != b.focus { out.append("focus → \(b.focus)") }
        if a.focusValue != b.focusValue || a.focusValueLength != b.focusValueLength {
            out.append("text in focused field changed (\(a.focusValueLength)→\(b.focusValueLength) chars)")
        }
        if let pa = a.pixels, let pb = b.pixels, ScreenCapture.detailChanged(pa, pb) { out.append("window pixels changed") }
        return out
    }

    private static func string(_ e: AXUIElement, _ attr: String) -> String {
        var v: CFTypeRef?
        AXUIElementCopyAttributeValue(e, attr as CFString, &v)
        return (v as? String) ?? ""
    }
}

/// Generic "what mode is the app in" signals, for any app: dialogs, open menus, selection, editing.
enum AppState {
    /// Title of a sheet or dialog attached to / shown as `window`, or "".
    static func dialog(in window: AXUIElement) -> String {
        var sub: CFTypeRef?
        AXUIElementCopyAttributeValue(window, kAXSubroleAttribute as CFString, &sub)
        if let s = sub as? String, s == "AXDialog" || s == "AXSystemDialog" { return title(window, fallback: "dialog") }
        for c in WindowControl.childrenOf(window) {
            var role: CFTypeRef?
            AXUIElementCopyAttributeValue(c, kAXRoleAttribute as CFString, &role)
            if (role as? String) == "AXSheet" { return title(c, fallback: "sheet") }
        }
        return ""
    }

    /// One line describing the app's state, e.g. `State: dialog "Save" open; 2 items selected; editing text`.
    static func line(app pid: pid_t) -> String {
        let ax = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(ax, 0.3)
        var parts: [String] = []
        if let w = WindowControl.focusedWindow(ax) {
            let d = dialog(in: w)
            if !d.isEmpty { parts.append("dialog \"\(d)\" is open — deal with it first") }
            var edited: CFTypeRef?
            if AXUIElementCopyAttributeValue(w, "AXDocumentEdited" as CFString, &edited) == .success, (edited as? Bool) == true {
                parts.append("unsaved changes")
            }
        }
        var fe: CFTypeRef?
        if AXUIElementCopyAttributeValue(ax, kAXFocusedUIElementAttribute as CFString, &fe) == .success, let fe {
            let el = fe as! AXUIElement
            var role: CFTypeRef?
            AXUIElementCopyAttributeValue(el, kAXRoleAttribute as CFString, &role)
            let r = role as? String ?? ""
            if r == "AXMenu" || r == "AXMenuItem" { parts.append("a menu is open (Esc closes it)") }
            var sel: CFTypeRef?
            if AXUIElementCopyAttributeValue(el, kAXSelectedTextAttribute as CFString, &sel) == .success,
               let s = sel as? String, !s.isEmpty { parts.append("\(s.count) chars of text selected") }
            var kids: CFTypeRef?
            if AXUIElementCopyAttributeValue(el, kAXSelectedChildrenAttribute as CFString, &kids) == .success,
               let k = kids as? [AXUIElement], !k.isEmpty { parts.append("\(k.count) item(s) selected") }
            if ScreenReader.editableRoles.contains(r) { parts.append("editing a text field") }
        }
        return parts.isEmpty ? "" : "State: " + parts.joined(separator: "; ")
    }

    private static func title(_ e: AXUIElement, fallback: String) -> String {
        var v: CFTypeRef?
        AXUIElementCopyAttributeValue(e, kAXTitleAttribute as CFString, &v)
        if let s = v as? String, !s.isEmpty { return s }
        AXUIElementCopyAttributeValue(e, kAXDescriptionAttribute as CFString, &v)
        if let s = v as? String, !s.isEmpty { return s }
        return fallback
    }
}
