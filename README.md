# Offbeat

An offline music player for iPhone that you sideload with [SideStore](https://sidestore.io).

- **Search YouTube** or **paste a YouTube link** and save the song to your phone.
- **Add your own audio files** (MP3, M4A, WAV, AIFF, FLAC…) from the Files app, iCloud Drive or AirDrop: tap **+** in Library, or **⋯ → Import Files** in a playlist. Title, artist and cover art come from the file's tags (or an "Artist - Title" file name).
- **Paste a Spotify playlist or album link.** Offbeat reads the tracklist, finds each song on YouTube one at a time, downloads it, and puts it in a matching playlist.
- **Background playback.** Music keeps playing when you lock the phone or switch apps.
- **Lock screen and Control Center controls**: play/pause, next/previous, scrubbing, artwork. AirPods and CarPlay buttons work too.
- **Playlists**: create, rename, reorder, add/remove songs.
- **Shuffle and repeat** (all / one), "Play Next" and an up-next queue.
- Dark UI with album art taken from the video thumbnail.
- Songs are stored in `Offbeat/Music` in the Files app, so you can see or back them up there.

## Install

1. On your iPhone, open the [latest release](../../releases/latest) and download `Offbeat.ipa`.
2. Open **SideStore → My Apps → +** and pick `Offbeat.ipa`.
3. Like any sideloaded app, it needs a refresh in SideStore every 7 days.

## Notes

- **Audio format:** songs are saved as **M4A (AAC)**, not MP3. That is the audio track YouTube serves, saved without re-encoding, so there's no quality loss. iOS has no built-in MP3 encoder, and converting to MP3 would only make the file bigger and lower its quality. M4A plays everywhere MP3 does.
- **Spotify import** works with *public* playlists and albums through Spotify's embed page, so no Spotify account or API key is needed. Very long playlists may be cut off at the first 100 tracks.
- **How Spotify tracks are matched:** Offbeat looks each track up in YouTube Music's song catalogue first (official audio, with proper title, artist and length). It only falls back to regular YouTube when the upload's title has the song's own words, is by the right artist and is about the right length. If nothing is a confident match, it downloads nothing and shows a **Search** button so you can pick the song yourself. That beats saving the wrong song under the right name.
- **Playlists imported with v1.0.0** may have some wrong songs. Open the playlist, tap **⋯ → Re-match from Spotify**, and Offbeat looks every track up again, downloads the right versions, removes the wrong ones and restores Spotify's order.
- **Song length:** v1.0.0 saved YouTube's fragmented audio files as they were, and iOS showed some of them at double length with silence after the song. Downloads are now rewritten into normal M4A files, and songs you already have are repaired automatically the first time v1.1.0 opens.
- Stream extraction uses [YouTubeKit](https://github.com/alexeichhorn/YouTubeKit). If on-device extraction fails, it falls back to YouTubeKit's remote extractor. If YouTube breaks extraction, pushing a new tag rebuilds the app with the latest YouTubeKit.
- Downloading copyrighted music may break YouTube's terms. Use it for music you have the right to keep.

## Linux

A desktop version lives in [`linux/`](linux): Rust + egui, saves real **MP3s** to `~/Music/Offbeat`, has the same YouTube search, Spotify import, matcher, playlists, shuffle/repeat, and media keys / MPRIS controls.

Add your own files with **Add audio files** in the sidebar (or **••• → Add audio files…** in a playlist), or just drag files or whole folders onto the window. MP3, M4A, FLAC, OGG and WAV are copied as they are; anything else (Opus, WMA, AIFF…) is converted to MP3. The file picker uses `zenity` or `kdialog`.

Needs `yt-dlp` and `ffmpeg`. Then run:

```sh
linux/install.sh
```

It builds the app, installs it to `~/.local/bin/offbeat` and adds **Offbeat** to the app launcher.

## Building

The IPA is built by GitHub Actions on macOS (`.github/workflows/build.yml`), using [XcodeGen](https://github.com/yonaskolb/XcodeGen):

```sh
brew install xcodegen
xcodegen generate
open Offbeat.xcodeproj
```

To ship a release, push a tag: `git tag v1.1.1 && git push --tags`. The workflow attaches the unsigned `Offbeat.ipa` to the release, and SideStore signs it when you install it.
