import Foundation
import UniformTypeIdentifiers
import ZIPFoundation

struct SongFile: Codable, Identifiable, Equatable, Sendable {
    enum Format: String, Codable, Sendable {
        case musicxml, mxl, mscx, mscz
    }

    private static let extensions = ["mid", "midi", "musicxml", "xml", "mxl", "mscz", "mscx"]
    static var types: [UTType] { extensions.compactMap { UTType(filenameExtension: $0) } }
    static func recognizes(_ url: URL) -> Bool { extensions.contains(url.pathExtension.lowercased()) }

    var id = UUID()
    let name: String
    let data: Data
    // MIDI projects written before score import have no format field.
    let format: Format?
    var edits: NoteEdits?
    // The same port and channel can occur in several independent editor rows.
    var mutedLines: Set<Int>?
    var lineNames: [Int: String]?

    func applyingChanges(to source: Song, since previous: SongFile? = nil) throws -> Song {
        var song = source
        if edits != previous?.edits { song = try source.applying(edits) }
        song.mutedLines = mutedLines ?? []
        return song
    }

    init(name: String, data: Data, format: Format? = nil) {
        self.name = name
        self.data = data
        self.format = format
    }

    init(url: URL) throws {
        let ext = url.pathExtension.lowercased()
        self.init(
            name: url.deletingPathExtension().lastPathComponent, data: try Data(contentsOf: url),
            format: ext == "xml" ? .musicxml : Format(rawValue: ext))
        guard hasValidHeader else {
            if format == nil { throw MIDIError.invalid }
            throw ScoreError.invalid
        }
    }

    var hasValidHeader: Bool {
        switch format {
        case nil: return data.starts(with: "MThd".utf8)
        case .mscz, .mxl: return data.starts(with: [0x50, 0x4b, 3, 4])
        case .mscx, .musicxml:
            return data.starts(with: [0xff, 0xfe]) || data.starts(with: [0xfe, 0xff])
                || data.prefix(4096).drop(while: { [9, 10, 13, 32, 0xef, 0xbb, 0xbf].contains($0) }).first == 60
        }
    }
}

enum ScoreError: LocalizedError {
    case invalid, archive, limit
    var errorDescription: String? {
        switch self {
        case .invalid: "Can’t read the score. Choose a MusicXML or MuseScore file with measures and staves."
        case .archive: "The score archive is damaged or missing its main score."
        case .limit: "This score is too large or complex to open."
        }
    }
}

struct SongDecoder: SongDecoding {
    func decode(_ file: SongFile) throws -> Song {
        try Task.checkCancellation()
        guard let format = file.format else { return try StandardMIDI().decode(file) }
        return try file.applyingChanges(to: decodeSource(file, format: format))
    }

    private func decodeSource(_ file: SongFile, format: SongFile.Format) throws -> Song {
        let xml: Data
        switch format {
        case .mscz, .mxl:
            do { xml = try unpack(file.data, museScore: format == .mscz) } catch let error as ScoreError {
                throw error
            } catch {
                try Task.checkCancellation()
                throw ScoreError.archive
            }
        case .musicxml, .mscx: xml = file.data
        }
        let root = try Element.parse(xml)
        switch format {
        case .mxl, .musicxml: return try MusicXML.decode(root, id: file.id)
        case .mscz, .mscx:
            let legacy = file.edits.map { $0.scoreVersion == nil } ?? false
            return try MuseScore.decode(root, id: file.id, legacyAttacks: legacy)
        }
    }

    // Only read the manifest and its score into memory. Never extract archive
    // paths to disk or follow links to embedded media or external files.
    private func unpack(_ bytes: Data, museScore: Bool) throws -> Data {
        let archive = try Archive(data: bytes, accessMode: .read)
        func read(_ entry: Entry, limit: Int) throws -> Data {
            guard entry.type == .file, entry.uncompressedSize <= limit else { throw ScoreError.limit }
            var buffer = Data()
            let crc = try archive.extract(entry) { chunk in
                try Task.checkCancellation()
                guard buffer.count + chunk.count <= limit else { throw ScoreError.limit }
                buffer.append(chunk)
            }
            guard buffer.count == entry.uncompressedSize, crc == entry.checksum else { throw ScoreError.archive }
            return buffer
        }
        let entry: Entry?
        if let manifest = archive["META-INF/container.xml"] {
            let container = try Element.parse(read(manifest, limit: 1 << 20))
            let paths = container["rootfiles"]?.all("rootfile").compactMap { $0.attributes["full-path"] } ?? []
            // MuseScore also lists styles, thumbnails and mixer settings.
            guard let path = paths.first(where: { !museScore || $0.lowercased().hasSuffix(".mscx") })
            else { throw ScoreError.archive }
            entry = archive[path]
        } else {
            entry = archive.first {
                let name = $0.path.lowercased()
                return !name.contains("/")
                    && (museScore
                        ? name.hasSuffix(".mscx")
                        : name.hasSuffix(".musicxml") || name.hasSuffix(".xml"))
            }
        }
        guard let entry else { throw ScoreError.archive }
        return try read(entry, limit: Element.limit)
    }
}

/// A bounded, namespace-aware tree shared by both score readers. Ignore DTDs
/// (common in MusicXML exports) and never fetch external entities.
final class Element {
    static let limit = 64 << 20
    let name: String
    let attributes: [String: String]
    private(set) var children = [Element]()
    private var content = ""
    var text: String { content.trimmingCharacters(in: .whitespacesAndNewlines) }
    var integer: Int? { Int(text) }
    var number: Double? { Double(text).flatMap { $0.isFinite ? $0 : nil } }

    init(_ name: String, _ attributes: [String: String] = [:]) {
        self.name = name
        self.attributes = attributes
    }
    subscript(_ name: String) -> Element? { children.first { $0.name == name } }
    func all(_ name: String) -> [Element] { children.filter { $0.name == name } }

    static func parse(_ data: Data) throws -> Element {
        guard data.count <= limit else { throw ScoreError.limit }
        let parser = XMLParser(data: data)
        let reader = Reader()
        parser.delegate = reader
        parser.shouldProcessNamespaces = true
        parser.externalEntityResolvingPolicy = .never
        let ok = parser.parse()
        try Task.checkCancellation()
        if reader.exceeded { throw ScoreError.limit }
        guard ok, parser.parserError == nil, reader.stack.count == 1,
            let root = reader.stack.first?.children.first
        else { throw ScoreError.invalid }
        return root
    }

    private final class Reader: NSObject, XMLParserDelegate {
        var stack = [Element("document")]
        var count = 0, bytes = 0
        var exceeded = false

        func parser(
            _ parser: XMLParser, didStartElement name: String, namespaceURI: String?,
            qualifiedName: String?, attributes: [String: String]
        ) {
            count += 1
            guard stack.count < 128, count <= 2_000_000, !Task.isCancelled else {
                exceeded = true
                parser.abortParsing()
                return
            }
            if name == "br" { stack.last?.content.append("\n") }
            let node = Element(name, attributes)
            stack.last?.children.append(node)
            stack.append(node)
        }
        func parser(_ parser: XMLParser, foundCharacters string: String) {
            bytes += string.utf8.count
            guard bytes <= Element.limit else {
                exceeded = true
                parser.abortParsing()
                return
            }
            if !string.allSatisfy(\.isWhitespace) { stack.last?.content.append(string) }
        }
        func parser(_ parser: XMLParser, foundCDATA data: Data) {
            self.parser(parser, foundCharacters: String(decoding: data, as: UTF8.self))
        }
        func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
            if stack.count > 1 { stack.removeLast() }
        }
        func parser(_ parser: XMLParser, foundInternalEntityDeclarationWithName name: String, value: String?) {
            parser.abortParsing()
        }
    }
}
