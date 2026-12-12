import Foundation
import Testing

@testable import Cascanto

@MainActor struct PreferencesTests {
    private let suite = "CascantoTests.\(UUID().uuidString)"
    private var store: UserDefaults { UserDefaults(suiteName: suite)! }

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

    @Test func generalPreferencesPersistAndMissingFoldersFallBackToMacOS() throws {
        defer { store.removePersistentDomain(forName: suite) }
        let preferences = Preferences(store: store)
        #expect(preferences.showExample && !preferences.showInspector)
        #expect(preferences.availableDirectory == nil)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        preferences.directory = folder
        preferences.showExample = false
        preferences.showInspector = true
        let restored = Preferences(store: store)
        #expect(restored.availableDirectory == folder)
        #expect(!restored.showExample && restored.showInspector)
        try FileManager.default.removeItem(at: folder)
        #expect(restored.availableDirectory == nil)
        restored.directory = nil
        #expect(Preferences(store: store).directory == nil)
    }
}
