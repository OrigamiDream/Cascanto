import AppKit
import Metal
import Testing

@testable import Cascanto

private final class TestDocuments: NSDocumentController {
    var urls = [URL]()
    var limit = 10
    override var maximumRecentDocumentCount: Int { limit }
    override var recentDocumentURLs: [URL] { urls }
    override func clearRecentDocuments(_ sender: Any?) { urls.removeAll() }
    override func noteNewRecentDocumentURL(_ url: URL) { urls.insert(url, at: 0) }
}

struct RecentProjectsTests {
    @Test @MainActor func updateRestoresProjectsInOrderAndFollowsFinderMoves() throws {
        let suite = "CascantoTests.\(UUID().uuidString)"
        let store = UserDefaults(suiteName: suite)!
        defer { store.removePersistentDomain(forName: suite) }
        let folder = URL.temporaryDirectory.appending(component: suite, directoryHint: .isDirectory)
        let manager = FileManager.default
        try manager.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: folder) }
        let current = folder.appending(component: "Second.cascanto")
        let legacy = folder.appending(component: "First.miditrail")
        let moved = folder.appending(component: "First Take.miditrail")
        let deleted = folder.appending(component: "Deleted.cascanto")
        let song = folder.appending(component: "Import.mid")
        for url in [current, legacy, deleted, song] { try Data().write(to: url) }

        let documents = TestDocuments()
        documents.urls = [current, deleted, song, legacy, current]
        documents.restoreRecentProjects(from: store, build: "1")
        #expect(documents.urls == [current, deleted, song, legacy, current])
        try manager.moveItem(at: legacy, to: moved)
        try manager.removeItem(at: deleted)

        documents.urls = []
        documents.restoreRecentProjects(from: UserDefaults(suiteName: suite)!, build: "2")
        let expected = [current, moved].map(\.standardizedFileURL)
        #expect(documents.recentDocumentURLs.map(\.standardizedFileURL) == expected)
        documents.restoreRecentProjects(from: store, build: "2")
        #expect(documents.recentDocumentURLs.map(\.standardizedFileURL) == expected)

        // Clearing the list outside the app should also clear the backup on relaunch.
        documents.urls = []
        documents.restoreRecentProjects(from: store, build: "2")
        #expect(documents.recentDocumentURLs.isEmpty)
        documents.restoreRecentProjects(from: store, build: "3")
        #expect(documents.recentDocumentURLs.isEmpty)
    }

    @Test @MainActor func updateRespectsTheRecentLimitAndExplicitRemoval() throws {
        let suite = "CascantoTests.\(UUID().uuidString)"
        let store = UserDefaults(suiteName: suite)!
        defer { store.removePersistentDomain(forName: suite) }
        let first = URL.temporaryDirectory.appending(component: suite + ".cascanto")
        let second = first.deletingPathExtension().appendingPathExtension("miditrail")
        try Data().write(to: first)
        defer { try? FileManager.default.removeItem(at: first) }
        try Data().write(to: second)
        defer { try? FileManager.default.removeItem(at: second) }

        let documents = TestDocuments()
        documents.urls = [second, first]
        documents.restoreRecentProjects(from: store, build: "1")
        documents.urls = []
        documents.limit = 1
        defer { documents.limit = 10 }
        documents.restoreRecentProjects(from: store, build: "2")
        #expect(documents.recentDocumentURLs.map(\.standardizedFileURL) == [second.standardizedFileURL])
        documents.removeRecentProject(try #require(RecentProject.available(in: documents.recentDocumentURLs).first))
        documents.saveRecentProjects(to: store)
        documents.restoreRecentProjects(from: store, build: "3")
        #expect(documents.recentDocumentURLs.isEmpty)
    }

    @Test func onlyAvailableProjectsAppearInRecentOrder() throws {
        let folder = URL.temporaryDirectory.appending(component: UUID().uuidString, directoryHint: .isDirectory)
        let manager = FileManager.default
        try manager.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: folder) }

        let current = folder.appending(component: "Second Take.CASCANTO")
        let legacy = folder.appending(component: "First.Take.miditrail")
        let midi = folder.appending(component: "Import.mid")
        let missing = folder.appending(component: "Missing.cascanto")
        let directory = folder.appending(component: "Folder.cascanto", directoryHint: .isDirectory)
        try manager.createDirectory(at: directory, withIntermediateDirectories: false)
        try Example.daybreak.file.data.write(to: midi)
        try Project().encoded().write(to: current)
        try Project().encoded().write(to: legacy)

        #expect(RecentProject.available(in: []).isEmpty)
        #expect(RecentProject.available(in: [missing, midi, directory]).isEmpty)
        let projects = RecentProject.available(in: [current, missing, midi, legacy, directory, current])
        #expect(projects.map(\.url) == [current, legacy])
        #expect(projects.map(\.name) == ["Second Take", "First.Take"])
    }

    @Test @MainActor func renameKeepsContentsExtensionAndRecentOrder() throws {
        let folder = URL.temporaryDirectory.appending(component: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let original = folder.appending(component: "First.Take.miditrail.MIDITRAIL")
        let saved = try Project(files: [Example.daybreak.file]).encoded()
        try saved.write(to: original)
        let before = folder.appending(component: "Before.cascanto")
        let after = folder.appending(component: "After.mid")
        let documents = TestDocuments()
        documents.urls = [before, original, after]
        let project = try #require(RecentProject.available(in: documents.recentDocumentURLs).first)

        #expect(try documents.renameRecentProject(project, to: project.name) == original)
        let renamed = try documents.renameRecentProject(project, to: "  Take.2.miditrail  ")
        #expect(renamed == folder.appending(component: "Take.2.MIDITRAIL"))
        #expect(try Data(contentsOf: renamed) == saved)
        #expect(!FileManager.default.fileExists(atPath: original.path))
        #expect(documents.recentDocumentURLs == [before, renamed, after])
        #expect(RecentProject.available(in: documents.recentDocumentURLs).map(\.name) == ["Take.2"])
    }

    @Test @MainActor func failedRenamePreservesBothFilesAndRecents() throws {
        let folder = URL.temporaryDirectory.appending(component: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let original = folder.appending(component: "First.cascanto")
        let taken = folder.appending(component: "Second.cascanto")
        try Data("first".utf8).write(to: original)
        try Data("second".utf8).write(to: taken)
        let documents = TestDocuments()
        documents.urls = [original, taken]
        let project = try #require(RecentProject.available(in: documents.recentDocumentURLs).first)

        for name in [" ", ".cascanto", "..", "../Escape", "Nested/Name", "Bad:Name", "Second"] {
            #expect(throws: CocoaError.self) { try documents.renameRecentProject(project, to: name) }
        }
        #expect(try Data(contentsOf: original) == Data("first".utf8))
        #expect(try Data(contentsOf: taken) == Data("second".utf8))
        #expect(documents.recentDocumentURLs == [original, taken])
    }

    @Test @MainActor func removalOnlyForgetsTheSelectedProject() throws {
        let url = URL.temporaryDirectory.appending(component: UUID().uuidString + ".cascanto")
        defer { try? FileManager.default.removeItem(at: url) }
        let saved = try Project().encoded()
        try saved.write(to: url)
        let before = URL.temporaryDirectory.appending(component: "Before.cascanto")
        let after = URL.temporaryDirectory.appending(component: "After.miditrail")
        let documents = TestDocuments()
        documents.urls = [before, url, after, url]
        let project = try #require(RecentProject.available(in: [url]).first)
        documents.removeRecentProject(project)
        #expect(documents.recentDocumentURLs == [before, after])
        documents.urls = [url]
        documents.removeRecentProject(project)
        #expect(documents.recentDocumentURLs.isEmpty)
        #expect(try Data(contentsOf: url) == saved)
    }

    @Test func emptyAndDamagedProjectsHaveNoPreview() async throws {
        let url = URL.temporaryDirectory.appending(component: UUID().uuidString + ".cascanto")
        defer { try? FileManager.default.removeItem(at: url) }
        let renderer = ProjectPreviewRenderer()
        try Project().encoded().write(to: url)
        #expect(try await renderer.image(for: url) == nil)
        try Data("Damaged".utf8).write(to: url)
        await #expect(throws: (any Error).self) { try await renderer.image(for: url) }
    }

    @Test(arguments: [0.0, 1.0])
    func savedSinglePaneFillsThePreview(divider: Double) async throws {
        var project = Project(files: [Example.daybreak.file])
        project.settings.divider = divider
        let saved = try project.encoded()
        #expect(try Project.read(saved).settings.divider == divider)

        guard MTLCreateSystemDefaultDevice() != nil else { return }
        let url = URL.temporaryDirectory.appending(component: UUID().uuidString + ".cascanto")
        defer { try? FileManager.default.removeItem(at: url) }
        try saved.write(to: url)
        let image = try #require(await ProjectPreviewRenderer().image(for: url))
        let data = try #require(image.dataProvider?.data)
        let bytes = try #require(CFDataGetBytePtr(data))
        // At the left edge the roll starts dark and the keys end in a dark border.
        // Both pixels should be paper in a score-only preview.
        for row in [0, image.height - 1] {
            let blue = bytes[image.bytesPerRow * row]
            #expect(divider == 0 ? blue < 100 : blue > 225)
        }
    }

    @Test func previewUsesSelectedSongAndSavedAppearanceWithoutEditingProject() async throws {
        guard MTLCreateSystemDefaultDevice() != nil else { return }
        let url = URL.temporaryDirectory.appending(component: UUID().uuidString + ".cascanto")
        defer { try? FileManager.default.removeItem(at: url) }
        let damaged = SongFile(name: "Skipped", data: Data("MThd".utf8))
        var project = Project(files: [damaged, Example.afterglow.file], selected: 1)
        project.settings.look.background = Tint(0.9, 0.1, 0.1)
        let saved = try project.encoded()
        try saved.write(to: url)
        let image = try #require(await ProjectPreviewRenderer().image(for: url))
        let data = try #require(image.dataProvider?.data)
        let bytes = try #require(CFDataGetBytePtr(data))
        // Sample the BGRA score paper, then the left edge of the customized roll.
        #expect(bytes[0] > 225)
        let row = image.bytesPerRow * (image.height * 2 / 3)
        #expect(bytes[row + 2] > 200 && bytes[row + 1] < 60 && bytes[row] < 60)
        #expect(try Data(contentsOf: url) == saved)
    }
}
