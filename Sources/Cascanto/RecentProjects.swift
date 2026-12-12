import SwiftUI

struct RecentProject: Identifiable {
    let url: URL
    let modified: Date?
    var id: URL { url }
    var name: String { url.deletingPathExtension().lastPathComponent }

    static func available(in urls: [URL]) -> [RecentProject] {
        var seen = Set<URL>()
        return urls.compactMap { url in
            guard url.isFileURL, Project.recognizes(url), seen.insert(url.standardizedFileURL).inserted,
                let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .contentModificationDateKey]),
                values.isRegularFile == true
            else { return nil }
            return RecentProject(url: url, modified: values.contentModificationDate)
        }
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

extension NSDocumentController {
    private static let bookmarksKey = "recentProjectBookmarks"

    // macOS can discard an ad hoc signed app's recent list when its signature
    // changes. Keep bookmarks in the app's preferences so they survive updates.
    func saveRecentProjects(to store: UserDefaults = .standard) {
        let projects = RecentProject.available(in: recentDocumentURLs).prefix(maximumRecentDocumentCount)
        store.set(projects.compactMap { try? $0.url.bookmarkData() }, forKey: Self.bookmarksKey)
    }

    func restoreRecentProjects(from store: UserDefaults = .standard, build: String = CascantoApp.version) {
        // An empty list on the same build can be an intentional macOS clear.
        // Otherwise prefer AppKit's list whenever it survived the update.
        let previousBuild = store.string(forKey: "recentProjectsBuild")
        defer { store.set(build, forKey: "recentProjectsBuild") }
        guard previousBuild != build, recentDocumentURLs.isEmpty, maximumRecentDocumentCount > 0 else {
            saveRecentProjects(to: store)
            return
        }
        let bookmarks = store.array(forKey: Self.bookmarksKey) as? [Data] ?? []
        let urls = bookmarks.compactMap { bookmark in
            var stale = false
            return try? URL(
                resolvingBookmarkData: bookmark, options: [.withoutUI, .withoutMounting],
                bookmarkDataIsStale: &stale)
        }
        let projects = RecentProject.available(in: urls).prefix(maximumRecentDocumentCount)
        for project in projects.reversed() { noteNewRecentDocumentURL(project.url) }
    }

    func renameRecentProject(_ project: RecentProject, to name: String) throws -> URL {
        let destination = try project.destination(for: name)
        guard destination != project.url else { return project.url }
        // Capture the order before AppKit's bookmarks follow the move.
        let urls = recentDocumentURLs
        try FileManager.default.moveItem(at: project.url, to: destination)
        updateRecents(urls.map { $0.standardizedFileURL == project.url.standardizedFileURL ? destination : $0 })
        return destination
    }

    func removeRecentProject(_ project: RecentProject) {
        updateRecents(recentDocumentURLs.filter { $0.standardizedFileURL != project.url.standardizedFileURL })
    }

    private func updateRecents(_ urls: [URL]) {
        guard urls != recentDocumentURLs else { return }
        // AppKit only exposes Clear All. Read back the list so the clear finishes
        // before restoring the remaining entries, most recent last.
        clearRecentDocuments(nil)
        _ = recentDocumentURLs
        for url in urls.reversed() { noteNewRecentDocumentURL(url) }
    }
}

struct RecentProjects: View {
    @State var projects: [RecentProject]
    let documents: Documents
    @AppStorage("RecentProjectsAsList") private var asList = false
    @State private var previews = [URL: CGImage]()
    @State private var over = false
    @State private var renaming: RecentProject?

    var initialSize: NSSize {
        // Keep the first row of cards and its titles visible when switching from a short list.
        if asList { return NSSize(width: 660, height: min(610, max(376, 144 + projects.count * 72))) }
        switch projects.count {
        case 1: return NSSize(width: 500, height: 456)
        case 2: return NSSize(width: 660, height: 376)
        default: return NSSize(width: 920, height: projects.count == 3 ? 376 : 608)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(nsImage: NSApp.applicationIconImage)
                    .resizable().frame(width: 46, height: 46).accessibilityHidden(true)
                Text("Recent Projects").font(.largeTitle.weight(.semibold))
                Spacer()
                Picker("Project view", selection: $asList) {
                    Label("Cards", systemImage: "square.grid.2x2").tag(false)
                    Label("List", systemImage: "list.bullet").tag(true)
                }
                .pickerStyle(.segmented).labelStyle(.iconOnly).labelsHidden().fixedSize()
            }
            .padding(.horizontal, 24).padding(.bottom, 12)

            ScrollView {
                let column = GridItem(asList ? .flexible() : .adaptive(minimum: 240), spacing: 8)
                LazyVGrid(columns: [column], spacing: asList ? 2 : 8) {
                    ForEach(projects) { project in
                        entry(project)
                    }
                }.padding(.horizontal, 18)
            }
            .overlay {
                if projects.isEmpty {
                    ContentUnavailableView("No Recent Projects", systemImage: "music.note.list")
                }
            }
            .padding(.bottom, 12)

            Divider()
            HStack(spacing: 10) {
                Text("Drop songs here to begin.").foregroundStyle(.secondary)
                Spacer()
                Button("Open…") { documents.choose(nil) }
                Button("New Cascanto", systemImage: "plus") { documents.create() }
                    .buttonStyle(.borderedProminent)
            }
            .controlSize(.large)
            .padding(.horizontal, 26).padding(.vertical, 16)
        }
        .overlay {
            if over { RoundedRectangle(cornerRadius: 10).strokeBorder(.tint, lineWidth: 4).allowsHitTesting(false) }
        }
        .dropDestination(for: URL.self) { urls, _ in
            if let url = urls.first, urls.count == 1, Project.recognizes(url) {
                documents.open(url)
                return true
            }
            let files = urls.filter(SongFile.recognizes)
            guard !files.isEmpty else { return false }
            do { documents.create(try files.map(SongFile.init(url:))) } catch { NSApp.presentError(error) }
            return true
        } isTargeted: {
            over = $0
        }
        .sheet(item: $renaming) { project in
            RenameProject(name: project.name) { name in
                let url = try documents.renameRecentProject(project, to: name)
                guard url != project.url else { return }
                previews[url] = previews.removeValue(forKey: project.url)
                projects = RecentProject.available(in: documents.recentDocumentURLs)
            }
        }
        .task(id: projects.map(\.url), priority: .utility) {
            let renderer = ProjectPreviewRenderer()
            for project in projects where previews[project.url] == nil {
                let image = try? await renderer.image(for: project.url)
                guard !Task.isCancelled else { return }
                previews[project.url] = image
            }
        }
    }

    private func entry(_ project: RecentProject) -> some View {
        Button {
            documents.open(project.url)
        } label: {
            let layout =
                asList
                ? AnyLayout(HStackLayout(spacing: 14))
                : AnyLayout(VStackLayout(alignment: .leading, spacing: 3))
            layout {
                thumbnail(previews[project.url])
                    .frame(width: asList ? 96 : nil)
                    .padding(.bottom, asList ? 0 : 6)
                Text(project.name).font(.headline).truncationMode(.middle)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if let modified = project.modified {
                    Text(modified, format: .dateTime.month().day().year())
                        .font(.subheadline).foregroundStyle(.secondary)
                        .fixedSize()
                }
            }.lineLimit(1)
        }
        .buttonStyle(ProjectButtonStyle())
        .accessibilityLabel(project.name)
        .accessibilityValue(project.modified.map { "Modified \($0.formatted(date: .long, time: .omitted))" } ?? "")
        .contextMenu {
            Button("Open", systemImage: "folder") { documents.open(project.url) }
            Button("Rename…", systemImage: "pencil") { renaming = project }
            Button("Show in Finder", systemImage: "magnifyingglass") {
                NSWorkspace.shared.activateFileViewerSelecting([project.url])
            }
            Divider()
            Button("Remove from List", systemImage: "minus.circle") {
                documents.removeRecentProject(project)
                previews[project.url] = nil
                projects = RecentProject.available(in: documents.recentDocumentURLs)
            }
        }
    }

    private func thumbnail(_ image: CGImage?) -> some View {
        let shape = RoundedRectangle(cornerRadius: asList ? 5 : 9)
        return shape.fill(.quaternary)
            .aspectRatio(16 / 9, contentMode: .fit)
            .overlay {
                if let image {
                    Image(decorative: image, scale: 2).resizable().interpolation(.high)
                } else {
                    Image(systemName: "pianokeys").font(.largeTitle).foregroundStyle(.secondary)
                }
            }
            .clipShape(shape)
            .overlay { shape.strokeBorder(.primary.opacity(0.12)) }
            .accessibilityHidden(true)
    }
}

private struct RenameProject: View {
    @State var name: String
    let rename: (String) throws -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var errorMessage: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Rename Project").font(.headline)
            TextField("Project name", text: $name)
                .textFieldStyle(.roundedBorder)
                .onChange(of: name) { errorMessage = nil }
            if let errorMessage {
                Text(errorMessage).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Rename") {
                    do {
                        try rename(name)
                        dismiss()
                    } catch CocoaError.fileWriteInvalidFileName {
                        errorMessage = "Choose a name without slashes, colons, or a leading period."
                    } catch CocoaError.fileWriteFileExists {
                        errorMessage = "A file with that name already exists. Choose another name."
                    } catch {
                        errorMessage = error.localizedDescription
                    }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(20).frame(width: 360)
    }
}

private struct ProjectButtonStyle: ButtonStyle {
    @State private var hovered = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .padding(8)
            .contentShape(Rectangle())
            .background(.tint.opacity(configuration.isPressed ? 0.2 : hovered ? 0.1 : 0), in: .rect(cornerRadius: 14))
            .onHover { hovered = $0 }
    }
}
