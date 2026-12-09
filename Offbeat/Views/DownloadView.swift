import SwiftUI

struct SpotifyRequest: Identifiable {
    let id = UUID()
    let link: String
}

struct DownloadView: View {
    @EnvironmentObject var downloads: DownloadManager
    @EnvironmentObject var library: LibraryStore
    @State private var query = ""
    @State private var results: [VideoResult] = []
    @State private var isSearching = false
    @State private var errorText: String?
    @State private var spotify: SpotifyRequest?
    /// Set when searching on behalf of a Spotify track that couldn't be matched.
    @State private var targetPlaylist: UUID?
    @FocusState private var focused: Bool

    var body: some View {
        NavigationStack {
            List {
                Section {
                    searchField
                        .listRowBackground(Theme.bg)
                        .listRowSeparator(.hidden)
                        .listRowInsets(EdgeInsets(top: 4, leading: 20, bottom: 4, trailing: 20))
                    Text("Search YouTube, or paste a YouTube link or a Spotify playlist / album link.")
                        .font(.footnote)
                        .foregroundColor(Theme.secondary)
                        .listRowBackground(Theme.bg)
                        .listRowSeparator(.hidden)
                        .listRowInsets(EdgeInsets(top: 0, leading: 20, bottom: 8, trailing: 20))
                }

                if !downloads.jobs.isEmpty {
                    Section {
                        ForEach(downloads.jobs.prefix(60)) { job in
                            JobRow(job: job) { failed in
                                downloads.dismiss(failed)
                                targetPlaylist = failed.playlistID
                                query = failed.searchQuery
                                search(keepTarget: true)
                            }
                            .listRowBackground(Theme.bg)
                            .listRowSeparatorTint(Theme.hairline)
                        }
                    } header: {
                        HStack {
                            Text(downloads.activeCount > 0 ? "Downloading · \(downloads.activeCount) left" : "Downloads")
                            Spacer()
                            if downloads.jobs.contains(where: { !$0.state.isActive }) {
                                Button("Clear") { downloads.clearFinished() }
                                    .font(.footnote.weight(.semibold))
                            }
                        }
                        .font(.footnote.weight(.semibold))
                        .foregroundColor(Theme.secondary)
                        .textCase(nil)
                    }
                }

                Section {
                    if let pid = targetPlaylist, let p = library.playlist(pid) {
                        HStack {
                            Label("Downloads go to “\(p.name)”", systemImage: "music.note.list")
                                .font(.footnote.weight(.semibold))
                                .foregroundColor(Theme.accent)
                            Spacer()
                            Button { targetPlaylist = nil } label: {
                                Image(systemName: "xmark.circle.fill").foregroundColor(Theme.secondary)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Stop adding to playlist")
                        }
                        .listRowBackground(Theme.bg)
                    }
                    if isSearching {
                        HStack { Spacer(); ProgressView(); Spacer() }
                            .listRowBackground(Theme.bg)
                    } else if let errorText {
                        Text(errorText).foregroundColor(Theme.danger).font(.subheadline)
                            .listRowBackground(Theme.bg)
                    }
                    ForEach(results) { r in
                        ResultRow(result: r, playlistID: targetPlaylist)
                            .listRowBackground(Theme.bg)
                            .listRowSeparatorTint(Theme.hairline)
                    }
                } header: {
                    if !results.isEmpty {
                        Text("Results")
                            .font(.footnote.weight(.semibold))
                            .foregroundColor(Theme.secondary)
                            .textCase(nil)
                    }
                }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .scrollDismissesKeyboard(.immediately)
            .background(Theme.bg.ignoresSafeArea())
            .navigationTitle("Download")
            .sheet(item: $spotify) { SpotifyImportSheet(link: $0.link) }
        }
    }

    private var searchField: some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass").foregroundColor(Theme.secondary)
            TextField("Song, artist or link", text: $query)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.search)
                .focused($focused)
                .onSubmit(submit)
            if !query.isEmpty {
                Button { query = ""; results = []; errorText = nil } label: {
                    Image(systemName: "xmark.circle.fill").foregroundColor(Theme.secondary)
                }
                .accessibilityLabel("Clear")
                .buttonStyle(.plain)
            }
            PasteButton(payloadType: String.self) { strings in
                guard let s = strings.first else { return }
                Task { @MainActor in
                    query = s
                    submit()
                }
            }
            .labelStyle(.iconOnly)
            .buttonBorderShape(.roundedRectangle(radius: 10))
            .tint(Theme.surface2)
        }
        .padding(.leading, 14)
        .padding(.trailing, 6)
        .frame(height: 52)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(focused ? Theme.accent : .clear, lineWidth: 1))
    }

    private func submit() { search(keepTarget: false) }

    private func search(keepTarget: Bool) {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        focused = false
        errorText = nil
        if !keepTarget { targetPlaylist = nil }

        if Spotify.isLink(text) {
            spotify = SpotifyRequest(link: text)
            return
        }
        isSearching = true
        results = []
        Task {
            defer { isSearching = false }
            if let id = YouTubeSearch.videoID(from: text) {
                let info = await YouTubeSearch.info(for: id)
                results = [info]
                downloads.download(info, into: targetPlaylist)
                return
            }
            do {
                results = try await YouTubeSearch.search(text)
                if results.isEmpty { errorText = "No results." }
            } catch {
                errorText = error.localizedDescription
            }
        }
    }
}

struct ResultRow: View {
    let result: VideoResult
    var playlistID: UUID? = nil
    @EnvironmentObject var downloads: DownloadManager
    @EnvironmentObject var library: LibraryStore

    var body: some View {
        HStack(spacing: 12) {
            AsyncImage(url: result.thumbnailURL) { img in
                img.resizable().scaledToFill()
            } placeholder: {
                Theme.surface
            }
            .frame(width: 72, height: 48)
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(alignment: .bottomTrailing) {
                if let d = result.durationText {
                    Text(d)
                        .font(.system(size: 10, weight: .semibold))
                        .padding(.horizontal, 4).padding(.vertical, 1)
                        .background(.black.opacity(0.75), in: RoundedRectangle(cornerRadius: 4))
                        .padding(4)
                }
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(result.title).font(.subheadline.weight(.medium)).lineLimit(2)
                Text(result.channel).font(.footnote).foregroundColor(Theme.secondary).lineLimit(1)
            }
            Spacer(minLength: 0)
            status
        }
        .padding(.vertical, 4)
    }

    @ViewBuilder private var status: some View {
        switch downloads.status(for: result.id) {
        case .done:
            if let pid = playlistID, library.playlist(pid)?.songIDs.contains(result.id) == false {
                Button { library.add(songID: result.id, to: pid) } label: {
                    Image(systemName: "text.badge.plus")
                        .foregroundColor(Theme.accent)
                        .frame(width: 44, height: 44)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Add to playlist")
            } else {
                Image(systemName: "checkmark")
                    .font(.body.weight(.bold))
                    .foregroundColor(Theme.accent)
                    .frame(width: 44, height: 44)
                    .accessibilityLabel("Downloaded")
            }
        case .downloading(let p):
            ProgressRing(progress: p).frame(width: 44, height: 44)
        case .queued, .resolving:
            ProgressView().frame(width: 44, height: 44)
        case .failed:
            Button { downloads.download(result, into: playlistID) } label: {
                Image(systemName: "arrow.clockwise")
                    .foregroundColor(Theme.danger)
                    .frame(width: 44, height: 44)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Retry download")
        case nil:
            Button { downloads.download(result, into: playlistID) } label: {
                Image(systemName: "arrow.down")
                    .font(.body.weight(.bold))
                    .foregroundColor(.white)
                    .frame(width: 44, height: 44)
                    .background(Theme.surface, in: Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Download")
        }
    }
}

struct ProgressRing: View {
    let progress: Double
    var body: some View {
        ZStack {
            Circle().stroke(Theme.surface2, lineWidth: 3)
            Circle().trim(from: 0, to: progress)
                .stroke(Theme.accent, style: StrokeStyle(lineWidth: 3, lineCap: .round))
                .rotationEffect(.degrees(-90))
            Text("\(Int(progress * 100))")
                .font(.system(size: 10, weight: .bold))
                .foregroundColor(Theme.accent)
        }
        .padding(10)
        .accessibilityLabel("\(Int(progress * 100)) percent")
    }
}

struct JobRow: View {
    let job: DownloadJob
    var onSearch: (DownloadJob) -> Void = { _ in }
    @EnvironmentObject var downloads: DownloadManager

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text(job.title).font(.subheadline.weight(.medium)).lineLimit(1)
                Text(job.artist).font(.caption).foregroundColor(Theme.secondary).lineLimit(1)
                if case .downloading(let p) = job.state {
                    ProgressView(value: p).tint(Theme.accent)
                } else if case .failed(let msg) = job.state {
                    Text(msg).font(.caption).foregroundColor(Theme.danger).lineLimit(2)
                }
            }
            Spacer(minLength: 0)
            switch job.state {
            case .queued: Text("Queued").font(.caption.weight(.semibold)).foregroundColor(Theme.secondary)
            case .resolving: Text("Finding…").font(.caption.weight(.semibold)).foregroundColor(Theme.secondary)
            case .downloading(let p): Text("\(Int(p * 100))%").font(.caption.weight(.semibold)).foregroundColor(Theme.accent)
            case .done: Image(systemName: "checkmark").foregroundColor(Theme.accent).accessibilityLabel("Saved")
            case .failed:
                VStack(spacing: 6) {
                    if job.spotify != nil {
                        Button("Search") { onSearch(job) }
                            .font(.caption.weight(.bold))
                            .buttonStyle(.borderedProminent)
                            .foregroundColor(Theme.bg)
                    }
                    Button("Retry") { downloads.retry(job) }
                        .font(.caption.weight(.bold))
                        .buttonStyle(.bordered)
                }
            }
        }
        .padding(.vertical, 2)
    }
}
