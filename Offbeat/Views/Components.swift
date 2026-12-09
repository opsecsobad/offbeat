import AVKit
import SwiftUI

struct ArtworkView: View {
    let id: String
    let title: String
    var size: CGFloat = 48
    var corner: CGFloat = 8

    var body: some View {
        Group {
            if let img = Artwork.image(for: id) {
                Image(uiImage: img).resizable().scaledToFill()
            } else {
                ZStack {
                    Theme.tint(for: id)
                    Text(initials)
                        .font(.system(size: size * 0.34, weight: .heavy, design: .rounded))
                        .foregroundColor(Theme.bg)
                }
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: corner, style: .continuous))
        .accessibilityHidden(true)
    }

    private var initials: String {
        String(title.split(separator: " ").prefix(2).compactMap(\.first)).uppercased()
    }
}

struct SongRow: View {
    let song: Song
    var isCurrent = false

    var body: some View {
        HStack(spacing: 12) {
            ArtworkView(id: song.id, title: song.title)
            VStack(alignment: .leading, spacing: 2) {
                Text(song.title)
                    .font(.body.weight(.medium))
                    .foregroundColor(isCurrent ? Theme.accent : .primary)
                    .lineLimit(1)
                Text("\(song.artist) · \(formatTime(song.duration))")
                    .font(.footnote)
                    .foregroundColor(Theme.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
            if isCurrent {
                Image(systemName: "waveform")
                    .foregroundColor(Theme.accent)
                    .font(.footnote.weight(.bold))
                    .accessibilityLabel("Now playing")
            }
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
    }
}

/// Play + Shuffle pair used at the top of the library and playlists.
struct PlayShuffleButtons: View {
    let songs: [Song]
    @EnvironmentObject var player: AudioPlayer

    var body: some View {
        HStack(spacing: 10) {
            Button { player.play(songs) } label: {
                Label("Play", systemImage: "play.fill")
                    .font(.headline)
                    .frame(maxWidth: .infinity, minHeight: 48)
                    .background(Theme.accent, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .foregroundColor(Theme.bg)
            }
            Button { player.play(songs, shuffled: true) } label: {
                Label("Shuffle", systemImage: "shuffle")
                    .font(.headline)
                    .frame(maxWidth: .infinity, minHeight: 48)
                    .background(Theme.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .foregroundColor(.white)
            }
        }
        .buttonStyle(.plain)
        .disabled(songs.isEmpty)
        .opacity(songs.isEmpty ? 0.4 : 1)
    }
}

struct EmptyStateView: View {
    let icon: String
    let title: String
    let message: String

    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: icon)
                .font(.system(size: 44, weight: .semibold))
                .foregroundColor(Theme.accent)
            Text(title).font(.title3.weight(.bold))
            Text(message)
                .font(.subheadline)
                .foregroundColor(Theme.secondary)
                .multilineTextAlignment(.center)
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct MiniPlayer: View {
    @EnvironmentObject var player: AudioPlayer

    var body: some View {
        if let song = player.current {
            HStack(spacing: 12) {
                ArtworkView(id: song.id, title: song.title, size: 44)
                VStack(alignment: .leading, spacing: 1) {
                    Text(song.title).font(.subheadline.weight(.semibold)).lineLimit(1)
                    Text(song.artist).font(.footnote).foregroundColor(Theme.secondary).lineLimit(1)
                }
                Spacer(minLength: 0)
                Button { player.togglePlayPause() } label: {
                    Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                        .font(.title3)
                        .frame(width: 44, height: 44)
                }
                .accessibilityLabel(player.isPlaying ? "Pause" : "Play")
                Button { player.next() } label: {
                    Image(systemName: "forward.fill")
                        .font(.title3)
                        .frame(width: 44, height: 44)
                }
                .accessibilityLabel("Next")
            }
            .foregroundColor(.white)
            .padding(.horizontal, 8)
            .frame(height: 60)
            .background(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(Color(red: 31 / 255, green: 31 / 255, blue: 37 / 255))
                    .shadow(color: .black.opacity(0.5), radius: 12, y: 6)
            )
            .overlay(alignment: .bottom) {
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Capsule().fill(Theme.surface2)
                        Capsule().fill(Theme.accent)
                            .frame(width: geo.size.width * progress)
                    }
                }
                .frame(height: 2)
                .padding(.horizontal, 16)
            }
            .contentShape(Rectangle())
            .onTapGesture { player.showNowPlaying = true }
            .padding(.horizontal, 8)
            .padding(.bottom, 6)
        }
    }

    private var progress: CGFloat {
        guard player.duration > 0 else { return 0 }
        return CGFloat(min(1, max(0, player.currentTime / player.duration)))
    }
}

struct RoutePicker: UIViewRepresentable {
    func makeUIView(context: Context) -> AVRoutePickerView {
        let v = AVRoutePickerView()
        v.tintColor = UIColor(Theme.secondary)
        v.activeTintColor = UIColor(Theme.accent)
        v.prioritizesVideoDevices = false
        return v
    }
    func updateUIView(_ uiView: AVRoutePickerView, context: Context) {}
}

/// Shared long-press / swipe actions for a song.
struct SongMenu: View {
    let song: Song
    @Binding var addToPlaylist: Song?
    @EnvironmentObject var player: AudioPlayer
    @EnvironmentObject var library: LibraryStore

    var body: some View {
        Button { player.playNext(song) } label: { Label("Play Next", systemImage: "text.insert") }
        Button { addToPlaylist = song } label: { Label("Add to Playlist…", systemImage: "text.badge.plus") }
        Button(role: .destructive) { library.delete(song) } label: { Label("Delete from Library", systemImage: "trash") }
    }
}

struct AddToPlaylistSheet: View {
    let song: Song
    @EnvironmentObject var library: LibraryStore
    @Environment(\.dismiss) private var dismiss
    @State private var newName = ""
    @State private var creating = false

    var body: some View {
        NavigationStack {
            List {
                Button { creating = true } label: {
                    Label("New Playlist", systemImage: "plus")
                        .foregroundColor(Theme.accent)
                }
                .listRowBackground(Theme.surface)
                ForEach(library.playlists) { p in
                    Button {
                        library.add(songID: song.id, to: p.id)
                        dismiss()
                    } label: {
                        HStack {
                            Text(p.name).foregroundColor(.white)
                            Spacer()
                            if p.songIDs.contains(song.id) {
                                Image(systemName: "checkmark").foregroundColor(Theme.accent)
                            }
                        }
                    }
                    .listRowBackground(Theme.surface)
                }
            }
            .scrollContentBackground(.hidden)
            .background(Theme.bg)
            .navigationTitle("Add to Playlist")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
            .alert("New Playlist", isPresented: $creating) {
                TextField("Name", text: $newName)
                Button("Cancel", role: .cancel) { newName = "" }
                Button("Create") {
                    let p = library.createPlaylist(name: newName)
                    library.add(songID: song.id, to: p.id)
                    newName = ""
                    dismiss()
                }
            }
        }
        .presentationDetents([.medium, .large])
    }
}

/// Presents the Files picker for audio and imports what the user picks.
struct AudioFileImporter: ViewModifier {
    @Binding var isPresented: Bool
    var playlistID: UUID?
    @State private var working = false
    @State private var failed: [String] = []

    func body(content: Content) -> some View {
        content
            .fileImporter(isPresented: $isPresented, allowedContentTypes: LocalImport.types, allowsMultipleSelection: true) { result in
                guard case .success(let urls) = result, !urls.isEmpty else { return }
                working = true
                Task { @MainActor in
                    failed = await LocalImport.importFiles(urls, into: playlistID)
                    working = false
                }
            }
            .overlay {
                if working {
                    VStack(spacing: 10) {
                        ProgressView()
                        Text("Importing…").font(.footnote).foregroundColor(Theme.secondary)
                    }
                    .padding(24)
                    .background(Theme.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                }
            }
            .alert("Couldn't import", isPresented: Binding(get: { !failed.isEmpty }, set: { if !$0 { failed = [] } })) {
                Button("OK", role: .cancel) {}
            } message: {
                Text("These files can't be played on iPhone or couldn't be read:\n" + failed.joined(separator: "\n"))
            }
    }
}

extension View {
    func audioFileImporter(isPresented: Binding<Bool>, into playlistID: UUID? = nil) -> some View {
        modifier(AudioFileImporter(isPresented: isPresented, playlistID: playlistID))
    }
}
