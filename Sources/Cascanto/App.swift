import AppKit
import Sparkle
import SwiftUI
import UniformTypeIdentifiers

@main
enum CascantoApp {
    static let name = Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String ?? "Cascanto"
    static var version: String {
        let release = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "Dev"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "–"
        return "\(release) (\(build))"
    }

    @MainActor static func main() {
        if CommandLine.arguments.dropFirst().first == "--version" {
            print("\(name) \(version)")
            return
        }
        let app = NSApplication.shared
        let documents = Documents()
        // Restore before Finder can open a project and change the recent list.
        _ = documents.recents
        let delegate = AppDelegate(documents)
        app.delegate = delegate
        app.setActivationPolicy(.regular)
        app.mainMenu = delegate.makeMenu()
        withExtendedLifetime(delegate) { app.run() }
    }
}

@objc(CascantoDocument)
final class CascantoDocument: NSDocument {
    static let typeName = "org.cascanto.project"
    let player = Player()
    var projectName: String {
        guard let fileURL, !isDraft else { return displayName }
        return Project.name(for: fileURL)
    }
    private var reverting = false
    override class var autosavesInPlace: Bool { true }
    override func prepareSavePanel(_ savePanel: NSSavePanel) -> Bool {
        guard super.prepareSavePanel(savePanel) else { return false }
        // AppKit can give an untitled draft a temporary file URL before its first Save.
        if fileURL == nil || isDraft, let folder = Preferences.shared.firstSaveDirectory() {
            savePanel.directoryURL = folder
        }
        return true
    }
    override func data(ofType typeName: String) throws -> Data { try player.project.encoded() }
    override nonisolated func read(from data: Data, ofType typeName: String) throws {
        let project = try Project.read(data)
        let install = { @MainActor in
            self.reverting = true
            self.player.project = project
            self.reverting = false
            if !self.windowControllers.isEmpty { self.player.load() }
        }
        if Thread.isMainThread { MainActor.assumeIsolated(install) } else { DispatchQueue.main.sync(execute: install) }
    }

    override func makeWindowControllers() {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1220, height: 808),
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered, defer: false)
        window.contentView = NSHostingView(rootView: Studio(player: player))
        window.contentMinSize = NSSize(width: 830, height: 520)
        let frameName = "Cascanto Workspace"
        window.setFrameAutosaveName(frameName)
        if !window.setFrameUsingName(frameName) { window.center() }
        let controller = StudioWindow(window: window)
        controller.installToolbar(player)
        addWindowController(controller)
        player.changed = { [weak self] old in self?.record(old) }
        player.load()
    }
    private func record(_ old: Project) {
        guard !reverting else { return }
        guard let undoManager else { return updateChangeCount(.changeDone) }
        undoManager.registerUndo(withTarget: self) { doc in doc.player.restore(old) }
        // Keep the original action's name when registering its inverse.
        guard !undoManager.isUndoing, !undoManager.isRedoing else { return }
        var action = "Project Change"
        if old.selected == player.project.selected, old.files.indices.contains(old.selected),
            let current = player.current, old.files[old.selected].id == current.id
        {
            let previous = old.files[old.selected]
            if previous.edits != current.edits {
                action = "Note Edit"
            } else if previous.lineNames != current.lineNames {
                action = "Rename Track"
            } else if previous.mutedLines != current.mutedLines {
                action =
                    (current.mutedLines?.count ?? 0) > (previous.mutedLines?.count ?? 0)
                    ? "Mute Track" : "Unmute Track"
            }
        }
        undoManager.setActionName(action)
    }
    override func close() {
        player.changed = nil
        player.export.cancel()
        player.videoImport.cancel()
        player.cleanup()
        super.close()
    }
}

final class Documents: NSDocumentController, NSWindowDelegate {
    private var browser: NSWindow?

    lazy var recents = RecentLibrary(importing: recentDocumentURLs)

    override func noteNewRecentDocumentURL(_ url: URL) {
        super.noteNewRecentDocumentURL(url)
        recents.note(url)
    }

    override func noteNewRecentDocument(_ document: NSDocument) {
        super.noteNewRecentDocument(document)
        if !document.isDraft, let url = document.fileURL { recents.note(url) }
    }

    override func clearRecentDocuments(_ sender: Any?) {
        super.clearRecentDocuments(sender)
        recents.clear()
    }

    func renameRecentProject(_ project: RecentProject, to name: String) throws {
        // Capture the system list before its bookmarks follow the move.
        let urls = recentDocumentURLs
        let destination = try recents.rename(project, to: name)
        if destination != project.url {
            updateSystemRecents(urls.map { $0.standardizedFileURL == project.id ? destination : $0 })
        }
    }

    func removeRecentProject(_ project: RecentProject) {
        recents.remove(project)
        updateSystemRecents(recentDocumentURLs.filter { $0.standardizedFileURL != project.id })
    }

    private func updateSystemRecents(_ urls: [URL]) {
        guard urls != recentDocumentURLs else { return }
        // AppKit only exposes Clear All. Rebuild its list without replaying
        // those operations into the independent library.
        super.clearRecentDocuments(nil)
        _ = recentDocumentURLs
        for url in urls.reversed() { super.noteNewRecentDocumentURL(url) }
    }

    override var defaultType: String? { CascantoDocument.typeName }
    override func documentClass(forType typeName: String) -> AnyClass? { CascantoDocument.self }
    override func typeForContents(of url: URL) throws -> String {
        if Project.recognizes(url) { return CascantoDocument.typeName }
        return try super.typeForContents(of: url)
    }

    func showStartWindow(openUntitledIfEmpty: Bool = true) {
        recents.refresh()
        if let browser {
            browser.makeKeyAndOrderFront(nil)
            return
        }
        if openUntitledIfEmpty && recents.projects.isEmpty && recents.folders.isEmpty {
            if Preferences.shared.showExample {
                create([Example.daybreak.file], isExample: true)
            } else {
                create()
            }
            return
        }
        let view = RecentProjects(documents: self)
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: view.initialSize),
            styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
        window.title = CascantoApp.name
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.contentView = NSHostingView(rootView: view)
        window.contentMinSize = NSSize(width: 480, height: 310)
        window.center()
        browser = window
        window.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) { browser = nil }

    @discardableResult func create(_ files: [SongFile] = [], isExample: Bool = false) -> CascantoDocument {
        let doc = CascantoDocument()
        doc.fileType = CascantoDocument.typeName
        doc.player.project = Preferences.shared.newProject(files)
        doc.player.inspector = Preferences.shared.showInspector
        if let name = files.first?.name { doc.displayName = name }
        addDocument(doc)
        doc.makeWindowControllers()
        doc.showWindows()
        browser?.close()
        if !files.isEmpty && !isExample { doc.updateChangeCount(.changeDone) }
        if files.isEmpty {
            // Wait until AppKit has finished launching and activated the new window.
            DispatchQueue.main.async { GettingStarted.showIfNeeded() }
        }
        return doc
    }
    override func openDocument(
        withContentsOf url: URL, display displayDocument: Bool,
        completionHandler: @escaping (NSDocument?, Bool, (any Error)?) -> Void
    ) {
        if SongFile.recognizes(url) {
            do { completionHandler(create([try SongFile(url: url)]), false, nil) } catch {
                completionHandler(nil, false, error)
            }
        } else {
            super.openDocument(withContentsOf: url, display: displayDocument) {
                [weak self] document, alreadyOpen, error in
                if displayDocument, document != nil {
                    self?.recents.note(url)
                    self?.browser?.close()
                }
                completionHandler(document, alreadyOpen, error)
            }
        }
    }

    func open(_ url: URL) {
        openDocument(withContentsOf: url, display: true) { _, _, error in
            if let error { NSApp.presentError(error) }
        }
    }

    @objc func choose(_ sender: Any?) {
        let panel = NSOpenPanel()
        if let folder = Preferences.shared.availableDirectory { panel.directoryURL = folder }
        panel.allowedContentTypes = SongFile.types + [UTType(exportedAs: CascantoDocument.typeName)]
        panel.allowsMultipleSelection = true
        guard panel.runModal() == .OK else { return }
        for url in panel.urls { open(url) }
    }
}

@MainActor final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate, NSMenuItemValidation {
    let documents: Documents
    // A bare SwiftPM executable has no updatable application bundle.
    private let updates =
        Bundle.main.bundleURL.pathExtension == "app"
        ? SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: nil, userDriverDelegate: nil) : nil
    private var player: Player? { (documents.currentDocument as? CascantoDocument)?.player }
    init(_ documents: Documents) { self.documents = documents }
    // Finder can still be opening a document when launch finishes. Let AppKit
    // tell us when it actually needs an untitled window.
    func applicationOpenUntitledFile(_ sender: NSApplication) -> Bool {
        if let path = ProcessInfo.processInfo.environment["CASCANTO_OPEN"] {
            documents.open(URL(fileURLWithPath: path))
        } else {
            documents.showStartWindow()
        }
        return true
    }
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.activate(ignoringOtherApps: true)
    }
    @objc private func settings(_ item: NSMenuItem) {
        PreferencesPanel.show(about: item.tag == 1, updater: updates?.updater)
    }
    @objc private func new(_ item: NSMenuItem) { documents.create() }
    @objc private func gettingStarted(_ item: NSMenuItem) { GettingStarted.show() }
    @objc private func sample(_ item: NSMenuItem) {
        if let example = item.representedObject as? Example { documents.create([example.file], isExample: true) }
    }
    @objc private func showRecents() { documents.showStartWindow(openUntitledIfEmpty: false) }
    @objc private func recent(_ item: NSMenuItem) {
        if let url = item.representedObject as? URL { documents.open(url) }
    }
    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        documents.recents.refresh()
        for project in documents.recents.projects {
            let url = project.url
            let item = menu.addItem(withTitle: url.lastPathComponent, action: #selector(recent), keyEquivalent: "")
            item.target = self
            item.representedObject = url
        }
        if menu.items.isEmpty { menu.addItem(withTitle: "No Recent Projects", action: nil, keyEquivalent: "") }
    }
    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        guard item.action == #selector(command) else { return true }
        if PreferencesPanel.window?.isKeyWindow == true || player?.hasEditorSheet == true { return false }
        if item.tag == 15 || item.tag == 16 { return player?.canShowExport == true }
        if item.tag == 17 {
            item.title = player?.editing == true ? "Done Editing Notes" : "Edit Notes"
            return player?.song != nil
        }
        return true
    }

    @objc private func command(_ item: NSMenuItem) {
        guard let p = player else { return }
        switch item.tag {
        case 1: p.toggle()
        case 2: p.jump(-1)
        case 3: p.jump(1)
        case 4: p.seek(0)
        case 5: p.settings.repeatSong.toggle()
        case 6: p.inspector.toggle()
        case 7: p.playlist.toggle()
        case 8: p.settings.showSummary.toggle()
        case 9: p.chooseBank()
        case 10: p.chooseFiles()
        case 11: p.settings.rate = min(2, p.settings.rate + 0.05)
        case 12: p.settings.rate = max(0.25, p.settings.rate - 0.05)
        case 13: p.seek(p.time() - 5)
        case 14: p.seek(p.time() + 5)
        case 15: p.showExport(.mp4)
        case 16: p.showExport(.midi)
        case 17:
            if p.song != nil {
                p.editing.toggle()
                NSApp.keyWindow?.toolbar?.validateVisibleItems()
            }
        default: break
        }
    }

    func makeMenu() -> NSMenu {
        let menu = MainMenu()
        func group(_ name: String, in root: NSMenu) -> NSMenu {
            let sub = NSMenu(title: name)
            root.addItem(withTitle: name, action: nil, keyEquivalent: "").submenu = sub
            return sub
        }
        let name = CascantoApp.name
        let app = group(name, in: menu)
        let about = app.addItem(withTitle: "About \(name)", action: #selector(settings), keyEquivalent: "")
        about.target = self
        about.tag = 1
        if let updates {
            app.addItem(
                withTitle: "Check for Updates…", action: #selector(SPUStandardUpdaterController.checkForUpdates(_:)),
                keyEquivalent: ""
            ).target = updates
        }
        app.addItem(.separator())
        app.addItem(withTitle: "Settings…", action: #selector(settings), keyEquivalent: ",").target = self
        app.addItem(.separator())
        app.addItem(withTitle: "Hide \(name)", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        app.addItem(withTitle: "Quit \(name)", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        let file = group("File", in: menu)
        file.addItem(withTitle: "New Project", action: #selector(new), keyEquivalent: "n").target = self
        file.addItem(withTitle: "Open Song or Project…", action: #selector(Documents.choose), keyEquivalent: "o")
            .target = documents
        group("Open Recent", in: file).delegate = self
        file.addItem(withTitle: "Show Recent Projects", action: #selector(showRecents), keyEquivalent: "").target = self
        let samples = group("Examples", in: file)
        for example in Example.allCases {
            let item = samples.addItem(withTitle: example.rawValue, action: #selector(sample), keyEquivalent: "")
            item.target = self
            item.representedObject = example
        }
        func action(_ m: NSMenu, _ title: String, _ tag: Int, _ key: String, _ mods: NSEvent.ModifierFlags = .command) {
            let item = m.addItem(withTitle: title, action: #selector(command), keyEquivalent: key)
            item.target = self
            item.tag = tag
            item.keyEquivalentModifierMask = mods
        }
        action(file, "Add Songs to Playlist…", 10, "p")
        action(file, "Add SoundFonts…", 9, "d")
        file.addItem(.separator())
        file.addItem(withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        file.addItem(withTitle: "Save", action: #selector(NSDocument.save(_:)), keyEquivalent: "s")
        file.addItem(withTitle: "Save As…", action: #selector(NSDocument.saveAs(_:)), keyEquivalent: "S")
        action(file, "Export MP4…", 15, "e")
        action(file, "Export MIDI…", 16, "e", [.command, .shift])
        let edit = group("Edit", in: menu)
        for (name, key) in [
            ("Undo", "z"), ("Redo", "Z"), ("Cut", "x"), ("Copy", "c"), ("Paste", "v"), ("Select All", "a"),
        ] {
            edit.addItem(
                withTitle: name,
                action: NSSelectorFromString(name == "Select All" ? "selectAll:" : name.lowercased() + ":"),
                keyEquivalent: key)
        }
        edit.addItem(.separator())
        edit.addItem(withTitle: "Adjust Note…", action: #selector(NoteCanvas.adjustNote), keyEquivalent: "")
        edit.addItem(withTitle: "Match Nearby Velocity", action: #selector(NoteCanvas.matchVelocity), keyEquivalent: "")
        edit.addItem(withTitle: "Split Note at Playhead", action: #selector(NoteCanvas.splitNote(_:)), keyEquivalent: "t")
        edit.addItem(withTitle: "Duplicate Note", action: #selector(NoteCanvas.duplicateNote), keyEquivalent: "D")
        for (label, command, key) in [
            ("Add Note at Playhead", #selector(NoteCanvas.insertAtCursor), "n"),
            ("Delete Note", #selector(NoteCanvas.deleteSelection), ""),
            ("Select Previous Note", #selector(NoteCanvas.previousNote), "["),
            ("Select Next Note", #selector(NoteCanvas.nextNote), "]"),
        ] {
            edit.addItem(withTitle: label, action: command, keyEquivalent: key).keyEquivalentModifierMask = []
        }
        edit.addItem(.separator())
        edit.addItem(withTitle: "Expand Track", action: #selector(NoteCanvas.toggleFocusedTrack(_:)), keyEquivalent: "")
        edit.addItem(withTitle: "Select First Note", action: #selector(NoteCanvas.selectFirstNote(_:)), keyEquivalent: "")
        edit.addItem(withTitle: "Copy Track Notes", action: #selector(NoteCanvas.copyTrackNotes(_:)), keyEquivalent: "")
        edit.addItem(withTitle: "New Note Velocity…", action: #selector(NoteCanvas.newNoteVelocity), keyEquivalent: "")
        let playback = group("Playback", in: menu)
        action(playback, "Play / Pause", 1, " ", [])
        let left = String(UnicodeScalar(NSLeftArrowFunctionKey)!)
        let right = String(UnicodeScalar(NSRightArrowFunctionKey)!)
        action(playback, "Previous Measure", 2, left, [])
        action(playback, "Next Measure", 3, right, [])
        action(playback, "Back 5 Seconds", 13, left, .shift)
        action(playback, "Forward 5 Seconds", 14, right, .shift)
        action(playback, "Return to Start", 4, "0")
        action(playback, "Repeat Song", 5, "l")
        action(playback, "Faster", 11, "=")
        action(playback, "Slower", 12, "-")
        let view = group("View", in: menu)
        action(view, "Edit Notes", 17, "e", [.option, .command])
        action(view, "Project Inspector", 6, "i")
        action(view, "Playlist", 7, "j")
        action(view, "Toggle Summary", 8, "b")
        view.addItem(
            withTitle: "Enter Full Screen", action: #selector(NSWindow.toggleFullScreen(_:)), keyEquivalent: "f"
        ).keyEquivalentModifierMask = [.control, .command]
        let window = group("Window", in: menu)
        window.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        window.addItem(withTitle: "Zoom", action: #selector(NSWindow.performZoom(_:)), keyEquivalent: "")
        NSApp.windowsMenu = window
        let help = group("Help", in: menu)
        help.addItem(withTitle: "Getting Started…", action: #selector(gettingStarted), keyEquivalent: "?").target = self
        NSApp.helpMenu = help
        return menu
    }
}

final class MainMenu: NSMenu {
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        // Keep typing, navigation, and note edits in the first responder.
        let character = event.charactersIgnoringModifiers?.lowercased()
        let noteCommand = character == "n" || character == "[" || character == "]"
        let arrow = event.specialKey == .leftArrow || event.specialKey == .rightArrow
        if event.modifierFlags.isDisjoint(with: [.command, .control, .option]),
            noteCommand || arrow || character == " " {
            let eligible = MainActor.assumeIsolated { [target = event.window] in
                guard let window = target ?? NSApp.keyWindow, window.isKeyWindow,
                    let studio = window.windowController as? StudioWindow, studio.acceptsPlaybackKeys
                else { return false }
                let canvas = window.firstResponder as? NoteCanvas
                if noteCommand { return canvas != nil }
                return !arrow || canvas?.hasSelection != true
            }
            if !eligible { return false }
        }
        return super.performKeyEquivalent(with: event)
    }
}

final class StudioWindow: NSWindowController, NSToolbarDelegate, NSToolbarItemValidation {
    private weak var player: Player?
    private let shorts = NSToolbarItem.Identifier("Shorts")
    private let add = NSToolbarItem.Identifier("AddMIDI")
    private let export = NSToolbarItem.Identifier("ExportMovie")
    private let edit = NSToolbarItem.Identifier("EditNotes")
    private let inspect = NSToolbarItem.Identifier("ShowInspector")

    fileprivate var acceptsPlaybackKeys: Bool {
        guard let window, window.attachedSheet == nil, NSApp.modalWindow == nil else { return false }
        // Rename can leave the document key with a first responder in its popover.
        guard let view = window.firstResponder as? NSView else { return true }
        return view.window === window && !(view is NSText)
    }

    func installToolbar(_ player: Player) {
        self.player = player
        let toolbar = NSToolbar(identifier: "StudioToolbar")
        toolbar.displayMode = .iconOnly
        toolbar.delegate = self
        toolbar.allowsUserCustomization = true
        toolbar.autosavesConfiguration = true
        window?.toolbarStyle = .unified
        window?.toolbar = toolbar
        // Upgrade a saved pre-Shorts arrangement once. Future removals through
        // Customize Toolbar should still be respected.
        let migrated = "StudioToolbarIncludesShorts"
        if !UserDefaults.standard.bool(forKey: migrated) {
            let ids = toolbar.items.map(\.itemIdentifier)
            if !ids.contains(shorts), let index = ids.firstIndex(of: add) {
                toolbar.insertItem(withItemIdentifier: shorts, at: index)
                toolbar.insertItem(withItemIdentifier: .space, at: index + 1)
            }
            UserDefaults.standard.set(true, forKey: migrated)
        }
        // Move only the old standard cluster. Respect removed or rearranged items.
        let grouped = "StudioToolbarGroupsExports"
        if !UserDefaults.standard.bool(forKey: grouped) {
            let ids = toolbar.items.map(\.itemIdentifier)
            if let index = ids.firstIndex(of: shorts), ids[index...].starts(with: [shorts, .space, add, export]) {
                toolbar.removeItem(at: index + 3)
                toolbar.insertItem(withItemIdentifier: export, at: index)
            }
            UserDefaults.standard.set(true, forKey: grouped)
        }
    }
    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [.flexibleSpace, export, shorts, .space, add, inspect, .space, edit]
    }
    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [export, shorts, add, edit, inspect, .flexibleSpace, .space]
    }
    func toolbar(
        _ toolbar: NSToolbar, itemForItemIdentifier id: NSToolbarItem.Identifier,
        willBeInsertedIntoToolbar flag: Bool
    ) -> NSToolbarItem? {
        let item = NSToolbarItem(itemIdentifier: id)
        let symbol: String
        switch id {
        case shorts, export:
            item.label = id == shorts ? "Shorts" : "Export"
            item.action = id == shorts ? #selector(showShorts) : #selector(showExport)
            item.target = self
            configureExport(item, observe: flag)
            return item
        case add:
            item.label = "Add Songs"
            item.toolTip = "Add Songs to playlist (⌘P)"
            symbol = "plus"
            item.action = #selector(choose)
        case edit:
            item.possibleLabels = ["Edit", "Done"]
            item.paletteLabel = "Edit Notes"
            item.visibilityPriority = .high
            item.action = #selector(toggleEditing)
            configureEdit(item)
            item.target = self
            return item
        case inspect:
            item.label = "Inspector"
            item.toolTip = "Show or hide project inspector (⌘I)"
            symbol = "sidebar.right"
            item.action = #selector(toggle)
        default: return nil
        }
        item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: item.label)
        item.target = self
        return item
    }
    private func configureExport(_ item: NSToolbarItem, observe: Bool) {
        // Only change the image. AppKit keeps the same glass button, grouping and action.
        let isShort = item.itemIdentifier == shorts
        let progress: Double? = withObservationTracking {
            guard observe else { return nil }
            return isShort ? player?.shorts?.export.activeProgress : player?.export.activeProgress
        } onChange: { [weak self, weak item] in
            Task { @MainActor in
                if let item { self?.configureExport(item, observe: true) }
            }
        }
        if let progress {
            let percent = progress.formatted(.percent.precision(.fractionLength(0)))
            item.toolTip = isShort ? "Show Shorts export progress (\(percent))" : "Show export progress (\(percent))"
            item.image = Self.progressIcon(progress)
            item.image?.accessibilityDescription = item.toolTip
        } else if isShort {
            item.toolTip = "Open Shorts Editor"
            // YouTube's monochrome navigation icon from support.google.com/youtube/answer/10059070.
            if let image = NSImage(contentsOf: Assets.root.appendingPathComponent("Shorts.png")) {
                image.size = NSSize(width: 18 * image.size.width / image.size.height, height: 18)
                image.isTemplate = true
                image.accessibilityDescription = item.label
                item.image = image
            }
        } else {
            item.toolTip = "Export MP4 (⌘E) or MIDI (⇧⌘E)"
            item.image = NSImage(systemSymbolName: "square.and.arrow.up", accessibilityDescription: item.label)
        }
    }

    private static func progressIcon(_ progress: Double) -> NSImage {
        let image = NSImage(size: NSSize(width: 18, height: 18), flipped: false) { rect in
            let circle = NSBezierPath(ovalIn: rect.insetBy(dx: 1.5, dy: 1.5))
            circle.lineWidth = 2.5
            NSColor.black.withAlphaComponent(0.22).setStroke()
            circle.stroke()

            let arc = NSBezierPath()
            arc.lineWidth = circle.lineWidth
            arc.lineCapStyle = .round
            arc.appendArc(
                withCenter: NSPoint(x: rect.midX, y: rect.midY), radius: 7.5,
                startAngle: 90, endAngle: 90 - 360 * progress, clockwise: true)
            NSColor.black.setStroke()
            arc.stroke()
            return true
        }
        image.isTemplate = true
        return image
    }

    private func configureEdit(_ item: NSToolbarItem) {
        let active = player?.editing == true
        let label = active ? "Done" : "Edit"
        guard item.title != label else { return }
        item.label = label
        item.title = label
        item.toolTip = active ? "Return to performance (⌥⌘E)" : "Edit notes (⌥⌘E)"
        if #available(macOS 26, *) { item.style = active ? .prominent : .plain }
    }
    func validateToolbarItem(_ item: NSToolbarItem) -> Bool {
        if item.itemIdentifier == shorts { return player?.canShowShorts == true }
        if item.itemIdentifier == export { return player?.canShowExport == true }
        if item.itemIdentifier == edit {
            configureEdit(item)
            return player?.song != nil
        }
        return true
    }
    @objc private func toggleEditing() {
        guard let player, player.song != nil else { return }
        player.editing.toggle()
        window?.toolbar?.validateVisibleItems()
    }
    @objc private func showShorts() {
        player?.showShorts(projectName: (document as? CascantoDocument)?.projectName)
    }
    @objc private func choose() { player?.chooseFiles() }
    @objc private func showExport() { player?.showExport() }
    @objc private func toggle() { player?.inspector.toggle() }
}
