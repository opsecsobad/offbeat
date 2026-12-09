# Offbeat

An offline music player for iPhone that you sideload with [SideStore](https://sidestore.io).

- **Search YouTube** or **paste a YouTube link** and save the song to your phone.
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
- Offbeat matches each Spotify track to a YouTube upload by title, artist and length. Now and then it may pick a different version. If that happens, delete the song and download the right one from search.
- Stream extraction uses [YouTubeKit](https://github.com/alexeichhorn/YouTubeKit). If on-device extraction fails, it falls back to YouTubeKit's remote extractor. If YouTube breaks extraction, pushing a new tag rebuilds the app with the latest YouTubeKit.
- Downloading copyrighted music may break YouTube's terms. Use it for music you have the right to keep.

## Building

The IPA is built by GitHub Actions on macOS (`.github/workflows/build.yml`), using [XcodeGen](https://github.com/yonaskolb/XcodeGen):

```sh
brew install xcodegen
xcodegen generate
open Offbeat.xcodeproj
```

To ship a release, push a tag: `git tag v1.0.1 && git push --tags`. The workflow attaches the unsigned `Offbeat.ipa` to the release, and SideStore signs it when you install it.
