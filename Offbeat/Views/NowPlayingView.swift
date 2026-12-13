import SwiftUI

struct NowPlayingView: View {
    @EnvironmentObject var player: AudioPlayer
    @EnvironmentObject var library: LibraryStore
    @Environment(\.dismiss) private var dismiss
    @State private var scrubTime: Double = 0
    @State private var scrubbing = false
    @State private var addToPlaylist: Song?
    @State private var showQueue = false

    var body: some View {
        ZStack {
            Theme.bg.ignoresSafeArea()
            if let song = player.current {
                VStack(spacing: 24) {
                    header
                    GeometryReader { geo in
                        let side = min(geo.size.width, geo.size.height)
                        ArtworkView(id: song.id, title: song.title, size: side, corner: 20)
                            .shadow(color: Theme.accent.opacity(0.12), radius: 30, y: 16)
                            .scaleEffect(player.isPlaying ? 1 : 0.9)
                            .animation(.spring(response: 0.4, dampingFraction: 0.7), value: player.isPlaying)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                    titleRow(song)
                    scrubber
                    controls
                    volumeSlider
                    HStack {
                        Label("Offline", systemImage: "checkmark")
                            .font(.footnote)
                            .foregroundColor(Theme.secondary)
                        Spacer()
                        RoutePicker().frame(width: 44, height: 44).accessibilityLabel("AirPlay")
                    }
                }
                .padding(.horizontal, 28)
                .padding(.top, 16)
                .padding(.bottom, 12)
            } else {
                EmptyStateView(icon: "play.slash", title: "Nothing playing", message: "Pick a song from your library.")
            }
        }
        .sheet(item: $addToPlaylist) { AddToPlaylistSheet(song: $0) }
        .sheet(isPresented: $showQueue) { QueueView() }
    }

    private var header: some View {
        HStack {
            Button { dismiss() } label: {
                Image(systemName: "chevron.down").font(.title3.weight(.semibold)).frame(width: 44, height: 44)
            }
            .accessibilityLabel("Close")
            Spacer()
            Text("Now Playing")
                .font(.footnote.weight(.semibold))
                .foregroundColor(Theme.secondary)
                .textCase(.uppercase)
            Spacer()
            Button { showQueue = true } label: {
                Image(systemName: "list.bullet").font(.title3).frame(width: 44, height: 44)
            }
            .accessibilityLabel("Queue")
        }
        .foregroundColor(Theme.secondary)
    }

    private func titleRow(_ song: Song) -> some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text(song.title).font(.title2.weight(.bold)).lineLimit(2)
                Text(song.artist).font(.body).foregroundColor(Theme.secondary).lineLimit(1)
            }
            Spacer(minLength: 0)
            Button { addToPlaylist = song } label: {
                Image(systemName: "plus")
                    .font(.body.weight(.bold))
                    .frame(width: 44, height: 44)
                    .background(Theme.surface, in: Circle())
            }
            .foregroundColor(.white)
            .accessibilityLabel("Add to playlist")
        }
    }

    private var scrubber: some View {
        VStack(spacing: 6) {
            Slider(value: Binding(
                get: { scrubbing ? scrubTime : player.currentTime },
                set: { scrubTime = $0 }
            ), in: 0...max(player.duration, 1)) { editing in
                if editing {
                    scrubTime = player.currentTime
                    scrubbing = true
                    player.isScrubbing = true
                } else {
                    player.seek(to: scrubTime)
                    scrubbing = false
                    player.isScrubbing = false
                }
            }
            .tint(.white)
            HStack {
                Text(formatTime(scrubbing ? scrubTime : player.currentTime))
                Spacer()
                Text("-" + formatTime(max(0, player.duration - (scrubbing ? scrubTime : player.currentTime))))
            }
            .font(.caption.monospacedDigit())
            .foregroundColor(Theme.secondary)
        }
    }

    /// 0–200%. Past 100% the app boosts the audio itself, on top of the phone's volume.
    private var volumeSlider: some View {
        HStack(spacing: 10) {
            Image(systemName: player.volume == 0 ? "speaker.slash.fill" : "speaker.fill")
                .frame(width: 20)
            Slider(value: Binding(
                get: { player.volume },
                // Snap to 100% so it's easy to get back to normal.
                set: { player.volume = abs($0 - 1) < 0.04 ? 1 : $0 }
            ), in: 0...2)
            .tint(player.volume > 1 ? Theme.accent : .white)
            Text("\(Int((player.volume * 100).rounded()))%")
                .font(.caption.monospacedDigit())
                .frame(width: 42, alignment: .trailing)
        }
        .foregroundColor(Theme.secondary)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("App volume")
        .accessibilityValue("\(Int((player.volume * 100).rounded())) percent")
        .accessibilityAdjustableAction { dir in
            switch dir {
            case .increment: player.volume = min(2, player.volume + 0.1)
            case .decrement: player.volume = max(0, player.volume - 0.1)
            @unknown default: break
            }
        }
    }

    private var controls: some View {
        HStack {
            Button { player.setShuffle(!player.isShuffled) } label: {
                Image(systemName: "shuffle").font(.title3.weight(.semibold)).frame(width: 44, height: 44)
            }
            .foregroundColor(player.isShuffled ? Theme.accent : Theme.secondary)
            .accessibilityLabel(player.isShuffled ? "Shuffle on" : "Shuffle off")
            Spacer()
            Button { player.previous() } label: {
                Image(systemName: "backward.fill").font(.system(size: 30)).frame(width: 56, height: 56)
            }
            .accessibilityLabel("Previous")
            Spacer()
            Button { player.togglePlayPause() } label: {
                Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 30))
                    .foregroundColor(Theme.bg)
                    .frame(width: 76, height: 76)
                    .background(Theme.accent, in: Circle())
            }
            .accessibilityLabel(player.isPlaying ? "Pause" : "Play")
            Spacer()
            Button { player.next() } label: {
                Image(systemName: "forward.fill").font(.system(size: 30)).frame(width: 56, height: 56)
            }
            .accessibilityLabel("Next")
            Spacer()
            Button { player.cycleRepeat() } label: {
                Image(systemName: player.repeatMode == .one ? "repeat.1" : "repeat")
                    .font(.title3.weight(.semibold))
                    .frame(width: 44, height: 44)
            }
            .foregroundColor(player.repeatMode == .off ? Theme.secondary : Theme.accent)
            .accessibilityLabel("Repeat \(player.repeatMode.rawValue)")
        }
        .foregroundColor(.white)
        .buttonStyle(.plain)
    }
}

struct QueueView: View {
    @EnvironmentObject var player: AudioPlayer
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                let upcoming = Array(player.queue.enumerated()).filter { $0.offset > player.index }
                if let cur = player.current {
                    Section("Now Playing") {
                        SongRow(song: cur, isCurrent: true).listRowBackground(Theme.bg)
                    }
                }
                Section(upcoming.isEmpty ? "Nothing up next" : "Up Next") {
                    ForEach(upcoming, id: \.offset) { item in
                        SongRow(song: item.element).listRowBackground(Theme.bg)
                    }
                }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .background(Theme.bg)
            .navigationTitle("Queue")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
        .presentationDetents([.medium, .large])
    }
}
