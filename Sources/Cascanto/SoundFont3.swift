import CryptoKit
import Foundation
import Synchronization
import ogg
import vorbis

/// Apple's sampler can enumerate SF3 presets, but loading compressed samples can abort Core Audio.
/// Keep the original bank in the library and share a rebuildable SF2 between playback and export.
struct SoundFont3 {
    private static let cacheDirectory = URL.cachesDirectory.appending(
        path: "Cascanto/SoundFonts", directoryHint: .isDirectory)
    private static let conversion = Mutex(())
    private static let corrupt = CocoaError(.fileReadCorruptFile)
    private let samples: Data
    private let info: Data
    private let presets: Data
    private let headers: Range<Int>

    static func playableFile(_ url: URL, cache: URL = cacheDirectory) throws -> URL {
        // Check the required leading ifil tag too, in case a compressed bank was renamed .sf2.
        if url.pathExtension.lowercased() != "sf3" {
            let file = try FileHandle(forReadingFrom: url)
            defer { try? file.close() }
            guard let prefix = try file.read(upToCount: 36), prefix.count == 36,
                prefix[20..<28].elementsEqual("INFOifil".utf8), prefix[32] == 3
            else { return url }
        }
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        let key = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        let result = cache.appending(component: "\(key).sf2")
        if isComplete(result) { return result }
        return try conversion.withLock { _ in
            let manager = FileManager.default
            if isComplete(result) { return result }
            let bank = try SoundFont3(data)
            try manager.createDirectory(at: cache, withIntermediateDirectories: true)
            let temporary = cache.appending(component: ".\(UUID()).sf2")
            defer { try? manager.removeItem(at: temporary) }
            try bank.write(to: temporary)
            _ = try SoundFontLibrary.programs(in: temporary)
            if manager.fileExists(atPath: result.path) {
                _ = try manager.replaceItemAt(result, withItemAt: temporary)
            } else {
                try manager.moveItem(at: temporary, to: result)
            }
            return result
        }
    }

    private static func isComplete(_ url: URL) -> Bool {
        guard let file = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? file.close() }
        guard let header = try? file.read(upToCount: 36), header.count == 36,
            header.starts(with: "RIFF".utf8), header[32] == 2
        else { return false }
        return (try? file.seekToEnd()) == UInt64(header.uint32(at: 4) + 8)
    }

    private init(_ data: Data) throws {
        guard data.count >= 12, data.starts(with: "RIFF".utf8), data[8..<12].elementsEqual("sfbk".utf8),
            data.uint32(at: 4) == data.count - 8
        else { throw Self.corrupt }
        let body = data.dropFirst(12)
        var info = try body.chunk("INFO", list: true)
        let version = try info.chunk("ifil")
        guard version.count == 4, version.starts(with: [3, 0]) else { throw Self.corrupt }
        info.replaceSubrange(version.indices, with: [2, 0, 1, 0])
        self.info = info
        samples = try body.chunk("sdta", list: true).chunk("smpl")
        presets = try body.chunk("pdta", list: true)
        let table = try presets.chunk("shdr")
        // One 46-byte header per sample followed by the terminal EOS record.
        guard table.count.isMultiple(of: 46), (2...65537).contains(table.count / 46) else { throw Self.corrupt }
        headers = table.startIndex..<(table.endIndex - 46)
    }

    private func write(to url: URL) throws {
        var prefix = Data("RIFF....sfbkLIST".utf8)
        prefix.appendSize(info.count + 4)
        prefix.append(contentsOf: "INFO".utf8)
        prefix.append(info)
        prefix.append(contentsOf: "LIST....sdtasmpl....".utf8)
        try prefix.write(to: url)
        let file = try FileHandle(forWritingTo: url)
        try file.seekToEnd()
        var pdta = presets
        var position = 0
        // SF2 requires 46 zero-valued sample points after every waveform.
        let padding = Data(count: 46 * 2)
        let maximum = (Int(UInt32.max) - prefix.count - pdta.count - 12) / 2
        for offset in stride(from: headers.lowerBound, to: headers.upperBound, by: 46) {
            try Task.checkCancellation()
            let start = presets.uint32(at: offset + 20)
            let end = presets.uint32(at: offset + 24)
            let compressed = presets[offset + 44] & 0x10 != 0
            guard start < end else { throw Self.corrupt }
            let frames: Int
            if compressed {
                guard end <= samples.count else { throw Self.corrupt }
                // MuseScore writes an exclusive byte end. Other writers use the last byte.
                let bytes = samples.dropFirst(start).prefix(min(end + 1, samples.count) - start)
                frames = try Self.decode(bytes, to: file, limit: maximum - position - 46)
                pdta[offset + 44] &= ~0x10
            } else {
                // Mixed banks store their uncompressed samples as ordinary SF2 words.
                frames = end - start
                guard end <= samples.count / 2, position + frames + 46 <= maximum else { throw Self.corrupt }
                try file.write(contentsOf: samples.dropFirst(2 * start).prefix(2 * frames))
            }
            try file.write(contentsOf: padding)
            pdta.setSize(position, at: offset + 20)
            pdta.setSize(position + frames, at: offset + 24)
            // SF3 loop points for compressed samples are relative to the decoded waveform.
            let origin = compressed ? 0 : start
            let loopStart = presets.uint32(at: offset + 28) - origin
            let loopEnd = presets.uint32(at: offset + 32) - origin
            if loopStart >= 0, loopStart < loopEnd, loopEnd <= frames {
                pdta.setSize(position + loopStart, at: offset + 28)
                pdta.setSize(position + loopEnd, at: offset + 32)
            } else {
                pdta.setSize(position, at: offset + 28)
                pdta.setSize(position + frames, at: offset + 32)
            }
            position += frames + 46
        }
        var list = Data("LIST".utf8)
        list.appendSize(pdta.count + 4)
        list.append(contentsOf: "pdta".utf8)
        try file.write(contentsOf: list)
        try file.write(contentsOf: pdta)
        prefix.setSize(position * 2, at: prefix.count - 4)
        prefix.setSize(position * 2 + 12, at: prefix.count - 16)
        prefix.setSize(prefix.count + position * 2 + list.count + pdta.count - 8, at: 4)
        try file.seek(toOffset: 0)
        try file.write(contentsOf: prefix)
        try file.close()
    }

    /// Stream little-endian mono PCM to disk without allocating the expanded bank in memory.
    private static func decode(_ bytes: Data, to file: FileHandle, limit: Int) throws -> Int {
        try bytes.withUnsafeBytes { raw in
            guard bytes.starts(with: "OggS".utf8),
                let input = fmemopen(UnsafeMutableRawPointer(mutating: raw.baseAddress), raw.count, "rb")
            else { throw corrupt }
            var stream = OggVorbis_File()
            guard ov_open(input, &stream, nil, 0) == 0 else {
                fclose(input)
                throw corrupt
            }
            defer { ov_clear(&stream) }  // also closes input
            let frames = ov_pcm_total(&stream, -1)
            guard ov_streams(&stream) == 1, ov_info(&stream, -1)?.pointee.channels == 1,
                frames > 0, frames <= limit
            else { throw corrupt }
            var buffer = Data(count: 65536)
            var total = 0
            while total < frames * 2 {
                let count = try buffer.withUnsafeMutableBytes { output in
                    var used = 0
                    while used < output.count {
                        let n = ov_read(
                            &stream, output.baseAddress!.advanced(by: used).assumingMemoryBound(to: CChar.self),
                            Int32(output.count - used), 0, 2, 1, nil)
                        guard n >= 0 else { throw corrupt }
                        if n == 0 { break }
                        used += n
                    }
                    return used
                }
                guard count > 0, total + count <= frames * 2 else { throw corrupt }
                try file.write(contentsOf: buffer.prefix(count))
                total += count
            }
            // A truncated last Ogg page can leave a shorter but apparently valid PCM length.
            guard ogg_stream_eos(&stream.os) != 0, ov_raw_tell(&stream) >= raw.count - 1 else { throw corrupt }
            return Int(frames)
        }
    }
}

extension Data {
    /// RIFF subchunks are word-aligned except for some writers' unpadded SF3 sample data.
    fileprivate func chunk(_ name: String, list: Bool = false) throws -> Data {
        var offset = startIndex
        while offset + 8 <= endIndex {
            let size = uint32(at: offset + 4)
            let start = offset + 8
            let end = start + size
            guard end <= endIndex else { break }
            if list {
                if size >= 4, self[offset..<offset + 4].elementsEqual("LIST".utf8),
                    self[start..<start + 4].elementsEqual(name.utf8)
                {
                    return self[start + 4..<end]
                }
            } else if self[offset..<offset + 4].elementsEqual(name.utf8) {
                return self[start..<end]
            }
            offset = end
            if !size.isMultiple(of: 2), offset < endIndex, self[offset] == 0 { offset += 1 }
        }
        throw CocoaError(.fileReadCorruptFile)
    }

    fileprivate func uint32(at index: Int) -> Int {
        let offset = index - startIndex
        return withUnsafeBytes { Int(UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self))) }
    }

    fileprivate mutating func appendSize(_ value: Int) {
        Swift.withUnsafeBytes(of: UInt32(value).littleEndian) { append(contentsOf: $0) }
    }

    fileprivate mutating func setSize(_ value: Int, at index: Int) {
        Swift.withUnsafeBytes(of: UInt32(value).littleEndian) { replaceSubrange(index..<index + 4, with: $0) }
    }
}
