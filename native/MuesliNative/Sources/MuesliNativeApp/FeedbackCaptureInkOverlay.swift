import AppKit
import MuesliCore

extension FeedbackCaptureStroke {
    /// Capture-clock opacity shared by the live overlay and the saved movie.
    func inkOpacity(at time: Int64) -> CGFloat {
        guard time >= t0 else { return 0 }
        if pin != nil { return time >= t1 && time - t1 < 350 ? 1 : 0 }
        let age = max(0, time - t1)
        return age <= 650 ? 1 : CGFloat(max(0, 1300 - age)) / 650
    }
}

@MainActor
final class FeedbackCaptureInkOverlay {
    private var panels: [NSPanel] = []
    private var hadVisibleInk = false
    init(target: FeedbackCaptureTarget, showsBoundary: Bool = false) {
        for screen in NSScreen.screens {
            let panel = makeClickThroughOverlayPanel(frame: screen.frame)
            let view = FeedbackCaptureInkOverlayView(frame: CGRect(origin: .zero, size: screen.frame.size))
            view.showsBoundary = showsBoundary
            panel.contentView = view
            panels.append(panel); panel.orderFrontRegardless()
        }
        let f = target.frame
        setCaptureBounds(CGRect(x: f.x, y: f.y, width: f.width, height: f.height))
    }
    func setCaptureBounds(_ bounds: CGRect) {
        let primaryHeight = NSScreen.screens.first?.frame.maxY ?? 0
        for panel in panels {
            guard let view = panel.contentView as? FeedbackCaptureInkOverlayView else { continue }
            let frame = panel.frame
            let rect = CGRect(x: bounds.minX - frame.minX, y: primaryHeight - bounds.maxY - frame.minY,
                              width: bounds.width, height: bounds.height)
            if view.targetRect != rect { view.targetRect = rect; view.needsDisplay = true }
        }
    }
    /// Returns whether the panels need a redraw.
    @discardableResult
    func update(strokes: [FeedbackCaptureStroke], live: FeedbackCaptureStroke?, t: Int64) -> Bool {
        var visible: [(FeedbackCaptureStroke, CGFloat)] = []
        for stroke in strokes.reversed() {
            guard t - stroke.t1 < 1300 else { break }
            let opacity = stroke.inkOpacity(at: t)
            if opacity > 0 { visible.append((stroke, opacity)) }
        }
        visible.reverse()
        if let live { visible.append((live, 1)) }
        // Keep one empty redraw after the last visible stroke so AppKit clears it.
        guard !visible.isEmpty || hadVisibleInk else { return false }
        hadVisibleInk = !visible.isEmpty
        for panel in panels {
            if let view = panel.contentView as? FeedbackCaptureInkOverlayView {
                view.strokes = visible; view.needsDisplay = true
            }
        }
        return true
    }
    func stop() {
        for panel in panels { panel.orderOut(nil); panel.close() }
        panels = []
    }
}

private final class FeedbackCaptureInkOverlayView: NSView {
    var targetRect: CGRect = .zero
    var strokes: [(FeedbackCaptureStroke, CGFloat)] = []
    var showsBoundary = false
    override var isOpaque: Bool { false }
    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        context.saveGState(); defer { context.restoreGState() }
        if showsBoundary, targetRect.width > 2, targetRect.height > 2 {
            context.setStrokeColor(NSColor.black.withAlphaComponent(0.75).cgColor)
            context.setLineWidth(3)
            context.stroke(targetRect.insetBy(dx: 1.5, dy: 1.5))
            context.setStrokeColor(NSColor.systemRed.cgColor)
            context.setLineWidth(1.5)
            context.stroke(targetRect.insetBy(dx: 1.5, dy: 1.5))
        }
        context.clip(to: targetRect)
        context.translateBy(x: targetRect.minX, y: targetRect.minY)
        for (stroke, alpha) in strokes {
            context.setAlpha(alpha)
            FeedbackCaptureRenderer.drawInk(stroke, in: context, width: targetRect.width, height: targetRect.height)
        }
    }
}
