import SwiftUI

struct PlaylistsView: View {
    @EnvironmentObject var library: LibraryStore
    @EnvironmentObject var downloads: DownloadManager
    @State private var creating = false
    @State private var importing = false
    @State private var newName = ""
    @State private var spotifyLink = ""
    @State private var spotify: SpotifyRequest?

    private let columns = [GridItem(.flexible(), spacing: 12), GridItem(.flexible(), spacing: 12)]

    var body: some View {
        NavigationStack {
            Group {
                if library.playlists.isEmpty {
                    VStack(spacing: 16) {
                        EmptyStateView(icon: "music.note.list",
                                       title: "No playlists",
                                       message: "Make one from your downloaded songs, or import a Spotify playlist and Offbeat will find every track on YouTube.")
                            .frame(maxHeight: 280)
                        Button { creating = true } label: {
                            Text("New Playlist").font(.headline).frame(maxWidth: .infinity, minHeight: 48)
                                .background(Theme.accent, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                                .foregroundColor(Theme.bg)
                        }
                        Button { importing = true } label: {
                            Text("Import from Spotify").font(.headline).frame(maxWidth: .infinity, minHeight: 48)
                                .background(Theme.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                                .foregroundColor(.white)
                        }
                    }
                    .buttonStyle(.plain)
                    .padding(.horizontal, 20)
                    .frame(maxHeight: .infinity)
                } else {
                    ScrollView {
                        LazyVGrid(columns: columns, spacing: 16) {
                            ForEach(library.playlists) { p in
                                NavigationLink(value: p.id) {
                                    PlaylistTile(playlist: p, pending: downloads.pending(in: p.id))
                                }
                                .buttonStyle(.plain)
                                .contextMenu {
                                    Button(role: .destructive) { library.deletePlaylist(p.id) } label: {
                                        Label("Delete Playlist", systemImage: "trash")
                                    }
                                }
                            }
                        }
                        .padding(.horizontal, 20)
                        .padding(.vertical, 8)
                    }
                }
            }
            .background(Theme.bg.ignoresSafeArea())
            .navigationTitle("Playlists")
            .navigationDestination(for: UUID.self) { PlaylistDetailView(playlistID: $0) }
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Menu {
                        Button { creating = true } label: { Label("New Playlist", systemImage: "plus") }
                        Button { importing = true } label: { Label("Import from Spotify", systemImage: "link") }
                    } label: {
                        Image(systemName: "plus.circle.fill").font(.title2)
                    }
                    .accessibilityLabel("Add playlist")
                }
            }
            .alert("New Playlist", isPresented: $creating) {
                TextField("Name", text: $newName)
                Button("Cancel", role: .cancel) { newName = "" }
                Button("Create") { library.createPlaylist(name: newName); newName = "" }
            }
            .alert("Import from Spotify", isPresented: $importing) {
                TextField("open.spotify.com/playlist/…", text: $spotifyLink)
                    .textInputAutocapitalization(.never)
                Button("Cancel", role: .cancel) { spotifyLink = "" }
                Button("Import") {
                    let link = spotifyLink
                    spotifyLink = ""
                    if !link.isEmpty { spotify = SpotifyRequest(link: link) }
                }
            } message: {
                Text("Paste a public Spotify playlist or album link.")
            }
            .sheet(item: $spotify) { SpotifyImportSheet(link: $0.link) }
        }
    }
}

struct PlaylistTile: View {
    let playlist: Playlist
    let pending: Int

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            PlaylistCover(playlist: playlist)
                .aspectRatio(1, contentMode: .fit)
            Text(playlist.name).font(.subheadline.weight(.semibold)).lineLimit(1)
            Text(pending > 0 ? "\(playlist.songIDs.count) songs · \(pending) downloading" : "\(playlist.songIDs.count) songs")
                .font(.caption)
                .foregroundColor(Theme.secondary)
                .lineLimit(1)
        }
    }
}

struct PlaylistCover: View {
    let playlist: Playlist

    var body: some View {
        GeometryReader { geo in
            let ids = Array(playlist.songIDs.filter { Artwork.image(for: $0) != nil }.prefix(4))
            ZStack(alignment: .bottomLeading) {
                if ids.count >= 4 {
                    let half = geo.size.width / 2
                    VStack(spacing: 0) {
                        HStack(spacing: 0) {
                            ArtworkView(id: ids[0], title: "", size: half, corner: 0)
                            ArtworkView(id: ids[1], title: "", size: half, corner: 0)
                        }
                        HStack(spacing: 0) {
                            ArtworkView(id: ids[2], title: "", size: half, corner: 0)
                            ArtworkView(id: ids[3], title: "", size: half, corner: 0)
                        }
                    }
                } else if let first = ids.first {
                    ArtworkView(id: first, title: "", size: geo.size.width, corner: 0)
                } else {
                    Theme.tint(for: playlist.id.uuidString)
                    Text(playlist.name)
                        .font(.system(size: 22, weight: .heavy))
                        .foregroundColor(Theme.bg)
                        .lineLimit(3)
                        .padding(12)
                }
            }
            .frame(width: geo.size.width, height: geo.size.width)
        }
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
    }
}

struct PlaylistDetailView: View {
    let playlistID: UUID
    @EnvironmentObject var library: LibraryStore
    @EnvironmentObject var player: AudioPlayer
    @EnvironmentObject var downloads: DownloadManager
    @Environment(\.dismiss) private var dismiss
    @State private var renaming = false
    @State private var newName = ""
    @State private var addingSongs = false
    @State private var importingFiles = false
    @State private var confirmDelete = false
    @State private var confirmRematch = false
    @State private var rematching = false
    @State private var rematchError: String?
    @State private var addToPlaylist: Song?

    var body: some View {
        if let playlist = library.playlist(playlistID) {
            let songs = library.songs(in: playlist)
            List {
                Section {
                    VStack(spacing: 14) {
                        PlaylistCover(playlist: playlist)
                            .frame(width: 200, height: 200)
                        VStack(spacing: 4) {
                            Text(playlist.name).font(.title2.weight(.bold)).multilineTextAlignment(.center)
                            Text(subtitle(count: songs.count, total: songs.reduce(0) { $0 + $1.duration }))
                                .font(.footnote)
                                .foregroundColor(Theme.secondary)
                        }
                        PlayShuffleButtons(songs: songs)
                    }
                    .frame(maxWidth: .infinity)
                    .listRowBackground(Theme.bg)
                    .listRowSeparator(.hidden)
                    .listRowInsets(EdgeInsets(top: 8, leading: 20, bottom: 12, trailing: 20))
                }
                Section {
                    if songs.isEmpty {
                        Button { addingSongs = true } label: {
                            Label("Add songs from your library", systemImage: "plus")
                                .foregroundColor(Theme.accent)
                        }
                        .listRowBackground(Theme.bg)
                        Button { importingFiles = true } label: {
                            Label("Import audio files", systemImage: "folder")
                                .foregroundColor(Theme.accent)
                        }
                        .listRowBackground(Theme.bg)
                    }
                    ForEach(songs) { song in
                        Button { player.play(songs, startAt: song, shuffled: player.isShuffled) } label: {
                            SongRow(song: song, isCurrent: player.current?.id == song.id)
                        }
                        .buttonStyle(.plain)
                        .listRowBackground(Theme.bg)
                        .listRowSeparatorTint(Theme.hairline)
                        .contextMenu { SongMenu(song: song, addToPlaylist: $addToPlaylist) }
                    }
                    .onDelete { library.remove(at: $0, from: playlistID) }
                    .onMove { library.move(from: $0, to: $1, in: playlistID) }
                }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .background(Theme.bg.ignoresSafeArea())
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItemGroup(placement: .navigationBarTrailing) {
                    EditButton()
                    Menu {
                        Button { addingSongs = true } label: { Label("Add Songs", systemImage: "plus") }
                        Button { importingFiles = true } label: { Label("Import Files", systemImage: "folder") }
                        Button { newName = playlist.name; renaming = true } label: { Label("Rename", systemImage: "pencil") }
                        if playlist.sourceURL != nil {
                            Button { confirmRematch = true } label: { Label("Re-match from Spotify", systemImage: "arrow.triangle.2.circlepath") }
                                .disabled(rematching || downloads.isResyncing(playlistID))
                        }
                        Button(role: .destructive) { confirmDelete = true } label: { Label("Delete Playlist", systemImage: "trash") }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                    .accessibilityLabel("Playlist options")
                }
            }
            .alert("Rename Playlist", isPresented: $renaming) {
                TextField("Name", text: $newName)
                Button("Cancel", role: .cancel) {}
                Button("Save") { library.rename(playlistID, to: newName) }
            }
            .confirmationDialog("Delete “\(playlist.name)”? Songs stay in your library.", isPresented: $confirmDelete, titleVisibility: .visible) {
                Button("Delete Playlist", role: .destructive) {
                    library.deletePlaylist(playlistID)
                    dismiss()
                }
            }
            .confirmationDialog("Re-match “\(playlist.name)” from Spotify?", isPresented: $confirmRematch, titleVisibility: .visible) {
                Button("Re-match") { rematch(playlist) }
            } message: {
                Text("Every track is looked up again with the improved matcher. Right versions are downloaded, wrong downloads are removed, and the playlist follows Spotify's order again.")
            }
            .alert("Couldn't re-match", isPresented: Binding(get: { rematchError != nil }, set: { if !$0 { rematchError = nil } })) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(rematchError ?? "")
            }
            .overlay {
                if rematching {
                    VStack(spacing: 10) {
                        ProgressView()
                        Text("Reading Spotify…").font(.footnote).foregroundColor(Theme.secondary)
                    }
                    .padding(24)
                    .background(Theme.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                }
            }
            .sheet(isPresented: $addingSongs) { AddSongsSheet(playlistID: playlistID) }
            .audioFileImporter(isPresented: $importingFiles, into: playlistID)
            .sheet(item: $addToPlaylist) { AddToPlaylistSheet(song: $0) }
        } else {
            EmptyStateView(icon: "music.note.list", title: "Playlist deleted", message: "")
        }
    }

    private func rematch(_ playlist: Playlist) {
        guard let link = playlist.sourceURL else { return }
        rematching = true
        Task {
            defer { rematching = false }
            do {
                let result = try await Spotify.fetch(link)
                guard !result.tracks.isEmpty else { throw OffbeatError.parse("the Spotify tracklist") }
                downloads.resync(playlistID: playlistID, tracks: result.tracks)
            } catch {
                rematchError = error.localizedDescription
            }
        }
    }

    private func subtitle(count: Int, total: Double) -> String {
        var s = "\(count) songs · \(Int(total / 60)) min"
        let pending = downloads.pending(in: playlistID)
        if pending > 0 { s += " · \(pending) downloading" }
        return s
    }
}

struct AddSongsSheet: View {
    let playlistID: UUID
    @EnvironmentObject var library: LibraryStore
    @Environment(\.dismiss) private var dismiss
    @State private var selected = Set<String>()
    @State private var filter = ""

    var body: some View {
        NavigationStack {
            let existing = Set(library.playlist(playlistID)?.songIDs ?? [])
            let songs = library.songs.filter {
                !existing.contains($0.id) &&
                (filter.isEmpty || $0.title.localizedCaseInsensitiveContains(filter) || $0.artist.localizedCaseInsensitiveContains(filter))
            }
            List(songs) { song in
                Button {
                    if selected.contains(song.id) { selected.remove(song.id) } else { selected.insert(song.id) }
                } label: {
                    HStack {
                        SongRow(song: song)
                        Image(systemName: selected.contains(song.id) ? "checkmark.circle.fill" : "circle")
                            .font(.title3)
                            .foregroundColor(selected.contains(song.id) ? Theme.accent : Theme.secondary)
                    }
                }
                .buttonStyle(.plain)
                .listRowBackground(Theme.bg)
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .background(Theme.bg)
            .searchable(text: $filter, placement: .navigationBarDrawer(displayMode: .always))
            .navigationTitle("Add Songs")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Add \(selected.count)") {
                        // Keep library order for a predictable playlist.
                        for s in library.songs where selected.contains(s.id) { library.add(songID: s.id, to: playlistID) }
                        dismiss()
                    }
                    .disabled(selected.isEmpty)
                }
            }
        }
    }
}

struct SpotifyImportSheet: View {
    let link: String
    @EnvironmentObject var library: LibraryStore
    @EnvironmentObject var downloads: DownloadManager
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var tracks: [SpotifyTrack] = []
    @State private var loading = true
    @State private var errorText: String?

    var body: some View {
        NavigationStack {
            Group {
                if loading {
                    VStack(spacing: 12) {
                        ProgressView()
                        Text("Reading Spotify playlist…").font(.subheadline).foregroundColor(Theme.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if let errorText {
                    EmptyStateView(icon: "exclamationmark.triangle", title: "Couldn't import", message: errorText)
                } else {
                    List {
                        Section {
                            TextField("Playlist name", text: $name)
                                .font(.title3.weight(.bold))
                                .listRowBackground(Theme.surface)
                        } footer: {
                            Text("Each track is searched on YouTube, downloaded and added to this playlist. You can keep using the app while it runs.")
                        }
                        Section("\(tracks.count) tracks") {
                            ForEach(tracks) { t in
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(t.title).font(.subheadline.weight(.medium)).lineLimit(1)
                                    Text(t.artist).font(.caption).foregroundColor(Theme.secondary).lineLimit(1)
                                }
                                .listRowBackground(Theme.bg)
                            }
                        }
                    }
                    .scrollContentBackground(.hidden)
                    .safeAreaInset(edge: .bottom) {
                        Button(action: start) {
                            Text("Download \(tracks.count) songs")
                                .font(.headline)
                                .frame(maxWidth: .infinity, minHeight: 52)
                                .background(Theme.accent, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                                .foregroundColor(Theme.bg)
                        }
                        .buttonStyle(.plain)
                        .padding(.horizontal, 20)
                        .padding(.vertical, 10)
                        .background(Theme.bg)
                        .disabled(tracks.isEmpty)
                    }
                }
            }
            .background(Theme.bg.ignoresSafeArea())
            .navigationTitle("Import from Spotify")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
        }
        .task { await load() }
    }

    private func load() async {
        do {
            let result = try await Spotify.fetch(link)
            name = result.name
            tracks = result.tracks
            if tracks.isEmpty { errorText = "That playlist looks empty or private." }
        } catch {
            errorText = error.localizedDescription
        }
        loading = false
    }

    private func start() {
        let playlist = library.createPlaylist(name: name, sourceURL: link)
        downloads.importTracks(tracks, into: playlist.id)
        dismiss()
    }
}
