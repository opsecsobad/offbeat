import Foundation

struct VideoResult: Identifiable, Hashable {
    let id: String
    let title: String
    let channel: String
    let durationText: String?
    let duration: Double?

    var thumbnailURL: URL? { URL(string: "https://i.ytimg.com/vi/\(id)/mqdefault.jpg") }
}

enum YouTubeSearch {
    private static let clientVersion = "2.20241201.00.00"

    /// Searches YouTube through the public InnerTube endpoint the website uses. No API key needed.
    static func search(_ query: String) async throws -> [VideoResult] {
        var req = URLRequest(url: URL(string: "https://www.youtube.com/youtubei/v1/search?prettyPrint=false")!)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1", forHTTPHeaderField: "User-Agent")
        let body: [String: Any] = [
            "context": ["client": ["clientName": "WEB", "clientVersion": clientVersion, "hl": "en", "gl": "US"]],
            "query": query,
            "params": "EgIQAQ%3D%3D" // videos only
        ]
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, resp) = try await URLSession.shared.data(for: req)
        if let http = resp as? HTTPURLResponse, http.statusCode != 200 { throw OffbeatError.network(http.statusCode) }
        guard let json = try? JSONSerialization.jsonObject(with: data) else { throw OffbeatError.parse("search results") }

        var renderers: [[String: Any]] = []
        collect(json, key: "videoRenderer", into: &renderers)

        var seen = Set<String>()
        return renderers.compactMap { r -> VideoResult? in
            guard let id = r["videoId"] as? String, !seen.contains(id) else { return nil }
            seen.insert(id)
            let title = runsText(r["title"]) ?? "Untitled"
            let channel = runsText(r["ownerText"]) ?? runsText(r["longBylineText"]) ?? ""
            let lengthText = (r["lengthText"] as? [String: Any])?["simpleText"] as? String
            // Skip live streams (no length).
            guard lengthText != nil else { return nil }
            return VideoResult(id: id, title: title, channel: channel, durationText: lengthText, duration: parseDuration(lengthText))
        }
    }

    private static func collect(_ obj: Any, key: String, into out: inout [[String: Any]]) {
        if let dict = obj as? [String: Any] {
            if let match = dict[key] as? [String: Any] {
                out.append(match)
                return
            }
            for v in dict.values { collect(v, key: key, into: &out) }
        } else if let arr = obj as? [Any] {
            for v in arr { collect(v, key: key, into: &out) }
        }
    }

    private static func runsText(_ obj: Any?) -> String? {
        guard let dict = obj as? [String: Any] else { return nil }
        if let s = dict["simpleText"] as? String { return s }
        if let runs = dict["runs"] as? [[String: Any]] {
            let s = runs.compactMap { $0["text"] as? String }.joined()
            return s.isEmpty ? nil : s
        }
        return nil
    }

    /// Pulls an 11-character video ID out of any common YouTube link shape.
    static func videoID(from text: String) -> String? {
        let s = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard s.contains("youtu") else { return nil }
        let pattern = #"(?:v=|youtu\.be/|/shorts/|/embed/|/live/|/v/)([A-Za-z0-9_-]{11})"#
        guard let re = try? NSRegularExpression(pattern: pattern),
              let m = re.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)),
              let r = Range(m.range(at: 1), in: s) else { return nil }
        return String(s[r])
    }

    /// Title + channel for a single video via oEmbed.
    static func info(for id: String) async -> VideoResult {
        let fallback = VideoResult(id: id, title: "YouTube video \(id)", channel: "", durationText: nil, duration: nil)
        var comps = URLComponents(string: "https://www.youtube.com/oembed")!
        comps.queryItems = [
            URLQueryItem(name: "url", value: "https://www.youtube.com/watch?v=\(id)"),
            URLQueryItem(name: "format", value: "json")
        ]
        guard let url = comps.url,
              let data = try? await URLSession.shared.data(from: url).0,
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return fallback }
        return VideoResult(id: id,
                           title: obj["title"] as? String ?? fallback.title,
                           channel: obj["author_name"] as? String ?? "",
                           durationText: nil, duration: nil)
    }
}

enum MetadataCleaner {
    private static let noise = #"\s*[\(\[\{][^\)\]\}]*(official|video|audio|lyric|visuali[sz]er|\bhd\b|\bhq\b|\b4k\b|\bmv\b|m/v|letra|clip|music video|explicit|remaster)[^\)\]\}]*[\)\]\}]"#

    /// Turns "Artist - Song (Official Video)" + channel into a clean (title, artist).
    static func split(youtubeTitle: String, channel: String) -> (title: String, artist: String) {
        var t = youtubeTitle
        if let re = try? NSRegularExpression(pattern: noise, options: [.caseInsensitive]) {
            t = re.stringByReplacingMatches(in: t, range: NSRange(t.startIndex..., in: t), withTemplate: "")
        }
        if let bar = t.range(of: " | ") { t = String(t[..<bar.lowerBound]) }
        t = t.replacingOccurrences(of: "\"", with: "").trimmingCharacters(in: .whitespaces)

        let cleanChannel = channel
            .replacingOccurrences(of: " - Topic", with: "")
            .replacingOccurrences(of: "VEVO", with: "")
            .replacingOccurrences(of: "Official", with: "")
            .trimmingCharacters(in: .whitespaces)

        for sep in [" - ", " – ", " — ", " ~ "] {
            if let r = t.range(of: sep) {
                let artist = t[..<r.lowerBound].trimmingCharacters(in: .whitespaces)
                let title = t[r.upperBound...].trimmingCharacters(in: .whitespaces)
                if !artist.isEmpty, !title.isEmpty { return (title, artist) }
            }
        }
        return (t.isEmpty ? youtubeTitle : t, cleanChannel.isEmpty ? "Unknown Artist" : cleanChannel)
    }
}
