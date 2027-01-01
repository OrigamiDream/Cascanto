import AppKit
import Testing

@testable import Cascanto

private final class TestPinch: NSMagnificationGestureRecognizer {
    var phase: NSGestureRecognizer.State = .possible
    var point = NSPoint.zero
    override var state: NSGestureRecognizer.State {
        get { phase }
        set { phase = newValue }
    }
    override func location(in view: NSView?) -> NSPoint { point }
}

extension NoteCanvas {
    fileprivate func editorElements() throws -> [NSAccessibilityElement] {
        try #require(accessibilityChildren()).compactMap { $0 as? NSAccessibilityElement }
    }

    fileprivate func dragNote(
        _ index: Int, _ handle: Note.Handle = .body, dx: Double, dy: Double = 0, flags: NSEvent.ModifierFlags = []
    ) throws {
        let window = try #require(window)
        let notes = try editorElements().filter { $0.accessibilityRole() == .button }
        try #require(notes.indices.contains(index))
        let rect = window.convertFromScreen(notes[index].accessibilityFrame())
        let x =
            switch handle {
            case .body: rect.midX
            case .left: rect.minX + 2
            case .right: rect.maxX - 2
            }
        let start = NSPoint(x: x, y: rect.midY)
        let end = NSPoint(x: start.x + dx, y: start.y + dy)
        func event(_ type: NSEvent.EventType, _ point: NSPoint) throws -> NSEvent {
            try #require(
                NSEvent.mouseEvent(
                    with: type, location: point, modifierFlags: flags, timestamp: 0,
                    windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        }
        mouseDown(with: try event(.leftMouseDown, start))
        mouseDragged(with: try event(.leftMouseDragged, end))
        mouseUp(with: try event(.leftMouseUp, end))
    }
}

@MainActor struct NoteCanvasTests {
    @Test func muteButtonsFollowTheSidebarWithoutChangingTheOpenTrackOrSelection() throws {
        _ = NSApplication.shared
        let events: [UInt8] = [0, 0x90, 60, 88, 96, 0x80, 60, 0, 0, 255, 47, 0]
        let source = SongFile(name: "Tracks", data: Data(smf(Array(repeating: events, count: 12), ppq: 24)))
        let player = Player(output: TestOutput())
        let song = try SongDecoder().decode(source)
        player.project = Project(files: [source])
        player.song = song
        player.editing = true
        let tools = EditorTools()
        let canvas = NoteCanvas(player: player, song: song, tools: tools)
        canvas.reduceMotion = true
        let frame = NSRect(x: 0, y: 0, width: 420, height: 500)
        let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        let controller = StudioWindow(window: window)
        defer { controller.close() }
        let scroll = EditorScrollView(frame: frame)
        window.contentView = scroll
        scroll.documentView = canvas
        canvas.fit(to: scroll.contentSize)
        func button(_ index: Int) throws -> NSButton {
            try #require(canvas.subviews.compactMap { $0 as? NSButton }.first { $0.tag == index })
        }
        let second = try button(1)
        let x = second.frame.midX
        let control = try #require(
            canvas.accessibilityChildren()?.compactMap { $0 as? NSAccessibilityProtocol }
                .first { $0.accessibilityRole() == .checkBox && $0.accessibilityLabel()?.contains("Track 2") == true })
        #expect(control.accessibilityValue() as? Int == 0)
        _ = control.accessibilityPerformPress()
        #expect(control.accessibilityValue() as? Int == 1)
        #expect(player.current?.mutedLines == [song.notes[1].line] && tools.expanded == nil)
        #expect(second.toolTip == "Unmute Track 2")
        canvas.selectFirstNote(nil)
        let selection = tools.selection
        try #require(selection != nil && tools.expanded == 0)
        canvas.scroll(NSPoint(x: 80, y: 0))
        let first = try button(0)
        #expect(canvas.visibleRect.minX > 0 && first.frame.midX - canvas.visibleRect.minX == x)
        let center = NSPoint(x: first.frame.midX, y: first.frame.midY)
        #expect(scroll.contentView.hitTest(canvas.convert(center, to: scroll)) === first)
        first.performClick(nil)
        #expect(player.current?.mutedLines == [song.notes[0].line, song.notes[1].line])
        #expect(tools.expanded == 0 && tools.selection == selection)
        let key = try #require(
            NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                windowNumber: window.windowNumber, context: nil, characters: "m",
                charactersIgnoringModifiers: "m", isARepeat: false, keyCode: 46))
        canvas.keyDown(with: key)
        #expect(first.state == .off && player.current?.mutedLines == [song.notes[1].line])
        canvas.scroll(NSPoint(x: 80, y: canvas.bounds.height - canvas.visibleRect.height))
        #expect(first.superview == nil)
        #expect(try button(11).state == .off)
        canvas.scroll(.zero)
        #expect(try button(1).state == .on)
        player.restore(Project(files: [source]))
        canvas.update(song: try #require(player.song), position: 0, zoom: tools.zoom, grid: tools.grid)
        #expect(try button(1).state == .off)
        #expect(tools.expanded == 0 && tools.selection == selection)
    }

    @Test func selectedWhiteKeyFillsTheSpaceBehindBothBlackKeys() throws {
        _ = NSApplication.shared
        let events: [UInt8] = [
            0, 0x90, 62, 88, 96, 0x80, 62, 0, 0, 0x90, 61, 88, 96, 0x80, 61, 0,
            0, 0x90, 63, 88, 96, 0x80, 63, 0, 0, 255, 47, 0,
        ]
        let song = try SongDecoder().decode(SongFile(name: "D4", data: Data(smf([events]))))
        let output = TestOutput()
        let player = Player(output: output)
        player.song = song
        player.editing = true
        let tools = EditorTools()
        let canvas = NoteCanvas(player: player, song: song, tools: tools)
        let frame = NSRect(x: 0, y: 0, width: 480, height: 322)
        let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        let controller = StudioWindow(window: window)
        defer { controller.close() }
        let scroll = NSScrollView(frame: frame)
        window.contentView = scroll
        scroll.documentView = canvas
        canvas.fit(to: scroll.contentSize)
        canvas.selectFirstNote(nil)

        let bitmap = try #require(canvas.bitmapImageRepForCachingDisplay(in: frame))
        canvas.cacheDisplay(in: frame, to: bitmap)
        let scale = bitmap.pixelsWide / Int(frame.width)
        func pixel(_ x: Int, _ y: Int) -> NSColor? {
            bitmap.colorAt(x: x * scale, y: y * scale)
        }

        // D4 is the sixth 22-point row below the ruler and track header.
        let center = 32 + 70 + 5 * 22 + 11
        let selection = try #require(pixel(80, center))
        for direction in [-1, 1] {
            let inside = center + direction * 16
            #expect(pixel(140, inside) == selection)
            #expect(pixel(80, inside) != selection)
            #expect(pixel(140, center + direction * 28) != selection)
        }

        // Click C♯ during D playback. Both keys light up, but only C♯ is selected and auditioned.
        let selectedRow = try #require(pixel(340, center))
        canvas.update(song: song, position: 0, zoom: tools.zoom, grid: tools.grid, playbackStart: 0)
        let children = try canvas.editorElements()
        let notes = children.filter { $0.accessibilityRole() == .button }
        try #require(notes.count == 3)
        let sharp = window.convertFromScreen(notes[1].accessibilityFrame())
        func click(_ type: NSEvent.EventType) throws -> NSEvent {
            try #require(
                NSEvent.mouseEvent(
                    with: type, location: NSPoint(x: sharp.midX, y: sharp.midY), modifierFlags: [],
                    timestamp: 0, windowNumber: window.windowNumber, context: nil,
                    eventNumber: 0, clickCount: 1, pressure: 1))
        }
        canvas.mouseDown(with: try click(.leftMouseDown))
        canvas.mouseUp(with: try click(.leftMouseUp))
        canvas.cacheDisplay(in: frame, to: bitmap)
        #expect(pixel(140, center - 16) == selection && pixel(140, center + 16) == selection)
        #expect(pixel(80, center - 16) != selection && pixel(80, center + 16) == selection)
        #expect(pixel(80, center + 11) != selection)
        #expect(pixel(340, center) == selectedRow)

        canvas.update(song: song, position: 0, zoom: tools.zoom, grid: tools.grid)
        canvas.cacheDisplay(in: frame, to: bitmap)
        #expect(pixel(140, center + 16) != selection && pixel(80, center + 16) == selection)
        #expect(pixel(340, center) != selectedRow)
        #expect(tools.selectedIDs == [song.notes[1].id])
        #expect(output.auditions == [[song.notes[1]]])

        // A selected black key still needs a visible edge against the same color.
        canvas.selectAll(nil)
        canvas.cacheDisplay(in: frame, to: bitmap)
        #expect(pixel(80, center + 16) == selection)
        #expect(pixel(80, center + 11) != selection)
    }

    @Test func trackTransitionsKeepRollsAttachedToTheirHeadersAndCanReverse() throws {
        let overview = EditorLayout(zoom: 40, trackHeight: 90)
        let high = EditorLayout.Roll(height: 420, row: 22, topPitch: 84)
        let low = EditorLayout.Roll(height: 420, row: 20, topPitch: 48)
        let first = EditorLayout(zoom: 88, trackHeight: 70, rolls: [0: high])
        let second = EditorLayout(zoom: 88, trackHeight: 70, rolls: [1: low])
        let opening = overview.interpolated(to: first, progress: 0.5)
        #expect(opening.zoom == 64 && opening.trackHeight == 80)
        #expect(opening.offset(of: 1) == 80 + 210)
        let switching = first.interpolated(to: second, progress: 0.25)
        #expect(switching.offset(of: 1) == 70 + 315)
        #expect(switching.offset(of: 2) == 140 + 420)
        #expect(switching.rolls[0]?.keyOffset(80) == 88)
        #expect(switching.rolls[1]?.keyOffset(44) == 80)
        let reversed = switching.interpolated(to: first, progress: 0.5)
        #expect(reversed.rolls[0]?.disclosure == 0.875)
        #expect(reversed.rolls[1]?.disclosure == 0.125)
        #expect(reversed.offset(of: 2) == switching.offset(of: 2))
        let closed = reversed.interpolated(to: overview, progress: 1)
        #expect(closed.zoom == 40 && closed.rolls.isEmpty && closed.offset(of: 2) == 180)
    }

    @Test func playbackHighlightsHeldKeysOnTheExpandedLaneAndRestoresSelection() throws {
        _ = NSApplication.shared
        let song = try Song(
            id: UUID(), ppq: 100, tracks: 2,
            notes: [
                Note(tick: 0, off: 100, pitch: 60, track: 0, channel: 0, velocity: 80),
                Note(tick: 0, off: 50, pitch: 61, track: 0, channel: 0, velocity: 80),
                Note(tick: 0, off: 200, pitch: 64, track: 0, channel: 1, velocity: 80),
                Note(tick: 0, off: 200, pitch: 64, track: 1, channel: 0, velocity: 80),
                Note(tick: 0, off: 200, pitch: 64, track: 0, channel: 0, velocity: 80, port: 1),
                Note(tick: 25, off: 150, pitch: 60, track: 0, channel: 0, velocity: 80),
                Note(tick: 200, off: 250, pitch: 64, track: 0, channel: 0, velocity: 80),
                Note(tick: 253, off: 254, pitch: 61, track: 0, channel: 0, velocity: 80),
            ], tempos: [0: 500_000], meters: [0: Meter()], keys: [0: 0], markers: [], controls: [])
        let player = Player()
        player.song = song
        let tools = EditorTools()
        let canvas = NoteCanvas(player: player, song: song, tools: tools)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 720, height: 640), styleMask: [.borderless],
            backing: .buffered, defer: false)
        let controller = StudioWindow(window: window)
        defer { controller.close() }
        let scroll = NSScrollView(frame: window.contentView!.bounds)
        window.contentView = scroll
        scroll.documentView = canvas
        canvas.fit(to: scroll.contentSize)
        canvas.reduceMotion = true
        canvas.toggleFocusedTrack(nil)
        let elements = try canvas.editorElements()
        let notes = elements.filter { $0.accessibilityRole() == .button }
        try #require(notes.count == 5)

        // Sample the keyboard next to the C, C-sharp and E note rows.
        func colors(at tick: Int, startedAt start: Int? = 0) throws -> [NSColor] {
            canvas.update(
                song: song, position: song.map.seconds(tick), zoom: tools.zoom, grid: tools.grid,
                playbackStart: start.map(song.map.seconds))
            let rect = canvas.visibleRect
            let image = try #require(canvas.bitmapImageRepForCachingDisplay(in: rect))
            canvas.cacheDisplay(in: rect, to: image)
            return try [notes[0], notes[1], notes[3]].map { note in
                let frame = canvas.convert(window.convertFromScreen(note.accessibilityFrame()), from: nil)
                let y = Int((frame.midY - rect.minY) * Double(image.pixelsHigh) / rect.height)
                return try #require(image.colorAt(x: 70, y: y))
            }
        }
        let idle = try colors(at: 0, startedAt: nil)
        let chord = try colors(at: 0)
        #expect(chord[0] != idle[0] && chord[1] != idle[1] && chord[2] == idle[2])
        #expect(try colors(at: 50) == [chord[0], idle[1], idle[2]])
        #expect(try colors(at: 100) == [chord[0], idle[1], idle[2]])
        #expect(try colors(at: 150) == idle)
        #expect(try colors(at: 200) == [idle[0], idle[1], chord[0]])
        #expect(try colors(at: 250) == idle)
        #expect(try colors(at: 258) == [idle[0], chord[1], idle[2]])
        #expect(try colors(at: 266) == idle)
        #expect(try colors(at: 0) == chord)
        #expect(try colors(at: 258, startedAt: 258) == idle)
        #expect(try colors(at: 0) == chord)
        #expect(try colors(at: 0, startedAt: nil) == idle)
        #expect(tools.selectedIDs.isEmpty)

        canvas.selectFirstNote(nil)
        let selected = try colors(at: 0, startedAt: nil)
        #expect(selected == [chord[0], idle[1], idle[2]])
        #expect(try colors(at: 200, startedAt: 200) == [selected[0], idle[1], chord[0]])
        #expect(try colors(at: 200, startedAt: nil) == selected)
        #expect(tools.selectedIDs == [0])
    }

    @Test func reduceMotionSettlesPendingTrackAndZoomChangesImmediately() throws {
        _ = NSApplication.shared
        let player = Player()
        let source = Example.daybreak.file
        let song = try SongDecoder().decode(source)
        player.project = Project(files: [source])
        player.song = song
        player.editing = true
        player.seek(2)
        let tools = EditorTools()
        let canvas = NoteCanvas(player: player, song: song, tools: tools)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 900, height: 640), styleMask: [.borderless],
            backing: .buffered, defer: false)
        let controller = StudioWindow(window: window)
        defer { controller.close() }
        let scroll = NSScrollView(frame: window.contentView!.bounds)
        window.contentView = scroll
        scroll.documentView = canvas
        canvas.fit(to: scroll.contentSize)
        // Order an invisible window without making it key. All assertions run
        // synchronously, before the first display callback can fire.
        window.alphaValue = 0
        window.orderBack(nil)
        canvas.reduceMotion = false
        let overview = canvas.frame.width
        canvas.toggleFocusedTrack(nil)
        #expect(tools.expanded == 0 && canvas.frame.width == overview)
        canvas.reduceMotion = true
        let expanded = canvas.frame.width
        #expect(expanded > overview)
        canvas.reduceMotion = false
        tools.zoom *= 1.5
        canvas.update(song: song, position: player.position, zoom: tools.zoom, grid: tools.grid)
        #expect(canvas.frame.width == expanded)
        canvas.reduceMotion = true
        #expect(canvas.frame.width > expanded)
        canvas.toggleFocusedTrack(nil)
        #expect(tools.expanded == nil && canvas.frame.width == overview)
        #expect(player.position == 2 && player.current?.edits == nil && player.song?.notes == song.notes)
    }

    @Test func holdingAtTimelineEdgesExtendsSelectionsAndDragsUntilReleaseOrCancel() throws {
        _ = NSApplication.shared
        // At the default piano-roll zoom, one point is one tick.
        var events: [UInt8] = []
        for _ in 0..<36 { events += [44, 0x90, 60, 88, 44, 0x80, 60, 0] }
        events += [0, 255, 47, 0]
        let file = SongFile(name: "Scrolling", data: Data(smf([events], ppq: 88)))
        let song = try SongDecoder().decode(file)
        let player = Player()
        player.project = Project(files: [file])
        player.song = song
        player.editing = true
        let tools = EditorTools()
        let canvas = NoteCanvas(player: player, song: song, tools: tools)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 720, height: 640), styleMask: [.titled],
            backing: .buffered, defer: false)
        let controller = StudioWindow(window: window)
        defer { controller.close() }
        let scroll = NSScrollView(frame: window.contentView!.bounds)
        window.contentView = scroll
        scroll.documentView = canvas
        canvas.fit(to: scroll.contentSize)
        canvas.reduceMotion = true
        canvas.toggleFocusedTrack(nil)
        let elements = try canvas.editorElements()
        let button = try #require(elements.first { $0.accessibilityRole() == .button })
        let first = canvas.convert(window.convertFromScreen(button.accessibilityFrame()), from: nil)
        let right = canvas.visibleRect.width
        func event(_ type: NSEvent.EventType, _ x: Double) throws -> NSEvent {
            let point = NSPoint(x: canvas.visibleRect.minX + x, y: first.midY)
            return try #require(
                NSEvent.mouseEvent(
                    with: type, location: canvas.convert(point, to: nil), modifierFlags: [], timestamp: 0,
                    windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        }
        func hold(_ frames: Int) {
            for _ in 0..<frames { canvas.advanceEdgeScroll(by: 1.0 / 60) }
        }
        var changes = 0
        player.changed = { _ in changes += 1 }

        canvas.mouseDown(with: try event(.leftMouseDown, first.minX - 10))
        canvas.mouseDragged(with: try event(.leftMouseDragged, right - 22))
        let initial = tools.selectedIDs
        hold(20)
        let slow = canvas.visibleRect.minX
        #expect(slow > 0)
        canvas.mouseDragged(with: try event(.leftMouseDragged, right))
        hold(20)
        let fast = canvas.visibleRect.minX
        #expect(fast - slow > slow)
        #expect(tools.selectedIDs.isStrictSuperset(of: initial))
        #expect(tools.selectedIDs.contains(song.notes[0].id))
        canvas.mouseDragged(with: try event(.leftMouseDragged, right - 100))
        hold(10)
        #expect(canvas.visibleRect.minX == fast)
        canvas.mouseDragged(with: try event(.leftMouseDragged, canvas.timelineOrigin - 10))
        hold(10)
        #expect(canvas.visibleRect.minX < fast)
        let cancelled = canvas.visibleRect.minX
        canvas.keyDown(
            with: try #require(
                NSEvent.keyEvent(
                    with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                    context: nil, characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: 53)))
        hold(10)
        #expect(canvas.visibleRect.minX == cancelled && tools.selectedIDs.isEmpty)
        #expect(changes == 0 && player.current?.edits == nil)

        // Losing the key window must discard the preview even if mouse-up comes later.
        canvas.scroll(.zero)
        canvas.mouseDown(with: try event(.leftMouseDown, first.midX))
        canvas.mouseDragged(with: try event(.leftMouseDragged, right))
        hold(10)
        let suspended = canvas.visibleRect.minX
        NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: window)
        hold(10)
        canvas.mouseUp(with: try event(.leftMouseUp, right))
        #expect(suspended > 0 && canvas.visibleRect.minX == suspended && changes == 0)

        // Drag two notes with a single mouse event, then release at the same window point.
        canvas.scroll(.zero)
        canvas.mouseDown(with: try event(.leftMouseDown, first.minX - 10))
        canvas.mouseDragged(with: try event(.leftMouseDragged, first.maxX + 96))
        canvas.mouseUp(with: try event(.leftMouseUp, first.maxX + 96))
        let ids = Set(song.notes.prefix(2).map(\.id))
        #expect(tools.selectedIDs == ids)
        canvas.mouseDown(with: try event(.leftMouseDown, first.midX))
        canvas.mouseDragged(with: try event(.leftMouseDragged, right - 2))
        let release = try event(.leftMouseUp, right - 2)
        hold(24)
        let offset = canvas.visibleRect.minX
        #expect(offset > 0 && changes == 0 && player.song?.notes == song.notes)
        canvas.mouseUp(with: release)
        hold(10)
        #expect(canvas.visibleRect.minX == offset && changes == 1)
        let delta = Int((offset + right - 2 - first.midX).rounded())
        let revised = try #require(player.song).notes
        for note in song.notes.prefix(2) {
            let moved = try #require(revised.first { $0.id == note.id })
            #expect(moved.tick == note.tick + delta && moved.off == note.off + delta)
            #expect(moved.pitch == note.pitch && moved.velocity == note.velocity)
        }
        #expect(revised.filter { !ids.contains($0.id) } == Array(song.notes.dropFirst(2)))

        // Stretch the next untouched note past the window. Releasing shouldn't
        // jump back to the attack, which has scrolled out of view.
        canvas.scroll(.zero)
        let third = song.notes[2]
        let handle = first.maxX - 2 + Double(third.tick - song.notes[0].tick)
        canvas.mouseDown(with: try event(.leftMouseDown, handle))
        canvas.mouseDragged(with: try event(.leftMouseDragged, right + 50))
        hold(30)
        let stretched = canvas.visibleRect.minX
        #expect(stretched > handle && changes == 1)
        canvas.mouseUp(with: try event(.leftMouseUp, right + 50))
        let result = try #require(player.song?.notes.first { $0.id == third.id })
        #expect(canvas.visibleRect.minX == stretched && changes == 2)
        #expect(result.tick == third.tick && result.off == third.off + Int((stretched + right - handle).rounded()))
    }

    private func snapEditor() throws -> (Player, EditorTools, NoteCanvas, StudioWindow) {
        _ = NSApplication.shared
        // Two off-grid attacks at ticks 7 and 109. The second 3/8 bar starts at tick 144.
        let events: [UInt8] = [
            0, 0xff, 0x58, 4, 3, 3, 24, 8,
            7, 0x90, 60, 80, 41, 0x80, 60, 0,
            61, 0x90, 64, 90, 55, 0x80, 64, 0, 0, 255, 47, 0,
        ]
        let file = SongFile(name: "Snap", data: Data(smf([events], ppq: 96)))
        let song = try SongDecoder().decode(file)
        let player = Player(output: TestOutput())
        player.project = Project(files: [file])
        player.song = song
        player.editing = true
        let tools = EditorTools()
        tools.zoom = 96  // One point per tick.
        tools.grid = 16
        let canvas = NoteCanvas(player: player, song: song, tools: tools)
        let frame = NSRect(x: 0, y: 0, width: 960, height: 640)
        let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        let controller = StudioWindow(window: window)
        window.contentView = canvas
        canvas.fit(to: frame.size)
        canvas.toggleFocusedTrack(nil)
        return (player, tools, canvas, controller)
    }

    @Test func draggingSnapsTheGrabbedNoteStartAndKeepsGroupTiming() throws {
        let (player, tools, canvas, controller) = try snapEditor()
        defer { controller.close() }
        try canvas.dragNote(0, dx: 24)
        #expect(player.song?.notes[0].tick == 24)
        #expect(player.song?.notes[0].off == 65)
        try canvas.dragNote(0, dx: -5, flags: .option)
        #expect(player.song?.notes[0].tick == 19)
        try canvas.dragNote(0, dx: 0, dy: 22)
        #expect(player.song?.notes[0].pitch == 61 && player.song?.notes[0].tick == 19)
        try canvas.dragNote(0, dx: 6, dy: -22, flags: .shift)
        #expect(player.song?.notes[0].pitch == 60 && player.song?.notes[0].tick == 19)

        // A quarter-note grid restarts at the barline. Grab the later note of the pair.
        canvas.update(song: try #require(player.song), position: 0, zoom: tools.zoom, grid: 4)
        canvas.selectAll(nil)
        try canvas.dragNote(1, dx: 64)
        #expect(player.song?.notes.map(\.tick) == [54, 144])
        #expect(player.song?.notes.map(\.off) == [95, 199])
        try canvas.dragNote(1, dx: -5)
        #expect(player.song?.notes.map(\.tick) == [54, 144])
        try canvas.dragNote(1, dx: 149)
        #expect(player.song?.notes.map(\.tick) == [198, 288])

        // Even a small drag can move an off-grid start across the midpoint between grid lines.
        try canvas.dragNote(0, dx: -8)
        #expect(player.song?.notes.map(\.tick) == [144, 234])
    }

    @Test func resizingSnapsEitherGrabbedEdgeAndKeepsTheOppositeEdgeFixed() throws {
        let (player, tools, canvas, controller) = try snapEditor()
        defer { controller.close() }

        // The second note spans ticks 109...164 on a 24-tick grid.
        try canvas.dragNote(1, .left, dx: -7)
        #expect(player.song?.notes[1].tick == 96 && player.song?.notes[1].off == 164)
        // The edge passes the midpoint at 180 even though the pointer is still just inside it.
        try canvas.dragNote(1, .right, dx: 18)
        #expect(player.song?.notes[1].tick == 96 && player.song?.notes[1].off == 192)

        try canvas.dragNote(1, .left, dx: 13, flags: .option)
        try canvas.dragNote(1, .right, dx: -5, flags: .option)
        #expect(player.song?.notes[1].tick == 109 && player.song?.notes[1].off == 187)

        // Only the grabbed edge snaps. The other selected edge moves by the same amount.
        canvas.selectAll(nil)
        try canvas.dragNote(1, .left, dx: 8)
        #expect(player.song?.notes.map(\.tick) == [18, 120])
        #expect(player.song?.notes.map(\.off) == [48, 187])
        try canvas.dragNote(1, .right, dx: -16)
        #expect(player.song?.notes.map(\.tick) == [18, 120])
        #expect(player.song?.notes.map(\.off) == [29, 168])

        // Resize just the second note back to the 3/8 barline with quarter-note Snap.
        canvas.selectFirstNote(nil)
        canvas.update(song: try #require(player.song), position: 0, zoom: tools.zoom, grid: 4)
        try canvas.dragNote(1, .right, dx: -30)
        #expect(player.song?.notes.map(\.off) == [29, 144])
    }

    @Test func marqueeShiftClickAndGroupCommandsUseOneEditPerGesture() throws {
        _ = NSApplication.shared
        // Uneven gates and off-grid attacks. Channel 2 overlaps the first key.
        let events: [UInt8] = [
            7, 0x90, 60, 65, 0, 0x91, 60, 11, 42, 0x80, 60, 0, 0, 0x81, 60, 0,
            54, 0x90, 64, 92, 63, 0x80, 64, 0,
            33, 0x90, 61, 79, 52, 0x80, 61, 0, 0, 255, 47, 0,
        ]
        let file = SongFile(name: "Selection", data: Data(smf([events], ppq: 96)))
        let song = try SongDecoder().decode(file)
        let original = song.notes.filter { $0.line == 0 }
        let other = song.notes.filter { $0.line != 0 }
        let output = TestOutput()
        let player = Player(output: output)
        player.project = Project(files: [file])
        player.song = song
        player.editing = true
        let tools = EditorTools()
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let canvas = NoteCanvas(player: player, song: song, tools: tools, pasteboard: board)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 960, height: 640),
            styleMask: [.titled], backing: .buffered, defer: false)
        let controller = StudioWindow(window: window)
        defer { controller.close() }
        let scroll = NSScrollView(frame: window.contentView!.bounds)
        window.contentView = scroll
        scroll.documentView = canvas
        canvas.fit(to: scroll.contentSize)
        canvas.toggleFocusedTrack(nil)
        var changes = 0
        player.changed = { _ in changes += 1 }

        func buttons() throws -> [NSAccessibilityElement] {
            try canvas.editorElements()
                .filter { $0.accessibilityRole() == .button }
        }
        func frame(_ index: Int) throws -> NSRect {
            let elements = try buttons()
            try #require(elements.indices.contains(index))
            return canvas.convert(window.convertFromScreen(elements[index].accessibilityFrame()), from: nil)
        }
        func event(_ type: NSEvent.EventType, _ p: NSPoint, _ flags: NSEvent.ModifierFlags = []) throws -> NSEvent {
            try #require(
                NSEvent.mouseEvent(
                    with: type, location: canvas.convert(p, to: nil),
                    modifierFlags: flags, timestamp: 0, windowNumber: window.windowNumber, context: nil,
                    eventNumber: 0, clickCount: 1, pressure: 1))
        }
        func click(_ index: Int, _ flags: NSEvent.ModifierFlags = []) throws {
            let rect = try frame(index)
            let p = NSPoint(x: rect.midX, y: rect.midY)
            canvas.mouseDown(with: try event(.leftMouseDown, p, flags))
            canvas.mouseUp(with: try event(.leftMouseUp, p, flags))
        }
        func sweep(_ start: NSPoint, _ end: NSPoint, _ flags: NSEvent.ModifierFlags = []) throws {
            canvas.mouseDown(with: try event(.leftMouseDown, start, flags))
            canvas.mouseDragged(with: try event(.leftMouseDragged, end, flags))
            canvas.mouseUp(with: try event(.leftMouseUp, end, flags))
        }
        func selected() throws -> [Note] {
            try #require(player.song).notes.filter { tools.selectedIDs.contains($0.id) }
        }
        let first = try frame(0)
        let second = try frame(1)
        let bounds = first.union(second).insetBy(dx: -3, dy: -3)
        let a = NSPoint(x: bounds.minX, y: bounds.minY)
        let b = NSPoint(x: bounds.maxX, y: bounds.maxY)
        canvas.mouseDown(with: try event(.leftMouseDown, b))
        canvas.mouseDragged(with: try event(.leftMouseDragged, a))
        #expect(output.auditions.isEmpty)
        canvas.mouseUp(with: try event(.leftMouseUp, a))
        #expect(output.auditions.count == 1)
        #expect(output.auditions.first?.sorted { $0.tick < $1.tick } == Array(original.prefix(2)))
        #expect(try selected() == Array(original.prefix(2)))
        #expect(try buttons().map { $0.isAccessibilitySelected() } == [true, true, false])
        try click(2, .shift)
        #expect(try selected() == original)
        #expect(output.auditions.last == [original[2]])
        // One point of drift during a Shift-click must not move the chord.
        let toggle = NSPoint(x: first.midX, y: first.midY)
        try sweep(toggle, NSPoint(x: toggle.x + 1, y: toggle.y), .shift)
        #expect(try selected() == Array(original.suffix(2)))
        #expect(output.auditions.count == 2)
        try click(2)
        try click(2)
        #expect(output.auditions.count == 4 && output.auditions.last == [original[2]])
        #expect(try selected() == [original[2]])
        try sweep(a, b, .shift)
        #expect(try selected() == original)
        #expect(output.auditions.last?.sorted { $0.tick < $1.tick } == original)
        try click(2, .shift)
        canvas.mouseDown(with: try event(.leftMouseDown, a))
        canvas.mouseDragged(with: try event(.leftMouseDragged, b))
        canvas.mouseDragged(with: try event(.leftMouseDragged, NSPoint(x: a.x + 1, y: a.y + 1)))
        #expect(!canvas.hasSelection)
        canvas.keyDown(
            with: try #require(
                NSEvent.keyEvent(
                    with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                    context: nil, characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: 53)))
        canvas.mouseUp(with: try event(.leftMouseUp, a))
        #expect(try selected() == Array(original.prefix(2)))
        #expect(output.auditions.count == 5 && output.starts.isEmpty && output.primes.isEmpty)
        #expect(changes == 0 && player.current?.edits == nil)

        let start = NSPoint(x: second.midX, y: second.midY)
        let end = NSPoint(x: start.x + 22, y: start.y - 22)
        canvas.mouseDown(with: try event(.leftMouseDown, start))
        canvas.mouseDragged(with: try event(.leftMouseDragged, end))
        #expect(player.song?.notes == song.notes)
        canvas.mouseUp(with: try event(.leftMouseUp, end))
        #expect(changes == 1)
        #expect(try selected().map(\.tick) == [31, 127])
        #expect(try selected().map(\.off) == [73, 190])
        #expect(try selected().map(\.pitch) == [61, 65])
        let moved = try frame(0)
        try sweep(NSPoint(x: moved.maxX - 2, y: moved.midY), NSPoint(x: moved.maxX + 9, y: moved.midY))
        #expect(changes == 2)
        #expect(output.auditions.count == 5)
        #expect(try selected().map(\.tick) == [31, 127])
        #expect(try selected().map(\.off) == [85, 202])
        canvas.adjustSelection(.left, steps: 1)
        #expect(try selected().map(\.tick) == [32, 128])
        #expect(try selected().map(\.off) == [85, 202])
        canvas.shiftVelocity(by: 50)
        #expect(try selected().map(\.velocity) == [100, 127])
        #expect(changes == 4)
        let next = try frame(1)
        let menu = try #require(canvas.menu(for: event(.rightMouseDown, NSPoint(x: next.midX, y: next.midY))))
        #expect(menu.item(withTitle: "Adjust Notes…") != nil && menu.item(withTitle: "Delete Notes") != nil)
        #expect(tools.selectedIDs.count == 2 && menu.item(withTitle: "Split Here") == nil)
        canvas.copySelection(nil)
        player.seek(song.map.seconds(300))
        canvas.pasteNotes(nil)
        let pasted = try selected()
        #expect(changes == 5 && pasted.allSatisfy { $0.id < 0 })
        #expect(pasted.map(\.tick) == [300, 396] && pasted.map(\.off) == [353, 470])
        #expect(pasted.map(\.velocity) == [100, 127])
        canvas.setVelocity(100)
        #expect(try selected().map(\.velocity) == [100, 100])
        canvas.duplicateNote()
        #expect(try selected().map(\.tick) == [470, 566])
        #expect(changes == 7)
        canvas.cutSelection(nil)
        #expect(!canvas.hasSelection && changes == 8)
        let before = player.project
        canvas.selectAll(nil)
        #expect(tools.selectedIDs.count == 5)
        canvas.deleteSelection()
        #expect(changes == 9 && player.song?.notes == other && !canvas.hasSelection)
        player.restore(before)
        let restored = try #require(player.song)
        #expect(restored.notes.count == song.notes.count + 2)
        let reopened = try SongDecoder().decode(Project.read(before.encoded()).files[0])
        #expect(reopened.notes == restored.notes && reopened.notes.contains(original[2]))
    }

    @Test func noteAndTrackContextMenusUseTheClickedPositionAndPrivateClipboard() throws {
        _ = NSApplication.shared
        let source = Example.daybreak.file
        let song = try SongDecoder().decode(source)
        let output = TestOutput()
        let player = Player(output: output)
        player.project = Project(files: [source])
        player.song = song
        player.editing = true
        let suite = "CascantoTests.\(UUID())"
        let store = try #require(UserDefaults(suiteName: suite))
        defer { store.removePersistentDomain(forName: suite) }
        let tools = EditorTools(preferences: Preferences(store: store))
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        let canvas = NoteCanvas(player: player, song: song, tools: tools, pasteboard: pasteboard)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 960, height: 640),
            styleMask: [.titled], backing: .buffered, defer: false)
        let controller = StudioWindow(window: window)
        defer { controller.close() }
        let scroll = NSScrollView(frame: window.contentView!.bounds)
        window.contentView = scroll
        scroll.documentView = canvas
        canvas.fit(to: scroll.contentSize)

        func menu(_ x: Double, _ y: Double) throws -> NSMenu {
            let event = try #require(
                NSEvent.mouseEvent(
                    with: .rightMouseDown,
                    location: canvas.convert(NSPoint(x: x, y: y), to: nil), modifierFlags: [], timestamp: 0,
                    windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
            let menu = try #require(canvas.menu(for: event))
            menu.update()
            return menu
        }
        func invoke(_ title: String, in menu: NSMenu) throws {
            let item = try #require(menu.item(withTitle: title))
            try #require(item.isEnabled)
            let action = try #require(item.action)
            #expect(NSApp.sendAction(action, to: item.target, from: item))
        }
        func selected() throws -> Note {
            try #require(player.song?.notes.first { $0.id == tools.selection })
        }
        let track = try menu(65, 70)
        #expect(track.item(withTitle: "Paste at Playhead")?.isEnabled == false)
        let otherTrack = try menu(65, 190)
        try invoke("Rename…", in: track)
        let rename = try #require(tools.renamingTrack)
        #expect(rename.name == "Track 1" && rename.kind == .track)
        tools.renamingTrack = nil
        #expect(player.current?.lineNames == nil)
        try invoke("Rename…", in: otherTrack)
        let bassRename = try #require(tools.renamingTrack)
        #expect(bassRename.name == "Track 2")
        try bassRename.apply("  Bass / Left Hand  ")
        tools.renamingTrack = nil
        canvas.refreshTrackHeaders()
        #expect(player.current?.lineNames == [17: "Bass / Left Hand"] && tools.expanded == nil)
        #expect(try canvas.editorElements().last?.accessibilityLabel()?.hasPrefix("Bass / Left Hand,") == true)
        #expect(canvas.subviews.contains { $0.toolTip == "Mute Bass / Left Hand" })
        try invoke("Rename…", in: otherTrack)
        #expect(tools.renamingTrack?.name == "Bass / Left Hand")
        tools.renamingTrack = nil
        try invoke("Expand Track", in: track)
        #expect(tools.expanded == 0)
        let elements = try canvas.editorElements()
        let first = try #require(elements.first { $0.accessibilityRole() == .button })
        func frame(_ element: NSAccessibilityElement) -> NSRect {
            canvas.convert(window.convertFromScreen(element.accessibilityFrame()), from: nil)
        }
        let rect = frame(first)
        let noteMenu = try menu(rect.minX + 16, rect.midY)
        #expect(noteMenu.item(withTitle: "Rename…") == nil)
        #expect(try selected().velocity == 90)
        #expect(noteMenu.items.allSatisfy { $0.keyEquivalent.isEmpty })
        try invoke("Adjust Note…", in: noteMenu)
        #expect(tools.adjustingNote)
        tools.adjustingNote = false
        canvas.setVelocity(119)
        canvas.setVelocity(0)
        #expect(try selected().velocity == 119)
        try invoke("Match Nearby Velocity", in: noteMenu)
        #expect(try selected().velocity == 78)
        canvas.setVelocity(119)
        let before = player.project
        var changes = 0
        player.changed = { _ in changes += 1 }
        canvas.update(song: try #require(player.song), position: 0, zoom: tools.zoom, grid: 16)
        try invoke("Split Here", in: noteMenu)
        let split = try #require(player.song)
        let parts = split.notes.filter { $0.line == 0 && $0.tick < 48 }
        #expect(parts.map(\.tick) == [0, 17] && parts.map(\.off) == [17, 48])
        #expect(parts.allSatisfy { $0.velocity == 119 && $0.pitch == 64 })
        #expect(changes == 1)
        let exported = try MIDIExport(song: split, source: try #require(player.current)).encoded()
        let decoded = try SongDecoder().decode(SongFile(name: "Split", data: exported))
        #expect(decoded.notes.filter { $0.line == 0 && $0.tick < 48 }.map(\.off) == [17, 48])
        player.restore(before)
        #expect(player.song?.notes.count == song.notes.count)
        canvas.update(song: try #require(player.song), position: 0, zoom: tools.zoom, grid: 0)
        try invoke("Copy", in: try menu(rect.midX, rect.midY))
        #expect(NoteClipboard(pasteboard: pasteboard).canPaste)
        tools.preferences.fixedNoteVelocity = 111
        #expect(Preferences(store: store).fixedNoteVelocity == 111)
        let headers = try canvas.editorElements()
        let other = frame(try #require(headers.last))
        try invoke("Paste Here", in: try menu(canvas.timelineOrigin + 110, other.midY))
        let pasted = try selected()
        #expect(tools.expanded == 1 && pasted.track == 1 && pasted.channel == 1)
        #expect(pasted.tick == 120 && pasted.off == 168 && pasted.velocity == 119 && pasted.pitch == 64)
        #expect(player.position == 0)
        canvas.duplicateNote()
        let second = try selected()
        #expect(second.tick == 168 && second.off == 216 && second.velocity == 119)
        #expect(second.id != pasted.id)
        #expect(NSApp.sendAction(NSSelectorFromString("cut:"), to: canvas, from: nil))
        #expect(player.song?.notes.contains { $0.id == second.id } == false)
        player.seek(song.map.seconds(307))
        #expect(NSApp.sendAction(NSSelectorFromString("paste:"), to: canvas, from: nil))
        #expect(try selected().tick == 307)
        canvas.insertAtCursor()
        #expect(try selected().velocity == 111)
        #expect(output.auditions.count == 1 && output.auditions.first?.first?.velocity == 111)
        tools.preferences.fixedNoteVelocity = nil
        #expect(Preferences(store: store).fixedNoteVelocity == nil)
        player.seek(song.map.seconds(308))
        canvas.insertAtCursor()
        let automatic = try selected()
        #expect(automatic.velocity == 56)
        #expect(output.auditions.last?.first?.velocity == 56)
        canvas.setVelocity(80)
        canvas.matchVelocity()
        #expect(try selected() == automatic)
        let lane = try menu(52, other.midY)
        try invoke("New Note Velocity…", in: lane)
        #expect(tools.choosingVelocity)
        try invoke("Copy Track Notes", in: lane)
        let original = try #require(player.song).notes.filter { $0.line == 17 }
        let count = changes
        try invoke("Paste Here", in: try menu(canvas.timelineOrigin + 56, 65))
        let revised = try #require(player.song)
        let copies = revised.notes.filter { $0.line == 0 && $0.id < 0 }
        #expect(changes == count + 1 && copies.count == original.count)
        #expect(copies.map(\.tick) == original.map { $0.tick + 61 })
        #expect(copies.map(\.off) == original.map { $0.off + 61 })
        #expect(copies.map(\.velocity) == original.map(\.velocity))
        let firstCopy = try selected()
        #expect(tools.selectedIDs == Set(copies.map(\.id)))
        let splitItem = NSMenuItem(
            title: "Split Note at Playhead", action: #selector(NoteCanvas.splitNote(_:)), keyEquivalent: "t")
        #expect(!canvas.validateMenuItem(splitItem))
        player.seek(song.map.seconds(firstCopy.tick + 1))
        #expect(!canvas.validateMenuItem(splitItem))
        tools.select([firstCopy.id])
        #expect(canvas.validateMenuItem(splitItem))
        canvas.splitNote(splitItem)
        #expect(try selected().off == firstCopy.tick + 1)
        #expect(!canvas.validateMenuItem(splitItem))
        #expect(player.song?.notes.count == revised.notes.count + 1)
    }

    @Test func pinchingKeepsTimeAnchoredInOverviewAndPianoRoll() throws {
        _ = NSApplication.shared
        let player = Player()
        let source = Example.daybreak.file
        let song = try SongDecoder().decode(source)
        player.project = Project(files: [source])
        player.song = song
        player.editing = true
        let tools = EditorTools()
        let canvas = NoteCanvas(player: player, song: song, tools: tools)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 900, height: 640),
            styleMask: [.titled], backing: .buffered, defer: false)
        let controller = StudioWindow(window: window)
        defer { controller.close() }
        let scroll = NSScrollView(frame: window.contentView!.bounds)
        window.contentView = scroll
        scroll.documentView = canvas
        canvas.fit(to: scroll.contentSize)
        let recognizer = try #require(canvas.gestureRecognizers.first { $0 is NSMagnificationGestureRecognizer })
        let action = try #require(recognizer.action)
        let pinch = TestPinch(target: nil, action: nil)
        func send(_ state: NSGestureRecognizer.State, _ amount: Double) {
            let x = canvas.timelineOrigin + 320
            pinch.phase = state
            pinch.magnification = amount
            pinch.point = NSPoint(x: canvas.visibleRect.minX + x, y: tools.expanded == nil ? 90 : 260)
            #expect(NSApp.sendAction(action, to: recognizer.target, from: pinch))
            canvas.update(song: song, position: player.position, zoom: tools.zoom, grid: tools.grid)
        }
        for expanded in [false, true] {
            if expanded {
                let tracks = try canvas.editorElements()
                #expect(tracks[0].accessibilityPerformPress())
                canvas.nextNote()
                #expect(canvas.hasSelection)
            }
            canvas.scroll(NSPoint(x: 240, y: 0))
            let original = tools.zoom
            let selection = tools.selection
            let start = canvas.visibleRect.minX
            #expect(start > 0)
            // The pointer is 320 points to the right of the timeline's origin.
            send(.began, 0)
            send(.changed, 0.25)
            send(.changed, 0.5)
            send(.ended, 0.5)
            #expect(tools.zoom == original * 1.5)
            #expect(abs(canvas.visibleRect.minX - ((start + 320) * 1.5 - 320)) < 1)
            send(.began, 0)
            send(.changed, -0.6)
            send(.cancelled, -0.6)
            #expect(tools.zoom == original * 1.5)
            send(.began, 0)
            send(.ended, -1 / 3)
            #expect(abs(tools.zoom - original) < 0.001)
            #expect(abs(canvas.visibleRect.minX - start) < 1)
            #expect(tools.selection == selection)
            #expect((tools.expanded != nil) == expanded)
        }
        send(.began, 0)
        send(.ended, 1000)
        #expect(tools.zoom == EditorTools.zoomRange.upperBound)
        send(.began, 0)
        send(.ended, -1)
        #expect(tools.zoom == EditorTools.zoomRange.lowerBound)
        #expect(player.current?.edits == nil && player.song?.notes == song.notes && player.position == 0)
    }

    @Test func toolbarAndDocumentUndoRedoKeepTransportPosition() async throws {
        _ = NSApplication.shared
        // NSDocument uses the process's first document controller. Keep the
        // same in-memory recents implementation regardless of suite order.
        _ = TestDocuments()
        let doc = CascantoDocument()
        doc.fileType = CascantoDocument.typeName
        defer { doc.close() }
        let player = doc.player
        player.project = Project(files: [Example.afterglow.file])
        doc.makeWindowControllers()
        for _ in 0..<200 where player.loading { try await Task.sleep(for: .milliseconds(10)) }
        let song = try #require(player.song)
        let controller = try #require(doc.windowControllers.first as? StudioWindow)
        let toolbar = try #require(controller.window?.toolbar)
        let edit = try #require(toolbar.items.first { $0.itemIdentifier.rawValue == "EditNotes" })
        let action = try #require(edit.action)
        #expect(toolbar.items.last === edit)
        #expect(edit.title == "Edit" && controller.validateToolbarItem(edit))
        #expect(NSApp.sendAction(action, to: edit.target, from: edit))
        #expect(player.editing && controller.validateToolbarItem(edit) && edit.title == "Done")
        let manager = try #require(doc.undoManager)
        player.seek(2)
        let note = try #require(song.notes.first)
        player.editNote(note.adjusted(.body, ticks: 24, semitones: 1))
        // NSDocument records the change when AppKit closes this event's undo group.
        for _ in 0..<100 where manager.groupingLevel > 0 { try await Task.sleep(for: .milliseconds(10)) }
        let revised = try #require(player.song)
        #expect(manager.canUndo)
        #expect(revised.notes != song.notes)
        #expect(doc.hasUnautosavedChanges)
        manager.undo()
        #expect(player.song?.notes == song.notes && player.current?.edits == nil && player.position == 2)
        manager.redo()
        #expect(player.song?.notes == revised.notes && player.position == 2)

        player.toggleMute(note.line)
        for _ in 0..<100 where manager.groupingLevel > 0 { try await Task.sleep(for: .milliseconds(10)) }
        #expect(manager.undoActionName == "Mute Track")
        manager.undo()
        #expect(player.song?.mutedLines == [] && manager.redoActionName == "Mute Track")
        manager.redo()
        #expect(player.song?.mutedLines == [note.line] && player.position == 2)
        let lane = try #require(EditorTrack.lanes(revised).first { $0.id == note.line })
        player.renameTrack(lane, to: "Melody")
        for _ in 0..<100 where manager.groupingLevel > 0 { try await Task.sleep(for: .milliseconds(10)) }
        #expect(manager.undoActionName == "Rename Track")
        manager.undo()
        #expect(player.current?.lineNames == nil && player.song?.mutedLines == [note.line])
        manager.redo()
        #expect(lane.displayName(in: player.current) == "Melody" && player.position == 2)
        manager.undo()
        manager.undo()

        let tools = EditorTools()
        let canvas = NoteCanvas(player: player, song: revised, tools: tools)
        canvas.fit(to: NSSize(width: 960, height: 640))
        canvas.toggleFocusedTrack(nil)
        canvas.selectAll(nil)
        let count = tools.selectedIDs.count
        try #require(count > 1)
        canvas.deleteSelection()
        for _ in 0..<100 where manager.groupingLevel > 0 { try await Task.sleep(for: .milliseconds(10)) }
        #expect(player.song?.notes.count == revised.notes.count - count)
        manager.undo()
        #expect(player.song?.notes == revised.notes && player.position == 2)
        manager.redo()
        #expect(player.song?.notes.count == revised.notes.count - count)
        #expect(NSApp.sendAction(action, to: edit.target, from: edit))
        #expect(!player.editing && controller.validateToolbarItem(edit) && edit.title == "Edit")
    }

    @Test func nativeTrackGesturesAndShortcuts() throws {
        _ = NSApplication.shared
        let output = TestOutput()
        let player = Player(output: output)
        let source = Example.daybreak.file
        let song = try SongDecoder().decode(source)
        player.project = Project(files: [source])
        player.song = song
        player.editing = true
        let tools = EditorTools()
        tools.grid = 16
        let canvas = NoteCanvas(player: player, song: song, tools: tools)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 960, height: 640), styleMask: [.titled],
            backing: .buffered, defer: false)
        let controller = StudioWindow(window: window)
        defer { controller.close() }
        let scroll = NSScrollView(frame: window.contentView!.bounds)
        window.contentView = scroll
        scroll.documentView = canvas
        canvas.fit(to: scroll.contentSize)
        func mouse(_ type: NSEvent.EventType, _ x: Double, _ y: Double, count: Int = 1) throws {
            let location = canvas.convert(NSPoint(x: x, y: y), to: nil)
            let e = try #require(
                NSEvent.mouseEvent(
                    with: type, location: location, modifierFlags: [], timestamp: 0,
                    windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: count, pressure: 1))
            switch type {
            case .leftMouseDown: canvas.mouseDown(with: e)
            case .leftMouseDragged: canvas.mouseDragged(with: e)
            default: canvas.mouseUp(with: e)
            }
        }
        func key(_ code: UInt16, _ flags: NSEvent.ModifierFlags = [], _ text: String = "") throws {
            let e = try #require(
                NSEvent.keyEvent(
                    with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
                    windowNumber: window.windowNumber, context: nil, characters: text,
                    charactersIgnoringModifiers: text,
                    isARepeat: false, keyCode: code))
            canvas.keyDown(with: e)
        }
        let tracks = try canvas.editorElements()
        #expect(tracks.count == 2 && tracks[0].accessibilityRole() == .disclosureTriangle)
        #expect(tracks[0].accessibilityLabel()?.contains("Grand Piano") == true)
        #expect(tracks[0].isAccessibilityEnabled())
        #expect(tracks[0].accessibilityPerformPress())
        let elements = try canvas.editorElements()
        let first = try #require(elements.first { $0.accessibilityRole() == .button })
        #expect(first.accessibilityLabel()?.contains("bar 1") == true)
        #expect(first.isAccessibilityEnabled())
        #expect(first.accessibilityPerformPress() && canvas.hasSelection)
        canvas.adjustNote()
        try key(53)
        #expect(!tools.adjustingNote && canvas.hasSelection)
        try key(53)
        try key(36)
        #expect(tools.expanded == nil)
        try mouse(.leftMouseDown, 64, 88)
        #expect(tools.expanded == 0 && tools.selection == nil)
        let origin = canvas.timelineOrigin
        try mouse(.leftMouseDown, origin + 176, 220, count: 2)
        try mouse(.leftMouseUp, origin + 176, 220)
        #expect(canvas.hasSelection && window.firstResponder === canvas)
        let added = try #require(player.song?.notes.first { $0.id < 0 })
        #expect(added.tick == 192 && added.off == 216 && added.track == 0)
        #expect(output.auditions.map { $0.map(\.pitch) } == [[added.pitch]])
        try mouse(.leftMouseDown, origin + 186, 220)
        try mouse(.leftMouseDragged, origin + 230, 184)
        #expect(player.song?.notes.first { $0.id < 0 }?.tick == 192)
        try mouse(.leftMouseUp, origin + 230, 184)
        let moved = try #require(player.song?.notes.first { $0.id < 0 })
        #expect(moved.tick == 240 && moved.off == 264 && moved.pitch == added.pitch + 2)
        try mouse(.leftMouseDown, origin + 239, 184)
        try mouse(.leftMouseDragged, origin + 283, 184)
        try mouse(.leftMouseUp, origin + 283, 184)
        #expect(player.song?.notes.first { $0.id < 0 }?.off == 312)
        try key(123)
        try key(124, .shift)
        try key(125)
        let adjusted = try #require(player.song?.notes.first { $0.id < 0 })
        #expect(adjusted.tick == 216 && adjusted.off == 312 && adjusted.pitch == added.pitch + 1)
        try key(51)
        #expect(!canvas.hasSelection && player.current?.edits == nil)
        try key(45, [], "n")
        #expect(player.song?.notes.count == song.notes.count + 1)
        #expect(output.auditions.count == 2 && output.auditions.last?.first?.tick == 0)
        try key(30, [], "]")
        #expect(tools.selection != nil && tools.selection != -1)
        try mouse(.leftMouseDown, origin + 176, 18)
        try mouse(.leftMouseUp, origin + 176, 18)
        #expect(player.position == 1 && !player.playing)
        try mouse(.leftMouseDown, 60, 60)
        #expect(tools.expanded == nil && !canvas.hasSelection)
    }
}
