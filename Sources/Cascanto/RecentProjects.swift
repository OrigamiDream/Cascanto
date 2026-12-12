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
}

struct RecentProjects: View {
    let projects: [RecentProject]
    let documents: Documents
    @AppStorage("RecentProjectsAsList") private var asList = false
    @State private var previews = [URL: CGImage]()
    @State private var over = false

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
            }.padding(.bottom, 12)

            Divider()
            HStack(spacing: 10) {
                Text("Drop MIDI files here to begin.").foregroundStyle(.secondary)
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
            let files = urls.filter(MIDIFile.recognizes)
            guard !files.isEmpty else { return false }
            do { documents.create(try files.map(MIDIFile.init(url:))) } catch { NSApp.presentError(error) }
            return true
        } isTargeted: {
            over = $0
        }
        .task(priority: .utility) {
            let renderer = ProjectPreviewRenderer()
            for project in projects {
                guard !Task.isCancelled else { return }
                previews[project.url] = try? await renderer.image(for: project.url)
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
