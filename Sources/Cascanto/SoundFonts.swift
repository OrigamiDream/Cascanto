import AppKit
import AudioToolbox
import SwiftUI
import UniformTypeIdentifiers

struct SoundFontProgram: Identifiable, Sendable {
    struct ID: Hashable, Codable, Sendable {
        var msb, lsb, program: UInt8
        var percussion: Bool { msb == kAUSampler_DefaultPercussionBankMSB }

        static func standard(channel: Int, program: UInt8 = 0) -> Self {
            let bank =
                MIDIRoute.percussion(channel) ? kAUSampler_DefaultPercussionBankMSB : kAUSampler_DefaultMelodicBankMSB
            return Self(msb: UInt8(bank), lsb: 0, program: program)
        }
    }

    let id: ID
    let name: String
}

/// Serialize imports so two projects can never choose the same destination for different banks.
actor SoundFontLibrary {
    static let defaultDirectory = URL.applicationSupportDirectory.appending(
        path: "Cascanto/SoundFonts", directoryHint: .isDirectory)
    private static let extensions = ["sf2", "sf3", "dls"]
    let directory: URL

    init(directory: URL) { self.directory = directory }

    @MainActor static func choose(multiple: Bool) -> [URL] {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = extensions.compactMap { UTType(filenameExtension: $0) }
        panel.allowsMultipleSelection = multiple
        panel.prompt = multiple ? "Add" : "Add and Use"
        return panel.runModal() == .OK ? panel.urls : []
    }

    static func recognizes(_ url: URL) -> Bool {
        url.isFileURL && extensions.contains(url.pathExtension.lowercased())
    }

    static func programs(in file: URL) throws -> [SoundFontProgram] {
        var info: Unmanaged<CFArray>?
        let status = CopyInstrumentInfoFromSoundBank(file as CFURL, &info)
        guard let instruments = info?.takeRetainedValue() as? [[String: Any]], status == noErr else {
            throw CocoaError(.fileReadCorruptFile)
        }
        var seen = Set<SoundFontProgram.ID>()
        let programs = instruments.compactMap { entry -> SoundFontProgram? in
            guard let msb = entry[kInstrumentInfoKey_MSB] as? UInt8,
                let lsb = entry[kInstrumentInfoKey_LSB] as? UInt8,
                let program = entry[kInstrumentInfoKey_Program] as? UInt8,
                msb < 128, lsb < 128, program < 128
            else { return nil }
            let id = SoundFontProgram.ID(msb: msb, lsb: lsb, program: program)
            guard seen.insert(id).inserted else { return nil }
            return SoundFontProgram(id: id, name: entry[kInstrumentInfoKey_Name] as? String ?? "Program \(program)")
        }
        guard !programs.isEmpty else { throw CocoaError(.fileReadCorruptFile) }
        return programs
    }

    func availablePrograms(_ url: URL) throws -> [SoundFontProgram] {
        try Self.programs(in: SoundFont3.playableFile(url)).sorted {
            ($0.id.msb, $0.id.lsb, $0.id.program) < ($1.id.msb, $1.id.lsb, $1.id.program)
        }
    }

    func importFile(_ source: URL) throws -> URL {
        guard Self.recognizes(source) else { throw CocoaError(.fileReadCorruptFile) }
        // Copy the actual bank even when the file dropped in Settings is a symlink.
        let file = source.resolvingSymlinksInPath()
        guard try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
            throw CocoaError(.fileReadCorruptFile)
        }
        _ = try Self.programs(in: SoundFont3.playableFile(source))

        let manager = FileManager.default
        try manager.createDirectory(at: directory, withIntermediateDirectories: true)
        var destination = directory.appending(component: source.lastPathComponent, directoryHint: .notDirectory)
        let base = source.deletingPathExtension().lastPathComponent
        var index = 2
        while manager.fileExists(atPath: destination.path) {
            if manager.contentsEqual(atPath: file.path, andPath: destination.path) { return destination }
            destination = directory.appending(
                component: "\(base) \(index).\(source.pathExtension)", directoryHint: .notDirectory)
            index += 1
        }

        // A failed or interrupted copy must never take the final name.
        let temporary = directory.appending(component: ".\(UUID().uuidString)", directoryHint: .notDirectory)
        defer { try? manager.removeItem(at: temporary) }
        try manager.copyItem(at: file, to: temporary)
        try manager.moveItem(at: temporary, to: destination)
        return destination
    }
}

struct SoundFontPreferences: View {
    private let preferences = Preferences.shared
    @State private var over = false
    @State private var adding = false
    @State private var errors = [String]()

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("SoundFonts").font(.headline)
                Spacer()
                if adding { ProgressView().controlSize(.small) }
                Button("Add SoundFonts…", systemImage: "plus") {
                    add(SoundFontLibrary.choose(multiple: true))
                }.disabled(adding)
            }
            List(preferences.soundFonts, id: \.self) { url in
                HStack(spacing: 10) {
                    Image(systemName: "waveform").font(.title2).foregroundStyle(.tint).accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(url.lastPathComponent).fontWeight(.medium)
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
            .listStyle(.inset)
            .overlay {
                if preferences.soundFonts.isEmpty {
                    ContentUnavailableView(
                        "No SoundFonts Added", systemImage: "waveform",
                        description: Text("Drop SF2, SF3 or DLS files here or click Add SoundFonts."))
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 9))
            .overlay {
                RoundedRectangle(cornerRadius: 9)
                    .strokeBorder(over ? Color.accentColor : .primary.opacity(0.14), lineWidth: over ? 2 : 1)
            }
            .dropDestination(for: URL.self) { urls, _ in
                guard !adding, urls.contains(where: SoundFontLibrary.recognizes) else { return false }
                add(urls)
                return true
            } isTargeted: {
                over = $0
            }
            HStack(spacing: 12) {
                Text(
                    "Cascanto copies SoundFonts to Application Support. "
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

    private func add(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        adding = true
        Task {
            var failures = [String]()
            for url in urls {
                do {
                    _ = try await preferences.addSoundFont(url)
                } catch {
                    failures.append("\(url.lastPathComponent) — \(error.localizedDescription)")
                }
            }
            errors = failures
            adding = false
        }
    }
}

/// Tracks on the same MIDI port and channel share an instrument.
struct ChannelInstruments: View {
    let file: URL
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
                        Text("Selections apply across this project. Missing instruments use the system bank.")
                            .font(.caption).foregroundStyle(.secondary)
                    } else if let failure {
                        Text(failure).foregroundStyle(.secondary)
                    } else {
                        ProgressView("Reading instruments…")
                    }
                }
                .task(id: file) {
                    programs = nil
                    failure = nil
                    do {
                        let choices = try await Preferences.shared.soundFontLibrary.availablePrograms(file)
                        if !Task.isCancelled { programs = choices }
                    } catch {
                        if !Task.isCancelled { failure = "Unable to read \(file.lastPathComponent)." }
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
            if choices.isEmpty {
                Text("System bank").foregroundStyle(.secondary)
            } else {
                Menu(name ?? "Follow song") {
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
