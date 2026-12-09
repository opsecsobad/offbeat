mod downloader;
mod local;
mod matcher;
mod model;
mod player;
mod spotify;
mod youtube;

use downloader::{Downloads, JobState};
use eframe::egui::{
    self, Align, Color32, CornerRadius, FontFamily, FontId, Key, Layout, Margin, RichText, Sense, Stroke, UiBuilder, Vec2,
};
use model::{format_time, paths, Library, SharedLibrary, Song};
use player::{Cmd, PlayerHandle, Repeat, Snapshot};
use spotify::SpotifyTrack;
use std::sync::{Arc, Mutex};
use youtube::VideoResult;

// Palette
const BG: Color32 = Color32::from_rgb(11, 11, 13);
const SIDEBAR: Color32 = Color32::from_rgb(16, 16, 19);
const SURFACE: Color32 = Color32::from_rgb(26, 26, 31);
const SURFACE2: Color32 = Color32::from_rgb(38, 38, 45);
const HOVER: Color32 = Color32::from_rgb(22, 22, 27);
const TEXT: Color32 = Color32::from_rgb(242, 242, 244);
const MUTED: Color32 = Color32::from_rgb(139, 139, 148);
const ACCENT: Color32 = Color32::from_rgb(198, 255, 61);
const DANGER: Color32 = Color32::from_rgb(252, 165, 165);
const TINTS: [Color32; 7] = [
    ACCENT,
    Color32::from_rgb(125, 211, 252),
    Color32::from_rgb(253, 186, 116),
    Color32::from_rgb(196, 181, 253),
    Color32::from_rgb(249, 168, 212),
    Color32::from_rgb(134, 239, 172),
    Color32::from_rgb(253, 230, 138),
];

fn tint(key: &str) -> Color32 {
    let h = key.bytes().fold(5381u32, |h, b| h.wrapping_mul(33).wrapping_add(b as u32));
    TINTS[(h % TINTS.len() as u32) as usize]
}

fn bold(size: f32) -> FontId {
    FontId::new(size, FontFamily::Name("bold".into()))
}

#[derive(Clone, Copy, PartialEq)]
enum Page {
    Library,
    Download,
    Playlist(u64),
}

#[derive(Clone, Copy, PartialEq)]
enum Sort {
    Recent,
    Title,
    Artist,
}

#[derive(Default)]
struct SearchState {
    loading: bool,
    results: Vec<VideoResult>,
    error: Option<String>,
}

enum SpotifyState {
    Loading,
    Loaded { tracks: Vec<SpotifyTrack> },
    Failed(String),
}

struct SpotifyDialog {
    link: String,
    name: String,
    name_set: bool,
    state: Arc<Mutex<(Option<String>, SpotifyState)>>,
}

enum Dialog {
    NewPlaylist { name: String, add_song: Option<String> },
    Rename { id: u64, name: String },
    ConfirmDelete { id: u64, name: String },
    SpotifyLink { link: String },
    Spotify(SpotifyDialog),
    Notice(String),
}

struct App {
    library: SharedLibrary,
    downloads: Arc<Downloads>,
    player: PlayerHandle,
    page: Page,
    query: String,
    search: Arc<Mutex<SearchState>>,
    filter: String,
    sort: Sort,
    dialog: Option<Dialog>,
    scrub: Option<f64>,
    total_bytes: (usize, u64),
    /// Set when searching for a Spotify track that couldn't be matched.
    target_playlist: Option<u64>,
    /// Message from a background task (e.g. the file picker) to show in a dialog.
    notice: Arc<Mutex<Option<String>>>,
}

impl App {
    fn new(cc: &eframe::CreationContext<'_>) -> Self {
        egui_extras::install_image_loaders(&cc.egui_ctx);
        setup_style(&cc.egui_ctx);
        let library: SharedLibrary = Arc::new(Mutex::new(Library::load()));
        let downloads = Downloads::start(library.clone(), cc.egui_ctx.clone());
        let player = player::start(cc.egui_ctx.clone());
        App {
            library,
            downloads,
            player,
            page: Page::Library,
            query: String::new(),
            search: Default::default(),
            filter: String::new(),
            sort: Sort::Recent,
            dialog: None,
            scrub: None,
            total_bytes: (usize::MAX, 0),
            target_playlist: None,
            notice: Default::default(),
        }
    }

    fn songs(&self) -> Vec<Song> {
        self.library.lock().unwrap().songs.clone()
    }

    fn submit_query(&mut self) {
        let text = self.query.trim().to_string();
        if text.is_empty() {
            return;
        }
        if spotify::is_link(&text) {
            self.open_spotify(text);
            return;
        }
        let search = self.search.clone();
        *search.lock().unwrap() = SearchState { loading: true, ..Default::default() };
        let downloads = self.downloads.clone();
        std::thread::spawn(move || {
            let result = if let Some(id) = youtube::video_id(&text) {
                let info = youtube::info(&id);
                downloads.download(&info, None);
                Ok(vec![info])
            } else {
                youtube::search(&text)
            };
            let mut s = search.lock().unwrap();
            s.loading = false;
            match result {
                Ok(r) => {
                    if r.is_empty() {
                        s.error = Some("No results.".into());
                    }
                    s.results = r;
                }
                Err(e) => s.error = Some(e.to_string()),
            }
        });
    }

    fn open_spotify(&mut self, link: String) {
        let state = Arc::new(Mutex::new((None, SpotifyState::Loading)));
        let s = state.clone();
        let l = link.clone();
        std::thread::spawn(move || {
            let r = spotify::fetch(&l);
            let mut g = s.lock().unwrap();
            *g = match r {
                Ok((name, tracks)) if !tracks.is_empty() => (Some(name), SpotifyState::Loaded { tracks }),
                Ok(_) => (None, SpotifyState::Failed("That playlist looks empty or private.".into())),
                Err(e) => (None, SpotifyState::Failed(e.to_string())),
            };
        });
        self.dialog = Some(Dialog::Spotify(SpotifyDialog { link, name: String::new(), name_set: false, state }));
    }

    fn play(&self, songs: Vec<Song>, start: Option<&Song>, shuffle: bool) {
        self.player.send(Cmd::Play { songs, start: start.map(|s| s.id.clone()), shuffle });
    }

    /// Opens the file picker without blocking the UI and imports what the user picks.
    fn pick_files(&self, playlist: Option<u64>) {
        let downloads = self.downloads.clone();
        let notice = self.notice.clone();
        std::thread::spawn(move || match local::pick_files() {
            Ok(files) => downloads.import_files(files, playlist),
            Err(e) => *notice.lock().unwrap() = Some(e),
        });
    }

    fn delete_song(&self, id: &str) {
        self.player.send(Cmd::Remove(id.to_string()));
        self.library.lock().unwrap().delete_song(id);
    }
}

fn setup_style(ctx: &egui::Context) {
    let mut fonts = egui::FontDefinitions::default();
    let regular = ["/usr/share/fonts/inter/InterVariable.ttf", "/usr/share/fonts/TTF/Inter-Regular.ttf", "/usr/share/fonts/noto/NotoSans-Regular.ttf", "/usr/share/fonts/liberation/LiberationSans-Regular.ttf"];
    let heavy = ["/usr/share/fonts/TTF/Inter-Bold.ttf", "/usr/share/fonts/noto/NotoSans-Bold.ttf", "/usr/share/fonts/liberation/LiberationSans-Bold.ttf"];
    if let Some(data) = regular.iter().find_map(|p| std::fs::read(p).ok()) {
        fonts.font_data.insert("ui".into(), Arc::new(egui::FontData::from_owned(data)));
        fonts.families.get_mut(&FontFamily::Proportional).unwrap().insert(0, "ui".into());
    }
    let mut bold_family = vec![];
    if let Some(data) = heavy.iter().find_map(|p| std::fs::read(p).ok()) {
        fonts.font_data.insert("ui-bold".into(), Arc::new(egui::FontData::from_owned(data)));
        bold_family.push("ui-bold".to_string());
    }
    bold_family.extend(fonts.families[&FontFamily::Proportional].iter().cloned());
    fonts.families.insert(FontFamily::Name("bold".into()), bold_family);
    ctx.set_fonts(fonts);

    ctx.set_theme(egui::Theme::Dark);
    let mut v = egui::Visuals::dark();
    v.panel_fill = BG;
    v.window_fill = SURFACE;
    v.extreme_bg_color = SURFACE;
    v.faint_bg_color = HOVER;
    v.override_text_color = Some(TEXT);
    v.hyperlink_color = ACCENT;
    v.selection.bg_fill = ACCENT.linear_multiply(0.35);
    v.selection.stroke = Stroke::new(1.0, ACCENT);
    v.window_corner_radius = CornerRadius::same(16);
    v.window_stroke = Stroke::new(1.0, SURFACE2);
    v.widgets.noninteractive.bg_stroke = Stroke::new(1.0, Color32::from_rgb(28, 28, 33));
    v.widgets.inactive.weak_bg_fill = SURFACE;
    v.widgets.inactive.bg_fill = SURFACE2;
    v.widgets.inactive.corner_radius = CornerRadius::same(10);
    v.widgets.hovered.weak_bg_fill = SURFACE2;
    v.widgets.hovered.bg_fill = Color32::from_rgb(58, 58, 66);
    v.widgets.hovered.corner_radius = CornerRadius::same(10);
    v.widgets.hovered.bg_stroke = Stroke::NONE;
    v.widgets.active.weak_bg_fill = Color32::from_rgb(58, 58, 66);
    v.widgets.active.corner_radius = CornerRadius::same(10);
    v.widgets.open.corner_radius = CornerRadius::same(10);
    v.slider_trailing_fill = true;
    ctx.set_visuals_of(egui::Theme::Dark, v);
    ctx.all_styles_mut(|s| {
        s.interaction.selectable_labels = false;
        s.spacing.item_spacing = Vec2::new(10.0, 8.0);
        s.spacing.button_padding = Vec2::new(14.0, 8.0);
        s.spacing.interact_size.y = 34.0;
        s.text_styles.insert(egui::TextStyle::Body, FontId::proportional(15.0));
        s.text_styles.insert(egui::TextStyle::Button, FontId::proportional(15.0));
        s.text_styles.insert(egui::TextStyle::Small, FontId::proportional(12.5));
    });
}

// ---------- small widgets ----------

fn art(ui: &mut egui::Ui, id: &str, title: &str, has_art: bool, size: f32, radius: u8) {
    if has_art {
        ui.add(
            egui::Image::new(format!("file://{}", paths::art(id).display()))
                .fit_to_exact_size(Vec2::splat(size))
                .corner_radius(radius),
        );
    } else {
        let (rect, _) = ui.allocate_exact_size(Vec2::splat(size), Sense::hover());
        ui.painter().rect_filled(rect, radius, tint(id));
        let initials: String = title.split_whitespace().take(2).filter_map(|w| w.chars().next()).collect::<String>().to_uppercase();
        ui.painter().text(rect.center(), egui::Align2::CENTER_CENTER, initials, bold(size * 0.34), BG);
    }
}

fn primary_button(ui: &mut egui::Ui, text: &str) -> egui::Response {
    ui.add(
        egui::Button::new(RichText::new(text).color(BG).font(bold(15.0)))
            .fill(ACCENT)
            .corner_radius(12)
            .min_size(Vec2::new(120.0, 40.0)),
    )
}

fn secondary_button(ui: &mut egui::Ui, text: &str) -> egui::Response {
    ui.add(egui::Button::new(RichText::new(text).font(bold(15.0))).fill(SURFACE).corner_radius(12).min_size(Vec2::new(120.0, 40.0)))
}

fn icon_button(ui: &mut egui::Ui, icon: &str, size: f32, color: Color32, tip: &str) -> egui::Response {
    ui.add(egui::Button::new(RichText::new(icon).size(size).color(color)).frame(false).min_size(Vec2::splat(36.0)))
        .on_hover_text(tip)
}

fn section_label(ui: &mut egui::Ui, text: &str) {
    ui.label(RichText::new(text.to_uppercase()).color(MUTED).font(bold(12.0)));
}

/// One song line. Returns the click response so the caller can attach a context menu.
fn song_row(ui: &mut egui::Ui, song: &Song, current: bool, index: Option<usize>) -> egui::Response {
    let (rect, resp) = ui.allocate_exact_size(Vec2::new(ui.available_width(), 58.0), Sense::click());
    if resp.hovered() {
        ui.painter().rect_filled(rect, 10, HOVER);
        ui.ctx().set_cursor_icon(egui::CursorIcon::PointingHand);
    }
    let mut row = ui.new_child(UiBuilder::new().max_rect(rect.shrink2(Vec2::new(10.0, 7.0))).layout(Layout::left_to_right(Align::Center)));
    if let Some(i) = index {
        row.add_sized(Vec2::new(22.0, 20.0), egui::Label::new(RichText::new(format!("{}", i + 1)).color(MUTED).size(13.0)));
    }
    art(&mut row, &song.id, &song.title, song.has_art, 44.0, 6);
    row.add_space(4.0);
    let w = (row.available_width() - 70.0).max(60.0);
    row.allocate_ui_with_layout(Vec2::new(w, 44.0), Layout::top_down(Align::Min), |ui| {
        ui.spacing_mut().item_spacing.y = 2.0;
        ui.add(egui::Label::new(RichText::new(&song.title).size(15.0).color(if current { ACCENT } else { TEXT })).truncate());
        ui.add(egui::Label::new(RichText::new(&song.artist).size(13.0).color(MUTED)).truncate());
    });
    row.with_layout(Layout::right_to_left(Align::Center), |ui| {
        ui.label(RichText::new(format_time(song.duration)).color(MUTED).size(13.0));
        if current {
            ui.label(RichText::new("♪").color(ACCENT).size(15.0));
        }
    });
    resp
}

fn song_menu(app: &mut App, ui: &mut egui::Ui, song: &Song, in_playlist: Option<(u64, usize, usize)>) {
    if ui.button("Play next").clicked() {
        app.player.send(Cmd::PlayNext(song.clone()));
        ui.close();
    }
    let playlists: Vec<(u64, String)> = app.library.lock().unwrap().playlists.iter().map(|p| (p.id, p.name.clone())).collect();
    ui.menu_button("Add to playlist", |ui| {
        if ui.button("+ New playlist…").clicked() {
            app.dialog = Some(Dialog::NewPlaylist { name: String::new(), add_song: Some(song.id.clone()) });
            ui.close();
        }
        if !playlists.is_empty() {
            ui.separator();
        }
        for (id, name) in playlists {
            if ui.button(name).clicked() {
                app.library.lock().unwrap().add_to_playlist(&song.id, id);
                ui.close();
            }
        }
    });
    if let Some((pid, i, len)) = in_playlist {
        ui.separator();
        if i > 0 && ui.button("Move up").clicked() {
            app.library.lock().unwrap().move_in_playlist(pid, i, i - 1);
            ui.close();
        }
        if i + 1 < len && ui.button("Move down").clicked() {
            app.library.lock().unwrap().move_in_playlist(pid, i, i + 1);
            ui.close();
        }
        if ui.button("Remove from playlist").clicked() {
            app.library.lock().unwrap().remove_from_playlist(&song.id, pid);
            ui.close();
        }
    }
    ui.separator();
    if ui.button("Show file").clicked() {
        let _ = std::process::Command::new("xdg-open").arg(paths::music()).spawn();
        ui.close();
    }
    if ui.button(RichText::new("Delete from library").color(DANGER)).clicked() {
        app.delete_song(&song.id);
        ui.close();
    }
}

// ---------- pages ----------

impl App {
    fn sidebar(&mut self, ui: &mut egui::Ui) {
        ui.add_space(18.0);
        ui.horizontal(|ui| {
            ui.add_space(6.0);
            ui.label(RichText::new("offbeat").font(bold(26.0)).color(ACCENT));
        });
        ui.add_space(18.0);

        let lib_count = self.library.lock().unwrap().songs.len();
        let active = self.downloads.active_count();
        let nav = |ui: &mut egui::Ui, page: &mut Page, target: Page, icon: &str, label: &str, badge: String| {
            let selected = *page == target;
            let resp = ui.add_sized(
                Vec2::new(ui.available_width(), 38.0),
                egui::Button::selectable(selected, RichText::new(format!("{icon}   {label}")).size(15.0).color(if selected { ACCENT } else { TEXT }))
                    .right_text(RichText::new(badge).color(MUTED).size(12.5))
                    .corner_radius(10),
            );
            if resp.clicked() {
                *page = target;
            }
        };
        nav(ui, &mut self.page, Page::Library, "♫", "Library", lib_count.to_string());
        nav(ui, &mut self.page, Page::Download, "⬇", "Download", if active > 0 { format!("{active} left") } else { String::new() });

        ui.add_space(18.0);
        ui.horizontal(|ui| {
            ui.add_space(6.0);
            section_label(ui, "Playlists");
            ui.with_layout(Layout::right_to_left(Align::Center), |ui| {
                if icon_button(ui, "+", 18.0, ACCENT, "New playlist").clicked() {
                    self.dialog = Some(Dialog::NewPlaylist { name: String::new(), add_song: None });
                }
            });
        });
        let playlists: Vec<(u64, String, usize)> =
            self.library.lock().unwrap().playlists.iter().map(|p| (p.id, p.name.clone(), p.song_ids.len())).collect();
        egui::ScrollArea::vertical().max_height(ui.available_height() - 102.0).show(ui, |ui| {
            for (id, name, count) in playlists {
                let pending = self.downloads.pending_in(id);
                let badge = if pending > 0 { format!("⬇{pending}") } else { count.to_string() };
                nav(ui, &mut self.page, Page::Playlist(id), "≡", &name, badge);
            }
        });
        ui.with_layout(Layout::bottom_up(Align::Min), |ui| {
            ui.add_space(14.0);
            if ui
                .add_sized(Vec2::new(ui.available_width(), 38.0), egui::Button::new("Import Spotify playlist").fill(SURFACE).corner_radius(10))
                .clicked()
            {
                self.dialog = Some(Dialog::SpotifyLink { link: String::new() });
            }
            ui.add_space(4.0);
            if ui
                .add_sized(Vec2::new(ui.available_width(), 38.0), egui::Button::new("Add audio files").fill(SURFACE).corner_radius(10))
                .on_hover_text("Add your own MP3, M4A, FLAC, WAV… files. You can also drag files or folders onto the window.")
                .clicked()
            {
                let target = if let Page::Playlist(id) = self.page { Some(id) } else { None };
                self.pick_files(target);
            }
        });
    }

    fn library_page(&mut self, ui: &mut egui::Ui, snap: &Snapshot) {
        let mut songs = self.songs();
        if self.total_bytes.0 != songs.len() {
            let bytes = songs.iter().filter_map(|s| std::fs::metadata(s.path()).ok()).map(|m| m.len()).sum();
            self.total_bytes = (songs.len(), bytes);
        }
        match self.sort {
            Sort::Recent => songs.sort_by(|a, b| b.added_at.cmp(&a.added_at)),
            Sort::Title => songs.sort_by_key(|s| s.title.to_lowercase()),
            Sort::Artist => songs.sort_by_key(|s| (s.artist.to_lowercase(), s.title.to_lowercase())),
        }
        let q = self.filter.trim().to_lowercase();
        if !q.is_empty() {
            songs.retain(|s| s.title.to_lowercase().contains(&q) || s.artist.to_lowercase().contains(&q));
        }

        ui.horizontal(|ui| {
            ui.label(RichText::new("Library").font(bold(34.0)));
            ui.with_layout(Layout::right_to_left(Align::Center), |ui| {
                egui::ComboBox::from_id_salt("sort")
                    .selected_text(match self.sort {
                        Sort::Recent => "Recently added",
                        Sort::Title => "Title",
                        Sort::Artist => "Artist",
                    })
                    .show_ui(ui, |ui| {
                        ui.selectable_value(&mut self.sort, Sort::Recent, "Recently added");
                        ui.selectable_value(&mut self.sort, Sort::Title, "Title");
                        ui.selectable_value(&mut self.sort, Sort::Artist, "Artist");
                    });
                ui.add(egui::TextEdit::singleline(&mut self.filter).hint_text("Filter songs").desired_width(220.0).margin(Margin::symmetric(10, 8)));
            });
        });
        ui.add_space(6.0);

        if self.library.lock().unwrap().songs.is_empty() {
            empty_state(ui, "No songs yet", "Search YouTube or paste a YouTube or Spotify link in Download,\nor add your own audio files (or drag them onto this window).\nSongs are saved in ~/Music/Offbeat and play offline.");
            ui.vertical_centered(|ui| {
                if primary_button(ui, "Go to Download").clicked() {
                    self.page = Page::Download;
                }
                if secondary_button(ui, "Add audio files").clicked() {
                    self.pick_files(None);
                }
            });
            return;
        }

        ui.horizontal(|ui| {
            if primary_button(ui, "▶  Play").clicked() {
                self.play(songs.clone(), None, false);
            }
            if secondary_button(ui, "🔀  Shuffle").clicked() {
                self.play(songs.clone(), None, true);
            }
            ui.with_layout(Layout::right_to_left(Align::Center), |ui| {
                ui.label(
                    RichText::new(format!("{} songs · {:.1} GB", self.total_bytes.0, self.total_bytes.1 as f64 / 1e9))
                        .color(MUTED)
                        .size(13.0),
                );
                let importing = self.downloads.importing_count();
                if importing > 0 {
                    ui.label(RichText::new(format!("Importing {importing} files… ·")).color(ACCENT).size(13.0));
                }
            });
        });
        ui.add_space(8.0);

        let cur = snap.current.as_ref().map(|c| c.id.clone());
        egui::ScrollArea::vertical().auto_shrink(false).show_rows(ui, 58.0, songs.len(), |ui, range| {
            for i in range {
                let song = songs[i].clone();
                let resp = song_row(ui, &song, cur.as_deref() == Some(&song.id), None);
                if resp.clicked() {
                    self.play(songs.clone(), Some(&song), snap.shuffle);
                }
                resp.context_menu(|ui| song_menu(self, ui, &song, None));
            }
        });
    }

    fn download_page(&mut self, ui: &mut egui::Ui) {
        ui.label(RichText::new("Download").font(bold(34.0)));
        ui.add_space(6.0);
        ui.horizontal(|ui| {
            let edit = ui.add(
                egui::TextEdit::singleline(&mut self.query)
                    .hint_text("Search YouTube, or paste a YouTube / Spotify playlist link")
                    .desired_width(ui.available_width() - 130.0)
                    .margin(Margin::symmetric(14, 12))
                    .font(FontId::proportional(16.0)),
            );
            if edit.lost_focus() && ui.input(|i| i.key_pressed(Key::Enter)) {
                self.submit_query();
            }
            if primary_button(ui, "Search").clicked() {
                self.target_playlist = None;
                self.submit_query();
            }
        });
        if let Some(pid) = self.target_playlist {
            let name = self.library.lock().unwrap().playlist(pid).map(|p| p.name.clone());
            match name {
                Some(name) => {
                    ui.horizontal(|ui| {
                        ui.label(RichText::new(format!("Downloads go to “{name}”")).color(ACCENT).size(13.0));
                        if ui.small_button("✕").on_hover_text("Stop adding to the playlist").clicked() {
                            self.target_playlist = None;
                        }
                    });
                }
                None => self.target_playlist = None,
            }
        }
        ui.label(RichText::new("Songs are converted to MP3 and saved in ~/Music/Offbeat.").color(MUTED).size(13.0));
        ui.add_space(10.0);

        egui::ScrollArea::vertical().auto_shrink(false).show(ui, |ui| {
            let jobs = self.downloads.jobs();
            if !jobs.is_empty() {
                ui.horizontal(|ui| {
                    let active = jobs.iter().filter(|j| j.state.is_active()).count();
                    section_label(ui, &if active > 0 { format!("Downloading · {active} left") } else { "Downloads".into() });
                    ui.with_layout(Layout::right_to_left(Align::Center), |ui| {
                        if jobs.iter().any(|j| !j.state.is_active()) && ui.small_button("Clear finished").clicked() {
                            self.downloads.clear_finished();
                        }
                        if jobs.iter().any(|j| j.state == JobState::Queued) && ui.small_button("Cancel queued").clicked() {
                            self.downloads.cancel_queued();
                        }
                    });
                });
                for job in jobs.iter().take(80) {
                    egui::Frame::new().fill(SIDEBAR).corner_radius(10).inner_margin(Margin::symmetric(12, 8)).show(ui, |ui| {
                        ui.set_width(ui.available_width());
                        ui.horizontal(|ui| {
                            ui.allocate_ui_with_layout(Vec2::new(ui.available_width() - 120.0, 36.0), Layout::top_down(Align::Min), |ui| {
                                ui.spacing_mut().item_spacing.y = 2.0;
                                ui.add(egui::Label::new(RichText::new(&job.title).size(14.5)).truncate());
                                ui.add(egui::Label::new(RichText::new(&job.artist).size(12.5).color(MUTED)).truncate());
                            });
                            ui.with_layout(Layout::right_to_left(Align::Center), |ui| match &job.state {
                                JobState::Queued => {
                                    ui.label(RichText::new("Queued").color(MUTED).size(13.0));
                                }
                                JobState::Resolving => {
                                    ui.label(RichText::new("Finding…").color(MUTED).size(13.0));
                                }
                                JobState::Downloading(p) => {
                                    ui.label(RichText::new(format!("{:.0}%", p * 100.0)).color(ACCENT).size(13.0));
                                }
                                JobState::Converting => {
                                    ui.label(RichText::new("Converting…").color(ACCENT).size(13.0));
                                }
                                JobState::Done => {
                                    ui.label(RichText::new("✔ Saved").color(ACCENT).size(13.0));
                                }
                                JobState::Failed(_) => {
                                    if ui.small_button("Retry").clicked() {
                                        self.downloads.retry(job.id);
                                    }
                                    if job.spotify.is_some() && ui.small_button("Search").clicked() {
                                        let main = job.artist.split(',').next().unwrap_or(&job.artist).trim().to_string();
                                        self.downloads.dismiss(job.id);
                                        self.query = format!("{main} {}", job.title);
                                        self.submit_query();
                                        self.target_playlist = job.playlist;
                                    }
                                }
                            });
                        });
                        match &job.state {
                            JobState::Downloading(p) => {
                                ui.add(egui::ProgressBar::new(*p).desired_height(4.0).fill(ACCENT));
                            }
                            JobState::Failed(msg) => {
                                ui.label(RichText::new(msg).color(DANGER).size(12.5));
                            }
                            _ => {}
                        }
                    });
                    ui.add_space(4.0);
                }
                ui.add_space(14.0);
            }

            let (loading, results, error) = {
                let s = self.search.lock().unwrap();
                (s.loading, s.results.clone(), s.error.clone())
            };
            if loading {
                ui.vertical_centered(|ui| ui.spinner());
            }
            if let Some(e) = error {
                ui.label(RichText::new(e).color(DANGER));
            }
            if !results.is_empty() {
                section_label(ui, "Results");
            }
            for r in results {
                let (rect, resp) = ui.allocate_exact_size(Vec2::new(ui.available_width(), 66.0), Sense::hover());
                if resp.hovered() {
                    ui.painter().rect_filled(rect, 10, HOVER);
                }
                let mut row = ui.new_child(UiBuilder::new().max_rect(rect.shrink2(Vec2::new(10.0, 6.0))).layout(Layout::left_to_right(Align::Center)));
                row.add(egui::Image::new(r.thumbnail_url()).fit_to_exact_size(Vec2::new(96.0, 54.0)).corner_radius(6));
                let w = (row.available_width() - 140.0).max(80.0);
                row.allocate_ui_with_layout(Vec2::new(w, 54.0), Layout::top_down(Align::Min), |ui| {
                    ui.spacing_mut().item_spacing.y = 2.0;
                    ui.add(egui::Label::new(RichText::new(&r.title).size(15.0)).truncate());
                    let meta = match &r.duration_text {
                        Some(d) => format!("{} · {}", r.channel, d),
                        None => r.channel.clone(),
                    };
                    ui.add(egui::Label::new(RichText::new(meta).size(13.0).color(MUTED)).truncate());
                });
                row.with_layout(Layout::right_to_left(Align::Center), |ui| match self.downloads.status(&r.id) {
                    Some(JobState::Done) => {
                        let in_target = self.target_playlist.map(|pid| {
                            self.library.lock().unwrap().playlist(pid).map(|p| p.song_ids.contains(&r.id)).unwrap_or(true)
                        });
                        if in_target == Some(false) {
                            if ui.button("Add to playlist").clicked() {
                                let pid = self.target_playlist.unwrap();
                                self.library.lock().unwrap().add_to_playlist(&r.id, pid);
                            }
                        } else {
                            ui.label(RichText::new("✔ In library").color(ACCENT));
                        }
                    }
                    Some(JobState::Downloading(p)) => {
                        ui.add(egui::ProgressBar::new(p).desired_width(110.0).desired_height(6.0).fill(ACCENT));
                    }
                    Some(JobState::Queued) | Some(JobState::Resolving) | Some(JobState::Converting) => {
                        ui.spinner();
                    }
                    Some(JobState::Failed(_)) => {
                        if ui.button(RichText::new("Retry").color(DANGER)).clicked() {
                            self.downloads.download(&r, self.target_playlist);
                        }
                    }
                    None => {
                        if ui.add(egui::Button::new(RichText::new("⬇  Download").color(BG).font(bold(14.0))).fill(ACCENT).corner_radius(10)).clicked() {
                            self.downloads.download(&r, self.target_playlist);
                        }
                    }
                });
            }
        });
    }

    fn playlist_page(&mut self, ui: &mut egui::Ui, id: u64, snap: &Snapshot) {
        let (playlist, songs) = {
            let lib = self.library.lock().unwrap();
            (lib.playlist(id).cloned(), lib.songs_in(id))
        };
        let Some(playlist) = playlist else {
            self.page = Page::Library;
            return;
        };
        let pending = self.downloads.pending_in(id);
        let total: f64 = songs.iter().map(|s| s.duration).sum();

        ui.horizontal(|ui| {
            match songs.iter().find(|s| s.has_art) {
                Some(s) => art(ui, &s.id, &s.title, true, 132.0, 14),
                None => {
                    let (rect, _) = ui.allocate_exact_size(Vec2::splat(132.0), Sense::hover());
                    ui.painter().rect_filled(rect, 14, tint(&id.to_string()));
                    ui.painter().text(rect.left_bottom() + Vec2::new(12.0, -12.0), egui::Align2::LEFT_BOTTOM, &playlist.name, bold(20.0), BG);
                }
            }
            ui.add_space(8.0);
            ui.vertical(|ui| {
                ui.add_space(8.0);
                section_label(ui, if playlist.source_url.is_some() { "Imported from Spotify" } else { "Playlist" });
                ui.label(RichText::new(&playlist.name).font(bold(32.0)));
                let mut meta = format!("{} songs · {} min", songs.len(), (total / 60.0) as u64);
                if pending > 0 {
                    meta += &format!(" · {pending} downloading");
                }
                ui.label(RichText::new(meta).color(MUTED).size(13.5));
                ui.add_space(6.0);
                ui.horizontal(|ui| {
                    if primary_button(ui, "▶  Play").clicked() {
                        self.play(songs.clone(), None, false);
                    }
                    if secondary_button(ui, "🔀  Shuffle").clicked() {
                        self.play(songs.clone(), None, true);
                    }
                    ui.menu_button(RichText::new("•••").size(16.0), |ui| {
                        if ui.button("Add audio files…").clicked() {
                            self.pick_files(Some(id));
                            ui.close();
                        }
                        if ui.button("Rename…").clicked() {
                            self.dialog = Some(Dialog::Rename { id, name: playlist.name.clone() });
                            ui.close();
                        }
                        if ui.button(RichText::new("Delete playlist…").color(DANGER)).clicked() {
                            self.dialog = Some(Dialog::ConfirmDelete { id, name: playlist.name.clone() });
                            ui.close();
                        }
                    });
                });
            });
        });
        ui.add_space(12.0);

        if songs.is_empty() {
            empty_state(
                ui,
                if pending > 0 { "Downloading…" } else { "Empty playlist" },
                if pending > 0 { "Songs appear here as they finish downloading." } else { "Right-click any song in your library → Add to playlist,\nor drag audio files onto this window." },
            );
            return;
        }
        let cur = snap.current.as_ref().map(|c| c.id.clone());
        let len = songs.len();
        egui::ScrollArea::vertical().auto_shrink(false).show_rows(ui, 58.0, len, |ui, range| {
            for i in range {
                let song = songs[i].clone();
                let resp = song_row(ui, &song, cur.as_deref() == Some(&song.id), Some(i));
                if resp.clicked() {
                    self.play(songs.clone(), Some(&song), snap.shuffle);
                }
                resp.context_menu(|ui| song_menu(self, ui, &song, Some((id, i, len))));
            }
        });
    }

    fn player_bar(&mut self, ui: &mut egui::Ui, snap: &Snapshot) {
        let full = ui.available_rect_before_wrap();
        let side_w = (full.width() * 0.28).clamp(200.0, 320.0);

        // Left: now playing
        let left = egui::Rect::from_min_size(full.min, Vec2::new(side_w, full.height()));
        let mut l = ui.new_child(UiBuilder::new().max_rect(left).layout(Layout::left_to_right(Align::Center)));
        if let Some(song) = &snap.current {
            art(&mut l, &song.id, &song.title, song.has_art, 56.0, 8);
            l.allocate_ui_with_layout(Vec2::new(l.available_width(), 56.0), Layout::top_down(Align::Min), |ui| {
                ui.add_space(8.0);
                ui.spacing_mut().item_spacing.y = 2.0;
                ui.add(egui::Label::new(RichText::new(&song.title).font(bold(15.0))).truncate());
                ui.add(egui::Label::new(RichText::new(&song.artist).size(13.0).color(MUTED)).truncate());
            });
        } else if let Some(e) = &snap.error {
            l.label(RichText::new(e).color(DANGER).size(13.0));
        } else {
            l.label(RichText::new("Nothing playing").color(MUTED));
        }

        // Right: volume
        let right = egui::Rect::from_min_size(egui::pos2(full.right() - side_w, full.top()), Vec2::new(side_w, full.height()));
        let mut r = ui.new_child(UiBuilder::new().max_rect(right).layout(Layout::right_to_left(Align::Center)));
        let mut vol = snap.volume;
        r.spacing_mut().slider_width = 110.0;
        if r.add(egui::Slider::new(&mut vol, 0.0..=1.0).show_value(false)).changed() {
            self.player.send(Cmd::Volume(vol));
        }
        r.label(RichText::new(if vol == 0.0 { "🔇" } else { "🔊" }).color(MUTED));

        // Center: transport + seek
        let center = egui::Rect::from_min_max(egui::pos2(left.right() + 20.0, full.top()), egui::pos2(right.left() - 20.0, full.bottom()));
        let mut c = ui.new_child(UiBuilder::new().max_rect(center).layout(Layout::top_down(Align::Center)));
        c.add_space(6.0);
        c.horizontal(|ui| {
            let controls_w = 5.0 * 36.0 + 4.0 * 10.0 + 10.0;
            ui.add_space(((ui.available_width() - controls_w) / 2.0).max(0.0));
            if icon_button(ui, "🔀", 16.0, if snap.shuffle { ACCENT } else { MUTED }, "Shuffle").clicked() {
                self.player.send(Cmd::SetShuffle(!snap.shuffle));
            }
            if icon_button(ui, "⏮", 20.0, TEXT, "Previous").clicked() {
                self.player.send(Cmd::Previous);
            }
            let play_icon = if snap.playing { "⏸" } else { "▶" };
            let btn = ui.add(egui::Button::new(RichText::new(play_icon).size(18.0).color(BG)).fill(ACCENT).corner_radius(20).min_size(Vec2::splat(40.0)));
            if btn.on_hover_text("Play / pause (Space)").clicked() {
                if snap.current.is_none() {
                    let songs = self.songs();
                    self.play(songs, None, false);
                } else {
                    self.player.send(Cmd::Toggle);
                }
            }
            if icon_button(ui, "⏭", 20.0, TEXT, "Next").clicked() {
                self.player.send(Cmd::Next);
            }
            let (rep_icon, rep_color) = match snap.repeat {
                Repeat::Off => ("🔁", MUTED),
                Repeat::All => ("🔁", ACCENT),
                Repeat::One => ("🔂", ACCENT),
            };
            if icon_button(ui, rep_icon, 16.0, rep_color, "Repeat").clicked() {
                self.player.send(Cmd::CycleRepeat);
            }
        });
        c.horizontal(|ui| {
            let shown = self.scrub.unwrap_or(snap.position);
            ui.label(RichText::new(format_time(shown)).color(MUTED).size(12.0).monospace());
            let w = (ui.available_width() - 50.0).max(60.0);
            ui.spacing_mut().slider_width = w;
            let mut pos = shown;
            let resp = ui.add_enabled(snap.current.is_some(), egui::Slider::new(&mut pos, 0.0..=snap.duration.max(1.0)).show_value(false));
            if resp.dragged() || resp.changed() {
                self.scrub = Some(pos);
            }
            if resp.drag_stopped() || (resp.changed() && !resp.dragged()) {
                self.player.send(Cmd::Seek(pos));
                self.scrub = None;
            }
            ui.label(RichText::new(format_time(snap.duration)).color(MUTED).size(12.0).monospace());
        });
    }

    fn dialogs(&mut self, ctx: &egui::Context) {
        let Some(mut dialog) = self.dialog.take() else { return };
        let mut keep = true;
        let modal = egui::Modal::new(egui::Id::unique("offbeat-dialog")).frame(
            egui::Frame::new().fill(SURFACE).corner_radius(16).inner_margin(Margin::same(22)).stroke(Stroke::new(1.0, SURFACE2)),
        );
        let resp = modal.show(ctx, |ui| {
            ui.set_width(420.0);
            match &mut dialog {
                Dialog::NewPlaylist { name, add_song } => {
                    ui.label(RichText::new("New playlist").font(bold(22.0)));
                    ui.add_space(6.0);
                    let edit = ui.add(egui::TextEdit::singleline(name).hint_text("Name").desired_width(f32::INFINITY).margin(Margin::symmetric(12, 10)));
                    edit.request_focus();
                    ui.add_space(10.0);
                    ui.horizontal(|ui| {
                        let enter = edit.lost_focus() && ui.input(|i| i.key_pressed(Key::Enter));
                        if primary_button(ui, "Create").clicked() || enter {
                            let mut lib = self.library.lock().unwrap();
                            let id = lib.create_playlist(name, None);
                            if let Some(song) = add_song {
                                lib.add_to_playlist(song, id);
                            } else {
                                self.page = Page::Playlist(id);
                            }
                            keep = false;
                        }
                        if secondary_button(ui, "Cancel").clicked() {
                            keep = false;
                        }
                    });
                }
                Dialog::Rename { id, name } => {
                    ui.label(RichText::new("Rename playlist").font(bold(22.0)));
                    ui.add_space(6.0);
                    let edit = ui.add(egui::TextEdit::singleline(name).desired_width(f32::INFINITY).margin(Margin::symmetric(12, 10)));
                    ui.add_space(10.0);
                    ui.horizontal(|ui| {
                        let enter = edit.lost_focus() && ui.input(|i| i.key_pressed(Key::Enter));
                        if primary_button(ui, "Save").clicked() || enter {
                            self.library.lock().unwrap().rename_playlist(*id, name);
                            keep = false;
                        }
                        if secondary_button(ui, "Cancel").clicked() {
                            keep = false;
                        }
                    });
                }
                Dialog::ConfirmDelete { id, name } => {
                    ui.label(RichText::new(format!("Delete “{name}”?")).font(bold(22.0)));
                    ui.label(RichText::new("The songs stay in your library.").color(MUTED));
                    ui.add_space(10.0);
                    ui.horizontal(|ui| {
                        if ui.add(egui::Button::new(RichText::new("Delete").color(BG).font(bold(15.0))).fill(DANGER).corner_radius(12).min_size(Vec2::new(120.0, 40.0))).clicked() {
                            self.library.lock().unwrap().delete_playlist(*id);
                            self.page = Page::Library;
                            keep = false;
                        }
                        if secondary_button(ui, "Cancel").clicked() {
                            keep = false;
                        }
                    });
                }
                Dialog::SpotifyLink { link } => {
                    ui.label(RichText::new("Import from Spotify").font(bold(22.0)));
                    ui.label(RichText::new("Paste a public Spotify playlist or album link. Offbeat finds every track on YouTube and downloads it.").color(MUTED));
                    ui.add_space(6.0);
                    let edit = ui.add(egui::TextEdit::singleline(link).hint_text("https://open.spotify.com/playlist/…").desired_width(f32::INFINITY).margin(Margin::symmetric(12, 10)));
                    edit.request_focus();
                    ui.add_space(10.0);
                    let mut go = None;
                    ui.horizontal(|ui| {
                        let enter = edit.lost_focus() && ui.input(|i| i.key_pressed(Key::Enter));
                        if (primary_button(ui, "Continue").clicked() || enter) && !link.trim().is_empty() {
                            go = Some(link.trim().to_string());
                        }
                        if secondary_button(ui, "Cancel").clicked() {
                            keep = false;
                        }
                    });
                    if let Some(l) = go {
                        // Swap to the loading dialog.
                        self.open_spotify(l);
                        return;
                    }
                }
                Dialog::Notice(msg) => {
                    ui.label(RichText::new("Add audio files").font(bold(22.0)));
                    ui.add_space(4.0);
                    ui.label(RichText::new(msg.as_str()).color(MUTED));
                    ui.add_space(10.0);
                    if primary_button(ui, "OK").clicked() {
                        keep = false;
                    }
                }
                Dialog::Spotify(sd) => {
                    ui.label(RichText::new("Import from Spotify").font(bold(22.0)));
                    ui.add_space(4.0);
                    let g = sd.state.lock().unwrap();
                    if let (Some(n), false) = (&g.0, sd.name_set) {
                        sd.name = n.clone();
                        sd.name_set = true;
                    }
                    match &g.1 {
                        SpotifyState::Loading => {
                            ui.horizontal(|ui| {
                                ui.spinner();
                                ui.label(RichText::new("Reading the playlist…").color(MUTED));
                            });
                            ui.add_space(8.0);
                            if secondary_button(ui, "Cancel").clicked() {
                                keep = false;
                            }
                        }
                        SpotifyState::Failed(e) => {
                            ui.label(RichText::new(e).color(DANGER));
                            ui.add_space(8.0);
                            if secondary_button(ui, "Close").clicked() {
                                keep = false;
                            }
                        }
                        SpotifyState::Loaded { tracks } => {
                            ui.add(egui::TextEdit::singleline(&mut sd.name).font(bold(18.0)).desired_width(f32::INFINITY).margin(Margin::symmetric(12, 10)));
                            ui.label(RichText::new(format!("{} tracks · each one is found on YouTube, saved as MP3 and added to this playlist.", tracks.len())).color(MUTED).size(13.0));
                            ui.add_space(4.0);
                            egui::ScrollArea::vertical().max_height(280.0).show(ui, |ui| {
                                for (i, t) in tracks.iter().enumerate() {
                                    ui.horizontal(|ui| {
                                        ui.add_sized(Vec2::new(24.0, 18.0), egui::Label::new(RichText::new(format!("{}", i + 1)).color(MUTED).size(12.5)));
                                        ui.add(egui::Label::new(RichText::new(format!("{}  ", t.title)).size(14.0)).truncate());
                                    });
                                    ui.horizontal(|ui| {
                                        ui.add_space(34.0);
                                        ui.add(egui::Label::new(RichText::new(&t.artist).color(MUTED).size(12.5)).truncate());
                                    });
                                }
                            });
                            ui.add_space(10.0);
                            ui.horizontal(|ui| {
                                if primary_button(ui, &format!("Download {} songs", tracks.len())).clicked() {
                                    let pid = self.library.lock().unwrap().create_playlist(&sd.name, Some(sd.link.clone()));
                                    self.downloads.import(tracks.clone(), pid);
                                    self.page = Page::Playlist(pid);
                                    keep = false;
                                }
                                if secondary_button(ui, "Cancel").clicked() {
                                    keep = false;
                                }
                            });
                        }
                    }
                }
            }
        });
        if resp.should_close() {
            keep = false;
        }
        if keep && self.dialog.is_none() {
            self.dialog = Some(dialog);
        }
    }
}

fn empty_state(ui: &mut egui::Ui, title: &str, msg: &str) {
    ui.add_space(80.0);
    ui.vertical_centered(|ui| {
        ui.label(RichText::new("♫").size(48.0).color(ACCENT));
        ui.label(RichText::new(title).font(bold(22.0)));
        ui.label(RichText::new(msg).color(MUTED));
        ui.add_space(12.0);
    });
}

impl eframe::App for App {
    fn ui(&mut self, ui: &mut egui::Ui, _frame: &mut eframe::Frame) {
        let ctx = ui.ctx().clone();
        let snap = self.player.snapshot();

        // Space toggles playback when not typing.
        if !ctx.egui_wants_keyboard_input() && self.dialog.is_none() && ctx.input(|i| i.key_pressed(Key::Space)) {
            self.player.send(Cmd::Toggle);
        }
        // Files or folders dropped on the window: import them (into the open playlist, if any).
        let dropped: Vec<std::path::PathBuf> = ctx.input(|i| i.raw.dropped_files.iter().map(|f| f.path().to_path_buf()).filter(|p| !p.as_os_str().is_empty()).collect());
        if !dropped.is_empty() {
            let target = if let Page::Playlist(id) = self.page { Some(id) } else { None };
            self.downloads.import_files(dropped, target);
        }
        if let Some(msg) = self.notice.lock().unwrap().take() {
            self.dialog = Some(Dialog::Notice(msg));
        }
        // Keep the progress UI moving while downloads run.
        if self.downloads.active_count() > 0 || self.search.lock().unwrap().loading {
            ctx.request_repaint_after(std::time::Duration::from_millis(300));
        }

        egui::Panel::bottom("player")
            .exact_size(92.0)
            .frame(egui::Frame::new().fill(SIDEBAR).inner_margin(Margin::symmetric(18, 10)).stroke(Stroke::new(1.0, Color32::from_rgb(28, 28, 33))))
            .show(ui, |ui| self.player_bar(ui, &snap));

        egui::Panel::left("sidebar")
            .exact_size(232.0)
            .resizable(false)
            .frame(egui::Frame::new().fill(SIDEBAR).inner_margin(Margin::symmetric(12, 0)))
            .show(ui, |ui| self.sidebar(ui));

        egui::CentralPanel::default()
            .frame(egui::Frame::new().fill(BG).inner_margin(Margin { left: 32, right: 32, top: 26, bottom: 8 }))
            .show(ui, |ui| match self.page {
                Page::Library => self.library_page(ui, &snap),
                Page::Download => self.download_page(ui),
                Page::Playlist(id) => self.playlist_page(ui, id, &snap),
            });

        // Drop hint while files are dragged over the window.
        if ctx.input(|i| !i.raw.hovered_files.is_empty()) {
            let screen = ctx.content_rect();
            let painter = ctx.layer_painter(egui::LayerId::new(egui::Order::Foreground, egui::Id::unique("drop-hint")));
            painter.rect_filled(screen, 0, Color32::from_black_alpha(190));
            painter.rect_stroke(screen.shrink(16.0), 18, Stroke::new(2.0, ACCENT), egui::StrokeKind::Inside);
            let text = match self.page {
                Page::Playlist(_) => "Drop to add to this playlist",
                _ => "Drop to add to your library",
            };
            painter.text(screen.center(), egui::Align2::CENTER_CENTER, text, bold(26.0), ACCENT);
        }

        self.dialogs(&ctx);
    }
}

fn main() -> eframe::Result {
    paths::ensure();
    let icon = image::load_from_memory(include_bytes!("../assets/offbeat.png")).ok().map(|img| {
        let rgba = img.to_rgba8();
        egui::IconData { width: rgba.width(), height: rgba.height(), rgba: rgba.into_raw() }
    });
    let mut viewport = egui::ViewportBuilder::default()
        .with_title("Offbeat")
        .with_app_id("offbeat")
        .with_inner_size([1120.0, 740.0])
        .with_min_inner_size([760.0, 520.0]);
    if let Some(icon) = icon {
        viewport = viewport.with_icon(icon);
    }
    eframe::run_native(
        "Offbeat",
        eframe::NativeOptions { viewport, ..Default::default() },
        Box::new(|cc| Ok(Box::new(App::new(cc)))),
    )
}
