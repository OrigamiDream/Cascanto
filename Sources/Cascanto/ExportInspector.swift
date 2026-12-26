import SwiftUI
import UniformTypeIdentifiers

/// Kept with the document so hiding the inspector or switching tabs leaves
/// the render running. Export choices don't change the saved project.
@MainActor @Observable final class ExportSession {
    enum Format: String, CaseIterable {
        case mp4 = "MP4"
        case midi = "MIDI"

        var contentType: UTType { self == .mp4 ? .mpeg4Movie : .midi }
        var fileExtension: String { self == .mp4 ? "mp4" : "mid" }
    }

    enum Resolution: Int, CaseIterable {
        case hd = 720
        case fullHD = 1080
        case quadHD = 1440
        case ultraHD = 2160
        case custom = 0

        var width: Int { rawValue * 16 / 9 }
        var title: String { self == .custom ? "Custom" : "\(width) × \(rawValue)" }
    }

    var format = Format.mp4
    var resolution = Resolution.fullHD
    var customWidth = "1920"
    var customHeight = "1080"
    var fps = 60
    var quality = MovieSettings.Quality.standard
    var includeAudio = true
    var leadingMargin = MovieSettings().leadingMargin
    var trailingMargin = MovieSettings().trailingMargin
    var fadeBackgroundVideo = MovieSettings().fadeBackgroundVideo
    private(set) var progress = 0.0
    private(set) var destination: URL?
    private(set) var task: Task<Void, Never>?

    var video: MovieSettings {
        MovieSettings(
            width: resolution == .custom ? Int(customWidth) ?? 0 : resolution.width,
            height: resolution == .custom ? Int(customHeight) ?? 0 : resolution.rawValue,
            fps: fps, quality: quality, includeAudio: includeAudio,
            leadingMargin: leadingMargin, trailingMargin: trailingMargin, fadeBackgroundVideo: fadeBackgroundVideo)
    }

    var valid: Bool { format == .midi || video.valid }

    func chooseDestination(for player: Player, settings: Settings, short: ShortsMovie? = nil) {
        guard task == nil, let song = player.song, let source = player.current, valid else { return }
        let format = format
        let video = video
        let panel = NSSavePanel()
        panel.allowedContentTypes = [format.contentType]
        panel.canCreateDirectories = true
        panel.nameFieldStringValue = source.name + (short == nil ? "" : " — Shorts") + "." + format.fileExtension
        panel.prompt = "Export"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        destination = url
        progress = 0
        task = Task { [weak player] in
            defer { task = nil }
            do {
                switch format {
                case .mp4:
                    let movie = MovieExport(song: song, settings: settings, video: video, short: short)
                    try await movie.write(to: url) { self.progress = $0 }
                case .midi:
                    try await MIDIExport(song: song, source: source).write(to: url)
                }
                progress = 1
            } catch {
                destination = nil
                if !Task.isCancelled {
                    player?.message = "Couldn’t export \(format.rawValue). \(error.localizedDescription)"
                }
            }
        }
    }

    func cancel() { task?.cancel() }
}

struct ExportInspector: View {
    let player: Player
    @Bindable var session: ExportSession
    private var appearance = PerformanceAppearance()

    init(player: Player, session: ExportSession) {
        self.player = player
        self.session = session
    }

    var body: some View {
        if let url = session.destination, session.task != nil {
            Section("Exporting \(session.format.rawValue)") {
                VStack(alignment: .leading, spacing: 8) {
                    Text(url.lastPathComponent).lineLimit(1).truncationMode(.middle)
                    if session.format == .mp4 { ProgressView(value: session.progress) }
                    HStack {
                        if session.format == .mp4 {
                            Text(session.progress, format: .percent.precision(.fractionLength(0))).monospacedDigit()
                        } else {
                            ProgressView().controlSize(.small)
                        }
                        Spacer()
                        Button("Cancel", action: session.cancel)
                    }
                }
            }
        } else {
            Section("Current song") {
                Picker("Format", selection: $session.format) {
                    ForEach(ExportSession.Format.allCases, id: \.self) { Text($0.rawValue) }
                }.pickerStyle(.segmented)
                if let song = player.song {
                    let rate = session.format == .mp4 ? player.settings.rate : 1
                    let seconds = Int(ceil(song.duration / rate))
                    let duration = String(format: "%d:%02d", seconds / 60, seconds % 60)
                    HStack {
                        Text(player.current?.name ?? "Performance").fontWeight(.medium).lineLimit(1)
                        Spacer()
                        Text(duration).monospacedDigit().foregroundStyle(.secondary)
                    }
                    if session.format == .mp4 {
                        Text("\(player.settings.performanceLabel) at \(rate, format: .percent) speed.")
                            .foregroundStyle(.secondary)
                    } else {
                        Text("Full song at its original tempo.").foregroundStyle(.secondary)
                    }
                } else {
                    Text(player.loading ? "Reading song…" : "Open a song to export.")
                        .foregroundStyle(.secondary)
                }
            }
        }

        if session.format == .mp4 {
            videoOptions.disabled(session.task != nil)
            timingOptions.disabled(session.task != nil)
        }

        if session.task == nil {
            Section {
                Button {
                    session.chooseDestination(for: player, settings: appearance.apply(to: player.settings))
                } label: {
                    Label("Export \(session.format.rawValue)…", systemImage: "square.and.arrow.up")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent).controlSize(.regular)
                .disabled(player.song == nil || !session.valid)
            } footer: {
                if session.format == .mp4 {
                    Text(session.includeAudio ? "H.264 video with stereo AAC audio" : "H.264 video without audio")
                } else if let song = player.song {
                    if song.written != nil {
                        Text("Standard MIDI with one track per staff.")
                    } else if player.current?.edits != nil {
                        Text("Standard MIDI with your note edits.")
                    } else {
                        Text("Exact copy of the original MIDI file.")
                    }
                }
            }
            if let url = session.destination {
                Section("Export complete") {
                    Label(url.lastPathComponent, systemImage: "checkmark.circle.fill")
                        .lineLimit(1).truncationMode(.middle)
                    Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                }
            }
        }
    }

    private var videoOptions: some View {
        Section("Video") {
            Picker("Resolution", selection: $session.resolution) {
                ForEach(ExportSession.Resolution.allCases, id: \.self) { Text($0.title) }
            }
            if session.resolution == .custom {
                HStack {
                    TextField("Width", text: $session.customWidth).accessibilityLabel("Width in pixels")
                    Text("×").foregroundStyle(.secondary)
                    TextField("Height", text: $session.customHeight).accessibilityLabel("Height in pixels")
                    Text("px").foregroundStyle(.secondary)
                }.labelsHidden().monospacedDigit().textFieldStyle(.roundedBorder)
                if !session.video.valid {
                    Text("Enter even dimensions of at least 320 × 240, up to 3840 per side and 8,294,400 pixels total.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            Picker("Frame rate", selection: $session.fps) {
                ForEach(MovieSettings.frameRates, id: \.self) { Text("\($0) fps") }
            }
            Picker("Quality", selection: $session.quality) {
                ForEach(MovieSettings.Quality.allCases, id: \.self) { Text($0.rawValue) }
            }
            Toggle("Include audio", isOn: $session.includeAudio)
            if session.includeAudio && player.settings.volume == 0 && session.task == nil {
                Label("Volume is muted in Sound.", systemImage: "speaker.slash")
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var timingOptions: some View {
        Section {
            margin("Leading margin", $session.leadingMargin)
            margin("Trailing margin", $session.trailingMargin)
            Toggle("Fade background video", isOn: $session.fadeBackgroundVideo)
                .disabled(session.trailingMargin == 0)
                .help("Fade the video into the background color over the trailing margin during playback and export.")
            if let song = player.song, session.task == nil {
                let movie = MovieExport(
                    song: song, settings: appearance.apply(to: player.settings), video: session.video)
                LabeledContent("Movie duration") {
                    let pattern = Duration.TimeFormatStyle.Pattern.minuteSecond(
                        padMinuteToLength: 1, fractionalSecondsLength: 1)
                    Text(movie.duration, format: .time(pattern: pattern)).monospacedDigit()
                }
            }
        } header: {
            Text("Timing")
        } footer: {
            Text("The ending extends if strike effects need more time to fade.")
        }
    }

    private func margin(_ title: String, _ seconds: Binding<Double>) -> some View {
        Stepper(value: seconds, in: MovieSettings.marginRange, step: 0.5) {
            HStack {
                Text(title)
                Spacer()
                Text("\(seconds.wrappedValue, format: .number.precision(.fractionLength(1))) s")
                    .monospacedDigit().foregroundStyle(.secondary)
            }
        }
        .accessibilityLabel("\(title) in seconds")
    }
}
