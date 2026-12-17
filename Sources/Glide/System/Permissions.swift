import AppKit
import ApplicationServices
import AVFoundation
import ScreenCaptureKit

/// The three macOS permissions the agent needs.
enum Permissions {
    static var accessibility: Bool { AXIsProcessTrusted() }
    /// macOS can report Screen Recording as granted while ScreenCaptureKit sees no displays (e.g. after the app was
    /// renamed or moved). We check the real thing in the background and treat "no displays" as not granted.
    static var screenRecording: Bool { CGPreflightScreenCaptureAccess() && captureWorks }
    private(set) static var captureWorks = true

    /// Re-checks that screen capture really works (call periodically while it's missing).
    /// Never asks ScreenCaptureKit unless macOS already says access is granted: for an app without
    /// access, every ScreenCaptureKit query makes macOS show its "would like to record" prompt again.
    static func refreshCapture(_ done: (() -> Void)? = nil) {
        guard CGPreflightScreenCaptureAccess() else { DispatchQueue.main.async { done?() }; return }
        Task.detached {
            let ok = ((try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true))?.displays.count ?? 0) > 0
            await MainActor.run { captureWorks = ok; done?() }
        }
    }
    static var microphone: Bool { AVCaptureDevice.authorizationStatus(for: .audio) == .authorized }

    static func requestAccessibility() {
        let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(opts)
    }

    static func requestScreenRecording() {
        if !CGPreflightScreenCaptureAccess() { _ = CGRequestScreenCaptureAccess() }
    }

    static func requestMicrophone(_ done: @escaping (Bool) -> Void) {
        AVCaptureDevice.requestAccess(for: .audio) { ok in DispatchQueue.main.async { done(ok) } }
    }

    /// Screen Recording (and sometimes Accessibility) only take effect in a fresh process.
    static func relaunch() {
        let path = Bundle.main.bundlePath
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/sh")
        task.arguments = ["-c", "sleep 0.5; /usr/bin/open \"$0\"", path]
        try? task.run()
        NSApp.terminate(nil)
    }

    static func openSettings(_ pane: String) {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)") {
            NSWorkspace.shared.open(url)
        }
    }
}

import ScreenCaptureKit
import Security

/// Writes what this process actually sees to ~/Library/Logs/Glide/permissions.log.
enum PermissionDiagnostics {
    static let logURL: URL = {
        let dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/Glide")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("permissions.log")
    }()

    static func run() {
        Task.detached {
            var lines = ["== \(Date()) pid \(ProcessInfo.processInfo.processIdentifier)",
                         "bundle: \(Bundle.main.bundlePath)",
                         "AXIsProcessTrusted: \(AXIsProcessTrusted())",
                         "CGPreflightScreenCaptureAccess: \(CGPreflightScreenCaptureAccess())",
                         "microphone: \(AVCaptureDevice.authorizationStatus(for: .audio).rawValue)"]
            if !CGPreflightScreenCaptureAccess() {
                lines.append("SCShareableContent: not checked (no Screen Recording access; checking would re-prompt)")
            } else {
                do {
                    let c = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
                    lines.append("SCShareableContent: ok, \(c.displays.count) displays, \(c.windows.count) windows")
                    if c.displays.isEmpty { Permissions.refreshCapture() }
                } catch {
                    lines.append("SCShareableContent: error \(error)")
                }
            }
            var code: SecCode?
            if SecCodeCopySelf([], &code) == errSecSuccess, let code {
                var req: SecRequirement?
                var staticCode: SecStaticCode?
                SecCodeCopyStaticCode(code, [], &staticCode)
                if let staticCode, SecCodeCopyDesignatedRequirement(staticCode, [], &req) == errSecSuccess, let req {
                    var text: CFString?
                    SecRequirementCopyString(req, [], &text)
                    lines.append("designated requirement: \(text as String? ?? "?")")
                }
            }
            let out = lines.joined(separator: "\n") + "\n"
            if let h = try? FileHandle(forWritingTo: logURL) { h.seekToEndOfFile(); h.write(out.data(using: .utf8)!); try? h.close() }
            else { try? out.write(to: logURL, atomically: true, encoding: .utf8) }
        }
    }
}
