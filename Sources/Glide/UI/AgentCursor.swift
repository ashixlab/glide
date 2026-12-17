import SwiftUI

/// Glide's agent "cursor" is not a pointer: a small glowing orb that travels on a curved path with
/// a comet tail, lands on its target, ripples when it clicks, and carries a label saying what it is doing.
final class AgentCursorModel: ObservableObject {
    enum Kind { case move, click, drag, scroll, type, key }

    @Published var visible = false
    @Published var from: CGPoint = .zero
    @Published var to: CGPoint = .zero
    @Published var moveStart = Date.distantPast
    @Published var moveDuration: Double = 0.3
    @Published var label = ""
    @Published var kind: Kind = .move
    @Published var clickAt = Date.distantPast
    @Published var dragPath: [CGPoint] = []
    var hideWork: DispatchWorkItem?

    func progress(at t: Date) -> Double {
        moveDuration <= 0 ? 1 : min(1, max(0, t.timeIntervalSince(moveStart) / moveDuration))
    }

    /// Where the orb is at time `t`: eased travel along a gentle arc.
    func position(at t: Date) -> CGPoint {
        let raw = progress(at: t)
        let e = raw < 0.5 ? 4 * raw * raw * raw : 1 - pow(-2 * raw + 2, 3) / 2
        let dx = to.x - from.x, dy = to.y - from.y
        let dist = hypot(dx, dy)
        let bend = min(60, dist * 0.14) * sin(.pi * e)
        let nx = dist > 0 ? -dy / dist : 0, ny = dist > 0 ? dx / dist : 0
        return CGPoint(x: from.x + dx * e + nx * bend, y: from.y + dy * e + ny * bend)
    }

    func moving(at t: Date) -> Bool { t.timeIntervalSince(moveStart) < moveDuration }
}

struct AgentCursorView: View {
    @ObservedObject var model: AgentCursorModel

    var body: some View {
        TimelineView(.animation) { ctx in
            let now = ctx.date
            let p = model.position(at: now)
            ZStack(alignment: .topLeading) {
                if model.visible {
                    if model.kind == .drag, model.dragPath.count > 1 { dragPath }
                    if model.moving(at: now) { tail(now: now) }
                    clickRipple(now: now)
                    orb(at: p, now: now)
                    if !model.label.isEmpty { chip.position(x: p.x + 24 + tabWidth / 2, y: p.y + 26) }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .allowsHitTesting(false)
    }

    // MARK: orb

    private func orb(at p: CGPoint, now: Date) -> some View {
        let beat = (sin(now.timeIntervalSinceReferenceDate * 3.2) + 1) / 2
        let pressed = now.timeIntervalSince(model.clickAt) < 0.14
        return ZStack {
            Circle()
                .fill(RadialGradient(colors: [Brand.accent.opacity(0.55), Brand.accent.opacity(0)],
                                     center: .center, startRadius: 2, endRadius: 30))
                .frame(width: 60 + 8 * beat, height: 60 + 8 * beat)
            Circle()
                .fill(.white)
                .frame(width: 13, height: 13)
                .overlay(Circle().stroke(Brand.accent, lineWidth: 3.5))
                .shadow(color: Brand.accent.opacity(0.9), radius: 6)
                .shadow(color: .black.opacity(0.25), radius: 2, y: 1)
        }
        .scaleEffect(pressed ? 0.72 : 1)
        .position(p)
    }

    /// A tapered comet tail from the orb's recent path: one smooth filled shape, fading toward the end.
    private func tail(now: Date) -> some View {
        let n = 16
        let pts = (0...n).map { model.position(at: now.addingTimeInterval(-Double($0) * 0.016)) }
        let head = pts[0], end = pts[n]
        // The gradient runs from the head to the tail end, measured in this view's own size.
        return GeometryReader { g in
            let w = max(1, g.size.width), h = max(1, g.size.height)
            CometShape(points: pts, headWidth: 11)
                .fill(LinearGradient(colors: [Brand.accent.opacity(0.8), Brand.accent.opacity(0)],
                                     startPoint: UnitPoint(x: head.x / w, y: head.y / h),
                                     endPoint: UnitPoint(x: end.x / w, y: end.y / h)))
        }
    }

    private func clickRipple(now: Date) -> some View {
        let since = now.timeIntervalSince(model.clickAt)
        let k = min(1, max(0, since / 0.5))
        return Circle()
            .stroke(Brand.accent, lineWidth: 2.5 * (1 - k) + 0.5)
            .frame(width: 16 + 56 * k, height: 16 + 56 * k)
            .opacity(since < 0.5 ? 1 - k : 0)
            .position(model.to)
    }

    private var dragPath: some View {
        let a = model.dragPath[0], b = model.dragPath[model.dragPath.count - 1]
        return ZStack {
            Path { path in path.move(to: a); for q in model.dragPath.dropFirst() { path.addLine(to: q) } }
                .stroke(Brand.accent.opacity(0.8), style: StrokeStyle(lineWidth: 2.5, lineCap: .round, dash: [1, 7]))
            Circle().stroke(Brand.accent, lineWidth: 2).frame(width: 12, height: 12).position(a)
            Circle().fill(Brand.accent.opacity(0.25)).frame(width: 22, height: 22).position(b)
        }
    }

    // MARK: label

    private var tabWidth: CGFloat { CGFloat(model.label.count) * 7.0 + 36 }

    private var chip: some View {
        HStack(spacing: 5) {
            Image(systemName: icon).font(.system(size: 10, weight: .bold))
            Text(model.label).font(.system(size: 12, weight: .semibold)).lineLimit(1)
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 9).padding(.vertical, 5)
        .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Brand.accent))
        .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).stroke(.white.opacity(0.25), lineWidth: 0.5))
        .shadow(color: .black.opacity(0.25), radius: 5, y: 2)
        .fixedSize()
    }

    private var icon: String {
        switch model.kind {
        case .move: return "arrow.up.right"
        case .click: return "hand.tap"
        case .drag: return "hand.draw"
        case .scroll: return "arrow.up.and.down"
        case .type: return "character.cursor.ibeam"
        case .key: return "command"
        }
    }
}

/// A tapered ribbon through `points` (head first), wide at the head and pointed at the end.
struct CometShape: Shape {
    let points: [CGPoint]
    let headWidth: CGFloat
    func path(in _: CGRect) -> Path {
        var p = Path()
        guard points.count > 2 else { return p }
        let n = points.count - 1
        var left: [CGPoint] = [], right: [CGPoint] = []
        for i in 0...n {
            let a = points[max(0, i - 1)], b = points[min(n, i + 1)]
            let dx = b.x - a.x, dy = b.y - a.y
            let len = max(0.001, hypot(dx, dy))
            let w = headWidth / 2 * (1 - CGFloat(i) / CGFloat(n))
            left.append(CGPoint(x: points[i].x - dy / len * w, y: points[i].y + dx / len * w))
            right.append(CGPoint(x: points[i].x + dy / len * w, y: points[i].y - dx / len * w))
        }
        p.move(to: left[0])
        for q in left.dropFirst() { p.addLine(to: q) }
        for q in right.reversed() { p.addLine(to: q) }
        p.closeSubpath()
        return p
    }
}

/// The Glide mark: the orb with its comet tail. Used in the panel and settings.
struct GlideMark: View {
    let size: CGFloat
    var body: some View {
        ZStack {
            Capsule()
                .fill(LinearGradient(colors: [Brand.accent.opacity(0), Brand.accent.opacity(0.7)], startPoint: .leading, endPoint: .trailing))
                .frame(width: size * 0.75, height: size * 0.26)
                .rotationEffect(.degrees(-35))
                .offset(x: -size * 0.16, y: size * 0.12)
            Circle().fill(.white).frame(width: size * 0.42, height: size * 0.42)
                .overlay(Circle().stroke(Brand.accent, lineWidth: max(1.5, size * 0.11)))
                .shadow(color: Brand.accent.opacity(0.8), radius: size * 0.15)
                .offset(x: size * 0.14, y: -size * 0.12)
        }
        .frame(width: size, height: size)
    }
}
