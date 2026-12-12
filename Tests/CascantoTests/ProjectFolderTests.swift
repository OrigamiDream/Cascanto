import Foundation
import Testing

@testable import Cascanto

final class ProjectFolderTests {
    private let documents = URL.temporaryDirectory.appending(component: UUID().uuidString, directoryHint: .isDirectory)
    private var destination: URL { documents.appending(component: "Cascanto", directoryHint: .isDirectory) }

    deinit { try? FileManager.default.removeItem(at: documents) }

    @Test @MainActor func firstSaveRespectsCustomFoldersAndReset() throws {
        let suite = "CascantoTests.\(UUID().uuidString)"
        let store = UserDefaults(suiteName: suite)!
        defer { store.removePersistentDomain(forName: suite) }
        let preferences = Preferences(store: store)
        preferences.directory = .temporaryDirectory
        #expect(preferences.firstSaveDirectory(in: documents) == .temporaryDirectory)
        preferences.directory = documents.appending(component: "Missing")
        #expect(preferences.firstSaveDirectory(in: documents) == nil)
        preferences.directory = nil
        #expect(preferences.availableDirectory == nil)
        #expect(!FileManager.default.fileExists(atPath: documents.path))
        #expect(preferences.firstSaveDirectory(in: documents) == destination)
    }

    @Test func createsFolderAndPreservesExistingProjects() throws {
        let directory = try ProjectFolder.prepare(in: documents)
        #expect(directory == destination)
        let file = directory.appending(component: "Daybreak.cascanto")
        let song = Example.daybreak.file
        try Project(files: [song]).encoded().write(to: file)
        #expect(try ProjectFolder.prepare(in: documents) == directory)
        #expect(try Project.read(Data(contentsOf: file)).files == [song])
    }

    @Test func nextSaveRecreatesAMissingFolder() throws {
        let directory = try ProjectFolder.prepare(in: documents)
        try FileManager.default.removeItem(at: directory)
        #expect(try ProjectFolder.prepare(in: documents) == directory)
        #expect(try directory.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true)
    }

    @Test func fileWithSameNameIsPreservedAndSaveCanRetry() throws {
        try FileManager.default.createDirectory(at: documents, withIntermediateDirectories: true)
        let file = documents.appending(component: "Cascanto", directoryHint: .notDirectory)
        let data = Data("Keep me".utf8)
        try data.write(to: file)
        #expect(throws: CocoaError.self) { try ProjectFolder.prepare(in: documents) }
        #expect(try Data(contentsOf: file) == data)
        try FileManager.default.removeItem(at: file)
        #expect(try ProjectFolder.prepare(in: documents) == destination)
    }

    @Test func readOnlyFolderRequiresAccess() throws {
        let manager = FileManager.default
        try manager.createDirectory(
            at: destination, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o555])
        defer { try? manager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: destination.path) }
        #expect(throws: CocoaError.self) { try ProjectFolder.prepare(in: documents) }
    }
}
