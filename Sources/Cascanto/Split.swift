import AppKit
import SwiftUI

/// AppKit owns tracking, the cursor and the accessible splitter. The clear
/// panes only locate the handle. Metal draws the roll behind the score.
final class StaffSplit: NSSplitView, NSSplitViewDelegate {
    var write: ((Double) -> Void)?
    var startFrames: (() -> Void)?
    var reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion

    // The spring moves the display and hit target independently of the drag destination.
    private struct Snap {
        static let spring = Spring(duration: 0.28, bounce: 0)
        let start: Double
        let page: Double
        var began: CFTimeInterval?
        var current: Double

        init(from start: Double, page: Double) {
            self.start = start
            self.page = page
            current = start
        }

        mutating func advance(toward target: Double, at now: CFTimeInterval) {
            let firstFrame = began ?? now
            began = firstFrame
            current = Self.spring.value(
                fromValue: start, toValue: target, initialVelocity: 0, time: now - firstFrame)
        }
    }
    private var snap: Snap?
    var animating: Bool { snap != nil }
    var displayedFraction: Double { snap?.current ?? fraction }

    // Keep the moving divider local to this view. A project edit also invalidates
    // the whole studio and registers undo, so commit just once on mouse-up.
    private struct Drag {
        let origin: Double
        var page: Double
        var stationarySince: CFTimeInterval?
    }
    private var drag: Drag?
    var tracking: Bool { drag != nil }
    var pageFraction: Double {
        if let drag { return drag.page }
        return fraction == 0 ? snap?.page ?? 0 : fraction
    }
    private let guide = DividerGuide(rootView: DividerFeedback())
    private let edgeHeight: CGFloat = 24
    private var fraction = Settings().divider
    private var adjusting = false

    override init(frame: NSRect) {
        super.init(frame: frame)
        isVertical = false
        dividerStyle = .thin
        arrangesAllSubviews = false
        for title in ["Score", "Piano Roll"] {
            let pane = NSView()
            pane.setAccessibilityLabel(title)
            addArrangedSubview(pane)
        }
        guide.sizingOptions = []
        // The tracking area follows visibleRect, which can extend beyond an
        // unclipped hosting view to cover the whole performance.
        guide.clipsToBounds = true
        guide.addTrackingArea(
            NSTrackingArea(
                rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                owner: guide, userInfo: nil))
        addSubview(guide)
        delegate = self
        // A split created at its final size may never receive an initial resize.
        if bounds.height > 1 {
            layoutPanes()
            updateGuide()
        }
    }
    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    private func edge(of divider: NSRect) -> VerticalEdge? {
        if divider.minY <= 0 { return .top }
        if divider.maxY >= bounds.height { return .bottom }
        return nil
    }
    private func guideEdge(_ divider: NSRect) -> VerticalEdge? {
        // Keep the capsule inside the view for the last few points of travel.
        if animating {
            if divider.midY <= edgeHeight / 2 { return .top }
            if divider.midY >= bounds.height - edgeHeight / 2 { return .bottom }
        }
        return edge(of: divider)
    }
    private func hitArea(for divider: NSRect) -> NSRect {
        guard let edge = guideEdge(divider) else { return divider.insetBy(dx: 0, dy: -9) }
        // Keep the entire grab area inside the performance, clear of the transport.
        let height = min(edgeHeight, bounds.height)
        return NSRect(x: 0, y: edge == .top ? 0 : bounds.height - height, width: bounds.width, height: height)
    }
    var blendsPanes = false {
        didSet {
            if blendsPanes != oldValue {
                guide.rootView.blendsPanes = blendsPanes
                needsDisplay = true
            }
        }
    }
    override func drawDivider(in rect: NSRect) {
        if !blendsPanes && edge(of: rect) == nil { super.drawDivider(in: rect) }
    }
    private var dividerY: CGFloat {
        max(0, min(bounds.height - dividerThickness, displayedFraction * bounds.height - dividerThickness / 2))
    }
    func position(_ newValue: Double) {
        // Playback can refresh SwiftUI with the pre-drag document value.
        guard newValue != drag?.origin else { return }
        if newValue != fraction || reduceMotion { finishSnap() }
        fraction = newValue
        applyPosition()
    }
    private func applyPosition() {
        guard bounds.height > 1, arrangedSubviews.count == 2 else { return }
        let y = dividerY
        // Ignore rounding during live resizing, but always reach the exact edge.
        let tolerance: CGFloat = displayedFraction == 0 || displayedFraction == 1 ? 0 : 0.6
        if abs(arrangedSubviews[0].frame.height - y) > tolerance {
            adjusting = true
            setPosition(y, ofDividerAt: 0)
            adjusting = false
        }
    }
    func splitView(_ splitView: NSSplitView, resizeSubviewsWithOldSize oldSize: NSSize) {
        guard arrangedSubviews.count == 2 else { return }
        layoutPanes()
    }
    private func layoutPanes() {
        let top = dividerY
        let bottom = min(bounds.height, top + dividerThickness)
        adjusting = true
        arrangedSubviews[0].frame = NSRect(x: 0, y: 0, width: bounds.width, height: top)
        arrangedSubviews[1].frame = NSRect(x: 0, y: bottom, width: bounds.width, height: bounds.height - bottom)
        adjusting = false
    }
    func splitView(
        _ splitView: NSSplitView, constrainSplitPosition proposedPosition: CGFloat,
        ofSubviewAt dividerIndex: Int
    ) -> CGFloat {
        guard !adjusting, bounds.height > 1 else { return proposedPosition }
        // Measure the drag at the divider's center, just like the saved fraction.
        let center = proposedPosition + dividerThickness / 2
        let value = center / bounds.height
        let target = value < 0.1 ? 0 : value > 0.9 ? 1 : value
        let atEdge = target == 0 || target == 1
        let fromEdge = fraction == 0 || fraction == 1
        if let startFrames, !reduceMotion, atEdge || fromEdge || animating {
            if target != fraction {
                // Retarget from the visible position on reversal. While pulling away,
                // keep following the pointer without restarting the spring each event.
                if atEdge || fromEdge { snap = Snap(from: displayedFraction, page: pageFraction) }
                move(to: target)
                if !tracking { startFrames() }
            }
            return dividerRect.minY
        }
        if atEdge { return target == 0 ? 0 : bounds.height - dividerThickness }
        return proposedPosition
    }
    func advanceSnap(at now: CFTimeInterval) {
        // The current and next systems share a stable layout while the pointer
        // moves. Refresh at the exact height if the user pauses before release.
        if let drag, fraction > 0, fraction != drag.page {
            if let since = drag.stationarySince {
                if now - since >= 0.08 { self.drag?.page = fraction }
            } else {
                self.drag?.stationarySince = now
            }
        }
        guard animating else { return }
        snap?.advance(toward: fraction, at: now)
        if abs(displayedFraction - fraction) * bounds.height < 0.5 || reduceMotion { finishSnap() }
        applyPosition()
    }
    private func finishSnap() {
        guard animating else { return }
        snap = nil
        guide.rootView.dragging = tracking
    }
    func splitView(
        _ splitView: NSSplitView, effectiveRect proposedEffectiveRect: NSRect,
        forDrawnRect drawnRect: NSRect, ofDividerAt dividerIndex: Int
    ) -> NSRect {
        hitArea(for: drawnRect)
    }
    private var dividerRect: NSRect {
        NSRect(x: 0, y: arrangedSubviews[0].frame.maxY, width: bounds.width, height: dividerThickness)
    }
    private func updateGuide() {
        let divider = dividerRect
        let edge = guideEdge(divider)
        if guide.rootView.edge != edge { guide.rootView.edge = edge }
        guide.frame = hitArea(for: divider)
    }
    func splitViewDidResizeSubviews(_ notification: Notification) {
        guard arrangedSubviews.count == 2 else { return }
        updateGuide()
        guard !adjusting, !animating, bounds.height > 1 else { return }
        let divider = dividerRect
        let value: Double
        switch edge(of: divider) {
        case .top: value = 0
        case .bottom: value = 1
        case nil:
            value = divider.midY / bounds.height
            guard abs(value - fraction) * bounds.height > 0.65 else { return }
        }
        guard value != fraction else { return }
        move(to: value)
    }
    private func move(to value: Double) {
        fraction = value
        if tracking {
            drag?.stationarySince = nil
        } else {
            write?(value)
        }
    }
    func beginDrag() {
        // When the score is hidden, prepare a page on grab so it is ready
        // by the time the pointer crosses the ten-percent threshold.
        drag = Drag(origin: fraction, page: fraction == 0 ? Settings().divider : fraction)
        guide.rootView.dragging = true
        startFrames?()
    }
    func endDrag() {
        guard let origin = drag?.origin else { return }
        drag = nil
        guide.rootView.dragging = animating
        if fraction != origin { write?(fraction) }
    }
    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 {
            write?(Settings().divider)
        } else {
            beginDrag()
            super.mouseDown(with: event)
            endDrag()
        }
    }
}

/// Track the same strip AppKit uses for resizing, while leaving clicks to NSSplitView.
private final class DividerGuide: NSHostingView<DividerFeedback> {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func mouseEntered(with event: NSEvent) { rootView.hovering = true }
    override func mouseExited(with event: NSEvent) { rootView.hovering = false }
}

private struct DividerFeedback: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var edge: VerticalEdge?
    var hovering = false
    var dragging = false
    var blendsPanes = false

    var body: some View {
        let visible = hovering || dragging
        let fade: Animation? = reduceMotion ? nil : .easeInOut(duration: 0.15)
        let line = Rectangle().fill(.gray).frame(height: 1).opacity(dragging ? 1 : 0.75)
        HStack(spacing: 0) {
            if edge == nil && !blendsPanes { line }
            Capsule().fill(.background)
                .frame(width: edge == nil ? 56 : 64, height: edge == nil ? 12 : 14)
                .overlay { Capsule().strokeBorder(.separator, lineWidth: 0.5) }
                .overlay { Capsule().fill(.primary.opacity(dragging ? 0.65 : 0.45)).frame(width: 34, height: 4) }
                .shadow(color: .black.opacity(0.2), radius: edge == nil ? 0 : 2)
            if edge == nil && !blendsPanes { line }
        }
        .animation(fade, value: edge)
        .animation(fade, value: dragging)
        .offset(y: visible || edge == nil ? 0 : edge == .top ? -20 : 20)
        .opacity(visible ? 1 : 0)
        .overlay {
            if blendsPanes && edge == nil && !visible {
                Capsule().fill(.white.opacity(0.32)).frame(width: 34, height: 3)
                    .shadow(color: .black.opacity(0.35), radius: 1)
            }
        }
        .animation(fade, value: visible)
        .accessibilityHidden(true)
    }
}
