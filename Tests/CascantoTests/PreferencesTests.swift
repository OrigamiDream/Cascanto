import AppKit
import Testing

@testable import Cascanto

@MainActor struct PreferencesTests {
    private let suite = "CascantoTests.\(UUID().uuidString)"
    private var store: UserDefaults { UserDefaults(suiteName: suite)! }

    @Test func settingsUsesOneNonmodalWindowForMenuActions() throws {
        _ = NSApplication.shared
        // A regression to runModal would block this test as well as SwiftUI menu actions.
        let timeout = Timer(timeInterval: 1, repeats: false) { _ in
            MainActor.assumeIsolated {
                Issue.record("Settings entered a modal event loop")
                NSApp.stopModal()
            }
        }
        RunLoop.main.add(timeout, forMode: .modalPanel)
        defer {
            timeout.invalidate()
            PreferencesPanel.window?.close()
        }

        PreferencesPanel.show(about: false, updater: nil)
        let window = try #require(PreferencesPanel.window)
        let tabs = try #require(window.contentViewController as? PreferencesPanel)
        #expect(window.isVisible && NSApp.modalWindow == nil)
        PreferencesPanel.show(about: true, updater: nil)
        #expect(PreferencesPanel.window === window)
        #expect(tabs.tabView.selectedTabViewItem?.identifier as? String == "About")
        PreferencesPanel.show(about: false, updater: nil)
        #expect(tabs.tabView.selectedTabViewItem?.identifier as? String == "General")
        window.close()
        #expect(PreferencesPanel.window == nil)
    }

    @Test func onlyNewProjectsInheritPreviewSettings() throws {
        defer { store.removePersistentDomain(forName: suite) }
        let preferences = Preferences(store: store)
        let original = preferences.newProject([Example.afterglow.file])
        let saved = try original.encoded()
        let preview = preferences.makePreview()
        preview.settings.chooseStyle(.duet)
        preview.settings.score.bars = 4
        preview.settings.divider = 0.35
        preview.settings.rate = 0.75
        preview.settings.soundFont = URL(fileURLWithPath: "/tmp/Piano.sf2")
        preview.settings.instruments = .single
        preview.settings.preset = 12

        let restored = Preferences(store: store)
        let blank = restored.newProject()
        #expect(blank.files.isEmpty && blank.selected == 0)
        #expect(blank.settings == preview.settings)
        let imported = restored.newProject(original.files)
        #expect(imported.files == original.files)
        #expect(imported.settings == preview.settings)
        #expect(try Project.read(saved).settings == Settings())

        preview.settings = Settings()
        #expect(restored.newProject().settings == Settings())
        #expect(imported.settings.style == .duet)
        #expect(original.settings == Settings())
    }

    @Test func damagedOrOutOfRangeDefaultsFallBackToFactorySettings() throws {
        defer { store.removePersistentDomain(forName: suite) }
        let preferences = Preferences(store: store)
        store.set(Data([0x01]), forKey: "projectDefaults")
        #expect(preferences.newProject().settings == Settings())
        var invalid = Settings()
        invalid.look.palette.removeAll()
        store.set(try PropertyListEncoder().encode(invalid), forKey: "projectDefaults")
        #expect(preferences.newProject().settings == Settings())
    }

    @Test func soundFontsPersistAsCopiesAndRemainAvailableToSavedProjects() async throws {
        defer { store.removePersistentDomain(forName: suite) }
        let manager = FileManager.default
        let folder = URL.temporaryDirectory.appending(component: suite, directoryHint: .isDirectory)
        let library = folder.appending(component: "Library", directoryHint: .isDirectory)
        try manager.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: folder) }
        let source = folder.appending(component: "Grand ♯.SF2")
        try manager.copyItem(at: PianoBank.jv1080.url, to: source)

        let preferences = Preferences(store: store, soundFontDirectory: library)
        let piano = try await preferences.addSoundFont(source)
        #expect(piano == library.appending(component: source.lastPathComponent))
        #expect(manager.contentsEqual(atPath: source.path, andPath: piano.path))
        #expect(try await preferences.addSoundFont(source) == piano)
        let dls = try await preferences.addSoundFont(PianoBank.system.url)
        #expect(dls.deletingLastPathComponent() == library)
        #expect(preferences.soundFonts == [piano, dls])
        #expect(preferences.newProject().settings == Settings())
        try manager.removeItem(at: source)

        let restored = Preferences(store: store, soundFontDirectory: library)
        #expect(restored.soundFonts == [piano, dls])
        let preview = restored.makePreview()
        preview.settings.preset = 5
        preview.settings.bankChoice = .file(piano)
        #expect(preview.settings.instruments == .automatic && preview.settings.preset == 0)
        preview.settings.preset = 3
        let project = restored.newProject()
        let saved = try project.encoded()

        restored.removeSoundFont(piano)
        #expect(Preferences(store: store, soundFontDirectory: library).soundFonts == [dls])
        #expect(restored.newProject().settings == project.settings)
        let reopened = try Project.read(saved)
        #expect(reopened.settings.bankChoice == .file(piano))
        #expect(reopened.settings.resolvedSoundFont == piano && reopened.settings.preset == 3)
        #expect(manager.contentsEqual(atPath: PianoBank.jv1080.url.path, andPath: piano.path))
        preview.settings.bankChoice = .builtIn(.system)
        #expect(preview.settings.selectedBank == .system && preview.settings.preset == 0)
        #expect(project.settings.bankChoice == .file(piano))
    }

    @Test func priorityDragPreviewsDisplacementAndCommitsOneMove() throws {
        defer { store.removePersistentDomain(forName: suite) }
        let files = ["Piano.sfz", "Strings.sf3", "Drums.sf2", "Bass.dls"].map { URL(filePath: "/tmp/" + $0) }
        let preferences = Preferences(store: store)
        let preview = preferences.makePreview()
        preview.settings.soundFontPriority = files
        let down = SoundFontDrag(source: 0, count: 4, translation: 70, rowHeight: 32)
        #expect(down.destination == 2)
        #expect(files.indices.map(down.offset) == [70, -32, -32, 0])
        #expect(preferences.newProject().settings.soundFontPriority == files)
        preview.settings.moveSoundFont(files[0], to: down.destination)
        #expect(preferences.newProject().settings.soundFontPriority == [files[1], files[2], files[0], files[3]])

        let up = SoundFontDrag(source: 2, count: 4, translation: -100, rowHeight: 32)
        #expect(up.destination == 0)
        #expect(files.indices.map(up.offset) == [32, 32, -64, 0])
        preview.settings.moveSoundFont(files[0], to: up.destination)
        #expect(preferences.newProject().settings.soundFontPriority == files)
        #expect(SoundFontDrag(source: 1, count: 4, translation: 10, rowHeight: 32).destination == 1)
    }

    @Test func differentBanksWithTheSameNameNeverOverwriteAnExistingCopy() async throws {
        defer { store.removePersistentDomain(forName: suite) }
        let manager = FileManager.default
        let folder = URL.temporaryDirectory.appending(component: suite, directoryHint: .isDirectory)
        let library = folder.appending(component: "Library", directoryHint: .isDirectory)
        try manager.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: folder) }
        let source = folder.appending(component: "Piano.sf2")
        let preferences = Preferences(store: store, soundFontDirectory: library)
        try manager.createSymbolicLink(at: source, withDestinationURL: PianoBank.jv1080.url)
        let first = try await preferences.addSoundFont(source)
        try manager.removeItem(at: source)
        #expect(try first.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true)

        var modified = try Data(contentsOf: PianoBank.jv1080.url)
        let name = try #require(modified.range(of: Data("Nice Piano".utf8)))
        modified.replaceSubrange(name, with: "Soft Piano".utf8)
        try modified.write(to: source)
        let second = try await preferences.addSoundFont(source)
        #expect(second.lastPathComponent == "Piano 2.sf2")
        #expect(manager.contentsEqual(atPath: first.path, andPath: PianoBank.jv1080.url.path))
        #expect(manager.contentsEqual(atPath: second.path, andPath: source.path))
        #expect(try await preferences.addSoundFont(source) == second)
        #expect(preferences.soundFonts == [first, second])
    }

    @Test func invalidBanksAndCopyFailuresLeaveTheRegistryUnchanged() async throws {
        defer { store.removePersistentDomain(forName: suite) }
        let folder = URL.temporaryDirectory.appending(component: suite, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let invalid = folder.appending(component: "Empty.sf2")
        try Data("Invalid".utf8).write(to: invalid)
        let remote = try #require(URL(string: "https://example.com/Piano.sf2"))
        let preferences = Preferences(store: store, soundFontDirectory: folder)
        for url in [invalid, remote, folder.appending(component: "Missing.dls"), folder.appending(component: "x.mid")] {
            await #expect(throws: (any Error).self) { try await preferences.addSoundFont(url) }
        }
        let blocked = Preferences(store: store, soundFontDirectory: invalid)
        await #expect(throws: (any Error).self) { try await blocked.addSoundFont(PianoBank.jv1080.url) }
        #expect(Preferences(store: store, soundFontDirectory: folder).soundFonts.isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == ["Empty.sf2"])
    }

    @Test func generalPreferencesPersistAndMissingFoldersFallBackToMacOS() throws {
        defer { store.removePersistentDomain(forName: suite) }
        let preferences = Preferences(store: store)
        #expect(!preferences.showExample && !preferences.showInspector)
        #expect(preferences.availableDirectory == nil)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        preferences.directory = folder
        preferences.showExample = true
        preferences.showInspector = true
        let restored = Preferences(store: store)
        #expect(restored.availableDirectory == folder)
        #expect(restored.showExample && restored.showInspector)
        try FileManager.default.removeItem(at: folder)
        #expect(restored.availableDirectory == nil)
        restored.directory = nil
        #expect(Preferences(store: store).directory == nil)
    }
}
