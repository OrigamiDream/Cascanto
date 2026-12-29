import AppKit
import Sparkle
import SwiftUI

@MainActor @Observable final class Preferences {
    static let shared = Preferences()
    private let store: UserDefaults
    let soundFontLibrary: SoundFontLibrary

    var directory: URL? {
        didSet { store.set(directory?.path, forKey: "projectDirectory") }
    }
    var showExample: Bool {
        didSet { store.set(showExample, forKey: "showExampleOnLaunch") }
    }
    var showInspector: Bool {
        didSet { store.set(showInspector, forKey: "showInspectorInNewProjects") }
    }
    var fixedNoteVelocity: Int? {
        didSet { store.set(fixedNoteVelocity, forKey: "fixedNoteVelocity") }
    }
    private(set) var soundFonts: [URL] {
        didSet { store.set(soundFonts.map(\.lastPathComponent), forKey: "registeredSoundFonts") }
    }

    private(set) var soundFontPaths: [String: [String]] {
        didSet { store.set(soundFontPaths, forKey: "soundFontPaths") }
    }
    var soundFontTree: [SoundFontNode] {
        SoundFontNode.tree(files: soundFonts, paths: soundFontPaths)
    }

    init(store: UserDefaults = .standard, soundFontDirectory: URL = SoundFontLibrary.defaultDirectory) {
        soundFontLibrary = SoundFontLibrary(directory: soundFontDirectory)
        self.store = store
        directory = store.string(forKey: "projectDirectory").map { URL(fileURLWithPath: $0, isDirectory: true) }
        showExample = store.bool(forKey: "showExampleOnLaunch")
        showInspector = store.bool(forKey: "showInspectorInNewProjects")
        let velocity = store.integer(forKey: "fixedNoteVelocity")
        fixedNoteVelocity = (1...127).contains(velocity) ? velocity : nil
        soundFontPaths = store.dictionary(forKey: "soundFontPaths") as? [String: [String]] ?? [:]
        var seen = Set<String>()
        soundFonts = (store.stringArray(forKey: "registeredSoundFonts") ?? []).compactMap { name in
            guard !name.contains("/"), seen.insert(name).inserted else { return nil }
            let url = soundFontDirectory.appending(component: name, directoryHint: .notDirectory)
            return SoundFontLibrary.recognizes(url) ? url : nil
        }
    }

    func addSoundFont(_ source: URL) async throws -> URL {
        let url = try await soundFontLibrary.importFile(source)
        if !soundFonts.contains(url) { soundFonts.append(url) }
        return url
    }

    func addSoundFonts(_ urls: [URL]) async -> (files: [URL], selections: [URL], failures: [String]) {
        var files = [URL]()
        var selections = [URL]()
        var failures = [String]()
        for url in urls {
            do {
                let start = files.count
                for source in try await soundFontLibrary.sources(in: url) {
                    do {
                        let file = try await addSoundFont(source.file)
                        if !source.path.isEmpty { soundFontPaths[file.lastPathComponent] = source.path }
                        if files.count == start { selections.append(file) }
                        files.append(file)
                    } catch {
                        failures.append("\(source.file.lastPathComponent) — \(error.localizedDescription)")
                    }
                }
            } catch {
                failures.append("\(url.lastPathComponent) — \(error.localizedDescription)")
            }
        }
        return (files, selections, failures)
    }

    // A saved project can still need this copy after it leaves the menu.
    func removeSoundFont(_ url: URL) {
        soundFonts.removeAll { $0 == url }
        soundFontPaths[url.lastPathComponent] = nil
    }

    var availableDirectory: URL? {
        var isDirectory: ObjCBool = false
        guard let directory, FileManager.default.fileExists(atPath: directory.path, isDirectory: &isDirectory),
            isDirectory.boolValue
        else { return nil }
        return directory
    }

    func firstSaveDirectory(in documents: URL = .documentsDirectory) -> URL? {
        // A custom location keeps its normal macOS fallback if it becomes unavailable.
        if directory != nil { return availableDirectory }
        return ProjectFolder.saveDirectory(in: documents)
    }

    // Only new documents and the isolated example read these defaults. A saved
    // project always restores its own settings, including legacy bank choices.
    func newProject(_ files: [SongFile] = []) -> Project {
        var project = Project(files: files)
        if let data = store.data(forKey: "projectDefaults"),
            let settings = try? PropertyListDecoder().decode(Settings.self, from: data),
            (try? settings.validate()) != nil
        {
            project.settings = settings
        }
        return project
    }

    func makePreview() -> Player {
        let player = Player()
        player.project = newProject([Example.daybreak.file])
        player.changed = { [weak player, store] old in
            guard let settings = player?.settings, settings != old.settings,
                (try? settings.validate()) != nil, let data = try? PropertyListEncoder().encode(settings)
            else { return }
            store.set(data, forKey: "projectDefaults")
        }
        return player
    }
}

final class PreferencesPanel: NSTabViewController, NSWindowDelegate {
    private(set) static var window: NSWindow?
    private let preview = Preferences.shared.makePreview()

    static func show(about: Bool, updater: SPUUpdater?) {
        if let window, let tabs = window.contentViewController as? PreferencesPanel {
            if about {
                tabs.selectedTabViewItemIndex = tabs.tabViewItems.count - 1
            } else if tabs.selectedTabViewItemIndex == tabs.tabViewItems.count - 1 {
                tabs.selectedTabViewItemIndex = 0
            }
            window.makeKeyAndOrderFront(nil)
            return
        }
        let tabs = PreferencesPanel()
        tabs.tabStyle = .toolbar
        tabs.transitionOptions = []
        tabs.add("General", "gearshape", GeneralPreferences(), width: 500, height: 260)
        tabs.add("Projects", "pianokeys", ProjectPreferences(player: tabs.preview), width: 990, height: 570)
        tabs.add("SoundFonts", "waveform", SoundFontPreferences(), width: 540, height: 370)
        tabs.add("About", "info.circle", AboutPreferences(updater: updater), width: 500, height: 330)
        tabs.selectedTabViewItemIndex = about ? tabs.tabViewItems.count - 1 : 0

        // SwiftUI Menu actions (including bank and channel selections) need the
        // normal app event loop while the Settings window is open.
        let panel = NSWindow(
            contentRect: .zero, styleMask: [.titled, .closable], backing: .buffered, defer: false)
        panel.title = "Settings"
        panel.isReleasedWhenClosed = false
        panel.toolbarStyle = .preference
        panel.delegate = tabs
        panel.contentViewController = tabs
        tabs.resize(panel)
        panel.center()
        window = panel
        panel.makeKeyAndOrderFront(nil)
    }

    private func add(_ name: String, _ icon: String, _ content: some View, width: CGFloat, height: CGFloat) {
        let controller = NSHostingController(rootView: content)
        controller.sizingOptions = []
        controller.preferredContentSize = NSSize(width: width, height: height)
        let item = NSTabViewItem(viewController: controller)
        item.identifier = name
        item.label = name
        item.image = NSImage(systemSymbolName: icon, accessibilityDescription: name)
        addTabViewItem(item)
    }

    override func tabView(_ tabView: NSTabView, didSelect tabViewItem: NSTabViewItem?) {
        super.tabView(tabView, didSelect: tabViewItem)
        if let window = view.window { resize(window) }
    }

    private func resize(_ window: NSWindow) {
        guard var size = tabView.selectedTabViewItem?.viewController?.preferredContentSize else { return }
        let screen = window.screen?.visibleFrame ?? NSScreen.main?.visibleFrame ?? window.frame
        size.width = min(size.width, screen.width)
        let frame = window.frameRect(forContentRect: NSRect(origin: .zero, size: size))
        let width = frame.width
        let height = min(frame.height, screen.height)
        let x = min(max(screen.minX, window.frame.midX - width / 2), screen.maxX - width)
        let y = max(screen.minY, window.frame.maxY - height)
        window.setFrame(NSRect(x: x, y: y, width: width, height: height), display: true)
    }

    func windowWillClose(_ notification: Notification) {
        preview.cleanup()
        Self.window = nil
    }
}

private struct GeneralPreferences: View {
    @Bindable var preferences = Preferences.shared

    var body: some View {
        Form {
            Section {
                HStack {
                    Image(systemName: "folder.fill").font(.title2).foregroundStyle(.tint).accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Default project folder")
                        let path = preferences.directory.map { ($0.path as NSString).abbreviatingWithTildeInPath }
                            ?? "~/Documents/Cascanto"
                        Text(path)
                            .font(.caption).foregroundStyle(.secondary)
                            .lineLimit(1).truncationMode(.middle).help(path)
                    }
                    Spacer()
                    if preferences.directory != nil {
                        Button("Reset") { preferences.directory = nil }
                    }
                    Button("Choose…", action: chooseFolder)
                }
            } footer: {
                if preferences.directory == nil {
                    Text("Cascanto creates this folder the first time you save a project.")
                } else if preferences.availableDirectory == nil {
                    Text("This folder is unavailable. Cascanto will use the last folder you opened.")
                } else {
                    Text("Used when opening a file or saving a project for the first time.")
                }
            }
            Section("Workspace") {
                Toggle("Open Daybreak when there are no recent projects", isOn: $preferences.showExample)
                Toggle("Show the inspector in new projects", isOn: $preferences.showInspector)
            }
        }.formStyle(.grouped)
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.directoryURL = preferences.availableDirectory
        panel.prompt = "Choose"
        if panel.runModal() == .OK { preferences.directory = panel.url }
    }
}

private struct ProjectPreferences: View {
    let player: Player
    var body: some View {
        HStack(spacing: 0) {
            VStack(spacing: 0) {
                if let song = player.song {
                    Performance(player: player, song: song)
                    Transport(player: player, song: song, showsPlaylist: false)
                } else {
                    ProgressView("Preparing preview…").frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            Divider()
            Inspector(player: player, editingDefaults: true).frame(width: 325)
        }
        .onAppear { if player.song == nil { player.load() } }
        .onDisappear { player.pause() }
        .playerAlerts(player)
    }
}

private struct AboutPreferences: View {
    let updater: SPUUpdater?
    @State private var canCheck = false
    @State private var automatic = false

    var body: some View {
        VStack(spacing: 16) {
            VStack(spacing: 4) {
                Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 108, height: 108)
                Text(CascantoApp.name).font(.largeTitle.bold())
                Text("Version \(CascantoApp.version)").foregroundStyle(.secondary).textSelection(.enabled)
            }
            if let updater {
                Button("Check for Updates…") {
                    PreferencesPanel.window?.close()
                    updater.checkForUpdates()
                }
                .disabled(!canCheck)
                .onReceive(updater.publisher(for: \.canCheckForUpdates)) { canCheck = $0 }
                Toggle(
                    "Automatically check for updates",
                    isOn: Binding(
                        get: { automatic }, set: { updater.automaticallyChecksForUpdates = $0 }
                    )
                )
                .toggleStyle(.checkbox)
                .onReceive(updater.publisher(for: \.automaticallyChecksForUpdates)) { automatic = $0 }
            } else {
                Text("Updates are available in the macOS app bundle.").foregroundStyle(.secondary)
            }
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
