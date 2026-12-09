use eframe::egui;
use crate::model::{now, paths, SharedLibrary, Song};
use crate::matcher;
use crate::spotify::SpotifyTrack;
use crate::youtube::{self, VideoResult, HTTP};
use anyhow::{anyhow, Context, Result};
use std::io::{BufRead, BufReader};
use std::path::PathBuf;
use std::process::{Command, Stdio};
use std::sync::{Arc, Condvar, Mutex};

#[derive(Clone, Debug, PartialEq)]
pub enum JobState {
    Queued,
    Resolving,
    Downloading(f32),
    Converting,
    Done,
    Failed(String),
}

impl JobState {
    pub fn is_active(&self) -> bool {
        matches!(self, JobState::Queued | JobState::Resolving | JobState::Downloading(_) | JobState::Converting)
    }
}

#[derive(Clone, Debug)]
pub struct Job {
    pub id: u64,
    pub video_id: Option<String>,
    pub title: String,
    pub artist: String,
    pub spotify: Option<SpotifyTrack>,
    pub playlist: Option<u64>,
    /// Set for the user's own file being imported.
    pub local: Option<PathBuf>,
    pub state: JobState,
}

pub struct Downloads {
    jobs: Mutex<Vec<Job>>,
    wake: Condvar,
    library: SharedLibrary,
    ctx: egui::Context,
}

const WORKERS: usize = 2;

impl Downloads {
    pub fn start(library: SharedLibrary, ctx: egui::Context) -> Arc<Downloads> {
        let d = Arc::new(Downloads { jobs: Mutex::new(vec![]), wake: Condvar::new(), library, ctx });
        for _ in 0..WORKERS {
            let d = d.clone();
            std::thread::spawn(move || d.worker());
        }
        d
    }

    pub fn jobs(&self) -> Vec<Job> {
        self.jobs.lock().unwrap().clone()
    }

    pub fn active_count(&self) -> usize {
        self.jobs.lock().unwrap().iter().filter(|j| j.state.is_active()).count()
    }

    pub fn pending_in(&self, playlist: u64) -> usize {
        self.jobs.lock().unwrap().iter().filter(|j| j.playlist == Some(playlist) && j.state.is_active()).count()
    }

    pub fn status(&self, video_id: &str) -> Option<JobState> {
        if self.library.lock().unwrap().contains(video_id) {
            return Some(JobState::Done);
        }
        self.jobs.lock().unwrap().iter().find(|j| j.video_id.as_deref() == Some(video_id)).map(|j| j.state.clone())
    }

    pub fn download(&self, video: &VideoResult, playlist: Option<u64>) {
        let mut jobs = self.jobs.lock().unwrap();
        if jobs.iter().any(|j| j.video_id.as_deref() == Some(video.id.as_str()) && j.state.is_active()) {
            return;
        }
        let (title, artist) = youtube::clean_metadata(&video.title, &video.channel);
        jobs.retain(|j| j.video_id.as_deref() != Some(video.id.as_str()));
        jobs.insert(
            0,
            Job { id: rand::random(), video_id: Some(video.id.clone()), title, artist, spotify: None, playlist, local: None, state: JobState::Queued },
        );
        drop(jobs);
        self.wake.notify_all();
    }

    pub fn import(&self, tracks: Vec<SpotifyTrack>, playlist: u64) {
        let mut jobs = self.jobs.lock().unwrap();
        for t in tracks {
            jobs.push(Job {
                id: rand::random(),
                video_id: None,
                title: t.title.clone(),
                artist: t.artist.clone(),
                spotify: Some(t),
                playlist: Some(playlist),
                local: None,
                state: JobState::Queued,
            });
        }
        drop(jobs);
        self.wake.notify_all();
    }

    /// Queues the user's own audio files (folders are searched for audio) for import.
    pub fn import_files(&self, paths: Vec<PathBuf>, playlist: Option<u64>) {
        let files = crate::local::expand(paths);
        if files.is_empty() {
            return;
        }
        let mut jobs = self.jobs.lock().unwrap();
        for f in files {
            let title = f.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default();
            let artist = f.parent().map(|p| p.display().to_string()).unwrap_or_default();
            jobs.insert(0, Job { id: rand::random(), video_id: None, title, artist, spotify: None, playlist, local: Some(f), state: JobState::Queued });
        }
        drop(jobs);
        self.wake.notify_all();
        self.ctx.request_repaint();
    }

    pub fn importing_count(&self) -> usize {
        self.jobs.lock().unwrap().iter().filter(|j| j.local.is_some() && j.state.is_active()).count()
    }

    pub fn dismiss(&self, id: u64) {
        self.jobs.lock().unwrap().retain(|j| j.id != id);
    }

    pub fn retry(&self, id: u64) {
        self.set(id, JobState::Queued);
        self.wake.notify_all();
    }

    pub fn clear_finished(&self) {
        self.jobs.lock().unwrap().retain(|j| j.state.is_active());
    }

    pub fn cancel_queued(&self) {
        self.jobs.lock().unwrap().retain(|j| j.state != JobState::Queued);
    }

    fn set(&self, id: u64, state: JobState) {
        if let Some(j) = self.jobs.lock().unwrap().iter_mut().find(|j| j.id == id) {
            j.state = state;
        }
        self.ctx.request_repaint();
    }

    fn worker(&self) {
        loop {
            let job = {
                let mut jobs = self.jobs.lock().unwrap();
                loop {
                    if let Some(j) = jobs.iter_mut().find(|j| j.state == JobState::Queued) {
                        j.state = JobState::Resolving;
                        break j.clone();
                    }
                    jobs = self.wake.wait(jobs).unwrap();
                }
            };
            self.ctx.request_repaint();
            let state = match self.run(&job) {
                Ok(()) => JobState::Done,
                Err(e) => JobState::Failed(e.to_string()),
            };
            self.set(job.id, state);
        }
    }

    fn run(&self, job: &Job) -> Result<()> {
        if let Some(path) = &job.local {
            self.set(job.id, JobState::Converting);
            let song = crate::local::import(path)?;
            let mut lib = self.library.lock().unwrap();
            let id = song.id.clone();
            lib.add_song(song);
            if let Some(p) = job.playlist {
                lib.add_to_playlist(&id, p);
            }
            return Ok(());
        }
        let video_id = match (&job.video_id, &job.spotify) {
            (Some(id), _) => id.clone(),
            (None, Some(track)) => {
                let m = matcher::best_match(track)?.ok_or_else(|| {
                    anyhow!("Couldn't find this exact song on YouTube, so nothing was downloaded. Use Search to pick it yourself.")
                })?;
                if let Some(j) = self.jobs.lock().unwrap().iter_mut().find(|j| j.id == job.id) {
                    j.video_id = Some(m.id.clone());
                }
                m.id
            }
            _ => return Err(anyhow!("Nothing to download")),
        };

        {
            let mut lib = self.library.lock().unwrap();
            if let Some(existing) = lib.song(&video_id) {
                // The matcher is confident this video IS this track: fix a wrong earlier label.
                if job.spotify.is_some() && !matcher::same_song(&existing.title, &job.title) {
                    lib.relabel(&video_id, &job.title, &job.artist);
                }
                if let Some(p) = job.playlist {
                    lib.add_to_playlist(&video_id, p);
                }
                return Ok(());
            }
        }

        let tmp_dir = paths::tmp().join(format!("{}", job.id));
        std::fs::create_dir_all(&tmp_dir)?;
        let result = self.fetch_audio(job, &video_id, &tmp_dir);
        let _ = std::fs::remove_dir_all(&tmp_dir);
        let file = result?;

        let path = paths::music().join(&file);
        let duration = probe_duration(&path).unwrap_or(0.0);
        let has_art = fetch_artwork(&video_id).is_ok();

        let mut lib = self.library.lock().unwrap();
        lib.add_song(Song {
            id: video_id.clone(),
            title: job.title.clone(),
            artist: job.artist.clone(),
            duration,
            file,
            has_art,
            added_at: now(),
        });
        if let Some(p) = job.playlist {
            lib.add_to_playlist(&video_id, p);
        }
        Ok(())
    }

    /// yt-dlp → MP3 in a temp dir, then ffmpeg rewrites the tags and moves it into ~/Music/Offbeat.
    fn fetch_audio(&self, job: &Job, video_id: &str, tmp_dir: &std::path::Path) -> Result<String> {
        self.set(job.id, JobState::Downloading(0.0));
        let mut child = Command::new("yt-dlp")
            .args([
                "--no-playlist",
                "--no-warnings",
                "-f",
                "bestaudio/best",
                "-x",
                "--audio-format",
                "mp3",
                "--audio-quality",
                "0",
                "--embed-thumbnail",
                "--newline",
                "--progress-template",
                "download:OFFBEAT %(progress._percent_str)s",
                "-o",
            ])
            .arg(tmp_dir.join("audio.%(ext)s"))
            .arg(format!("https://www.youtube.com/watch?v={video_id}"))
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .spawn()
            .context("yt-dlp is not installed")?;

        let stderr = child.stderr.take().unwrap();
        let err_thread = std::thread::spawn(move || {
            BufReader::new(stderr).lines().map_while(Result::ok).filter(|l| l.contains("ERROR")).last()
        });
        if let Some(out) = child.stdout.take() {
            for line in BufReader::new(out).lines().map_while(Result::ok) {
                if let Some(rest) = line.strip_prefix("OFFBEAT ") {
                    if let Ok(p) = rest.trim().trim_end_matches('%').trim().parse::<f32>() {
                        self.set(job.id, JobState::Downloading(p / 100.0));
                        if p >= 100.0 {
                            self.set(job.id, JobState::Converting);
                        }
                    }
                }
            }
        }
        let status = child.wait()?;
        let err_line = err_thread.join().ok().flatten();
        let mp3 = tmp_dir.join("audio.mp3");
        if !status.success() || !mp3.exists() {
            let msg = err_line.map(|l| l.replace("ERROR: ", "")).unwrap_or_else(|| "Download failed".into());
            return Err(anyhow!(msg));
        }

        self.set(job.id, JobState::Converting);
        let file = paths::safe_file_name(&job.artist, &job.title, video_id, "mp3");
        let dest = paths::music().join(&file);
        let tagged = Command::new("ffmpeg")
            .args(["-y", "-loglevel", "error", "-i"])
            .arg(&mp3)
            .args(["-map", "0", "-c", "copy", "-id3v2_version", "3"])
            .arg("-metadata")
            .arg(format!("title={}", job.title))
            .arg("-metadata")
            .arg(format!("artist={}", job.artist))
            .arg("-metadata")
            .arg("comment=Offbeat")
            .arg(&dest)
            .status();
        if !matches!(tagged, Ok(s) if s.success()) {
            std::fs::copy(&mp3, &dest)?;
        }
        Ok(file)
    }
}

pub fn probe_duration(path: &std::path::Path) -> Option<f64> {
    let out = Command::new("ffprobe")
        .args(["-v", "error", "-show_entries", "format=duration", "-of", "csv=p=0"])
        .arg(path)
        .output()
        .ok()?;
    String::from_utf8_lossy(&out.stdout).trim().parse().ok()
}

/// Square-cropped cover from the video thumbnail.
fn fetch_artwork(video_id: &str) -> Result<()> {
    for name in ["maxresdefault", "sddefault", "hqdefault"] {
        let Ok(resp) = HTTP.get(format!("https://i.ytimg.com/vi/{video_id}/{name}.jpg")).send() else { continue };
        if !resp.status().is_success() {
            continue;
        }
        let bytes = resp.bytes()?;
        let Ok(img) = image::load_from_memory(&bytes) else { continue };
        if img.width() <= 130 {
            continue;
        }
        return save_square_art(&img, video_id, true);
    }
    Err(anyhow!("no thumbnail"))
}

/// Center-crops to a square, scales to at most 600 px and stores it as the song's cover.
pub fn save_square_art(img: &image::DynamicImage, id: &str, letterboxed: bool) -> Result<()> {
    let (w, h) = (img.width(), img.height());
    // 4:3 thumbnails are letterboxed 16:9 frames: drop the black bars first.
    let (cy, ch) = if letterboxed && ((w as f32 / h as f32) - 4.0 / 3.0).abs() < 0.05 {
        let inner = w * 9 / 16;
        ((h - inner) / 2, inner)
    } else {
        (0, h)
    };
    let side = w.min(ch);
    let x = (w - side) / 2;
    let y = cy + (ch - side) / 2;
    let mut square = img.crop_imm(x, y, side, side);
    if side > 600 {
        square = square.resize(600, 600, image::imageops::FilterType::Triangle);
    }
    square.to_rgb8().save(paths::art(id))?;
    Ok(())
}
