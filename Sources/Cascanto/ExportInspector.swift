import SwiftUI
import UniformTypeIdentifiers

/// Kept with the document so hiding the inspector or switching tabs leaves
/// the render running. Export choices don't change the saved project.
@MainActor @Observable final class ExportSession {
    enum Resolution: Int, CaseIterable {
        case hd = 720
        case fullHD = 1080
        case quadHD = 1440
        case ultraHD = 2160
        case custom = 0

        var width: Int { rawValue * 16 / 9 }
        var title: String { self == .custom ? "Custom" : "\(width) × \(rawValue)" }
    }

    var resolution = Resolution.fullHD
    var customWidth = "1920"
    var customHeight = "1080"
    var fps = 60
    var quality = MovieSettings.Quality.standard
    var includeAudio = true
    private(set) var progress = 0.0
    private(set) var destination: URL?
    private(set) var task: Task<Void, Never>?

    var video: MovieSettings {
        MovieSettings(
            width: resolution == .custom ? Int(customWidth) ?? 0 : resolution.width,
            height: resolution == .custom ? Int(customHeight) ?? 0 : resolution.rawValue,
            fps: fps, quality: quality, includeAudio: includeAudio)
    }

    func chooseDestination(for player: Player, settings: Settings) {
        guard task == nil, let song = player.song, video.valid else { return }
        let movie = MovieExport(song: song, settings: settings, video: video)
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.mpeg4Movie]
        panel.canCreateDirectories = true
        panel.nameFieldStringValue = (player.current?.name ?? "Performance") + ".mp4"
        panel.prompt = "Export"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        destination = url
        progress = 0
        task = Task { [weak player] in
            defer { task = nil }
            do {
                try await movie.write(to: url) { self.progress = $0 }
                progress = 1
            } catch {
                destination = nil
                if !Task.isCancelled { player?.message = "Couldn’t export the movie. \(error.localizedDescription)" }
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
            Section("Exporting MP4") {
                VStack(alignment: .leading, spacing: 8) {
                    Text(url.lastPathComponent).lineLimit(1).truncationMode(.middle)
                    ProgressView(value: session.progress)
                    HStack {
                        Text(session.progress, format: .percent.precision(.fractionLength(0))).monospacedDigit()
                        Spacer()
                        Button("Cancel", action: session.cancel)
                    }
                }
            }
        } else {
            Section("Current song") {
                if let song = player.song {
                    let seconds = Int(ceil(song.duration / player.settings.rate))
                    let duration = String(format: "%d:%02d", seconds / 60, seconds % 60)
                    HStack {
                        Text(player.current?.name ?? "Performance").fontWeight(.medium).lineLimit(1)
                        Spacer()
                        Text(duration).monospacedDigit().foregroundStyle(.secondary)
                    }
                    Text("Full score and piano roll at \(player.settings.rate, format: .percent) speed.")
                        .foregroundStyle(.secondary)
                } else {
                    Text(player.loading ? "Reading song…" : "Open a song to export a movie.")
                        .foregroundStyle(.secondary)
                }
            }
        }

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
        }.disabled(session.task != nil)

        if session.task == nil {
            Section {
                Button {
                    session.chooseDestination(for: player, settings: appearance.apply(to: player.settings))
                } label: {
                    Label("Export MP4…", systemImage: "square.and.arrow.up").frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent).controlSize(.regular)
                .disabled(player.song == nil || !session.video.valid)
            } footer: {
                Text(session.includeAudio ? "H.264 video with stereo AAC audio" : "H.264 video without audio")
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
}
