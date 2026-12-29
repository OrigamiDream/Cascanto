import AppKit
import Observation

@MainActor @Observable final class Player {
    var song: Song?
    var loading = false
    private(set) var importingBank = false
    var message: String?
    var editing = false {
        didSet { if !editing { stopAudition() } }
    }
    var inspector = false
    var inspectorTab = InspectorTab.roll
    let export = ExportSession()
    private(set) var shorts: ShortsSession?
    var showingShorts = false {
        didSet { if !showingShorts { releaseHiddenShorts() } }
    }
    var clip: ShortsClip?
    private var playbackStart: Double { clip?.songStart ?? 0 }
    private var playbackEnd: Double { min(duration, clip?.songEnd ?? duration) }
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
    private(set) var videoFade: VideoFade?
    var position = 0.0
    // A pending render is part of playback. Pause, seek and rate changes
    // must be able to cancel it before a clock has been published.
    private(set) var preparing: Task<Void, Never>?
    var playing: Bool { clock != nil || preparing != nil }
    var duration: Double { song?.duration ?? 0 }
    @ObservationIgnored var changed: ((Project) -> Void)?
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var ticker: Task<Void, Never>?
    @ObservationIgnored private var playingBeforeScrub: Bool?
    @ObservationIgnored private let decoder: any SongDecoding
    @ObservationIgnored private var output: (any PlaybackOutput)?
    @ObservationIgnored private var setup: Task<Void, Never>?
    @ObservationIgnored private var pendingAudition: [Note]?

    init(decoder: any SongDecoding = SongDecoder(), output: (any PlaybackOutput)? = nil) {
        self.decoder = decoder
        self.output = output
    }
    var hasEditorSheet: Bool { showingShorts || export.isPresented }
    var canShowExport: Bool { !hasEditorSheet && (export.task != nil || (song != nil && current != nil)) }
    var canShowShorts: Bool { !hasEditorSheet && (shorts != nil || (duration > 0 && current != nil)) }

    func showShorts(projectName: String? = nil) {
        guard canShowShorts else { return }
        if shorts == nil {
            guard let song, let file = current else { return }
            pauseForEditor()
            let session = ShortsSession(
                song: song, file: file, title: projectName ?? file.name, settings: settings, position: position,
                video: export.video)
            session.export.onFinish = { [weak self] in self?.shortsExportFinished() }
            shorts = session
        }
        showingShorts = true
    }

    private func shortsExportFinished() {
        guard let shorts else { return }
        if !showingShorts {
            if let error = shorts.player.message { message = error }
            releaseHiddenShorts()
        } else if shorts.export.destination == nil {
            // Cancel or failure brings the interactive clip preview back.
            pauseForEditor()
        }
    }

    // Keep the original clip and transport until both the sheet and the render are finished.
    private func releaseHiddenShorts() {
        guard !showingShorts, let shorts, shorts.export.task == nil else { return }
        shorts.cleanup()
        self.shorts = nil
    }

    func showExport(_ format: ExportSession.Format? = nil) {
        guard canShowExport else { return }
        if export.task == nil { pauseForEditor() }
        export.present(format)
    }

    // Checking a running export can leave the document playing.
    private func pauseForEditor() {
        pause()
        stopAudition()
    }

    func time(_ host: Double = CACurrentMediaTime()) -> Double {
        min(playbackEnd, clock?.seconds(at: host) ?? position)
    }
    // Opening the device graph for the first time can take hundreds of
    // milliseconds. Start alongside decoding without blocking the window.
    private func setUpOutput() {
        guard output == nil, setup == nil else { return }
        let job = Task.detached(priority: .userInitiated) { Piano() }
        setup = Task { [weak self] in
            let piano = await job.value
            guard let self, !Task.isCancelled else { return }
            self.output = piano
            self.setup = nil
            self.prime()
            if let notes = self.pendingAudition {
                self.pendingAudition = nil
                self.audition(notes)
            }
        }
    }
    func audition(_ notes: [Note]) {
        guard editing, let song else { return }
        let notes = song.mutedLines.isEmpty ? notes : notes.filter { !song.mutedLines.contains($0.line) }
        guard !notes.isEmpty else { return }
        guard let output else {
            pendingAudition = notes
            setUpOutput()
            return
        }
        output.audition(notes, in: song, settings: settings)
    }
    private func stopAudition() {
        pendingAudition = nil
        output?.stopAudition()
    }
    private func prime() {
        guard let song, !playing, playingBeforeScrub == nil else { return }
        setUpOutput()
        output?.clip = clip
        output?.prime(song, at: position >= playbackEnd ? playbackStart : position, settings: settings)
    }

    // The display may reach the end between transport updates. Anchor the
    // fade to the same instant before and after the audio clock stops.
    func endingVideoFade(at now: Double, songTime: Double) -> VideoFade? {
        guard clip == nil, let clock, songTime >= duration, settings.backgroundVideo != nil,
            !settings.repeatSong, project.selected + 1 >= project.files.count
        else { return nil }
        return export.video.videoFade(startingAt: now - (songTime - duration) / clock.rate)
    }

    func play() {
        guard let song, !playing else { return }
        videoFade = nil
        if position >= playbackEnd || position < playbackStart { position = playbackStart }
        setUpOutput()
        let start = position
        let configuration = settings
        preparing = Task { [weak self, setup] in
            await setup?.value
            guard !Task.isCancelled, let output = self?.output else { return }
            do {
                output.clip = self?.clip
                let clock = try await output.play(song, at: start, settings: configuration)
                guard let self, !Task.isCancelled else { return }
                output.volume = Float(self.settings.volume)
                self.clock = clock
                self.preparing = nil
                self.trackProgress()
            } catch {
                guard let self, !Task.isCancelled else { return }
                self.preparing = nil
                let failedFile = (error as NSError).userInfo[NSURLErrorKey] as? URL
                let bank =
                    configuration.usesGeneralMIDI(for: song) && configuration.soundFont == nil
                    ? "General MIDI" : failedFile?.lastPathComponent ?? configuration.bankName
                self.message = "Unable to play \(bank). \(error.localizedDescription)"
            }
        }
    }
    private func trackProgress() {
        ticker = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(40))
                guard !Task.isCancelled, let self, let clock = self.clock else { return }
                if let error = self.output?.playbackError {
                    self.stop()
                    self.message = "Playback stopped. " + error.localizedDescription
                    return
                }
                let now = CACurrentMediaTime()
                let songTime = clock.seconds(at: now)
                self.position = min(self.playbackEnd, songTime)
                if self.position >= self.playbackEnd {
                    self.videoFade = self.endingVideoFade(at: now, songTime: songTime)
                    self.stop()
                    if self.clip != nil {
                        self.prime()
                    } else if self.settings.repeatSong {
                        self.play()
                    } else if self.project.selected + 1 < self.project.files.count {
                        self.select(self.project.selected + 1, autoplay: true)
                    } else {
                        self.prime()
                    }
                    return
                }
            }
        }
    }
    func pause() { stop(keepingBuffer: clock != nil) }

    private func stop(keepingBuffer: Bool = false) {
        preparing?.cancel()
        preparing = nil
        ticker?.cancel()
        ticker = nil
        position = time()
        clock = nil
        if keepingBuffer { output?.pause() } else { output?.stop() }
    }
    func toggle() { playing ? pause() : play() }

    private func resumeIfNeeded(_ active: Bool) {
        if active && position < playbackEnd { play() } else { prime() }
    }

    func seek(_ seconds: Double) {
        videoFade = nil
        let active = playing
        if active { stop() }
        position = min(max(playbackStart, seconds), playbackEnd)
        resumeIfNeeded(active)
    }
    func scrub(_ dragging: Bool) {
        if dragging {
            playingBeforeScrub = playing
            stop()
        } else if let active = playingBeforeScrub {
            playingBeforeScrub = nil
            resumeIfNeeded(active)
        }
    }
    func jump(_ delta: Int) {
        guard let song else { return }
        let at = song.bar(Int(song.map.tick(time())))
        let index = min(song.measures.count, max(0, at + delta))
        seek(index >= song.measures.count ? duration : song.map.seconds(song.measures[index].start))
    }
    private func apply(_ old: Settings) {
        if old.backgroundVideo?.source != settings.backgroundVideo?.source { videoFade = nil }
        if old.volume != settings.volume { output?.volume = Float(settings.volume) }
        guard !settings.rendersLike(old) else { return }
        stopAudition()
        if playing {
            stop()
            play()
        } else {
            prime()
        }
    }
    func toggleMute(_ line: Int) {
        guard var song, song.id == current?.id else { return }
        song.mutedLines.formSymmetricDifference([line])
        project.files[project.selected].mutedLines = song.mutedLines.isEmpty ? nil : song.mutedLines
        replacePerformance(song)
    }

    // A MIDI track can have multiple editor rows. Keep their names in the
    // project without rewriting the source or interrupting the transport.
    func renameTrack(_ lane: EditorTrack, to value: String) {
        guard let current, song?.id == current.id else { return }
        let name = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name != lane.displayName(in: current) else { return }
        var names = current.lineNames ?? [:]
        names[lane.id] = name == lane.name ? nil : name
        project.files[project.selected].lineNames = names.isEmpty ? nil : names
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
        videoFade = nil
        if revised.mutedLines != song?.mutedLines { stopAudition() }
        let active = playing
        if active { stop() }
        song = revised
        position = min(position, revised.duration)
        resumeIfNeeded(active)
    }

    func restore(_ snapshot: Project) {
        let before = current
        project = snapshot
        if current?.id != before?.id {
            load()
        } else if current?.edits != before?.edits || current?.mutedLines != before?.mutedLines {
            if let song, let revised = try? current?.applyingChanges(to: song, since: before) {
                replacePerformance(revised)
            } else {
                load()
            }
        }
    }

    func cleanup() {
        shorts?.cleanup()
        shorts = nil
        showingShorts = false
        resetPlayback()
    }

    private func resetPlayback() {
        videoFade = nil
        stopAudition()
        task?.cancel()
        task = nil
        setup?.cancel()
        setup = nil
        playingBeforeScrub = nil
        stop()
    }
    func load(autoplay: Bool = false) {
        // Playlist changes don't invalidate a Shorts export's snapshot.
        resetPlayback()
        song = nil
        position = 0
        loading = false
        guard let file = current else {
            editing = false
            return
        }
        loading = true
        setUpOutput()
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
                if autoplay { self.play() } else { self.prime() }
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
        guard !importingBank else { return }
        let urls = SoundFontLibrary.choose(forPlayback: true)
        guard !urls.isEmpty else { return }
        let previous = settings.soundFontPriority
        let builtIn = settings.selectedBank
        let mode = settings.instruments
        importingBank = true
        Task { [weak self] in
            defer { self?.importingBank = false }
            let result = await Preferences.shared.addSoundFonts(urls)
            if !result.failures.isEmpty { self?.message = result.failures.joined(separator: "\n\n") }
            // A large import can finish after the user has chosen another instrument.
            guard let self, settings.soundFontPriority == previous, settings.selectedBank == builtIn,
                settings.instruments == mode, !result.selections.isEmpty
            else { return }
            settings.soundFontPriority += result.selections
        }
    }
}
