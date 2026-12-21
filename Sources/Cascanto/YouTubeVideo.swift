import AVFoundation
import YouTubeKit

/// A temporary stream location. Only the downloaded movie belongs in a project.
struct YouTubeVideo: Sendable {
    let url: URL
    let title: String?

    /// Return nil for ordinary file links, but never treat a YouTube page as a movie file.
    static func id(in url: URL) throws -> String? {
        guard let host = url.host()?.lowercased(),
            ["youtube.com", "youtu.be", "youtube-nocookie.com"].contains(where: {
                host == $0 || host.hasSuffix("." + $0)
            })
        else { return nil }

        let path = url.pathComponents.dropFirst()
        let id: String?
        if host == "youtu.be" || host == "www.youtu.be" {
            id = path.count == 1 ? path.first : nil
        } else if path.count == 1, path.first == "watch" {
            let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.filter { $0.name == "v" }
            id = items?.count == 1 ? items?.first?.value : nil
        } else if path.count == 2, let kind = path.first, ["shorts", "embed", "live", "v"].contains(kind) {
            id = path.last
        } else {
            id = nil
        }
        guard let id, id.wholeMatch(of: /[A-Za-z0-9_-]{11}/) != nil else {
            throw VideoError(message: "Paste a link to a single YouTube video, such as a watch or share link.")
        }
        return id
    }

    static func resolve(_ id: String) async throws -> YouTubeVideo {
        let video = YouTube(videoID: id, methods: [.local])
        let streams: [YouTubeKit.Stream]
        do {
            streams = try await video.streams
        } catch {
            try Task.checkCancellation()
            if let error = error as? URLError { throw error }
            let reason = (error as? YouTubeKitError)?.errorDescription ?? "YouTube couldn’t provide this video"
            throw VideoError(message: "\(reason). Try a public video or choose a local movie.")
        }
        try Task.checkCancellation()
        // The background is silent, so a video-only track can give us higher
        // resolution without merging streams. Prefer H.264 for Intel Macs too.
        let movies = streams.filter {
            $0.includesVideoTrack && $0.fileExtension == .mp4 && $0.isNativelyPlayable && $0.url.scheme == "https"
        }
        let h264 = movies.filter { $0.videoCodec == .avc1 }
        guard let stream = h264.highestResolutionStream() ?? movies.highestResolutionStream() else {
            throw VideoError(message: "YouTube didn’t offer a playable MP4. Choose a recorded video or a local movie.")
        }
        let title = try? await video.metadata?.title
        try await stream.waitUntilAvailable()
        return YouTubeVideo(url: stream.url, title: title)
    }

    private func filename(_ id: String) -> String {
        let invalid = CharacterSet.controlCharacters.union(CharacterSet(charactersIn: "/:"))
        let name = (title ?? "").components(separatedBy: invalid).joined(separator: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: ".")))
        // Bound even a title made entirely of four-byte Unicode scalars.
        return name.isEmpty ? "YouTube \(id).mp4" : String(name.unicodeScalars.prefix(60)) + ".mp4"
    }

    /// Fetch bounded ranges to keep long downloads responsive. A server may
    /// also ignore the first Range request and return the whole file at once.
    func download(
        id: String, into folder: URL, session: URLSession, progress: @MainActor @Sendable (Double) -> Void
    ) async throws -> URL {
        let file = folder.appending(component: filename(id), directoryHint: .notDirectory)
        let files = FileManager.default
        let chunkSize = 4 * 1024 * 1024
        var offset = 0
        var length: Int?
        let failure = VideoError(message: "The YouTube download was incomplete. Try again or choose a local movie.")
        while true {
            try Task.checkCancellation()
            var request = URLRequest(url: url)
            request.setValue("bytes=\(offset)-\(offset + chunkSize - 1)", forHTTPHeaderField: "Range")
            let (part, response) = try await session.download(for: request)
            defer { try? files.removeItem(at: part) }
            try Task.checkCancellation()
            guard let http = response as? HTTPURLResponse, http.url?.scheme == "https", http.mimeType != "text/html"
            else { throw failure }
            if http.statusCode == 200, offset == 0 {
                guard http.value(forHTTPHeaderField: "Content-Range") == nil else { throw failure }
                try files.moveItem(at: part, to: file)
                break
            }
            guard http.statusCode == 206, let range = http.value(forHTTPHeaderField: "Content-Range"),
                let match = range.wholeMatch(of: /bytes ([0-9]+)-([0-9]+)\/([0-9]+)/),
                Int(match.1) == offset, let end = Int(match.2), let total = Int(match.3),
                end >= offset, end < total, end - offset < chunkSize, length == nil || length == total,
                try part.resourceValues(forKeys: [.fileSizeKey]).fileSize == end - offset + 1
            else { throw failure }
            if offset == 0 {
                try files.moveItem(at: part, to: file)
            } else {
                let output = try FileHandle(forWritingTo: file)
                defer { try? output.close() }
                try output.seekToEnd()
                try output.write(contentsOf: Data(contentsOf: part, options: .mappedIfSafe))
            }
            length = total
            offset = end + 1
            await progress(Double(offset) / Double(total))
            if offset == total { break }
        }
        try Task.checkCancellation()
        try await correctDuration(of: file)
        return file
    }

    /// AVFoundation can count a fragmented MP4's duration twice. Without a
    /// correction the last frame would freeze until the next loop. Repackage
    /// only when the movie extends beyond its samples, without re-encoding.
    private func correctDuration(of file: URL) async throws {
        let asset = AVURLAsset(url: file)
        let duration = try await asset.load(.duration)
        guard let track = try await asset.loadTracks(withMediaType: .video).first,
            let first = track.makeSampleCursor(presentationTimeStamp: .zero),
            let last = track.makeSampleCursor(presentationTimeStamp: duration)
        else { return }
        let span = last.presentationTimeStamp - first.presentationTimeStamp + last.currentSampleDuration
        guard span.isNumeric, span > .zero, duration - span > last.currentSampleDuration else { return }
        guard let export = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetPassthrough) else {
            throw VideoError(message: "Couldn’t prepare the YouTube video for playback.")
        }
        export.timeRange = CMTimeRange(start: .zero, duration: span)
        let movie = file.deletingLastPathComponent().appending(component: "\(UUID()).mp4")
        try await export.export(to: movie, as: .mp4)
        _ = try FileManager.default.replaceItemAt(file, withItemAt: movie)
    }
}
