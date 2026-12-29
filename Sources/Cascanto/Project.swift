import Foundation

enum Assets {
    #if SWIFT_PACKAGE
        private static let bundle = Bundle.module
    #else
        private static let bundle = Bundle.main
    #endif
    static let root: URL = {
        let base = bundle.resourceURL!
        // In a flat SwiftPM bundle the copied Resources directory is already
        // the resource root. Xcode and Swift Build nest it under Contents/Resources.
        let nested = base.appendingPathComponent("Resources", isDirectory: true)
        return FileManager.default.fileExists(atPath: nested.path) ? nested : base
    }()
}

enum RollStyle: String, Codable, CaseIterable {
    case crystal = "Amethyst"
    case duet = "Duet"
    case tracks = "Tracks"
    case frost = "Glacier"
}
enum ScoreStyle: String, Codable, CaseIterable, Sendable {
    case paper = "Paper"
    case nocturne = "Nocturne"
}

/// Immutable snapshots are shared by the player, undo history and in-flight exports.
struct EmbeddedVideo: Codable, Equatable, Sendable {
    let name: String
    let data: Data

    var valid: Bool {
        !data.isEmpty && !name.isEmpty && name != "." && name != ".."
            && !name.contains("/") && !name.contains("\0")
    }
}

extension EmbeddedVideo {
    init(contentsOf file: URL) throws {
        guard file.isFileURL, try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
            throw VideoError(message: "Choose a movie file.")
        }
        // Don't memory-map the user's original. Later edits must not affect this snapshot.
        self.init(name: file.lastPathComponent, data: try Data(contentsOf: file))
        guard valid else { throw VideoError(message: "Choose a nonempty movie file.") }
    }
}

struct BackgroundVideo: Codable, Equatable, Sendable {
    enum Sizing: String, Codable, CaseIterable, Sendable {
        case fill = "Fill"
        case fit = "Fit"
    }

    enum Source: Equatable, Sendable {
        case linked(URL)
        case embedded(EmbeddedVideo)

        var name: String {
            switch self {
            case .linked(let file): file.lastPathComponent
            case .embedded(let movie): movie.name
            }
        }
    }

    static let offsets = -86400.0...86400.0
    // Only older projects use the file key. Never save a source URL alongside a movie.
    private(set) var file: URL?
    private(set) var embedded: EmbeddedVideo?
    var source: Source? {
        if let embedded { return .embedded(embedded) }
        return file.map(Source.linked)
    }

    mutating func embed(_ movie: EmbeddedVideo) {
        file = nil
        embedded = movie
    }

    var opacity = 0.5
    var offset = 0.0
    var sizing = Sizing.fill
    var loop = false
    // Older Nocturne projects have no blur value and should stay sharp.
    private(set) var gaussianBlur: Double?
    var blur: Double {
        get { gaussianBlur ?? 0 }
        set { gaussianBlur = newValue == 0 ? nil : newValue }
    }

    func time(at songTime: Double, duration: Double, fadingFrom songEnd: Double? = nil) -> Double? {
        let time = songTime + offset
        guard time >= 0, duration > 0 else { return nil }
        if loop { return time.truncatingRemainder(dividingBy: duration) }
        // Hold the final frame if the clip runs out during the fade, without
        // bringing back a video that already ended before the song.
        if let songEnd, songEnd + offset <= duration, time >= duration { return duration.nextDown }
        return time < duration ? time : nil
    }

    var valid: Bool {
        (0...1).contains(opacity) && (0...1).contains(blur) && Self.offsets.contains(offset)
            && (embedded.map { file == nil && $0.valid } ?? true)
            && (file.map { $0.isFileURL && ($0.host()?.isEmpty ?? true) && $0.path.hasPrefix("/") } ?? true)
    }
}

struct NocturneOptions: Codable, Equatable, Sendable {
    var cursor = Tint(0.8, 0.86, 1)
    var highlight = Tint(1, 0.44, 0.33)
    var blur = 0.6
    var rollOpacity = 0.16
    var video = BackgroundVideo()
}

enum KeyRange: String, Codable, CaseIterable {
    case automatic = "Automatic"
    case piano = "88 keys"
    case fit = "Fit song"
    case full = "128 keys"
}
struct ScoreOptions: Codable, Hashable, Sendable {
    var bars = 6
    // The rightmost measure previews the start of the following system.
    var pageStride: Int { max(1, bars - 1) }
    var grid = 0
    var skipLead = false
    var splitPitch = 60
    var annotate = true
    var keySignatures: Bool?
    var useKeySignatures: Bool {
        get { keySignatures ?? false }
        set { keySignatures = newValue }
    }
}
enum PianoBank: String, Codable, CaseIterable, Sendable {
    case jv1080
    case system

    var name: String {
        switch self {
        case .jv1080: "JV1080 Nice Piano"
        case .system: "System Sound Bank"
        }
    }

    var url: URL {
        switch self {
        case .jv1080: Assets.root.appendingPathComponent("SoundFonts/JV1080_Nice_Piano_m.sf2")
        case .system:
            URL(fileURLWithPath: "/System/Library/Components/CoreAudio.component/Contents/Resources/gs_instruments.dls")
        }
    }

    var programs: [String]? {
        switch self {
        case .jv1080: ["Nice Piano", "Right Piano", "Dark Piano", "Darker Piano", "Filtered Piano", "Chorus NP"]
        case .system: nil
        }
    }
}

enum BankChoice: Hashable {
    case builtIn(PianoBank)
    case file(URL)
}

enum InstrumentMode: String, Codable, CaseIterable, Sendable {
    case automatic, generalMIDI, single

    var name: String {
        switch self {
        case .automatic: "Automatic"
        case .generalMIDI: "General MIDI"
        case .single: "Single instrument"
        }
    }
}

struct Settings: Codable, Equatable, Sendable {
    var score = ScoreOptions()
    // Nocturne's lower margin is reflected in the engraved page height.
    private var scorePreset: ScoreStyle?
    var scoreStyle: ScoreStyle {
        get { scorePreset ?? .paper }
        set { scorePreset = newValue == .paper ? nil : newValue }
    }
    private var night: NocturneOptions?
    var nocturne: NocturneOptions {
        get { night ?? NocturneOptions() }
        set { night = newValue }
    }
    var backgroundVideo: BackgroundVideo? {
        guard scoreStyle == .nocturne, let video = night?.video, video.source != nil, video.opacity > 0
        else { return nil }
        return video
    }
    var divider = 0.52
    var performanceLabel: String {
        switch divider {
        case 0: "Piano roll"
        case 1: "Score"
        default: "Score and piano roll"
        }
    }
    var rate = 1.0
    var fallTime = 1.65
    var volume = 0.65
    var velocity = 1.0
    var style = RollStyle.crystal
    var look = Appearance()
    var highlight = Tint(0.97, 0.08, 0.12)
    var cursor = Tint(0.09, 0.075, 0.16)
    var keys = KeyRange.automatic
    var glow = 0.8
    var trails = true
    var beats = false
    var repeatSong = false
    var showSummary = true
    // Projects created before channel playback always used a single instrument.
    private var instrumentMode: InstrumentMode? = .automatic
    var instruments: InstrumentMode {
        get { instrumentMode ?? .single }
        set { instrumentMode = newValue }
    }
    func usesGeneralMIDI(for song: Song?) -> Bool {
        if instruments != .automatic { return instruments == .generalMIDI }
        guard let song else { return false }
        return song.usesEnsemble || song.midiChannels.contains { overrides?[$0] != nil }
    }
    // Missing in older projects. An empty selection follows the file's MIDI program changes.
    private var overrides: [Int: SoundFontProgram.ID]?
    var channelPrograms: [Int: SoundFontProgram.ID] {
        get { overrides ?? [:] }
        set { overrides = newValue.isEmpty ? nil : newValue }
    }
    // Synthesized Codable decodes the absent identifier in 1.0 projects as
    // nil. Those documents keep the system bank or their existing file URL.
    private var builtInBank: PianoBank? = .jv1080
    private var fallbackSoundFonts: [URL]?
    var soundFont: URL? {
        didSet {
            builtInBank = nil
            fallbackSoundFonts = nil
            preset = 0
            overrides = nil
        }
    }
    var preset = 0

    // Keep the original single-file key for old projects and defaults.
    // Reordering preserves the selected MIDI programs across banks.
    var soundFontPriority: [URL] {
        get { soundFont.map { [$0] + (fallbackSoundFonts ?? []) } ?? [] }
        set {
            var seen = Set<URL>()
            let files = newValue.filter { seen.insert($0.standardizedFileURL).inserted }
            guard files != soundFontPriority else { return }
            guard let first = files.first else {
                selectBank(.system)
                return
            }
            if soundFont != first {
                let previous = overrides
                let program = soundFont == nil ? 0 : preset
                soundFont = first
                overrides = previous
                preset = program
            }
            fallbackSoundFonts = files.count > 1 ? Array(files.dropFirst()) : nil
            if files.count == 1 && first.pathExtension.lowercased() == "sfz" { preset = 0 }
        }
    }

    mutating func moveSoundFont(_ file: URL, to destination: Int) {
        var files = soundFontPriority
        guard let source = files.firstIndex(of: file), files.indices.contains(destination), source != destination else {
            return
        }
        files.remove(at: source)
        files.insert(file, at: destination)
        soundFontPriority = files
    }

    var selectedBank: PianoBank? { soundFont == nil ? builtInBank ?? .system : nil }
    var resolvedSoundFont: URL { soundFont ?? (builtInBank ?? .system).url }
    var bankName: String { soundFont?.lastPathComponent ?? (builtInBank ?? .system).name }

    var bankChoice: BankChoice {
        get {
            if let selectedBank { return .builtIn(selectedBank) }
            return .file(resolvedSoundFont.standardizedFileURL)
        }
        set {
            guard newValue != bankChoice else { return }
            switch newValue {
            case .builtIn(let bank): selectBank(bank)
            case .file(let url): soundFont = url
            }
        }
    }

    // Automatic keeps the bundled piano for solo pieces and uses the system bank for ensembles.
    func playbackBank(for song: Song?) -> BankChoice {
        usesGeneralMIDI(for: song) && soundFont == nil ? .builtIn(.system) : bankChoice
    }

    mutating func selectBank(_ bank: PianoBank) {
        soundFont = nil
        builtInBank = bank
    }

    mutating func chooseStyle(_ style: RollStyle) {
        self.style = style
        look = .preset(style)
        glow = style == .duet ? 0.1 : 0.8
        beats = style == .duet
        trails = style != .duet
    }

    func validate() throws {
        guard (2...8).contains(score.bars), [0, 16, 32, 64, 128, 256].contains(score.grid),
            (36...84).contains(score.splitPitch), (0...1).contains(divider),
            (0.25...2).contains(rate), (0.35...8).contains(fallTime),
            (0...1).contains(volume), (0.1...2).contains(velocity),
            (0...1).contains(glow), (0...127).contains(preset),
            selectedBank?.programs?.indices.contains(preset) != false,
            (0.40...1).contains(look.barWidth), (0.35...1).contains(look.rounding),
            look.palette.count == 8, look.palette.allSatisfy(\.valid),
            [look.fill, look.edge, look.flare, look.background, highlight, cursor].allSatisfy(\.valid),
            (0...4).contains(look.edgeWidth), (0.1...1.5).contains(look.trailLength),
            (0.10...0.45).contains(look.keyHeight),
            nocturne.cursor.valid, nocturne.highlight.valid, (0...1).contains(nocturne.blur),
            (0...1).contains(nocturne.rollOpacity), nocturne.video.valid,
            soundFont?.isFileURL != false,
            fallbackSoundFonts.map({ files in
                soundFont != nil && !files.isEmpty && files.allSatisfy(SoundFontLibrary.recognizes)
                    && Set(soundFontPriority.map(\.standardizedFileURL)).count == files.count + 1
            }) ?? true,
            channelPrograms.allSatisfy({ channel, id in
                soundFont != nil && (0..<MIDIRoute.count).contains(channel)
                    && MIDIRoute.percussion(channel) == id.percussion
                    && id.msb < 128 && id.lsb < 128 && id.program < 128
            })
        else { throw CocoaError(.fileReadCorruptFile) }
    }
}

/// Keep the original bytes so projects can be moved without their source files.
struct Project: Codable, Sendable {
    static func name(for url: URL) -> String { url.deletingPathExtension().lastPathComponent }

    static func recognizes(_ url: URL) -> Bool {
        ["cascanto", "miditrail"].contains(url.pathExtension.lowercased())
    }

    var version = 1
    var files: [SongFile] = []
    var selected = 0
    var settings = Settings()

    // Older builds would discard unknown project data on autosave.
    private var requiredVersion: Int {
        if files.contains(where: { $0.mutedLines?.isEmpty == false || $0.lineNames?.isEmpty == false }) { return 4 }
        if settings.soundFontPriority.count > 1 { return 3 }
        return settings.nocturne.video.embedded == nil ? 1 : 2
    }

    func encoded() throws -> Data {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        var saved = self
        if (1...4).contains(version) { saved.version = requiredVersion }
        return try encoder.encode(saved)
    }
    static func read(_ data: Data) throws -> Self {
        let project = try PropertyListDecoder().decode(Self.self, from: data)
        guard project.version == project.requiredVersion, Set(project.files.map(\.id)).count == project.files.count,
            project.files.allSatisfy({ $0.hasValidHeader }),
            project.files.indices.contains(project.selected) || (project.files.isEmpty && project.selected == 0)
        else { throw CocoaError(.fileReadCorruptFile) }
        try project.settings.validate()
        return project
    }
}

struct Tint: Codable, Equatable, Sendable {
    var r: Float, g: Float, b: Float
    init(_ r: Float, _ g: Float, _ b: Float) {
        self.r = r
        self.g = g
        self.b = b
    }
    var vector: SIMD4<Float> { SIMD4(r, g, b, 1) }
    var valid: Bool { [r, g, b].allSatisfy { (0...1).contains($0) } }
}
struct Appearance: Codable, Equatable, Sendable {
    var fill = Tint(0.65, 0.27, 0.96)
    var edge = Tint(0.91, 0.61, 1)
    var flare = Tint(0.8, 0.35, 1)
    var background = Tint(0.018, 0.013, 0.036)
    var edgeWidth = 1.0
    var trailLength = 0.55
    var keyHeight = 0.20
    var facets = true
    var coloredEdges = false
    var barWidth = 0.82
    var rounding = 0.88
    var guides = true
    var palette = [
        Tint(0.50, 0.72, 1), Tint(0.99, 0.47, 0.69), Tint(0.33, 0.89, 0.84), Tint(0.96, 0.67, 0.28),
        Tint(0.74, 0.49, 1), Tint(0.78, 0.93, 0.44), Tint(1, 0.42, 0.34), Tint(0.32, 0.73, 0.98),
    ]

    static func preset(_ style: RollStyle) -> Self {
        var a = Self()
        switch style {
        case .crystal: break
        case .frost:
            a.fill = Tint(0.21, 0.72, 0.93)
            a.edge = Tint(1, 1, 1)
            a.flare = Tint(0.6, 0.94, 1)
            a.background = Tint(0.01, 0.042, 0.09)
        case .duet:
            a.fill = Tint(0.49, 0.69, 0.98)
            a.flare = Tint(0.69, 0.90, 0.42)
            a.edge = Tint(0.1, 0.13, 0.18)
            a.background = Tint(0.15, 0.16, 0.18)
            a.facets = false
            a.barWidth = 0.96
        case .tracks:
            a.background = Tint(0.025, 0.035, 0.065)
            a.coloredEdges = true
        }
        return a
    }
}
