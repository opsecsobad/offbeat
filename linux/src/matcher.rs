//! Finds the YouTube upload of a specific song (e.g. a Spotify track).
//!
//! 1. YouTube Music song search first: official audio with structured title / artists /
//!    length, so the right track is picked by name instead of guessed.
//! 2. Regular YouTube search as a fallback, accepting only uploads whose title contains
//!    the song's own words, by the right artist, at about the right length.
//!
//! Returns None when nothing is a confident match: saving nothing beats saving the wrong song.

use crate::model::{format_time, parse_duration};
use crate::spotify::SpotifyTrack;
use crate::youtube::{self, VideoResult, HTTP};
use anyhow::{anyhow, Result};
use regex::Regex;
use serde_json::{json, Value};
use std::collections::HashSet;
use std::sync::LazyLock;
use unicode_normalization::UnicodeNormalization;

const NOISE: &str = "official video audio lyric lyrics lyricvideo visualizer visualiser music musicvideo hd hq 4k mv m v clip letra letras \
videoclip oficial officiel ufficiale prod prodby by ft feat featuring with x vs the a explicit clean version original topic remastered remaster";

static NOISE_SET: LazyLock<HashSet<&'static str>> = LazyLock::new(|| NOISE.split_whitespace().collect());

const BAD_WORDS: [&str; 26] = [
    "live", "remix", "cover", "slowed", "sped up", "speed up", "reverb", "8d", "karaoke", "instrumental", "nightcore", "1 hour",
    "1hour", "loop", "reaction", "tutorial", "acoustic", "piano", "bass boosted", "extended", "mashup", "megamix", "medley",
    "concert", "performance", "cut",
];

pub fn best_match(track: &SpotifyTrack) -> Result<Option<VideoResult>> {
    let artists: Vec<String> = track.artist.split(',').map(|a| a.trim().to_string()).filter(|a| !a.is_empty()).collect();
    let (core, feats) = split_feat(&clean_version(&track.title));
    let mut all_artists = artists.clone();
    for f in feats {
        if !all_artists.iter().any(|a| fold(a) == fold(&f)) {
            all_artists.push(f);
        }
    }
    let main = artists.first().cloned().unwrap_or_else(|| track.artist.clone());
    let extras: Vec<String> = all_artists.iter().filter(|a| fold(a) != fold(&main)).cloned().collect();
    let mut want = tokens(&core);
    if want.is_empty() {
        want = tokens(&track.title);
    }
    let target = (track.duration_ms > 0).then(|| track.duration_ms as f64 / 1000.0);

    // 1. YouTube Music songs.
    let mut best: Option<(f64, VideoResult)> = None;
    for r in search_music(&format!("{main} {core}")).unwrap_or_default().into_iter().take(10) {
        let (r_core, r_feats) = split_feat(&clean_version(&r.title));
        let rt = tokens(&r_core);
        let (rec, prec) = (coverage(&want, &rt), coverage(&rt, &want));
        let sim = if rec + prec == 0.0 { 0.0 } else { 2.0 * rec * prec / (rec + prec) };
        let cand_tokens: Vec<String> = r.artists.iter().chain(r_feats.iter()).flat_map(|a| tokens(a)).collect();
        let main_ok = artist_present(&main, &cand_tokens) || r.artists.iter().any(|a| artist_present(a, &tokens(&main)));
        let diff = duration_diff(r.duration, target);
        let cand_artists: Vec<String> = r.artists.iter().chain(r_feats.iter()).cloned().collect();
        let score = sim * 100.0 - duration_penalty(diff) - bad_penalty(&r.title, &track.title)
            + if main_ok { 10.0 } else { -40.0 }
            + feat_score(&extras, &cand_artists, true);
        let ok = sim >= 0.8 && main_ok && diff.unwrap_or(0.0) <= 25.0;
        if ok && best.as_ref().map(|b| score > b.0).unwrap_or(true) {
            best = Some((
                score,
                VideoResult {
                    id: r.video_id,
                    title: r.title,
                    channel: r.artists.join(", "),
                    duration_text: r.duration.map(format_time),
                    duration: r.duration,
                },
            ));
        }
    }
    if let Some((_, v)) = best {
        return Ok(Some(v));
    }

    // 2. Regular YouTube, strict on the song's own words.
    let artist_tokens: HashSet<String> = all_artists.iter().flat_map(|a| tokens(a)).collect();
    for query in [format!("{main} {core}"), format!("{} {core} audio", track.artist)] {
        let results = youtube::search(&query).unwrap_or_default();
        for r in results.into_iter().take(15) {
            let vt = tokens(&strip_noise_brackets(&clean_version(&r.title)));
            let channel = tokens(&r.channel);
            let rec = coverage(&want, &vt);
            let extra = vt
                .iter()
                .filter(|t| {
                    !NOISE_SET.contains(t.as_str())
                        && !t.chars().all(|c| c.is_numeric())
                        && !artist_tokens.contains(*t)
                        && !want.iter().any(|w| token_equal(t, w))
                })
                .count();
            let mut hay = vt.clone();
            hay.extend(channel);
            let main_ok = artist_present(&main, &hay);
            let diff = duration_diff(r.duration, target);
            let mut score =
                rec * 100.0 - (extra.min(6) as f64) * 7.0 - duration_penalty(diff) - bad_penalty(&r.title, &track.title);
            score += if main_ok { 10.0 } else { -40.0 };
            if r.channel.to_lowercase().ends_with(" - topic") {
                score += 6.0;
            }
            score += feat_score(&extras, &[r.title.clone(), r.channel.clone()], false);
            let ok = rec >= 0.85 && main_ok && extra <= 3 && diff.unwrap_or(0.0) <= 30.0;
            if ok && best.as_ref().map(|b| score > b.0).unwrap_or(true) {
                best = Some((score, r));
            }
        }
        if best.is_some() {
            break;
        }
    }
    Ok(best.map(|(_, v)| v))
}

fn duration_diff(d: Option<f64>, target: Option<f64>) -> Option<f64> {
    Some((d? - target?).abs())
}

fn duration_penalty(diff: Option<f64>) -> f64 {
    match diff {
        None => 8.0,
        Some(d) if d <= 3.0 => 0.0,
        Some(d) if d <= 10.0 => (d - 3.0) * 0.6,
        Some(d) if d <= 30.0 => 4.2 + (d - 10.0) * 1.2,
        Some(d) => 28.2 + (d - 30.0) * 2.0,
    }
}

/// Penalises versions the user didn't ask for (live, remix, sped up…).
fn bad_penalty(candidate: &str, wanted: &str) -> f64 {
    let c = format!(" {} ", tokens(candidate).join(" "));
    let w = format!(" {} ", tokens(wanted).join(" "));
    BAD_WORDS.iter().filter(|b| c.contains(&format!(" {b} ")) && !w.contains(&format!(" {b} "))).count() as f64 * 30.0
}

/// Prefers the version with the same featured artists as the source track.
fn feat_score(extras: &[String], candidate: &[String], penalize_missing: bool) -> f64 {
    let have: Vec<String> = candidate.iter().flat_map(|c| tokens(c)).collect();
    extras.iter().map(|e| if artist_present(e, &have) { 6.0 } else if penalize_missing { -4.0 } else { 0.0 }).sum()
}

fn artist_present(artist: &str, text: &[String]) -> bool {
    let at: Vec<String> = tokens(artist).into_iter().filter(|t| t != "the" && t != "and").collect();
    !at.is_empty() && coverage(&at, text) >= 0.99
}

pub fn fold(s: &str) -> String {
    s.to_lowercase()
        .nfkd()
        .filter(|c| !unicode_normalization::char::is_combining_mark(*c))
        .collect::<String>()
        .replace('ß', "ss")
        .replace('ø', "o")
        .replace('ł', "l")
        .replace('đ', "d")
        .replace('&', " and ")
}

pub fn tokens(s: &str) -> Vec<String> {
    fold(s).split(|c: char| !c.is_alphanumeric()).filter(|t| !t.is_empty()).map(String::from).collect()
}

/// Exact, one typo apart for longer words, or one letter of difference at the end
/// ("shum" / "shume", "jon" / "jone"), which Albanian and other languages drop casually.
pub fn token_equal(a: &str, b: &str) -> bool {
    if a == b {
        return true;
    }
    if a.chars().all(|c| c.is_numeric()) || b.chars().all(|c| c.is_numeric()) {
        return false;
    }
    let (la, lb) = (a.chars().count(), b.chars().count());
    if la.min(lb) >= 4 && one_edit_apart(a, b) {
        return true;
    }
    la.min(lb) >= 3 && la.abs_diff(lb) == 1 && (a.starts_with(b) || b.starts_with(a))
}

fn one_edit_apart(a: &str, b: &str) -> bool {
    let (x, y): (Vec<char>, Vec<char>) = (a.chars().collect(), b.chars().collect());
    if x.len().abs_diff(y.len()) > 1 {
        return false;
    }
    if x.len() == y.len() {
        return x.iter().zip(&y).filter(|(p, q)| p != q).count() <= 1;
    }
    let (s, l) = if x.len() < y.len() { (x, y) } else { (y, x) };
    let mut i = 0;
    while i < s.len() && s[i] == l[i] {
        i += 1;
    }
    s[i..] == l[i + 1..]
}

/// Share of `want` words found in `have`, each word used once.
pub fn coverage(want: &[String], have: &[String]) -> f64 {
    if want.is_empty() {
        return 0.0;
    }
    let mut pool: Vec<&String> = have.iter().collect();
    let mut hits = 0;
    for w in want {
        if let Some(i) = pool.iter().position(|h| token_equal(w, h)) {
            hits += 1;
            pool.remove(i);
        }
    }
    hits as f64 / want.len() as f64
}

static FEAT_RE: LazyLock<Regex> =
    LazyLock::new(|| Regex::new(r"(?i)[\(\[]\s*(feat\.?|ft\.?|featuring|with|prod\.?|prod by)\s+([^\)\]]*)[\)\]]").unwrap());
static FEAT_TAIL_RE: LazyLock<Regex> = LazyLock::new(|| Regex::new(r"(?i)\s+(feat\.?|ft\.?|featuring)\s+(.*)$").unwrap());
static VERSION_DASH_RE: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(r"(?i)\s+-\s+(.*\b(remaster(ed)?|radio edit|single version|album version|mono|stereo|bonus track)\b.*|from\s+.*)$").unwrap()
});
static VERSION_BRACKET_RE: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(r"(?i)[\(\[][^\)\]]*\b(remaster(ed)?|radio edit|radio version|single version|album version|original mix|mono|stereo|bonus track)\b[^\)\]]*[\)\]]|[\(\[]\s*from\s[^\)\]]*[\)\]]").unwrap()
});
static SEP_RE: LazyLock<Regex> = LazyLock::new(|| Regex::new(r"(?i),|&| and | x ").unwrap());
static BRACKET_RE: LazyLock<Regex> = LazyLock::new(|| Regex::new(r"[\(\[\{][^\)\]\}]*[\)\]\}]").unwrap());

/// Drops version labels that don't change the song: "Song - Remastered 2011",
/// "Song (Radio Edit)", "Song (from the series …)" → "Song".
fn clean_version(s: &str) -> String {
    let a = VERSION_BRACKET_RE.replace_all(s, " ");
    VERSION_DASH_RE.replace(&a, "").trim().to_string()
}

/// "Song (feat. A & B)" → ("Song", ["A", "B"])
pub fn split_feat(title: &str) -> (String, Vec<String>) {
    let mut feats = vec![];
    let t = FEAT_RE
        .replace_all(title, |c: &regex::Captures| {
            feats.push(c[2].to_string());
            " ".to_string()
        })
        .to_string();
    let t = match FEAT_TAIL_RE.captures(&t) {
        Some(c) => {
            feats.push(c[2].to_string());
            t[..c.get(0).unwrap().start()].to_string()
        }
        None => t,
    };
    let names = feats.iter().flat_map(|f| SEP_RE.split(f).map(|n| n.trim().to_string()).collect::<Vec<_>>()).filter(|n| !n.is_empty()).collect();
    (t.trim().to_string(), names)
}

/// Drops brackets that only hold noise: "(Official Video)", "[Lyrics]", "(2019)".
fn strip_noise_brackets(s: &str) -> String {
    BRACKET_RE
        .replace_all(s, |c: &regex::Captures| {
            let inner = tokens(&c[0]);
            let noise = !inner.is_empty()
                && inner.iter().all(|t| NOISE_SET.contains(t.as_str()) || (t.len() == 4 && t.chars().all(|ch| ch.is_ascii_digit())));
            if noise { " ".to_string() } else { c[0].to_string() }
        })
        .to_string()
}

/// True when two titles name the same song.
pub fn same_song(a: &str, b: &str) -> bool {
    let x = tokens(&split_feat(a).0);
    let y = tokens(&split_feat(b).0);
    coverage(&x, &y) >= 0.8 && coverage(&y, &x) >= 0.8
}

// ---------- YouTube Music ----------

struct MusicSong {
    video_id: String,
    title: String,
    artists: Vec<String>,
    duration: Option<f64>,
}

fn search_music(query: &str) -> Result<Vec<MusicSong>> {
    let body = json!({
        "context": {"client": {"clientName": "WEB_REMIX", "clientVersion": "1.20241127.01.00", "hl": "en", "gl": "US"}},
        "query": query,
        "params": "EgWKAQIIAWoMEA4QChADEAQQCRAF"
    });
    let resp = HTTP
        .post("https://music.youtube.com/youtubei/v1/search?prettyPrint=false")
        .header("Origin", "https://music.youtube.com")
        .json(&body)
        .send()?;
    if !resp.status().is_success() {
        return Err(anyhow!("YouTube Music search failed (HTTP {})", resp.status().as_u16()));
    }
    let v: Value = resp.json()?;
    let mut items = vec![];
    collect(&v, &mut items);
    Ok(items.into_iter().filter_map(parse_item).collect())
}

fn collect<'a>(v: &'a Value, out: &mut Vec<&'a Value>) {
    match v {
        Value::Object(map) => {
            if let Some(item) = map.get("musicResponsiveListItemRenderer") {
                out.push(item);
                return;
            }
            map.values().for_each(|c| collect(c, out));
        }
        Value::Array(a) => a.iter().for_each(|c| collect(c, out)),
        _ => {}
    }
}

fn page_type(run: &Value) -> Option<&str> {
    run.pointer("/navigationEndpoint/browseEndpoint/browseEndpointContextSupportedConfigs/browseEndpointContextMusicConfig/pageType")?
        .as_str()
}

fn parse_item(item: &Value) -> Option<MusicSong> {
    let runs = |col: usize| -> Vec<&Value> {
        item.pointer(&format!("/flexColumns/{col}/musicResponsiveListItemFlexColumnRenderer/text/runs"))
            .and_then(|r| r.as_array())
            .map(|a| a.iter().collect())
            .unwrap_or_default()
    };
    let title_runs = runs(0);
    let title: String = title_runs.iter().filter_map(|r| r["text"].as_str()).collect();
    let video_id = item
        .pointer("/playlistItemData/videoId")
        .and_then(|v| v.as_str())
        .or_else(|| title_runs.iter().find_map(|r| r.pointer("/navigationEndpoint/watchEndpoint/videoId")?.as_str()))?
        .to_string();
    if title.is_empty() {
        return None;
    }
    let meta = runs(1);
    let mut artists: Vec<String> =
        meta.iter().filter(|r| page_type(r) == Some("MUSIC_PAGE_TYPE_ARTIST")).filter_map(|r| r["text"].as_str().map(String::from)).collect();
    let texts: Vec<&str> = meta.iter().filter_map(|r| r["text"].as_str()).collect();
    if artists.is_empty() {
        if let Some(first) = texts.first() {
            if *first == "Song" || *first == "Video" {
                if let Some(a) = texts.get(2) {
                    artists.push(a.to_string());
                }
            } else {
                artists.push(first.to_string());
            }
        }
    }
    let duration = texts.iter().rev().find(|t| t.contains(':') && t.replace(':', "").chars().all(|c| c.is_ascii_digit())).and_then(|t| parse_duration(t));
    Some(MusicSong { video_id, title, artists, duration })
}

#[cfg(test)]
mod tests {
    use super::*;

    fn track(title: &str, artist: &str, ms: u64) -> SpotifyTrack {
        SpotifyTrack { title: title.into(), artist: artist.into(), duration_ms: ms }
    }

    #[test]
    fn words() {
        assert!(token_equal("jon", "jan") == false);
        assert!(token_equal("shum", "shume"));
        assert!(same_song("100 Opps Nuk Jan Shum (feat. Ago)", "100 Opps Nuk Jan Shum"));
        assert!(!same_song("Nelly Kelly", "100 Opps Nuk Jan Shum"));
        assert_eq!(clean_version("Alors on danse (Radio Edit)"), "Alors on danse");
        assert_eq!(clean_version("Bohemian Rhapsody - Remastered 2011"), "Bohemian Rhapsody");
    }

    /// Hits YouTube: `cargo test --release -- --ignored`
    #[test]
    #[ignore]
    fn live() {
        let cases = [
            ("100 Opps Nuk Jon Shum", "Buta", 161_000, Some("7yYmv_ioSn4")),
            ("Tornado", "Elita 5", 258_000, Some("kN87ouXSTaM")),
            ("Zorbalina Quexotic Mirrors", "Buta", 170_000, None),
            ("Tornado", "Buta", 180_000, None),
        ];
        for (t, a, ms, want) in cases {
            let got = best_match(&track(t, a, ms)).unwrap();
            println!("{a} - {t} -> {:?}", got.as_ref().map(|v| (&v.id, &v.title)));
            assert_eq!(got.map(|v| v.id).as_deref(), want);
        }
    }
}
