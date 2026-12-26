import SwiftUI

/// A separate transport keeps scrubbing, repetition and clip settings out of
/// the document's undo history. The song snapshot includes unsaved note edits.
@MainActor @Observable final class ShortsSession: Identifiable {
    enum Page: String, CaseIterable {
        case clipping = "Clipping"
        case design = "Design"
        case preview = "Preview"
    }

    let player = Player()
    let song: Song
    var page = Page.clipping {
        didSet {
            player.pause()
            player.seek(clip.songStart)
        }
    }
    var design: ShortsDesign
    private(set) var clip: ShortsClip
    var movie: ShortsMovie { ShortsMovie(clip: clip, design: design) }

    init(song: Song, file: SongFile, settings: Settings, position: Double, video: MovieSettings) {
        self.song = song
        let video = video.valid ? video : MovieSettings()
        let selection = ShortsClip(duration: song.duration, rate: settings.rate, fps: video.fps, position: position)
        clip = selection
        design = ShortsDesign(video: video, title: file.name)
        player.project = Project(files: [file], settings: settings)
        player.song = song
        player.clip = selection
        player.position = selection.songStart
        player.export.quality = video.quality
    }

    func select(_ selection: ShortsClip, at position: Double) {
        var selection = selection
        selection.fadeIn = min(selection.fadeIn, selection.duration)
        selection.fadeOut = min(selection.fadeOut, selection.duration)
        clip = selection
        player.clip = selection
        player.seek(position)
    }

    func cleanup() {
        player.export.cancel()
        player.cleanup()
    }
}

struct ShortsEditor: View {
    @Bindable var session: ShortsSession
    @Environment(\.dismiss) private var dismiss
    private var appearance = PerformanceAppearance()
    private var player: Player { session.player }
    private var exporting: Bool { player.export.task != nil }

    var body: some View {
        VStack(spacing: 0) {
            navigation
            Divider()
            if let destination = player.export.destination {
                exportStatus(destination)
            } else {
                switch session.page {
                case .clipping:
                    performance
                        .aspectRatio(session.design.performance, contentMode: .fit)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(.black)
                    ClipTimeline(session: session)
                case .design:
                    HSplitView {
                        canvas.frame(minWidth: 300)
                        DesignForm(session: session).frame(minWidth: 310, idealWidth: 360, maxWidth: 480)
                    }
                case .preview:
                    canvas
                }
                Divider()
                ClipTransport(session: session)
            }
        }
        .frame(minWidth: 720, idealWidth: 900, minHeight: 500, idealHeight: 660)
        .presentationSizing(.fitted)
        .interactiveDismissDisabled(exporting)
        .onExitCommand { if !exporting { dismiss() } }
        .onDisappear { session.cleanup() }
        .playerAlerts(player)
    }

    private var navigation: some View {
        HStack(spacing: 10) {
            Button("Close", systemImage: "xmark") { dismiss() }
                .labelStyle(.iconOnly).buttonStyle(.borderless).help("Close Shorts Editor")
                .disabled(exporting)
            Text("Shorts Editor").font(.headline)
            Spacer()
            if player.export.destination == nil {
                Button {
                    switch session.page {
                    case .clipping: session.page = .design
                    case .design: session.page = .preview
                    case .preview:
                        player.pause()
                        player.export.chooseDestination(
                            for: player, settings: appearance.apply(to: player.settings), short: session.movie)
                    }
                } label: {
                    if session.page == .preview {
                        Label("Export…", systemImage: "square.and.arrow.up")
                    } else {
                        Text("Next").frame(minWidth: 54)
                    }
                }.buttonStyle(.borderedProminent)
            }
        }
        .overlay {
            if player.export.destination == nil {
                Picker("Step", selection: $session.page) {
                    ForEach(ShortsSession.Page.allCases, id: \.self) { Text($0.rawValue) }
                }.labelsHidden().pickerStyle(.segmented).fixedSize()
            }
        }
        .padding(.horizontal, 18).frame(height: 54).background(.bar)
    }

    private var performance: some View {
        Performance(player: player, song: session.song, movieSize: session.design.performance)
            .allowsHitTesting(false)
    }

    private var canvas: some View {
        let size = session.design.performance
        return CaptionCanvas(design: session.design, player: player)
            .overlay {
                GeometryReader { geometry in
                    let scale = geometry.size.width / CGFloat(ShortsDesign.width)
                    performance
                        .frame(width: size.width * scale, height: size.height * scale)
                        .position(x: geometry.size.width / 2, y: geometry.size.height / 2)
                }
            }
            .aspectRatio(CGFloat(ShortsDesign.width) / CGFloat(ShortsDesign.height), contentMode: .fit)
            .shadow(color: .black.opacity(0.22), radius: 8, y: 3)
            .padding(18)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(.quaternary.opacity(0.5))
    }

    private func exportStatus(_ destination: URL) -> some View {
        let export = player.export
        return VStack(spacing: 16) {
            Image(systemName: exporting ? "film" : "checkmark.circle.fill")
                .font(.system(size: 38)).foregroundStyle(.tint)
            Text(exporting ? "Exporting Short…" : "Export complete").font(.title2.bold())
            Text(destination.lastPathComponent).lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
            if exporting {
                ProgressView(value: export.progress)
                Text(export.progress, format: .percent.precision(.fractionLength(0))).monospacedDigit()
                Button("Cancel Export", action: export.cancel)
            } else {
                HStack {
                    Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([destination]) }
                    Button("Done") { dismiss() }.buttonStyle(.borderedProminent)
                }
            }
        }
        .frame(width: 360)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct CaptionCanvas: View {
    let design: ShortsDesign
    let player: Player
    @State private var image: CGImage?

    var body: some View {
        Color.black
            .overlay {
                if let image { Image(decorative: image, scale: 1).resizable().interpolation(.high) }
            }
            .onChange(of: design, initial: true) { _, design in
                do { image = try design.artwork() } catch { player.message = error.localizedDescription }
            }
            .accessibilityLabel([design.title, design.subtitle].joined(separator: ", "))
    }
}

private struct DesignForm: View {
    @Bindable var session: ShortsSession
    private static let families = NSFontManager.shared.availableFontFamilies.sorted {
        $0.localizedStandardCompare($1) == .orderedAscending
    }

    var body: some View {
        Form {
            Section("Captions") {
                TextField("Title", text: $session.design.title, prompt: Text("Above the video"), axis: .vertical)
                    .lineLimit(1...4)
                TextField("Subtitle", text: $session.design.subtitle, prompt: Text("Below the video"), axis: .vertical)
                    .lineLimit(1...4)
                Picker("Font", selection: $session.design.font) {
                    Text("System").tag("")
                    Divider()
                    ForEach(Self.families, id: \.self) { name in Text(name).tag(name) }
                }
            }
            Section("Audio") {
                fade("Fade in", \.fadeIn)
                fade("Fade out", \.fadeOut)
                if session.player.settings.volume == 0 {
                    Label("Volume is muted in Sound.", systemImage: "speaker.slash")
                        .foregroundStyle(.secondary)
                }
            }
            Section("Movie") {
                LabeledContent("Portrait", value: "\(ShortsDesign.width) × \(ShortsDesign.height)")
                LabeledContent("Frame rate", value: "\(session.clip.fps) fps")
                LabeledContent("Duration", value: clipTime(session.clip.duration))
            }
        }
        .formStyle(.grouped)
    }

    private func fade(_ title: String, _ key: WritableKeyPath<ShortsClip, Double>) -> some View {
        let value = Binding(
            get: { session.clip[keyPath: key] },
            set: { seconds in
                var clip = session.clip
                let precision = clip.duration < 1 ? 100.0 : 10.0
                clip[keyPath: key] = (seconds * precision).rounded() / precision
                session.select(clip, at: session.player.position)
            })
        return VStack(spacing: 4) {
            LabeledContent(title) {
                Text("\(value.wrappedValue, format: .number.precision(.fractionLength(1...2))) s")
                    .monospacedDigit().foregroundStyle(.secondary)
            }
            Slider(value: value, in: 0...session.clip.duration, onEditingChanged: session.player.scrub)
                .labelsHidden().accessibilityLabel(title)
        }
    }
}

private func clipTime(_ seconds: Double) -> String {
    Duration.seconds(seconds).formatted(.time(pattern: .minuteSecond(padMinuteToLength: 1, fractionalSecondsLength: 2)))
}

private struct ClipTransport: View {
    let session: ShortsSession

    var body: some View {
        let player = session.player
        let clip = session.clip
        HStack(spacing: 14) {
            HStack(spacing: 12) {
                Button("Return to Clip Start", systemImage: "backward.end.fill") { player.seek(clip.songStart) }
                Button(player.playing ? "Pause" : "Play Clip", systemImage: player.playing ? "pause.fill" : "play.fill")
                {
                    player.toggle()
                }
                .keyboardShortcut(.space, modifiers: [])
                .frame(width: 20)
            }
            .labelStyle(.iconOnly).buttonStyle(.borderless).font(.title3)
            .padding(.horizontal, 12).padding(.vertical, 7).transportMaterial()
            Text(clipTime((player.position - clip.songStart) / clip.rate))
            Slider(
                value: Binding(get: { player.position }, set: player.seek),
                in: clip.songStart...clip.songEnd, onEditingChanged: player.scrub
            ).accessibilityLabel("Clip position")
            Text(clipTime(clip.duration)).foregroundStyle(.secondary)
        }
        .monospacedDigit()
        .padding(.horizontal, 20).padding(.vertical, 12)
        .background(.bar)
    }
}

private struct ClipTimeline: View {
    let session: ShortsSession
    @State private var origin: ShortsClip?
    private let grip: CGFloat = 18

    var body: some View {
        VStack(spacing: 10) {
            HStack {
                endpoint(start: true)
                Spacer()
                Text("Drag the handles to trim up to 30 seconds. Drag the selection to move it.")
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                endpoint(start: false)
            }
            GeometryReader { geometry in
                let clip = session.clip
                let scale = (geometry.size.width - grip * 2) / CGFloat(clip.totalFrames)
                let left = CGFloat(clip.start) * scale
                let right = CGFloat(clip.end) * scale
                ZStack(alignment: .leading) {
                    NoteOverview(song: session.song).equatable()
                        .padding(.horizontal, grip)
                    HStack(spacing: 0) {
                        handle("chevron.compact.left")
                        Rectangle().fill(Color.accentColor.opacity(0.18))
                            .overlay { Rectangle().strokeBorder(Color.accentColor, lineWidth: 2) }
                            .frame(width: right - left)
                        handle("chevron.compact.right")
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 6))
                    .offset(x: left)
                    Rectangle().fill(.primary).frame(width: 2)
                        .offset(x: grip + session.player.position / clip.rate * Double(clip.fps) * scale - 1)
                }
                .background(.quaternary, in: RoundedRectangle(cornerRadius: 6))
                .contentShape(Rectangle())
                .gesture(drag(scale: scale))
            }
            .frame(height: 44)
            .accessibilityHidden(true)  // Both ends have accessible, frame-accurate steppers above.
        }
        .padding(.horizontal, 20).padding(.vertical, 12)
    }

    private func handle(_ icon: String) -> some View {
        Image(systemName: icon).font(.headline.bold()).foregroundStyle(.white)
            .frame(width: grip).frame(maxHeight: .infinity).background(Color.accentColor)
    }

    private func endpoint(start: Bool) -> some View {
        let clip = session.clip
        let label = start ? "Start" : "End"
        let time = clipTime(clip.seconds(start ? clip.start : clip.end))
        func step(_ delta: Int) {
            var next = clip
            if start { next.moveStart(to: clip.start + delta) } else { next.moveEnd(to: clip.end + delta) }
            session.player.pause()
            session.select(next, at: start ? next.songStart : next.songEnd)
        }
        return Stepper(onIncrement: { step(1) }, onDecrement: { step(-1) }) {
            Text("\(label)  \(time)").monospacedDigit()
        }
        .fixedSize()
        .help("Adjust the \(label.lowercased()) by one frame")
    }

    private func drag(scale: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { event in
                if origin == nil {
                    origin = session.clip
                    session.player.pause()
                    session.player.scrub(true)
                }
                guard let initial = origin else { return }
                var next = initial
                let x = event.startLocation.x - grip
                let delta = Int((event.translation.width / scale).rounded())
                let left = CGFloat(initial.start) * scale
                let right = CGFloat(initial.end) * scale
                if (left - grip...left).contains(x) {
                    next.moveStart(to: initial.start + delta)
                } else if (right...right + grip).contains(x) {
                    next.moveEnd(to: initial.end + delta)
                    session.select(next, at: next.songEnd)
                    return
                } else if x < left || x > right {
                    next.slide(to: Int((x / scale).rounded()) + delta)
                } else {
                    next.slide(to: initial.start + delta)
                }
                session.select(next, at: next.songStart)
            }
            .onEnded { _ in
                origin = nil
                session.player.scrub(false)
            }
    }
}

private struct NoteOverview: View, Equatable {
    let song: Song

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool { lhs.song.revision == rhs.song.revision }

    var body: some View {
        Canvas { context, size in
            let scale = size.width / song.duration
            let pitch = (size.height - 8) / CGFloat(max(1, song.extent.upperBound - song.extent.lowerBound))
            var notes = Path()
            // Bound the path size on dense MIDI files.
            for (index, note) in song.notes.enumerated() {
                if index > 0 && index.isMultiple(of: 4096) {
                    context.fill(notes, with: .color(.secondary))
                    notes = Path()
                }
                let y = 3 + CGFloat(song.extent.upperBound - note.pitch) * pitch
                notes.addRect(
                    CGRect(x: note.start * scale, y: y, width: max(1, (note.end - note.start) * scale), height: 2))
            }
            context.fill(notes, with: .color(.secondary))
        }
    }
}
