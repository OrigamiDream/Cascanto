import AppKit
import Observation

struct RecentFolder: Identifiable, Codable {
    let id: UUID
    var name: String
}

struct RecentProject: Identifiable, Codable {
    private(set) var url: URL
    private var bookmark: Data?
    fileprivate(set) var folderID: UUID?
    private(set) var modified: Date?
    fileprivate var available = false
    var id: URL { url }
    var name: String { url.deletingPathExtension().lastPathComponent }

    // Availability and timestamps belong to the current volume, not the archive.
    private enum CodingKeys: CodingKey { case url, bookmark, folderID }

    fileprivate init(url: URL, folderID: UUID? = nil) {
        self.url = url.standardizedFileURL
        self.folderID = folderID
        bookmark = try? url.bookmarkData()
        refresh()
    }

    fileprivate static func resolve(_ bookmark: Data) -> URL? {
        var stale = false
        return try? URL(
            resolvingBookmarkData: bookmark, options: [.withoutUI, .withoutMounting],
            bookmarkDataIsStale: &stale)
    }

    fileprivate mutating func refresh() {
        // Use a fresh URL to avoid cached file attributes. Only resolve a
        // bookmark if the stored path has stopped working.
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .contentModificationDateKey]
        let file = URL(fileURLWithPath: url.path, isDirectory: false)
        var values = try? file.resourceValues(forKeys: keys)
        if values == nil, let bookmark, let moved = Self.resolve(bookmark), Project.recognizes(moved),
            let attributes = try? moved.resourceValues(forKeys: keys), attributes.isRegularFile == true
        {
            url = moved.standardizedFileURL
            self.bookmark = (try? moved.bookmarkData()) ?? bookmark
            values = attributes
        }
        available = values?.isRegularFile == true
        modified = values?.contentModificationDate
    }

    fileprivate func destination(for newName: String) throws -> URL {
        if newName == name { return url }
        var stem = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        let suffix = "." + url.pathExtension
        if stem.lowercased().hasSuffix(suffix.lowercased()) {
            stem.removeLast(suffix.count)
            stem = stem.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard !stem.isEmpty, !stem.hasPrefix("."),
            stem.rangeOfCharacter(from: CharacterSet(charactersIn: "/:").union(.controlCharacters)) == nil
        else { throw CocoaError(.fileWriteInvalidFileName) }
        return url.deletingLastPathComponent().appending(component: stem + suffix, directoryHint: .notDirectory)
    }
}

/// AppKit's recent URLs seed the library once. Subsequent system limits, clears,
/// and application signature changes must not truncate Cascanto's history.
@MainActor @Observable final class RecentLibrary {
    private struct Archive: Codable {
        var projects: [RecentProject] = []
        var folders: [RecentFolder] = []
    }

    private let file: URL
    private var archive = Archive()
    var projects: [RecentProject] { archive.projects.filter(\.available) }
    var folders: [RecentFolder] { archive.folders }

    init(
        file: URL = URL.applicationSupportDirectory
            .appending(component: Bundle.main.bundleIdentifier ?? "org.cascanto.app", directoryHint: .isDirectory)
            .appending(component: "RecentProjects.plist"),
        importing systemURLs: @autoclosure () -> [URL], preferences: UserDefaults = .standard
    ) {
        self.file = file
        if FileManager.default.fileExists(atPath: file.path) {
            do {
                archive = try PropertyListDecoder().decode(Archive.self, from: Data(contentsOf: file))
                refresh()
                return
            } catch {
                // Keep an unreadable archive for recovery before starting over.
                do {
                    try FileManager.default.moveItem(at: file, to: file.appendingPathExtension(UUID().uuidString))
                } catch {
                    NSApp.presentError(error)
                    return
                }
            }
        }

        let bookmarks = preferences.array(forKey: "recentProjectBookmarks") as? [Data] ?? []
        var seen = Set<URL>()
        for url in systemURLs() + bookmarks.compactMap(RecentProject.resolve) {
            guard url.isFileURL, Project.recognizes(url), seen.insert(url.standardizedFileURL).inserted else {
                continue
            }
            archive.projects.append(RecentProject(url: url))
        }
        if save() {
            preferences.removeObject(forKey: "recentProjectBookmarks")
            preferences.removeObject(forKey: "recentProjectsBuild")
        }
    }

    @discardableResult private func save() -> Bool {
        do {
            try FileManager.default.createDirectory(
                at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try PropertyListEncoder().encode(archive).write(to: file, options: .atomic)
            return true
        } catch {
            NSApp.presentError(error)
            return false
        }
    }

    func refresh() {
        // Keep offline entries and their folders so reconnecting a drive restores them.
        var seen = Set<URL>()
        var moved = false
        var changed = false
        let refreshed = archive.projects.compactMap { old -> RecentProject? in
            var project = old
            project.refresh()
            moved = moved || project.url != old.url
            changed = changed || project.available != old.available || project.modified != old.modified
            return seen.insert(project.id).inserted ? project : nil
        }
        if moved || changed || refreshed.count != archive.projects.count { archive.projects = refreshed }
        if moved { save() }
    }

    func note(_ url: URL) {
        guard url.isFileURL, Project.recognizes(url) else { return }
        let id = url.standardizedFileURL
        if archive.projects.first?.id == id, archive.projects.first?.available == true { return }
        var project = RecentProject(url: url)
        guard project.available else { return }
        // Finder can move a grouped project and reopen it while Cascanto is
        // running. Match its bookmark before inserting an ungrouped duplicate.
        if !archive.projects.contains(where: { $0.id == id }), !folders.isEmpty { refresh() }
        if let index = archive.projects.firstIndex(where: { $0.id == id }) {
            project.folderID = archive.projects.remove(at: index).folderID
        }
        archive.projects.insert(project, at: 0)
        save()
    }

    func rename(_ project: RecentProject, to name: String) throws -> URL {
        let destination = try project.destination(for: name)
        guard destination != project.url else { return project.url }
        guard let index = archive.projects.firstIndex(where: { $0.id == project.id }) else {
            throw CocoaError(.fileNoSuchFile)
        }
        try FileManager.default.moveItem(at: project.url, to: destination)
        archive.projects[index] = RecentProject(url: destination, folderID: archive.projects[index].folderID)
        // A previously unavailable entry may have occupied the new name.
        let id = destination.standardizedFileURL
        archive.projects.removeAll { !$0.available && $0.id == id }
        save()
        return destination
    }

    func remove(_ project: RecentProject) {
        archive.projects.removeAll { $0.id == project.id }
        save()
    }

    func clear() {
        archive = Archive()
        save()
    }

    @discardableResult func createFolder(named name: String, containing ids: Set<URL> = [], id: UUID = UUID()) throws
        -> RecentFolder
    {
        let folder = RecentFolder(id: id, name: try folderName(name))
        archive.folders.append(folder)
        move(ids, to: folder.id)
        return folder
    }

    func renameFolder(_ folder: RecentFolder, to name: String) throws {
        guard let index = archive.folders.firstIndex(where: { $0.id == folder.id }) else { return }
        let name = try folderName(name, excluding: folder.id)
        archive.folders[index].name = name
        save()
    }

    private func folderName(_ name: String, excluding id: UUID? = nil) throws -> String {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { throw CocoaError(.fileWriteInvalidFileName) }
        guard !folders.contains(where: { $0.id != id && $0.name.localizedCaseInsensitiveCompare(name) == .orderedSame })
        else { throw CocoaError(.fileWriteFileExists) }
        return name
    }

    func move(_ ids: Set<URL>, to folderID: UUID?) {
        if let folderID, !folders.contains(where: { $0.id == folderID }) { return }
        for index in archive.projects.indices where ids.contains(archive.projects[index].id) {
            archive.projects[index].folderID = folderID
        }
        save()
    }

    func ungroup(_ folder: RecentFolder) {
        archive.folders.removeAll { $0.id == folder.id }
        for index in archive.projects.indices where archive.projects[index].folderID == folder.id {
            archive.projects[index].folderID = nil
        }
        save()
    }
}
