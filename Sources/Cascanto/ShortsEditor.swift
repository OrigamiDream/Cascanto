import AVFoundation
import SwiftUI

/// A separate transport keeps scrubbing, repetition and clip settings out of
/// the document's undo history. The song snapshot includes unsaved note edits.
@MainActor @Observable final class ShortsSession: Identifiable {
    enum Page: Int, CaseIterable {
        case clipping, design, preview

        var title: String {
            switch self {
            case .clipping: "Clipping"
            case .design: "Design"
            case .preview: "Preview"
            }
        }

        var previous: Self? { Self(rawValue: rawValue - 1) }
        var next: Self? { Self(rawValue: rawValue + 1) }
    }

    let player = Player()
    let song: Song
    private(set) var visited: Set<Page> = [.clipping]
    var page = Page.clipping {
        didSet {
            guard page != oldValue else { return }
            visited.insert(page)
            player.pause()
            player.seek(clip.songStart)
        }
    }
    var design: ShortsDesign
    private(set) var clip: ShortsClip
    var movie: ShortsMovie { ShortsMovie(clip: clip, design: design) }

    init(song: Song, file: SongFile, title: String, settings: Settings, position: Double, video: MovieSettings) {
        self.song = song
        let video = video.valid ? video : MovieSettings()
        let selection = ShortsClip(duration: song.duration, rate: settings.rate, fps: video.fps, position: position)
        clip = selection
        design = ShortsDesign(video: video, title: title)
        player.project = Project(files: [file], settings: settings)
        player.song = song
        player.clip = selection
        player.position = selection.songStart
        player.export.quality = video.quality
    }

    func select(_ selection: ShortsClip, at position: Double) {
        clip = selection
        player.clip = selection
        player.seek(position)
    }

    // Video adjustments only affect the overlay. Audio adjustments also
    // need to refresh the player's buffered samples.
    func setFade(_ key: WritableKeyPath<ShortsClip, Double>, seconds: Double) {
        let previousAudio = clip.audio
        let precision = clip.duration < 1 ? 100.0 : 10.0
        clip[keyPath: key] = min(clip.duration, max(0, (seconds * precision).rounded() / precision))
        player.clip = clip
        if previousAudio != clip.audio { player.seek(player.position) }
    }

    func cleanup() {
        player.export.cancel()
        player.cleanup()
    }
}

struct ShortsEditor: View {
    let session: ShortsSession
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var designWidth: CGFloat?
    private var player: Player { session.player }
    private var exporting: Bool { player.export.task != nil }

    var body: some View {
        VStack(spacing: 0) {
            navigation
            Divider()
            if let destination = player.export.destination {
                exportStatus(destination)
            } else {
                VStack(spacing: 0) {
                    preview
                    if session.page == .clipping {
                        ClipTimeline(session: session).transition(.opacity)
                    }
                }
                .clipped()
                .animation(reduceMotion ? nil : .smooth(duration: 0.32), value: session.page)
                Divider()
                ClipTransport(session: session)
            }
        }
        .frame(minWidth: 720, idealWidth: 900, minHeight: 520, idealHeight: 682)
        .presentationSizing(.fitted)
        .interactiveDismissDisabled(exporting)
        .onExitCommand { if !exporting { dismiss() } }
        .onDisappear { session.cleanup() }
        .playerAlerts(player)
    }

    private var navigation: some View {
        HStack(spacing: 10) {
            Button {
                dismiss()
            } label: {
                Image(systemName: "xmark").font(.body.weight(.medium)).imageScale(.large)
                    .frame(width: 18, height: 18)
            }
            .editorButton(.close).accessibilityLabel("Close").help("Close Shorts Editor")
            .disabled(exporting)
            Text("Shorts Editor")
                .font(Font(NSFont.titleBarFont(ofSize: NSFont.preferredFont(forTextStyle: .title3).pointSize)))
                .accessibilityAddTraits(.isHeader)
            Spacer()
        }
        .overlay {
            if player.export.destination == nil {
                EditorSteps(session: session).padding(.horizontal, 148)
            }
        }
        .padding(.horizontal, 16)
        .frame(height: player.export.destination == nil ? 80 : 58)
        .background(.bar)
    }

    // Keep one live Metal display as the performance moves between the wide
    // trim view, the resizable design pane and the centered portrait preview.
    private var preview: some View {
        ZStack {
            if session.page == .design {
                HSplitView {
                    Color.clear.frame(minWidth: 300)
                        .onGeometryChange(for: CGFloat.self) {
                            $0.size.width
                        } action: {
                            designWidth = $0
                        }
                    DesignForm(session: session).frame(minWidth: 310, idealWidth: 360, maxWidth: 480)
                }
                .transition(.opacity)
            }
            GeometryReader { geometry in
                let width = session.page == .design ? designWidth ?? geometry.size.width / 2 : geometry.size.width
                let area = CGRect(x: 0, y: 0, width: width, height: geometry.size.height)
                let wide = session.page == .clipping
                let portrait = CGSize(width: ShortsDesign.width, height: ShortsDesign.height)
                let size = session.design.performance
                let bounds = AVMakeRect(
                    aspectRatio: wide ? size : portrait, insideRect: wide ? area : area.insetBy(dx: 18, dy: 18))
                let scale = bounds.width / (wide ? size.width : portrait.width)
                ZStack {
                    CaptionCanvas(design: session.design, player: player).opacity(wide ? 0 : 1)
                    Performance(player: player, song: session.song, movieSize: size)
                        .frame(width: size.width * scale, height: size.height * scale)
                    if !wide {
                        VideoFadeOverlay(player: player, clip: session.clip, editing: session.page == .design)
                    }
                }
                .frame(width: bounds.width, height: bounds.height)
                .clipShape(RoundedRectangle(cornerRadius: wide ? 0 : 18, style: .continuous))
                .shadow(color: .black.opacity(wide ? 0 : 0.22), radius: 8, y: 3)
                .position(x: bounds.midX, y: bounds.midY)
            }
            .allowsHitTesting(false)
        }
        .background(.quaternary.opacity(0.5))
        .background(Color.black.opacity(session.page == .clipping ? 1 : 0))
        .clipped()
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
                Button("Cancel Export", action: export.cancel).editorButton(.secondary)
            } else {
                HStack {
                    Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([destination]) }
                        .editorButton(.secondary)
                    Button("Done") { dismiss() }.editorButton(.primary)
                }
            }
        }
        .frame(width: 360)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct EditorSteps: View {
    let session: ShortsSession
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private let stepWidth: CGFloat = 100
    private let markerSize: CGFloat = 18

    var body: some View {
        HStack(spacing: 0) {
            ForEach(ShortsSession.Page.allCases, id: \.self) { page in
                if page.previous != nil { Spacer(minLength: 0) }
                let current = page == session.page
                let visited = session.visited.contains(page)
                Button {
                    session.page = page
                } label: {
                    VStack(spacing: 4) {
                        Text(page.title).font(.callout.weight(current ? .semibold : .medium))
                            .foregroundStyle(visited ? Color.primary : .secondary)
                        marker(current: current, visited: visited)
                            .frame(width: markerSize, height: markerSize)
                    }
                    .frame(width: stepWidth)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(page.title)
                .accessibilityValue(current ? "Current step" : visited ? "Completed" : "Not visited")
                .accessibilityAddTraits(current ? .isSelected : [])
                .accessibilityRemoveTraits(current ? [] : .isSelected)
            }
        }
        .background(alignment: .bottom) {
            // End each connector at the ring so its center shows the glass.
            HStack(spacing: 0) {
                ForEach(ShortsSession.Page.allCases.dropFirst(), id: \.self) { page in
                    Rectangle().fill(.quaternary)
                        .overlay {
                            Rectangle().fill(.tint)
                                .scaleEffect(x: page.rawValue <= session.page.rawValue ? 1 : 0, anchor: .leading)
                        }
                        .padding(.horizontal, 5)
                }
            }
            .frame(height: 2)
            .padding(.horizontal, stepWidth / 2)
            .padding(.bottom, markerSize / 2 - 1)
        }
        .padding(.vertical, 9)
        .background {
            // A single glass surface travels behind the labels and markers.
            // Its position uses the same equal spacing as the step buttons.
            GeometryReader { geometry in
                let travel = geometry.size.width - stepWidth
                let progress = CGFloat(session.page.rawValue) / CGFloat(ShortsSession.Page.allCases.count - 1)
                Color.clear.frame(width: stepWidth, height: geometry.size.height)
                    .controlGlass()
                    .offset(x: travel * progress)
            }
            .allowsHitTesting(false)
        }
        .padding(.horizontal, 8)
        .animation(reduceMotion ? nil : .smooth(duration: 0.32), value: session.page)
    }

    @ViewBuilder private func marker(current: Bool, visited: Bool) -> some View {
        if current {
            Circle().strokeBorder(.tint, lineWidth: 4)
        } else if visited {
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 16)).symbolRenderingMode(.palette)
                .foregroundStyle(.white, .tint)
        } else {
            Circle().strokeBorder(.secondary, lineWidth: 2).frame(width: 12, height: 12)
        }
    }
}

private enum EditorButton { case close, secondary, primary }

extension View {
    @ViewBuilder fileprivate func editorButton(_ role: EditorButton) -> some View {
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

private struct VideoFadeOverlay: View {
    let player: Player
    let clip: ShortsClip
    let editing: Bool

    var body: some View {
        // Show an unshaded poster at rest so the captions remain editable.
        // Sample the same device clock as the performance during playback.
        TimelineView(.animation(minimumInterval: 1 / Double(clip.fps), paused: player.clock == nil)) { _ in
            let elapsed = (player.time() - clip.songStart) / clip.rate
            let poster = !player.playing && (elapsed <= 0 || (editing && player.position >= clip.songEnd))
            Color.black.opacity(poster ? 0 : 1 - clip.videoOpacity(at: elapsed))
        }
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
                Picker("Font weight", selection: $session.design.weight) {
                    ForEach(ShortsDesign.Weight.allCases, id: \.self) { weight in Text(weight.rawValue).tag(weight) }
                }
            }
            Section("Audio") {
                fade("Fade in", \.audio.fadeIn, audio: true)
                fade("Fade out", \.audio.fadeOut, audio: true)
                if session.player.settings.volume == 0 {
                    Label("Volume is muted in Sound.", systemImage: "speaker.slash")
                        .foregroundStyle(.secondary)
                }
            }
            Section {
                fade("Fade in", \.video.fadeIn, audio: false)
                fade("Fade out", \.video.fadeOut, audio: false)
            } header: {
                Text("Video")
            } footer: {
                let size = "\(ShortsDesign.width) × \(ShortsDesign.height)"
                Text("\(size)  ·  \(session.clip.fps) fps  ·  \(clipTime(session.clip.duration))")
                    .monospacedDigit()
            }
        }
        .formStyle(.grouped)
    }

    private func fade(_ title: String, _ key: WritableKeyPath<ShortsClip, Double>, audio: Bool) -> some View {
        let value = Binding(
            get: { session.clip[keyPath: key] },
            set: { session.setFade(key, seconds: $0) })
        let duration = Text("\(value.wrappedValue, format: .number.precision(.fractionLength(1...2))) s")
        return HStack(spacing: 10) {
            Text(title).frame(width: 60, alignment: .leading).accessibilityHidden(true)
            Slider(value: value, in: 0...session.clip.duration) { dragging in
                if audio { session.player.scrub(dragging) }
            }
            .accessibilityLabel("\(audio ? "Audio" : "Video") \(title.lowercased())")
            .accessibilityValue(duration)
            duration.monospacedDigit().foregroundStyle(.secondary)
                .frame(width: 56, alignment: .trailing).accessibilityHidden(true)
        }
    }
}

private func clipTime(_ seconds: Double) -> String {
    Duration.seconds(seconds).formatted(.time(pattern: .minuteSecond(padMinuteToLength: 1, fractionalSecondsLength: 2)))
}

private struct ClipTransport: View {
    let session: ShortsSession
    private var appearance = PerformanceAppearance()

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
            .padding(.horizontal, 12).padding(.vertical, 7).controlGlass()
            Text(clipTime((player.position - clip.songStart) / clip.rate))
            Slider(
                value: Binding(get: { player.position }, set: player.seek),
                in: clip.songStart...clip.songEnd, onEditingChanged: player.scrub
            ).accessibilityLabel("Clip position")
            Text(clipTime(clip.duration)).foregroundStyle(.secondary)
            Divider().frame(height: 22)
            HStack(spacing: 8) {
                Button {
                    if let previous = session.page.previous { session.page = previous }
                } label: {
                    Text("Back").frame(minWidth: 54)
                }
                .editorButton(.secondary).disabled(session.page.previous == nil)
                let next = session.page.next
                Button {
                    if let next {
                        session.page = next
                    } else {
                        player.pause()
                        player.export.chooseDestination(
                            for: player, settings: appearance.apply(to: player.settings), short: session.movie)
                    }
                } label: {
                    Text(next == nil ? "Export…" : "Next").frame(minWidth: 54)
                }
                .editorButton(.primary)
            }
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
