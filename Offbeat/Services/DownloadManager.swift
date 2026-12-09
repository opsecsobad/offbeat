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
    var state: JobState = .queued
}

@MainActor
final class DownloadManager: ObservableObject {
    static let shared = DownloadManager()

    @Published private(set) var jobs: [DownloadJob] = []

    private var running = 0
    private let maxConcurrent = 2
    private var backgroundTask: UIBackgroundTaskIdentifier = .invalid

    private init() {}

    var activeCount: Int { jobs.filter { $0.state.isActive }.count }

    // MARK: Enqueue

    func download(_ video: VideoResult, into playlistID: UUID? = nil) {
        if jobs.contains(where: { $0.videoID == video.id && $0.state.isActive }) { return }
        let meta = MetadataCleaner.split(youtubeTitle: video.title, channel: video.channel)
        jobs.insert(DownloadJob(videoID: video.id, title: meta.title, artist: meta.artist, playlistID: playlistID), at: 0)
        pump()
    }

    func importTracks(_ tracks: [SpotifyTrack], into playlistID: UUID) {
        let new = tracks.map { DownloadJob(videoID: nil, title: $0.title, artist: $0.artist, spotify: $0, playlistID: playlistID) }
        jobs.append(contentsOf: new)
        pump()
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
        let library = LibraryStore.shared
        do {
            var videoID = job.videoID
            if videoID == nil, let track = job.spotify {
                let match = try await Spotify.bestMatch(for: track)
                videoID = match.id
                if let i = jobs.firstIndex(where: { $0.id == job.id }) { jobs[i].videoID = match.id }
            }
            guard let videoID else { throw OffbeatError.notFound(job.title) }

            if library.contains(videoID) {
                if let pid = job.playlistID { library.add(songID: videoID, to: pid) }
                set(job.id, .done)
                return
            }

            let streams = try await YouTube(videoID: videoID, methods: [.local, .remote]).streams
            let audio = streams.filterAudioOnly()
            guard let stream = audio.filter({ $0.fileExtension == .m4a }).highestAudioBitrateStream()
                    ?? audio.filter({ $0.isNativelyPlayable }).highestAudioBitrateStream() else {
                throw OffbeatError.noAudioStream
            }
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
            try FileManager.default.moveItem(at: tmp, to: dest)

            let seconds = (try? await AVURLAsset(url: dest).load(.duration).seconds) ?? 0
            let hasArt = await Artwork.fetch(videoID: videoID)

            let song = Song(id: videoID, title: job.title, artist: job.artist,
                            duration: seconds.isFinite ? seconds : 0, fileName: fileName,
                            hasArtwork: hasArt, addedAt: Date())
            library.add(song)
            if let pid = job.playlistID { library.add(songID: videoID, to: pid) }
            set(job.id, .done)
        } catch {
            set(job.id, .failed(error.localizedDescription))
        }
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
