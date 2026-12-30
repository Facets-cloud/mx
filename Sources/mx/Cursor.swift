// The background-mode cursor: a pointer where mx acts in the target window, with a bubble
// naming mx and the step. Pointer path and bubble shape are from Kibo UI's cursor component
// (MIT, see THIRD_PARTY_NOTICES). Indicator decides when it shows and at what depth.
// Main thread only. Nothing waits for it: a glide runs while the step does.
import AppKit
import QuartzCore

/// The user's Reduce Motion setting. MX_FORCE_REDUCE_MOTION=1 turns it on for the self-test.
private var reduceMotion: Bool {
    NSWorkspace.shared.accessibilityDisplayShouldReduceMotion || ProcessInfo.processInfo.environment["MX_FORCE_REDUCE_MOTION"] == "1"
}

final class Cursor {
    enum Look {
        case acting, asking, stopped
        var color: CGColor {
            switch self {
            case .acting: return accent.cgColor
            case .asking: return CGColor(srgbRed: 0xa3 / 255, green: 0x4a / 255, blue: 0, alpha: 1)
            case .stopped: return CGColor(srgbRed: 0xbf / 255, green: 0x2f / 255, blue: 0x28 / 255, alpha: 1)
            }
        }
        var name: String { self == .acting ? "mx" : self == .asking ? "mx needs a yes" : "mx stopped" }
    }

    /// The bubble: the look's name and, under it, the step. A nil bubble leaves the pointer alone.
    struct Bubble: Equatable { var look = Look.acting; var step: String? }

    private(set) var window: NSWindow?
    private(set) var point: CGPoint?  // the pointer's tip, Cocoa global coordinates
    var bubble: Bubble?
    private var home: (id: CGWindowID, frame: CGRect)?  // the target window when last placed
    private var drawn: Bubble??  // what the layers show now; nil before the first drawing
    private var bounds = CGRect.zero  // the window's area relative to the tip
    private var glideEnd = 0.0
    private var plain = false  // no bubble: the pill has a toast or Done to say
    private let root = CALayer()  // its origin is the tip
    private weak var rippling: CALayer?
    private let edge = CAShapeLayer(), fill = CAShapeLayer(), box = CAShapeLayer()
    private let name = CATextLayer(), step = CATextLayer()
    private let font = NSFont.systemFont(ofSize: 12)
    private let line: CGFloat = 16

    /// What the bubble says while it is on screen ("mx · Click “Save”"), for the self-test.
    var shownText: String? {
        guard window?.isVisible == true, case let b?? = drawn else { return nil }
        return [b.look.name, b.step].compactMap { $0 }.joined(separator: " · ")
    }

    func reset() { window?.orderOut(nil); point = nil; bubble = nil; home = nil }

    /// Moves with the target window. In a new target it starts at the center, unless it is in there already.
    func follow(_ id: CGWindowID, _ f: CGRect) {
        if let p = point, let h = home, h.id == id {
            point = CGPoint(x: p.x + f.minX - h.frame.minX, y: p.y + f.maxY - h.frame.maxY)
        } else if point.map({ !f.contains($0) }) ?? true {
            point = CGPoint(x: f.midX.rounded(), y: f.midY.rounded())
        }
        home = (id, f)
    }

    /// Sends the pointer to `p`: a quarter second glide when it is on screen, else at once.
    /// `click` plays the ripple on arrival.
    func go(to p: CGPoint, click: Bool) {
        let p = CGPoint(x: p.x.rounded(), y: p.y.rounded())
        rippling?.removeFromSuperlayer()  // the last click's ripple stays behind, not carried along
        if let from = point, from != p, window?.isVisible == true, !reduceMotion {
            glideEnd = now() + 0.25
            point = p
            draw()
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.25
                ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.3, 0, 0.2, 1)
                window?.animator().setFrame(bounds.offsetBy(dx: p.x, dy: p.y), display: false)
            }
        }
        point = p
        if click { DispatchQueue.main.asyncAfter(deadline: .now() + max(0, glideEnd - now())) { if self.point == p { self.ripple() } } }
    }

    /// Draws the pointer at its point, with the bubble unless `plain`, just above window `base`.
    func show(above base: CGWindowID, reorder: Bool, plain: Bool) {
        guard let p = point else { return }
        self.plain = plain
        draw()
        guard let w = window else { return }
        let f = bounds.offsetBy(dx: p.x, dy: p.y)
        if w.frame != f, now() >= glideEnd { w.setFrame(f, display: false) }
        if reorder || !w.isVisible { w.order(.above, relativeTo: Int(base)) }
    }

    /// Lays the bubble out beside the tip: below right, moved left at the screen's right edge
    /// and above the pointer at its bottom. The window keeps the tip where it is on screen.
    private func draw() {
        let w = window ?? make()
        guard let p = point else { return }
        let b = plain ? nil : bubble
        let screen = (NSScreen.screens.first { $0.frame.contains(p) } ?? NSScreen.main ?? NSScreen.screens[0])
        func width(_ s: String) -> CGFloat { ceil((s as NSString).size(withAttributes: [.font: font]).width) + 1 }
        var r = CGRect.zero
        if let b {
            let text = min(max(width(b.look.name), b.step.map(width) ?? 0), 240 - 22)
            r = CGRect(x: 16, y: 0, width: text + 22, height: line * (b.step == nil ? 1 : 2) + 9)
            r.origin.x = min(16, screen.visibleFrame.maxX - 8 - r.width - p.x)
            r.origin.y = p.y - 18 - r.height < screen.visibleFrame.minY ? 4 : -18 - r.height
        }
        // Room for the ripple at its widest, and for the pointer's shadow.
        let area = CGRect(x: -26, y: -26, width: 52, height: 52).union(r)
        guard drawn != .some(b) || area != bounds else { return }
        CATransaction.begin(); CATransaction.setDisableActions(true)
        let color = (b?.look ?? .acting).color
        fill.fillColor = color
        box.isHidden = b == nil
        box.fillColor = color
        box.path = Cursor.bubblePath(r, pointed: b?.step != nil)
        name.string = b?.look.name
        name.opacity = b?.step == nil ? 1 : 0.88
        name.frame = CGRect(x: r.minX + 10, y: r.maxY - 4 - line, width: max(r.width - 22, 0), height: line)
        step.string = b?.step
        step.frame = name.frame.offsetBy(dx: 0, dy: -line)
        for l in [edge, fill, box, name, step] { l.contentsScale = screen.backingScaleFactor }
        let tip = CGPoint(x: w.frame.minX - bounds.minX, y: w.frame.minY - bounds.minY)
        root.position = CGPoint(x: -area.minX, y: -area.minY)
        w.setFrame(area.offsetBy(dx: tip.x, dy: tip.y), display: false)
        CATransaction.commit()
        bounds = area
        drawn = .some(b)
    }

    /// Kibo's bubble: 12 pt corners, 4 pt at the pointer's side when there are two lines.
    private static func bubblePath(_ r: CGRect, pointed: Bool) -> CGPath {
        let p = CGMutablePath(), R = min(12, r.height / 2)
        p.move(to: CGPoint(x: r.midX, y: r.maxY))
        for (a, b, c) in [(CGPoint(x: r.maxX, y: r.maxY), CGPoint(x: r.maxX, y: r.minY), R),
                          (CGPoint(x: r.maxX, y: r.minY), CGPoint(x: r.minX, y: r.minY), R),
                          (CGPoint(x: r.minX, y: r.minY), CGPoint(x: r.minX, y: r.maxY), R),
                          (CGPoint(x: r.minX, y: r.maxY), CGPoint(x: r.maxX, y: r.maxY), pointed ? 4 : R)] {
            p.addArc(tangent1End: a, tangent2End: b, radius: c)
        }
        p.closeSubpath()
        return p
    }

    /// Kibo's pointer, drawn 18 pt wide (its view box is 20), flipped to AppKit's y-up.
    private static let pointerPath: CGPath = {
        let p = CGMutablePath()
        var at = CGPoint(x: 19.438, y: 6.716)
        func by(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: at.x + x, y: at.y + y) }
        func to(_ q: CGPoint) { p.addLine(to: q); at = q }
        func curve(_ a: CGPoint, _ b: CGPoint, _ q: CGPoint) { p.addCurve(to: q, control1: a, control2: b); at = q }
        p.move(to: at)
        to(CGPoint(x: 1.115, y: 0.05))
        curve(CGPoint(x: 0.46, y: -0.19), CGPoint(x: -0.18, y: 0.45), CGPoint(x: 0.05, y: 1.116))
        to(CGPoint(x: 6.712, y: 19.45))
        curve(CGPoint(x: 6.98, y: 20.17), CGPoint(x: 7.98, y: 20.19), by(1.557, 0.025))
        to(by(3.198, -8))
        to(by(7.995, -3.2))
        curve(by(0.7, -0.28), by(0.7, -1.28), by(0, -1.559))
        p.closeSubpath()
        var t = CGAffineTransform(scaleX: 0.9, y: -0.9)
        return p.copy(using: &t)!
    }()

    private func make() -> NSWindow {
        let w = Indicator.overlayWindow()
        let light = CGColor(srgbRed: 0xfd / 255, green: 0xfd / 255, blue: 1, alpha: 1)
        // The light edge sits behind the fill, so only its outer half shows.
        edge.path = Cursor.pointerPath
        edge.fillColor = light
        edge.strokeColor = light
        edge.lineWidth = 1.26
        edge.lineJoin = .round
        edge.shadowOpacity = 0.16
        edge.shadowRadius = 1
        edge.shadowOffset = CGSize(width: 0, height: -1)
        fill.path = Cursor.pointerPath
        for t in [name, step] {
            t.font = font
            t.fontSize = 12
            t.foregroundColor = light
            t.truncationMode = .end
            t.actions = noTextActions
        }
        for l in [box, name, step, edge, fill] { root.addSublayer(l) }
        w.contentView?.layer?.addSublayer(root)
        window = w
        return w
    }

    private func ripple() {
        guard window?.isVisible == true else { return }
        let ring = CAShapeLayer()
        ring.path = CGPath(ellipseIn: CGRect(x: -14, y: -14, width: 28, height: 28), transform: nil)
        ring.fillColor = accent.withAlphaComponent(0.25).cgColor
        ring.strokeColor = accent.cgColor
        ring.lineWidth = 2
        ring.opacity = 0
        root.insertSublayer(ring, at: 0)
        rippling = ring
        let scale = CABasicAnimation(keyPath: "transform.scale")
        scale.fromValue = 0.4; scale.toValue = 1.7
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 1; fade.toValue = 0
        let group = CAAnimationGroup()
        group.animations = reduceMotion ? [fade] : [scale, fade]
        group.duration = 0.45
        group.timingFunction = CAMediaTimingFunction(name: .easeOut)
        ring.add(group, forKey: "ripple")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { ring.removeFromSuperlayer() }
    }
}
