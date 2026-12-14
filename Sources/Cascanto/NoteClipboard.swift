import AppKit

/// A copied passage begins at its first attack. Only the destination supplies
/// the track, channel and identities. Relative timing is independent of Snap.
struct NoteClip: Codable {
    private struct Event: Codable {
        let start, end, pitch: Int
        let velocity: UInt8
    }

    private let ppq: Int
    private let events: [Event]

    init(_ notes: [Note], ppq: Int) {
        self.ppq = ppq
        let origin = notes.first?.tick ?? 0
        events = notes.map {
            Event(start: $0.tick - origin, end: $0.off - origin, pitch: $0.pitch, velocity: $0.velocity)
        }
    }

    enum PasteError: LocalizedError {
        case invalid, beyondScore
        var errorDescription: String? {
            switch self {
            case .invalid: "The copied notes couldn’t be read."
            case .beyondScore: "The notes don’t fit before the end of the score. Choose an earlier position."
            }
        }
    }

    func notes(at tick: Int, in song: Song, lane: EditorTrack, firstID: Int) throws -> [Note] {
        guard (1...32767).contains(ppq), !events.isEmpty, events.first?.start == 0,
            firstID < 0, firstID > Int.min + events.count, tick >= 0, tick <= Int.max / 1024
        else { throw PasteError.invalid }
        func scaled(_ offset: Int) -> Int {
            // Convert the endpoints together so adjacent notes stay adjacent.
            ppq == song.ppq ? offset : Int((Double(offset) * Double(song.ppq) / Double(ppq)).rounded())
        }
        return try events.enumerated().map { index, event in
            guard event.start >= 0, event.end > event.start, event.end <= Int.max / 65536,
                (0...127).contains(event.pitch), (1...127).contains(event.velocity)
            else { throw PasteError.invalid }
            let start = tick + scaled(event.start)
            let end = max(start + 1, tick + scaled(event.end))
            if let limit = song.editEnd, end > limit { throw PasteError.beyondScore }
            guard end <= Int.max / 1024 else { throw PasteError.invalid }
            return Note(
                tick: start, off: end, pitch: event.pitch, track: lane.track, channel: lane.channel,
                velocity: event.velocity, id: firstID - index, port: lane.port)
        }
    }
}

@MainActor struct NoteClipboard {
    private static let type = NSPasteboard.PasteboardType("org.cascanto.midi-notes")
    let pasteboard: NSPasteboard

    var canPaste: Bool { pasteboard.availableType(from: [Self.type]) != nil }

    func write(_ clip: NoteClip) -> Bool {
        guard let data = try? PropertyListEncoder().encode(clip) else { return false }
        pasteboard.clearContents()
        return pasteboard.setData(data, forType: Self.type)
    }

    func read() throws -> NoteClip {
        guard let data = pasteboard.data(forType: Self.type),
            let clip = try? PropertyListDecoder().decode(NoteClip.self, from: data)
        else { throw NoteClip.PasteError.invalid }
        return clip
    }
}
