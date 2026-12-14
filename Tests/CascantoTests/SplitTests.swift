import AppKit
import Testing

@testable import Cascanto

@MainActor struct SplitTests {
    @Test(arguments: [0.0, 1.0])
    func edgeRemainsDraggableAfterCollapseResizeAndRestore(end: Double) throws {
        _ = NSApplication.shared
        let host = NSView(frame: NSRect(x: 0, y: 0, width: 900, height: 600))
        let split = StaffSplit(frame: host.bounds)
        host.addSubview(split)
        let guide = try #require(split.subviews.first { !split.arrangedSubviews.contains($0) })
        #expect(split.arrangedSubviews[1].frame.maxY == host.bounds.height)
        #expect(abs(guide.frame.midY - Settings().divider * host.bounds.height) <= 1)
        split.position(0.5)
        var writes = [Double]()
        split.write = { writes.append($0) }

        func checkEdge() {
            split.layoutSubtreeIfNeeded()
            let area = guide.frame
            #expect(split.bounds.contains(area))
            #expect(guide.visibleRect == guide.bounds)
            #expect(split.arrangedSubviews[1].frame.maxY == split.bounds.height)
            #expect(area.width == split.bounds.width && area.height >= 18)
            #expect(end == 0 ? area.minY == 0 : area.maxY == split.bounds.height)
            for x in [20, area.midX, area.maxX - 20] {
                let point = split.convert(NSPoint(x: x, y: area.midY), to: host)
                #expect(host.hitTest(point) === split)
            }
            #expect(writes == [end])
        }

        split.setPosition(end == 0 ? 6 : 594, ofDividerAt: 0)
        checkEdge()
        split.setFrameSize(NSSize(width: 720, height: 481.5))
        checkEdge()
        split.position(Settings().divider)
        // The inspector can approach an endpoint in sub-point increments.
        let inset = (split.dividerThickness / 2 + 0.5) / split.bounds.height
        split.position(end == 0 ? inset : 1 - inset)
        split.position(end)
        checkEdge()

        split.setPosition(200, ofDividerAt: 0)
        #expect(writes.count == 2)
        #expect(abs(try #require(writes.last) * split.bounds.height - 200) <= 1)
        #expect(abs(guide.frame.midY - 200) <= 1)
    }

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
