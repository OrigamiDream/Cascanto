import AppKit
import Testing

@testable import Cascanto

@MainActor struct SplitTests {
    @Test(arguments: [400.0, 1000.0])
    func dividerSnapsOnlyOutsideTenToNinetyPercent(height: Double) {
        _ = NSApplication.shared
        let split = StaffSplit(frame: NSRect(x: 0, y: 0, width: 900, height: height))
        split.reduceMotion = true
        split.startFrames = { Issue.record("Reduce Motion should skip the spring") }
        var writes = [Double]()
        split.write = { writes.append($0) }

        for percent in [9, 10, 91, 90] {
            let center = height * Double(percent) / 100
            let proposed = CGFloat(center) - split.dividerThickness / 2
            let constrained = split.splitView(split, constrainSplitPosition: proposed, ofSubviewAt: 0)
            split.setPosition(proposed, ofDividerAt: 0)
            switch percent {
            case 9:
                #expect(constrained == 0 && writes.last == 0)
            case 91:
                #expect(constrained == split.bounds.height - split.dividerThickness && writes.last == 1)
            default:
                // At exactly 10% and 90% the proposal is unchanged. AppKit can
                // round the pane frame by half a point on a 1x display.
                #expect(constrained == proposed)
                let actual = Double(split.arrangedSubviews[0].frame.maxY + split.dividerThickness / 2)
                #expect(abs(actual - center) <= 0.5)
                #expect(writes.last == actual / height)
            }
        }
        #expect(writes.count == 4)

        // Saved layouts and the inspector can still set a narrow pane.
        split.position(0.05)
        #expect(abs(split.arrangedSubviews[0].frame.height - height * 0.05) <= 1)
        split.position(0.95)
        #expect(abs(split.arrangedSubviews[1].frame.height - height * 0.05) <= 1)
        #expect(writes.count == 4)
    }

    @Test(arguments: [0.0, 1.0])
    func snapMovesThePanesAndHandleWithoutWritingIntermediatePositions(end: Double) throws {
        _ = NSApplication.shared
        let split = StaffSplit(frame: NSRect(x: 0, y: 0, width: 900, height: 600))
        let guide = try #require(split.subviews.first { !split.arrangedSubviews.contains($0) })
        split.reduceMotion = false
        split.startFrames = {}
        var writes = [Double]()
        split.write = { writes.append($0) }
        let start = end == 0 ? 0.12 : 0.88
        split.position(start)
        split.setPosition(end == 0 ? 54 : 546, ofDividerAt: 0)
        #expect(split.animating)
        #expect(split.displayedFraction == start)
        #expect(writes == [end])

        split.advanceSnap(at: 0)
        split.position(end)  // SwiftUI echoes the document's new setting.
        var remaining = abs(start - end)
        for time in [0.04, 0.08, 0.12, 0.18, 0.24] {
            split.setPosition(end == 0 ? 35 : 565, ofDividerAt: 0)
            split.advanceSnap(at: time)
            let distance = abs(split.displayedFraction - end)
            #expect(distance > 0 && distance < remaining)
            remaining = distance
            let y = split.displayedFraction * split.bounds.height
            #expect(abs(split.arrangedSubviews[0].frame.maxY + split.dividerThickness / 2 - y) <= 1)
            #expect(abs(guide.frame.midY - min(588, max(12, y))) <= 1)
            #expect(split.pageFraction == (end == 0 ? start : end))
        }
        split.advanceSnap(at: 0.5)
        #expect(!split.animating)
        #expect(split.displayedFraction == end)
        #expect(split.pageFraction == end)
        #expect(split.arrangedSubviews[end == 0 ? 0 : 1].frame.height == 0)
        #expect(writes == [end])
    }

    @Test func reversingASnapStartsAtTheVisibleDividerAndFollowsThePointer() {
        _ = NSApplication.shared
        let split = StaffSplit(frame: NSRect(x: 0, y: 0, width: 900, height: 600))
        split.reduceMotion = false
        split.startFrames = {}
        split.position(0.12)
        split.setPosition(48, ofDividerAt: 0)
        split.advanceSnap(at: 0)
        split.advanceSnap(at: 0.08)
        let midway = split.displayedFraction
        #expect(midway > 0 && midway < 0.12)
        split.setPosition(90, ofDividerAt: 0)
        #expect(split.displayedFraction == midway)
        split.advanceSnap(at: 0.09)
        split.advanceSnap(at: 0.16)
        #expect(split.displayedFraction > midway)
        split.setPosition(180 - split.dividerThickness / 2, ofDividerAt: 0)
        split.advanceSnap(at: 0.6)
        #expect(split.displayedFraction == 0.3)
        #expect(!split.animating)

        split.setPosition(550, ofDividerAt: 0)
        #expect(split.animating)
        split.position(0.95)  // An inspector change supersedes the drag.
        split.advanceSnap(at: 1)
        #expect(!split.animating)
        #expect(split.displayedFraction == 0.95)
    }

    @Test(arguments: [0.0, 1.0])
    func reopeningKeepsOneScoreLayoutAndCommitsOnRelease(edge: Double) {
        _ = NSApplication.shared
        let split = StaffSplit(frame: NSRect(x: 0, y: 0, width: 900, height: 600))
        split.reduceMotion = false
        split.position(edge)
        var writes = [Double]()
        var starts = 0
        split.write = { writes.append($0) }
        split.startFrames = { starts += 1 }

        split.beginDrag()
        let preview = split.pageFraction
        #expect(preview > 0)
        for frame in 0..<60 {
            let distance = 72 + Double(frame) * 4
            let y = edge == 0 ? distance : 600 - distance
            split.setPosition(y - split.dividerThickness / 2, ofDividerAt: 0)
            split.position(edge)  // The player refreshes with the original document value.
            split.advanceSnap(at: Double(frame) / 120)
            #expect(split.pageFraction == preview)
        }
        #expect(starts == 1)
        #expect(writes.isEmpty)
        #expect(split.tracking && !split.animating)
        let visible = split.displayedFraction
        #expect(abs(visible - 0.5) < 0.02)

        // Holding still should give a sharp score before releasing the mouse.
        split.advanceSnap(at: 0.65)
        #expect(split.pageFraction == visible)
        #expect(writes.isEmpty)
        split.endDrag()
        #expect(!split.tracking)
        #expect(writes == [visible])
        #expect(split.pageFraction == visible)
    }

    @Test func quickReleaseKeepsTheSpringAndReturningToTheOriginDoesNotEditTheProject() {
        _ = NSApplication.shared
        let split = StaffSplit(frame: NSRect(x: 0, y: 0, width: 900, height: 600))
        split.reduceMotion = false
        split.startFrames = {}
        var writes = [Double]()
        split.write = { writes.append($0) }
        split.position(0)
        split.beginDrag()
        split.setPosition(120, ofDividerAt: 0)
        split.setPosition(30, ofDividerAt: 0)
        split.endDrag()
        split.advanceSnap(at: 0)
        #expect(writes.isEmpty)
        #expect(split.pageFraction == 0)

        split.beginDrag()
        split.setPosition(240 - split.dividerThickness / 2, ofDividerAt: 0)
        split.advanceSnap(at: 1)
        split.advanceSnap(at: 1.05)
        let midway = split.displayedFraction
        split.endDrag()
        #expect(writes == [0.4])
        #expect(midway > 0 && midway < 0.4)
        #expect(split.animating && split.displayedFraction == midway)
        split.advanceSnap(at: 1.6)
        #expect(split.displayedFraction == 0.4)
        #expect(!split.animating && writes.count == 1)
    }

    @Test func closingDragRetainsThePageUntilTheScoreDisappears() {
        _ = NSApplication.shared
        let split = StaffSplit(frame: NSRect(x: 0, y: 0, width: 900, height: 600))
        split.reduceMotion = false
        split.startFrames = {}
        split.position(0.5)
        split.beginDrag()
        split.setPosition(75, ofDividerAt: 0)
        split.setPosition(48, ofDividerAt: 0)
        split.endDrag()
        #expect(split.pageFraction == 0.5)
        split.advanceSnap(at: 0)
        split.advanceSnap(at: 0.6)
        #expect(split.pageFraction == 0)
    }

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
