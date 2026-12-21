import Metal
import SwiftUI
import UniformTypeIdentifiers

@MainActor @Observable final class VideoImport {
    private(set) var task: Task<Void, Never>?
    private(set) var progress: Double?

    nonisolated static func link(_ text: String) throws -> URL {
        guard let url = URL(string: text.trimmingCharacters(in: .whitespacesAndNewlines)),
            url.scheme?.lowercased() == "https", let host = url.host(), !host.isEmpty,
            url.user == nil, url.password == nil
        else { throw VideoError(message: "Enter an HTTPS link to a YouTube video or a video file.") }
        _ = try YouTubeVideo.id(in: url)
        return url
    }

    // Import once. Reopening a project or exporting it never contacts a
    // provider, even when the original file link was temporary or signed.
    nonisolated static func prepare(
        _ source: URL, session: URLSession = .shared,
        directory: URL = .temporaryDirectory,
        resolveYouTube: @Sendable (String) async throws -> YouTubeVideo = YouTubeVideo.resolve,
        progress: @MainActor @Sendable (Double) -> Void = { _ in }
    ) async throws -> EmbeddedVideo {
        try Task.checkCancellation()
        let files = FileManager.default
        let movie: EmbeddedVideo
        if source.isFileURL {
            movie = try EmbeddedVideo(contentsOf: source)
        } else {
            let folder = directory.appending(component: UUID().uuidString, directoryHint: .isDirectory)
            try files.createDirectory(at: folder, withIntermediateDirectories: true)
            defer { try? files.removeItem(at: folder) }
            let file: URL
            if let id = try YouTubeVideo.id(in: source) {
                let video = try await resolveYouTube(id)
                file = try await video.download(id: id, into: folder, session: session, progress: progress)
            } else {
                file = try await download(source, into: folder, session: session)
            }
            try Task.checkCancellation()
            movie = try EmbeddedVideo(contentsOf: file)
        }
        // Validate the actual snapshot the project will play, after download cleanup.
        try Task.checkCancellation()
        guard let device = MTLCreateSystemDefaultDevice() else { throw GPUError(message: "Video requires Metal.") }
        let reader = try await VideoReader(source: .embedded(movie), device: device)
        _ = try await reader.frame(at: 0)
        try Task.checkCancellation()
        return movie
    }

    private nonisolated static func download(_ source: URL, into folder: URL, session: URLSession) async throws -> URL {
        let (temporary, response) = try await session.download(from: source)
        defer { try? FileManager.default.removeItem(at: temporary) }
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode),
            http.url?.scheme == "https", http.mimeType != "text/html"
        else {
            throw VideoError(message: "The link didn’t return a video. Use a YouTube link or a direct MP4 or MOV link.")
        }
        try Task.checkCancellation()
        let name = response.suggestedFilename ?? source.lastPathComponent
        let candidate = URL(fileURLWithPath: name).lastPathComponent
        let safeName =
            ["mp4", "mov", "m4v"].contains((candidate as NSString).pathExtension.lowercased())
            ? candidate : "Background.mp4"
        let file = folder.appending(component: safeName, directoryHint: .notDirectory)
        try FileManager.default.moveItem(at: temporary, to: file)
        return file
    }

    func add(_ source: URL, to player: Player) {
        guard task == nil else { return }
        task = Task { [weak player] in
            defer {
                task = nil
                progress = nil
            }
            do {
                let movie = try await Self.prepare(source, progress: { self.progress = $0 })
                guard let player, !Task.isCancelled else { return }
                player.settings.nocturne.video.embed(movie)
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
            if let source = video.wrappedValue.source {
                HStack {
                    Label(source.name, systemImage: "film")
                        .lineLimit(1).truncationMode(.middle).help(video.wrappedValue.file?.path ?? source.name)
                    Spacer()
                    if case .linked(let file) = source {
                        Button("Embed") { session.add(file, to: player) }
                        Button("Show in Finder", systemImage: "magnifyingglass") {
                            NSWorkspace.shared.activateFileViewerSelecting([file])
                        }.buttonStyle(.borderless).labelStyle(.iconOnly).help("Show in Finder")
                    }
                    Button("Remove video", systemImage: "xmark.circle.fill") {
                        video.wrappedValue = BackgroundVideo()
                    }.buttonStyle(.borderless).labelStyle(.iconOnly).help("Remove video")
                }.disabled(session.task != nil)
            }
            if session.task != nil {
                HStack {
                    ProgressView().controlSize(.small)
                    if let progress = session.progress, progress < 1 {
                        Text("Downloading \(progress, format: .percent.precision(.fractionLength(0)))")
                            .monospacedDigit()
                    } else {
                        Text("Adding video…")
                    }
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
            if video.wrappedValue.source != nil {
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
            switch video.wrappedValue.source {
            case nil:
                Text("Choose a movie on this Mac or paste a link to a YouTube video or video file.")
            case .linked:
                Text("This older project links to a movie on this Mac. Click Embed to save a copy in the project.")
            case .embedded(let movie):
                let size = movie.data.count.formatted(.byteCount(style: .file))
                Text("The project includes the full movie (\(size)). It plays silently and appears in MP4 exports.")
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
                .accessibilityLabel("YouTube or direct video link").onSubmit(addLink)
            Text(
                "Paste a YouTube link or a direct MP4 or MOV link. Cascanto saves the movie inside the project. "
                    + "Only import videos you have permission to download and use."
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
