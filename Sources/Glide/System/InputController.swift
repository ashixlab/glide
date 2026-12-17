import AppKit
import ApplicationServices

/// Posts synthetic mouse / keyboard events. Every event is tagged so the
/// user-override monitor can tell the agent's input apart from the human's.
final class InputController {
    static let agentTag: Int64 = 0x0F4E_EFA1
    private let source = CGEventSource(stateID: .combinedSessionState)
    var animateCursor = false
    /// Used by the override monitor in case the event tag is not preserved.
    private(set) var lastPostTime = Date.distantPast
    private(set) var lastPoint = CGPoint.zero

    // MARK: Mouse

    func move(to p: CGPoint) {
        if animateCursor, let from = CGEvent(source: nil)?.location {
            let steps = 14
            for i in 1...steps {
                let t = Double(i) / Double(steps)
                let e = t * t * (3 - 2 * t)
                post(mouse: .mouseMoved, at: CGPoint(x: from.x + (p.x - from.x) * e, y: from.y + (p.y - from.y) * e))
                usleep(9_000)
            }
        } else {
            post(mouse: .mouseMoved, at: p)
        }
    }

    func click(at p: CGPoint, button: CGMouseButton = .left, count: Int = 1) {
        move(to: p)
        let (down, up): (CGEventType, CGEventType) = {
            switch button {
            case .right: return (.rightMouseDown, .rightMouseUp)
            case .center: return (.otherMouseDown, .otherMouseUp)
            default: return (.leftMouseDown, .leftMouseUp)
            }
        }()
        for n in 1...max(1, count) {
            post(mouse: down, at: p, button: button, clickState: n)
            post(mouse: up, at: p, button: button, clickState: n)
        }
    }

    /// Press, move in small steps, release — with short holds, like a real hand. Web canvases (Excalidraw,
    /// Figma, Canva) ignore drags that start moving the instant the button goes down.
    func drag(from a: CGPoint, to b: CGPoint) {
        move(to: a)
        usleep(30_000)
        post(mouse: .leftMouseDown, at: a)
        usleep(60_000)
        let steps = 28
        for i in 1...steps {
            let t = Double(i) / Double(steps)
            post(mouse: .leftMouseDragged, at: CGPoint(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t))
            usleep(12_000)
        }
        usleep(50_000)
        post(mouse: .leftMouseUp, at: b)
        usleep(30_000)
    }

    /// Scrolls at `p` in several small wheel ticks (apps like Chrome react better to a stream than one big jump).
    /// Positive dy = scroll content down (natural "scroll down" request).
    func scroll(at p: CGPoint?, dx: Int32, dy: Int32) {
        let at = p ?? CGEvent(source: nil)?.location ?? .zero
        if p != nil { post(mouse: .mouseMoved, at: at); usleep(20_000) }
        let ticks = max(1, Int(max(abs(dx), abs(dy)) / 2))
        let sx = dx == 0 ? 0 : Int32(Double(dx) / Double(ticks)).nonZero(sign: dx)
        let sy = dy == 0 ? 0 : Int32(Double(dy) / Double(ticks)).nonZero(sign: dy)
        for _ in 0..<ticks {
            guard let e = CGEvent(scrollWheelEvent2Source: source, units: .line, wheelCount: 2,
                                  wheel1: -sy, wheel2: -sx, wheel3: 0) else { return }
            e.location = at
            tagAndPost(e)
            usleep(16_000)
        }
    }

    private func post(mouse type: CGEventType, at p: CGPoint, button: CGMouseButton = .left, clickState: Int = 1) {
        guard let e = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: p, mouseButton: button) else { return }
        e.setIntegerValueField(.mouseEventClickState, value: Int64(clickState))
        lastPoint = p
        tagAndPost(e)
    }

    // MARK: Keyboard

    /// Types arbitrary unicode text quickly (chunks of 16 UTF-16 units per event).
    func type(_ text: String) {
        var buffer: [UniChar] = []
        func flush() {
            guard !buffer.isEmpty else { return }
            for chunk in stride(from: 0, to: buffer.count, by: 16) {
                var slice = Array(buffer[chunk..<min(chunk + 16, buffer.count)])
                for down in [true, false] {
                    guard let e = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: down) else { continue }
                    e.keyboardSetUnicodeString(stringLength: slice.count, unicodeString: &slice)
                    tagAndPost(e)
                }
                usleep(2_000)
            }
            buffer.removeAll()
        }
        for ch in text {
            if ch == "\n" { flush(); press(keyCode: 36) }
            else if ch == "\t" { flush(); press(keyCode: 48) }
            else { buffer.append(contentsOf: Array(String(ch).utf16)) }
        }
        flush()
    }

    /// e.g. "cmd+shift+t", "enter", "escape", "cmd+space", "down".
    @discardableResult
    func keyCombo(_ combo: String) -> Bool {
        let parts = combo.lowercased().split(separator: "+").map { $0.trimmingCharacters(in: .whitespaces) }
        guard let keyName = parts.last, let code = Self.keyCodes[keyName] else { return false }
        var flags: CGEventFlags = []
        for m in parts.dropLast() {
            switch m {
            case "cmd", "command", "meta", "super": flags.insert(.maskCommand)
            case "shift": flags.insert(.maskShift)
            case "alt", "option", "opt": flags.insert(.maskAlternate)
            case "ctrl", "control": flags.insert(.maskControl)
            case "fn": flags.insert(.maskSecondaryFn)
            default: return false
            }
        }
        press(keyCode: code, flags: flags)
        return true
    }

    func press(keyCode: CGKeyCode, flags: CGEventFlags = []) {
        for down in [true, false] {
            guard let e = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: down) else { continue }
            e.flags = flags
            tagAndPost(e)
        }
    }

    private func tagAndPost(_ e: CGEvent) {
        e.setIntegerValueField(.eventSourceUserData, value: Self.agentTag)
        lastPostTime = Date()
        e.post(tap: .cghidEventTap)
    }

    static let keyCodes: [String: CGKeyCode] = {
        var m: [String: CGKeyCode] = [
            "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9, "b": 11,
            "q": 12, "w": 13, "e": 14, "r": 15, "y": 16, "t": 17, "1": 18, "2": 19, "3": 20, "4": 21,
            "6": 22, "5": 23, "=": 24, "9": 25, "7": 26, "-": 27, "8": 28, "0": 29, "]": 30, "o": 31,
            "u": 32, "[": 33, "i": 34, "p": 35, "l": 37, "j": 38, "'": 39, "k": 40, ";": 41, "\\": 42,
            ",": 43, "/": 44, "n": 45, "m": 46, ".": 47, "`": 50,
            "return": 36, "enter": 36, "tab": 48, "space": 49, "delete": 51, "backspace": 51,
            "escape": 53, "esc": 53, "forwarddelete": 117, "home": 115, "end": 119,
            "pageup": 116, "pagedown": 121, "left": 123, "right": 124, "down": 125, "up": 126,
            "f1": 122, "f2": 120, "f3": 99, "f4": 118, "f5": 96, "f6": 97, "f7": 98, "f8": 100,
            "f9": 101, "f10": 109, "f11": 103, "f12": 111,
        ]
        m["plus"] = 24; m["minus"] = 27; m["comma"] = 43; m["period"] = 47; m["slash"] = 44
        return m
    }()
}

private extension Int32 {
    /// Keeps a per-tick scroll step at least 1 in the right direction.
    func nonZero(sign: Int32) -> Int32 { self == 0 ? (sign > 0 ? 1 : -1) : self }
}
