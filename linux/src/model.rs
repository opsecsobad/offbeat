use serde::{Deserialize, Serialize};
use std::path::PathBuf;
use std::sync::{Arc, Mutex};
use std::time::{SystemTime, UNIX_EPOCH};

#[derive(Clone, Debug, Serialize, Deserialize, PartialEq)]
pub struct Song {
    /// YouTube video ID, or `local-…` for a file the user imported.
    pub id: String,
    pub title: String,
    pub artist: String,
    pub duration: f64,
    pub file: String,
    pub has_art: bool,
    pub added_at: u64,
}

impl Song {
    pub fn path(&self) -> PathBuf {
        paths::music().join(&self.file)
    }
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct Playlist {
    pub id: u64,
    pub name: String,
    pub song_ids: Vec<String>,
    pub created_at: u64,
    #[serde(default)]
    pub source_url: Option<String>,
}

#[derive(Default, Serialize, Deserialize)]
pub struct Library {
    pub songs: Vec<Song>,
    pub playlists: Vec<Playlist>,
}

pub type SharedLibrary = Arc<Mutex<Library>>;

pub fn now() -> u64 {
    SystemTime::now().duration_since(UNIX_EPOCH).map(|d| d.as_secs()).unwrap_or(0)
}

impl Library {
    pub fn load() -> Library {
        paths::ensure();
        let mut lib: Library = std::fs::read(paths::library_file())
            .ok()
            .and_then(|d| serde_json::from_slice(&d).ok())
            .unwrap_or_default();
        lib.songs.retain(|s| s.path().exists());
        let valid: std::collections::HashSet<String> = lib.songs.iter().map(|s| s.id.clone()).collect();
        for p in &mut lib.playlists {
            p.song_ids.retain(|id| valid.contains(id));
        }
        lib
    }

    pub fn save(&self) {
        if let Ok(data) = serde_json::to_vec_pretty(self) {
            let tmp = paths::library_file().with_extension("json.tmp");
            if std::fs::write(&tmp, data).is_ok() {
                let _ = std::fs::rename(tmp, paths::library_file());
            }
        }
    }

    pub fn contains(&self, id: &str) -> bool {
        self.songs.iter().any(|s| s.id == id)
    }

    pub fn song(&self, id: &str) -> Option<&Song> {
        self.songs.iter().find(|s| s.id == id)
    }

    pub fn add_song(&mut self, song: Song) {
        if let Some(existing) = self.songs.iter_mut().find(|s| s.id == song.id) {
            *existing = song;
        } else {
            self.songs.insert(0, song);
        }
        self.save();
    }

    pub fn relabel(&mut self, id: &str, title: &str, artist: &str) {
        if let Some(s) = self.songs.iter_mut().find(|s| s.id == id) {
            s.title = title.into();
            s.artist = artist.into();
        }
        self.save();
    }

    pub fn delete_song(&mut self, id: &str) {
        if let Some(s) = self.song(id) {
            let _ = std::fs::remove_file(s.path());
            let _ = std::fs::remove_file(paths::art(id));
        }
        self.songs.retain(|s| s.id != id);
        for p in &mut self.playlists {
            p.song_ids.retain(|s| s != id);
        }
        self.save();
    }

    pub fn create_playlist(&mut self, name: &str, source_url: Option<String>) -> u64 {
        let name = name.trim();
        let id = rand::random::<u64>();
        self.playlists.insert(
            0,
            Playlist {
                id,
                name: if name.is_empty() { "New Playlist".into() } else { name.into() },
                song_ids: vec![],
                created_at: now(),
                source_url,
            },
        );
        self.save();
        id
    }

    pub fn playlist(&self, id: u64) -> Option<&Playlist> {
        self.playlists.iter().find(|p| p.id == id)
    }

    pub fn rename_playlist(&mut self, id: u64, name: &str) {
        if let Some(p) = self.playlists.iter_mut().find(|p| p.id == id) {
            if !name.trim().is_empty() {
                p.name = name.trim().into();
            }
        }
        self.save();
    }

    pub fn delete_playlist(&mut self, id: u64) {
        self.playlists.retain(|p| p.id != id);
        self.save();
    }

    pub fn add_to_playlist(&mut self, song_id: &str, playlist: u64) {
        if let Some(p) = self.playlists.iter_mut().find(|p| p.id == playlist) {
            if !p.song_ids.iter().any(|s| s == song_id) {
                p.song_ids.push(song_id.into());
            }
        }
        self.save();
    }

    pub fn remove_from_playlist(&mut self, song_id: &str, playlist: u64) {
        if let Some(p) = self.playlists.iter_mut().find(|p| p.id == playlist) {
            p.song_ids.retain(|s| s != song_id);
        }
        self.save();
    }

    pub fn move_in_playlist(&mut self, playlist: u64, from: usize, to: usize) {
        if let Some(p) = self.playlists.iter_mut().find(|p| p.id == playlist) {
            if from < p.song_ids.len() && to < p.song_ids.len() {
                let id = p.song_ids.remove(from);
                p.song_ids.insert(to, id);
            }
        }
        self.save();
    }

    pub fn songs_in(&self, playlist: u64) -> Vec<Song> {
        self.playlist(playlist)
            .map(|p| p.song_ids.iter().filter_map(|id| self.song(id).cloned()).collect())
            .unwrap_or_default()
    }
}

pub mod paths {
    use std::path::PathBuf;

    pub fn music() -> PathBuf {
        dirs::audio_dir()
            .unwrap_or_else(|| dirs::home_dir().unwrap_or_default().join("Music"))
            .join("Offbeat")
    }
    pub fn data() -> PathBuf {
        dirs::data_dir().unwrap_or_else(|| dirs::home_dir().unwrap_or_default().join(".local/share")).join("offbeat")
    }
    pub fn art_dir() -> PathBuf {
        data().join("art")
    }
    pub fn art(id: &str) -> PathBuf {
        art_dir().join(format!("{id}.jpg"))
    }
    pub fn tmp() -> PathBuf {
        std::env::temp_dir().join("offbeat-dl")
    }
    pub fn library_file() -> PathBuf {
        data().join("library.json")
    }
    pub fn ensure() {
        for d in [music(), data(), art_dir(), tmp()] {
            let _ = std::fs::create_dir_all(d);
        }
    }

    pub fn safe_file_name(artist: &str, title: &str, id: &str, ext: &str) -> String {
        let raw = format!("{artist} - {title} [{id}]");
        let cleaned: String = raw
            .chars()
            .map(|c| if "/\\:?%*|\"<>\n\r\t".contains(c) { ' ' } else { c })
            .collect();
        let cut: String = cleaned.chars().take(180).collect();
        format!("{cut}.{ext}")
    }
}

pub fn format_time(secs: f64) -> String {
    if !secs.is_finite() || secs < 0.0 {
        return "0:00".into();
    }
    let s = secs.round() as u64;
    let (h, m, sec) = (s / 3600, (s % 3600) / 60, s % 60);
    if h > 0 {
        format!("{h}:{m:02}:{sec:02}")
    } else {
        format!("{m}:{sec:02}")
    }
}

pub fn parse_duration(text: &str) -> Option<f64> {
    let parts: Vec<f64> = text.split(':').filter_map(|p| p.trim().parse().ok()).collect();
    if parts.is_empty() {
        return None;
    }
    Some(parts.iter().fold(0.0, |acc, p| acc * 60.0 + p))
}
