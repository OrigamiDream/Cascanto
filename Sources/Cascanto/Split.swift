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
    private var fraction = 0.52
    private var adjusting = false

    override init(frame: NSRect) {
        super.init(frame: frame)
        isVertical = false
        dividerStyle = .thin
        arrangesAllSubviews = false
        delegate = self
        for title in ["Score", "Piano Roll"] {
            let pane = NSView()
            pane.setAccessibilityLabel(title)
            addArrangedSubview(pane)
        }
        guide.sizingOptions = []
        guide.addTrackingArea(
            NSTrackingArea(
                rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                owner: guide, userInfo: nil))
        addSubview(guide)
    }
    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    private func hitArea(for divider: NSRect) -> NSRect {
        divider.insetBy(dx: 0, dy: -9)
    }
    func position(_ newValue: Double) {
        fraction = newValue
        guard bounds.height > 1, arrangedSubviews.count == 2 else { return }
        let y = newValue * bounds.height - dividerThickness / 2
        if abs(arrangedSubviews[0].frame.height - y) > 0.6 {
            adjusting = true
            setPosition(y, ofDividerAt: 0)
            adjusting = false
        }
    }
    func splitView(_ splitView: NSSplitView, resizeSubviewsWithOldSize oldSize: NSSize) {
        guard arrangedSubviews.count == 2 else { return }
        let top = max(0, (fraction * bounds.height - dividerThickness / 2).rounded())
        let bottom = top + dividerThickness
        adjusting = true
        arrangedSubviews[0].frame = NSRect(x: 0, y: 0, width: bounds.width, height: top)
        arrangedSubviews[1].frame = NSRect(x: 0, y: bottom, width: bounds.width, height: max(0, bounds.height - bottom))
        adjusting = false
    }
    func splitView(
        _ splitView: NSSplitView, constrainMinCoordinate proposedMinimumPosition: CGFloat,
        ofSubviewAt dividerIndex: Int
    ) -> CGFloat { bounds.height * 0.16 }
    func splitView(
        _ splitView: NSSplitView, constrainMaxCoordinate proposedMaximumPosition: CGFloat,
        ofSubviewAt dividerIndex: Int
    ) -> CGFloat { bounds.height * 0.84 }
    func splitView(
        _ splitView: NSSplitView, effectiveRect proposedEffectiveRect: NSRect,
        forDrawnRect drawnRect: NSRect, ofDividerAt dividerIndex: Int
    ) -> NSRect {
        hitArea(for: drawnRect)
    }
    func splitViewDidResizeSubviews(_ notification: Notification) {
        guard arrangedSubviews.count == 2 else { return }
        let divider = NSRect(x: 0, y: arrangedSubviews[0].frame.maxY, width: bounds.width, height: dividerThickness)
        guide.frame = hitArea(for: divider)
        guard !adjusting, bounds.height > 1 else { return }
        let value = divider.midY / bounds.height
        guard abs(value - fraction) * bounds.height > 0.65 else { return }
        fraction = min(0.84, max(0.16, value))
        write?(fraction)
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
    var hovering = false
    var dragging = false

    var body: some View {
        let visible = hovering || dragging
        let fade: Animation? = reduceMotion ? nil : .easeInOut(duration: 0.15)
        let line = Rectangle().fill(.gray).frame(height: 1).opacity(dragging ? 1 : 0.75)
        HStack(spacing: 0) {
            line
            Capsule().fill(.background)
                .frame(width: 56, height: 12)
                .overlay { Capsule().strokeBorder(.separator, lineWidth: 0.5) }
                .overlay { Capsule().fill(.primary.opacity(dragging ? 0.65 : 0.45)).frame(width: 34, height: 4) }
            line
        }
        .animation(fade, value: dragging)
        .opacity(visible ? 1 : 0)
        .animation(fade, value: visible)
        .accessibilityHidden(true)
    }
}
