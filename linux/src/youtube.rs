use crate::model::parse_duration;
use anyhow::{anyhow, Result};
use regex::Regex;
use serde_json::{json, Value};
use std::sync::LazyLock;
use std::time::Duration;

pub const UA: &str = "Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0 Safari/537.36";

pub static HTTP: LazyLock<reqwest::blocking::Client> = LazyLock::new(|| {
    reqwest::blocking::Client::builder()
        .user_agent(UA)
        .timeout(Duration::from_secs(30))
        .build()
        .expect("http client")
});

#[derive(Clone, Debug)]
pub struct VideoResult {
    pub id: String,
    pub title: String,
    pub channel: String,
    pub duration_text: Option<String>,
    pub duration: Option<f64>,
}

impl VideoResult {
    pub fn thumbnail_url(&self) -> String {
        format!("https://i.ytimg.com/vi/{}/mqdefault.jpg", self.id)
    }
}

/// Searches YouTube through the public InnerTube endpoint the website uses.
pub fn search(query: &str) -> Result<Vec<VideoResult>> {
    let body = json!({
        "context": {"client": {"clientName": "WEB", "clientVersion": "2.20241201.00.00", "hl": "en", "gl": "US"}},
        "query": query,
        "params": "EgIQAQ%3D%3D"
    });
    let resp = HTTP
        .post("https://www.youtube.com/youtubei/v1/search?prettyPrint=false")
        .json(&body)
        .send()?;
    if !resp.status().is_success() {
        return Err(anyhow!("YouTube search failed (HTTP {})", resp.status().as_u16()));
    }
    let v: Value = resp.json()?;
    let mut renderers = vec![];
    collect(&v, "videoRenderer", &mut renderers);

    let mut seen = std::collections::HashSet::new();
    Ok(renderers
        .into_iter()
        .filter_map(|r| {
            let id = r.get("videoId")?.as_str()?.to_string();
            if !seen.insert(id.clone()) {
                return None;
            }
            let length = r.get("lengthText").and_then(|l| l.get("simpleText")).and_then(|s| s.as_str())?.to_string();
            Some(VideoResult {
                id,
                title: runs_text(r.get("title")).unwrap_or_else(|| "Untitled".into()),
                channel: runs_text(r.get("ownerText")).or_else(|| runs_text(r.get("longBylineText"))).unwrap_or_default(),
                duration: parse_duration(&length),
                duration_text: Some(length),
            })
        })
        .collect())
}

fn collect<'a>(v: &'a Value, key: &str, out: &mut Vec<&'a Value>) {
    match v {
        Value::Object(map) => {
            if let Some(found) = map.get(key) {
                if found.is_object() {
                    out.push(found);
                    return;
                }
            }
            for child in map.values() {
                collect(child, key, out);
            }
        }
        Value::Array(arr) => {
            for child in arr {
                collect(child, key, out);
            }
        }
        _ => {}
    }
}

fn runs_text(v: Option<&Value>) -> Option<String> {
    let v = v?;
    if let Some(s) = v.get("simpleText").and_then(|s| s.as_str()) {
        return Some(s.into());
    }
    let runs = v.get("runs")?.as_array()?;
    let s: String = runs.iter().filter_map(|r| r.get("text").and_then(|t| t.as_str())).collect();
    (!s.is_empty()).then_some(s)
}

static ID_RE: LazyLock<Regex> =
    LazyLock::new(|| Regex::new(r"(?:v=|youtu\.be/|/shorts/|/embed/|/live/|/v/)([A-Za-z0-9_-]{11})").unwrap());

pub fn video_id(text: &str) -> Option<String> {
    let t = text.trim();
    if !t.contains("youtu") {
        return None;
    }
    ID_RE.captures(t).map(|c| c[1].to_string())
}

/// Title + channel for a single video via oEmbed.
pub fn info(id: &str) -> VideoResult {
    let fallback = VideoResult {
        id: id.into(),
        title: format!("YouTube video {id}"),
        channel: String::new(),
        duration_text: None,
        duration: None,
    };
    let url = format!("https://www.youtube.com/oembed?url=https://www.youtube.com/watch?v={id}&format=json");
    let Ok(resp) = HTTP.get(url).send() else { return fallback };
    let Ok(v) = resp.json::<Value>() else { return fallback };
    VideoResult {
        title: v["title"].as_str().map(String::from).unwrap_or(fallback.title.clone()),
        channel: v["author_name"].as_str().unwrap_or("").into(),
        ..fallback
    }
}

static NOISE_RE: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(r"(?i)\s*[\(\[\{][^\)\]\}]*(official|video|audio|lyric|visuali[sz]er|\bhd\b|\bhq\b|\b4k\b|\bmv\b|m/v|letra|clip|music video|explicit|remaster)[^\)\]\}]*[\)\]\}]").unwrap()
});

/// Turns "Artist - Song (Official Video)" + channel into a clean (title, artist).
pub fn clean_metadata(youtube_title: &str, channel: &str) -> (String, String) {
    let mut t = NOISE_RE.replace_all(youtube_title, "").to_string();
    if let Some(i) = t.find(" | ") {
        t.truncate(i);
    }
    let t = t.replace('"', "").trim().to_string();
    let ch = channel.replace(" - Topic", "").replace("VEVO", "").replace("Official", "").trim().to_string();

    for sep in [" - ", " – ", " — ", " ~ "] {
        if let Some(i) = t.find(sep) {
            let artist = t[..i].trim();
            let title = t[i + sep.len()..].trim();
            if !artist.is_empty() && !title.is_empty() {
                return (title.into(), artist.into());
            }
        }
    }
    (
        if t.is_empty() { youtube_title.into() } else { t },
        if ch.is_empty() { "Unknown Artist".into() } else { ch },
    )
}
