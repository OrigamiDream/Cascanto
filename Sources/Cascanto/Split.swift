import AppKit
import SwiftUI

/// AppKit owns tracking, the cursor and the accessible splitter. The two clear
/// panes are backed by one Metal drawable so the score and roll present in sync.
struct Split: NSViewRepresentable {
    @Binding var fraction: Double

    func makeNSView(context: Context) -> StaffSplit { StaffSplit() }
    func updateNSView(_ view: StaffSplit, context: Context) {
        view.write = { fraction = $0 }
        view.position(fraction)
    }
}

final class StaffSplit: NSSplitView, NSSplitViewDelegate {
    var write: ((Double) -> Void)?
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
    private func hitArea(for divider: NSRect) -> NSRect {
        guard let edge = edge(of: divider) else { return divider.insetBy(dx: 0, dy: -9) }
        // Keep the entire grab area inside the performance, clear of the transport.
        let height = min(edgeHeight, bounds.height)
        return NSRect(x: 0, y: edge == .top ? 0 : bounds.height - height, width: bounds.width, height: height)
    }
    override func drawDivider(in rect: NSRect) {
        if edge(of: rect) == nil { super.drawDivider(in: rect) }
    }
    private var dividerY: CGFloat {
        max(0, min(bounds.height - dividerThickness, fraction * bounds.height - dividerThickness / 2))
    }
    func position(_ newValue: Double) {
        fraction = newValue
        guard bounds.height > 1, arrangedSubviews.count == 2 else { return }
        let y = dividerY
        // Ignore rounding during live resizing, but always reach the exact edge.
        let tolerance: CGFloat = newValue == 0 || newValue == 1 ? 0 : 0.6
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
        // Snap the last few points of a drag, even when grabbed off center.
        guard !adjusting else { return proposedPosition }
        let end = bounds.height - dividerThickness
        if proposedPosition <= edgeHeight / 2 { return 0 }
        if proposedPosition >= end - edgeHeight / 2 { return end }
        return proposedPosition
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
        let edge = edge(of: divider)
        if guide.rootView.edge != edge { guide.rootView.edge = edge }
        guide.frame = hitArea(for: divider)
    }
    func splitViewDidResizeSubviews(_ notification: Notification) {
        guard arrangedSubviews.count == 2 else { return }
        updateGuide()
        guard !adjusting, bounds.height > 1 else { return }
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
        fraction = value
        write?(value)
    }
    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 {
            write?(Settings().divider)
        } else {
            guide.rootView.dragging = true
            super.mouseDown(with: event)
            guide.rootView.dragging = false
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

    var body: some View {
        let visible = hovering || dragging
        let fade: Animation? = reduceMotion ? nil : .easeInOut(duration: 0.15)
        let line = Rectangle().fill(.gray).frame(height: 1).opacity(dragging ? 1 : 0.75)
        HStack(spacing: 0) {
            if edge == nil { line }
            Capsule().fill(.background)
                .frame(width: edge == nil ? 56 : 64, height: edge == nil ? 12 : 14)
                .overlay { Capsule().strokeBorder(.separator, lineWidth: 0.5) }
                .overlay { Capsule().fill(.primary.opacity(dragging ? 0.65 : 0.45)).frame(width: 34, height: 4) }
                .shadow(color: .black.opacity(0.2), radius: edge == nil ? 0 : 2)
            if edge == nil { line }
        }
        .animation(fade, value: dragging)
        .offset(y: visible || edge == nil ? 0 : edge == .top ? -20 : 20)
        .opacity(visible ? 1 : 0)
        .animation(fade, value: visible)
        .accessibilityHidden(true)
    }
}
