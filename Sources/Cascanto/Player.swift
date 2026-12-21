import AppKit
import Observation

@MainActor @Observable final class Player {
    var song: Song?
    var loading = false
    private(set) var importingBank = false
    var message: String?
    var editing = false
    var inspector = false
    var inspectorTab = InspectorTab.roll
    let export = ExportSession()
    let videoImport = VideoImport()
    var playlist = false
    var project = Project() {
        didSet {
            if oldValue.settings != project.settings { apply(oldValue.settings) }
            changed?(oldValue)
        }
    }
    var settings: Settings {
        get { project.settings }
        set { project.settings = newValue }
    }
    var current: SongFile? {
        project.files.indices.contains(project.selected) ? project.files[project.selected] : nil
    }
    var clock: Playhead?
    var position = 0.0
    // A pending render is part of playback. Pause, seek and rate changes
    // must be able to cancel it before a clock has been published.
    private(set) var preparing: Task<Void, Never>?
    var playing: Bool { clock != nil || preparing != nil }
    var duration: Double { song?.duration ?? 0 }
    @ObservationIgnored var changed: ((Project) -> Void)?
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var ticker: Task<Void, Never>?
    @ObservationIgnored private var resume = false
    @ObservationIgnored private let decoder: any SongDecoding
    @ObservationIgnored private var output: (any PlaybackOutput)?

    init(decoder: any SongDecoding = SongDecoder(), output: (any PlaybackOutput)? = nil) {
        self.decoder = decoder
        self.output = output
    }
    func showExport(_ format: ExportSession.Format? = nil) {
        if let format, export.task == nil { export.format = format }
        inspectorTab = .export
        inspector = true
    }
    func time(_ host: Double = CACurrentMediaTime()) -> Double {
        min(duration, clock?.seconds(at: host) ?? position)
    }
    func play() {
        guard let song, !playing else { return }
        if position >= duration { position = 0 }
        let output = output ?? Piano()
        self.output = output
        let start = position
        let configuration = settings
        preparing = Task { [weak self] in
            guard !Task.isCancelled else { return }
            do {
                let clock = try await output.play(song, at: start, settings: configuration)
                guard let self, !Task.isCancelled else { return }
                output.volume = Float(self.settings.volume)
                self.clock = clock
                self.preparing = nil
                self.trackProgress()
            } catch {
                guard let self, !Task.isCancelled else { return }
                self.preparing = nil
                let bank =
                    configuration.usesGeneralMIDI(for: song) && configuration.soundFont == nil
                    ? "General MIDI" : configuration.bankName
                self.message = "Unable to play \(bank). \(error.localizedDescription)"
            }
        }
    }
    private func trackProgress() {
        ticker = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(40))
                guard !Task.isCancelled, let self, self.clock != nil else { return }
                if let error = self.output?.playbackError {
                    self.pause()
                    self.message = "Playback stopped. " + error.localizedDescription
                    return
                }
                self.position = self.time()
                if self.position >= self.duration {
                    self.pause()
                    if self.settings.repeatSong {
                        self.play()
                    } else if self.project.selected + 1 < self.project.files.count {
                        self.select(self.project.selected + 1, autoplay: true)
                    }
                    return
                }
            }
        }
    }
    func pause() {
        preparing?.cancel()
        preparing = nil
        ticker?.cancel()
        ticker = nil
        position = time()
        clock = nil
        output?.stop()
    }
    func toggle() { playing ? pause() : play() }
    func seek(_ seconds: Double) {
        let active = playing
        if active { pause() }
        position = min(max(0, seconds), duration)
        if active && position < duration { play() }
    }
    func scrub(_ dragging: Bool) {
        if dragging {
            resume = playing
            pause()
        } else if resume {
            resume = false
            if position < duration { play() }
        }
    }
    func jump(_ delta: Int) {
        guard let song else { return }
        let at = song.bar(Int(song.map.tick(time())))
        let index = min(song.measures.count, max(0, at + delta))
        seek(index >= song.measures.count ? duration : song.map.seconds(song.measures[index].start))
    }
    private func apply(_ old: Settings) {
        if old.volume != settings.volume { output?.volume = Float(settings.volume) }
        if playing
            && (old.rate != settings.rate || old.velocity != settings.velocity || old.preset != settings.preset
                || old.selectedBank != settings.selectedBank || old.soundFont != settings.soundFont
                || old.instruments != settings.instruments || old.channelPrograms != settings.channelPrograms)
        {
            pause()
            play()
        }
    }
    func editNote(_ note: Note, deleting: Bool = false) {
        editNotes(deleting ? [] : [note], removing: deleting ? [note] : [])
    }

    // Commit the whole gesture as one undo step and one playback restart.
    func editNotes(_ notes: [Note], removing: [Note] = []) {
        guard let song, let current, song.id == current.id else { return }
        var changes = current.edits ?? NoteEdits()
        for note in removing { changes.delete(note) }
        for note in notes { changes.put(note, in: song) }
        let edits = changes.isEmpty ? nil : changes
        guard edits != current.edits else { return }
        do {
            let revised = try song.applying(edits)
            project.files[project.selected].edits = edits
            replacePerformance(revised)
        } catch { message = error.localizedDescription }
    }

    private func replacePerformance(_ revised: Song) {
        let active = playing
        if active { pause() }
        song = revised
        position = min(position, revised.duration)
        if active && position < duration { play() }
    }

    func restore(_ snapshot: Project) {
        let before = current
        project = snapshot
        if current?.id != before?.id {
            load()
        } else if current?.edits != before?.edits {
            if let song, let revised = try? song.applying(current?.edits) {
                replacePerformance(revised)
            } else {
                load()
            }
        }
    }

    func cleanup() {
        task?.cancel()
        task = nil
        pause()
    }
    func load(autoplay: Bool = false) {
        cleanup()
        song = nil
        position = 0
        loading = false
        guard let file = current else {
            editing = false
            return
        }
        loading = true
        let job = Task.detached(priority: .userInitiated) { [decoder] in try decoder.decode(file) }
        task = Task { [weak self] in
            do {
                let song = try await withTaskCancellationHandler {
                    try await job.value
                } onCancel: {
                    job.cancel()
                }
                guard let self, !Task.isCancelled else { return }
                self.song = song
                self.loading = false
                if autoplay { self.play() }
            } catch {
                if !Task.isCancelled {
                    self?.loading = false
                    self?.message = error.localizedDescription
                }
            }
        }
    }
    func select(_ index: Int, autoplay: Bool = false) {
        guard project.files.indices.contains(index) else { return }
        project.selected = index
        load(autoplay: autoplay)
    }
    func add(_ urls: [URL]) {
        do {
            add(try urls.map { try SongFile(url: $0) })
        } catch { message = error.localizedDescription }
    }
    func add(_ files: [SongFile]) {
        let empty = project.files.isEmpty
        project.files += files
        if empty { load() }
        if project.files.count > 1 { playlist = true }
    }
    func remove(_ index: Int) {
        guard project.files.indices.contains(index) else { return }
        var p = project
        p.files.remove(at: index)
        let removed = index == p.selected
        if index < p.selected || p.selected >= p.files.count { p.selected = max(0, p.selected - 1) }
        project = p
        if removed { load() }
    }
    func chooseFiles() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = SongFile.types
        panel.allowsMultipleSelection = true
        panel.prompt = "Add to Project"
        if panel.runModal() == .OK { add(panel.urls) }
    }
    func chooseBank() {
        guard !importingBank, let url = SoundFontLibrary.choose(multiple: false).first else { return }
        let previous = settings.bankChoice
        let mode = settings.instruments
        importingBank = true
        Task { [weak self] in
            defer { self?.importingBank = false }
            do {
                let copy = try await Preferences.shared.addSoundFont(url)
                // A large import can finish after the user has chosen another instrument.
                guard let self, settings.bankChoice == previous, settings.instruments == mode else { return }
                settings.bankChoice = .file(copy)
            } catch {
                self?.message = "Unable to add \(url.lastPathComponent). \(error.localizedDescription)"
            }
        }
    }
}
