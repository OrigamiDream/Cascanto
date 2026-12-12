import Foundation
import Metal
import Testing

@testable import Cascanto

struct RecentProjectsTests {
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

    @Test func emptyAndDamagedProjectsHaveNoPreview() async throws {
        let url = URL.temporaryDirectory.appending(component: UUID().uuidString + ".cascanto")
        defer { try? FileManager.default.removeItem(at: url) }
        let renderer = ProjectPreviewRenderer()
        try Project().encoded().write(to: url)
        #expect(try await renderer.image(for: url) == nil)
        try Data("Damaged".utf8).write(to: url)
        await #expect(throws: (any Error).self) { try await renderer.image(for: url) }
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
