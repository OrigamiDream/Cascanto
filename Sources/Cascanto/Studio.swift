import SwiftUI
import UniformTypeIdentifiers

struct Studio: View {
    @Bindable var player: Player
    @State private var over = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        @Bindable var export = player.export
        VStack(spacing: 0) {
            if let song = player.song {
                ZStack {
                    if player.editing {
                        NoteEditor(player: player, song: song).id(song.id)
                            .transition(.opacity.combined(with: .offset(y: 12)))
                            .zIndex(1)
                    } else {
                        Performance(player: player, song: song)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .transition(.opacity)
                    }
                }
                .clipped()
                .animation(reduceMotion ? nil : .easeInOut(duration: 0.22), value: player.editing)
                Transport(player: player, song: song)
            } else if player.loading {
                ProgressView("Reading \(player.current?.name ?? "song")…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                Welcome(player: player)
            }
        }
        .frame(minWidth: 490, minHeight: 460)
        .inspector(isPresented: $player.inspector) {
            Inspector(player: player)
                .inspectorColumnWidth(min: 265, ideal: 310, max: 380)
        }
        .background(.background)
        .overlay { if over { RoundedRectangle(cornerRadius: 9).stroke(.tint, lineWidth: 5).allowsHitTesting(false) } }
        .dropDestination(for: URL.self) { urls, _ in
            if player.settings.scoreStyle == .nocturne, urls.count == 1, let file = urls.first, file.isFileURL,
                UTType(filenameExtension: file.pathExtension)?.conforms(to: .movie) == true,
                player.videoImport.task == nil
            {
                player.videoImport.add(file, to: player)
                return true
            }
            let files = urls.filter(SongFile.recognizes)
            guard !files.isEmpty else { return false }
            player.add(files)
            return true
        } isTargeted: {
            over = $0
        }
        .playerAlerts(player, enabled: !export.isPresented)
        .sheet(isPresented: $export.isPresented) {
            ExportDialog(player: player, session: export)
        }
        .sheet(isPresented: $player.showingShorts) {
            if let session = player.shorts { ShortsEditor(session: session) }
        }
    }
}

extension View {
    @MainActor func playerAlerts(_ player: Player, enabled: Bool = true) -> some View {
        alert(
            CascantoApp.name,
            isPresented: Binding(get: { enabled && player.message != nil }, set: { if !$0 { player.message = nil } })
        ) {
            Button("OK") { player.message = nil }
        } message: {
            Text(player.message ?? "")
        }
    }
}

struct GettingStarted: View {
    private static let shownKey = "HasSeenGettingStarted"

    static func showIfNeeded() {
        if !UserDefaults.standard.bool(forKey: shownKey) { show() }
    }

    static func show() {
        let content = NSHostingController(rootView: GettingStarted())
        content.safeAreaRegions = []
        let panel = NSPanel(contentViewController: content)
        panel.styleMask = [.titled, .fullSizeContentView]
        panel.title = "Getting Started"
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.isMovableByWindowBackground = true
        panel.center()
        NSApp.runModal(for: panel)
        panel.orderOut(nil)
        UserDefaults.standard.set(true, forKey: shownKey)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 22) {
            HStack(spacing: 14) {
                Image(nsImage: NSApp.applicationIconImage)
                    .resizable().frame(width: 72, height: 72).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text("Welcome to Cascanto").font(.largeTitle.bold())
                    Text("Follow the score and watch the keys light up.").foregroundStyle(.secondary)
                }
            }
            VStack(alignment: .leading, spacing: 16) {
                tip(
                    "music.note.list", "Start with a song",
                    "Drop in MIDI, MusicXML, or MuseScore files, or try File → Examples.")
                tip(
                    "play.fill", "Practice at your own pace",
                    "Press Space to play or pause. Use ← and → to move by measure and ⌘− or ⌘= to change speed.")
                tip(
                    "pencil", "Edit notes",
                    "Click Edit, then a track. Double-click to add a note, drag to move it or drag an edge to resize.")
                tip(
                    "doc", "Save your project",
                    "Press ⌘S to save your playlist, edits and settings in a .cascanto file. Press ⌘O to open it again."
                )
            }
            Button("Got It") { NSApp.stopModal() }
                .keyboardShortcut(.defaultAction)
                .controlSize(.large)
                .frame(maxWidth: .infinity, alignment: .trailing)
        }
        .onExitCommand { NSApp.stopModal() }
        .fixedSize(horizontal: false, vertical: true)
        .padding(28)
        .frame(width: 496)
    }

    private func tip(_ symbol: String, _ title: String, _ detail: String) -> some View {
        HStack(alignment: .top, spacing: 14) {
            Image(systemName: symbol).font(.title2).foregroundStyle(.tint)
                .frame(width: 32, height: 28).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.headline)
                Text(detail).foregroundStyle(.secondary)
            }
        }.accessibilityElement(children: .combine)
    }
}

private struct Welcome: View {
    let player: Player
    var body: some View {
        VStack(spacing: 18) {
            Image(systemName: "pianokeys").font(.system(size: 54, weight: .light)).foregroundStyle(.tint)
            Text("New Cascanto").font(.largeTitle.weight(.semibold))
            Text("Drop MIDI, MusicXML, or MuseScore files here to begin.").foregroundStyle(.secondary)
            HStack {
                Button("Choose Files…", action: player.chooseFiles).buttonStyle(.borderedProminent)
                Menu("Examples") {
                    ForEach(Example.allCases, id: \.self) { example in
                        Button(example.rawValue) { player.add([example.file]) }
                    }
                }.fixedSize()
            }.controlSize(.large)
            if !player.project.files.isEmpty {
                Button("Manage Playlist") { player.playlist = true }
                    .popover(isPresented: Binding(get: { player.playlist }, set: { player.playlist = $0 })) {
                        Playlist(player: player)
                    }
            }
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct PerformanceAppearance: DynamicProperty {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityDimFlashingLights) private var dimFlashes

    func apply(to settings: Settings) -> Settings {
        var s = settings
        if reduceMotion || dimFlashes { s.trails = false }
        if dimFlashes { s.glow = 0 }
        return s
    }
}

struct Performance: View {
    @Bindable var player: Player
    let song: Song
    private var appearance = PerformanceAppearance()
    let movieSize: CGSize?

    init(player: Player, song: Song, movieSize: CGSize? = nil) {
        self.movieSize = movieSize
        self.player = player
        self.song = song
    }

    var body: some View {
        Display(
            player: player, song: song, clock: player.clock,
            position: player.clock == nil ? player.position : 0, settings: appearance.apply(to: player.settings),
            movieSize: movieSize
        )
        .accessibilityLabel(player.settings.performanceLabel)
        .clipped()
    }
}

struct Transport: View {
    @Bindable var player: Player
    let song: Song
    var showsPlaylist = true
    @State private var volume = false
    @State private var speed = false

    var body: some View {
        VStack(spacing: 6) {
            Scrubber(player: player)
            HStack(spacing: 12) {
                HStack(spacing: 10) {
                    if showsPlaylist {
                        Button("Playlist", systemImage: "music.note.list") { player.playlist.toggle() }
                            .labelStyle(.iconOnly).buttonStyle(.borderless)
                            .help("Playlist (⌘J)")
                            .popover(isPresented: $player.playlist, arrowEdge: .top) { Playlist(player: player) }
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        Text(player.current?.name ?? "").font(.headline).lineLimit(1)
                        if player.settings.showSummary { Summary(player: player, song: song) }
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
                PlaybackButtons(player: player)
                HStack(spacing: 10) {
                    Button(player.settings.rate.formatted(.percent.precision(.fractionLength(0)))) { speed.toggle() }
                        .monospacedDigit().help("Playback speed").accessibilityLabel("Playback speed")
                        .accessibilityValue(player.settings.rate.formatted(.percent))
                        .popover(isPresented: $speed) {
                            VStack(alignment: .leading, spacing: 10) {
                                Text("Playback Speed").font(.headline)
                                RateSlider(player: player)
                                Button("Reset to 100%") { player.settings.rate = 1 }
                            }.padding().frame(width: 270)
                        }
                    Button(
                        "Volume",
                        systemImage: player.settings.volume == 0 ? "speaker.slash.fill" : "speaker.wave.2.fill"
                    ) {
                        volume.toggle()
                    }.labelStyle(.iconOnly).buttonStyle(.borderless).help("Volume")
                        .popover(isPresented: $volume) {
                            Slider(value: $player.settings.volume, in: 0...1) {
                                Text("Volume")
                            } minimumValueLabel: {
                                Image(systemName: "speaker.fill")
                            } maximumValueLabel: {
                                Image(systemName: "speaker.wave.3.fill")
                            }.labelsHidden().frame(width: 200).padding()
                        }
                }.frame(maxWidth: .infinity, alignment: .trailing)
            }
        }.padding(.horizontal, 16).padding(.top, 8).padding(.bottom, 12)
            .background(.bar)
    }
}

private struct PlaybackButtons: View {
    @Bindable var player: Player
    var body: some View {
        HStack(spacing: 12) {
            Button("Return to Start", systemImage: "backward.end.fill") { player.seek(0) }
                .help("Return to start (⌘0)")
            Button("Previous Measure", systemImage: "backward.fill") { player.jump(-1) }
                .help("Previous measure (←)")
            Button(
                player.playing ? "Pause" : "Play", systemImage: player.playing ? "pause.fill" : "play.fill",
                action: player.toggle
            )
            .font(.title2).imageScale(.large)
            .help("Play or pause (Space)")
            Button("Next Measure", systemImage: "forward.fill") { player.jump(1) }
                .help("Next measure (→)")
            Toggle("Repeat Song", systemImage: "repeat", isOn: $player.settings.repeatSong)
                .toggleStyle(.button).help("Repeat song (⌘L)")
        }
        .labelStyle(.iconOnly).buttonStyle(.borderless).controlSize(.large)
        .font(.title3)
        .padding(.horizontal, 10).padding(.vertical, 4)
        .controlGlass()
    }
}

extension View {
    @ViewBuilder func controlGlass() -> some View {
        if #available(macOS 26, *) { glassEffect() } else { self }
    }
}

private struct Summary: View {
    let player: Player, song: Song
    var body: some View {
        let tick = Int(song.map.tick(player.position))
        let bpm = Int((song.map.at(tick).bpm * player.settings.rate).rounded())
        let index = max(0, song.bar(tick) - song.firstBar(player.settings.score) + 1)
        Text("Bar \(index)   ·   \(bpm) BPM   ·   \(song.notes.count.formatted()) notes")
            .font(.caption).monospacedDigit().foregroundStyle(.secondary).lineLimit(1)
    }
}

struct PositionSlider: View {
    let player: Player
    let range: ClosedRange<Double>

    var body: some View {
        // Passing player.seek directly as the setter crashes Swift 6.3.3 in release builds.
        Slider(
            value: Binding(get: { player.position }, set: { player.seek($0) }),
            in: range, onEditingChanged: player.scrub
        )
    }
}

private struct Scrubber: View {
    @Bindable var player: Player
    func time(_ seconds: Double) -> String { String(format: "%d:%02d", Int(seconds) / 60, Int(seconds) % 60) }
    var body: some View {
        HStack(spacing: 10) {
            Text(time(player.position))
            PositionSlider(player: player, range: 0...max(0.001, player.duration))
                .controlSize(.small).accessibilityLabel("Position").accessibilityValue(time(player.position))
            Text(time(player.duration))
        }.foregroundStyle(.secondary).font(.caption).monospacedDigit()
    }
}

private struct Playlist: View {
    let player: Player
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Playlist").font(.headline)
                Spacer()
                Button("Add Songs…", action: player.chooseFiles)
            }
            Divider()
            List(
                selection: Binding<Int?>(
                    get: { player.project.selected },
                    set: { index in
                        if let index, index != player.project.selected {
                            player.select(index, autoplay: player.playing)
                        }
                    })
            ) {
                ForEach(Array(player.project.files.enumerated()), id: \.element.id) { index, file in
                    HStack {
                        Label(file.name, systemImage: index == player.project.selected ? "waveform" : "music.note")
                            .lineLimit(1)
                        Spacer()
                        Button("Remove from Playlist", systemImage: "minus.circle") { player.remove(index) }
                            .labelStyle(.iconOnly).buttonStyle(.borderless).help("Remove from playlist")
                    }.tag(index)
                }
            }.listStyle(.inset).frame(height: min(320, CGFloat(player.project.files.count) * 37 + 14))
            Menu("Add Example") {
                ForEach(Example.allCases, id: \.self) { example in
                    Button(example.rawValue) { player.add([example.file]) }
                }
            }
        }.padding().frame(width: 320)
    }
}

private struct RateSlider: View {
    @Bindable var player: Player
    var body: some View {
        HStack {
            Slider(value: $player.settings.rate, in: 0.25...2, step: 0.05, onEditingChanged: player.scrub)
                .accessibilityLabel("Tempo multiplier")
            Text(player.settings.rate, format: .percent.precision(.fractionLength(0))).monospacedDigit().frame(
                width: 48, alignment: .trailing)
        }
    }
}

private struct PresetGrid<Style: CaseIterable & RawRepresentable & Hashable & Sendable>: View
where Style.RawValue == String {
    let label: String
    let selection: Style
    let previews: Task<[Style: CGImage]?, Never>
    let choose: (Style) -> Void
    @State private var images = [Style: CGImage]()

    var body: some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 2), spacing: 8) {
            ForEach(Array(Style.allCases), id: \.self) { style in
                let selected = selection == style
                let shape = RoundedRectangle(cornerRadius: 8)
                Button {
                    if !selected { choose(style) }
                } label: {
                    VStack(spacing: 0) {
                        Rectangle().fill(.quaternary).aspectRatio(2, contentMode: .fit)
                            .overlay {
                                if let image = images[style] {
                                    Image(decorative: image, scale: 2).resizable().interpolation(.high)
                                } else {
                                    Image(systemName: "pianokeys").foregroundStyle(.secondary)
                                }
                            }
                        HStack(spacing: 4) {
                            if selected { Image(systemName: "checkmark").foregroundStyle(.tint).bold() }
                            Text(style.rawValue).fontWeight(selected ? .semibold : .regular)
                        }
                        .font(.subheadline).lineLimit(1)
                        .frame(maxWidth: .infinity).padding(.vertical, 5)
                    }
                    .background(.tint.opacity(selected ? 0.1 : 0))
                    .clipShape(shape)
                    .overlay {
                        shape.strokeBorder(
                            selected ? Color.accentColor : .primary.opacity(0.15), lineWidth: selected ? 2 : 1)
                    }
                    .contentShape(shape)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(style.rawValue)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(label)
        .task { images = await previews.value ?? [:] }
    }
}

enum InspectorTab {
    case roll, score, sound
}

struct Inspector: View {
    private static let rollPreviews = Task { try? await ProjectPreviewRenderer().rollPresets() }
    private static let scorePreviews = Task { try? await ProjectPreviewRenderer().scorePresets() }
    @Bindable var player: Player
    var editingDefaults = false
    @State private var confirmReset = false
    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(editingDefaults ? "New Project Defaults" : "Project").font(.headline)
                Spacer()
                if editingDefaults {
                    Button("Reset All…") { confirmReset = true }
                        .controlSize(.small)
                        .confirmationDialog("Reset new project defaults?", isPresented: $confirmReset) {
                            Button("Reset All", role: .destructive) { player.settings = Settings() }
                        } message: {
                            Text("This restores the original roll, score and sound settings for future projects.")
                        }
                } else {
                    Button("Close Inspector", systemImage: "xmark") { player.inspector = false }
                        .buttonStyle(.borderless).labelStyle(.iconOnly).help("Close inspector")
                }
            }.padding(.horizontal, 16).padding(.top, 15)
            Picker("Inspector", selection: $player.inspectorTab) {
                Text("Roll").tag(InspectorTab.roll)
                Text("Score").tag(InspectorTab.score)
                Text("Sound").tag(InspectorTab.sound)
            }.pickerStyle(.segmented).labelsHidden().padding(14)
            Divider()
            Form {
                switch player.inspectorTab {
                case .roll: roll
                case .score: notation
                case .sound: sound
                }
            }.formStyle(.grouped).controlSize(.small)
        }
    }
    func color(_ title: String, _ binding: Binding<Tint>) -> some View {
        ColorPicker(
            title,
            selection: Binding(
                get: {
                    let c = binding.wrappedValue
                    return Color(.sRGB, red: Double(c.r), green: Double(c.g), blue: Double(c.b))
                },
                set: { chosen in
                    if let c = NSColor(chosen).usingColorSpace(.sRGB) {
                        binding.wrappedValue = Tint(
                            Float(c.redComponent), Float(c.greenComponent), Float(c.blueComponent))
                    }
                }), supportsOpacity: false)
    }
    func slider(_ label: String, _ binding: Binding<Double>, _ range: ClosedRange<Double>, _ format: String)
        -> some View
    {
        VStack(spacing: 3) {
            HStack {
                Text(label)
                Spacer()
                Text(String(format: format, binding.wrappedValue)).foregroundStyle(.secondary).monospacedDigit()
            }
            Slider(value: binding, in: range).accessibilityLabel(label)
        }
    }
    func percentage(_ label: String, _ binding: Binding<Double>, _ range: ClosedRange<Double>) -> some View {
        VStack(spacing: 3) {
            LabeledContent(label, value: binding.wrappedValue, format: .percent.precision(.fractionLength(0)))
                .monospacedDigit()
            Slider(value: binding, in: range).accessibilityLabel(label)
        }
    }
    @ViewBuilder var roll: some View {
        Section("Piano roll") {
            PresetGrid(label: "Piano roll preset", selection: player.settings.style, previews: Self.rollPreviews) {
                player.settings.chooseStyle($0)
            }
            Picker("Keyboard", selection: $player.settings.keys) {
                ForEach(KeyRange.allCases, id: \.self) { Text($0.rawValue) }
            }
            slider("Fall time", $player.settings.fallTime, 0.35...8, "%.2f s")
            percentage("Key height", $player.settings.look.keyHeight, 0.1...0.45)
            Toggle("Octave guides", isOn: $player.settings.look.guides)
            Toggle("Beat lines", isOn: $player.settings.beats)
        }
        Section("Bars") {
            if player.settings.style != .tracks {
                color(player.settings.style == .duet ? "Left hand" : "Fill", $player.settings.look.fill)
            }
            if player.settings.style == .duet { color("Right hand", $player.settings.look.flare) }
            if player.settings.style == .tracks {
                DisclosureGroup("Track palette") {
                    ForEach(0..<8, id: \.self) { i in color("Color \(i+1)", $player.settings.look.palette[i]) }
                }
            }
            Toggle("Glossy highlights", isOn: $player.settings.look.facets)
            percentage("Bar width", $player.settings.look.barWidth, 0.40...1)
            percentage("Corner radius", $player.settings.look.rounding, 0.35...1)
            Toggle("Match edge to bar", isOn: $player.settings.look.coloredEdges)
            if !player.settings.look.coloredEdges { color("Edge", $player.settings.look.edge) }
            slider("Edge width", $player.settings.look.edgeWidth, 0...4, "%.1f")
            color("Background", $player.settings.look.background)
        }
        Section("Light") {
            if player.settings.style == .crystal || player.settings.style == .frost {
                color("Strike", $player.settings.look.flare)
            }
            percentage("Glow", $player.settings.glow, 0...1)
            Toggle("Rising trails", isOn: $player.settings.trails)
            if player.settings.trails {
                slider("Trail lifetime", $player.settings.look.trailLength, 0.10...1.50, "%.2f s")
            }
        }
    }
    @ViewBuilder var notation: some View {
        Section("Score preset") {
            PresetGrid(label: "Score preset", selection: player.settings.scoreStyle, previews: Self.scorePreviews) {
                player.settings.scoreStyle = $0
            }
            if player.settings.scoreStyle == .nocturne {
                percentage("Divider blur", $player.settings.nocturne.blur, 0...1)
                percentage("Roll behind score", $player.settings.nocturne.rollOpacity, 0...1)
                color("Active notes", $player.settings.nocturne.highlight)
                color("Playhead", $player.settings.nocturne.cursor)
            } else {
                color("Active notes", $player.settings.highlight)
                color("Playhead", $player.settings.cursor)
            }
        }
        if player.settings.scoreStyle == .nocturne && !editingDefaults {
            VideoInspector(player: player, session: player.videoImport)
        }
        Section(player.song?.written == nil ? "Grand staff" : "Written score") {
            Stepper("Measures   \(player.settings.score.bars)", value: $player.settings.score.bars, in: 2...8)
            if player.song?.written == nil {
                Picker("Quantize", selection: $player.settings.score.grid) {
                    Text("Automatic").tag(0)
                    ForEach([16, 32, 64, 128, 256], id: \.self) { Text("1/\($0)").tag($0) }
                }
                Stepper(
                    "Split pitch   \(player.settings.score.splitPitch)", value: $player.settings.score.splitPitch,
                    in: 36...84)
                Toggle("Key signatures", isOn: $player.settings.score.useKeySignatures)
            } else {
                Text("Uses the score’s staves, rhythms and key signatures.").foregroundStyle(.secondary)
            }
            Toggle("Skip silent lead-in on score", isOn: $player.settings.score.skipLead)
            Toggle("Tempo, markers and pedal", isOn: $player.settings.score.annotate)
        }
        Section("Workspace") {
            Toggle("Playback summary", isOn: $player.settings.showSummary)
            percentage("Score height", $player.settings.divider, 0...1)
            Button("Reset divider") { player.settings.divider = Settings().divider }
            Button("Reset notation") {
                var settings = player.settings
                settings.score = ScoreOptions()
                if settings.scoreStyle == .nocturne {
                    settings.nocturne.highlight = NocturneOptions().highlight
                    settings.nocturne.cursor = NocturneOptions().cursor
                } else {
                    settings.highlight = Settings().highlight
                    settings.cursor = Settings().cursor
                }
                player.settings = settings
            }
        }
    }
    @ViewBuilder var sound: some View {
        Section("Playback") {
            RateSlider(player: player)
            percentage("Volume", $player.settings.volume, 0...1)
            VStack(alignment: .leading) {
                Text("Velocity   \(player.settings.velocity,format:.percent.precision(.fractionLength(0)))")
                Slider(value: $player.settings.velocity, in: 0.1...2, step: 0.05, onEditingChanged: player.scrub)
                    .accessibilityLabel("Note velocity")
            }
            Toggle("Repeat song", isOn: $player.settings.repeatSong)
        }
        Section("Instruments") {
            Picker("Playback", selection: $player.settings.instruments) {
                ForEach(InstrumentMode.allCases, id: \.self) { Text($0.name).tag($0) }
            }
            instrumentBank
            SoundFontPriority(player: player)
            if player.settings.usesGeneralMIDI(for: player.song) {
                Text("Follows the song’s program changes. Channel 10 plays percussion.")
                    .font(.caption).foregroundStyle(.secondary)
            } else if player.settings.instruments == .single {
                Text("One program plays every part. Choose General MIDI to use multiple instruments.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if player.settings.instruments != .single, player.settings.soundFont != nil,
                let song = player.song, !song.midiChannels.isEmpty
            {
                ChannelInstruments(
                    files: player.settings.soundFontPriority, channels: song.midiChannels, settings: $player.settings)
            }
        }
    }
    @ViewBuilder var instrumentBank: some View {
        let generalMIDI = player.settings.usesGeneralMIDI(for: player.song)
        let multiple = player.settings.soundFontPriority.count > 1
        if !multiple { bankMenu(generalMIDI: generalMIDI) }
        if !generalMIDI, let programs = player.settings.selectedBank?.programs {
            Picker("Program", selection: $player.settings.preset) {
                ForEach(programs.indices, id: \.self) { i in Text("\(i)   \(programs[i])").tag(i) }
            }
            Text("© 2000 Xiaosu Du").font(.caption).foregroundStyle(.secondary)
        } else if !generalMIDI, multiple || player.settings.soundFont?.pathExtension.lowercased() != "sfz" {
            Stepper("Program   \(player.settings.preset)", value: $player.settings.preset, in: 0...127)
        }
    }

    @ViewBuilder private func bankMenu(generalMIDI: Bool) -> some View {
        let files = Preferences.shared.soundFonts
        let bank = player.settings.playbackBank(for: player.song)
        let current = player.settings.soundFont?.standardizedFileURL
        let projectOnly = current.map { !files.contains($0) } ?? false
        let path = projectOnly ? nil : current.flatMap { Preferences.shared.soundFontPaths[$0.lastPathComponent] }
        let builtInName = generalMIDI ? PianoBank.system.name : player.settings.bankName
        let title = (path?.last ?? current?.lastPathComponent ?? builtInName) + (projectOnly ? " (Project only)" : "")
        LabeledContent("Bank") {
            Menu(title) {
                ForEach(generalMIDI ? [.system] : PianoBank.allCases, id: \.self) { builtIn in
                    BankOption(name: builtIn.name, selected: bank == .builtIn(builtIn)) {
                        player.settings.bankChoice = .builtIn(builtIn)
                    }
                }
                if !files.isEmpty {
                    Divider()
                    SoundFontMenuItems(
                        nodes: Preferences.shared.soundFontTree, selected: Set(player.settings.soundFontPriority)
                    ) {
                        player.settings.bankChoice = .file($0)
                    }
                }
                if projectOnly {
                    Label(title, systemImage: "checkmark")
                }
            }
            .lineLimit(1).truncationMode(.middle)
            .accessibilityLabel("Bank").accessibilityValue(title)
            .help(current?.lastPathComponent ?? title)
        }
        .accessibilityElement(children: .contain)
        if let path, path.count > 1 {
            Label(path.dropLast().joined(separator: " › "), systemImage: "folder")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }
}
