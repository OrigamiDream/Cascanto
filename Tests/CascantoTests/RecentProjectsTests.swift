import AppKit
import Metal
import Testing

@testable import Cascanto

final class TestDocuments: NSDocumentController {
    var urls = [URL]()
    var limit = 10
    override var maximumRecentDocumentCount: Int { limit }
    override var recentDocumentURLs: [URL] { urls }
    override func clearRecentDocuments(_ sender: Any?) { urls.removeAll() }
    override func noteNewRecentDocumentURL(_ url: URL) { urls.insert(url, at: 0) }
}

struct RecentProjectsTests {
    @MainActor private final class Fixture {
        let suite = "CascantoTests.\(UUID().uuidString)"
        let directory: URL
        let preferences: UserDefaults
        var file: URL { directory.appending(component: "Library.plist") }

        init() throws {
            directory = URL.temporaryDirectory.appending(component: suite, directoryHint: .isDirectory)
            preferences = UserDefaults(suiteName: suite)!
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }

        func cleanup() {
            preferences.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }

        func write(_ name: String, data: Data = Data()) throws -> URL {
            let url = directory.appending(component: name)
            try data.write(to: url)
            return url
        }

        func load(_ urls: [URL] = []) -> RecentLibrary {
            RecentLibrary(file: file, importing: urls, preferences: preferences)
        }
    }

    @Test @MainActor func migrationMergesBookmarksOnceAndFollowsFinderMoves() throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let current = try fixture.write("Second.cascanto")
        let legacy = try fixture.write("First.miditrail")
        let moved = fixture.directory.appending(component: "First Take.miditrail")
        let deleted = try fixture.write("Deleted.cascanto")
        let song = try fixture.write("Import.mid")
        let bookmarks = try [legacy, current, deleted, song].map { try $0.bookmarkData() }
        fixture.preferences.set(bookmarks + [Data()], forKey: "recentProjectBookmarks")
        fixture.preferences.set(CascantoApp.version, forKey: "recentProjectsBuild")

        let library = fixture.load([current, song, current])
        #expect(library.projects.map(\.id) == [current, legacy, deleted].map(\.standardizedFileURL))
        let folder = try library.createFolder(named: "Piano", containing: [legacy.standardizedFileURL])
        try FileManager.default.moveItem(at: legacy, to: moved)
        try FileManager.default.removeItem(at: deleted)
        let restored = fixture.load([])
        #expect(restored.projects.map(\.id) == [current, moved].map(\.standardizedFileURL))
        #expect(restored.projects.last?.folderID == folder.id)
        restored.remove(try #require(restored.projects.first))
        #expect(fixture.load([current]).projects.map(\.id) == [moved.standardizedFileURL])
        restored.clear()
        let cleared = fixture.load([current, moved])
        #expect(cleared.projects.isEmpty && cleared.folders.isEmpty)
    }

    @Test @MainActor func historySurvivesDisabledAndTruncatedSystemLists() throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let documents = TestDocuments()
        documents.limit = 0
        let urls = try (1...60).map { try fixture.write("Song \($0).cascanto") }
        let library = fixture.load(documents.recentDocumentURLs)
        for url in urls { library.note(url) }
        let expected = urls.reversed().map(\.standardizedFileURL)
        #expect(library.projects.map(\.id) == expected)
        #expect(fixture.load([]).projects.map(\.id) == expected)
        documents.limit = 1
        documents.urls = [urls[0]]
        let restored = fixture.load(documents.recentDocumentURLs)
        #expect(restored.projects.map(\.id) == expected)
        restored.note(urls[0])
        restored.note(urls[0])
        #expect(restored.projects.map(\.id) == [urls[0].standardizedFileURL] + expected.dropLast())
    }

    @Test @MainActor func foldersPreserveRecencyAcrossMovesRenamesAndRelaunch() throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let urls = try (1...6).map { try fixture.write("Song \($0).cascanto") }
        let ids = urls.map(\.standardizedFileURL)
        let library = fixture.load(urls)
        let piano = try library.createFolder(named: "  Piano  ", containing: Set(ids.prefix(5)))
        let ensemble = try library.createFolder(named: "Duets")
        #expect(piano.name == "Piano")
        #expect(throws: CocoaError.self) { try library.createFolder(named: " piano") }
        #expect(throws: CocoaError.self) { try library.renameFolder(piano, to: " ") }
        #expect(throws: CocoaError.self) { try library.renameFolder(piano, to: "DUETS") }
        try library.renameFolder(piano, to: "Solo")
        library.move([ids[2], ids[5]], to: ensemble.id)
        library.move([ids[1]], to: nil)
        library.note(urls[4])
        let restored = fixture.load()
        #expect(restored.folders.map(\.name) == ["Solo", "Duets"])
        #expect(restored.projects.filter { $0.folderID == piano.id }.map(\.id) == [ids[4], ids[0], ids[3]])
        #expect(restored.projects.filter { $0.folderID == ensemble.id }.map(\.id) == [ids[2], ids[5]])
        #expect(restored.projects.filter { $0.folderID == nil }.map(\.id) == [ids[1]])
        restored.ungroup(piano)
        restored.move([ids[1]], to: piano.id)
        let ungrouped = fixture.load()
        #expect(ungrouped.folders.map(\.id) == [ensemble.id])
        #expect(ungrouped.projects.filter { $0.folderID == nil }.map(\.id) == [ids[4], ids[0], ids[1], ids[3]])
        #expect(urls.allSatisfy { FileManager.default.fileExists(atPath: $0.path) })
    }

    @Test @MainActor func openingAfterFinderMoveDoesNotLoseFolderOrDuplicateProject() throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let original = try fixture.write("Before.cascanto")
        let other = try fixture.write("Other.cascanto")
        let library = fixture.load([other, original])
        let folder = try library.createFolder(named: "Practice", containing: [original.standardizedFileURL])
        let moved = fixture.directory.appending(component: "After.cascanto")
        try FileManager.default.moveItem(at: original, to: moved)
        library.note(moved)
        #expect(library.projects.map(\.id) == [moved, other].map(\.standardizedFileURL))
        #expect(fixture.load().projects.first?.folderID == folder.id)
    }

    @Test @MainActor func unavailableProjectsReturnToTheirFoldersWhenReconnected() throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let url = try fixture.write("Offline.cascanto")
        let library = fixture.load([url])
        let group = try library.createFolder(named: "Scores", containing: [url.standardizedFileURL])
        try FileManager.default.removeItem(at: url)
        let offline = fixture.load()
        #expect(offline.projects.isEmpty)
        #expect(offline.folders.map(\.id) == [group.id])
        _ = try offline.createFolder(named: "Empty")
        try Data().write(to: url)
        let restored = fixture.load()
        #expect(restored.projects.first?.folderID == group.id)
        #expect(restored.folders.map(\.name) == ["Scores", "Empty"])
    }

    @Test @MainActor func localDragExcludesTheSelectionAndClippedCards() throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let files = try ["One", "Two", "Three"].map { try fixture.write($0 + ".cascanto") }
        let library = fixture.load(files)
        let first = try #require(library.projects.first)
        let ids = Set(library.projects.prefix(2).map(\.id))
        let folder = UUID()
        let drag = ProjectDrag()
        drag.viewport = CGRect(x: 0, y: 60, width: 400, height: 300)
        drag.frames = [
            .root: CGRect(x: 10, y: 5, width: 40, height: 40),
            .newFolder: CGRect(x: 350, y: 5, width: 40, height: 40),
            .folder(folder): CGRect(x: 0, y: 0, width: 400, height: 120),
            .project(first.id): CGRect(x: 0, y: 130, width: 400, height: 60),
            .project(library.projects[1].id): CGRect(x: 0, y: 200, width: 400, height: 60),
            .project(library.projects[2].id): CGRect(x: 0, y: 270, width: 400, height: 150),
        ]
        func point(_ x: CGFloat, _ y: CGFloat) -> ProjectDrag.Target? {
            drag.update(CGPoint(x: x, y: y), project: first, ids: ids)
            return drag.target
        }
        #expect(point(200, 145) == nil)
        #expect(point(200, 225) == nil)
        #expect(point(200, 300) == .project(library.projects[2].id))
        #expect(point(200, 350) == .project(library.projects[2].id))
        #expect(drag.scrollStep > 0)
        #expect(point(200, 380) == nil)
        #expect(point(200, 70) == .folder(folder))
        #expect(drag.scrollStep < 0)
        #expect(point(20, 20) == .root)
        #expect(point(360, 20) == .newFolder)
        #expect(point(200, 20) == nil)
        #expect(point(-1, 90) == nil)
        #expect(drag.ids == ids && drag.project?.id == first.id)
        drag.reset()
        #expect(drag.ids.isEmpty && drag.project == nil && drag.target == nil && drag.scrollStep == 0)
        #expect(library.projects.map(\.id) == files.map(\.standardizedFileURL))
    }

    @Test @MainActor func onlyAvailableProjectsAppearInRecentOrder() throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let current = try fixture.write("Second Take.CASCANTO", data: Project().encoded())
        let legacy = try fixture.write("First.Take.miditrail", data: Project().encoded())
        let midi = try fixture.write("Import.mid", data: Example.daybreak.file.data)
        let missing = fixture.directory.appending(component: "Missing.cascanto")
        let directory = fixture.directory.appending(component: "Folder.cascanto", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)

        let library = fixture.load([current, missing, midi, legacy, directory, current])
        library.note(midi)
        library.note(directory)
        library.note(missing)
        #expect(library.projects.map(\.url) == [current, legacy])
        #expect(library.projects.map(\.name) == ["Second Take", "First.Take"])
    }

    @Test @MainActor func renameKeepsContentsExtensionFolderAndRecentOrder() throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let saved = try Project(files: [Example.daybreak.file]).encoded()
        let original = try fixture.write("First.Take.miditrail.MIDITRAIL", data: saved)
        let before = try fixture.write("Before.cascanto")
        let after = try fixture.write("After.cascanto")
        let library = fixture.load([before, original, after])
        let project = try #require(library.projects.dropFirst().first)
        let folder = try library.createFolder(named: "Takes", containing: [project.id])
        #expect(try library.rename(project, to: project.name) == original)
        let renamed = try library.rename(project, to: "  Take.2.miditrail  ")
        #expect(renamed == fixture.directory.appending(component: "Take.2.MIDITRAIL"))
        #expect(try Data(contentsOf: renamed) == saved)
        #expect(!FileManager.default.fileExists(atPath: original.path))
        let restored = fixture.load()
        #expect(restored.projects.map(\.url) == [before, renamed, after])
        #expect(restored.projects[1].folderID == folder.id)
    }

    @Test @MainActor func failedRenamePreservesBothFilesAndRecents() throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let original = try fixture.write("First.cascanto", data: Data("first".utf8))
        let taken = try fixture.write("Second.cascanto", data: Data("second".utf8))
        let library = fixture.load([original, taken])
        let project = try #require(library.projects.first)
        for name in [" ", ".cascanto", "..", "../Escape", "Nested/Name", "Bad:Name", "Second"] {
            #expect(throws: CocoaError.self) { try library.rename(project, to: name) }
        }
        #expect(try Data(contentsOf: original) == Data("first".utf8))
        #expect(try Data(contentsOf: taken) == Data("second".utf8))
        #expect(library.projects.map(\.url) == [original, taken])
    }

    @Test @MainActor func removalOnlyForgetsTheSelectedProject() throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let saved = try Project().encoded()
        let url = try fixture.write("First.cascanto", data: saved)
        let before = try fixture.write("Before.cascanto")
        let after = try fixture.write("After.miditrail")
        let library = fixture.load([before, url, after, url])
        let project = try #require(library.projects.dropFirst().first)
        library.remove(project)
        #expect(fixture.load().projects.map(\.url) == [before, after])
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
