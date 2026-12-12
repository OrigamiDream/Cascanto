import AppKit
import AudioToolbox
import SwiftUI
import UniformTypeIdentifiers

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

    static func validate(_ file: URL) throws {
        var info: Unmanaged<CFArray>?
        let status = CopyInstrumentInfoFromSoundBank(file as CFURL, &info)
        guard let instruments = info?.takeRetainedValue(), status == noErr, CFArrayGetCount(instruments) > 0 else {
            throw CocoaError(.fileReadCorruptFile)
        }
    }

    func importFile(_ source: URL) throws -> URL {
        guard Self.recognizes(source) else { throw CocoaError(.fileReadCorruptFile) }
        // Copy the actual bank even when the file dropped in Settings is a symlink.
        let file = source.resolvingSymlinksInPath()
        guard try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
            throw CocoaError(.fileReadCorruptFile)
        }
        try Self.validate(SoundFont3.playableFile(source))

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
