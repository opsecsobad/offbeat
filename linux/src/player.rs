use eframe::egui;
use crate::model::{paths, Song};
use rand::seq::SliceRandom;
use souvlaki::{MediaControlEvent, MediaControls, MediaMetadata, MediaPlayback, MediaPosition, PlatformConfig, SeekDirection};
use std::sync::mpsc::{channel, RecvTimeoutError, Sender};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Repeat {
    Off,
    All,
    One,
}

pub enum Cmd {
    Play { songs: Vec<Song>, start: Option<String>, shuffle: bool },
    Toggle,
    Pause,
    Resume,
    Next,
    Previous,
    Seek(f64),
    SeekBy(f64),
    SetShuffle(bool),
    CycleRepeat,
    PlayNext(Song),
    Remove(String),
    Volume(f32),
}

#[derive(Clone)]
pub struct Snapshot {
    pub current: Option<Song>,
    pub playing: bool,
    pub position: f64,
    pub duration: f64,
    pub shuffle: bool,
    pub repeat: Repeat,
    pub queue: Vec<Song>,
    pub index: usize,
    pub volume: f32,
    pub error: Option<String>,
}

#[derive(Clone)]
pub struct PlayerHandle {
    tx: Sender<Cmd>,
    snap: Arc<Mutex<Snapshot>>,
}

impl PlayerHandle {
    pub fn send(&self, cmd: Cmd) {
        let _ = self.tx.send(cmd);
    }
    pub fn snapshot(&self) -> Snapshot {
        self.snap.lock().unwrap().clone()
    }
}

/// The audio engine runs on its own thread so playback, auto-advance and media keys
/// keep working while the window is hidden or on another workspace.
pub fn start(ctx: egui::Context) -> PlayerHandle {
    let (tx, rx) = channel::<Cmd>();
    let snap = Arc::new(Mutex::new(Snapshot {
        current: None,
        playing: false,
        position: 0.0,
        duration: 0.0,
        shuffle: false,
        repeat: Repeat::Off,
        queue: vec![],
        index: 0,
        volume: 1.0,
        error: None,
    }));
    let handle = PlayerHandle { tx: tx.clone(), snap: snap.clone() };

    std::thread::Builder::new()
        .name("offbeat-audio".into())
        .spawn(move || {
            let mut engine = Engine::new(snap, ctx, tx);
            loop {
                match rx.recv_timeout(Duration::from_millis(250)) {
                    Ok(cmd) => engine.handle(cmd),
                    Err(RecvTimeoutError::Timeout) => {}
                    Err(RecvTimeoutError::Disconnected) => break,
                }
                engine.tick();
            }
        })
        .expect("audio thread");
    handle
}

struct Engine {
    _sink: Option<rodio::MixerDeviceSink>,
    player: Option<rodio::Player>,
    controls: Option<MediaControls>,
    snap: Arc<Mutex<Snapshot>>,
    ctx: egui::Context,
    original: Vec<Song>,
    queue: Vec<Song>,
    index: usize,
    current: Option<Song>,
    playing: bool,
    /// Reached the end of the queue with repeat off.
    ended: bool,
    shuffle: bool,
    repeat: Repeat,
    volume: f32,
    error: Option<String>,
    last_mpris: Instant,
}

impl Engine {
    fn new(snap: Arc<Mutex<Snapshot>>, ctx: egui::Context, tx: Sender<Cmd>) -> Engine {
        let (sink, player, error) = match rodio::DeviceSinkBuilder::open_default_sink() {
            Ok(mut sink) => {
                sink.log_on_drop(false);
                let player = rodio::Player::connect_new(sink.mixer());
                (Some(sink), Some(player), None)
            }
            Err(e) => (None, None, Some(format!("No audio device: {e}"))),
        };

        let controls = MediaControls::new(PlatformConfig { display_name: "Offbeat", dbus_name: "offbeat", hwnd: None })
            .ok()
            .and_then(|mut c| {
                let tx = tx.clone();
                let ui = ctx.clone();
                c.attach(move |event| {
                    let cmd = match event {
                        MediaControlEvent::Play => Some(Cmd::Resume),
                        MediaControlEvent::Pause => Some(Cmd::Pause),
                        MediaControlEvent::Toggle => Some(Cmd::Toggle),
                        MediaControlEvent::Next => Some(Cmd::Next),
                        MediaControlEvent::Previous => Some(Cmd::Previous),
                        MediaControlEvent::Stop => Some(Cmd::Pause),
                        MediaControlEvent::SetPosition(MediaPosition(d)) => Some(Cmd::Seek(d.as_secs_f64())),
                        MediaControlEvent::Seek(SeekDirection::Forward) => Some(Cmd::SeekBy(10.0)),
                        MediaControlEvent::Seek(SeekDirection::Backward) => Some(Cmd::SeekBy(-10.0)),
                        MediaControlEvent::SeekBy(SeekDirection::Forward, d) => Some(Cmd::SeekBy(d.as_secs_f64())),
                        MediaControlEvent::SeekBy(SeekDirection::Backward, d) => Some(Cmd::SeekBy(-d.as_secs_f64())),
                        MediaControlEvent::SetVolume(v) => Some(Cmd::Volume(v as f32)),
                        MediaControlEvent::SetShuffle(on) => Some(Cmd::SetShuffle(on)),
                        MediaControlEvent::Raise => {
                            ui.send_viewport_cmd(egui::ViewportCommand::Focus);
                            None
                        }
                        _ => None,
                    };
                    if let Some(cmd) = cmd {
                        let _ = tx.send(cmd);
                    }
                })
                .ok()?;
                Some(c)
            });

        Engine {
            _sink: sink,
            player,
            controls,
            snap,
            ctx,
            original: vec![],
            queue: vec![],
            index: 0,
            current: None,
            playing: false,
            ended: false,
            shuffle: false,
            repeat: Repeat::Off,
            volume: 1.0,
            error,
            last_mpris: Instant::now(),
        }
    }

    fn handle(&mut self, cmd: Cmd) {
        match cmd {
            Cmd::Play { songs, start, shuffle } => {
                if songs.is_empty() {
                    return;
                }
                self.original = songs.clone();
                self.shuffle = shuffle;
                if shuffle {
                    let mut q = songs;
                    q.shuffle(&mut rand::rng());
                    if let Some(id) = &start {
                        if let Some(i) = q.iter().position(|s| &s.id == id) {
                            let s = q.remove(i);
                            q.insert(0, s);
                        }
                    }
                    self.queue = q;
                    self.load(0, true);
                } else {
                    let i = start.and_then(|id| songs.iter().position(|s| s.id == id)).unwrap_or(0);
                    self.queue = songs;
                    self.load(i, true);
                }
            }
            Cmd::Toggle => {
                if self.playing {
                    self.pause()
                } else {
                    self.resume()
                }
            }
            Cmd::Pause => self.pause(),
            Cmd::Resume => self.resume(),
            Cmd::Next => self.advance(false),
            Cmd::Previous => {
                if self.position() > 3.0 || self.index == 0 {
                    self.seek(0.0);
                } else {
                    self.load(self.index - 1, true);
                }
            }
            Cmd::Seek(t) => self.seek(t),
            Cmd::SeekBy(d) => self.seek((self.position() + d).max(0.0)),
            Cmd::SetShuffle(on) => self.set_shuffle(on),
            Cmd::CycleRepeat => {
                self.repeat = match self.repeat {
                    Repeat::Off => Repeat::All,
                    Repeat::All => Repeat::One,
                    Repeat::One => Repeat::Off,
                }
            }
            Cmd::PlayNext(song) => {
                if self.current.is_none() {
                    self.handle(Cmd::Play { songs: vec![song], start: None, shuffle: false });
                    return;
                }
                let cur = self.current.as_ref().map(|c| c.id.clone());
                self.queue.retain(|s| s.id != song.id || Some(&s.id) == cur.as_ref());
                if let Some(i) = self.queue.iter().position(|s| Some(&s.id) == cur.as_ref()) {
                    self.index = i;
                }
                let at = (self.index + 1).min(self.queue.len());
                if !self.original.iter().any(|s| s.id == song.id) {
                    self.original.push(song.clone());
                }
                self.queue.insert(at, song);
                self.ended = false;
            }
            Cmd::Remove(id) => {
                self.original.retain(|s| s.id != id);
                let was_current = self.current.as_ref().map(|c| c.id == id).unwrap_or(false);
                self.queue.retain(|s| s.id != id);
                if was_current {
                    if self.queue.is_empty() {
                        self.stop();
                    } else {
                        let i = self.index.min(self.queue.len() - 1);
                        let play = self.playing;
                        self.load(i, play);
                    }
                } else if let Some(cur) = &self.current {
                    if let Some(i) = self.queue.iter().position(|s| s.id == cur.id) {
                        self.index = i;
                    }
                }
            }
            Cmd::Volume(v) => {
                self.volume = v.clamp(0.0, 1.0);
                if let Some(p) = &self.player {
                    p.set_volume(self.volume);
                }
                if let Some(c) = &mut self.controls {
                    let _ = c.set_volume(self.volume as f64);
                }
            }
        }
        self.publish_mpris();
    }

    fn position(&self) -> f64 {
        self.player.as_ref().map(|p| p.get_pos().as_secs_f64()).unwrap_or(0.0)
    }

    fn load(&mut self, i: usize, autoplay: bool) {
        let Some(song) = self.queue.get(i).cloned() else { return };
        self.index = i;
        self.ended = false;
        self.error = None;
        let Some(player) = &self.player else { return };
        player.clear();
        match std::fs::File::open(song.path()).map_err(|e| e.to_string()).and_then(|f| rodio::Decoder::try_from(f).map_err(|e| e.to_string())) {
            Ok(dec) => {
                player.append(dec);
                player.set_volume(self.volume);
                if autoplay {
                    player.play();
                } else {
                    player.pause();
                }
                self.playing = autoplay;
            }
            Err(e) => {
                self.error = Some(format!("Can't play {}: {e}", song.title));
                self.playing = false;
            }
        }
        self.current = Some(song.clone());
        if let Some(c) = &mut self.controls {
            let art = paths::art(&song.id);
            let cover = art.exists().then(|| format!("file://{}", art.display()));
            let _ = c.set_metadata(MediaMetadata {
                title: Some(&song.title),
                artist: Some(&song.artist),
                album: Some("Offbeat"),
                cover_url: cover.as_deref(),
                duration: Some(Duration::from_secs_f64(song.duration.max(0.0))),
            });
        }
    }

    fn stop(&mut self) {
        if let Some(p) = &self.player {
            p.clear();
        }
        self.current = None;
        self.playing = false;
        self.queue.clear();
        self.original.clear();
        if let Some(c) = &mut self.controls {
            let _ = c.set_playback(MediaPlayback::Stopped);
        }
    }

    fn pause(&mut self) {
        if let Some(p) = &self.player {
            p.pause();
        }
        self.playing = false;
    }

    fn resume(&mut self) {
        if self.current.is_none() {
            return;
        }
        if self.ended || self.player.as_ref().map(|p| p.empty()).unwrap_or(true) {
            self.load(self.index, true);
            return;
        }
        if let Some(p) = &self.player {
            p.play();
        }
        self.playing = true;
    }

    fn seek(&mut self, t: f64) {
        if self.ended {
            self.load(self.index, false);
        }
        if let Some(p) = &self.player {
            let _ = p.try_seek(Duration::from_secs_f64(t.max(0.0)));
        }
    }

    fn set_shuffle(&mut self, on: bool) {
        if on == self.shuffle {
            return;
        }
        self.shuffle = on;
        let Some(cur) = self.current.clone() else { return };
        if on {
            let mut rest: Vec<Song> = self.original.iter().filter(|s| s.id != cur.id).cloned().collect();
            rest.shuffle(&mut rand::rng());
            self.queue = std::iter::once(cur).chain(rest).collect();
            self.index = 0;
        } else {
            self.queue = self.original.clone();
            self.index = self.queue.iter().position(|s| s.id == cur.id).unwrap_or(0);
        }
    }

    fn advance(&mut self, auto: bool) {
        if auto && self.repeat == Repeat::One {
            self.load(self.index, true);
        } else if self.index + 1 < self.queue.len() {
            self.load(self.index + 1, true);
        } else if self.repeat == Repeat::All {
            self.load(0, true);
        } else if !auto {
            self.load(0, false);
        } else {
            self.playing = false;
            self.ended = true;
        }
    }

    fn tick(&mut self) {
        let finished = self.playing && self.current.is_some() && self.player.as_ref().map(|p| p.empty()).unwrap_or(false);
        if finished {
            self.advance(true);
            self.publish_mpris();
        }
        if self.playing && self.last_mpris.elapsed() > Duration::from_secs(5) {
            self.publish_mpris();
        }

        let mut s = self.snap.lock().unwrap();
        s.current = self.current.clone();
        s.playing = self.playing;
        s.position = if self.ended { 0.0 } else { self.position() };
        s.duration = self.current.as_ref().map(|c| c.duration).unwrap_or(0.0);
        s.shuffle = self.shuffle;
        s.repeat = self.repeat;
        s.queue = self.queue.clone();
        s.index = self.index;
        s.volume = self.volume;
        s.error = self.error.clone();
        drop(s);
        if self.playing {
            self.ctx.request_repaint();
        }
    }

    fn publish_mpris(&mut self) {
        self.last_mpris = Instant::now();
        let pos = Some(MediaPosition(Duration::from_secs_f64(self.position())));
        if let Some(c) = &mut self.controls {
            let _ = c.set_playback(match (&self.current, self.playing) {
                (None, _) => MediaPlayback::Stopped,
                (Some(_), true) => MediaPlayback::Playing { progress: pos },
                (Some(_), false) => MediaPlayback::Paused { progress: pos },
            });
        }
        self.ctx.request_repaint();
    }
}
