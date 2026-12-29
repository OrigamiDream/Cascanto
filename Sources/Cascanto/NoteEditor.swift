import SwiftUI

@MainActor @Observable final class EditorTools {
    // Time spacing is a view preference. Never quantize the song to this grid.
    var grid = 0
    static let zoomRange = 8.0...32768.0
    var zoom = 40.0
    var expanded: Int?
    // Keep the lead note for navigation and zoom, even when it isn't the first onset.
    private(set) var selection: Int?
    private(set) var selectedIDs = Set<Int>()
    var adjustingNote = false
    var choosingVelocity = false
    var renamingTrack: Naming?
    let preferences: Preferences
    @ObservationIgnored weak var canvas: NoteCanvas?

    init(preferences: Preferences = .shared) {
        self.preferences = preferences
    }

    func select(_ ids: Set<Int> = [], primary: Int? = nil) {
        selectedIDs = ids
        selection = primary.flatMap { ids.contains($0) ? $0 : nil } ?? ids.min()
        if ids.isEmpty { adjustingNote = false }
    }

    func note(_ id: Int, in song: Song, edits: NoteEdits?) -> Note? {
        guard edits?.removed.contains(id) != true else { return nil }
        if let note = edits?.changed[id] { return note }
        return song.sourceNotes.indices.contains(id) ? song.sourceNotes[id] : nil
    }

    func selected(in song: Song, edits: NoteEdits?) -> Note? {
        selection.flatMap { note($0, in: song, edits: edits) }
    }

    func selectedNotes(in song: Song, edits: NoteEdits?) -> [Note] {
        selectedIDs.compactMap { note($0, in: song, edits: edits) }
    }

    // Resolve stable IDs again after undo or redo. A later insertion may reuse
    // a negative ID that has disappeared from the document.
    func reconcile(in song: Song, edits: NoteEdits?) {
        let surviving = selectedIDs.filter { note($0, in: song, edits: edits) != nil }
        if surviving.count != selectedIDs.count { select(surviving, primary: selection) }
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
                player: player, song: song, tools: tools, playbackStart: player.clock?.position,
                position: player.position, zoom: tools.zoom, grid: tools.grid
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .onChange(of: song.revision) { tools.reconcile(in: song, edits: player.current?.edits) }
        .onChange(of: player.current?.lineNames) { tools.canvas?.refreshTrackHeaders() }
        .sheet(item: $tools.renamingTrack) { NameSheet(action: $0) }
    }

    private var noteActions: some View {
        let count = tools.selectedIDs.count
        return HStack(spacing: 6) {
            if tools.expanded != nil {
                tool("Add Note", image: "plus") { tools.canvas?.insertAtCursor() }
                    .help("Add a note at the playhead (N)")
                tool(count > 1 ? "Delete Notes" : "Delete Note", image: "trash") { tools.canvas?.deleteSelection() }
                    .disabled(tools.selected(in: song, edits: player.current?.edits) == nil)
                    .help("Delete selected notes (Delete)")
                Divider().frame(height: 16)
            }
            if let note = tools.selected(in: song, edits: player.current?.edits) {
                Button {
                    tools.adjustingNote.toggle()
                } label: {
                    HStack(spacing: 6) {
                        if count > 1 {
                            Text("\(count) notes").fontWeight(.semibold).monospacedDigit()
                        } else {
                            Text(note.pitchName).fontWeight(.semibold).fixedSize()
                            ViewThatFits(in: .horizontal) {
                                HStack(spacing: 6) {
                                    Text(note.durationLabel(in: song)).foregroundStyle(.secondary)
                                    Text("Velocity \(note.velocity)")
                                }
                                Text("Velocity \(note.velocity)")
                                Text("\(note.velocity)")
                            }.monospacedDigit()
                        }
                        Image(systemName: "slider.horizontal.3")
                    }.frame(minHeight: 28).contentShape(Rectangle())
                }
                .accessibilityLabel(
                    count > 1
                        ? "Adjust \(count) selected notes"
                        : "Adjust \(note.pitchName), \(note.durationLabel(in: song)), velocity \(note.velocity)"
                )
                .help("Adjust pitch, position, duration, and velocity")
                .popover(isPresented: $tools.adjustingNote) {
                    let edits = player.current?.edits
                    let notes = tools.selectedNotes(in: song, edits: edits)
                    NoteControls(tools: tools, song: song, notes: notes, lead: note)
                }
            } else {
                Text(
                    tools.expanded == nil
                        ? "Click a track to edit its notes" : "Drag to select or double-click to add a note"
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

    private var shortcuts: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Editing Notes").font(.headline)
            Text(
                "Click a track to expand or collapse it. Pinch to zoom the timeline. Scroll over the piano to change the pitch range. Click the ruler to seek."
            )
            Text(
                "Drag on empty space to select notes. Shift-click to add or remove notes, or Shift-drag to add a group. Double-click to add a note."
            )
            Text(
                "Drag a selected note or its edge to move or resize the group. While dragging, hold near the left or right edge to scroll. Click the note count to adjust velocities. Control-click for more actions."
            )
            Text(
                "With Snap off, arrows move by one MIDI tick. Snap changes only how far you move or resize a note. Hold Option to bypass it."
            )
            Divider()
            Grid(alignment: .leading, horizontalSpacing: 20, verticalSpacing: 8) {
                ForEach(
                    [
                        ("↑ / ↓, Return", "Choose and open a track"),
                        ("M", "Mute or unmute the focused track"),
                        ("N", "Add at playhead"), ("[ / ]", "Select previous / next note"),
                        ("← / →", "Move in time"), ("↑ / ↓", "Change pitch"),
                        ("⇧← / ⇧→", "Shorten / lengthen"), ("⇧↑ / ⇧↓", "Move by octave"),
                        ("⌘A", "Select all notes in this track"),
                        ("⌘X / ⌘C / ⌘V", "Cut / copy / paste at playhead"),
                        ("⌘T / ⇧⌘D", "Split at playhead / duplicate"),
                        ("Delete", "Remove selected notes"), ("Esc", "Cancel or deselect"),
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

private struct NoteControls: View {
    let tools: EditorTools
    let song: Song
    let notes: [Note]
    let lead: Note
    @State private var relative = true

    private func ticks(_ values: [Int]) -> String {
        guard let low = values.min(), let high = values.max() else { return "" }
        if low == high { return low.formatted() + (low == 1 ? " tick" : " ticks") }
        return "\(low.formatted())–\(high.formatted()) ticks"
    }

    private func stepper(_ name: String, _ value: String, change: @escaping (Int) -> Void) -> some View {
        Stepper(onIncrement: { change(1) }, onDecrement: { change(-1) }) {
            HStack {
                Text(name)
                Spacer()
                Text(value).foregroundStyle(.secondary)
            }
        }.accessibilityLabel(name).accessibilityValue(value)
    }

    var body: some View {
        let multiple = notes.count > 1
        let bottom = notes.min { $0.pitch < $1.pitch } ?? lead
        let top = notes.max { $0.pitch < $1.pitch } ?? lead
        let pitch = bottom.pitch == top.pitch ? bottom.pitchName : "\(bottom.pitchName)–\(top.pitchName)"
        VStack(alignment: .leading, spacing: 12) {
            Text(multiple ? "Adjust \(notes.count) Notes" : "Adjust Note").font(.headline)
            Text("\(song.ppq) ticks per quarter note").font(.caption).foregroundStyle(.secondary)
            stepper("Pitch", pitch) { tools.canvas?.adjustSelection(semitones: $0) }
            stepper("Start", ticks(notes.map(\.tick))) { tools.canvas?.adjustSelection(steps: $0) }
            stepper("Duration", ticks(notes.map { $0.off - $0.tick })) {
                tools.canvas?.adjustSelection(.right, steps: $0)
            }
            if !multiple {
                let bar = song.bar(lead.tick)
                let beat = lead.beat(in: song)
                Text("Bar \(bar + 1)   Beat \(beat, format: .number.precision(.fractionLength(0...5)))")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Divider()
            if multiple {
                Picker("Velocity adjustment", selection: $relative) {
                    Text("Relative").tag(true)
                    Text("Set All").tag(false)
                }.pickerStyle(.segmented).labelsHidden()
            }
            if multiple && relative {
                let velocities = notes.map { Int($0.velocity) }
                let low = velocities.min() ?? Int(lead.velocity)
                let spread = (velocities.max() ?? low) - low
                if spread == 126 {
                    Text("Velocity   1–127")
                    Text("The selection already spans the full velocity range.")
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    VelocityControl(value: low, spread: spread) { tools.canvas?.shiftVelocity(by: $0 - low) }
                    Text("Keeps the velocity differences between notes.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            } else {
                VelocityControl(value: Int(lead.velocity)) { tools.canvas?.setVelocity($0) }
                if notes.contains(where: { $0.velocity != lead.velocity }) {
                    Button("Set All to \(lead.velocity)") { tools.canvas?.setVelocity(Int(lead.velocity)) }
                }
            }
            Button("Match Nearby Velocity") { tools.canvas?.matchVelocity() }
                .disabled(tools.canvas?.canMatchVelocity != true)
                .help("Match each note to nearby original notes on this track and channel")
        }.monospacedDigit().lineLimit(nil).padding(16).frame(width: multiple ? 310 : 280)
    }
}

private struct VelocityControl: View {
    let value: Int
    var spread = 0
    let commit: @MainActor (Int) -> Void
    @State private var preview: Double?

    var body: some View {
        let current = Int(preview ?? Double(value))
        let label = spread == 0 ? String(current) : "\(current)–\(current + spread)"
        VStack(spacing: 6) {
            Stepper(value: Binding(get: { value }, set: { commit($0) }), in: 1...(127 - spread)) {
                HStack {
                    Text("Velocity")
                    Spacer()
                    Text(label).foregroundStyle(.secondary)
                }
            }.accessibilityLabel("Velocity").accessibilityValue(label)
            // Commit once when the drag ends, so playback and undo stay responsive.
            Slider(
                value: Binding(
                    get: { preview ?? Double(value) },
                    set: { if preview == nil { commit(Int($0)) } else { preview = $0 } }
                ), in: 1...Double(127 - spread), step: 1
            ) { editing in
                if editing {
                    preview = Double(value)
                } else if let preview {
                    commit(Int(preview))
                    self.preview = nil
                }
            }
            .accessibilityLabel("Velocity").accessibilityValue(label)
        }
    }
}

private struct Timeline: NSViewRepresentable {
    let player: Player, song: Song, tools: EditorTools
    let playbackStart: Double?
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
        view.canvas?.update(song: song, position: position, zoom: zoom, grid: grid, playbackStart: playbackStart)
    }
}

final class EditorScrollView: NSScrollView {
    var canvas: NoteCanvas? { documentView as? NoteCanvas }

    override func layout() {
        super.layout()
        canvas?.fit(to: contentSize)
    }

    override func reflectScrolledClipView(_ clipView: NSClipView) {
        super.reflectScrolledClipView(clipView)
        // The ruler and the instrument column stay fixed inside the viewport.
        canvas?.positionMuteButtons()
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

    func displayName(in file: SongFile?) -> String { file?.lineNames?[id] ?? name }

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
