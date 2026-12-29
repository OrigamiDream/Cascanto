import SwiftUI

// Grouping is local to this browser. A drag never publishes project URLs or
// starts a pasteboard session with another application.
@MainActor @Observable final class ProjectDrag {
    enum Target: Hashable {
        case newFolder, root
        case folder(UUID)
        case project(URL)
    }

    var frames: [Target: CGRect] = [:]
    var viewport = CGRect.zero
    var scrollOffset: CGFloat = 0
    var scrollLimit: CGFloat = 0
    private(set) var project: RecentProject?
    private(set) var ids = Set<URL>()
    private(set) var location = CGPoint.zero
    private(set) var target: Target?
    private(set) var scrollStep: CGFloat = 0

    func destination(at point: CGPoint, excluding ids: Set<URL>) -> Target? {
        if !viewport.contains(point) {
            return [Target.root, .newFolder].first { frames[$0]?.contains(point) == true }
        }
        for (target, frame) in frames where frame.contains(point) {
            switch target {
            case .folder: return target
            case .project(let id) where !ids.contains(id): return target
            default: continue
            }
        }
        return nil
    }

    func update(_ point: CGPoint, project: RecentProject, ids: Set<URL>) {
        if self.project == nil {
            self.project = project
            self.ids = ids
        }
        location = point
        let next = destination(at: point, excluding: ids)
        if target != next { target = next }
        let step: CGFloat =
            if !viewport.contains(point) { 0 } else if point.y < viewport.minY + 24 {
                -9
            } else if point.y > viewport.maxY - 24 { 9 } else { 0 }
        if step != scrollStep { scrollStep = step }
    }

    func reset() {
        project = nil
        ids.removeAll()
        target = nil
        scrollStep = 0
    }
}

struct RecentProjects: View {
    let documents: Documents
    private var library: RecentLibrary { documents.recents }
    @AppStorage("RecentProjectsAsList") private var asList = false
    @Namespace private var artwork
    @State private var previews = RecentPreviews()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private var motion: Animation? { reduceMotion ? nil : .spring(duration: 0.46, bounce: 0.18) }
    @State private var over = false
    @State private var folder: RecentFolder?
    @State private var selection = Set<URL>()
    @State private var naming: Naming?
    @State private var drag = ProjectDrag()
    @GestureState private var dragging = false
    @State private var cancelled = false
    @State private var position = ScrollPosition()
    @State private var arrival: UUID?
    @State private var incoming = Set<URL>()

    var initialSize: NSSize {
        let count = library.folders.count + library.projects.filter { $0.folderID == nil }.count
        // Keep the first row of cards and its titles visible when switching from a short list.
        if asList { return NSSize(width: 660, height: min(610, max(376, 144 + count * 72))) }
        switch count {
        case 0, 1: return NSSize(width: 500, height: 456)
        case 2: return NSSize(width: 660, height: 376)
        default: return NSSize(width: 920, height: count == 3 ? 376 : 608)
        }
    }

    var body: some View {
        let grouped = Dictionary(grouping: library.projects, by: \.folderID)
        let projects = grouped[folder?.id] ?? []
        VStack(spacing: 0) {
            header
            ScrollView {
                let column = GridItem(asList ? .flexible() : .adaptive(minimum: 240), spacing: 8)
                LazyVGrid(columns: [column], spacing: asList ? 2 : 8) {
                    if folder == nil {
                        ForEach(library.folders) { group in
                            folderEntry(group, projects: grouped[group.id] ?? [])
                                .transition(.scale(scale: 0.72).combined(with: .opacity))
                        }
                    }
                    ForEach(projects) { project in
                        entry(project)
                            .transition(.opacity)
                    }
                }.scrollTargetLayout().padding(.horizontal, 18)
            }
            .onGeometryChange(for: CGRect.self) {
                $0.frame(in: .named("browser"))
            } action: {
                drag.viewport = $0
            }
            .onScrollGeometryChange(for: ScrollGeometry.self) {
                $0
            } action: { _, geometry in
                drag.scrollOffset = geometry.contentOffset.y
                drag.scrollLimit = max(0, geometry.contentSize.height - geometry.containerSize.height)
            }
            .scrollPosition($position)
            .id(folder?.id)
            .transition(.opacity)
            .animation(motion, value: asList)
            .overlay {
                if projects.isEmpty {
                    if folder != nil {
                        ContentUnavailableView(
                            "Empty Folder", systemImage: "folder",
                            description: Text("Go back and drag projects onto this folder to add them."))
                    } else if library.folders.isEmpty {
                        ContentUnavailableView("No Recent Projects", systemImage: "music.note.list")
                    }
                }
            }
            .contextMenu {
                newFolderButton(selection)
            }
            .padding(.bottom, 12)

            Divider()
            HStack(spacing: 10) {
                if selection.isEmpty {
                    Text("Drop songs here to begin.").foregroundStyle(.secondary).lineLimit(1)
                } else {
                    Button("\(selection.count) selected", systemImage: "xmark.circle") { selection.removeAll() }
                        .buttonStyle(.plain).foregroundStyle(.secondary).help("Clear selection")
                }
                Spacer()
                Button("Open…") { documents.choose(nil) }
                Button("New Cascanto", systemImage: "plus") { documents.create() }
                    .buttonStyle(.borderedProminent)
            }
            .controlSize(.large)
            .padding(.horizontal, 26).padding(.vertical, 16)
        }
        .coordinateSpace(name: "browser")
        .overlay {
            DragPreview(drag: drag, previews: previews)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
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
        .sheet(item: $naming) { action in
            NameSheet(action: action, previews: previews)
        }
        .animation(motion, value: folder?.id)
        .transaction { if reduceMotion { $0.disablesAnimations = true } }
        .onChange(of: dragging) {
            if !dragging {
                cancelled = false
                drag.reset()
            }
        }
        .task(id: drag.scrollStep) {
            let step = drag.scrollStep
            guard step != 0 else { return }
            while !Task.isCancelled, let project = drag.project {
                let y = min(max(0, drag.scrollOffset + step), drag.scrollLimit)
                guard y != drag.scrollOffset else { break }
                position.scrollTo(y: y)
                try? await Task.sleep(for: .milliseconds(16))
                if !Task.isCancelled { drag.update(drag.location, project: project, ids: drag.ids) }
            }
        }
        .onChange(of: folder?.id) {
            selection.removeAll()
            position.scrollTo(edge: .top)
        }
        .task(id: incoming) {
            guard !incoming.isEmpty else { return }
            try? await Task.sleep(for: .seconds(1.5))
            if !Task.isCancelled { withAnimation(motion) { incoming.removeAll() } }
        }
        .onExitCommand {
            if dragging {
                cancelled = true
                drag.reset()
            } else if selection.isEmpty {
                folder = nil
            } else {
                selection.removeAll()
            }
        }
    }

    private var header: some View {
        HStack(spacing: 10) {
            if let folder {
                Button("Recent Projects", systemImage: "chevron.backward") { self.folder = nil }
                    .labelStyle(.iconOnly).controlSize(.large)
                    .keyboardShortcut("[", modifiers: .command)
                    .help("Back to Recent Projects. Drop projects here to move them out.")
                    .projectDrop(.root, drag: drag)
                Text(folder.name).lineLimit(1).truncationMode(.middle).help(folder.name)
            } else {
                Image(nsImage: NSApp.applicationIconImage)
                    .resizable().frame(width: 46, height: 46).accessibilityHidden(true)
                Text("Recent Projects").lineLimit(1)
            }
            Spacer()
            Button("New Folder", systemImage: "folder.badge.plus") { newFolder(selection) }
                .labelStyle(.iconOnly).keyboardShortcut("n", modifiers: [.command, .shift])
                .help("New Folder (⇧⌘N). Drag projects here or onto each other to group them.")
                .projectDrop(.newFolder, drag: drag)
            Picker("Project view", selection: $asList) {
                Label("Grid", systemImage: "square.grid.2x2").tag(false)
                Label("List", systemImage: "list.bullet").tag(true)
            }
            .pickerStyle(.segmented).labelStyle(.iconOnly).labelsHidden().fixedSize()
        }
        .font(.largeTitle.weight(.semibold))
        .frame(height: 46)
        .padding(.horizontal, 24).padding(.bottom, 12)
    }

    private func newFolderButton(_ ids: Set<URL>) -> some View {
        Button(ids.isEmpty ? "New Folder…" : "New Folder with Selection…", systemImage: "folder.badge.plus") {
            newFolder(ids)
        }
    }

    private func newFolder(_ ids: Set<URL>) {
        let group = RecentFolder(id: UUID(), name: "")
        let projects = library.projects.filter { ids.contains($0.id) }
        naming = Naming(title: "New Folder", name: "", group: group, projects: projects) { name in
            try withAnimation(motion?.delay(0.12)) {
                try library.createFolder(named: name, containing: ids, id: group.id)
                position.scrollTo(id: group.id)
                selection.removeAll()
                folder = nil
            }
        }
    }

    private func move(_ ids: Set<URL>, to destination: UUID?) {
        withAnimation(motion) {
            arrival = destination
            incoming = ids
            library.move(ids, to: destination)
            if folder == nil, let destination { position.scrollTo(id: destination) }
            selection.removeAll()
        }
    }

    private func folderEntry(_ group: RecentFolder, projects: [RecentProject]) -> some View {
        let count = projects.count == 1 ? "1 project" : "\(projects.count) projects"
        return Button {
            folder = group
        } label: {
            card(title: group.name, subtitle: count, isFolder: true) {
                FolderPreview(
                    group: group, projects: projects, incoming: arrival == group.id ? incoming : [],
                    targeted: drag.target == .folder(group.id), previews: previews, artwork: artwork)
            }
        }
        .buttonStyle(ProjectButtonStyle())
        .accessibilityLabel(group.name).accessibilityValue("Folder, \(count)")
        .projectDrop(.folder(group.id), drag: drag)
        .contextMenu {
            Button("Open Folder", systemImage: "folder") { folder = group }
            Button("Rename…", systemImage: "pencil") {
                naming = Naming(title: "Rename Folder", name: group.name) { try library.renameFolder(group, to: $0) }
            }
            newFolderButton([])
            Divider()
            Button("Ungroup", systemImage: "folder.badge.minus") { withAnimation(motion) { library.ungroup(group) } }
        }
    }

    private func entry(_ project: RecentProject) -> some View {
        let selected = selection.contains(project.id)
        let ids = selected ? selection : [project.id]
        let date = project.modified?.formatted(.dateTime.month().day().year())
        return Button {
            guard drag.project == nil && !cancelled else { return }
            if NSApp.currentEvent?.modifierFlags.contains(.command) == true {
                if selected { selection.remove(project.id) } else { selection.insert(project.id) }
            } else {
                documents.open(project.url)
            }
        } label: {
            card(title: project.name, subtitle: date) {
                ProjectThumbnail(project: project, previews: previews, radius: asList ? 5 : 9)
                    .matchedGeometryEffect(id: project.id, in: artwork)
            }
        }
        .buttonStyle(ProjectButtonStyle(selected: selected))
        .accessibilityLabel(project.name)
        .accessibilityValue(project.modified.map { "Modified \($0.formatted(date: .long, time: .omitted))" } ?? "")
        .accessibilityAddTraits(selected ? .isSelected : [])
        .help("\(project.name)\n⌘-click to select multiple projects. Drag onto another project to create a folder.")
        .opacity(drag.ids.contains(project.id) ? 0.4 : 1)
        .projectDrop(.project(project.id), drag: drag)
        .highPriorityGesture(
            DragGesture(minimumDistance: 5, coordinateSpace: .named("browser"))
                .updating($dragging) { _, active, _ in active = true }
                .onChanged { event in
                    if !cancelled { drag.update(event.location, project: project, ids: ids) }
                }
                .onEnded { event in
                    guard !cancelled else { return }
                    let destination = drag.destination(at: event.location, excluding: ids)
                    drag.reset()
                    switch destination {
                    case .project(let other): newFolder(ids.union([other]))
                    case .folder(let id): move(ids, to: id)
                    case .newFolder: newFolder(ids)
                    case .root: move(ids, to: nil)
                    case nil: break
                    }
                }
        )
        .contextMenu {
            if ids.count == 1 {
                Button("Open", systemImage: "folder") { documents.open(project.url) }
                Button("Rename…", systemImage: "pencil") {
                    naming = Naming(title: "Rename Project", name: project.name, kind: .project) {
                        try documents.renameRecentProject(project, to: $0)
                        selection.removeAll()
                    }
                }.disabled(documents.document(for: project.url) != nil)
                Button("Show in Finder", systemImage: "magnifyingglass") {
                    NSWorkspace.shared.activateFileViewerSelecting([project.url])
                }
                Divider()
            }
            newFolderButton(ids)
            let destinations = library.folders.filter { $0.id != folder?.id }
            if !destinations.isEmpty {
                Menu("Move to Folder", systemImage: "folder") {
                    ForEach(destinations) { group in
                        Button(group.name) { move(ids, to: group.id) }
                    }
                }
            }
            if folder != nil {
                Button("Move Out of Folder", systemImage: "arrow.up.backward") { move(ids, to: nil) }
            }
            if ids.count == 1 {
                Divider()
                Button("Remove from List", systemImage: "minus.circle") {
                    withAnimation(motion) { documents.removeRecentProject(project) }
                    selection.remove(project.id)
                }
            }
        }
    }

    private func card(title: String, subtitle: String?, isFolder: Bool = false, @ViewBuilder preview: () -> some View)
        -> some View
    {
        let layout =
            asList
            ? AnyLayout(HStackLayout(spacing: 14))
            : AnyLayout(VStackLayout(alignment: .leading, spacing: 3))
        return layout {
            preview()
                .frame(width: asList ? 96 : nil)
                .padding(.bottom, asList ? 0 : 6)
                .accessibilityHidden(true)
            HStack(spacing: 5) {
                if isFolder { Image(systemName: "square.stack.3d.up.fill").foregroundStyle(.secondary) }
                Text(title).truncationMode(.middle)
            }.font(.headline).frame(maxWidth: .infinity, alignment: .leading)
            if let subtitle {
                Text(subtitle).font(.subheadline).foregroundStyle(.secondary).fixedSize().contentTransition(
                    .numericText())
            }
        }.lineLimit(1)
    }
}

struct Naming: Identifiable {
    enum Kind: String {
        case folder = "Folder name"
        case project = "Project name"
        case track = "Track name"
    }
    let id = UUID()
    let title: String
    let name: String
    var kind: Kind = .folder
    var group: RecentFolder?
    var projects: [RecentProject] = []
    let apply: (String) throws -> Void
}

extension View {
    @MainActor fileprivate func projectDrop(_ target: ProjectDrag.Target, drag: ProjectDrag) -> some View {
        let targeted = drag.target == target
        let label: String? =
            switch target {
            case .folder: "Move Here"
            case .project: "New Folder"
            default: nil
            }
        return self.scaleEffect(targeted ? (label == nil ? 1.12 : 0.975) : 1)
            .overlay(alignment: .topTrailing) {
                if targeted {
                    RoundedRectangle(cornerRadius: 12).strokeBorder(.tint, lineWidth: 2.5).allowsHitTesting(false)
                    if let label {
                        Label(label, systemImage: "plus.circle.fill")
                            .font(.headline).foregroundStyle(.white).padding(.horizontal, 12).padding(.vertical, 6)
                            .background(.tint, in: Capsule()).shadow(radius: 5, y: 2).padding(8)
                            .transition(.scale(scale: 0.6).combined(with: .opacity)).allowsHitTesting(false)
                    }
                }
            }
            .animation(.spring(duration: 0.25, bounce: 0.22), value: targeted)
            .onGeometryChange(for: CGRect.self) {
                $0.frame(in: .named("browser"))
            } action: {
                drag.frames[target] = $0
            }
            .onDisappear { drag.frames[target] = nil }
    }
}

struct NameSheet: View {
    let action: Naming
    let previews: RecentPreviews?
    @Namespace private var artwork
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var showing = false
    @State private var name: String
    @Environment(\.dismiss) private var dismiss
    @State private var errorMessage: String?

    init(action: Naming, previews: RecentPreviews? = nil) {
        self.action = action
        self.previews = previews
        _name = State(initialValue: action.name)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 14) {
                if let group = action.group, let previews {
                    FolderPreview(
                        group: group, projects: showing ? action.projects : [], incoming: [],
                        targeted: false, previews: previews, artwork: artwork
                    )
                    .frame(width: 120)
                    .accessibilityHidden(true)
                    .onAppear {
                        withAnimation(reduceMotion ? nil : .spring(duration: 0.45).delay(0.1)) { showing = true }
                    }
                }
                VStack(alignment: .leading, spacing: 5) {
                    Text(action.title).font(.headline)
                    if action.group != nil {
                        Text(action.projects.count == 1 ? "1 project" : "\(action.projects.count) projects")
                            .foregroundStyle(.secondary)
                    }
                }
            }
            TextField(action.kind.rawValue, text: $name)
                .textFieldStyle(.roundedBorder)
                .onChange(of: name) { errorMessage = nil }
            if let errorMessage {
                Text(errorMessage).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(action.name.isEmpty ? "Create" : "Rename") {
                    do {
                        try action.apply(name)
                        dismiss()
                    } catch CocoaError.fileWriteInvalidFileName {
                        errorMessage = "Choose a name without slashes, colons, or a leading period."
                    } catch CocoaError.fileWriteFileExists {
                        errorMessage =
                            action.kind == .project
                            ? "A file with that name already exists." : "A folder with that name already exists."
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
    var selected = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovered = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .padding(8)
            .contentShape(Rectangle())
            .background(
                .tint.opacity(selected || configuration.isPressed ? 0.2 : hovered ? 0.1 : 0),
                in: .rect(cornerRadius: 14)
            )
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.97 : 1)
            .animation(reduceMotion ? nil : .spring(duration: 0.22), value: configuration.isPressed)
            .animation(.easeOut(duration: 0.14), value: selected)
            .animation(.easeOut(duration: 0.14), value: hovered)
            .onHover { hovered = $0 }
    }
}
