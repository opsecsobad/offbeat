#!/usr/bin/env bash
# Builds Offbeat and adds it to the app launcher (no root needed).
set -euo pipefail
cd "$(dirname "$0")"
cargo build --release
install -Dm755 target/release/offbeat "$HOME/.local/bin/offbeat"
install -Dm644 assets/offbeat.png "$HOME/.local/share/icons/hicolor/256x256/apps/offbeat.png"
mkdir -p "$HOME/.local/share/applications"
cat > "$HOME/.local/share/applications/offbeat.desktop" <<DESKTOP
[Desktop Entry]
Type=Application
Name=Offbeat
GenericName=Music Player
Comment=Offline music player: download from YouTube and Spotify playlists
Exec=$HOME/.local/bin/offbeat
Icon=$HOME/.local/share/icons/hicolor/256x256/apps/offbeat.png
Terminal=false
Categories=AudioVideo;Audio;Player;
Keywords=music;mp3;youtube;spotify;player;offline;
StartupWMClass=offbeat
DESKTOP
update-desktop-database "$HOME/.local/share/applications" 2>/dev/null || true
gtk-update-icon-cache -q "$HOME/.local/share/icons/hicolor" 2>/dev/null || true
echo "Installed. Offbeat is in the app launcher."
