import Metal
import SwiftUI
import UniformTypeIdentifiers

@MainActor @Observable final class VideoImport {
    private(set) var task: Task<Void, Never>?

    nonisolated static func link(_ text: String) throws -> URL {
        guard let url = URL(string: text.trimmingCharacters(in: .whitespacesAndNewlines)),
            url.scheme?.lowercased() == "https", let host = url.host()?.lowercased(), !host.isEmpty,
            url.user == nil, url.password == nil
        else { throw VideoError(message: "Enter a direct HTTPS video link.") }
        if ["youtube.com", "youtu.be", "youtube-nocookie.com"].contains(where: {
            host == $0 || host.hasSuffix("." + $0)
        }) {
            throw VideoError(
                message: "YouTube doesn’t allow score overlays. Choose a local movie or a direct video file link.")
        }
        return url
    }

    // Import once. Reopening a project or exporting it never contacts a
    // provider, even when the original file link was temporary or signed.
    nonisolated static func prepare(
        _ source: URL, session: URLSession = .shared,
        directory: URL = URL.applicationSupportDirectory
            .appending(path: "Cascanto/Backgrounds", directoryHint: .isDirectory)
    ) async throws -> URL {
        let files = FileManager.default
        let file: URL
        if source.isFileURL {
            file = source
        } else {
            let (temporary, response) = try await session.download(from: source)
            defer { try? files.removeItem(at: temporary) }
            guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode),
                http.url?.scheme == "https", http.mimeType != "text/html"
            else {
                throw VideoError(message: "The link didn’t return a video. Use a direct MP4 or MOV file link.")
            }
            try Task.checkCancellation()
            let folder = directory.appending(component: UUID().uuidString, directoryHint: .isDirectory)
            let name = response.suggestedFilename ?? source.lastPathComponent
            let candidate = URL(fileURLWithPath: name).lastPathComponent
            let safeName =
                ["mp4", "mov", "m4v"].contains((candidate as NSString).pathExtension.lowercased())
                ? candidate : "Background.mp4"
            file = folder.appending(component: safeName, directoryHint: .notDirectory)
            try files.createDirectory(at: folder, withIntermediateDirectories: true)
            do {
                try files.moveItem(at: temporary, to: file)
            } catch {
                try? files.removeItem(at: folder)
                throw error
            }
        }
        do {
            guard let device = MTLCreateSystemDefaultDevice() else { throw GPUError(message: "Video requires Metal.") }
            let reader = try await VideoReader(file: file, device: device)
            _ = try await reader.frame(at: 0)
            try Task.checkCancellation()
            return file
        } catch {
            if !source.isFileURL { try? files.removeItem(at: file.deletingLastPathComponent()) }
            throw error
        }
    }

    func add(_ source: URL, to player: Player) {
        guard task == nil else { return }
        task = Task { [weak player] in
            defer { task = nil }
            do {
                let file = try await Self.prepare(source)
                guard let player, !Task.isCancelled else { return }
                player.settings.nocturne.video.file = file
            } catch {
                if !Task.isCancelled { player?.message = "Couldn’t add video. " + error.localizedDescription }
            }
        }
    }

    func cancel() { task?.cancel() }
}

struct VideoInspector: View {
    @Bindable var player: Player
    let session: VideoImport
    @State private var showLink = false
    @State private var link = ""
    @State private var warning: String?
    private var video: Binding<BackgroundVideo> { $player.settings.nocturne.video }

    var body: some View {
        Section {
            if let file = video.wrappedValue.file {
                HStack {
                    Label(file.lastPathComponent, systemImage: "film")
                        .lineLimit(1).truncationMode(.middle).help(file.path)
                    Spacer()
                    Button("Show in Finder", systemImage: "magnifyingglass") {
                        NSWorkspace.shared.activateFileViewerSelecting([file])
                    }.buttonStyle(.borderless).labelStyle(.iconOnly).help("Show in Finder")
                    Button("Remove video", systemImage: "xmark.circle.fill") {
                        video.wrappedValue = BackgroundVideo()
                    }.buttonStyle(.borderless).labelStyle(.iconOnly).help("Remove video")
                }.disabled(session.task != nil)
            }
            if session.task != nil {
                HStack {
                    ProgressView().controlSize(.small)
                    Text("Adding video…")
                    Spacer()
                    Button("Cancel", action: session.cancel)
                }
            } else {
                HStack {
                    Button("Choose File…", systemImage: "folder") {
                        let panel = NSOpenPanel()
                        panel.allowedContentTypes = [.movie]
                        panel.prompt = "Use Video"
                        if panel.runModal() == .OK, let url = panel.url { session.add(url, to: player) }
                    }
                    Button("Add Link…", systemImage: "link") {
                        warning = nil
                        showLink = true
                    }.popover(isPresented: $showLink) { linkForm }
                }
            }
            if video.wrappedValue.file != nil {
                adjustment("Video opacity", video.opacity)
                adjustment("Video blur", video.blur)
                Picker("Scaling", selection: video.sizing) {
                    ForEach(BackgroundVideo.Sizing.allCases, id: \.self) { Text($0.rawValue) }
                }.pickerStyle(.segmented)
                offsetControls
                Toggle("Loop video", isOn: video.loop)
            }
        } header: {
            Text("Background video")
        } footer: {
            if video.wrappedValue.file == nil {
                Text("Choose a movie on this Mac or import a direct video file link.")
            } else {
                Text("Video plays silently and is included in MP4 exports. Keep the file in place for this project.")
            }
        }
    }

    private func adjustment(_ label: String, _ amount: Binding<Double>) -> some View {
        VStack(spacing: 3) {
            LabeledContent(label, value: amount.wrappedValue, format: .percent.precision(.fractionLength(0)))
                .monospacedDigit()
            Slider(value: amount, in: 0...1).accessibilityLabel(label)
        }
    }

    private var offsetControls: some View {
        let offset = Binding<Double>(
            get: { video.wrappedValue.offset },
            set: { if BackgroundVideo.offsets.contains($0) { video.offset.wrappedValue = $0 } })
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 4) {
                Text("Offset")
                Spacer()
                TextField("Seconds", value: offset, format: .number.grouping(.never).precision(.fractionLength(2)))
                    .labelsHidden().textFieldStyle(.roundedBorder).frame(width: 76)
                    .monospacedDigit().multilineTextAlignment(.trailing).accessibilityLabel("Video offset in seconds")
                Text("s")
                Stepper("Video offset", value: offset, in: BackgroundVideo.offsets, step: 0.01).labelsHidden()
                Button("Reset offset", systemImage: "arrow.counterclockwise") { offset.wrappedValue = 0 }
                    .buttonStyle(.borderless).labelStyle(.iconOnly).help("Reset offset")
            }
            Text("Positive skips ahead in the video. Negative delays its start.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    private var linkForm: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Add Video Link").font(.headline)
            TextField("https://…", text: $link).textFieldStyle(.roundedBorder)
                .accessibilityLabel("Direct video link").onSubmit(addLink)
            Text(
                "Use a direct MP4 or MOV link, such as a Vimeo file link. Cascanto saves a local copy for playback and export."
            )
            .fixedSize(horizontal: false, vertical: true).foregroundStyle(.secondary)
            if let warning {
                Text(warning).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                Button("Cancel") { showLink = false }.keyboardShortcut(.cancelAction)
                Button("Import", action: addLink).keyboardShortcut(.defaultAction).disabled(link.isEmpty)
            }
        }.padding().frame(width: 310)
    }

    private func addLink() {
        do {
            let source = try VideoImport.link(link)
            showLink = false
            link = ""
            session.add(source, to: player)
        } catch {
            warning = error.localizedDescription
        }
    }
}
