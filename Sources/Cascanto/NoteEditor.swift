import SwiftUI

@MainActor @Observable final class EditorTools {
    // Time spacing is a view preference. Never quantize the song to this grid.
    var grid = 0
    static let zoomRange = 8.0...32768.0
    var zoom = 40.0
    var expanded: Int?
    var selection: Int?
    var adjustingNote = false
    var choosingVelocity = false
    let preferences: Preferences
    @ObservationIgnored weak var canvas: NoteCanvas?

    init(preferences: Preferences = .shared) {
        self.preferences = preferences
    }

    func selected(in song: Song, edits: NoteEdits?) -> Note? {
        guard let id = selection, edits?.removed.contains(id) != true else { return nil }
        if let note = edits?.changed[id] { return note }
        return song.sourceNotes.indices.contains(id) ? song.sourceNotes[id] : nil
    }
}

struct NoteEditor: View {
    let player: Player
    let song: Song
    @State private var tools = EditorTools()
    @State private var showHelp = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                noteActions
                    .animation(reduceMotion ? nil : .smooth(duration: 0.2), value: tools.expanded != nil)
                    .animation(reduceMotion ? nil : .easeInOut(duration: 0.14), value: tools.selection != nil)
                Spacer(minLength: 0)
                Button {
                    tools.choosingVelocity.toggle()
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "waveform")
                        let value = tools.preferences.fixedNoteVelocity.map(String.init) ?? "Auto"
                        ViewThatFits(in: .horizontal) {
                            Text("New notes  \(value)")
                            Text(value)
                        }
                    }.monospacedDigit().frame(minHeight: 28).contentShape(Rectangle())
                }
                .accessibilityLabel("New Note Velocity")
                .accessibilityValue(tools.preferences.fixedNoteVelocity.map(String.init) ?? "Match nearby notes")
                .help("Set the velocity of newly added notes")
                .popover(isPresented: $tools.choosingVelocity) { newNoteVelocity }
                Divider().frame(height: 16)
                Picker("Snap", selection: $tools.grid) {
                    Text("Off").tag(0)
                    ForEach([4, 8, 16, 32, 64, 128, 256], id: \.self) { Text("1/\($0)") }
                }.fixedSize().help(
                    "Off keeps MIDI tick precision. Snap applies only to new notes and the distance you move or resize a note."
                )
                Divider().frame(height: 16)
                tool("Zoom Out", image: "minus.magnifyingglass") {
                    tools.zoom = max(EditorTools.zoomRange.lowerBound, tools.zoom / 1.5)
                }
                .disabled(tools.zoom <= EditorTools.zoomRange.lowerBound).help("Zoom out")
                tool("Zoom In", image: "plus.magnifyingglass") {
                    tools.zoom = min(EditorTools.zoomRange.upperBound, tools.zoom * 1.5)
                }
                .disabled(tools.zoom >= EditorTools.zoomRange.upperBound).help("Zoom in")
                tool("Editing Shortcuts", image: "questionmark.circle") { showHelp.toggle() }
                    .help("Editing shortcuts")
                    .popover(isPresented: $showHelp, arrowEdge: .bottom) { shortcuts }
            }
            .labelStyle(.iconOnly).buttonStyle(.borderless).lineLimit(1)
            .padding(.horizontal, 16).frame(height: 42).background(.bar)
            Timeline(
                player: player, song: song, tools: tools, position: player.position, zoom: tools.zoom, grid: tools.grid
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var noteActions: some View {
        HStack(spacing: 6) {
            if tools.expanded != nil {
                tool("Add Note", image: "plus") { tools.canvas?.insertAtCursor() }
                    .help("Add a note at the playhead (N)")
                tool("Delete Note", image: "trash") { tools.canvas?.deleteSelection() }
                    .disabled(tools.selected(in: song, edits: player.current?.edits) == nil)
                    .help("Delete selected note (Delete)")
                Divider().frame(height: 16)
            }
            if let note = tools.selected(in: song, edits: player.current?.edits) {
                Button {
                    tools.adjustingNote.toggle()
                } label: {
                    HStack(spacing: 6) {
                        Text(note.pitchName).fontWeight(.semibold).fixedSize()
                        ViewThatFits(in: .horizontal) {
                            HStack(spacing: 6) {
                                Text(note.durationLabel(in: song)).foregroundStyle(.secondary)
                                Text("Velocity \(note.velocity)")
                            }
                            Text("Velocity \(note.velocity)")
                            Text("\(note.velocity)")
                        }.monospacedDigit()
                        Image(systemName: "slider.horizontal.3")
                    }.frame(minHeight: 28).contentShape(Rectangle())
                }
                .accessibilityLabel(
                    "Adjust \(note.pitchName), \(note.durationLabel(in: song)), velocity \(note.velocity)"
                )
                .help("Adjust pitch, position, duration, and velocity")
                .popover(isPresented: $tools.adjustingNote) { noteControls(note) }
            } else {
                Text(
                    tools.expanded == nil
                        ? "Click a track to edit its notes" : "Double-click the grid to add a note"
                )
                .foregroundStyle(.secondary)
                .contentTransition(.opacity)
            }
        }
    }

    private func tool(_ title: String, image: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: image).frame(width: 28, height: 28).contentShape(Rectangle())
        }.accessibilityLabel(title)
    }

    private var newNoteVelocity: some View {
        let preferences = tools.preferences
        return VStack(alignment: .leading, spacing: 12) {
            Text("New Note Velocity").font(.headline)
            Toggle(
                "Match nearby notes",
                isOn: Binding(
                    get: { preferences.fixedNoteVelocity == nil },
                    set: { preferences.fixedNoteVelocity = $0 ? nil : 80 }
                ))
            if let fixed = preferences.fixedNoteVelocity {
                VelocityControl(value: fixed) { preferences.fixedNoteVelocity = $0 }
            } else {
                Text("Uses nearby original notes on this track and channel, or 80 if none remain.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            Text("Applies to new notes in all projects. Pasted notes keep their velocity.")
                .font(.caption).foregroundStyle(.secondary)
        }.lineLimit(nil).fixedSize(horizontal: false, vertical: true).padding(16).frame(width: 280)
    }

    private func noteControls(_ note: Note) -> some View {
        func ticks(_ value: Int) -> String {
            value.formatted() + (value == 1 ? " tick" : " ticks")
        }
        let bar = song.bar(note.tick)
        let beat = note.beat(in: song)
        return VStack(alignment: .leading, spacing: 12) {
            Text("Adjust Note").font(.headline)
            Text("\(song.ppq) ticks per quarter note").font(.caption).foregroundStyle(.secondary)
            Stepper("Pitch   \(note.pitchName)") {
                tools.canvas?.adjustSelection(semitones: 1)
            } onDecrement: {
                tools.canvas?.adjustSelection(semitones: -1)
            }.accessibilityLabel("Pitch").accessibilityValue(note.pitchName)
            Stepper("Start   \(ticks(note.tick))") {
                tools.canvas?.adjustSelection(steps: 1)
            } onDecrement: {
                tools.canvas?.adjustSelection(steps: -1)
            }.accessibilityLabel("Start").accessibilityValue(ticks(note.tick))
            Stepper("Duration   \(ticks(note.off - note.tick))") {
                tools.canvas?.adjustSelection(.right, steps: 1)
            } onDecrement: {
                tools.canvas?.adjustSelection(.right, steps: -1)
            }.accessibilityLabel("Duration").accessibilityValue(ticks(note.off - note.tick))
            Text("Bar \(bar + 1)   Beat \(beat, format: .number.precision(.fractionLength(0...5)))")
                .font(.caption).foregroundStyle(.secondary)
            Divider()
            VelocityControl(value: Int(note.velocity)) { tools.canvas?.setVelocity($0) }
            Button("Match Nearby Velocity") { tools.canvas?.matchVelocity() }
                .disabled(tools.canvas?.matchingVelocity == nil)
        }.monospacedDigit().padding(16).frame(width: 280)
    }

    private var shortcuts: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Editing Notes").font(.headline)
            Text(
                "Click a track to expand or collapse it. Pinch to zoom the timeline. Scroll over the piano to change the pitch range. Click the ruler to seek."
            )
            Text(
                "Double-click to add a note. Drag to move it or drag an edge to resize it. Control-click a note or track for more actions."
            )
            Text(
                "With Snap off, arrows move by one MIDI tick. Snap changes only how far you move or resize a note. Hold Option to bypass it."
            )
            Divider()
            Grid(alignment: .leading, horizontalSpacing: 20, verticalSpacing: 8) {
                ForEach(
                    [
                        ("↑ / ↓, Return", "Choose and open a track"),
                        ("N", "Add at playhead"), ("[ / ]", "Select previous / next note"),
                        ("← / →", "Move in time"), ("↑ / ↓", "Change pitch"),
                        ("⇧← / ⇧→", "Shorten / lengthen"), ("⇧↑ / ⇧↓", "Move by octave"),
                        ("⌘X / ⌘C / ⌘V", "Cut / copy / paste at playhead"),
                        ("⌘T / ⇧⌘D", "Split at playhead / duplicate"),
                        ("Delete", "Remove note"), ("Esc", "Cancel or deselect"),
                        ("⌘Z / ⇧⌘Z", "Undo / redo"), ("Space", "Play / pause"),
                    ], id: \.0
                ) { keys, action in
                    GridRow {
                        Text(keys).fontWeight(.medium)
                        Text(action).foregroundStyle(.secondary)
                    }
                }
            }
        }.padding(18).frame(width: 320).fixedSize(horizontal: false, vertical: true).lineLimit(nil)
    }
}

private struct VelocityControl: View {
    let value: Int
    let commit: @MainActor (Int) -> Void
    @State private var preview: Double?

    var body: some View {
        let current = Int(preview ?? Double(value))
        VStack(spacing: 6) {
            Stepper("Velocity   \(current)", value: Binding(get: { value }, set: { commit($0) }), in: 1...127)
                .accessibilityLabel("Velocity").accessibilityValue(String(current))
            // Commit once when the drag ends, so playback and undo stay responsive.
            Slider(
                value: Binding(
                    get: { preview ?? Double(value) },
                    set: { if preview == nil { commit(Int($0)) } else { preview = $0 } }
                ), in: 1...127, step: 1
            ) { editing in
                if editing {
                    preview = Double(value)
                } else if let preview {
                    commit(Int(preview))
                    self.preview = nil
                }
            }
            .accessibilityLabel("Velocity").accessibilityValue(String(current))
        }
    }
}

private struct Timeline: NSViewRepresentable {
    let player: Player, song: Song, tools: EditorTools
    let position: Double, zoom: Double, grid: Int

    func makeNSView(context: Context) -> EditorScrollView {
        let scroll = EditorScrollView()
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.automaticallyAdjustsContentInsets = false
        let canvas = NoteCanvas(player: player, song: song, tools: tools)
        tools.canvas = canvas
        scroll.documentView = canvas
        return scroll
    }

    func updateNSView(_ view: EditorScrollView, context: Context) {
        view.canvas?.reduceMotion = context.environment.accessibilityReduceMotion
        view.canvas?.update(song: song, position: position, zoom: zoom, grid: grid)
    }
}

private final class EditorScrollView: NSScrollView {
    var canvas: NoteCanvas? { documentView as? NoteCanvas }

    override func layout() {
        super.layout()
        canvas?.fit(to: contentSize)
    }

    override func reflectScrolledClipView(_ clipView: NSClipView) {
        super.reflectScrolledClipView(clipView)
        // The ruler and the instrument column stay fixed inside the viewport.
        canvas?.needsDisplay = true
    }
}

/// Split multichannel MIDI tracks into instrument lanes. Include the source
/// lanes even after deleting their final note so a new one can be inserted.
struct EditorTrack {
    let track: Int, channel: UInt8, port: UInt8
    let name: String, instrument: String
    var low = 127, high = 0
    var start = Int.max, end = 0
    var id: Int { MIDIRoute.line(track: track, port: port, channel: channel) }

    static func lanes(_ song: Song) -> [EditorTrack] {
        var channels = [Int: (track: Int, port: UInt8, channel: UInt8)]()
        if let score = song.written {
            for (i, staff) in score.staves.enumerated() {
                channels[MIDIRoute.line(track: i, port: 0, channel: staff.channel)] = (i, 0, staff.channel)
            }
        } else {
            for n in song.sourceNotes { channels[n.line] = (n.track, n.port, n.channel) }
            if channels.isEmpty { channels[0] = (0, 0, 0) }
        }
        var programs = [Int: UInt8]()
        for c in song.controls where c.status >> 4 == 12 && programs[c.route] == nil {
            programs[c.route] = c.a
        }
        var lanes = [Int: EditorTrack]()
        for (index, id) in channels.keys.sorted().enumerated() {
            let (track, port, channel) = channels[id]!
            let route = MIDIRoute.id(port: port, channel: channel)
            let name = song.written?.staves[track].name ?? song.trackNames[track] ?? ""
            let instrument =
                song.instrumentNames[track] ?? (channel == 9 ? "Drums" : programsByName[Int(programs[route] ?? 0)])
            lanes[id] = EditorTrack(
                track: track, channel: channel, port: port,
                name: name.isEmpty ? "Track \(index + 1)" : name, instrument: instrument
            )
        }
        for note in song.notes {
            let id = note.line
            guard var lane = lanes[id] else { continue }
            lane.start = min(lane.start, note.tick)
            lane.end = max(lane.end, note.off)
            lane.low = min(lane.low, note.pitch)
            lane.high = max(lane.high, note.pitch)
            lanes[id] = lane
        }
        return lanes.keys.sorted().map { lanes[$0]! }
    }

    private static let programsByName = [
        "Grand Piano", "Bright Piano", "Electric Grand", "Honky-tonk", "Electric Piano 1", "Electric Piano 2",
        "Harpsichord", "Clavinet",
        "Celesta", "Glockenspiel", "Music Box", "Vibraphone", "Marimba", "Xylophone", "Tubular Bells", "Dulcimer",
        "Drawbar Organ", "Percussive Organ", "Rock Organ", "Church Organ", "Reed Organ", "Accordion", "Harmonica",
        "Tango Accordion",
        "Nylon Guitar", "Steel Guitar", "Jazz Guitar", "Clean Guitar", "Muted Guitar", "Overdrive Guitar",
        "Distortion Guitar", "Guitar Harmonics",
        "Acoustic Bass", "Finger Bass", "Pick Bass", "Fretless Bass", "Slap Bass 1", "Slap Bass 2", "Synth Bass 1",
        "Synth Bass 2",
        "Violin", "Viola", "Cello", "Contrabass", "Tremolo Strings", "Pizzicato", "Harp", "Timpani",
        "Strings 1", "Strings 2", "Synth Strings 1", "Synth Strings 2", "Choir Aahs", "Voice Oohs", "Synth Voice",
        "Orchestra Hit",
        "Trumpet", "Trombone", "Tuba", "Muted Trumpet", "French Horn", "Brass", "Synth Brass 1", "Synth Brass 2",
        "Soprano Sax", "Alto Sax", "Tenor Sax", "Baritone Sax", "Oboe", "English Horn", "Bassoon", "Clarinet",
        "Piccolo", "Flute", "Recorder", "Pan Flute", "Blown Bottle", "Shakuhachi", "Whistle", "Ocarina",
        "Square Lead", "Saw Lead", "Calliope", "Chiff Lead", "Charang", "Voice Lead", "Fifths", "Bass & Lead",
        "New Age", "Warm Pad", "Polysynth", "Choir Pad", "Bowed Pad", "Metallic Pad", "Halo Pad", "Sweep Pad",
        "Rain", "Soundtrack", "Crystal", "Atmosphere", "Brightness", "Goblins", "Echoes", "Sci-Fi",
        "Sitar", "Banjo", "Shamisen", "Koto", "Kalimba", "Bagpipe", "Fiddle", "Shanai",
        "Tinkle Bell", "Agogo", "Steel Drums", "Woodblock", "Taiko", "Melodic Tom", "Synth Drum", "Reverse Cymbal",
        "Fret Noise", "Breath Noise", "Seashore", "Bird Tweet", "Telephone", "Helicopter", "Applause", "Gunshot",
    ]
}
