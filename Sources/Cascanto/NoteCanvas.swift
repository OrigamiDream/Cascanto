import AppKit

import struct SwiftUI.UnitCurve

/// A closing piano roll keeps its own pitch range until its last row disappears.
/// During a track switch both keyboards can be partially visible.
struct EditorLayout {
    struct Roll {
        var height: Double
        var row: Double
        var topPitch: Double
        var disclosure = 1.0

        func keyOffset(_ pitch: Int) -> Double { (topPitch - Double(pitch)) * row }
    }

    var zoom: Double
    var trackHeight = 88.0
    var rolls = [Int: Roll]()

    func offset(of track: Int) -> Double {
        var offset = Double(track) * trackHeight
        for (index, roll) in rolls where index < track { offset += roll.height }
        return offset
    }

    func interpolated(to target: Self, progress: Double) -> Self {
        guard progress > 0 else { return self }
        guard progress < 1 else { return target }
        func mix(_ a: Double, _ b: Double) -> Double { a + (b - a) * progress }
        var result = Self(zoom: mix(zoom, target.zoom), trackHeight: mix(trackHeight, target.trackHeight))
        for index in Set(rolls.keys).union(target.rolls.keys) {
            let start = rolls[index]
            let end = target.rolls[index]
            guard var roll = end ?? start else { continue }
            roll.height = mix(start?.height ?? 0, end?.height ?? 0)
            roll.disclosure = mix(start?.disclosure ?? 0, end?.disclosure ?? 0)
            result.rolls[index] = roll
        }
        return result
    }
}

/// One document view for the ruler, track overviews and piano roll. All three
/// use the same tick axis, including during zoom, scrolling and tempo changes.
final class NoteCanvas: NSView, NSMenuItemValidation {
    private let player: Player
    private let tools: EditorTools
    private let clipboard: NoteClipboard
    private var song: Song
    private var lanes = [EditorTrack]()
    private var laneIndex = [Int: Int]()
    private let sidebar = 204.0, ruler = 32.0
    private var muteOffset: Double { sidebar - 37 }
    private var geometry: EditorLayout
    private var zoom: Double { geometry.zoom }
    private var trackHeight: Double { geometry.trackHeight }
    private var activeRoll: EditorLayout.Roll? { geometry.rolls[tools.expanded ?? -1] }
    private var rollHeight: Double { activeRoll?.height ?? 0 }
    private var row: Double { activeRoll?.row ?? 22 }
    private var topPitch: Double {
        get { activeRoll?.topPitch ?? 72 }
        set { if let i = tools.expanded { geometry.rolls[i]?.topPitch = newValue } }
    }
    private var grid: Int
    private var position: Double
    private var drag: Drag?
    private var marquee: Marquee?
    private var edgeScroll: EdgeScroll?
    private var selectedPitches = Set<Int>()
    private var playbackPitches = Set<Int>()
    private var seeking = false
    private var focusedTrack = 0
    private var muteButtons = [Int: NSButton]()
    private var trackElements = [Int: EditorElement]()
    private var noteElements = [Int: EditorElement]()
    private var overviewZoom = 40.0
    private var rollZoom = 88.0
    private var viewport = NSSize.zero
    private var pinch: ZoomAnchor?

    private struct ZoomAnchor {
        let zoom: Double
        let tick: Double
        let offset: Double
    }

    private struct Drag {
        let start: NSPoint
        let noteTick: Int
        let handle: Note.Handle
        let original: [Note]
        var preview: [Note]
        let click: Set<Int>
        var moved = false
    }

    private struct Marquee {
        let start: NSPoint
        let previous: Set<Int>
        let primary: Int?
        let adding: Bool
        var rect = NSRect.zero
    }

    private struct EdgeScroll {
        var windowPoint: NSPoint
        var modifiers: NSEvent.ModifierFlags
        var lastFrame: TimeInterval?
        var remainder = 0.0
    }

    init(player: Player, song: Song, tools: EditorTools, pasteboard: NSPasteboard = .general) {
        self.player = player
        self.song = song
        self.tools = tools
        clipboard = NoteClipboard(pasteboard: pasteboard)
        position = player.position
        geometry = EditorLayout(zoom: tools.zoom)
        grid = tools.grid
        super.init(frame: .zero)
        loadTracks()
        focusRingType = .exterior
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel("Track editor")
        setAccessibilityHelp(
            "Press Return to open a track. Drag a rectangle or Shift-click to select notes. Press Command-A to select the track."
        )
        addGestureRecognizer(NSMagnificationGestureRecognizer(target: self, action: #selector(zoomTimeline)))
        addTrackingArea(
            NSTrackingArea(rect: .zero, options: [.mouseMoved, .activeInKeyWindow, .inVisibleRect], owner: self))
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }
    override func draw(_ dirtyRect: NSRect) {
        drawTimeline(dirtyRect.intersection(visibleRect))
    }
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }
    override var isFlipped: Bool { true }
    override var isOpaque: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        let center = NotificationCenter.default
        center.removeObserver(self, name: NSWindow.didResignKeyNotification, object: nil)
        guard let window else {
            cancelDrag()
            finishMotion()
            return
        }
        center.addObserver(
            self, selector: #selector(windowResignedKey(_:)), name: NSWindow.didResignKeyNotification, object: window)
        if window.firstResponder === window { window.makeFirstResponder(self) }
    }

    @objc private func windowResignedKey(_ notification: Notification) {
        cancelDrag()
    }

    override var focusRingMaskBounds: NSRect {
        guard !hasSelection else { return .zero }
        return NSRect(x: visibleRect.minX + 4, y: y(focusedTrack) + 4, width: sidebar - 8, height: trackHeight - 8)
    }

    override func drawFocusRingMask() {
        NSBezierPath(roundedRect: focusRingMaskBounds, xRadius: 6, yRadius: 6).fill()
    }

    private func loadTracks() {
        lanes = EditorTrack.lanes(song)
        laneIndex = Dictionary(uniqueKeysWithValues: lanes.enumerated().map { ($0.element.id, $0.offset) })
    }

    // Only mount controls for visible rows. The sidebar follows horizontal
    // scrolling while the row centers move with the piano roll transition.
    func positionMuteButtons() {
        let view = visibleRect
        var hidden = Set(muteButtons.keys)
        for i in lanes.indices {
            let top = (y(i) + trackHeight / 2 - 14).rounded()
            if top >= view.maxY { break }
            guard top >= view.minY + ruler else { continue }
            hidden.remove(i)
            let button: NSButton
            if let existing = muteButtons[i] {
                button = existing
            } else {
                button = NSButton(frame: .zero)
                button.setButtonType(.pushOnPushOff)
                button.bezelStyle = .circular
                button.imagePosition = .imageOnly
                button.symbolConfiguration = .init(pointSize: 12, weight: .medium)
                button.target = self
                button.action = #selector(muteTrack(_:))
                button.tag = i
                muteButtons[i] = button
                updateMuteButton(button)
                addSubview(button)
            }
            button.frame = NSRect(x: view.minX + muteOffset, y: top, width: 28, height: 28)
        }
        for index in hidden { muteButtons.removeValue(forKey: index)?.removeFromSuperview() }
    }

    private func updateMuteButton(_ button: NSButton) {
        let lane = lanes[button.tag]
        let name = lane.displayName(in: player.current)
        let muted = song.mutedLines.contains(lane.id)
        button.state = muted ? .on : .off
        button.image = NSImage(
            systemSymbolName: muted ? "speaker.slash.fill" : "speaker.wave.2.fill", accessibilityDescription: nil)
        button.cell?.setAccessibilityLabel("Mute \(name), track \(button.tag + 1)")
        button.toolTip = (muted ? "Unmute " : "Mute ") + name
    }

    @objc private func muteTrack(_ sender: NSButton) { toggleMute(sender.tag) }

    private func toggleMute(_ index: Int) {
        guard player.song?.id == song.id else { return }
        player.toggleMute(lanes[index].id)
        if let revised = player.song { updateMutes(revised.mutedLines) }
    }

    private func updateMutes(_ lines: Set<Int>) {
        guard song.mutedLines != lines else { return }
        song.mutedLines = lines
        refreshTrackHeaders()
    }

    func refreshTrackHeaders() {
        for button in muteButtons.values { updateMuteButton(button) }
        needsDisplay = true
    }

    private var selection: Note? { tools.selected(in: song, edits: player.current?.edits) }
    var hasSelection: Bool { selection != nil }

    private var selectedNotes: [Note] {
        guard tools.selectedIDs.count > 1 else { return selection.map { [$0] } ?? [] }
        // Retain the file's stable order for simultaneous attacks on the clipboard.
        let ids = tools.selectedIDs
        return song.notes.filter { ids.contains($0.id) }
    }
    private var scale: Double { zoom / Double(song.ppq) }
    private var step: Double { grid == 0 ? 1 : max(1, Double(song.ppq * 4) / Double(grid)) }
    var timelineOrigin: Double { sidebar + 10 }
    private func x(_ tick: Int) -> Double { timelineOrigin + Double(tick) * scale }
    private func tick(_ x: Double) -> Double { max(0, (x - timelineOrigin) / scale) }
    private var playhead: Double { timelineOrigin + song.map.tick(position) * scale }
    private var left: Double { visibleRect.minX + sidebar }
    private var rollY: Double { y(tools.expanded ?? -1) + trackHeight }
    private func y(_ index: Int) -> Double { ruler + geometry.offset(of: index) }
    private func pitch(at y: Double) -> Int { min(127, max(0, Int(ceil(topPitch - (y - rollY) / row)))) }
    private func keyY(_ pitch: Int) -> Double { rollY + (topPitch - Double(pitch)) * row }

    func fit(to size: NSSize) {
        guard size.width > sidebar, size.height > ruler, viewport != size else { return }
        let initial = viewport == .zero
        viewport = size
        resize()
        if initial { reveal(playhead) }
    }

    private func destination(zoom: Double, centeredAt tick: Double? = nil) -> EditorLayout {
        let available = viewport.height - ruler
        let count = Double(max(1, lanes.count))
        guard let i = tools.expanded else {
            return EditorLayout(zoom: zoom, trackHeight: min(118, max(76, available / count)))
        }
        let trackHeight = 70.0
        let height = min(560, max(174, available - trackHeight * min(2.5, count)))
        let lane = lanes[i]
        let span = max(1, lane.high - lane.low + 1)
        let row = min(22, max(20, floor(height / Double(span))))
        var top = geometry.rolls[i]?.topPitch ?? 72
        if let tick, geometry.rolls[i] == nil {
            var center = lane.high < lane.low ? 60 : (lane.low + lane.high) / 2
            // Keep the clicked passage visible even on a track spanning many octaves.
            if Double(span) * row > height {
                let time = song.map.seconds(Int(tick))
                song.visit(from: time, through: time) { if $0.line == lane.id { center = $0.pitch } }
            }
            top = Double(center) + floor(height / row / 2)
        }
        let keys = EditorLayout.Roll(height: height, row: row, topPitch: min(127, max(height / row - 1, top)))
        return EditorLayout(zoom: zoom, trackHeight: trackHeight, rolls: [i: keys])
    }

    private func resize() {
        finishMotion()
        geometry = destination(zoom: zoom)
        sizeDocument()
    }

    private func sizeDocument() {
        let end = song.measures.last?.end ?? 0
        let width = x(end) + (song.editEnd == nil ? max(4 * zoom, 64) : 16)
        let height = ruler + geometry.offset(of: lanes.count)
        setFrameSize(NSSize(width: max(viewport.width, width), height: max(viewport.height, height)))
        positionMuteButtons()
        needsDisplay = true
    }

    // Interpolate the view's actual geometry. Drawing, hit testing and accessibility
    // then share a single timeline, even while the playhead advances.
    private struct Motion {
        let start: EditorLayout, end: EditorLayout
        let fromY: Double, toY: Double
        var anchor: ZoomAnchor
        let duration: Double
        let began = CACurrentMediaTime()
    }

    private var motion: Motion?
    private var frameLink: CADisplayLink?
    var reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
        didSet { if reduceMotion { finishMotion() } }
    }

    private func transition(to end: EditorLayout, anchor: ZoomAnchor, y: Double, duration: Double) {
        let maxY = ruler + end.offset(of: lanes.count) - viewport.height
        motion = Motion(
            start: geometry, end: end, fromY: visibleRect.minY, toY: max(0, min(y, maxY)),
            anchor: anchor, duration: duration)
        guard !reduceMotion, window?.isVisible == true, !inLiveResize else {
            finishMotion()
            return
        }
        updateFrameLink()
    }

    // Edge scrolling follows the user's drag even when Reduce Motion disables transitions.
    private func updateFrameLink() {
        if motion == nil && edgeScroll == nil {
            frameLink?.invalidate()
            frameLink = nil
        } else if frameLink == nil {
            let link = displayLink(target: self, selector: #selector(advanceFrame))
            frameLink = link
            link.add(to: .main, forMode: .common)
        }
    }

    @objc private func advanceFrame(_ link: CADisplayLink) {
        if let edgeScroll {
            let elapsed = link.targetTimestamp - (edgeScroll.lastFrame ?? link.timestamp)
            self.edgeScroll?.lastFrame = link.targetTimestamp
            advanceEdgeScroll(by: elapsed)
            return
        }
        guard let motion else { return }
        let time = (link.targetTimestamp - motion.began) / motion.duration
        guard time < 1 else {
            finishMotion()
            return
        }
        apply(motion, progress: UnitCurve.easeInOut.value(at: max(0, time)))
    }

    private func apply(_ move: Motion, progress: Double) {
        geometry = move.start.interpolated(to: move.end, progress: progress)
        sizeDocument()
        scrollTo(
            x: x(0) + move.anchor.tick * scale - move.anchor.offset,
            y: move.fromY + (move.toY - move.fromY) * progress)
        noteFocusRingMaskChanged()
    }

    private func finishMotion(anchoredAt point: Double? = nil) {
        guard var motion else { return }
        // A direct edit takes over at the beat the user actually clicked.
        if let point { motion.anchor = zoomAnchor(at: point) }
        self.motion = nil
        updateFrameLink()
        apply(motion, progress: 1)
        NSAccessibility.post(element: self, notification: .layoutChanged)
    }

    private func clampPitch(_ pitch: Double) -> Double {
        min(127, max(rollHeight / row - 1, pitch))
    }

    private func scrollTo(x: Double, y: Double) {
        scroll(
            NSPoint(
                x: max(0, min(x, bounds.width - viewport.width)), y: max(0, min(y, bounds.height - viewport.height))))
    }

    private func reveal(_ at: Double) {
        let width = visibleRect.width - sidebar
        guard width > 0, at < left || at >= visibleRect.maxX - 4 else { return }
        scrollTo(x: at - sidebar - width * 0.15, y: visibleRect.minY)
    }

    func update(song: Song, position: Double, zoom: Double, grid: Int, playbackStart: Double? = nil) {
        updateMutes(song.mutedLines)
        if self.song.revision != song.revision {
            self.song = song
            stopEdgeScroll()
            drag = nil
            marquee = nil
            loadTracks()
            refreshSelectedPitches()
            resize()
        }
        if self.grid != grid {
            self.grid = grid
            needsDisplay = true
        }
        if (motion?.end.zoom ?? self.zoom) != zoom {
            cancelDrag()
            let anchor = selection.map { x($0.tick) } ?? playhead
            var target = motion?.end ?? geometry
            target.zoom = zoom
            transition(
                to: target, anchor: zoomAnchor(at: anchor <= visibleRect.maxX ? anchor : left),
                y: motion?.toY ?? visibleRect.minY, duration: 0.16)
        }
        let previous = self.position
        if previous != position {
            invalidatePlayhead()
            self.position = position
            if drag == nil && marquee == nil && pinch == nil && motion == nil { reveal(playhead) }
            invalidatePlayhead()
        }
        if let index = tools.expanded {
            var pitches = Set<Int>()
            if let playbackStart, !song.mutedLines.contains(lanes[index].id) {
                // Include short attacks between playhead updates, but never cross a seek.
                let from = min(position, max(previous, playbackStart))
                song.visit(from: from, through: position) { note in
                    guard note.line == lanes[index].id, note.end > position || note.start > from else { return }
                    pitches.insert(note.pitch)
                }
            }
            if pitches != playbackPitches {
                playbackPitches = pitches
                setNeedsDisplay(NSRect(x: visibleRect.minX, y: rollY, width: visibleRect.width, height: rollHeight))
            }
        }
    }

    private func invalidatePlayhead() {
        setNeedsDisplay(NSRect(x: playhead - 9, y: visibleRect.minY, width: 18, height: visibleRect.height))
    }

    private func zoomAnchor(at point: Double) -> ZoomAnchor {
        let anchor = max(left, x(0), point)
        return ZoomAnchor(zoom: zoom, tick: tick(anchor), offset: anchor - visibleRect.minX)
    }

    private func toggleTrack(_ i: Int, at point: NSPoint) {
        focusedTrack = i
        let collapse = tools.expanded == i
        let anchor = zoomAnchor(at: point.x > left ? point.x : min(visibleRect.maxX, max(left + 10, playhead)))
        let oldY = y(i) - visibleRect.minY
        // Preserve the requested magnification across rapid track changes.
        if tools.expanded == nil { overviewZoom = tools.zoom } else { rollZoom = tools.zoom }
        stopEdgeScroll()
        drag = nil
        marquee = nil
        tools.select()
        selectedPitches.removeAll()
        playbackPitches.removeAll()
        tools.expanded = collapse ? nil : i
        tools.zoom = collapse ? overviewZoom : max(rollZoom, overviewZoom)
        let end = destination(zoom: tools.zoom, centeredAt: anchor.tick)
        let target = end.offset(of: i) + (collapse ? ruler - oldY : 0)
        transition(to: end, anchor: anchor, y: target, duration: 0.24)
    }

    @objc private func zoomTimeline(_ gesture: NSMagnificationGestureRecognizer) {
        // Use the original viewport offset throughout the pinch. Recomputing
        // it after each scroll would accumulate pixel rounding at high zoom.
        if gesture.state == .began, drag == nil, marquee == nil, !seeking {
            finishMotion(anchoredAt: gesture.location(in: self).x)
            pinch = zoomAnchor(at: gesture.location(in: self).x)
        }
        guard let anchor = pinch else { return }
        let cancelled = gesture.state == .cancelled || gesture.state == .failed
        if cancelled || gesture.state == .ended { pinch = nil }
        let range = EditorTools.zoomRange
        let factor = cancelled ? 1 : 1 + gesture.magnification
        let value = max(range.lowerBound, min(range.upperBound, anchor.zoom * factor))
        guard zoom != value else { return }
        geometry.zoom = value
        tools.zoom = value
        sizeDocument()
        scrollTo(x: x(0) + anchor.tick * scale - anchor.offset, y: visibleRect.minY)
    }

    override func scrollWheel(with event: NSEvent) {
        guard marquee == nil && edgeScroll == nil else { return }
        finishMotion()
        let point = convert(event.locationInWindow, from: nil)
        if inRoll(point), abs(event.scrollingDeltaY) > abs(event.scrollingDeltaX),
            !event.modifierFlags.contains(.shift)
        {
            let amount = event.scrollingDeltaY * (event.hasPreciseScrollingDeltas ? 1 / row : 2)
            let next = clampPitch(topPitch + amount)
            if next != topPitch {
                topPitch = next
                needsDisplay = true
                return
            }
        }
        super.scrollWheel(with: event)
    }

    private func inRoll(_ p: NSPoint) -> Bool {
        tools.expanded != nil && p.y >= rollY && p.y < rollY + rollHeight && p.y > visibleRect.minY + ruler
    }

    private func noteRect(_ note: Note) -> NSRect {
        guard let activeRoll else { return .zero }
        return noteRect(note, keys: activeRoll, top: rollY)
    }

    private func noteRect(_ note: Note, keys: EditorLayout.Roll, top: Double) -> NSRect {
        NSRect(
            x: x(note.tick), y: top + keys.keyOffset(note.pitch) + 1,
            width: max(4, x(note.off) - x(note.tick) - 1), height: keys.row - 2)
    }

    private func hit(_ p: NSPoint) -> (Note, Note.Handle)? {
        guard p.x >= left, inRoll(p), let lane = tools.expanded else { return nil }
        var hit: Note?
        let start = Int(tick(p.x - 5))
        let end = Int(ceil(tick(p.x + 1)))
        song.visit(from: song.map.seconds(start), through: song.map.seconds(end)) { note in
            guard note.line == lanes[lane].id, noteRect(note).insetBy(dx: 0, dy: -1).contains(p) else { return }
            if let previous = hit, tools.selectedIDs.contains(previous.id), !tools.selectedIDs.contains(note.id) {
                return
            }
            if hit?.id != tools.selection || hit == nil { hit = note }
        }
        guard let note = hit else { return nil }
        let rect = noteRect(note)
        let edge = min(6, rect.width / 4)
        if p.x < rect.minX + edge { return (note, .left) }
        if p.x >= rect.maxX - edge { return (note, .right) }
        return (note, .body)
    }

    override func mouseMoved(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        if let (_, part) = hit(p) {
            (part == .body ? NSCursor.openHand : NSCursor.resizeLeftRight).set()
        } else if p.x > left && inRoll(p) {
            NSCursor.crosshair.set()
        } else {
            NSCursor.arrow.set()
        }
    }

    // The playhead repaints frequently. Resolve the selected keys only when
    // the selection or performance changes, including undo and redo.
    private func refreshSelectedPitches() {
        let edits = player.current?.edits
        selectedPitches = Set(tools.selectedIDs.compactMap { tools.note($0, in: song, edits: edits)?.pitch })
    }

    private func changeSelection(_ ids: Set<Int> = [], primary: Int? = nil) {
        tools.select(ids, primary: primary)
        refreshSelectedPitches()
        needsDisplay = true
        noteFocusRingMaskChanged()
        NSAccessibility.post(element: self, notification: .selectedChildrenChanged)
    }

    private func beginDrag(_ note: Note, handle: Note.Handle, event: NSEvent) {
        let old = tools.selectedIDs
        let shift = event.modifierFlags.contains(.shift)
        // Keep a group intact while dragging any member. A click without a drag
        // can still isolate that member or Shift-toggle it out of the selection.
        let ids = shift || old.contains(note.id) ? old.union([note.id]) : [note.id]
        let click = shift ? old.symmetricDifference([note.id]) : [note.id]
        changeSelection(ids, primary: note.id)
        let notes = selectedNotes
        drag = Drag(
            start: convert(event.locationInWindow, from: nil), noteTick: note.tick, handle: handle,
            original: notes, preview: notes, click: click)
    }

    private func updateMarquee(to point: NSPoint) {
        guard var box = marquee, let i = tools.expanded else { return }
        let x = min(visibleRect.maxX, max(left, point.x))
        let y = min(visibleRect.maxY, rollY + rollHeight, max(rollY, visibleRect.minY + ruler, point.y))
        let rect = NSRect(
            x: min(box.start.x, x), y: min(box.start.y, y),
            width: max(1, abs(x - box.start.x)), height: max(1, abs(y - box.start.y)))
        box.rect = rect
        marquee = box
        var ids = box.adding ? box.previous : []
        var first: Int?
        // Query only the swept time interval, including sustains and very short
        // notes drawn at the minimum visible width.
        let from = song.map.seconds(Int(tick(rect.minX - 5)))
        let through = song.map.seconds(Int(ceil(tick(rect.maxX))))
        song.visit(from: from, through: through) { note in
            guard note.line == lanes[i].id, noteRect(note).intersects(rect) else { return }
            ids.insert(note.id)
            if first == nil { first = note.id }
        }
        if ids != tools.selectedIDs {
            changeSelection(ids, primary: first ?? box.primary)
        }
        needsDisplay = true
    }

    override func mouseDown(with event: NSEvent) {
        if event.modifierFlags.contains(.control) {
            if let menu = menu(for: event) { NSMenu.popUpContextMenu(menu, with: event, for: self) }
            return
        }
        defer { noteFocusRingMaskChanged() }
        window?.makeFirstResponder(self)
        let p = convert(event.locationInWindow, from: nil)
        guard p.y >= visibleRect.minY + ruler else {
            if p.x >= left {
                seeking = true
                player.scrub(true)
                seek(p)
                finishMotion(anchoredAt: p.x)
            }
            return
        }
        if inRoll(p) {
            focusedTrack = tools.expanded ?? focusedTrack
            if let (note, handle) = hit(p) {
                finishMotion(anchoredAt: p.x)
                beginDrag(note, handle: handle, event: event)
            } else if p.x >= left {
                let time = tick(p.x)
                let key = pitch(at: p.y)
                finishMotion(anchoredAt: p.x)
                if event.clickCount == 2 {
                    insert(tick: time, pitch: key, fine: event.modifierFlags.contains(.option))
                } else {
                    let adding = event.modifierFlags.contains(.shift)
                    marquee = Marquee(
                        start: convert(event.locationInWindow, from: nil),
                        previous: tools.selectedIDs, primary: tools.selection, adding: adding)
                    if !adding { changeSelection() }
                }
            }
        } else if let track = lanes.indices.first(where: { p.y >= y($0) && p.y < y($0) + trackHeight }) {
            toggleTrack(track, at: p)
        }
    }

    private func seek(_ point: NSPoint) {
        player.seek(song.map.seconds(Int(tick(max(left, point.x)).rounded())))
    }

    private func edgeSpeed(at x: Double) -> Double {
        let view = visibleRect
        let zone = min(44, (view.width - sidebar) / 4)
        guard zone > 0 else { return 0 }
        let fromLeft = x - (view.minX + sidebar)
        let fromRight = view.maxX - x
        let towardLeft = fromLeft < fromRight
        guard towardLeft ? view.minX > 0 : view.minX < bounds.width - viewport.width else { return 0 }
        // Ease in near the edge, then cap the speed outside the timeline.
        let depth = min(1.5, max(0, 1 - min(fromLeft, fromRight) / zone))
        return (towardLeft ? -600 : 600) * depth * depth
    }

    private func stopEdgeScroll() {
        guard edgeScroll != nil else { return }
        edgeScroll = nil
        updateFrameLink()
    }

    private func cancelDrag() {
        stopEdgeScroll()
        if let box = marquee {
            marquee = nil
            changeSelection(box.previous, primary: box.primary)
        }
        if drag != nil {
            drag = nil
            needsDisplay = true
        }
    }

    // The pointer stays in window space while the original grab point stays
    // in document space. Reconvert after every scroll, even with no mouse events.
    func advanceEdgeScroll(by elapsed: TimeInterval) {
        guard let edgeScroll else { return }
        let speed = edgeSpeed(at: convert(edgeScroll.windowPoint, from: nil).x)
        guard speed != 0, drag != nil || marquee != nil else {
            stopEdgeScroll()
            return
        }
        let origin = visibleRect.origin
        let target = origin.x + edgeScroll.remainder + speed * min(0.05, max(0, elapsed))
        scrollTo(x: target, y: origin.y)
        // Keep fractional movement at slow speeds even when AppKit rounds to pixels.
        self.edgeScroll?.remainder = target - visibleRect.minX
        if visibleRect.minX != origin.x {
            updateDrag(to: convert(edgeScroll.windowPoint, from: nil), modifiers: edgeScroll.modifiers)
        }
        if target <= 0 || target >= bounds.width - viewport.width { stopEdgeScroll() }
    }

    override func flagsChanged(with event: NSEvent) {
        guard let edgeScroll, drag != nil else { return super.flagsChanged(with: event) }
        self.edgeScroll?.modifiers = event.modifierFlags
        if !updateDrag(to: convert(edgeScroll.windowPoint, from: nil), modifiers: event.modifierFlags) {
            stopEdgeScroll()
        }
    }

    override func mouseDragged(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        if seeking {
            seek(p)
            return
        }
        let horizontal = updateDrag(to: p, modifiers: event.modifierFlags)
        guard horizontal, edgeSpeed(at: p.x) != 0 else {
            stopEdgeScroll()
            return
        }
        if edgeScroll == nil {
            edgeScroll = EdgeScroll(windowPoint: event.locationInWindow, modifiers: event.modifierFlags)
            updateFrameLink()
        } else {
            edgeScroll?.windowPoint = event.locationInWindow
            edgeScroll?.modifiers = event.modifierFlags
        }
    }

    @discardableResult
    private func updateDrag(to p: NSPoint, modifiers: NSEvent.ModifierFlags) -> Bool {
        if marquee != nil {
            updateMarquee(to: p)
            return true
        }
        guard var drag else { return false }
        let travel = p.x - drag.start.x
        var dy = drag.start.y - p.y
        // A small amount of pointer movement during a click can represent
        // dozens of MIDI ticks at overview zoom. Wait for an intentional drag.
        guard drag.moved || max(abs(travel), abs(dy)) >= 2 else { return false }
        drag.moved = true
        var horizontal = abs(travel) >= min(3, scale)
        if drag.handle == .body && modifiers.contains(.shift) {
            if abs(travel) < abs(dy) { horizontal = false } else { dy = 0 }
        }
        let delta = (min(visibleRect.maxX, max(left, p.x)) - drag.start.x) / scale
        let ticks: Int
        if !horizontal {
            ticks = 0
        } else if grid == 0 || modifiers.contains(.option) {
            ticks = Int(delta.rounded())
        } else if drag.handle == .body {
            // Snap the grabbed note's start, then move the whole selection by the same amount.
            let target = snappedTick(Double(drag.noteTick) + delta)
            ticks = Int(target.rounded()) - drag.noteTick
        } else {
            ticks = Int(((delta / step).rounded() * step).rounded())
        }
        let pitch = Int((dy / row).rounded())
        drag.preview = drag.original.adjusted(drag.handle, ticks: ticks, semitones: pitch, end: song.editEnd)
        self.drag = drag
        needsDisplay = true
        return horizontal
    }

    override func mouseUp(with event: NSEvent) {
        stopEdgeScroll()
        if seeking {
            seeking = false
            player.scrub(false)
        }
        if let box = marquee {
            if !box.rect.isEmpty {
                updateMarquee(to: convert(event.locationInWindow, from: nil))
                player.audition(tools.selectedNotes(in: song, edits: player.current?.edits))
            }
            marquee = nil
            needsDisplay = true
        }
        if let drag {
            self.drag = nil
            if drag.preview != drag.original {
                commit(drag.preview, followStart: false)
            } else if !drag.moved {
                let clicked = selection
                changeSelection(drag.click, primary: tools.selection)
                if let clicked, drag.click.contains(clicked.id) { player.audition([clicked]) }
            }
            needsDisplay = true
        }
    }

    private func commit(_ notes: [Note], selectAll: Bool = true, followStart: Bool = true) {
        guard let first = notes.first, player.song?.id == song.id else { return }
        let note = notes.first { $0.id == tools.selection } ?? first
        let keepViewport = selection.map { $0.id == note.id && $0.sameNotation(as: note) } ?? false
        finishMotion()
        defer {
            noteFocusRingMaskChanged()
            NSAccessibility.post(element: self, notification: .valueChanged)
        }
        player.editNotes(notes)
        guard player.song?.revision != song.revision else { return }
        changeSelection(selectAll ? Set(notes.map(\.id)) : [first.id], primary: note.id)
        if let revised = player.song { update(song: revised, position: player.position, zoom: zoom, grid: grid) }
        if keepViewport { return }
        if keyY(note.pitch) < rollY { topPitch = Double(note.pitch) }
        if keyY(note.pitch) + row > rollY + rollHeight {
            topPitch = clampPitch(Double(note.pitch) + floor(rollHeight / row) - 1)
        }
        if followStart { reveal(x(note.tick)) }
        needsDisplay = true
    }

    private func gridMeasure(at tick: Int) -> Measure {
        let bar = song.measures[song.bar(tick)]
        guard tick >= bar.end, song.editEnd == nil else { return bar }
        // The ruler extends beyond the last MIDI bar so notes can be dragged into empty measures.
        let length = max(1, song.ppq * 4 * bar.meter.count / bar.meter.unit)
        let start = bar.end + (tick - bar.end) / length * length
        return Measure(start: start, end: start + length, meter: bar.meter)
    }

    private func snappedTick(_ tick: Double, fine: Bool = false) -> Double {
        guard grid > 0, !fine else { return tick.rounded() }
        let bar = gridMeasure(at: Int(tick))
        let origin = Double(bar.start)
        let snapped = origin + ((tick - origin) / step).rounded() * step
        // The final grid interval can be shorter than a full step, as in 3/8 with quarter-note Snap.
        let end = Double(bar.end)
        return abs(end - tick) <= abs(snapped - tick) ? end : snapped
    }

    private var nextID: Int { player.current?.edits?.nextID ?? -1 }

    private func insert(tick: Double, pitch: Int, fine: Bool) {
        guard let i = tools.expanded else { return }
        let snapped = snappedTick(tick, fine: fine)
        let start = Int(snapped.rounded())
        let end = min(song.editEnd ?? Int.max, Int((snapped + (grid == 0 ? Double(song.ppq) : step)).rounded()))
        guard end > start else {
            NSSound.beep()
            return
        }
        let lane = lanes[i]
        let velocity =
            tools.preferences.fixedNoteVelocity.flatMap(UInt8.init(exactly:))
            ?? song.nearbyVelocity(at: start, line: lane.id) ?? 80
        let note = Note(
            tick: start, off: end, pitch: pitch, track: lane.track, channel: lane.channel, velocity: velocity,
            id: nextID, port: lane.port)
        let revision = song.revision
        commit([note])
        if song.revision != revision { player.audition([note]) }
    }

    func setVelocity(_ value: Int) {
        guard (1...127).contains(value) else { return }
        commit(
            selectedNotes.map { note in
                var result = note
                result.velocity = UInt8(value)
                return result
            })
    }

    func shiftVelocity(by delta: Int) {
        let notes = selectedNotes
        guard let low = notes.map(\.velocity).min(), let high = notes.map(\.velocity).max() else { return }
        let amount = min(127 - Int(high), max(1 - Int(low), delta))
        guard amount != 0 else { return }
        commit(
            notes.map { note in
                var result = note
                result.velocity = UInt8(Int(note.velocity) + amount)
                return result
            })
    }

    var canMatchVelocity: Bool {
        guard let note = selection else { return false }
        let excluded = tools.selectedIDs.count == 1 ? note.id : nil
        return song.nearbyVelocity(at: note.tick, line: note.line, excluding: excluded) != nil
    }

    @objc func matchVelocity() {
        commit(song.matchingVelocities(for: selectedNotes))
    }

    @objc func deleteSelection() {
        let notes = selectedNotes
        guard !notes.isEmpty, player.song?.id == song.id else { return }
        finishMotion()
        player.editNotes([], removing: notes)
        guard let revised = player.song, revised.revision != song.revision else { return }
        changeSelection()
        update(song: revised, position: player.position, zoom: zoom, grid: grid)
        NSAccessibility.post(element: self, notification: .layoutChanged)
        window?.makeFirstResponder(self)
    }

    override func selectAll(_ sender: Any?) {
        guard let index = tools.expanded else { return }
        finishMotion()
        let line = lanes[index].id
        let notes = song.notes.filter { $0.line == line }
        changeSelection(Set(notes.map(\.id)), primary: tools.selection ?? notes.first?.id)
    }

    private func accessibilityRect(_ rect: NSRect) -> NSRect {
        // Accessibility elements measure from the parent's lower left, while
        // the flipped piano roll measures down from its upper left.
        NSRect(x: rect.minX, y: bounds.maxY - rect.maxY, width: rect.width, height: rect.height)
    }

    override func accessibilityChildren() -> [Any]? {
        var children = [Any]()
        var visible = [Int: EditorElement]()
        for (index, lane) in lanes.enumerated() {
            let track = trackElements[index] ?? EditorElement()
            track.setAccessibilityParent(self)
            track.setAccessibilityRole(.disclosureTriangle)
            track.setAccessibilityEnabled(true)
            track.setAccessibilityValue(tools.expanded == index ? 1 : 0)
            track.setAccessibilityLabel(
                "\(lane.displayName(in: player.current)), \(lane.instrument), channel \(lane.channel + 1)")
            track.setAccessibilityExpanded(tools.expanded == index)
            track.setAccessibilityFrameInParentSpace(
                accessibilityRect(NSRect(x: visibleRect.minX, y: y(index), width: muteOffset, height: trackHeight)))
            track.press = { [weak self] in
                guard let self else { return }
                window?.makeFirstResponder(self)
                toggleTrack(index, at: visibleRect.origin)
            }
            trackElements[index] = track
            children.append(track)
            if let button = muteButtons[index] { children.append(button) }
            guard tools.expanded == index else { continue }
            let range = NSRect(x: left, y: rollY, width: max(0, visibleRect.maxX - left), height: rollHeight)
            let from = song.map.seconds(Int(tick(left)))
            let through = song.map.seconds(Int(ceil(tick(visibleRect.maxX))))
            song.visit(from: from, through: through) { note in
                guard note.line == lane.id else { return }
                let frame = noteRect(note).intersection(range).intersection(visibleRect)
                guard !frame.isEmpty else { return }
                let item = noteElements[note.id] ?? EditorElement()
                item.setAccessibilityParent(self)
                item.setAccessibilityRole(.button)
                item.setAccessibilityEnabled(true)
                let index = song.bar(note.tick)
                let beat = note.beat(in: song).formatted(.number.precision(.fractionLength(0...3)))
                item.setAccessibilityLabel(
                    "\(note.pitchName), bar \(index + 1), beat \(beat), duration \(note.durationLabel(in: song)), velocity \(note.velocity)"
                )
                item.setAccessibilitySelected(tools.selectedIDs.contains(note.id))
                item.setAccessibilityFrameInParentSpace(accessibilityRect(frame))
                item.press = { [weak self] in self?.select(note) }
                visible[note.id] = item
                children.append(item)
            }
        }
        noteElements = visible
        return NSAccessibility.unignoredChildren(from: children)
    }

    func adjustSelection(_ handle: Note.Handle = .body, steps: Int = 0, semitones: Int = 0, fine: Bool = false) {
        let ticks = steps * (fine ? 1 : Int(step.rounded()))
        commit(selectedNotes.adjusted(handle, ticks: ticks, semitones: semitones, end: song.editEnd))
    }

    @objc func previousNote() { selectNeighbor(backward: true) }
    @objc func nextNote() { selectNeighbor(backward: false) }

    private func selectNeighbor(backward: Bool) {
        guard let i = tools.expanded, !song.notes.isEmpty else { return }
        let count = song.notes.count
        var current = backward ? 0 : -1
        if let selected = selection {
            var index = song.notes.boundary { $0.tick >= selected.tick }
            while index < count && song.notes[index].tick == selected.tick {
                if song.notes[index].id == selected.id {
                    current = index
                    break
                }
                index += 1
            }
        }
        for _ in 0..<count {
            current = (current + (backward ? -1 : 1) + count) % count
            let next = song.notes[current]
            if next.line == lanes[i].id {
                select(next)
                return
            }
        }
    }

    private func select(_ note: Note) {
        finishMotion()
        window?.makeFirstResponder(self)
        changeSelection([note.id])
        reveal(x(note.tick))
        if keyY(note.pitch) < rollY || keyY(note.pitch) + row > rollY + rollHeight {
            topPitch = clampPitch(Double(note.pitch) + floor(rollHeight / row / 2))
        }
    }

    override func keyDown(with event: NSEvent) {
        let shift = event.modifierFlags.contains(.shift)
        guard event.modifierFlags.isDisjoint(with: [.command, .control]) else {
            super.keyDown(with: event)
            return
        }
        defer { noteFocusRingMaskChanged() }
        switch event.keyCode {
        case 53:
            if tools.choosingVelocity || tools.adjustingNote {
                tools.choosingVelocity = false
                tools.adjustingNote = false
            } else if marquee != nil || drag != nil {
                cancelDrag()
            } else if hasSelection {
                changeSelection()
            } else if let i = tools.expanded {
                toggleTrack(i, at: visibleRect.origin)
            } else {
                player.editing = false
                window?.toolbar?.validateVisibleItems()
            }
            needsDisplay = true
        case 51, 117: deleteSelection()
        case 36, 76:
            toggleTrack(focusedTrack, at: visibleRect.origin)
        case 123...126:
            let direction = event.keyCode == 123 || event.keyCode == 125 ? -1 : 1
            if !hasSelection, event.keyCode >= 125 {
                finishMotion()
                focusedTrack = min(lanes.count - 1, max(0, focusedTrack - direction))
                let top = y(focusedTrack)
                if top < visibleRect.minY + ruler || top + trackHeight > visibleRect.maxY {
                    scrollTo(x: visibleRect.minX, y: top - ruler)
                }
            } else if !hasSelection {
                super.keyDown(with: event)
            } else if event.keyCode <= 124 {
                adjustSelection(shift ? .right : .body, steps: direction, fine: event.modifierFlags.contains(.option))
            } else {
                adjustSelection(semitones: direction * (shift ? 12 : 1))
            }
        default:
            switch event.charactersIgnoringModifiers?.lowercased() {
            case "m" where !event.isARepeat: toggleMute(focusedTrack)
            case "n" where tools.expanded != nil: insertAtCursor()
            case "[": previousNote()
            case "]": nextNote()
            default: super.keyDown(with: event)
            }
        }
    }

}

// MARK: - Note and track commands

extension NoteCanvas {
    /// Capture the musical position before expanding a track changes the zoom.
    private struct Target {
        let lane: Int
        let point: NSPoint
        let tick: Double?
        let pitch: Int?
        let fine: Bool

        init(lane: Int, point: NSPoint, tick: Double? = nil, pitch: Int? = nil, fine: Bool = false) {
            self.lane = lane
            self.point = point
            self.tick = tick
            self.pitch = pitch
            self.fine = fine
        }
    }

    private func target(_ sender: Any?) -> Target {
        if let context = (sender as? NSMenuItem)?.representedObject as? Target { return context }
        return Target(lane: hasSelection ? tools.expanded ?? focusedTrack : focusedTrack, point: visibleRect.origin)
    }

    private func open(_ target: Target) {
        window?.makeFirstResponder(self)
        focusedTrack = target.lane
        if tools.expanded != target.lane { toggleTrack(target.lane, at: target.point) }
        finishMotion()
    }

    private var cursorTick: Double { song.map.tick(player.time()) }

    @objc func toggleFocusedTrack(_ sender: Any?) {
        let target = target(sender)
        toggleTrack(target.lane, at: target.point)
    }

    @objc private func renameTrack(_ sender: NSMenuItem) {
        let lane = lanes[target(sender).lane]
        tools.renamingTrack = Naming(title: "Rename Track", name: lane.displayName(in: player.current), kind: .track) {
            [weak self] name in
            guard let self, player.song?.id == song.id else { return }
            player.renameTrack(lane, to: name)
        }
    }

    @objc func selectFirstNote(_ sender: Any?) {
        let target = target(sender)
        guard let first = song.notes.first(where: { $0.line == lanes[target.lane].id }) else { return }
        open(target)
        select(first)
    }

    @objc func insertAtCursor(_ sender: Any? = nil) {
        let target = target(sender)
        open(target)
        let pitch = target.pitch ?? selection?.pitch ?? pitch(at: rollY + rollHeight / 2)
        insert(tick: target.tick ?? cursorTick, pitch: pitch, fine: target.fine)
    }

    @objc func adjustNote() { tools.adjustingNote = hasSelection }
    @objc func newNoteVelocity() { tools.choosingVelocity = true }

    private func splitPoint(_ sender: Any?) -> Int? {
        guard tools.selectedIDs.count == 1, let note = selection, note.off - note.tick >= 2 else { return nil }
        if let clicked = target(sender).tick {
            return max(note.tick + 1, min(note.off - 1, Int(clicked.rounded())))
        }
        let point = Int(cursorTick.rounded())
        return point > note.tick && point < note.off ? point : nil
    }

    @objc func splitNote(_ sender: Any?) {
        guard let point = splitPoint(sender), let pair = selection?.split(at: point, nextID: nextID) else { return }
        commit([pair.left, pair.right], selectAll: false)
    }

    private func copyNotes(_ notes: [Note]) -> Bool {
        guard !notes.isEmpty else { return false }
        guard clipboard.write(NoteClip(notes, ppq: song.ppq)) else {
            player.message = "The notes couldn’t be copied to the clipboard."
            return false
        }
        return true
    }

    @objc(copy:) func copySelection(_ sender: Any?) {
        _ = copyNotes(selectedNotes)
    }

    @objc(cut:) func cutSelection(_ sender: Any?) {
        if copyNotes(selectedNotes) { deleteSelection() }
    }

    @objc func copyTrackNotes(_ sender: Any?) {
        let line = lanes[target(sender).lane].id
        _ = copyNotes(song.notes.filter { $0.line == line })
    }

    @objc(paste:) func pasteNotes(_ sender: Any?) {
        guard clipboard.canPaste else { return }
        let target = target(sender)
        let start = Int(snappedTick(target.tick ?? cursorTick, fine: target.fine).rounded())
        do {
            let notes = try clipboard.read().notes(at: start, in: song, lane: lanes[target.lane], firstID: nextID)
            open(target)
            commit(notes)
        } catch { player.message = error.localizedDescription }
    }

    @objc func duplicateNote() {
        let notes = selectedNotes
        guard let end = notes.map(\.off).max(), let index = tools.expanded else { return }
        do {
            let copies = try NoteClip(notes, ppq: song.ppq).notes(
                at: end, in: song, lane: lanes[index], firstID: nextID)
            commit(copies)
        } catch { player.message = error.localizedDescription }
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        guard !lanes.isEmpty, player.song?.id == song.id else { return false }
        switch item.action {
        case #selector(copySelection(_:)), #selector(cutSelection(_:)): return hasSelection
        case #selector(deleteSelection):
            item.title = tools.selectedIDs.count > 1 ? "Delete Notes" : "Delete Note"
            return hasSelection
        case #selector(adjustNote):
            item.title = tools.selectedIDs.count > 1 ? "Adjust Notes…" : "Adjust Note…"
            return hasSelection
        case #selector(pasteNotes(_:)): return clipboard.canPaste
        case #selector(matchVelocity): return canMatchVelocity
        case #selector(splitNote(_:)): return splitPoint(item) != nil
        case #selector(selectAll(_:)):
            guard let index = tools.expanded else { return false }
            return lanes[index].start != Int.max
        case #selector(duplicateNote):
            item.title = tools.selectedIDs.count > 1 ? "Duplicate Notes" : "Duplicate Note"
            guard let limit = song.editEnd else { return hasSelection }
            let notes = selectedNotes
            guard let first = notes.first, let end = notes.map(\.off).max() else { return false }
            return end - first.tick <= limit - end
        case #selector(selectFirstNote(_:)), #selector(copyTrackNotes(_:)):
            return lanes[target(item).lane].start != Int.max
        case #selector(toggleFocusedTrack(_:)):
            item.title = tools.expanded == target(item).lane ? "Collapse Track" : "Expand Track"
            return true
        case #selector(renameTrack(_:)): return player.current?.id == song.id
        case #selector(insertAtCursor(_:)):
            let destination = target(item)
            let time = snappedTick(destination.tick ?? cursorTick, fine: destination.fine)
            return Int(time.rounded()) < (song.editEnd ?? Int.max)
        case #selector(newNoteVelocity): return true
        default: return tools.expanded != nil
        }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let point = convert(event.locationInWindow, from: nil)
        guard point.y >= visibleRect.minY + ruler else { return nil }
        let roll = inRoll(point)
        let row = lanes.indices.first { point.y >= y($0) && point.y < y($0) + trackHeight }
        guard let index = roll ? tools.expanded : row else { return nil }
        let note = hit(point)?.0
        window?.makeFirstResponder(self)
        focusedTrack = index
        if let note {
            changeSelection(tools.selectedIDs.contains(note.id) ? tools.selectedIDs : [note.id], primary: note.id)
        } else {
            changeSelection()
        }
        let here = point.x >= left
        let time = here ? tick(point.x) : nil
        let key = roll ? pitch(at: point.y) : nil
        finishMotion(anchoredAt: here ? point.x : nil)
        let target = Target(
            lane: index, point: convert(event.locationInWindow, from: nil), tick: time,
            pitch: key, fine: event.modifierFlags.contains(.option))
        let menu = NSMenu()
        func add(_ title: String, _ action: Selector) {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
            item.target = self
            item.representedObject = target
            if validateMenuItem(item) || action == #selector(pasteNotes(_:)) {
                menu.addItem(item)
            }
        }
        if note != nil {
            add("Adjust Note…", #selector(adjustNote))
            add("Match Nearby Velocity", #selector(matchVelocity))
            add("Split Here", #selector(splitNote(_:)))
            add("Duplicate Note", #selector(duplicateNote))
            menu.addItem(.separator())
            add("Cut", #selector(cutSelection(_:)))
            add("Copy", #selector(copySelection(_:)))
            add("Paste Here", #selector(pasteNotes(_:)))
            menu.addItem(.separator())
            add("Delete Note", #selector(deleteSelection))
        } else {
            add("Expand Track", #selector(toggleFocusedTrack(_:)))
            add("Rename…", #selector(renameTrack(_:)))
            add("Select First Note", #selector(selectFirstNote(_:)))
            if tools.expanded == index { add("Select All Notes", #selector(selectAll(_:))) }
            menu.addItem(.separator())
            add(here ? "Add Note Here" : "Add Note at Playhead", #selector(insertAtCursor(_:)))
            add("Copy Track Notes", #selector(copyTrackNotes(_:)))
            add(here ? "Paste Here" : "Paste at Playhead", #selector(pasteNotes(_:)))
            menu.addItem(.separator())
            add("New Note Velocity…", #selector(newNoteVelocity))
        }
        return menu
    }
}

extension NoteCanvas {
    private static let background = NSColor.textBackgroundColor
    private static let panel = NSColor.windowBackgroundColor
    private static let ink = NSColor.labelColor
    private static let muted = NSColor.secondaryLabelColor
    private static let rule = NSColor.separatorColor
    private static let palette: [NSColor] = [
        .systemBlue, .systemPink, .systemTeal, .systemOrange, .systemPurple, .systemGreen, .systemIndigo, .systemBrown,
    ]

    private var highContrast: Bool {
        effectiveAppearance.name == .accessibilityHighContrastAqua
            || effectiveAppearance.name == .accessibilityHighContrastDarkAqua
            || NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
    }

    private func color(_ index: Int) -> NSColor { Self.palette[index % Self.palette.count] }

    private func overviewColor(_ index: Int) -> NSColor {
        song.mutedLines.contains(lanes[index].id) ? .systemGray : color(index)
    }

    private func fill(_ rect: NSRect, _ color: NSColor, radius: Double = 0) {
        color.setFill()
        if radius > 0 {
            NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).fill()
        } else {
            rect.fill(using: .sourceOver)
        }
    }

    private func text(
        _ value: String, x: Double, y: Double, width: Double, size: Double,
        color: NSColor = ink, weight: NSFont.Weight = .medium
    ) {
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingTail
        let font = NSFont.systemFont(ofSize: size, weight: weight)
        let h = ceil(font.ascender - font.descender)
        (value as NSString).draw(
            in: NSRect(x: x, y: floor(y - h / 2), width: width, height: h + 2),
            withAttributes: [.font: font, .foregroundColor: color, .paragraphStyle: style])
    }

    private func clipped(_ rect: NSRect, _ draw: () -> Void) {
        guard !rect.isEmpty else { return }
        NSGraphicsContext.saveGraphicsState()
        NSBezierPath(rect: rect).addClip()
        draw()
        NSGraphicsContext.restoreGraphicsState()
    }

    private func drawTimeline(_ dirty: NSRect) {
        guard !dirty.isEmpty else { return }
        let view = visibleRect
        let top = view.minY + ruler
        let body = NSRect(x: view.minX, y: top, width: view.width, height: max(0, view.height - ruler))
        let music = NSRect(x: left, y: top, width: max(0, view.width - sidebar), height: body.height)
        let rolls = Dictionary(
            uniqueKeysWithValues: geometry.rolls.map { index, keys in
                (index, NSRect(x: view.minX, y: y(index) + trackHeight, width: view.width, height: keys.height))
            })
        let header = NSRect(x: view.minX, y: view.minY, width: view.width, height: ruler)
        fill(dirty, Self.background)
        fill(header, Self.panel)
        fill(NSRect(x: view.minX, y: top, width: sidebar, height: body.height), Self.panel)
        clipped(body.intersection(dirty)) {
            for (i, roll) in rolls {
                clipped(roll.intersection(body)) { drawKeyboard(i, roll) }
            }
            for (i, lane) in lanes.enumerated() {
                let frame = NSRect(x: view.minX, y: y(i), width: view.width, height: trackHeight)
                guard frame.intersects(dirty) else { continue }
                let disclosure = geometry.rolls[i]?.disclosure ?? 0
                let tint = overviewColor(i)
                if disclosure > 0 { fill(frame, tint.withAlphaComponent(0.12 * disclosure)) }
                if frame.minX + sidebar > dirty.minX { drawLabel(i, lane, frame, disclosure) }
                fill(NSRect(x: frame.minX, y: frame.maxY - 1, width: frame.width, height: 1), Self.rule)
                if lane.end > lane.start {
                    clipped(music) {
                        let region = NSRect(
                            x: x(lane.start), y: frame.minY + 7, width: max(4, x(lane.end) - x(lane.start)),
                            height: trackHeight - 14)
                        fill(region, tint.withAlphaComponent(0.14 + disclosure * 0.08), radius: 6)
                        fill(
                            NSRect(x: region.minX + 3, y: region.minY, width: max(0, region.width - 6), height: 2),
                            tint.withAlphaComponent(0.65))
                    }
                }
            }
        }
        let timeline = NSRect(x: left, y: view.minY, width: music.width, height: view.height)
        clipped(timeline.intersection(dirty)) {
            drawRuler(timeline, rolls: rolls)
            clipped(music.intersection(dirty)) { drawNotes(music, rolls: rolls, dirty: dirty) }
            if let box = marquee, !box.rect.isEmpty, let i = tools.expanded, let roll = rolls[i] {
                clipped(roll.intersection(music)) {
                    let accent = NSColor.controlAccentColor
                    fill(box.rect, accent.withAlphaComponent(highContrast ? 0.24 : 0.12))
                    accent.setStroke()
                    let outline = NSBezierPath(rect: box.rect)
                    outline.lineWidth = highContrast ? 2 : 1
                    outline.stroke()
                }
            }
            drawCursor(view)
        }
        let count = lanes.count == 1 ? "1 track" : "\(lanes.count) tracks"
        text(
            count, x: view.minX + 16, y: header.midY, width: sidebar - 20, size: 12, color: Self.muted,
            weight: .semibold)
        fill(NSRect(x: left - 1, y: view.minY, width: 1, height: view.height), Self.rule)
        fill(NSRect(x: view.minX, y: top - 1, width: view.width, height: 1), Self.rule)
    }

    private func drawLabel(_ index: Int, _ lane: EditorTrack, _ frame: NSRect, _ progress: Double) {
        let x = frame.minX
        let mid = frame.midY
        let tint = color(index)
        let badge = NSRect(x: x + 22, y: mid - 14, width: 28, height: 28)
        fill(badge, tint.withAlphaComponent(0.16), radius: 8)
        let name = lane.instrument.lowercased()
        let symbol =
            name.contains("piano")
            ? "pianokeys"
            : name.contains("guitar") || name.contains("bass")
                ? "guitars" : lane.channel == 9 ? "waveform" : "music.note"
        let config = NSImage.SymbolConfiguration(paletteColors: [tint])
        if let icon = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?.withSymbolConfiguration(config)
        {
            let scale = 17 / max(icon.size.width, icon.size.height)
            let size = NSSize(width: icon.size.width * scale, height: icon.size.height * scale)
            let center = NSPoint(x: badge.midX - size.width / 2, y: mid - size.height / 2)
            icon.draw(
                in: NSRect(origin: center, size: size), from: .zero, operation: .sourceOver, fraction: 1,
                respectFlipped: true, hints: nil)
        }
        let label = badge.maxX + 8
        let width = x + muteOffset - 6 - label
        text(lane.displayName(in: player.current), x: label, y: mid - 9, width: width, size: 13, weight: .semibold)
        text(lane.instrument, x: label, y: mid + 9, width: width, size: 11, color: Self.muted)
        let disclosure = NSImage.SymbolConfiguration(pointSize: 10, weight: .semibold)
            .applying(.init(paletteColors: [Self.muted]))
        if let icon = NSImage(systemSymbolName: "chevron.right", accessibilityDescription: nil)?
            .withSymbolConfiguration(
                disclosure)
        {
            NSGraphicsContext.saveGraphicsState()
            let transform = NSAffineTransform()
            transform.translateX(by: x + 11, yBy: mid)
            transform.rotate(byDegrees: 90 * progress)
            transform.concat()
            let origin = NSPoint(x: -icon.size.width / 2, y: -icon.size.height / 2)
            icon.draw(
                in: NSRect(origin: origin, size: icon.size), from: .zero, operation: .sourceOver, fraction: 1,
                respectFlipped: true, hints: nil)
            NSGraphicsContext.restoreGraphicsState()
        }
    }

    private func drawKeyboard(_ index: Int, _ roll: NSRect) {
        guard let keys = geometry.rolls[index] else { return }
        let row = keys.row
        fill(roll, Self.background)
        let origin = roll.minX
        var highlighted = Set<Int>()
        if index == tools.expanded {
            highlighted = drag.map { Set($0.preview.map(\.pitch)) } ?? selectedPitches
            highlighted.formUnion(playbackPitches)
        }
        let white = NSColor(white: 0.91, alpha: 1)
        let black = NSColor(white: 0.13, alpha: 1)
        let blackWidth = sidebar * 0.64
        fill(NSRect(x: origin, y: roll.minY, width: sidebar, height: roll.height), white)
        // White keys meet halfway behind each black key. Paint them first so the rounded ends stay visible.
        for pitch in 0...127 where !PianoLayout.black(pitch) {
            let y = roll.minY + keys.keyOffset(pitch)
            let top = PianoLayout.black(pitch + 1) ? y - row / 2 : y
            let blackBelow = PianoLayout.black(pitch - 1)
            let bottom = blackBelow ? y + row * 1.5 : y + row
            guard bottom >= roll.minY, top <= roll.maxY else { continue }
            if highlighted.contains(pitch) {
                fill(NSRect(x: origin, y: top, width: sidebar, height: bottom - top), color(index))
            }
            let inset = blackBelow ? blackWidth - 3 : 0
            fill(
                NSRect(x: origin + inset, y: bottom - 1, width: sidebar - inset, height: 1),
                NSColor(white: 0.57, alpha: 1))
            if pitch.isMultiple(of: 12) {
                text(
                    "C\(pitch / 12 - 1)", x: left - 30, y: (top + bottom) / 2, width: 30, size: 11, color: black,
                    weight: .semibold)
            }
        }
        for pitch in 0...127 {
            let y = roll.minY + keys.keyOffset(pitch)
            guard y + row >= roll.minY, y <= roll.maxY else { continue }
            let sharp = PianoLayout.black(pitch)
            let isHighlighted = highlighted.contains(pitch)
            let line = NSRect(x: left, y: y, width: roll.width - sidebar, height: row)
            if sharp { fill(line, Self.ink.withAlphaComponent(highContrast ? 0.16 : 0.065)) }
            if isHighlighted { fill(line, color(index).withAlphaComponent(0.14)) }
            let c = pitch.isMultiple(of: 12)
            fill(
                NSRect(x: left, y: y + row - 1, width: line.width, height: 1),
                c ? Self.rule : Self.ink.withAlphaComponent(highContrast ? 0.18 : 0.06))
            if sharp {
                let key = NSRect(x: origin - 3, y: y + 0.5, width: blackWidth, height: row - 1)
                // Retain the half-point gap when neighboring keys share the highlight color.
                if isHighlighted { fill(key.insetBy(dx: -0.5, dy: -0.5), white, radius: 3.5) }
                fill(key, isHighlighted ? color(index) : black, radius: 3)
            }
        }
        let height = roll.height * roll.height / (128 * row)
        let offset = (127 - keys.topPitch) / 128 * roll.height
        fill(NSRect(x: origin + 3, y: roll.minY + offset, width: 4, height: height), NSColor.systemGray, radius: 2)
    }

    private func drawRuler(_ rect: NSRect, rolls: [Int: NSRect]) {
        let first = Int(tick(rect.minX))
        let last = Int(ceil(tick(rect.maxX)))
        let top = rect.minY + ruler
        var i = max(0, song.bar(first))
        var bar = song.measures[i]
        var labelEnd = rect.minX - 4
        while bar.start <= last {
            let a = x(bar.start).rounded()
            fill(
                NSRect(x: a, y: top - 9, width: 1, height: rect.height),
                Self.ink.withAlphaComponent(highContrast ? 0.45 : 0.24))
            if a >= labelEnd {
                let label = String(i + 1)
                text(label, x: a + 10, y: rect.minY + 13, width: 70, size: 11, weight: .semibold)
                labelEnd = a + 18 + Double(label.count) * 7
            }
            let beat = bar.meter.beat(song.ppq)
            for t in stride(from: bar.start + beat, to: bar.end, by: beat) where Double(beat) * scale >= 7 {
                fill(NSRect(x: x(t).rounded(), y: top - 5, width: 1, height: rect.height), Self.rule)
            }
            for roll in rolls.values where grid > 0 && step * scale >= 5 {
                clipped(roll.intersection(NSRect(x: left, y: top, width: rect.width, height: rect.height))) {
                    for t in stride(from: Double(bar.start) + step, to: Double(bar.end), by: step) {
                        let tick = Int(t.rounded())
                        if (tick - bar.start) % beat != 0 {
                            fill(
                                NSRect(x: x(tick).rounded(), y: roll.minY, width: 1, height: roll.height),
                                Self.ink.withAlphaComponent(highContrast ? 0.15 : 0.06))
                        }
                    }
                }
            }
            i += 1
            if i < song.measures.count {
                bar = song.measures[i]
            } else if song.editEnd == nil {
                bar = gridMeasure(at: bar.end)
            } else {
                let end = x(bar.end)
                if end < rect.maxX {
                    fill(
                        NSRect(x: end, y: top, width: rect.maxX - end, height: rect.height),
                        Self.ink.withAlphaComponent(0.15))
                }
                break
            }
        }
    }

    private func drawNotes(_ rect: NSRect, rolls: [Int: NSRect], dirty: NSRect) {
        let first = Int(tick(max(rect.minX, dirty.minX) - 5))
        let last = Int(ceil(tick(min(rect.maxX, dirty.maxX))))
        let ids = tools.selectedIDs
        var selected = [Note]()
        song.visit(from: song.map.seconds(first), through: song.map.seconds(last)) { note in
            guard let i = laneIndex[note.line] else { return }
            let lane = lanes[i]
            let h = max(2, min(5, (trackHeight - 34) / Double(lane.high - lane.low + 1)))
            let middle = Double(lane.low + lane.high) / 2
            let pos =
                y(i) + trackHeight / 2 + (middle - Double(note.pitch))
                * min(h + 1, (trackHeight - 38) / Double(max(1, lane.high - lane.low)))
            let block = NSRect(
                x: x(note.tick), y: pos.rounded(), width: max(1.5, x(note.off) - x(note.tick) - 1), height: h)
            if block.intersects(dirty) { fill(block, overviewColor(i), radius: 1) }
            guard let roll = rolls[i], let keys = geometry.rolls[i] else { return }
            if ids.contains(note.id) {
                if drag == nil { selected.append(note) }
            } else {
                let frame = noteRect(note, keys: keys, top: roll.minY)
                if frame.intersects(roll) {
                    clipped(roll) { drawNote(note, at: frame, color(i), selected: false) }
                }
            }
        }
        if let i = tools.expanded, let roll = rolls[i] {
            clipped(roll.intersection(dirty)) {
                for note in drag?.preview ?? selected {
                    let frame = noteRect(note)
                    if frame.intersects(roll) && frame.intersects(dirty) {
                        drawNote(note, at: frame, color(i), selected: true)
                    }
                }
            }
        }
    }

    private func drawNote(_ note: Note, at rect: NSRect, _ tint: NSColor, selected: Bool) {
        let border = selected ? 2.0 : 1.0
        let base = tint.blended(withFraction: highContrast ? 0.7 : 0.48, of: Self.background) ?? Self.background
        fill(rect, selected || highContrast ? Self.ink : tint, radius: 4)
        if rect.width > border * 2 {
            fill(rect.insetBy(dx: border, dy: border), base, radius: 3)
        }
        if selected, rect.width > 7 {
            if rect.width > 15 {
                for x in [rect.minX + 3, rect.maxX - 4] {
                    fill(NSRect(x: x, y: rect.minY + 4, width: 1, height: rect.height - 8), Self.ink)
                }
            }
        }
        if rect.width >= 37 {
            text(
                note.pitchName, x: rect.minX + 7, y: rect.midY, width: rect.width - 12, size: 11, color: Self.ink,
                weight: .semibold)
        }
    }

    private func drawCursor(_ view: NSRect) {
        let x = playhead.rounded()
        let y = view.minY
        fill(NSRect(x: x, y: y + 12, width: 1.5, height: view.height), NSColor.systemOrange)
        let path = NSBezierPath()
        path.move(to: NSPoint(x: x - 6, y: y + 2))
        path.line(to: NSPoint(x: x + 7, y: y + 2))
        path.line(to: NSPoint(x: x + 7, y: y + 13))
        path.line(to: NSPoint(x: x + 0.5, y: y + 20))
        path.line(to: NSPoint(x: x - 6, y: y + 13))
        path.close()
        NSColor.systemOrange.setFill()
        path.fill()
    }
}

private final class EditorElement: NSAccessibilityElement {
    var press: (() -> Void)?
    override func accessibilityPerformPress() -> Bool {
        guard let press else { return false }
        press()
        return true
    }
}
