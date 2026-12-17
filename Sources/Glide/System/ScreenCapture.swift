import AppKit
import ScreenCaptureKit
import ImageIO
import UniformTypeIdentifiers

/// A JPEG of the main display plus the mapping from image pixels to screen points.
struct ScreenFrame {
    let jpeg: Data
    let pixelSize: CGSize
    let displayPoints: CGRect
    let fingerprint: [UInt8]

    /// Convert a coordinate in image pixels to global screen points.
    func toScreen(_ p: CGPoint) -> CGPoint {
        CGPoint(x: displayPoints.minX + p.x * displayPoints.width / pixelSize.width,
                y: displayPoints.minY + p.y * displayPoints.height / pixelSize.height)
    }
}

/// Grabs single frames with ScreenCaptureKit (excluding our own windows).
final class ScreenCapture {
    var maxWidth: CGFloat = 1280
    var jpegQuality: CGFloat = 0.55
    private var cachedContent: SCShareableContent?
    private var cachedAt = Date.distantPast

    /// The screen list, cached for 5 s. Refuses without Screen Recording access: asking ScreenCaptureKit
    /// anyway makes macOS show its permission prompt again, which would happen every second during a session.
    private func shareableContent() async throws -> SCShareableContent {
        guard CGPreflightScreenCaptureAccess() else {
            throw NSError(domain: "capture", code: 5, userInfo: [NSLocalizedDescriptionKey: "Screen Recording is not allowed"])
        }
        if let c = cachedContent, Date().timeIntervalSince(cachedAt) < 5 { return c }
        let c = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        cachedContent = c
        cachedAt = Date()
        return c
    }

    func capture() async throws -> ScreenFrame {
        let content = try await shareableContent()
        let mainID = CGMainDisplayID()
        guard let display = content.displays.first(where: { $0.displayID == mainID }) ?? content.displays.first else {
            throw NSError(domain: "capture", code: 2, userInfo: [NSLocalizedDescriptionKey: "No display"])
        }
        let me = content.applications.filter { $0.processID == ProcessInfo.processInfo.processIdentifier }
        let filter = SCContentFilter(display: display, excludingApplications: me, exceptingWindows: [])

        let pts = CGDisplayBounds(display.displayID)
        let scale = min(1, maxWidth / pts.width)
        let config = SCStreamConfiguration()
        config.width = Int(pts.width * scale)
        config.height = Int(pts.height * scale)
        config.showsCursor = true
        config.capturesAudio = false

        let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
        guard let jpeg = Self.jpeg(image, quality: jpegQuality) else {
            throw NSError(domain: "capture", code: 3, userInfo: [NSLocalizedDescriptionKey: "JPEG encode failed"])
        }
        return ScreenFrame(jpeg: jpeg, pixelSize: CGSize(width: image.width, height: image.height),
                           displayPoints: pts, fingerprint: Self.fingerprint(image))
    }

    /// Captures `region` (screen points) as a CGImage up to `maxWidth` px wide. Small regions come out
    /// magnified (up to the display's native resolution), which is what zooming is for.
    func captureRegion(_ region: CGRect, maxWidth: CGFloat = 1280, includeSelf: Bool = false) async throws -> CGImage {
        let content = try await shareableContent()
        let mainID = CGMainDisplayID()
        guard let display = content.displays.first(where: { $0.displayID == mainID }) ?? content.displays.first else {
            throw NSError(domain: "capture", code: 2)
        }
        let me = includeSelf ? [] : content.applications.filter { $0.processID == ProcessInfo.processInfo.processIdentifier }
        let filter = SCContentFilter(display: display, excludingApplications: me, exceptingWindows: [])
        let bounds = CGDisplayBounds(display.displayID)
        let r = region.intersection(bounds).offsetBy(dx: -bounds.minX, dy: -bounds.minY)
        guard r.width > 4, r.height > 4 else { throw NSError(domain: "capture", code: 4) }
        let mode = CGDisplayCopyDisplayMode(display.displayID)
        let native = mode.map { CGFloat($0.pixelWidth) / max(1, CGFloat($0.width)) } ?? 2   // 2 on Retina
        let outW = min(maxWidth, r.width * max(1, native) * 1.0)
        let config = SCStreamConfiguration()
        config.sourceRect = r
        config.width = Int(outW)
        config.height = Int(outW * r.height / r.width)
        config.showsCursor = false
        config.capturesAudio = false
        return try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
    }

    static func jpeg(_ img: CGImage, quality: CGFloat) -> Data? {
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, img, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        return CGImageDestinationFinalize(dest) ? data as Data : nil
    }

    /// 32x20 grayscale thumbnail used to skip sending frames that did not change.
    static func fingerprint(_ img: CGImage) -> [UInt8] {
        let w = 32, h = 20
        var px = [UInt8](repeating: 0, count: w * h)
        guard let ctx = CGContext(data: &px, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                                  space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return px }
        ctx.interpolationQuality = .low
        ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
        return px
    }

    /// Finer thumbnail for checking one window: thin strokes (a drawn circle, one line of terminal output) survive at this size.
    static func detailPrint(_ img: CGImage) -> [UInt8] {
        let w = 160, h = 100
        var px = [UInt8](repeating: 0, count: w * h)
        guard let ctx = CGContext(data: &px, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                                  space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return px }
        ctx.interpolationQuality = .medium
        ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
        return px
    }

    /// True when enough of the detail thumbnail changed (ignores a blinking caret: needs several cells).
    static func detailChanged(_ a: [UInt8], _ b: [UInt8]) -> Bool {
        guard a.count == b.count else { return true }
        var diff = 0
        for i in 0..<a.count where abs(Int(a[i]) - Int(b[i])) > 6 { diff += 1 }
        return diff >= 6
    }

    static func changed(_ a: [UInt8]?, _ b: [UInt8], threshold: Int = 6) -> Bool {
        guard let a, a.count == b.count else { return true }
        var diff = 0
        for i in 0..<a.count where abs(Int(a[i]) - Int(b[i])) > 10 { diff += 1 }
        return diff > threshold
    }
}
