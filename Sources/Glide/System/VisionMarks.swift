import AppKit
import CoreText
import Vision

/// A screenshot prepared for the model: every piece of readable text gets a numbered box ("m12"),
/// and canvas-like areas get a labelled grid ("C4"), so the model points at things instead of guessing pixels.
struct MarkedShot {
    let jpeg: Data
    let note: String
    let marks: [String: CGPoint]      // mark id -> screen point (centre)
    let region: CGRect                // screen points covered by the image
    let cols: Int, rows: Int          // grid (0 when none)

    /// Centre of grid cell like "C4" (column letter left→right, row number top→bottom), in screen points.
    func cell(_ name: String) -> CGPoint? {
        guard cols > 0, rows > 0, let letter = name.uppercased().first, let col = letter.asciiValue.map({ Int($0) - 65 }),
              let row = Int(name.dropFirst()), col >= 0, col < cols, row >= 1, row <= rows else { return nil }
        let cw = region.width / CGFloat(cols), ch = region.height / CGFloat(rows)
        return CGPoint(x: region.minX + (CGFloat(col) + 0.5) * cw, y: region.minY + (CGFloat(row) - 0.5) * ch)
    }
}

enum VisionMarks {
    /// Loads the text-recognition model in the background (the first run costs seconds; later runs ~0.2–0.5 s).
    static func warmUp() {
        DispatchQueue.global(qos: .utility).async {
            let ctx = CGContext(data: nil, width: 200, height: 60, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            ctx.setFillColor(.white); ctx.fill(CGRect(x: 0, y: 0, width: 200, height: 60))
            if let img = ctx.makeImage() { _ = make(img, region: CGRect(x: 0, y: 0, width: 200, height: 60), grid: false) }
        }
    }

    /// Runs text recognition on `image` (which shows `region` of the screen) and draws marks (+ optional grid).
    static func make(_ image: CGImage, region: CGRect, grid: Bool, maxMarks: Int = 70) -> MarkedShot {
        let W = CGFloat(image.width), H = CGFloat(image.height)
        let sx = region.width / W, sy = region.height / H

        // 1) Text recognition (on-device, ~100–300 ms).
        var found: [(text: String, px: CGRect)] = []
        let req = VNRecognizeTextRequest()
        req.recognitionLevel = .accurate
        req.usesLanguageCorrection = false
        req.minimumTextHeight = 0.008
        try? VNImageRequestHandler(cgImage: image).perform([req])
        for o in req.results ?? [] {
            guard let c = o.topCandidates(1).first, c.confidence > 0.3 else { continue }
            let t = c.string.trimmingCharacters(in: .whitespaces)
            guard !t.isEmpty else { continue }
            let b = o.boundingBox
            found.append((t, CGRect(x: b.minX * W, y: (1 - b.maxY) * H, width: b.width * W, height: b.height * H)))
        }
        found.sort { ($0.px.minY, $0.px.minX) < ($1.px.minY, $1.px.minX) }
        if found.count > maxMarks { found = Array(found.prefix(maxMarks)) }

        // 2) Draw.
        let ctx = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: W, height: H))
        let flip = { (r: CGRect) in CGRect(x: r.minX, y: H - r.maxY, width: r.width, height: r.height) }
        let fontSize = max(10, min(16, W / 95))

        var cols = 0, rows = 0
        if grid {
            cols = max(4, min(16, Int(W / 90))); rows = max(3, min(16, Int(H / 90)))
            ctx.setStrokeColor(CGColor(red: 0, green: 0.6, blue: 1, alpha: 0.55)); ctx.setLineWidth(1)
            for c in 1..<cols { let x = W * CGFloat(c) / CGFloat(cols); ctx.move(to: CGPoint(x: x, y: 0)); ctx.addLine(to: CGPoint(x: x, y: H)) }
            for r in 1..<rows { let y = H * CGFloat(r) / CGFloat(rows); ctx.move(to: CGPoint(x: 0, y: y)); ctx.addLine(to: CGPoint(x: W, y: y)) }
            ctx.strokePath()
            for c in 0..<cols {
                for r in 0..<rows where c == 0 || r == 0 || (c + r) % 3 == 0 {
                    let label = "\(Character(UnicodeScalar(65 + c)!))\(r + 1)"
                    let x = W * CGFloat(c) / CGFloat(cols) + 2, yTop = H * CGFloat(r) / CGFloat(rows) + 2
                    tag(ctx, label, at: CGPoint(x: x, y: H - yTop - fontSize - 2), size: fontSize * 0.85,
                        bg: CGColor(red: 0, green: 0.45, blue: 0.9, alpha: 0.75))
                }
            }
        }
        var marks: [String: CGPoint] = [:]
        var lines: [String] = []
        for (i, f) in found.enumerated() {
            let id = "m\(i + 1)"
            ctx.setStrokeColor(CGColor(red: 1, green: 0.1, blue: 0.3, alpha: 0.9)); ctx.setLineWidth(1.5)
            ctx.stroke(flip(f.px.insetBy(dx: -2, dy: -2)))
            tag(ctx, "\(i + 1)", at: CGPoint(x: f.px.minX - 2, y: H - f.px.minY + 1), size: fontSize * 0.8,
                bg: CGColor(red: 1, green: 0.1, blue: 0.3, alpha: 0.9))
            let screen = CGPoint(x: region.minX + f.px.midX * sx, y: region.minY + f.px.midY * sy)
            marks[id] = screen
            lines.append("\(id) \"\(f.text.prefix(40))\" @\(Int(screen.x)),\(Int(screen.y))")
        }
        let out = ctx.makeImage() ?? image
        let jpeg = ScreenCapture.jpeg(out, quality: 0.6) ?? Data()
        var note = "[Screenshot of (\(Int(region.minX)),\(Int(region.minY)) \(Int(region.width))x\(Int(region.height))) with numbered marks on text."
        note += " Click a mark with mark:\"m7\"."
        if grid { note += " Grid: columns A–\(Character(UnicodeScalar(64 + cols)!)) left→right, rows 1–\(rows) top→bottom; click a cell centre with cell:\"C4\" (use zoom for finer cells)." }
        note += "]"
        if !lines.isEmpty { note += "\nMarks: " + lines.joined(separator: "; ") }
        return MarkedShot(jpeg: jpeg, note: note, marks: marks, region: region, cols: cols, rows: rows)
    }

    private static func tag(_ ctx: CGContext, _ s: String, at p: CGPoint, size: CGFloat, bg: CGColor) {
        let font = CTFontCreateWithName("Helvetica-Bold" as CFString, size, nil)
        let attr = NSAttributedString(string: s, attributes: [.font: font, .foregroundColor: NSColor.white])
        let line = CTLineCreateWithAttributedString(attr)
        let w = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
        ctx.setFillColor(bg)
        ctx.fill(CGRect(x: p.x, y: p.y - 2, width: w + 4, height: size + 3))
        ctx.textPosition = CGPoint(x: p.x + 2, y: p.y + 1)
        CTLineDraw(line, ctx)
    }
}
