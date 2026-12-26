import MetalKit
import SwiftUI
import os

struct Display: NSViewRepresentable {
    let player: Player
    let song: Song
    let clock: Playhead?
    let position: Double
    let settings: Settings
    var movieSize: CGSize?

    func makeNSView(context: Context) -> Screen {
        let view = Screen(frame: .zero, device: MTLCreateSystemDefaultDevice())
        view.configure(player)
        if let movieSize {
            view.split.isHidden = true
            view.autoResizeDrawable = false
            view.drawableSize = movieSize
        }
        return view
    }
    func updateNSView(_ view: Screen, context: Context) {
        view.split.reduceMotion = context.environment.accessibilityReduceMotion
        view.update(song: song, clock: clock, position: position, settings: settings, videoFade: player.videoFade)
    }
    static func dismantleNSView(_ view: Screen, coordinator: ()) { view.shutdown() }
}

/// Both regions share one display clock. SwiftUI observes the
/// transport at a lower cadence and never builds views for individual notes.
@MainActor final class Screen: MTKView, MTKViewDelegate {
    let split = StaffSplit()
    private var dividerLink: CADisplayLink?
    private var needsManualDraw: Bool { isPaused && dividerLink == nil }
    private weak var player: Player?
    private var stageGPU: MetalStage?
    private var song: Song?
    private var clock: Playhead?
    private var position = 0.0
    private var settings = Settings()
    private var background: LiveVideo?
    private var videoFade: VideoFade?
    private var cached = [SystemKey: MetalStage.Page]()
    private var pending = [SystemKey: Task<Void, Never>]()
    private var requested: SystemKey?
    private var previous: MetalStage.Page?
    private let engraver: any ScoreRendering = Engraver()
    private let stats = ProcessInfo.processInfo.environment["CASCANTO_FRAME_STATS"] == nil ? nil : PresentationStats()

    func configure(_ player: Player) {
        self.player = player
        split.frame = bounds
        split.autoresizingMask = [.width, .height]
        split.write = { [weak player] in player?.settings.divider = $0 }
        split.startFrames = { [weak self] in self?.startDividerFrames() }
        addSubview(split)
        colorPixelFormat = .bgra8Unorm
        isPaused = true
        enableSetNeedsDisplay = false
        autoResizeDrawable = true
        delegate = self
        do {
            guard let device else { throw GPUError(message: "\(CascantoApp.name) requires Metal.") }
            stageGPU = try MetalStage(device: device)
        } catch { Task { player.message = error.localizedDescription } }
    }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        NotificationCenter.default.removeObserver(self, name: NSWindow.didChangeScreenNotification, object: nil)
        if let window {
            NotificationCenter.default.addObserver(
                self, selector: #selector(refreshRate), name: NSWindow.didChangeScreenNotification, object: window)
            refreshRate()
        }
    }
    @objc private func refreshRate() {
        let hz = window?.screen?.maximumFramesPerSecond ?? 60
        preferredFramesPerSecond = hz > 0 ? hz : 60
        if needsManualDraw { draw() }
    }
    // MTKView's usual refresh loop can stop during NSSplitView's mouse tracking.
    // Keep one clock for the whole drag, including motion after the spring settles.
    private func startDividerFrames() {
        guard dividerLink == nil else { return }
        isPaused = true
        let link = displayLink(target: self, selector: #selector(dividerFrame))
        dividerLink = link
        link.add(to: .main, forMode: .common)
    }
    @objc private func dividerFrame(_ link: CADisplayLink) {
        split.advanceSnap(at: link.targetTimestamp)
        if !split.tracking && !split.animating {
            link.invalidate()
            dividerLink = nil
            isPaused = clock == nil
        }
        draw()
    }
    func shutdown() {
        dividerLink?.invalidate()
        dividerLink = nil
        isPaused = true
        delegate = nil
        background = nil
        clearPages()
    }
    private func clearPages() {
        for task in pending.values { task.cancel() }
        pending.removeAll()
        cached.removeAll()
        requested = nil
        previous = nil
    }
    func update(song: Song, clock: Playhead?, position: Double, settings: Settings, videoFade: VideoFade?) {
        self.song = song
        self.clock = clock
        self.position = position
        self.videoFade = videoFade
        if settings.backgroundVideo?.source != self.settings.backgroundVideo?.source {
            if let source = settings.backgroundVideo?.source, let device {
                background = LiveVideo(source: source, device: device)
            } else {
                background = nil
            }
        }
        self.settings = settings
        split.blendsPanes = settings.scoreStyle == .nocturne
        split.position(settings.divider)
        guard dividerLink == nil else { return }
        if clock != nil { isPaused = false }
        if isPaused { draw() }
    }
    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
        if needsManualDraw { Task { [weak self] in self?.draw() } }
    }
    private func fetch(_ key: SystemKey, _ song: Song, priority: TaskPriority) {
        guard key.first < song.measures.count, cached[key] == nil, pending[key] == nil else { return }
        let task = Task.detached(priority: priority) { [engraver] in try engraver.render(song: song, key: key) }
        pending[key] = Task { [weak self] in
            do {
                let page = try await withTaskCancellationHandler {
                    try await task.value
                } onCancel: {
                    task.cancel()
                }
                guard let self, !Task.isCancelled else { return }
                self.cached[key] = try self.stageGPU?.upload(page)
                self.pending[key] = nil
                if self.needsManualDraw && self.requested == key { self.draw() }
            } catch {
                if !Task.isCancelled {
                    self?.pending[key] = nil
                    self?.player?.message = error.localizedDescription
                }
            }
        }
    }
    private func page(_ key: SystemKey?, _ song: Song) -> MetalStage.Page? {
        guard let key else {
            if requested != nil { clearPages() }
            return nil
        }
        if requested != key {
            requested = key
            let next = key.next()
            for (k, job) in pending where k != key && k != next {
                job.cancel()
                pending[k] = nil
            }
            cached = cached.filter { $0.key == key || $0.key == next }
            fetch(key, song, priority: .userInitiated)
            fetch(next, song, priority: .utility)
        }
        if let hit = cached[key] {
            previous = hit
            return hit
        }
        if previous?.image.key.id == key.id { return previous }
        return nil
    }
    func draw(in view: MTKView) {
        guard let song, let stageGPU, drawableSize.width >= 32, drawableSize.height >= 32, window != nil else { return }
        let now = CACurrentMediaTime()
        let songTime = clock?.seconds(at: now) ?? position
        // The out point is exclusive. Holding it should show the final encoded frame.
        let time = min(player?.clip?.lastFrameTime ?? song.duration, songTime)
        let stage = Stage(
            width: Int(drawableSize.width), height: Int(drawableSize.height), divider: split.displayedFraction)
        // Frame scales the page to each intermediate height without re-engraving it.
        let layout = Stage(width: stage.width, height: stage.height, divider: split.pageFraction)
        let key = layout.key(
            song: song, tick: Int(song.map.tick(time)), options: settings.score, style: settings.scoreStyle)
        let image = page(key, song)
        let fade = videoFade ?? (songTime >= song.duration ? player?.endingVideoFade(at: now, songTime: songTime) : nil)
        let opacity = fade?.opacity(at: now) ?? 1
        let fading = fade != nil && opacity > 0
        var video: VideoFrame?
        if opacity > 0, let options = settings.backgroundVideo {
            let videoTime = fade.map { song.duration + (now - $0.start) * settings.rate } ?? time
            video = background?.frame(
                at: videoTime, options: options, playing: clock != nil || fading,
                fadingFrom: fading ? song.duration : nil
            ) { [weak self] error in
                guard let self else { return }
                if let error {
                    self.player?.message = "Couldn’t load the background video. \(error.localizedDescription) "
                        + "Choose a replacement or remove it in Score."
                }
                if self.needsManualDraw { self.draw() }
            }
        }
        guard let pass = currentRenderPassDescriptor, let drawable = currentDrawable else { return }
        pass.colorAttachments[0].loadAction = .dontCare
        if let stats, let clock {
            let rate = preferredFramesPerSecond
            drawable.addPresentedHandler { drawable in
                stats.record(time: drawable.presentedTime, epoch: clock.hostTime, rate: rate)
            }
        }
        let command = stageGPU.draw(
            stage: stage, song: song, time: time, settings: settings, page: image, pass: pass, drawable: drawable,
            sample: PlaybackSample(now: now, clock: clock), video: video, videoOpacity: opacity)
        // Submit the first clear frame before putting the display link to sleep.
        if command != nil && clock == nil && dividerLink == nil { isPaused = !stageGPU.animating && !fading }
    }
}

/// Opt-in instrumentation. Callbacks can arrive on a Metal worker queue.
private final class PresentationStats: Sendable {
    struct Period: Sendable {
        var epoch = 0.0, start = 0.0, previous = 0.0, longest = 0.0, count = 0
    }
    private let period = OSAllocatedUnfairLock(initialState: Period())
    func record(time: Double, epoch: Double, rate: Int) {
        guard time > 0 else { return }
        period.withLock { p in
            guard time > p.previous else { return }
            if p.epoch != epoch {
                p = Period(epoch: epoch, start: time, previous: time)
                return
            }
            p.count += 1
            p.longest = max(p.longest, time - p.previous)
            p.previous = time
            if time - p.start >= 2 {
                print(
                    String(
                        format: "Metal presented %.2f FPS, longest interval %.2f ms, target %d Hz",
                        Double(p.count) / (time - p.start), p.longest * 1000, rate))
                p = Period(epoch: epoch, start: time, previous: time)
            }
        }
    }
}
