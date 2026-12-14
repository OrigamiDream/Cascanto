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

@MainActor struct NoteCanvasTests {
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
        func send(_ state: NSGestureRecognizer.State, _ amount: Double, x: Double = 514) {
            pinch.phase = state
            pinch.magnification = amount
            pinch.point = NSPoint(x: canvas.visibleRect.minX + x, y: tools.expanded == nil ? 90 : 260)
            #expect(NSApp.sendAction(action, to: recognizer.target, from: pinch))
            canvas.update(song: song, position: player.position, zoom: tools.zoom, grid: tools.grid)
        }
        for expanded in [false, true] {
            if expanded {
                let tracks = try #require(canvas.accessibilityChildren() as? [NSAccessibilityElement])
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
        #expect(NSApp.sendAction(action, to: edit.target, from: edit))
        #expect(!player.editing && controller.validateToolbarItem(edit) && edit.title == "Edit")
    }

    @Test func nativeTrackGesturesAndShortcuts() throws {
        _ = NSApplication.shared
        let player = Player()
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
        let tracks = try #require(canvas.accessibilityChildren() as? [NSAccessibilityElement])
        #expect(tracks.count == 2 && tracks[0].accessibilityRole() == .disclosureTriangle)
        #expect(tracks[0].accessibilityLabel()?.contains("Grand Piano") == true)
        #expect(tracks[0].isAccessibilityEnabled())
        #expect(tracks[0].accessibilityPerformPress())
        let elements = try #require(canvas.accessibilityChildren() as? [NSAccessibilityElement])
        let first = try #require(elements.first { $0.accessibilityRole() == .button })
        #expect(first.accessibilityLabel()?.contains("bar 1") == true)
        #expect(first.isAccessibilityEnabled())
        #expect(first.accessibilityPerformPress() && canvas.hasSelection)
        try key(53)
        try key(36)
        #expect(tools.expanded == nil)
        try mouse(.leftMouseDown, 64, 88)
        #expect(tools.expanded == 0 && tools.selection == nil)
        try mouse(.leftMouseDown, 370, 220, count: 2)
        try mouse(.leftMouseUp, 370, 220)
        #expect(canvas.hasSelection && window.firstResponder === canvas)
        let added = try #require(player.song?.notes.first { $0.id < 0 })
        #expect(added.tick == 192 && added.off == 216 && added.track == 0)
        try mouse(.leftMouseDown, 380, 220)
        try mouse(.leftMouseDragged, 424, 184)
        #expect(player.song?.notes.first { $0.id < 0 }?.tick == 192)
        try mouse(.leftMouseUp, 424, 184)
        let moved = try #require(player.song?.notes.first { $0.id < 0 })
        #expect(moved.tick == 240 && moved.off == 264 && moved.pitch == added.pitch + 2)
        try mouse(.leftMouseDown, 433, 184)
        try mouse(.leftMouseDragged, 477, 184)
        try mouse(.leftMouseUp, 477, 184)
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
        try key(30, [], "]")
        #expect(tools.selection != nil && tools.selection != -1)
        try mouse(.leftMouseDown, 370, 18)
        try mouse(.leftMouseUp, 370, 18)
        #expect(player.position == 1 && !player.playing)
        try mouse(.leftMouseDown, 60, 60)
        #expect(tools.expanded == nil && !canvas.hasSelection)
    }
}
