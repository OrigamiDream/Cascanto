import CSfizz
import CryptoKit
import Foundation

struct SFZError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

/// sfizz expands macros and includes and reports each block to the importer.
/// Cascanto only relocates assets. Playback semantics belong to the library.
final class SFZSource {
    private struct Token {
        let name: String
        let value: String?
    }

    private let root: URL
    private var tokens = [Token]()

    init(_ url: URL) throws {
        root = url.resolvingSymlinksInPath()
        let info = try root.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard info.isRegularFile == true, (info.fileSize ?? 0) <= 32 * 1024 * 1024 else {
            throw SFZError("Invalid SFZ file.")
        }
        let text = try String(contentsOf: root, encoding: .utf8)
        if !parse(text) {
            // Try recovery only for rejected maps. Always let sfizz parse
            // valid maps, including macros and embedded samples, unchanged.
            let recovered = try recover(text)
            guard recovered != text, parse(recovered) else {
                throw SFZError("Couldn’t read the regions or includes in “\(root.lastPathComponent)”.")
            }
        }
        guard tokens.contains(where: { $0.name == "region" && $0.value == nil }) else {
            throw SFZError("No regions in “\(root.lastPathComponent)”.")
        }
    }

    private func parse(_ text: String) -> Bool {
        tokens.removeAll()
        let context = Unmanaged.passUnretained(self).toOpaque()
        return cascanto_sfz_parse(root.path, text, context) { context, name, value in
            let source = Unmanaged<SFZSource>.fromOpaque(context!).takeUnretainedValue()
            source.tokens.append(Token(name: String(cString: name!), value: value.map { String(cString: $0) }))
        }
    }

    private func recover(_ source: String) throws -> String {
        // A bare line of prose is not an opcode, header or directive.
        // Never discard a line that could be part of an embedded sample.
        var text = source
        if !source.contains("base64data") {
            text = text.replacingOccurrences(
                of: #"(?m)^[ \t]*\p{L}[\p{L}\p{N}_ \t-]*\r?$"#, with: "", options: .regularExpression)
        }
        guard text.contains("#include") else { return text }
        // Resolve a missing bare include only when exactly one child
        // directory contains that filename. Never guess between matches.
        let folder = root.deletingLastPathComponent()
        let manager = FileManager.default
        let includes = try NSRegularExpression(pattern: #"(?m)^[ \t]*#include[ \t]+"([^"/\\$]+)""#)
        let matches = includes.matches(in: text, range: NSRange(text.startIndex..., in: text))
        let names = Set(matches.compactMap { Range($0.range(at: 1), in: text).map { String(text[$0]) } })
            .filter { !manager.fileExists(atPath: folder.appending(component: $0).path) }
        guard !names.isEmpty else { return text }
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey]
        let folders = try manager.contentsOfDirectory(at: folder, includingPropertiesForKeys: Array(keys)).filter {
            let info = try? $0.resourceValues(forKeys: keys)
            return info?.isDirectory == true && info?.isSymbolicLink == false
                && $0.lastPathComponent.rangeOfCharacter(from: CharacterSet(charactersIn: "\"\\$\n\r")) == nil
        }
        var replacements = [String: String]()
        for name in names {
            try Task.checkCancellation()
            let candidates = folders.filter {
                let file = $0.appending(component: name)
                let info = try? file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
                return info?.isRegularFile == true && info?.isSymbolicLink == false
            }
            if candidates.count == 1 { replacements[name] = candidates[0].lastPathComponent + "/" + name }
        }
        for match in matches.reversed() {
            if let range = Range(match.range(at: 1), in: text), let path = replacements[String(text[range])] {
                text.replaceSubrange(range, with: path)
            }
        }
        return text
    }

    func libraryCopy(in directory: URL) throws -> Data {
        let manager = FileManager.default
        let assets = directory.appending(component: "SFZ Assets", directoryHint: .isDirectory)
        var paths = [String: String]()
        var created = [URL]()
        var complete = false
        defer {
            if !complete { for url in created { try? manager.removeItem(at: url) } }
        }

        func store(_ path: String) throws -> String {
            if let stored = paths[path] { return stored }
            try Task.checkCancellation()
            let url = URL(fileURLWithPath: path, relativeTo: root.deletingLastPathComponent())
                .standardizedFileURL.resolvingSymlinksInPath()
            guard !path.isEmpty, (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true else {
                throw SFZError("Missing SFZ sample “\(path)”.")
            }
            let data = try Data(contentsOf: url, options: .mappedIfSafe)
            let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            let file = assets.appending(component: "\(digest).\(url.pathExtension.lowercased())")
            if !manager.fileExists(atPath: file.path) {
                try manager.createDirectory(at: assets, withIntermediateDirectories: true)
                try data.write(to: file, options: .atomic)
                created.append(file)
            }
            let stored = "SFZ Assets/" + file.lastPathComponent
            paths[path] = stored
            return stored
        }

        let text = try expandedText { path in
            // Only split a missing sample path at a glued-on opcode if a
            // unique real file establishes the boundary. Literal paths win.
            guard path.contains("=") else { return try store(path) }
            let url = URL(fileURLWithPath: path, relativeTo: root.deletingLastPathComponent())
            guard !manager.fileExists(atPath: url.path) else { return try store(path) }
            let name = url.lastPathComponent
            let files = try manager.contentsOfDirectory(atPath: url.deletingLastPathComponent().path)
            let matches = files.filter { file in
                guard name.hasPrefix(file),
                    name.dropFirst(file.count).wholeMatch(of: /[a-zA-Z_][a-zA-Z0-9_]*=.+/) != nil
                else { return false }
                let candidate = url.deletingLastPathComponent().appending(component: file)
                return (try? candidate.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true
            }
            guard matches.count == 1 else { return try store(path) }
            let opcode = name.dropFirst(matches[0].count)
            return try store(String(path.dropLast(opcode.count))) + " " + opcode
        }
        let destination = directory.appending(component: root.lastPathComponent)
        _ = try SFZSampler(file: destination, text: text)
        complete = true
        return Data(text.utf8)
    }

    // Earlier library copies stored shared #include files. Compare the
    // expanded maps before assigning a duplicate preset a numbered name.
    static func equivalent(_ url: URL, to map: Data) -> Bool {
        guard let previous = try? SFZSource(url) else { return false }
        return map.elementsEqual(previous.expandedText { $0 }.utf8)
    }

    private func expandedText(relocate: (String) throws -> String) rethrows -> String {
        var embedded = Set<String>()
        var inSample = false
        for token in tokens {
            if token.value == nil { inSample = token.name == "sample" }
            if inSample, token.name == "name", let name = token.value { embedded.insert(name) }
        }
        var text = ""
        var prefix = ""
        for token in tokens {
            guard var value = token.value else {
                text += "\n<\(token.name)>"
                continue
            }
            switch token.name {
            case "default_path":
                prefix = value
                continue
            case "sample" where !value.hasPrefix("*") && !embedded.contains(value):
                let path = (prefix + value.trimmingCharacters(in: CharacterSet(charactersIn: "\"")))
                    .replacingOccurrences(of: "\\", with: "/")
                value = try relocate(path)
            default: break
            }
            text += " \(token.name)=\(value)"
        }
        return text + "\n"
    }
}
