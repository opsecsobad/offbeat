use crate::youtube::HTTP;
use anyhow::{anyhow, Result};
use regex::Regex;
use serde_json::Value;
use std::sync::LazyLock;

#[derive(Clone, Debug)]
pub struct SpotifyTrack {
    pub title: String,
    pub artist: String,
    pub duration_ms: u64,
}

pub fn is_link(text: &str) -> bool {
    let s = text.to_lowercase();
    s.contains("open.spotify.com") || s.contains("spotify.link") || s.contains("spotify.app.link") || s.starts_with("spotify:")
}

static LINK_RE: LazyLock<Regex> = LazyLock::new(|| Regex::new(r"(playlist|album|track)[/:]([A-Za-z0-9]{22})").unwrap());

fn extract(s: &str) -> Option<(String, String)> {
    LINK_RE.captures(s).map(|c| (c[1].to_string(), c[2].to_string()))
}

fn resolve(link: &str) -> Result<(String, String)> {
    let link = link.trim();
    if let Some(found) = extract(link) {
        return Ok(found);
    }
    // Short links (spotify.link/...) redirect to open.spotify.com.
    let resp = HTTP.get(link).send()?;
    if let Some(found) = extract(resp.url().as_str()) {
        return Ok(found);
    }
    let body = resp.text().unwrap_or_default();
    extract(&body).ok_or_else(|| anyhow!("That isn't a Spotify playlist, album or track link."))
}

/// Reads a public playlist / album / track through Spotify's embed page (no login or API key).
pub fn fetch(link: &str) -> Result<(String, Vec<SpotifyTrack>)> {
    let (kind, id) = resolve(link)?;
    let html = HTTP.get(format!("https://open.spotify.com/embed/{kind}/{id}")).send()?.text()?;
    let start_tag = r#"<script id="__NEXT_DATA__" type="application/json">"#;
    let start = html.find(start_tag).ok_or_else(|| anyhow!("Couldn't read the Spotify page."))? + start_tag.len();
    let end = html[start..].find("</script>").ok_or_else(|| anyhow!("Couldn't read the Spotify page."))? + start;
    let json: Value = serde_json::from_str(&html[start..end])?;

    if let Some(entity) = find(&json, &|v| v.get("trackList").map(|t| t.is_array()).unwrap_or(false)) {
        let name = entity["name"].as_str().or(entity["title"].as_str()).unwrap_or("Spotify Playlist").to_string();
        let tracks = entity["trackList"]
            .as_array()
            .unwrap()
            .iter()
            .filter_map(|t| {
                Some(SpotifyTrack {
                    title: t["title"].as_str()?.to_string(),
                    artist: t["subtitle"].as_str().unwrap_or("").replace('\u{a0}', " "),
                    duration_ms: t["duration"].as_u64().unwrap_or(0),
                })
            })
            .collect();
        return Ok((name, tracks));
    }
    if let Some(e) = find(&json, &|v| v["type"].as_str() == Some("track") && v.get("artists").is_some()) {
        let title = e["name"].as_str().or(e["title"].as_str()).unwrap_or("Track").to_string();
        let artists: Vec<&str> = e["artists"].as_array().map(|a| a.iter().filter_map(|x| x["name"].as_str()).collect()).unwrap_or_default();
        let track = SpotifyTrack { title: title.clone(), artist: artists.join(", "), duration_ms: e["duration"].as_u64().unwrap_or(0) };
        return Ok((title, vec![track]));
    }
    Err(anyhow!("Couldn't read the Spotify tracklist. Is the playlist public?"))
}

fn find<'a>(v: &'a Value, pred: &dyn Fn(&Value) -> bool) -> Option<&'a Value> {
    match v {
        Value::Object(map) => {
            if pred(v) {
                return Some(v);
            }
            map.values().find_map(|c| find(c, pred))
        }
        Value::Array(arr) => arr.iter().find_map(|c| find(c, pred)),
        _ => None,
    }
}
