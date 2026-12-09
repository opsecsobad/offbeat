import AVFoundation
import Foundation

@MainActor
final class LibraryStore: ObservableObject {
    static let shared = LibraryStore()

    @Published private(set) var songs: [Song] = []
    @Published private(set) var playlists: [Playlist] = []

    private struct Snapshot: Codable {
        var songs: [Song]
        var playlists: [Playlist]
    }

    private init() {
        Paths.ensure()
        load()
    }

    // MARK: Persistence

    private func load() {
        guard let data = try? Data(contentsOf: Paths.libraryFile),
              let snap = try? JSONDecoder().decode(Snapshot.self, from: data) else { return }
        let fm = FileManager.default
        songs = snap.songs.filter { fm.fileExists(atPath: Paths.audio(for: $0).path) }
        let valid = Set(songs.map(\.id))
        playlists = snap.playlists.map { p in
            var p = p
            p.songIDs = p.songIDs.filter { valid.contains($0) }
            return p
        }
    }

    private func save() {
        let snap = Snapshot(songs: songs, playlists: playlists)
        guard let data = try? JSONEncoder().encode(snap) else { return }
        try? data.write(to: Paths.libraryFile, options: .atomic)
    }

    // MARK: Songs

    func song(_ id: String) -> Song? { songs.first { $0.id == id } }
    func contains(_ id: String) -> Bool { songs.contains { $0.id == id } }

    func add(_ song: Song) {
        if let i = songs.firstIndex(where: { $0.id == song.id }) {
            songs[i] = song
        } else {
            songs.insert(song, at: 0)
        }
        save()
    }

    func relabel(_ id: String, title: String, artist: String) {
        guard let i = songs.firstIndex(where: { $0.id == id }) else { return }
        songs[i].title = title
        songs[i].artist = artist
        save()
        AudioPlayer.shared.songChanged(songs[i])
    }

    func setDuration(_ id: String, _ seconds: Double) {
        guard let i = songs.firstIndex(where: { $0.id == id }) else { return }
        songs[i].duration = seconds
        save()
        AudioPlayer.shared.songChanged(songs[i])
    }

    /// Songs saved by older versions are fragmented MP4s that iOS reports at about
    /// twice their length. Rewrite them once, in the background, and fix the stored length.
    func repairDownloads() async {
        let key = "repairedFragmentedDownloads"
        guard !UserDefaults.standard.bool(forKey: key) else { return }
        for song in songs {
            let url = Paths.audio(for: song)
            let tags = M4ARemuxer.Tags(title: song.title, artist: song.artist)
            let seconds: Double? = await Task.detached(priority: .utility) { () -> Double? in
                guard M4ARemuxer.isFragmented(url) else { return nil }
                let tmp = Paths.tmp.appendingPathComponent(UUID().uuidString + ".m4a")
                do {
                    guard try M4ARemuxer.remux(url, to: tmp, tags: tags) else { return nil }
                    _ = try FileManager.default.replaceItemAt(url, withItemAt: tmp)
                } catch {
                    try? FileManager.default.removeItem(at: tmp)
                    return nil
                }
                let d = (try? await AVURLAsset(url: url).load(.duration).seconds) ?? 0
                return d.isFinite && d > 0 ? d : nil
            }.value
            if let seconds { setDuration(song.id, seconds) }
        }
        // New downloads are rewritten as they arrive, so one pass is enough.
        UserDefaults.standard.set(true, forKey: key)
    }

    func delete(_ song: Song) {
        try? FileManager.default.removeItem(at: Paths.audio(for: song))
        try? FileManager.default.removeItem(at: Paths.art(for: song.id))
        songs.removeAll { $0.id == song.id }
        for i in playlists.indices { playlists[i].songIDs.removeAll { $0 == song.id } }
        save()
        AudioPlayer.shared.removeFromQueue(song.id)
    }

    // MARK: Playlists

    func playlist(_ id: UUID) -> Playlist? { playlists.first { $0.id == id } }

    func songs(in playlist: Playlist) -> [Song] {
        let byID = Dictionary(uniqueKeysWithValues: songs.map { ($0.id, $0) })
        return playlist.songIDs.compactMap { byID[$0] }
    }

    @discardableResult
    func createPlaylist(name: String, sourceURL: String? = nil) -> Playlist {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let p = Playlist(name: trimmed.isEmpty ? "New Playlist" : trimmed, sourceURL: sourceURL)
        playlists.insert(p, at: 0)
        save()
        return p
    }

    func rename(_ id: UUID, to name: String) {
        guard let i = playlists.firstIndex(where: { $0.id == id }) else { return }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        playlists[i].name = trimmed
        save()
    }

    func deletePlaylist(_ id: UUID) {
        playlists.removeAll { $0.id == id }
        save()
    }

    func add(songID: String, to playlistID: UUID) {
        guard let i = playlists.firstIndex(where: { $0.id == playlistID }),
              !playlists[i].songIDs.contains(songID) else { return }
        playlists[i].songIDs.append(songID)
        save()
    }

    func setSongIDs(_ ids: [String], for playlistID: UUID) {
        guard let i = playlists.firstIndex(where: { $0.id == playlistID }) else { return }
        playlists[i].songIDs = ids
        save()
    }

    /// Inserts by tracklist position: before the first song that comes later in the source playlist.
    func insert(songID: String, into playlistID: UUID, order: Int, rank: (String) -> Int?) {
        guard let i = playlists.firstIndex(where: { $0.id == playlistID }),
              !playlists[i].songIDs.contains(songID) else { return }
        let pos = playlists[i].songIDs.firstIndex { (rank($0) ?? -1) > order } ?? playlists[i].songIDs.count
        playlists[i].songIDs.insert(songID, at: pos)
        save()
    }

    func remove(at offsets: IndexSet, from playlistID: UUID) {
        guard let i = playlists.firstIndex(where: { $0.id == playlistID }) else { return }
        let visible = songs(in: playlists[i]).map(\.id)
        let ids = Set(offsets.map { visible[$0] })
        playlists[i].songIDs.removeAll { ids.contains($0) }
        save()
    }

    func move(from source: IndexSet, to destination: Int, in playlistID: UUID) {
        guard let i = playlists.firstIndex(where: { $0.id == playlistID }) else { return }
        var visible = songs(in: playlists[i]).map(\.id)
        visible.move(fromOffsets: source, toOffset: destination)
        playlists[i].songIDs = visible
        save()
    }

    var totalBytes: Int64 {
        songs.reduce(0) { sum, s in
            let size = (try? FileManager.default.attributesOfItem(atPath: Paths.audio(for: s).path)[.size] as? NSNumber)?.int64Value ?? 0
            return sum + size
        }
    }
}
