import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct SoundFontProgram: Identifiable, Sendable {
    struct ID: Hashable, Codable, Sendable {
        var msb, lsb, program: UInt8
        // Keep the bank identifiers serialized by earlier Cascanto versions.
        var percussion: Bool { msb == 0x78 }

        static func standard(channel: Int, program: UInt8 = 0) -> Self {
            Self(msb: MIDIRoute.percussion(channel) ? 0x78 : 0x79, lsb: 0, program: program)
        }
    }

    let id: ID
    let name: String
}

/// One ordered catalog for the channel menus, single-instrument playback
/// and MIDI program changes. Sample data is loaded only for banks in use.
final class SoundFontCatalog {
    typealias Patch = SoundFontProgram.ID
    struct Instrument {
        let program: SoundFontProgram
        // SFZ maps all occupy melodic program zero. At most one can win.
        let bankIndex: Int?
    }

    let files: [URL]
    private(set) var banks = [PolyphoneBank]()
    private(set) var sfzFile: URL?
    private var selected = [Patch: Instrument]()
    private var system: [Patch: Instrument]?

    init(files: [URL], checkCancellation: () throws -> Void = { try Task.checkCancellation() }) throws {
        self.files = files
        for file in files {
            try checkCancellation()
            if file.pathExtension.lowercased() == "sfz" {
                guard FileManager.default.isReadableFile(atPath: file.path) else {
                    throw CocoaError(.fileReadNoSuchFile, userInfo: [NSURLErrorKey: file])
                }
                let piano = Patch.standard(channel: 0)
                guard selected[piano] == nil else { continue }
                sfzFile = file
                let program = SoundFontProgram(id: piano, name: file.deletingPathExtension().lastPathComponent)
                selected[piano] = Instrument(program: program, bankIndex: nil)
            } else {
                let entries = try open(file)
                if file == PianoBank.system.url { system = entries }
                selected.merge(entries) { first, _ in first }
            }
        }
    }

    private func open(_ file: URL) throws -> [Patch: Instrument] {
        let bank = try PolyphoneBank(file: file)
        let index = banks.count
        banks.append(bank)
        return Dictionary(
            uniqueKeysWithValues: bank.programs.map {
                ($0.id, Instrument(program: $0, bankIndex: index))
            })
    }

    var programs: [SoundFontProgram] {
        selected.values.map(\.program).sorted {
            ($0.id.msb, $0.id.lsb, $0.id.program) < ($1.id.msb, $1.id.lsb, $1.id.program)
        }
    }

    func resolve(_ id: Patch, channel: Int) throws -> Instrument {
        // Use the MIDI route to distinguish kits from melodic presets. GS
        // files often send the SoundFont variation in CC0 instead of CC32.
        let base = Patch.standard(channel: channel, program: id.program)
        var variation = base
        variation.lsb = id.lsb == 0 && id.msb < 120 ? id.msb : id.lsb
        if let match = selected[variation] ?? selected[base] { return match }
        if system == nil { system = try open(PianoBank.system.url) }
        guard let match = system?[variation] ?? system?[base] ?? system?[.standard(channel: channel)] else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return match
    }
}

/// Serialize imports so two projects can never choose the same destination for different banks.
actor SoundFontLibrary {
    static let defaultDirectory = URL.applicationSupportDirectory.appending(
        path: "Cascanto/SoundFonts", directoryHint: .isDirectory)
    private static let extensions = ["sf2", "sf3", "sfz", "dls"]
    let directory: URL

    init(directory: URL) { self.directory = directory }

    @MainActor static func choose(forPlayback: Bool = false) -> [URL] {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = extensions.compactMap { UTType(filenameExtension: $0) }
        panel.canChooseDirectories = true
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = true
        panel.message =
            forPlayback
            ? "Add files in priority order. For folders, only the first preset is selected for playback."
            : "Choose SoundFont files or a folder to keep its presets together."
        panel.prompt = forPlayback ? "Add and Use" : "Add"
        return panel.runModal() == .OK ? panel.urls : []
    }

    static func recognizes(_ url: URL) -> Bool {
        url.isFileURL && extensions.contains(url.pathExtension.lowercased())
    }

    static func accepts(_ url: URL) -> Bool {
        recognizes(url) || (url.isFileURL && (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true)
    }

    struct Source: Sendable {
        let file: URL
        let path: [String]
    }

    /// Discover presets off the main thread. Hidden sample and include
    /// directories are resolved by their SFZ maps, never listed as banks.
    func sources(in url: URL) throws -> [Source] {
        guard url.isFileURL else { throw CocoaError(.fileReadUnsupportedScheme) }
        guard try url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true else {
            return [Source(file: url, path: [])]
        }
        let root = url.standardizedFileURL
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey]
        var failure: Error?
        guard
            let entries = FileManager.default.enumerator(
                at: root, includingPropertiesForKeys: Array(keys),
                options: [.skipsHiddenFiles, .skipsPackageDescendants],
                errorHandler: { _, error in
                    failure = error
                    return false
                })
        else { throw CocoaError(.fileReadNoPermission) }
        var result = [Source]()
        for case let file as URL in entries where Self.recognizes(file) {
            try Task.checkCancellation()
            let info = try file.resourceValues(forKeys: keys)
            guard info.isRegularFile == true, info.isSymbolicLink != true else { continue }
            // The enumerator can resolve /var to /private/var or a symlinked root.
            let relative = file.pathComponents.suffix(entries.level)
            result.append(Source(file: file, path: [root.lastPathComponent] + relative))
        }
        if let failure { throw failure }
        guard !result.isEmpty else {
            throw CocoaError(
                .fileReadCorruptFile,
                userInfo: [
                    NSLocalizedDescriptionKey: "No SF2, SF3, SFZ or DLS files found in this folder."
                ])
        }
        result.sort {
            $0.file.deletingPathExtension().path.localizedStandardCompare($1.file.deletingPathExtension().path)
                == .orderedAscending
        }
        return Self.groupVariants(result, family: root.lastPathComponent)
    }

    /// Collections often repeat "Instrument - Style (Variant)" at every
    /// level. Collapse redundant subfolders only for parallel sets with
    /// exactly the same named variants and a plain preset in each set.
    private static func groupVariants(_ files: [Source], family: String) -> [Source] {
        let stems = files.map { $0.file.deletingPathExtension().lastPathComponent }
        let bases = stems.filter { !$0.hasSuffix(")") }
        guard bases.count > 1, let base = bases.min(by: { $0.count < $1.count }),
            bases.allSatisfy({ $0 == base || $0.hasPrefix(base + " - ") }),
            Set(stems).count == stems.count
        else { return files }
        let names = Set(bases)
        var variants = [String: Set<String>]()
        var grouped = [Source]()
        for (item, stem) in zip(files, stems) {
            let split = stem.range(of: " (", options: .backwards)
            let style = split.map { String(stem[..<$0.lowerBound]) } ?? stem
            guard names.contains(style) else { return files }
            let variant = split.map { String(stem[$0.upperBound...].dropLast()) } ?? "Standard"
            variants[style, default: []].insert(variant)
            let group = style == base ? "Normal" : String(style.dropFirst(base.count + 3))
            grouped.append(Source(file: item.file, path: [family, group, variant]))
        }
        guard let first = variants[base], first.count > 1,
            variants.values.allSatisfy({ $0 == first }), first.count * bases.count == files.count
        else { return files }
        return grouped
    }

    func availablePrograms(_ files: [URL]) throws -> [SoundFontProgram] {
        try SoundFontCatalog(files: files).programs
    }

    func importFile(_ source: URL) throws -> URL {
        guard Self.recognizes(source) else { throw CocoaError(.fileReadCorruptFile) }
        // Copy the actual bank even when the file dropped in Settings is a symlink.
        let file = source.resolvingSymlinksInPath()
        guard try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let map: Data?
        if source.pathExtension.lowercased() == "sfz" {
            map = try SFZSource(file).libraryCopy(in: directory)
        } else {
            try PolyphoneBank(file: source).loadSamples()
            map = nil
        }
        let manager = FileManager.default
        try manager.createDirectory(at: directory, withIntermediateDirectories: true)
        var destination = directory.appending(component: source.lastPathComponent, directoryHint: .notDirectory)
        let base = source.deletingPathExtension().lastPathComponent
        var index = 2
        while manager.fileExists(atPath: destination.path) {
            if let map {
                // Rewritten sample references include the audio content hash.
                if try Data(contentsOf: destination, options: .mappedIfSafe) == map
                    || SFZSource.equivalent(destination, to: map)
                {
                    return destination
                }
            } else if manager.contentsEqual(atPath: file.path, andPath: destination.path) {
                return destination
            }
            destination = directory.appending(
                component: "\(base) \(index).\(source.pathExtension)", directoryHint: .notDirectory)
            index += 1
        }

        // A failed or interrupted copy must never take the final name.
        let temporary = directory.appending(component: ".\(UUID().uuidString)", directoryHint: .notDirectory)
        defer { try? manager.removeItem(at: temporary) }
        if let map {
            try map.write(to: temporary)
        } else {
            try manager.copyItem(at: file, to: temporary)
        }
        try manager.moveItem(at: temporary, to: destination)
        return destination
    }
}

/// Grouping is independent of on-disk names so moving a bank into a
/// family cannot break references in previously saved projects.
struct SoundFontNode: Identifiable {
    let id: [String]
    let name: String
    let file: URL?
    let depth: Int
    var children: [Self]?

    static func visible(_ nodes: [Self], expanded: Set<ID>) -> [Self] {
        var result = [Self]()
        for node in nodes {
            result.append(node)
            if let children = node.children, expanded.contains(node.id) {
                result.append(contentsOf: visible(children, expanded: expanded))
            }
        }
        return result
    }

    static func tree(files: [URL], paths: [String: [String]]) -> [Self] {
        var roots = [Self]()
        func insert(_ file: URL, path: [String], depth: Int, into items: inout [Self]) {
            guard depth + 1 < path.count else {
                items.append(
                    Self(
                        id: [file.lastPathComponent], name: path.last ?? file.lastPathComponent, file: file,
                        depth: depth))
                return
            }
            let folder = path[depth]
            let index = items.firstIndex { $0.file == nil && $0.name == folder } ?? items.count
            if index == items.count {
                items.append(
                    Self(id: [""] + path.prefix(depth + 1), name: folder, file: nil, depth: depth, children: []))
            }
            insert(file, path: path, depth: depth + 1, into: &items[index].children!)
        }
        for file in files { insert(file, path: paths[file.lastPathComponent] ?? [], depth: 0, into: &roots) }
        return roots
    }
}

struct SoundFontMenuItems: View {
    let nodes: [SoundFontNode]
    let selected: Set<URL>
    let choose: (URL) -> Void

    var body: some View {
        ForEach(nodes) { node in
            if let children = node.children {
                Menu {
                    SoundFontMenuItems(nodes: children, selected: selected, choose: choose)
                } label: {
                    Label(node.name, systemImage: "folder")
                }
            } else if let file = node.file {
                BankOption(name: node.name, selected: selected.contains(file)) { choose(file) }
                    .disabled(selected.contains(file))
            }
        }
    }
}

struct BankOption: View {
    let name: String
    let selected: Bool
    let choose: () -> Void

    var body: some View {
        Button(action: choose) {
            if selected {
                Label(name, systemImage: "checkmark")
            } else {
                Text(name)
            }
        }
    }
}

/// Preview a move locally. Commit once on drop so dragging across multiple
/// banks causes just one undo step and one playback restart.
struct SoundFontDrag {
    let source: Int
    let destination: Int
    private let translation: CGFloat
    private let rowHeight: CGFloat

    init(source: Int, count: Int, translation: CGFloat, rowHeight: CGFloat) {
        self.source = source
        self.rowHeight = rowHeight
        let top = -CGFloat(source) * rowHeight
        let bottom = CGFloat(count - 1 - source) * rowHeight
        self.translation = min(bottom, max(top, translation))
        destination = source + Int((self.translation / rowHeight).rounded())
    }

    func offset(for index: Int) -> CGFloat {
        if index == source { return translation }
        if index > source && index <= destination { return -rowHeight }
        if index < source && index >= destination { return rowHeight }
        return 0
    }
}

struct SoundFontPriority: View {
    @Bindable var player: Player
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ScaledMetric private var rowHeight: CGFloat = 32
    @Namespace private var list
    @GestureState private var drag: SoundFontDrag?
    private let preferences = Preferences.shared

    var body: some View {
        let files = player.settings.soundFontPriority
        VStack(alignment: .leading, spacing: 8) {
            if files.count > 1 {
                Text("SoundFont priority").fontWeight(.medium)
                VStack(spacing: 0) {
                    ForEach(Array(files.enumerated()), id: \.element) { index, file in
                        row(file, index: index, files: files)
                            .zIndex(drag?.source == index ? 1 : 0)
                    }
                }
                .coordinateSpace(name: list)
            }
            if player.importingBank {
                ProgressView("Adding SoundFonts…")
            } else if preferences.soundFonts.isEmpty {
                Button("Add SoundFonts…", systemImage: "plus", action: player.chooseBank)
            } else {
                Menu {
                    SoundFontMenuItems(nodes: preferences.soundFontTree, selected: Set(files)) { file in
                        player.settings.soundFontPriority.append(file)
                    }
                    Divider()
                    Button("Choose Files…", action: player.chooseBank)
                } label: {
                    Label("Add SoundFont", systemImage: "plus")
                }
                .fixedSize()
            }
            if !files.isEmpty {
                Text("Each program uses the first matching SoundFont, then the system bank.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func row(_ file: URL, index: Int, files: [URL]) -> some View {
        let name = file.lastPathComponent
        let moving = drag?.source == index
        return HStack(spacing: 4) {
            Text("\(index + 1)").monospacedDigit().foregroundStyle(.secondary)
            HStack(spacing: 4) {
                handle(file, index: index, files: files)
                VStack(alignment: .leading, spacing: 1) {
                    Text(name).lineLimit(1).truncationMode(.middle)
                    if !FileManager.default.isReadableFile(atPath: file.path) {
                        Label("Unavailable", systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                    } else if !preferences.soundFonts.contains(file.standardizedFileURL) {
                        Text("Project only").foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .help(file.path)
                Button("Remove \(name)", systemImage: "minus.circle") {
                    player.settings.soundFontPriority.removeAll { $0 == file }
                }
                .buttonStyle(.borderless).labelStyle(.iconOnly).help("Remove from playback")
            }
            .frame(height: rowHeight)
            .background {
                if moving {
                    RoundedRectangle(cornerRadius: 6).fill(.regularMaterial)
                        .shadow(color: .black.opacity(0.15), radius: 3, y: 1)
                }
            }
            .offset(y: drag?.offset(for: index) ?? 0)
            .animation(
                drag == nil || moving || reduceMotion ? nil : .easeInOut(duration: 0.14), value: drag?.destination)
        }
    }

    private func handle(_ file: URL, index: Int, files: [URL]) -> some View {
        func move(to destination: Int) {
            guard files == player.settings.soundFontPriority, files.indices.contains(destination),
                destination != index
            else { return }
            player.settings.moveSoundFont(file, to: destination)
        }
        func preview(_ value: DragGesture.Value) -> SoundFontDrag {
            SoundFontDrag(
                source: index, count: files.count, translation: value.translation.height, rowHeight: rowHeight)
        }
        return Image(systemName: "line.3.horizontal")
            .font(.body.weight(.medium)).foregroundStyle(.secondary)
            .frame(width: 24, height: rowHeight).contentShape(Rectangle())
            .highPriorityGesture(
                DragGesture(minimumDistance: 3, coordinateSpace: .named(list))
                    .updating($drag) { value, state, _ in state = preview(value) }
                    .onEnded { move(to: preview($0).destination) }
            )
            .help("Drag to change priority")
            .focusable()
            .onMoveCommand { direction in
                if direction == .up { move(to: index - 1) }
                if direction == .down { move(to: index + 1) }
            }
            .accessibilityLabel("Reorder \(file.lastPathComponent)")
            .accessibilityValue("Priority \(index + 1) of \(files.count)")
            .accessibilityAdjustableAction { direction in
                move(to: direction == .increment ? index - 1 : index + 1)
            }
    }
}

struct SoundFontPreferences: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private let preferences = Preferences.shared
    @State private var over = false
    @State private var adding = false
    @State private var errors = [String]()
    @State private var expanded = Set<SoundFontNode.ID>()

    private static let indent: CGFloat = 20

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("SoundFonts").font(.headline)
                Spacer()
                if adding { ProgressView().controlSize(.small) }
                Button("Add SoundFonts…", systemImage: "plus") {
                    add(SoundFontLibrary.choose())
                }.disabled(adding)
            }
            List(SoundFontNode.visible(preferences.soundFontTree, expanded: expanded)) { node in
                Group {
                    if let file = node.file {
                        soundFontRow(file, name: node.name)
                            .padding(.leading, Self.indent)
                    } else {
                        folderRow(node)
                    }
                }
                .padding(.leading, CGFloat(node.depth) * Self.indent)
                .transition(reduceMotion ? .identity : .opacity.combined(with: .offset(y: -6)))
            }
            .listStyle(.inset)
            .transaction { if reduceMotion { $0.disablesAnimations = true } }
            .overlay {
                if preferences.soundFonts.isEmpty {
                    ContentUnavailableView(
                        "No SoundFonts Added", systemImage: "waveform",
                        description: Text("Drop a folder or SF2, SF3, SFZ or DLS files here."))
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 9))
            .overlay {
                RoundedRectangle(cornerRadius: 9)
                    .strokeBorder(over ? Color.accentColor : .primary.opacity(0.14), lineWidth: over ? 2 : 1)
            }
            .dropDestination(for: URL.self) { urls, _ in
                guard !adding, urls.contains(where: SoundFontLibrary.accepts) else { return false }
                add(urls)
                return true
            } isTargeted: {
                over = $0
            }
            HStack(spacing: 12) {
                Text(
                    "Drop a folder to group its SoundFonts. Cascanto copies banks and SFZ samples to Application Support. "
                        + "Removing one from this list keeps the copy for existing projects."
                )
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Spacer()
                let folder = preferences.soundFontLibrary.directory
                Button("Show in Finder") { NSWorkspace.shared.open(folder) }
                    .disabled(!FileManager.default.fileExists(atPath: folder.path))
            }
        }
        .padding(20)
        .alert(
            "Couldn’t add SoundFonts",
            isPresented: Binding(get: { !errors.isEmpty }, set: { if !$0 { errors = [] } })
        ) {
            Button("OK") { errors = [] }
        } message: {
            Text(errors.joined(separator: "\n\n"))
        }
    }

    private func folderRow(_ node: SoundFontNode) -> some View {
        let open = expanded.contains(node.id)
        return Button {
            withAnimation(reduceMotion ? nil : .smooth(duration: 0.22)) {
                if open { expanded.remove(node.id) } else { expanded.insert(node.id) }
            }
        } label: {
            HStack(spacing: 0) {
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    .frame(width: 12, height: 12)
                    .rotationEffect(.degrees(open ? 90 : 0))
                    .frame(width: Self.indent, alignment: .leading)
                Image(systemName: "folder").font(.title3).foregroundStyle(.tint)
                    .frame(width: Self.indent)
                Text(node.name).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                    .padding(.leading, 8)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 5)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(node.name)
        .accessibilityValue(open ? "Expanded" : "Collapsed")
        .help(node.name)
    }

    private func soundFontRow(_ url: URL, name: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "waveform").font(.title2).foregroundStyle(.tint)
                .frame(width: Self.indent).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(name).fontWeight(.medium)
                if let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize {
                    Text(size.formatted(.byteCount(style: .file))).font(.caption).foregroundStyle(.secondary)
                }
            }.lineLimit(1).truncationMode(.middle).help(url.path)
            Spacer()
            if !FileManager.default.isReadableFile(atPath: url.path) {
                Label("Unavailable", systemImage: "exclamationmark.triangle").foregroundStyle(.secondary)
            }
            Button("Remove SoundFont", systemImage: "minus.circle") {
                preferences.removeSoundFont(url)
            }
            .labelStyle(.iconOnly).buttonStyle(.borderless)
            .help("Remove \(url.lastPathComponent) from the list")
        }.padding(.vertical, 4)
    }

    private func add(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        adding = true
        Task {
            errors = await preferences.addSoundFonts(urls).failures
            adding = false
        }
    }
}

/// Tracks on the same MIDI port and channel share an instrument.
struct ChannelInstruments: View {
    let files: [URL]
    let channels: [Int]
    @Binding var settings: Settings
    @State private var expanded = false
    @State private var programs: [SoundFontProgram]?
    @State private var failure: String?

    var body: some View {
        DisclosureGroup("Channel instruments", isExpanded: $expanded) {
            if expanded {
                VStack(alignment: .leading, spacing: 8) {
                    if let programs {
                        ForEach(channels, id: \.self) { channel in
                            channelMenu(channel, programs: programs)
                        }
                        if !settings.channelPrograms.isEmpty {
                            Button("Follow song on all channels") { settings.channelPrograms = [:] }
                        }
                        Text("Selections apply across this project.")
                            .font(.caption).foregroundStyle(.secondary)
                    } else if let failure {
                        Text(failure).foregroundStyle(.secondary)
                    } else {
                        ProgressView("Reading instruments…")
                    }
                }
                .task(id: files) {
                    programs = nil
                    failure = nil
                    do {
                        let choices = try await Preferences.shared.soundFontLibrary.availablePrograms(files)
                        if !Task.isCancelled { programs = choices }
                    } catch {
                        if !Task.isCancelled { failure = error.localizedDescription }
                    }
                }
            }
        }
    }

    private static let families = [
        "Piano", "Chromatic percussion", "Organ", "Guitar", "Bass", "Strings", "Ensemble", "Brass",
        "Reed", "Pipe", "Synth lead", "Synth pad", "Synth effects", "Ethnic", "Percussive", "Sound effects",
    ]

    @ViewBuilder private func channelMenu(_ channel: Int, programs: [SoundFontProgram]) -> some View {
        let choices = programs.filter { $0.id.percussion == MIDIRoute.percussion(channel) }
        let selection = settings.channelPrograms[channel]
        let name = choices.first { $0.id == selection }?.name
        let number = MIDIRoute.channel(channel) + 1
        let label = MIDIRoute.percussion(channel) ? "10 · Drums" : "Channel \(number)"
        let prefix = (channels.last ?? 0) >= 16 ? "Port \(MIDIRoute.port(channel)) · " : ""
        LabeledContent(prefix + label) {
            if choices.isEmpty && selection == nil {
                Text("System bank").foregroundStyle(.secondary)
            } else {
                let title = name ?? selection.map { "Program \($0.program)" } ?? "Follow song"
                Menu(title) {
                    Button("Follow song") { settings.channelPrograms[channel] = nil }
                    Divider()
                    if choices.count <= 24 || MIDIRoute.percussion(channel) {
                        options(choices, channel: channel)
                    } else {
                        let groups = Dictionary(grouping: choices) { Int($0.id.program) / 8 }
                        ForEach(groups.keys.sorted(), id: \.self) { index in
                            Menu(Self.families[index]) { options(groups[index] ?? [], channel: channel) }
                        }
                    }
                }
                .lineLimit(1)
            }
        }
    }

    private func options(_ choices: [SoundFontProgram], channel: Int) -> some View {
        ForEach(choices) { program in
            let id = program.id
            let label = "\(id.program)  \(program.name)" + (id.lsb == 0 ? "" : " · Bank \(id.lsb)")
            Button {
                settings.channelPrograms[channel] = id
            } label: {
                if settings.channelPrograms[channel] == id {
                    Label(label, systemImage: "checkmark")
                } else {
                    Text(label)
                }
            }
        }
    }
}
