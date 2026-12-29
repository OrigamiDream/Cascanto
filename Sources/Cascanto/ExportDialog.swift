import SwiftUI
import UniformTypeIdentifiers

/// The document owns background renders and remembers export choices without saving them to the project.
@MainActor @Observable final class ExportSession {
    enum Format: String, CaseIterable {
        case mp4 = "MP4"
        case midi = "MIDI"

        var symbol: String { self == .mp4 ? "film" : "music.note" }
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

    var isPresented = false
    var format = Format.mp4
    var resolution = Resolution.fullHD
    var customWidth = "1920"
    var customHeight = "1080"
    var fps = 60
    var quality = MovieSettings.Quality.standard
    var includeAudio = true
    var audioChannels = MovieSettings().audioChannels
    var leadingMargin = MovieSettings().leadingMargin
    var trailingMargin = MovieSettings().trailingMargin
    var fadeBackgroundVideo = MovieSettings().fadeBackgroundVideo
    private(set) var progress = 0.0
    private(set) var destination: URL?
    private(set) var task: Task<Void, Never>?
    var activeProgress: Double? { task == nil ? nil : progress }
    @ObservationIgnored var onFinish: (() -> Void)?

    var video: MovieSettings {
        MovieSettings(
            width: resolution == .custom ? Int(customWidth) ?? 0 : resolution.width,
            height: resolution == .custom ? Int(customHeight) ?? 0 : resolution.rawValue,
            fps: fps, quality: quality, includeAudio: includeAudio, audioChannels: audioChannels,
            leadingMargin: leadingMargin, trailingMargin: trailingMargin, fadeBackgroundVideo: fadeBackgroundVideo)
    }

    var valid: Bool { format == .midi || video.valid }

    func present(_ preferred: Format?) {
        // Reopening a background export always shows the job already in progress.
        if task == nil {
            if let preferred { format = preferred }
            destination = nil
        }
        isPresented = true
    }

    func chooseDestination(for player: Player, settings: Settings, short: ShortsMovie? = nil) {
        guard task == nil, player.song != nil, let source = player.current, valid else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [format.contentType]
        panel.canCreateDirectories = true
        panel.nameFieldStringValue = source.name + (short == nil ? "" : " — Shorts") + "." + format.fileExtension
        panel.prompt = "Export"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        start(to: url, for: player, settings: settings, short: short)
    }

    func start(to url: URL, for player: Player, settings: Settings, short: ShortsMovie? = nil) {
        guard task == nil, let song = player.song, let source = player.current, valid else { return }
        let format = format
        let video = video
        destination = url
        progress = 0
        task = Task { [weak player] in
            defer {
                task = nil
                onFinish?()
            }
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

struct ExportDialog: View {
    let player: Player
    @Bindable var session: ExportSession
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private var appearance = PerformanceAppearance()

    init(player: Player, session: ExportSession) {
        self.player = player
        self.session = session
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                EditorTitle(title: "Export")
                if session.destination == nil {
                    ExportFormatPicker(selection: $session.format)
                }
            }
            .padding(.horizontal, 16)
            .frame(height: 58)
            .background(.bar)
            Divider()
            if let destination = session.destination {
                ExportStatus(session: session, destination: destination, isShort: false)
                    .frame(height: 280)
            } else {
                songSummary
                Form {
                    videoOptions
                    timingOptions
                }
                .formStyle(.grouped)
                .modifier(VideoOptionsReveal(expansion: session.format == .mp4 ? 1 : 0))
                Divider()
                HStack(spacing: 16) {
                    formatSummary
                        .font(.callout).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Button("Export \(session.format.rawValue)…") {
                        session.chooseDestination(for: player, settings: appearance.apply(to: player.settings))
                    }
                    .editorButton(.primary)
                    .keyboardShortcut(.defaultAction)
                    .disabled(player.song == nil || !session.valid)
                }
                .padding(.horizontal, 20).padding(.vertical, 12)
                .background(.bar)
            }
        }
        .frame(width: 484)
        .fixedSize()
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.3), value: session.format)
        .onExitCommand { dismiss() }
        .playerAlerts(player)
    }

    private var songSummary: some View {
        HStack(spacing: 12) {
            Image(systemName: session.format.symbol).font(.title).foregroundStyle(.tint)
                .frame(width: 32).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(player.current?.name ?? "Performance").font(.headline).lineLimit(1).truncationMode(.middle)
                if session.format == .mp4 {
                    Text("\(player.settings.performanceLabel) at \(player.settings.rate, format: .percent) speed")
                        .foregroundStyle(.secondary)
                } else {
                    Text("Full song at its original tempo").foregroundStyle(.secondary)
                }
            }
            Spacer()
            let rate = session.format == .mp4 ? player.settings.rate : 1
            Text(Duration.seconds(ceil(player.duration / rate)), format: .time(pattern: .minuteSecond))
                .monospacedDigit().foregroundStyle(.secondary)
        }
        .padding(.horizontal, 20).padding(.top, 18)
    }

    @ViewBuilder private var formatSummary: some View {
        if player.song?.mutedLines.isEmpty == false {
            if session.format == .mp4 && session.includeAudio {
                Text("Muted tracks are omitted from video and audio.")
            } else {
                Text("Muted tracks are omitted from this export.")
            }
        } else if session.format == .mp4 {
            if session.includeAudio {
                Text("H.264 video with \(session.audioChannels.rawValue.lowercased()) AAC audio")
            } else {
                Text("H.264 video without audio")
            }
        } else if player.song?.written != nil {
            Text("Standard MIDI with one track per staff.")
        } else if player.current?.edits != nil {
            Text("Standard MIDI with your note edits.")
        } else {
            Text("Exact copy of the original MIDI file.")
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
            AudioChannelsPicker(selection: $session.audioChannels)
                .disabled(!session.includeAudio)
            if session.includeAudio && player.settings.volume == 0 {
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
            if let song = player.song {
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

struct AudioChannelsPicker: View {
    @Binding var selection: AudioChannels

    var body: some View {
        Picker("Audio channels", selection: $selection) {
            ForEach(AudioChannels.allCases, id: \.self) { Text($0.rawValue) }
        }
        .pickerStyle(.segmented)
        .help("Mono blends the left and right channels. Stereo keeps them separate.")
    }
}

/// Interpolate the form's layout height so the native sheet follows each frame.
/// Animating the insertion of the form alone snaps the window to its final size.
private struct VideoOptionsReveal: ViewModifier, Animatable {
    nonisolated var expansion: CGFloat

    nonisolated var animatableData: CGFloat {
        get { expansion }
        set { expansion = newValue }
    }

    func body(content: Content) -> some View {
        let margin: CGFloat = 18
        let formHeight: CGFloat = 500
        if expansion > 0 {
            content
                .frame(height: formHeight)
                .opacity(expansion)
                .frame(height: margin + (formHeight - margin) * expansion, alignment: .top)
                .clipped()
                .allowsHitTesting(expansion >= 1)
                .accessibilityHidden(expansion < 1)
        } else {
            Color.clear.frame(height: margin)
        }
    }
}

private struct ExportFormatPicker: View {
    @Binding var selection: ExportSession.Format
    private let width: CGFloat = 72

    var body: some View {
        if #available(macOS 26, *) {
            HStack(spacing: 0) {
                ForEach(ExportSession.Format.allCases, id: \.self) { format in
                    let selected = selection == format
                    Button {
                        selection = format
                    } label: {
                        Text(format.rawValue).fontWeight(selected ? .semibold : .medium)
                            .foregroundStyle(selected ? Color.accentColor : .secondary)
                            .frame(width: width, height: 30)
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(selected ? .isSelected : [])
                }
            }
            .background { EditorSelection(width: width, progress: selection == .mp4 ? 0 : 1) }
            .padding(2)
            .background(.quaternary.opacity(0.55), in: Capsule())
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Format")
        } else {
            Picker("Format", selection: $selection) {
                ForEach(ExportSession.Format.allCases, id: \.self) { Text($0.rawValue) }
            }
            .pickerStyle(.segmented).labelsHidden().fixedSize()
        }
    }
}

/// A single glass surface tracks the selected format or editor step.
struct EditorSelection: View {
    let width: CGFloat
    let progress: CGFloat

    var body: some View {
        GeometryReader { geometry in
            Color.clear.frame(width: width, height: geometry.size.height)
                .controlGlass()
                .offset(x: (geometry.size.width - width) * progress)
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

struct EditorTitle: View {
    let title: String
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        HStack(spacing: 10) {
            Button {
                dismiss()
            } label: {
                Image(systemName: "xmark").font(.body.weight(.medium)).imageScale(.large)
                    .frame(width: 18, height: 18)
            }
            .editorButton(.close).accessibilityLabel("Close").help("Close \(title)")
            Text(title)
                .font(Font(NSFont.titleBarFont(ofSize: NSFont.preferredFont(forTextStyle: .title3).pointSize)))
                .accessibilityAddTraits(.isHeader)
            Spacer()
        }
    }
}

struct ExportStatus: View {
    let session: ExportSession
    let destination: URL
    let isShort: Bool
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let exporting = session.task != nil
        let item = isShort ? "Short" : session.format.rawValue
        VStack(spacing: 16) {
            Image(systemName: exporting ? session.format.symbol : "checkmark.circle.fill")
                .font(.system(size: 38)).foregroundStyle(.tint)
            Text(exporting ? "Exporting \(item)…" : "Export complete").font(.title2.bold())
            Text(destination.lastPathComponent).lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
            if exporting {
                if session.format == .mp4 {
                    ProgressView(value: session.progress)
                    Text(session.progress, format: .percent.precision(.fractionLength(0))).monospacedDigit()
                } else {
                    ProgressView().controlSize(.small)
                }
                HStack {
                    Button("Cancel Export", action: session.cancel).editorButton(.secondary)
                    Button("Run in Background") { dismiss() }.editorButton(.primary)
                }
            } else {
                HStack {
                    Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([destination]) }
                        .editorButton(.secondary)
                    Button("Done") { dismiss() }.editorButton(.primary).keyboardShortcut(.defaultAction)
                }
            }
        }
        .frame(width: 360)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

enum EditorButton { case close, secondary, primary }

extension View {
    @ViewBuilder func editorButton(_ role: EditorButton) -> some View {
        if #available(macOS 26, *) {
            switch role {
            case .close:
                buttonStyle(.glass).buttonBorderShape(.circle).controlSize(.large)
            case .secondary:
                buttonStyle(.glass).buttonBorderShape(.capsule).controlSize(.large)
            case .primary:
                buttonStyle(.glassProminent).buttonBorderShape(.capsule).controlSize(.large)
            }
        } else {
            switch role {
            case .close: buttonStyle(.borderless)
            case .secondary: buttonStyle(.bordered)
            case .primary: buttonStyle(.borderedProminent)
            }
        }
    }
}
