import Foundation

struct SpotifyTrack: Hashable, Identifiable {
    let id = UUID()
    let title: String
    let artist: String
    let durationMs: Int
}

enum Spotify {
    static func isLink(_ text: String) -> Bool {
        let s = text.lowercased()
        return s.contains("open.spotify.com") || s.contains("spotify.link") || s.contains("spotify.app.link") || s.hasPrefix("spotify:")
    }

    /// Reads a public playlist / album / track through Spotify's embed page (no login or API key).
    static func fetch(_ link: String) async throws -> (name: String, tracks: [SpotifyTrack]) {
        guard let (kind, id) = try await resolve(link) else { throw OffbeatError.badLink }
        var req = URLRequest(url: URL(string: "https://open.spotify.com/embed/\(kind)/\(id)")!)
        req.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15", forHTTPHeaderField: "User-Agent")
        let (data, resp) = try await URLSession.shared.data(for: req)
        if let http = resp as? HTTPURLResponse, http.statusCode != 200 { throw OffbeatError.network(http.statusCode) }
        guard let html = String(data: data, encoding: .utf8),
              let start = html.range(of: #"<script id="__NEXT_DATA__" type="application/json">"#),
              let end = html.range(of: "</script>", range: start.upperBound..<html.endIndex),
              let jsonData = String(html[start.upperBound..<end.lowerBound]).data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: jsonData) else {
            throw OffbeatError.parse("the Spotify page")
        }

        if let entity = findDict(json, where: { $0["trackList"] is [Any] }) {
            let name = entity["name"] as? String ?? entity["title"] as? String ?? "Spotify Playlist"
            let list = entity["trackList"] as? [[String: Any]] ?? []
            let tracks = list.compactMap { t -> SpotifyTrack? in
                guard let title = t["title"] as? String else { return nil }
                return SpotifyTrack(title: title,
                                    artist: (t["subtitle"] as? String ?? "").replacingOccurrences(of: "\u{00a0}", with: " "),
                                    durationMs: t["duration"] as? Int ?? 0)
            }
            return (name, tracks)
        }
        if let entity = findDict(json, where: { ($0["type"] as? String) == "track" && $0["artists"] != nil }) {
            let title = entity["name"] as? String ?? entity["title"] as? String ?? "Track"
            let artists = (entity["artists"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String }
            let track = SpotifyTrack(title: title, artist: artists.joined(separator: ", "), durationMs: entity["duration"] as? Int ?? 0)
            return (title, [track])
        }
        throw OffbeatError.parse("the Spotify tracklist")
    }

    private static func resolve(_ link: String) async throws -> (String, String)? {
        let trimmed = link.trimmingCharacters(in: .whitespacesAndNewlines)
        if let found = extract(trimmed) { return found }
        // Short links (spotify.link/...) redirect to open.spotify.com.
        guard let url = URL(string: trimmed) else { return nil }
        let (data, resp) = try await URLSession.shared.data(from: url)
        if let final = resp.url?.absoluteString, let found = extract(final) { return found }
        if let body = String(data: data, encoding: .utf8), let found = extract(body) { return found }
        return nil
    }

    private static func extract(_ s: String) -> (String, String)? {
        let pattern = #"(playlist|album|track)[/:]([A-Za-z0-9]{22})"#
        guard let re = try? NSRegularExpression(pattern: pattern),
              let m = re.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)),
              let k = Range(m.range(at: 1), in: s),
              let i = Range(m.range(at: 2), in: s) else { return nil }
        return (String(s[k]), String(s[i]))
    }

    private static func findDict(_ obj: Any, where pred: ([String: Any]) -> Bool) -> [String: Any]? {
        if let d = obj as? [String: Any] {
            if pred(d) { return d }
            for v in d.values { if let r = findDict(v, where: pred) { return r } }
        } else if let a = obj as? [Any] {
            for v in a { if let r = findDict(v, where: pred) { return r } }
        }
        return nil
    }

    /// Picks the YouTube upload that best matches a Spotify track.
    static func bestMatch(for track: SpotifyTrack) async throws -> VideoResult {
        let mainArtist = track.artist.components(separatedBy: ",").first ?? track.artist
        var results = try await YouTubeSearch.search("\(mainArtist) \(track.title) audio")
        if results.isEmpty { results = try await YouTubeSearch.search("\(track.artist) \(track.title)") }
        let target = Double(track.durationMs) / 1000
        let wantTitle = track.title.lowercased()
        let artistLower = mainArtist.lowercased()
        let badWords = ["live", "remix", "cover", "slowed", "sped up", "reverb", "8d", "karaoke", "instrumental", "nightcore", "1 hour", "loop", "reaction", "tutorial"]

        func score(_ r: VideoResult) -> Double {
            let t = r.title.lowercased()
            let ch = r.channel.lowercased()
            var s = 0.0
            if let d = r.duration, target > 0 {
                let diff = abs(d - target)
                s += diff > 30 ? 100 + diff : diff
            } else {
                s += 50
            }
            for w in badWords where t.contains(w) && !wantTitle.contains(w) { s += 40 }
            if ch.hasSuffix(" - topic") { s -= 20 }
            if ch.contains(artistLower) || artistLower.contains(ch.replacingOccurrences(of: "vevo", with: "")) { s -= 10 }
            if t.contains("official audio") { s -= 8 }
            if !t.contains(wantTitle.prefix(12)) { s += 15 }
            return s
        }

        guard let best = results.prefix(12).min(by: { score($0) < score($1) }) else {
            throw OffbeatError.notFound("\(track.artist) – \(track.title)")
        }
        return best
    }
}
