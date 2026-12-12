import AppKit
import SwiftUI

/// AppKit owns tracking, the cursor and the accessible splitter. The two clear
/// panes are backed by one Metal drawable so the score and roll present in sync.
struct Split: NSViewRepresentable {
    @Binding var fraction: Double

    func makeNSView(context: Context) -> StaffSplit {
        let view = StaffSplit()
        view.isVertical = false
        view.dividerStyle = .thin
        view.delegate = view
        for title in ["Score", "Piano Roll"] {
            let pane = NSView()
            pane.setAccessibilityLabel(title)
            view.addArrangedSubview(pane)
        }
        return view
    }
    func updateNSView(_ view: StaffSplit, context: Context) {
        view.write = { fraction = $0 }
        view.position(fraction)
    }
}

final class StaffSplit: NSSplitView, NSSplitViewDelegate {
    var write: ((Double) -> Void)?
    private var fraction = 0.52
    private var adjusting = false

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
        drawnRect.insetBy(dx: 0, dy: -9)
    }
    func splitViewDidResizeSubviews(_ notification: Notification) {
        guard !adjusting, bounds.height > 1, arrangedSubviews.count == 2 else { return }
        let value = (arrangedSubviews[0].frame.height + dividerThickness / 2) / bounds.height
        guard abs(value - fraction) * bounds.height > 0.65 else { return }
        fraction = min(0.84, max(0.16, value))
        write?(fraction)
    }
    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 { write?(Settings().divider) } else { super.mouseDown(with: event) }
    }
}
