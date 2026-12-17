import AppKit
import ApplicationServices

/// Direct Mac controls, so the model never has to guess keyboard shortcuts for them.
enum SystemControl {
    static let commands = ["volume_set", "volume_up", "volume_down", "mute", "unmute",
                           "play_pause", "next_track", "previous_track",
                           "brightness_up", "brightness_down", "show_desktop",
                           "next_desktop", "previous_desktop", "mission_control", "stop_scrolling"]

    /// Runs one command. `level` is 0–100 for volume_set; `steps` repeats up/down (default 2).
    static func run(_ command: String, level: Double?, steps: Int?) -> String {
        switch command {
        case "volume_set":
            guard let l = level else { return "error: volume_set needs level 0-100" }
            let v = Int(max(0, min(100, l)))
            osa("set volume output volume \(v)\nset volume without output muted")
            return "volume set to \(currentVolume().map { "\($0)%" } ?? "\(v)%")"
        case "volume_up", "volume_down":
            let now = currentVolume() ?? 50
            let delta = 6 * max(1, steps ?? 2) * (command == "volume_up" ? 1 : -1)
            let v = max(0, min(100, now + delta))
            osa("set volume output volume \(v)\nset volume without output muted")
            return "volume \(now)% -> \(currentVolume() ?? v)%"
        case "mute":
            osa("set volume with output muted"); return "muted"
        case "unmute":
            osa("set volume without output muted"); return "unmuted"
        case "play_pause":
            mediaKey(16); return "sent play/pause"
        case "next_track":
            mediaKey(17); return "sent next track"
        case "previous_track":
            mediaKey(18); return "sent previous track"
        case "brightness_up", "brightness_down":
            for _ in 0..<max(1, steps ?? 2) { mediaKey(command == "brightness_up" ? 2 : 3); usleep(40_000) }
            return command.replacingOccurrences(of: "_", with: " ")
        case "next_desktop", "previous_desktop":
            let n = max(1, steps ?? 1)
            for _ in 0..<n { controlArrow(command == "next_desktop" ? 124 : 123); usleep(350_000) }
            return "moved \(n) desktop(s) \(command == "next_desktop" ? "right" : "left")"
        case "mission_control":
            let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/open"); p.arguments = ["-a", "Mission Control"]
            try? p.run(); return "opened Mission Control"
        case "show_desktop":
            showDesktop(); return "showing desktop (all apps hidden)"
        default:
            return "error: unknown system command '\(command)'. Use one of: \(commands.joined(separator: ", "))"
        }
    }

    static func currentVolume() -> Int? {
        Int(osa("output volume of (get volume settings)").trimmingCharacters(in: .whitespacesAndNewlines))
    }

    @discardableResult
    private static func osa(_ script: String) -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        p.arguments = ["-e", script]
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return "" }
        p.waitUntilExit()
        return String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    }

    /// Hardware "media key" (NX_KEYTYPE_*): 16 play, 17 next, 18 previous, 2/3 brightness up/down.
    private static func mediaKey(_ key: Int) {
        for down in [true, false] {
            let flags = NSEvent.ModifierFlags(rawValue: down ? 0xA00 : 0xB00)
            let data1 = (key << 16) | ((down ? 0xA : 0xB) << 8)
            let e = NSEvent.otherEvent(with: .systemDefined, location: .zero, modifierFlags: flags,
                                       timestamp: 0, windowNumber: 0, context: nil,
                                       subtype: 8, data1: data1, data2: -1)
            e?.cgEvent?.post(tap: .cghidEventTap)
            usleep(20_000)
        }
    }

    /// ⌃← / ⌃→ (switch Spaces).
    private static func controlArrow(_ code: CGKeyCode) {
        let src = CGEventSource(stateID: .hidSystemState)
        for down in [true, false] {
            let e = CGEvent(keyboardEventSource: src, virtualKey: code, keyDown: down)
            e?.flags = [.maskControl, .maskSecondaryFn]
            e?.post(tap: .cghidEventTap)
            usleep(15_000)
        }
    }

    /// "Home screen": hide every app so the desktop shows. Clicking any app brings it back.
    private static func showDesktop() {
        let me = ProcessInfo.processInfo.processIdentifier
        let finder = NSWorkspace.shared.runningApplications.first { $0.bundleIdentifier == "com.apple.finder" }
        finder?.activate()
        usleep(80_000)
        for app in NSWorkspace.shared.runningApplications
        where app.activationPolicy == .regular && app.processIdentifier != me && app.bundleIdentifier != "com.apple.finder" {
            app.hide()
        }
        // Minimise open Finder windows too, so the desktop itself is visible.
        if let finder {
            let ax = AXUIElementCreateApplication(finder.processIdentifier)
            for w in WindowControl.windows(ax) {
                AXUIElementSetAttributeValue(w, kAXMinimizedAttribute as CFString, kCFBooleanTrue)
            }
        }
    }
}

/// Moves and resizes windows through the Accessibility API.
enum WindowControl {
    static let positions = ["left", "right", "top", "bottom", "top_left", "top_right",
                            "bottom_left", "bottom_right", "maximize", "center", "minimize", "close", "focus"]

    static func childrenOf(_ e: AXUIElement) -> [AXUIElement] {
        var v: CFTypeRef?
        AXUIElementCopyAttributeValue(e, kAXChildrenAttribute as CFString, &v)
        return (v as? [AXUIElement]) ?? []
    }

    static func windows(_ app: AXUIElement) -> [AXUIElement] {
        var v: CFTypeRef?
        AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &v)
        return (v as? [AXUIElement]) ?? []
    }

    static func focusedWindow(_ app: AXUIElement) -> AXUIElement? {
        var v: CFTypeRef?
        if AXUIElementCopyAttributeValue(app, kAXFocusedWindowAttribute as CFString, &v) == .success, let v {
            return (v as! AXUIElement)
        }
        return windows(app).first
    }

    /// Target rectangle in AX coordinates (origin top-left of the primary screen).
    static func rect(for position: String) -> CGRect? {
        guard let screen = NSScreen.main, let primary = NSScreen.screens.first else { return nil }
        let vf = screen.visibleFrame
        let top = primary.frame.maxY - vf.maxY
        let full = CGRect(x: vf.minX, y: top, width: vf.width, height: vf.height)
        let hw = full.width / 2, hh = full.height / 2
        switch position {
        case "left": return CGRect(x: full.minX, y: full.minY, width: hw, height: full.height)
        case "right": return CGRect(x: full.minX + hw, y: full.minY, width: hw, height: full.height)
        case "top": return CGRect(x: full.minX, y: full.minY, width: full.width, height: hh)
        case "bottom": return CGRect(x: full.minX, y: full.minY + hh, width: full.width, height: hh)
        case "top_left": return CGRect(x: full.minX, y: full.minY, width: hw, height: hh)
        case "top_right": return CGRect(x: full.minX + hw, y: full.minY, width: hw, height: hh)
        case "bottom_left": return CGRect(x: full.minX, y: full.minY + hh, width: hw, height: hh)
        case "bottom_right": return CGRect(x: full.minX + hw, y: full.minY + hh, width: hw, height: hh)
        case "maximize": return full
        case "center":
            let w = full.width * 0.6, h = full.height * 0.7
            return CGRect(x: full.midX - w / 2, y: full.minY + (full.height - h) / 2, width: w, height: h)
        default: return nil
        }
    }

    static func frame(_ w: AXUIElement) -> CGRect? {
        var p: CFTypeRef?, s: CFTypeRef?
        guard AXUIElementCopyAttributeValue(w, kAXPositionAttribute as CFString, &p) == .success,
              AXUIElementCopyAttributeValue(w, kAXSizeAttribute as CFString, &s) == .success else { return nil }
        var pt = CGPoint.zero, sz = CGSize.zero
        AXValueGetValue(p as! AXValue, .cgPoint, &pt)
        AXValueGetValue(s as! AXValue, .cgSize, &sz)
        return CGRect(origin: pt, size: sz)
    }

    /// The app's window whose centre is inside the screen region `position`, raised to the front.
    static func raiseWindow(of app: NSRunningApplication, at position: String) -> AXUIElement? {
        guard let region = rect(for: position) else { return nil }
        let ax = AXUIElementCreateApplication(app.processIdentifier)
        let hit = windows(ax).first { w in
            guard let f = frame(w) else { return false }
            return region.contains(CGPoint(x: f.midX, y: f.midY))
        }
        guard let hit else { return nil }
        app.activate()
        AXUIElementSetAttributeValue(hit, kAXMainAttribute as CFString, kCFBooleanTrue)
        AXUIElementPerformAction(hit, kAXRaiseAction as CFString)
        return hit
    }

    /// Places `window` at `position`. Leaves full screen first if needed.
    static func place(_ window: AXUIElement, at position: String) -> String {
        var fs: CFTypeRef?
        if AXUIElementCopyAttributeValue(window, "AXFullScreen" as CFString, &fs) == .success, (fs as? Bool) == true {
            AXUIElementSetAttributeValue(window, "AXFullScreen" as CFString, kCFBooleanFalse)
            usleep(800_000)   // the exit-full-screen animation
        }
        if position == "focus" {
            AXUIElementSetAttributeValue(window, kAXMainAttribute as CFString, kCFBooleanTrue)
            AXUIElementPerformAction(window, kAXRaiseAction as CFString)
            return "window brought to front"
        }
        if position == "close" {
            var btn: CFTypeRef?
            if AXUIElementCopyAttributeValue(window, kAXCloseButtonAttribute as CFString, &btn) == .success, let btn,
               AXUIElementPerformAction(btn as! AXUIElement, kAXPressAction as CFString) == .success {
                return "closed window"
            }
            return "error: this window has no close button"
        }
        if position == "minimize" {
            AXUIElementSetAttributeValue(window, kAXMinimizedAttribute as CFString, kCFBooleanTrue)
            return "minimized window"
        }
        guard let r = rect(for: position) else {
            return "error: unknown position '\(position)'. Use one of: \(positions.joined(separator: ", "))"
        }
        AXUIElementSetAttributeValue(window, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
        var origin = r.origin, size = r.size
        let pos = AXValueCreate(.cgPoint, &origin)!, sz = AXValueCreate(.cgSize, &size)!
        // size, position, size: some apps clamp size against the old position.
        AXUIElementSetAttributeValue(window, kAXSizeAttribute as CFString, sz)
        AXUIElementSetAttributeValue(window, kAXPositionAttribute as CFString, pos)
        let r2 = AXUIElementSetAttributeValue(window, kAXSizeAttribute as CFString, sz)
        // Confirm where it really ended up (some apps refuse sizes or snap back).
        usleep(80_000)
        if let f = frame(window) {
            let off = abs(f.minX - r.minX) + abs(f.minY - r.minY) + abs(f.width - r.width) + abs(f.height - r.height)
            if off < 40 { return "✓ window now fills \(position) (\(Int(f.minX)),\(Int(f.minY)) \(Int(f.width))x\(Int(f.height))) — done, don't repeat" }
            return "⚠︎ asked for \(position) but the window is at (\(Int(f.minX)),\(Int(f.minY)) \(Int(f.width))x\(Int(f.height))): the app limits its size"
        }
        return r2 == .success ? "window moved to \(position)" : "error: this window can't be resized"
    }
}
