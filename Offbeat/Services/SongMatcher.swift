import Foundation

/// Finds the YouTube upload of a specific song (e.g. a Spotify track).
///
/// 1. YouTube Music's song search first: it returns official audio with structured
///    title / artists / length, so the right track can be picked by name instead of guessed.
/// 2. Regular YouTube search as a fallback, accepting only uploads whose title contains
///    the song's own words, by the right artist, at about the right length.
///
/// When nothing is a confident match it returns nil. Saving nothing is better than
/// saving the wrong song.
enum SongMatcher {
    struct Match {
        let video: VideoResult
        let source: String
    }

    static func match(title: String, artist: String, durationMs: Int) async throws -> Match? {
        let artists = artist.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        let (core, feats) = splitFeat(cleanVersion(title))
        let allArtists = artists + feats.filter { f in !artists.contains { fold($0) == fold(f) } }
        let main = artists.first ?? artist
        let extras = allArtists.filter { fold($0) != fold(main) }
        var want = tokens(core)
        if want.isEmpty { want = tokens(title) }
        let target = durationMs > 0 ? Double(durationMs) / 1000 : nil

        // 1. YouTube Music songs.
        var best: (score: Double, match: Match)?
        let music = (try? await YouTubeMusic.searchSongs("\(main) \(core)")) ?? []
        for r in music.prefix(10) {
            let (rCore, rFeats) = splitFeat(cleanVersion(r.title))
            let rt = tokens(rCore)
            let rec = coverage(want, in: rt)
            let prec = coverage(rt, in: want)
            let sim = rec + prec == 0 ? 0 : 2 * rec * prec / (rec + prec)
            let candidateArtistTokens = (r.artists + rFeats).flatMap { tokens($0) }
            let mainOK = artistPresent(main, in: candidateArtistTokens)
                || r.artists.contains { artistPresent($0, in: tokens(main)) }
            let diff = durationDiff(r.duration, target)
            let score = sim * 100 - durationPenalty(diff) - badPenalty(r.title, wanted: title) + (mainOK ? 10 : -40)
                + featScore(extras, candidate: r.artists + rFeats)
            let ok = sim >= 0.8 && mainOK && (diff ?? 0) <= 25
            if ok, score > (best?.score ?? -.infinity) {
                let video = VideoResult(id: r.videoID, title: r.title, channel: r.artists.joined(separator: ", "),
                                        durationText: r.duration.map(formatTime), duration: r.duration)
                best = (score, Match(video: video, source: "YouTube Music"))
            }
        }
        if let best { return best.match }

        // 2. Regular YouTube, strict on the song's own words.
        let artistTokens = Set(allArtists.flatMap { tokens($0) })
        for query in ["\(main) \(core)", "\(artist) \(core) audio"] {
            let results = (try? await YouTubeSearch.search(query)) ?? []
            for r in results.prefix(15) {
                let vt = tokens(stripNoiseBrackets(cleanVersion(r.title)))
                let channel = tokens(r.channel)
                let rec = coverage(want, in: vt)
                let extra = vt.filter { t in
                    !noise.contains(t) && !t.allSatisfy(\.isNumber) && !artistTokens.contains(t) && !want.contains { tokenEqual(t, $0) }
                }
                let mainOK = artistPresent(main, in: vt + channel)
                let diff = durationDiff(r.duration, target)
                var score = rec * 100 - Double(min(extra.count, 6)) * 7 - durationPenalty(diff) - badPenalty(r.title, wanted: title)
                score += mainOK ? 10 : -40
                if r.channel.lowercased().hasSuffix(" - topic") { score += 6 }
                score += featScore(extras, candidate: [r.title, r.channel], penalizeMissing: false)
                let ok = rec >= 0.85 && mainOK && extra.count <= 3 && (diff ?? 0) <= 30
                if ok, score > (best?.score ?? -.infinity) {
                    best = (score, Match(video: r, source: "YouTube"))
                }
            }
            if best != nil { break }
        }
        return best?.match
    }

    // MARK: Scoring pieces

    static let noise: Set<String> = Set("""
    official video audio lyric lyrics lyricvideo visualizer visualiser music musicvideo hd hq 4k mv m v clip letra letras \
    videoclip oficial officiel ufficiale prod prodby by ft feat featuring with x vs the a explicit clean version original \
    topic remastered remaster
    """.split(separator: " ").map(String.init))

    static let badWords = ["live", "remix", "cover", "slowed", "sped up", "speed up", "reverb", "8d", "karaoke",
                           "instrumental", "nightcore", "1 hour", "1hour", "loop", "reaction", "tutorial", "acoustic",
                           "piano", "bass boosted", "extended", "mashup", "megamix", "medley", "concert", "performance", "cut"]

    static func durationDiff(_ d: Double?, _ target: Double?) -> Double? {
        guard let d, let target else { return nil }
        return abs(d - target)
    }

    static func durationPenalty(_ diff: Double?) -> Double {
        guard let diff else { return 8 }
        if diff <= 3 { return 0 }
        if diff <= 10 { return (diff - 3) * 0.6 }
        if diff <= 30 { return 4.2 + (diff - 10) * 1.2 }
        return 28.2 + (diff - 30) * 2
    }

    /// Penalises versions the user didn't ask for (live, remix, sped up…).
    static func badPenalty(_ candidate: String, wanted: String) -> Double {
        let c = " " + tokens(candidate).joined(separator: " ") + " "
        let w = " " + tokens(wanted).joined(separator: " ") + " "
        return Double(badWords.filter { c.contains(" \($0) ") && !w.contains(" \($0) ") }.count) * 30
    }

    /// Prefers the version with the same featured artists as the source track.
    static func featScore(_ extras: [String], candidate: [String], penalizeMissing: Bool = true) -> Double {
        let have = candidate.flatMap { tokens($0) }
        return extras.reduce(0) { sum, e in
            artistPresent(e, in: have) ? sum + 6 : (penalizeMissing ? sum - 4 : sum)
        }
    }

    static func artistPresent(_ artist: String, in text: [String]) -> Bool {
        let at = tokens(artist).filter { $0 != "the" && $0 != "and" }
        return !at.isEmpty && coverage(at, in: text) >= 0.99
    }

    // MARK: Text normalisation

    static func fold(_ s: String) -> String {
        s.lowercased()
            .folding(options: [.diacriticInsensitive, .widthInsensitive], locale: Locale(identifier: "en_US"))
            .replacingOccurrences(of: "ß", with: "ss")
            .replacingOccurrences(of: "ø", with: "o")
            .replacingOccurrences(of: "ł", with: "l")
            .replacingOccurrences(of: "đ", with: "d")
            .replacingOccurrences(of: "&", with: " and ")
    }

    static func tokens(_ s: String) -> [String] {
        fold(s).split(whereSeparator: { !($0.isLetter || $0.isNumber) }).map(String.init)
    }

    /// Exact, or one typo apart for longer words, or one letter of difference at the end
    /// ("shum" / "shume", "jon" / "jone") which Albanian and other languages drop casually.
    static func tokenEqual(_ a: String, _ b: String) -> Bool {
        if a == b { return true }
        if a.allSatisfy(\.isNumber) || b.allSatisfy(\.isNumber) { return false }
        if min(a.count, b.count) >= 4 && oneEditApart(a, b) { return true }
        if min(a.count, b.count) >= 3 && abs(a.count - b.count) == 1 && (a.hasPrefix(b) || b.hasPrefix(a)) { return true }
        return false
    }

    static func oneEditApart(_ a: String, _ b: String) -> Bool {
        let x = Array(a), y = Array(b)
        if abs(x.count - y.count) > 1 { return false }
        if x.count == y.count { return zip(x, y).filter { $0 != $1 }.count <= 1 }
        let (s, l) = x.count < y.count ? (x, y) : (y, x)
        var i = 0
        while i < s.count && s[i] == l[i] { i += 1 }
        return Array(s[i...]) == Array(l[(i + 1)...])
    }

    /// Share of `want` words found in `have`, each word used once.
    static func coverage(_ want: [String], in have: [String]) -> Double {
        guard !want.isEmpty else { return 0 }
        var pool = have
        var hits = 0
        for w in want {
            if let i = pool.firstIndex(where: { tokenEqual(w, $0) }) {
                hits += 1
                pool.remove(at: i)
            }
        }
        return Double(hits) / Double(want.count)
    }

    private static let featRegex = try! NSRegularExpression(
        pattern: #"[\(\[]\s*(feat\.?|ft\.?|featuring|with|prod\.?|prod by)\s+([^\)\]]*)[\)\]]"#, options: [.caseInsensitive])
    private static let featTailRegex = try! NSRegularExpression(
        pattern: #"\s+(feat\.?|ft\.?|featuring)\s+(.*)$"#, options: [.caseInsensitive])
    private static let versionDashRegex = try! NSRegularExpression(
        pattern: #"\s+-\s+(.*\b(remaster(ed)?|radio edit|single version|album version|mono|stereo|bonus track)\b.*|from\s+.*)$"#,
        options: [.caseInsensitive])
    private static let versionBracketRegex = try! NSRegularExpression(
        pattern: #"[\(\[][^\)\]]*\b(remaster(ed)?|radio edit|radio version|single version|album version|original mix|mono|stereo|bonus track)\b[^\)\]]*[\)\]]|[\(\[]\s*from\s[^\)\]]*[\)\]]"#,
        options: [.caseInsensitive])
    private static let bracketRegex = try! NSRegularExpression(pattern: #"[\(\[\{][^\)\]\}]*[\)\]\}]"#)

    /// Drops version labels that don't change the song: "Song - Remastered 2011",
    /// "Song (Radio Edit)", "Song (from the series …)" → "Song".
    static func cleanVersion(_ s: String) -> String {
        let a = versionBracketRegex.stringByReplacingMatches(in: s, range: NSRange(s.startIndex..., in: s), withTemplate: " ")
        let b = versionDashRegex.stringByReplacingMatches(in: a, range: NSRange(a.startIndex..., in: a), withTemplate: "")
        return b.trimmingCharacters(in: .whitespaces)
    }

    /// "Song (feat. A & B)" → ("Song", ["A", "B"])
    static func splitFeat(_ title: String) -> (String, [String]) {
        var feats: [String] = []
        var t = title
        for m in featRegex.matches(in: t, range: NSRange(t.startIndex..., in: t)).reversed() {
            if let names = Range(m.range(at: 2), in: t) { feats.append(String(t[names])) }
            if let whole = Range(m.range, in: t) { t.replaceSubrange(whole, with: " ") }
        }
        if let m = featTailRegex.firstMatch(in: t, range: NSRange(t.startIndex..., in: t)),
           let names = Range(m.range(at: 2), in: t), let whole = Range(m.range, in: t) {
            feats.append(String(t[names]))
            t.removeSubrange(whole)
        }
        let separators = try! NSRegularExpression(pattern: #",|&| and | x "#, options: [.caseInsensitive])
        let names = feats.flatMap { f -> [String] in
            let marked = separators.stringByReplacingMatches(in: f, range: NSRange(f.startIndex..., in: f), withTemplate: "|")
            return marked.split(separator: "|").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        }
        return (t.trimmingCharacters(in: .whitespaces), names)
    }

    /// Drops brackets that only hold noise: "(Official Video)", "[Lyrics]", "(2019)".
    static func stripNoiseBrackets(_ s: String) -> String {
        var out = s
        for m in bracketRegex.matches(in: s, range: NSRange(s.startIndex..., in: s)).reversed() {
            guard let r = Range(m.range, in: out) else { continue }
            let inner = tokens(String(out[r]))
            if !inner.isEmpty && inner.allSatisfy({ noise.contains($0) || ($0.count == 4 && $0.allSatisfy(\.isNumber)) }) {
                out.replaceSubrange(r, with: " ")
            }
        }
        return out
    }
}

/// YouTube Music search through the InnerTube API its web app uses.
enum YouTubeMusic {
    struct Song {
        let videoID: String
        let title: String
        let artists: [String]
        let album: String?
        let duration: Double?
    }

    static func searchSongs(_ query: String) async throws -> [Song] {
        var req = URLRequest(url: URL(string: "https://music.youtube.com/youtubei/v1/search?prettyPrint=false")!)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("https://music.youtube.com", forHTTPHeaderField: "Origin")
        req.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15", forHTTPHeaderField: "User-Agent")
        let body: [String: Any] = [
            "context": ["client": ["clientName": "WEB_REMIX", "clientVersion": "1.20241127.01.00", "hl": "en", "gl": "US"]],
            "query": query,
            "params": "EgWKAQIIAWoMEA4QChADEAQQCRAF" // songs only
        ]
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        req.timeoutInterval = 20
        let (data, resp) = try await URLSession.shared.data(for: req)
        if let http = resp as? HTTPURLResponse, http.statusCode != 200 { throw OffbeatError.network(http.statusCode) }
        guard let json = try? JSONSerialization.jsonObject(with: data) else { throw OffbeatError.parse("YouTube Music results") }

        var items: [[String: Any]] = []
        collect(json, into: &items)
        return items.compactMap(parse)
    }

    private static func collect(_ obj: Any, into out: inout [[String: Any]]) {
        if let d = obj as? [String: Any] {
            if let item = d["musicResponsiveListItemRenderer"] as? [String: Any] {
                out.append(item)
                return
            }
            for v in d.values { collect(v, into: &out) }
        } else if let a = obj as? [Any] {
            for v in a { collect(v, into: &out) }
        }
    }

    private static func runs(_ item: [String: Any], column: Int) -> [[String: Any]] {
        guard let cols = item["flexColumns"] as? [[String: Any]], cols.indices.contains(column),
              let renderer = cols[column]["musicResponsiveListItemFlexColumnRenderer"] as? [String: Any],
              let text = renderer["text"] as? [String: Any],
              let runs = text["runs"] as? [[String: Any]] else { return [] }
        return runs
    }

    private static func pageType(_ run: [String: Any]) -> String? {
        let nav = run["navigationEndpoint"] as? [String: Any]
        let browse = nav?["browseEndpoint"] as? [String: Any]
        let configs = browse?["browseEndpointContextSupportedConfigs"] as? [String: Any]
        let music = configs?["browseEndpointContextMusicConfig"] as? [String: Any]
        return music?["pageType"] as? String
    }

    private static func parse(_ item: [String: Any]) -> Song? {
        let titleRuns = runs(item, column: 0)
        let title = titleRuns.compactMap { $0["text"] as? String }.joined()
        var videoID = (item["playlistItemData"] as? [String: Any])?["videoId"] as? String
        if videoID == nil {
            for r in titleRuns {
                let watch = (r["navigationEndpoint"] as? [String: Any])?["watchEndpoint"] as? [String: Any]
                if let id = watch?["videoId"] as? String { videoID = id }
            }
        }
        guard let videoID, !title.isEmpty else { return nil }

        let meta = runs(item, column: 1)
        var artists = meta.filter { pageType($0) == "MUSIC_PAGE_TYPE_ARTIST" }.compactMap { $0["text"] as? String }
        let album = meta.first { pageType($0) == "MUSIC_PAGE_TYPE_ALBUM" }?["text"] as? String
        let texts = meta.compactMap { $0["text"] as? String }
        if artists.isEmpty, let first = texts.first {
            artists = (first == "Song" || first == "Video") ? (texts.count > 2 ? [texts[2]] : []) : [first]
        }
        let durationText = texts.last { t in t.contains(":") && t.replacingOccurrences(of: ":", with: "").allSatisfy(\.isNumber) }
        return Song(videoID: videoID, title: title, artists: artists, album: album, duration: durationText.flatMap(parseDuration))
    }
}
