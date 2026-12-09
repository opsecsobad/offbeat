//! Importing the user's own audio files into the library.

use crate::downloader::{probe_duration, save_square_art};
use crate::model::{now, paths, Song};
use anyhow::{anyhow, Context, Result};
use std::path::{Path, PathBuf};
use std::process::Command;

pub const LOCAL_PREFIX: &str = "local-";

/// Extensions picked up when a folder is imported. Single files are tried whatever their name.
const AUDIO_EXTS: &[&str] = &[
    "mp3", "m4a", "m4b", "mp4", "aac", "flac", "ogg", "oga", "opus", "wav", "aif", "aiff", "wma", "alac", "ape", "wv", "mka", "webm",
];

fn is_audio_name(p: &Path) -> bool {
    p.extension().map(|e| AUDIO_EXTS.contains(&e.to_string_lossy().to_lowercase().as_str())).unwrap_or(false)
}

/// Files as given, folders searched (recursively) for audio files, in name order.
pub fn expand(paths: Vec<PathBuf>) -> Vec<PathBuf> {
    fn walk(dir: &Path, out: &mut Vec<PathBuf>) {
        let Ok(rd) = std::fs::read_dir(dir) else { return };
        let mut entries: Vec<PathBuf> = rd.filter_map(|e| e.ok().map(|e| e.path())).collect();
        entries.sort();
        for p in entries {
            if p.is_dir() {
                walk(&p, out);
            } else if is_audio_name(&p) {
                out.push(p);
            }
        }
    }
    let mut out = vec![];
    for p in paths {
        if p.is_dir() {
            walk(&p, &mut out);
        } else if p.is_file() {
            out.push(p);
        }
    }
    out
}

struct Probe {
    codec: String,
    title: Option<String>,
    artist: Option<String>,
    has_cover: bool,
}

fn probe(path: &Path) -> Result<Probe> {
    let out = Command::new("ffprobe")
        .args(["-v", "error", "-print_format", "json", "-show_format", "-show_streams"])
        .arg(path)
        .output()
        .context("ffprobe is not installed")?;
    let v: serde_json::Value = serde_json::from_slice(&out.stdout).map_err(|_| anyhow!("Couldn't read this file"))?;
    let streams = v["streams"].as_array().cloned().unwrap_or_default();
    let audio = streams.iter().find(|s| s["codec_type"] == "audio").ok_or_else(|| anyhow!("Not an audio file"))?;
    let has_cover = streams.iter().any(|s| s["codec_type"] == "video");
    // Tag names vary in case between formats (TITLE in FLAC, title in MP3).
    let tag = |name: &str| -> Option<String> {
        let find = |tags: &serde_json::Value| {
            tags.as_object()?
                .iter()
                .find(|(k, _)| k.eq_ignore_ascii_case(name))
                .and_then(|(_, v)| v.as_str())
                .map(|s| s.trim().to_string())
                .filter(|s| !s.is_empty())
        };
        find(&v["format"]["tags"]).or_else(|| find(&audio["tags"]))
    };
    Ok(Probe {
        codec: audio["codec_name"].as_str().unwrap_or_default().to_string(),
        title: tag("title"),
        artist: tag("artist").or_else(|| tag("album_artist")),
        has_cover,
    })
}

/// Copies (or, when the player can't decode it, converts to MP3) a file into ~/Music/Offbeat.
pub fn import(src: &Path) -> Result<Song> {
    if !src.is_file() {
        return Err(anyhow!("File not found"));
    }
    let p = probe(src)?;
    let id = format!("{LOCAL_PREFIX}{:016x}", rand::random::<u64>());

    // No tags: "Artist - Title.mp3" is the usual file naming.
    let stem = src.file_stem().map(|s| s.to_string_lossy().trim().to_string()).unwrap_or_default();
    let (name_artist, name_title) = match stem.split_once(" - ") {
        Some((a, t)) if !a.trim().is_empty() && !t.trim().is_empty() => (Some(a.trim().to_string()), t.trim().to_string()),
        _ => (None, stem.clone()),
    };
    let title = p.title.clone().or(Some(name_title).filter(|t| !t.is_empty())).unwrap_or_else(|| "Untitled".into());
    let artist = p.artist.clone().or(name_artist).unwrap_or_else(|| "Unknown Artist".into());

    let ext = src.extension().map(|e| e.to_string_lossy().to_lowercase()).unwrap_or_default();
    // What the built-in decoder plays: keep those files untouched.
    let playable = matches!(
        (ext.as_str(), p.codec.as_str()),
        ("mp3", "mp3") | ("m4a" | "m4b" | "mp4", "aac") | ("flac", "flac") | ("ogg" | "oga", "vorbis")
    ) || (ext == "wav" && p.codec.starts_with("pcm_"));

    let out_ext = if playable { ext.as_str() } else { "mp3" };
    let file = paths::safe_file_name(&artist, &title, &id, out_ext);
    let dest = paths::music().join(&file);

    if playable {
        std::fs::copy(src, &dest).context("Couldn't copy the file")?;
    } else {
        let ok = Command::new("ffmpeg")
            .args(["-y", "-loglevel", "error", "-i"])
            .arg(src)
            .args(["-map", "0:a:0", "-vn", "-c:a", "libmp3lame", "-q:a", "0", "-id3v2_version", "3"])
            .arg("-metadata")
            .arg(format!("title={title}"))
            .arg("-metadata")
            .arg(format!("artist={artist}"))
            .arg(&dest)
            .status()
            .context("ffmpeg is not installed")?
            .success();
        if !ok {
            let _ = std::fs::remove_file(&dest);
            return Err(anyhow!("Couldn't convert this file to MP3"));
        }
    }

    let has_art = p.has_cover && extract_cover(src, &id).is_ok();
    Ok(Song { id, title, artist, duration: probe_duration(&dest).unwrap_or(0.0), file, has_art, added_at: now() })
}

/// The file's embedded cover, square-cropped, as the song's artwork.
fn extract_cover(src: &Path, id: &str) -> Result<()> {
    let tmp = paths::tmp().join(format!("{id}-cover.png"));
    let ok = Command::new("ffmpeg")
        .args(["-y", "-loglevel", "error", "-i"])
        .arg(src)
        .args(["-map", "0:v:0", "-frames:v", "1"])
        .arg(&tmp)
        .status()?
        .success();
    let img = if ok { image::open(&tmp).ok() } else { None };
    let _ = std::fs::remove_file(&tmp);
    save_square_art(&img.ok_or_else(|| anyhow!("no cover"))?, id, false)
}

/// Native file picker (zenity or kdialog). Ok(empty) when the user cancels.
pub fn pick_files() -> Result<Vec<PathBuf>, String> {
    let globs: String = AUDIO_EXTS.iter().map(|e| format!("*.{e} ")).collect::<String>().trim_end().to_string();
    let zenity = Command::new("zenity")
        .args(["--file-selection", "--multiple", "--separator=\n", "--title=Add audio files"])
        .arg(format!("--file-filter=Audio files | {globs}"))
        .arg("--file-filter=All files | *")
        .output();
    let out = match zenity {
        Ok(o) => o,
        Err(_) => {
            let home = dirs::home_dir().unwrap_or_default();
            match Command::new("kdialog")
                .args(["--title", "Add audio files", "--getopenfilename", "--multiple", "--separate-output"])
                .arg(home)
                .arg(format!("Audio files ({globs})"))
                .output()
            {
                Ok(o) => o,
                Err(_) => {
                    return Err("No file picker found. Install zenity (or kdialog), or just drag audio files or folders onto the Offbeat window.".into())
                }
            }
        }
    };
    if !out.status.success() {
        return Ok(vec![]);
    }
    Ok(String::from_utf8_lossy(&out.stdout).lines().map(str::trim).filter(|l| !l.is_empty()).map(PathBuf::from).collect())
}
