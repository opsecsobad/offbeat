import AVFoundation
import UIKit
import YouTubeKit

enum JobState: Equatable {
    case queued
    case resolving
    case downloading(Double)
    case done
    case failed(String)

    var isActive: Bool {
        switch self {
        case .queued, .resolving, .downloading: return true
        default: return false
        }
    }
}

struct DownloadJob: Identifiable, Equatable {
    let id = UUID()
    var videoID: String?
    var title: String
    var artist: String
    /// Set when the job came from Spotify: metadata is trusted, the video still has to be found.
    var spotify: SpotifyTrack?
    var playlistID: UUID?
    /// Position in the Spotify tracklist, so the playlist keeps Spotify's order.
    var order: Int?
    /// Set while a playlist is being re-matched.
    var resyncID: UUID?
    var state: JobState = .queued

    var searchQuery: String { "\(artist.components(separatedBy: ",").first ?? artist) \(title)" }
}

@MainActor
final class DownloadManager: ObservableObject {
    static let shared = DownloadManager()

    @Published private(set) var jobs: [DownloadJob] = []

    private var running = 0
    private let maxConcurrent = 2
    private var backgroundTask: UIBackgroundTaskIdentifier = .invalid
    /// playlist → video ID → position in the Spotify tracklist.
    private var ranks: [UUID: [String: Int]] = [:]

    private struct Resync {
        let playlistID: UUID
        let oldIDs: [String]
        var remaining: Int
    }
    private var resyncs: [UUID: Resync] = [:]

    private init() {}

    var activeCount: Int { jobs.filter { $0.state.isActive }.count }

    // MARK: Enqueue

    func download(_ video: VideoResult, into playlistID: UUID? = nil) {
        if jobs.contains(where: { $0.videoID == video.id && $0.state.isActive }) { return }
        let meta = MetadataCleaner.split(youtubeTitle: video.title, channel: video.channel)
        jobs.insert(DownloadJob(videoID: video.id, title: meta.title, artist: meta.artist, playlistID: playlistID), at: 0)
        pump()
    }

    func importTracks(_ tracks: [SpotifyTrack], into playlistID: UUID, resyncID: UUID? = nil) {
        let new = tracks.enumerated().map { i, t in
            DownloadJob(videoID: nil, title: t.title, artist: t.artist, spotify: t, playlistID: playlistID, order: i, resyncID: resyncID)
        }
        jobs.append(contentsOf: new)
        pump()
    }

    /// Looks up every track of an imported playlist again, downloads what's missing,
    /// fixes mislabelled songs and removes wrong downloads the old matcher left behind.
    func resync(playlistID: UUID, tracks: [SpotifyTrack]) {
        let library = LibraryStore.shared
        jobs.removeAll { $0.playlistID == playlistID && ($0.state == .queued || !$0.state.isActive) }
        resyncs = resyncs.filter { $0.value.playlistID != playlistID }
        let old = library.playlist(playlistID)?.songIDs ?? []
        library.setSongIDs([], for: playlistID)
        ranks[playlistID] = [:]
        let id = UUID()
        resyncs[id] = Resync(playlistID: playlistID, oldIDs: old, remaining: tracks.count)
        importTracks(tracks, into: playlistID, resyncID: id)
    }

    func isResyncing(_ playlistID: UUID) -> Bool {
        resyncs.values.contains { $0.playlistID == playlistID }
    }

    func dismiss(_ job: DownloadJob) {
        jobs.removeAll { $0.id == job.id }
    }

    func retry(_ job: DownloadJob) {
        guard let i = jobs.firstIndex(where: { $0.id == job.id }) else { return }
        jobs[i].state = .queued
        pump()
    }

    func cancelAll() {
        jobs.removeAll { $0.state == .queued }
    }

    func clearFinished() {
        jobs.removeAll { !$0.state.isActive }
    }

    /// Download state of a video for search results.
    func status(for videoID: String) -> JobState? {
        if LibraryStore.shared.contains(videoID) { return .done }
        return jobs.first { $0.videoID == videoID }?.state
    }

    func pending(in playlistID: UUID) -> Int {
        jobs.filter { $0.playlistID == playlistID && $0.state.isActive }.count
    }

    // MARK: Worker

    private func pump() {
        while running < maxConcurrent, let i = jobs.firstIndex(where: { $0.state == .queued }) {
            jobs[i].state = .resolving
            running += 1
            let job = jobs[i]
            Task {
                await run(job)
                running -= 1
                pump()
            }
        }
        updateBackgroundTask()
    }

    private func updateBackgroundTask() {
        if running > 0, backgroundTask == .invalid {
            backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "offbeat-downloads") { [weak self] in
                Task { @MainActor in self?.endBackgroundTask() }
            }
        } else if running == 0 {
            endBackgroundTask()
        }
    }

    private func endBackgroundTask() {
        if backgroundTask != .invalid {
            UIApplication.shared.endBackgroundTask(backgroundTask)
            backgroundTask = .invalid
        }
    }

    private func set(_ id: UUID, _ state: JobState) {
        guard let i = jobs.firstIndex(where: { $0.id == id }) else { return }
        jobs[i].state = state
    }

    private func run(_ job: DownloadJob) async {
        do {
            try await process(job)
            set(job.id, .done)
        } catch {
            set(job.id, .failed(error.localizedDescription))
        }
        if let rid = job.resyncID, var r = resyncs[rid] {
            r.remaining -= 1
            resyncs[rid] = r.remaining > 0 ? r : nil
            if r.remaining <= 0 { await finishResync(r) }
        }
    }

    private func process(_ job: DownloadJob) async throws {
        let library = LibraryStore.shared
        var videoID = job.videoID
        if videoID == nil, let track = job.spotify {
            guard let match = try await SongMatcher.match(title: track.title, artist: track.artist, durationMs: track.durationMs) else {
                throw OffbeatError.noConfidentMatch
            }
            videoID = match.video.id
            if let i = jobs.firstIndex(where: { $0.id == job.id }) { jobs[i].videoID = match.video.id }
        }
        guard let videoID else { throw OffbeatError.notFound(job.title) }

        if let existing = library.song(videoID) {
            // The matcher is confident this video IS this track. A different label means an
            // earlier (wrong) match named it after another song: put the right name back.
            if job.spotify != nil, !Self.sameSong(existing.title, job.title) {
                library.relabel(videoID, title: job.title, artist: job.artist)
            }
            place(videoID, for: job)
            return
        }

        let streams = try await YouTube(videoID: videoID, methods: [.local, .remote]).streams
        guard let stream = Self.pickAudio(streams) else { throw OffbeatError.noAudioStream }
        try await stream.waitUntilAvailable()

        let tmp = Paths.tmp.appendingPathComponent("\(videoID)-\(UUID().uuidString).m4a")
        let jobID = job.id
        set(jobID, .downloading(0))
        try await ChunkedDownloader.download(from: stream.url, to: tmp) { progress in
            Task { @MainActor in DownloadManager.shared.set(jobID, .downloading(progress)) }
        }

        let fileName = Paths.safeFileName(artist: job.artist, title: job.title, id: videoID)
        let dest = Paths.music.appendingPathComponent(fileName)
        try? FileManager.default.removeItem(at: dest)
        // YouTube's fragmented MP4 makes iOS report double the length: rewrite it as a normal M4A.
        let tags = M4ARemuxer.Tags(title: job.title, artist: job.artist)
        let remuxed = await Task.detached(priority: .userInitiated) { () -> Bool in
            (try? M4ARemuxer.remux(tmp, to: dest, tags: tags)) ?? false
        }.value
        if remuxed {
            try? FileManager.default.removeItem(at: tmp)
        } else {
            try FileManager.default.moveItem(at: tmp, to: dest)
        }

        let seconds = (try? await AVURLAsset(url: dest).load(.duration).seconds) ?? 0
        let hasArt = await Artwork.fetch(videoID: videoID)

        let song = Song(id: videoID, title: job.title, artist: job.artist,
                        duration: seconds.isFinite ? seconds : 0, fileName: fileName,
                        hasArtwork: hasArt, addedAt: Date())
        library.add(song)
        place(videoID, for: job)
    }

    /// Adds the song to the job's playlist, at its Spotify position when it has one.
    private func place(_ videoID: String, for job: DownloadJob) {
        guard let pid = job.playlistID else { return }
        let library = LibraryStore.shared
        guard let order = job.order else {
            library.add(songID: videoID, to: pid)
            return
        }
        ranks[pid, default: [:]][videoID] = order
        let r = ranks[pid] ?? [:]
        library.insert(songID: videoID, into: pid, order: order) { r[$0] }
    }

    /// After a re-match: drop songs that left the playlist and were wrong downloads
    /// (their YouTube upload isn't the song they're named after) or are superseded by
    /// the newly matched version of the same song. Songs used by other playlists stay.
    private func finishResync(_ r: Resync) async {
        let library = LibraryStore.shared
        guard let playlist = library.playlist(r.playlistID) else { return }
        let kept = Set(playlist.songIDs)
        let elsewhere = Set(library.playlists.filter { $0.id != r.playlistID }.flatMap(\.songIDs))
        let newTitles = library.songs(in: playlist).map(\.title)
        for id in r.oldIDs where !kept.contains(id) && !elsewhere.contains(id) {
            guard let song = library.song(id) else { continue }
            if newTitles.contains(where: { Self.sameSong($0, song.title) }) {
                library.delete(song)
                continue
            }
            let upload = await YouTubeSearch.info(for: id)
            guard !upload.channel.isEmpty else { continue } // couldn't check: keep it
            let label = SongMatcher.tokens(SongMatcher.splitFeat(song.title).0)
            if SongMatcher.coverage(label, in: SongMatcher.tokens(upload.title)) < 0.8 {
                library.delete(song)
            }
        }
    }

    static func sameSong(_ a: String, _ b: String) -> Bool {
        let x = SongMatcher.tokens(SongMatcher.splitFeat(a).0)
        let y = SongMatcher.tokens(SongMatcher.splitFeat(b).0)
        return SongMatcher.coverage(x, in: y) >= 0.8 && SongMatcher.coverage(y, in: x) >= 0.8
    }

    /// Normal stereo AAC (itag 140) when YouTube has it: not the 5.1 or HE-AAC variants,
    /// and not the "stable volume" (DRC) copy.
    static func pickAudio(_ streams: [YouTubeKit.Stream]) -> YouTubeKit.Stream? {
        let audio = streams.filterAudioOnly()
        let m4a = audio.filter { $0.fileExtension == .m4a }
        func itag(_ s: YouTubeKit.Stream) -> Int {
            Int(URLComponents(url: s.url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "itag" }?.value ?? "") ?? 0
        }
        func isDRC(_ s: YouTubeKit.Stream) -> Bool { s.url.absoluteString.contains("drc") }
        for wanted in [141, 140] {
            if let s = m4a.first(where: { itag($0) == wanted && !isDRC($0) }) ?? m4a.first(where: { itag($0) == wanted }) {
                return s
            }
        }
        return m4a.filter { !isDRC($0) }.highestAudioBitrateStream()
            ?? m4a.highestAudioBitrateStream()
            ?? audio.filter { $0.isNativelyPlayable }.highestAudioBitrateStream()
    }
}

/// YouTube throttles long single requests, so audio is fetched in ranged chunks.
enum ChunkedDownloader {
    static let chunkSize = 1_048_576 * 2

    static func download(from url: URL, to dest: URL, progress: @escaping @Sendable (Double) -> Void) async throws {
        FileManager.default.createFile(atPath: dest.path, contents: nil)
        let handle = try FileHandle(forWritingTo: dest)
        defer { try? handle.close() }

        var offset = 0
        var total: Int?
        var attempts = 0
        while true {
            var req = URLRequest(url: url)
            req.setValue("bytes=\(offset)-\(offset + chunkSize - 1)", forHTTPHeaderField: "Range")
            req.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X)", forHTTPHeaderField: "User-Agent")
            req.timeoutInterval = 30

            let result: (Data, URLResponse)
            do {
                result = try await URLSession.shared.data(for: req)
            } catch {
                attempts += 1
                if attempts > 3 { throw error }
                try await Task.sleep(nanoseconds: 800_000_000)
                continue
            }
            let data = result.0
            let resp = result.1
            guard let http = resp as? HTTPURLResponse else { throw OffbeatError.network(-1) }

            if http.statusCode == 416 { break }
            guard http.statusCode == 200 || http.statusCode == 206 else {
                attempts += 1
                if attempts > 3 { throw OffbeatError.network(http.statusCode) }
                try await Task.sleep(nanoseconds: 800_000_000)
                continue
            }
            attempts = 0
            try handle.write(contentsOf: data)

            if http.statusCode == 200 {
                progress(1)
                break
            }
            offset += data.count
            if total == nil, let range = http.value(forHTTPHeaderField: "Content-Range"),
               let slash = range.lastIndex(of: "/") {
                total = Int(range[range.index(after: slash)...])
            }
            if let total {
                progress(min(1, Double(offset) / Double(max(total, 1))))
                if offset >= total { break }
            }
            if data.isEmpty || data.count < chunkSize { break }
        }
        if offset == 0, (try? handle.offset()) == 0 { throw OffbeatError.noAudioStream }
    }
}
