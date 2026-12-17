import AppKit
import ApplicationServices

/// One element the model can target by ref.
struct UINode {
    let ref: String
    let role: String
    let label: String
    let value: String
    let frame: CGRect
    let element: AXUIElement
    let canPress: Bool
}

/// A compact, text-only view of the frontmost app built from the macOS accessibility tree.
/// Reading this is ~10–60 ms and far cheaper for the model than a screenshot.
struct ScreenSnapshot {
    let appName: String
    let windowTitle: String
    let header: String
    let lines: [String]
    let nodes: [String: UINode]
    let takenAt: Date
    /// Where typed text would go right now, e.g. `textarea "Chat input" in "Copilot Chat"`.
    var focus: String = "nothing"
    var focusEditable = false

    var text: String { ([header] + lines).joined(separator: "\n") }
    /// Few elements usually means a canvas / game / poorly-accessible app: send pixels too.
    var isThin: Bool { nodes.count < 8 }
}

final class ScreenReader {
    private var refByKey: [String: String] = [:]
    private var nextRef = 1
    private var enabledManualAX = Set<pid_t>()
    private var electron: [pid_t: Bool] = [:]
    /// Every ref ever shown, with its role and label, so an outdated ref can be matched on the current screen.
    private var refHistory: [String: (role: String, label: String)] = [:]

    /// Finds the element an outdated ref meant (same role + label) in the latest snapshot.
    func resolveStale(_ ref: String) -> UINode? {
        guard let h = refHistory[ref], !h.label.isEmpty, let snap = last else { return nil }
        let r = "AX" + h.role.prefix(1).uppercased() + h.role.dropFirst()
        return snap.nodes.values.first { $0.label == h.label && $0.role.lowercased() == r.lowercased() }
            ?? snap.nodes.values.first { $0.label == h.label }
    }
    private(set) var last: ScreenSnapshot?

    var maxNodes = 300
    var maxDepth = 40

    private static let attrs: [String] = [
        kAXRoleAttribute, kAXSubroleAttribute, kAXTitleAttribute, kAXDescriptionAttribute,
        kAXValueAttribute, kAXPositionAttribute, kAXSizeAttribute, kAXChildrenAttribute,
        kAXFocusedAttribute, kAXEnabledAttribute, kAXSelectedAttribute, "AXPlaceholderValue",
    ]

    private static let interesting: Set<String> = [
        "AXButton", "AXCheckBox", "AXRadioButton", "AXTextField", "AXTextArea", "AXComboBox",
        "AXPopUpButton", "AXMenuButton", "AXLink", "AXMenuItem", "AXMenuBarItem", "AXSlider",
        "AXIncrementor", "AXCell", "AXStaticText", "AXImage", "AXDisclosureTriangle", "AXHeading",
        "AXTab", "AXColorWell", "AXSegmentedControl", "AXDateField", "AXSearchField",
    ]

    private static let pressable: Set<String> = [
        "AXButton", "AXCheckBox", "AXRadioButton", "AXPopUpButton", "AXMenuButton", "AXMenuItem",
        "AXMenuBarItem", "AXDisclosureTriangle", "AXLink", "AXTab", "AXIncrementor",
    ]

    func resetRefs() {
        refByKey.removeAll()
        nextRef = 1
    }

    func node(_ ref: String) -> UINode? { last?.nodes[ref] }

    /// Snapshot the focused window of the frontmost app (or of `pid`).
    func snapshot(pid explicitPid: pid_t? = nil) -> ScreenSnapshot {
        let front = NSWorkspace.shared.frontmostApplication
        let pid = explicitPid ?? front?.processIdentifier ?? 0
        let appName = NSRunningApplication(processIdentifier: pid)?.localizedName ?? "Unknown"
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.6)

        // Chrome / Electron only expose their full tree when asked, and build it lazily.
        var firstTime = false
        if !enabledManualAX.contains(pid) {
            AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue)
            AXUIElementSetAttributeValue(app, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
            enabledManualAX.insert(pid)
            firstTime = true
        }
        let slowApp = isElectron(pid)
        if firstTime && slowApp { usleep(250_000) }

        var window: AXUIElement?
        if let w: AXUIElement = copy(app, kAXFocusedWindowAttribute) { window = w }
        else if let ws: [AXUIElement] = copy(app, kAXWindowsAttribute), let w = ws.first { window = w }

        let screen = NSScreen.screens.first?.frame.size ?? .zero
        var nodes: [String: UINode] = [:]
        var lines: [String] = []
        var title = ""
        var winFrame = CGRect(origin: .zero, size: screen)

        if let window {
            title = copy(window, kAXTitleAttribute) ?? ""
            if let p: CGPoint = point(window), let s: CGSize = size(window) { winFrame = CGRect(origin: p, size: s) }
            walk(window, depth: 0, clip: winFrame, nodes: &nodes, lines: &lines)
            // Electron apps (VS Code, Slack…) fill their tree in over a second or so: wait for it.
            var tries = 0
            while slowApp && nodes.count < 8 && tries < 5 {
                usleep(300_000); tries += 1
                nodes.removeAll(); lines.removeAll()
                walk(window, depth: 0, clip: winFrame, nodes: &nodes, lines: &lines)
            }
        }

        // Popover menus / sheets that live outside the focused window.
        if let focused: AXUIElement = copy(app, kAXFocusedUIElementAttribute), lines.count < maxNodes {
            if let role: String = copy(focused, kAXRoleAttribute), role == "AXMenu" || role == "AXMenuItem" {
                walk(focused, depth: 0, clip: CGRect(origin: .zero, size: screen), nodes: &nodes, lines: &lines)
            }
        }

        let (focusText, editable) = describeFocus(app)
        let header = """
        Keyboard focus: \(focusText)\(editable ? "" : " (not a text field: typing without a ref goes nowhere useful)")
        App: \(appName) | Window: "\(title)" at (\(Int(winFrame.minX)),\(Int(winFrame.minY)) \(Int(winFrame.width))x\(Int(winFrame.height))) | Screen: \(Int(screen.width))x\(Int(screen.height)) pts
        Elements (ref role "label" ="value" @center [flags]):
        """
        var snap = ScreenSnapshot(appName: appName, windowTitle: title, header: header,
                                  lines: lines, nodes: nodes, takenAt: Date())
        snap.focus = focusText
        snap.focusEditable = editable
        last = snap
        return snap
    }

    static let editableRoles: Set<String> = ["AXTextArea", "AXTextField", "AXComboBox", "AXSearchField"]

    /// Describes the element with keyboard focus and the labelled area it sits in.
    func describeFocus(_ app: AXUIElement) -> (String, Bool) {
        guard let f: AXUIElement = copy(app, kAXFocusedUIElementAttribute) else { return ("nothing", false) }
        let role: String = copy(f, kAXRoleAttribute) ?? "?"
        let editable = Self.editableRoles.contains(role) || (copy(f, "AXEditable") as Bool? ?? false)
        func name(_ e: AXUIElement) -> String {
            for a in [kAXTitleAttribute, kAXDescriptionAttribute, "AXPlaceholderValue", kAXRoleDescriptionAttribute] as [String] {
                if let v: String = copy(e, a), !v.isEmpty, v.count < 120 { return clean(v) }
            }
            return ""
        }
        var parts = ["\(role.replacingOccurrences(of: "AX", with: "").lowercased()) \"\(name(f).prefix(60))\""]
        // Walk up to name the panel it is in (e.g. "Chat", "Editor", "Terminal").
        var cur = f, seen = 0
        while seen < 14, let parent: AXUIElement = copy(cur, kAXParentAttribute) {
            seen += 1; cur = parent
            let r: String = copy(parent, kAXRoleAttribute) ?? ""
            if r == "AXWindow" || r == "AXApplication" { break }
            let n: String = copy(parent, kAXDescriptionAttribute) ?? copy(parent, kAXTitleAttribute) ?? ""
            if !n.isEmpty, n.count < 80, parts.count < 3 { parts.append("in \"\(clean(n))\"") }
        }
        return (parts.joined(separator: " "), editable)
    }

    /// The text currently in the focused element (to check where typing landed).
    func focusedValue(pid: pid_t) -> String? {
        let app = AXUIElementCreateApplication(pid)
        guard let f: AXUIElement = copy(app, kAXFocusedUIElementAttribute) else { return nil }
        return copy(f, kAXValueAttribute)
    }

    private func isElectron(_ pid: pid_t) -> Bool {
        if let v = electron[pid] { return v }
        let url = NSRunningApplication(processIdentifier: pid)?.bundleURL
        let v = url.map { FileManager.default.fileExists(atPath: $0.appendingPathComponent("Contents/Frameworks/Electron Framework.framework").path) } ?? false
        electron[pid] = v
        return v
    }

    /// Lines-level diff against a previous snapshot, used to keep observations small.
    static func diff(old: ScreenSnapshot?, new: ScreenSnapshot) -> String {
        guard let old, old.appName == new.appName, old.windowTitle == new.windowTitle else { return new.text }
        let o = Set(old.lines), n = Set(new.lines)
        let removed = old.lines.filter { !n.contains($0) }
        let added = new.lines.filter { !o.contains($0) }
        if removed.isEmpty && added.isEmpty { return "(screen unchanged)\n" + new.header }
        if added.count + removed.count > max(12, new.lines.count / 2) { return new.text }
        var out = [new.header, "Changes since last look:"]
        out += removed.prefix(60).map { "- " + $0 }
        out += added.prefix(120).map { "+ " + $0 }
        return out.joined(separator: "\n")
    }

    // MARK: - Tree walk

    private func walk(_ el: AXUIElement, depth: Int, clip: CGRect,
                      nodes: inout [String: UINode], lines: inout [String]) {
        guard depth < maxDepth, lines.count < maxNodes else { return }
        let v = fetch(el)
        let role = v.role ?? ""
        let frame = CGRect(origin: v.pos ?? .zero, size: v.size ?? .zero)

        // Skip things scrolled out of view.
        if frame.width > 0, frame.height > 0, !frame.intersects(clip) { return }

        var role2 = role
        if v.subrole == "AXSearchField" { role2 = "AXSearchField" }
        if v.subrole == "AXSwitch" { role2 = "AXSwitch" }
        let label = clean([v.title, v.desc, v.placeholder].compactMap { $0 }.first { !$0.isEmpty } ?? "")
        let value = clean(v.value ?? "")

        let include = (Self.interesting.contains(role) || role2 == "AXSwitch")
            && frame.width > 1 && frame.height > 1
            && !(role == "AXStaticText" && value.isEmpty && label.isEmpty)
            && !(role == "AXImage" && label.isEmpty)
            && !(role == "AXCell" && label.isEmpty && value.isEmpty)

        if include {
            let short = role2.replacingOccurrences(of: "AX", with: "").lowercased()
            let key = "\(short)|\(label)|\(Int(frame.midX / 6))|\(Int(frame.midY / 6))"
            let ref: String
            if let r = refByKey[key] { ref = r } else { ref = "e\(nextRef)"; nextRef += 1; refByKey[key] = ref }
            refHistory[ref] = (short, label)

            var line = "\(ref) \(short)"
            if !label.isEmpty { line += " \"\(label.prefix(80))\"" }
            if !value.isEmpty, value != label { line += " =\"\(value.prefix(80))\"" }
            line += " @\(Int(frame.midX)),\(Int(frame.midY))"
            var flags: [String] = []
            if v.focused == true { flags.append("focused") }
            if v.enabled == false { flags.append("disabled") }
            if v.selected == true { flags.append("selected") }
            if !flags.isEmpty { line += " [\(flags.joined(separator: ","))]" }
            lines.append(line)
            nodes[ref] = UINode(ref: ref, role: role2, label: label, value: value, frame: frame,
                                element: el, canPress: Self.pressable.contains(role))
        }

        // Do not descend into a leaf control's internals.
        if include && Self.pressable.contains(role) && role != "AXMenuItem" { return }
        for child in v.children { walk(child, depth: depth + 1, clip: clip, nodes: &nodes, lines: &lines) }
    }

    private struct Values {
        var role, subrole, title, desc, value, placeholder: String?
        var pos: CGPoint?; var size: CGSize?
        var children: [AXUIElement] = []
        var focused, enabled, selected: Bool?
    }

    private func fetch(_ el: AXUIElement) -> Values {
        var out = Values()
        var raw: CFArray?
        guard AXUIElementCopyMultipleAttributeValues(el, Self.attrs as CFArray, [], &raw) == .success,
              let arr = raw as? [AnyObject], arr.count == Self.attrs.count else { return out }
        func val(_ i: Int) -> AnyObject? {
            let o = arr[i]
            if CFGetTypeID(o) == AXValueGetTypeID(), AXValueGetType(o as! AXValue) == .axError { return nil }
            return o
        }
        out.role = val(0) as? String
        out.subrole = val(1) as? String
        out.title = val(2) as? String
        out.desc = val(3) as? String
        if let v = val(4) {
            if let s = v as? String { out.value = s }
            else if let n = v as? NSNumber { out.value = n.stringValue }
        }
        if let p = val(5), CFGetTypeID(p) == AXValueGetTypeID() {
            var pt = CGPoint.zero; AXValueGetValue(p as! AXValue, .cgPoint, &pt); out.pos = pt
        }
        if let s = val(6), CFGetTypeID(s) == AXValueGetTypeID() {
            var sz = CGSize.zero; AXValueGetValue(s as! AXValue, .cgSize, &sz); out.size = sz
        }
        out.children = (val(7) as? [AXUIElement]) ?? []
        out.focused = (val(8) as? NSNumber)?.boolValue
        out.enabled = (val(9) as? NSNumber)?.boolValue
        out.selected = (val(10) as? NSNumber)?.boolValue
        out.placeholder = val(11) as? String
        return out
    }

    private func clean(_ s: String) -> String {
        s.replacingOccurrences(of: "\n", with: " ").replacingOccurrences(of: "\"", with: "'")
            .trimmingCharacters(in: .whitespaces)
    }

    private func copy<T>(_ el: AXUIElement, _ attr: String) -> T? {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attr as CFString, &v) == .success else { return nil }
        return v as? T
    }

    private func point(_ el: AXUIElement) -> CGPoint? {
        guard let v: AXValue = copyAX(el, kAXPositionAttribute) else { return nil }
        var p = CGPoint.zero; AXValueGetValue(v, .cgPoint, &p); return p
    }

    private func size(_ el: AXUIElement) -> CGSize? {
        guard let v: AXValue = copyAX(el, kAXSizeAttribute) else { return nil }
        var s = CGSize.zero; AXValueGetValue(v, .cgSize, &s); return s
    }

    private func copyAX(_ el: AXUIElement, _ attr: String) -> AXValue? {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attr as CFString, &v) == .success, let v,
              CFGetTypeID(v) == AXValueGetTypeID() else { return nil }
        return (v as! AXValue)
    }
}
