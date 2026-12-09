import Foundation

struct Song: Identifiable, Codable, Hashable {
    /// YouTube video ID, or `local-…` for a file the user imported.
    let id: String
    var title: String
    var artist: String
    var duration: Double
    var fileName: String
    var hasArtwork: Bool
    var addedAt: Date

    static let localPrefix = "local-"
    var isLocal: Bool { id.hasPrefix(Self.localPrefix) }
}

struct Playlist: Identifiable, Codable, Hashable {
    var id: UUID = UUID()
    var name: String
    var songIDs: [String] = []
    var createdAt: Date = Date()
    var sourceURL: String? = nil
}

enum Paths {
    static let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    static let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Offbeat", isDirectory: true)

    /// Audio files live in Documents/Music so they also show up in the Files app.
    static let music = documents.appendingPathComponent("Music", isDirectory: true)
    static let artwork = support.appendingPathComponent("Artwork", isDirectory: true)
    static let libraryFile = support.appendingPathComponent("library.json")
    static let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("offbeat-dl", isDirectory: true)

    static func ensure() {
        for dir in [music, artwork, support, tmp] {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
    }

    static func audio(for song: Song) -> URL { music.appendingPathComponent(song.fileName) }
    static func art(for id: String) -> URL { artwork.appendingPathComponent("\(id).jpg") }

    static func safeFileName(artist: String, title: String, id: String, ext: String = "m4a") -> String {
        let raw = "\(artist) - \(title) [\(id)]"
        let bad = CharacterSet(charactersIn: "/\\:?%*|\"<>\n\r\t")
        let cleaned = raw.components(separatedBy: bad).joined(separator: " ")
        return String(cleaned.prefix(180)) + "." + ext
    }
}

enum OffbeatError: LocalizedError {
    case noAudioStream
    case noConfidentMatch
    case notFound(String)
    case badLink
    case network(Int)
    case parse(String)

    var errorDescription: String? {
        switch self {
        case .noAudioStream: return "No compatible audio stream for this video."
        case .noConfidentMatch: return "Couldn't find this exact song on YouTube, so nothing was downloaded. Tap Search to pick it yourself."
        case .notFound(let q): return "Couldn't find “\(q)” on YouTube."
        case .badLink: return "That link isn't a supported Spotify playlist, album or track."
        case .network(let code): return "Network error (HTTP \(code))."
        case .parse(let what): return "Couldn't read \(what)."
        }
    }
}

func formatTime(_ seconds: Double) -> String {
    guard seconds.isFinite, seconds >= 0 else { return "0:00" }
    let s = Int(seconds.rounded())
    let h = s / 3600, m = (s % 3600) / 60, sec = s % 60
    return h > 0 ? String(format: "%d:%02d:%02d", h, m, sec) : String(format: "%d:%02d", m, sec)
}

func parseDuration(_ text: String?) -> Double? {
    guard let text, !text.isEmpty else { return nil }
    let parts = text.split(separator: ":").compactMap { Double($0) }
    guard !parts.isEmpty else { return nil }
    return parts.reduce(0) { $0 * 60 + $1 }
}
