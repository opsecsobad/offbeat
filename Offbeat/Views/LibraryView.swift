import SwiftUI

struct LibraryView: View {
    @EnvironmentObject var library: LibraryStore
    @EnvironmentObject var player: AudioPlayer
    @State private var filter = ""
    @State private var addToPlaylist: Song?
    @State private var sort: Sort = .recent
    @State private var importingFiles = false

    enum Sort: String, CaseIterable { case recent = "Recently Added", title = "Title", artist = "Artist" }

    private var songs: [Song] {
        var list = library.songs
        switch sort {
        case .recent: list.sort { $0.addedAt > $1.addedAt }
        case .title: list.sort { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending }
        case .artist: list.sort { $0.artist.localizedCaseInsensitiveCompare($1.artist) == .orderedAscending }
        }
        let q = filter.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return list }
        return list.filter { $0.title.localizedCaseInsensitiveContains(q) || $0.artist.localizedCaseInsensitiveContains(q) }
    }

    var body: some View {
        NavigationStack {
            Group {
                if library.songs.isEmpty {
                    EmptyStateView(icon: "music.note",
                                   title: "No songs yet",
                                   message: "Search YouTube or paste a YouTube or Spotify link in the Download tab, or tap + to add your own audio files. Songs are saved on your phone and play offline.")
                } else {
                    List {
                        Section {
                            PlayShuffleButtons(songs: songs)
                                .listRowInsets(EdgeInsets(top: 4, leading: 20, bottom: 12, trailing: 20))
                                .listRowBackground(Theme.bg)
                                .listRowSeparator(.hidden)
                        }
                        Section {
                            ForEach(songs) { song in
                                Button { player.play(songs, startAt: song, shuffled: player.isShuffled) } label: {
                                    SongRow(song: song, isCurrent: player.current?.id == song.id)
                                }
                                .buttonStyle(.plain)
                                .listRowBackground(Theme.bg)
                                .listRowSeparatorTint(Theme.hairline)
                                .contextMenu { SongMenu(song: song, addToPlaylist: $addToPlaylist) }
                                .swipeActions(edge: .trailing) {
                                    Button(role: .destructive) { library.delete(song) } label: { Label("Delete", systemImage: "trash") }
                                    Button { addToPlaylist = song } label: { Label("Playlist", systemImage: "text.badge.plus") }
                                        .tint(Theme.surface2)
                                }
                                .swipeActions(edge: .leading) {
                                    Button { player.playNext(song) } label: { Label("Play Next", systemImage: "text.insert") }
                                        .tint(Theme.accent)
                                }
                            }
                        } header: {
                            HStack {
                                Text(sort.rawValue)
                                Spacer()
                                Text("\(library.songs.count) songs · \(ByteCountFormatter.string(fromByteCount: library.totalBytes, countStyle: .file))")
                            }
                            .font(.footnote.weight(.semibold))
                            .foregroundColor(Theme.secondary)
                            .textCase(nil)
                        }
                    }
                    .listStyle(.plain)
                    .scrollContentBackground(.hidden)
                    .searchable(text: $filter, prompt: "Filter \(library.songs.count) songs")
                }
            }
            .background(Theme.bg.ignoresSafeArea())
            .navigationTitle("Library")
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button { importingFiles = true } label: { Image(systemName: "plus") }
                        .accessibilityLabel("Add audio files")
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Menu {
                        Picker("Sort", selection: $sort) {
                            ForEach(Sort.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                        }
                    } label: {
                        Image(systemName: "arrow.up.arrow.down")
                    }
                    .accessibilityLabel("Sort")
                }
            }
            .sheet(item: $addToPlaylist) { AddToPlaylistSheet(song: $0) }
            .audioFileImporter(isPresented: $importingFiles)
        }
    }
}
