import AppKit
import Testing

@testable import Cascanto

@MainActor struct SplitTests {
    @Test func guideFollowsTheEntireDraggableBoundary() throws {
        _ = NSApplication.shared
        let split = StaffSplit()
        split.setFrameSize(NSSize(width: 900, height: 600))
        let guide = try #require(split.subviews.first { !split.arrangedSubviews.contains($0) })

        func checkGuide() {
            split.layoutSubtreeIfNeeded()
            let divider = NSRect(
                x: 0, y: split.arrangedSubviews[0].frame.maxY, width: split.bounds.width, height: split.dividerThickness
            )
            let target = split.splitView(split, effectiveRect: divider, forDrawnRect: divider, ofDividerAt: 0)
            #expect(guide.frame == target)
            #expect(guide.hitTest(NSPoint(x: target.midX, y: target.midY)) == nil)
        }

        checkGuide()
        split.setPosition(180, ofDividerAt: 0)
        checkGuide()
        split.position(Settings().divider)
        checkGuide()
        split.setFrameSize(NSSize(width: 720, height: 480))
        checkGuide()
    }
}
