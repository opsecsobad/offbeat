import AVFoundation
import UIKit
import UniformTypeIdentifiers

/// Adds the user's own audio files (from Files, iCloud Drive, AirDrop…) to the library.
enum LocalImport {
    /// Everything iOS calls audio: MP3, M4A/AAC, WAV, AIFF, FLAC, CAF…
    static let types: [UTType] = [.audio]

    /// Copies each file into the library, adding it to `playlistID` when given.
    /// Returns the names of the files that couldn't be imported.
    @MainActor
    static func importFiles(_ urls: [URL], into playlistID: UUID? = nil) async -> [String] {
        var failed: [String] = []
        for url in urls {
            if let song = await importFile(url) {
                LibraryStore.shared.add(song)
                if let playlistID { LibraryStore.shared.add(songID: song.id, to: playlistID) }
            } else {
                failed.append(url.lastPathComponent)
            }
        }
        return failed
    }

    private static func importFile(_ url: URL) async -> Song? {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }

        let fm = FileManager.default
        let id = Song.localPrefix + UUID().uuidString.lowercased()
        let ext = url.pathExtension.isEmpty ? "m4a" : url.pathExtension.lowercased()
        let tmp = Paths.tmp.appendingPathComponent("\(id).\(ext)")
        do {
            try fm.copyItem(at: url, to: tmp)
        } catch {
            return nil
        }

        let asset = AVURLAsset(url: tmp)
        guard (try? await asset.load(.isPlayable)) == true else {
            try? fm.removeItem(at: tmp)
            return nil
        }
        let seconds = (try? await asset.load(.duration).seconds) ?? 0

        var tagTitle: String?, tagArtist: String?, artData: Data?
        for item in (try? await asset.load(.commonMetadata)) ?? [] {
            let key = item.commonKey
            if key == .commonKeyTitle {
                tagTitle = try? await item.load(.stringValue)
            } else if key == .commonKeyArtist {
                tagArtist = try? await item.load(.stringValue)
            } else if key == .commonKeyArtwork {
                artData = try? await item.load(.dataValue)
            }
        }

        // No tags: "Artist - Title.mp3" is the usual file naming.
        let base = url.deletingPathExtension().lastPathComponent
        let parts = base.components(separatedBy: " - ")
        let nameArtist = parts.count >= 2 ? parts[0] : nil
        let nameTitle = parts.count >= 2 ? parts.dropFirst().joined(separator: " - ") : base
        let title = clean(tagTitle) ?? clean(nameTitle) ?? "Untitled"
        let artist = clean(tagArtist) ?? clean(nameArtist) ?? "Unknown Artist"

        let fileName = Paths.safeFileName(artist: artist, title: title, id: id, ext: ext)
        let dest = Paths.music.appendingPathComponent(fileName)
        do {
            try? fm.removeItem(at: dest)
            try fm.moveItem(at: tmp, to: dest)
        } catch {
            try? fm.removeItem(at: tmp)
            return nil
        }

        var hasArt = false
        if let artData, let img = UIImage(data: artData) {
            hasArt = Artwork.save(img, for: id)
        }

        return Song(id: id, title: title, artist: artist,
                    duration: seconds.isFinite ? seconds : 0, fileName: fileName,
                    hasArtwork: hasArt, addedAt: Date())
    }

    private static func clean(_ s: String?) -> String? {
        guard let t = s?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty else { return nil }
        return t
    }
}
