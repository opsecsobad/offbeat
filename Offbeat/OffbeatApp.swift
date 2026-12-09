import SwiftUI

@main
struct OffbeatApp: App {
    @StateObject private var library = LibraryStore.shared
    @StateObject private var player = AudioPlayer.shared
    @StateObject private var downloads = DownloadManager.shared

    init() {
        Paths.ensure()
        let tab = UITabBarAppearance()
        tab.configureWithOpaqueBackground()
        tab.backgroundColor = UIColor(Theme.bg)
        tab.shadowColor = UIColor(Theme.hairline)
        UITabBar.appearance().standardAppearance = tab
        UITabBar.appearance().scrollEdgeAppearance = tab

        let nav = UINavigationBarAppearance()
        nav.configureWithOpaqueBackground()
        nav.backgroundColor = UIColor(Theme.bg)
        nav.shadowColor = .clear
        nav.largeTitleTextAttributes = [.font: UIFont.systemFont(ofSize: 34, weight: .heavy), .foregroundColor: UIColor.white]
        UINavigationBar.appearance().standardAppearance = nav
        UINavigationBar.appearance().scrollEdgeAppearance = nav
        UINavigationBar.appearance().compactAppearance = nav
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(library)
                .environmentObject(player)
                .environmentObject(downloads)
                .preferredColorScheme(.dark)
                .tint(Theme.accent)
        }
    }
}

enum Theme {
    static let accent = Color(red: 198 / 255, green: 1, blue: 61 / 255)
    static let bg = Color(red: 11 / 255, green: 11 / 255, blue: 13 / 255)
    static let surface = Color(red: 26 / 255, green: 26 / 255, blue: 31 / 255)
    static let surface2 = Color(red: 38 / 255, green: 38 / 255, blue: 45 / 255)
    static let hairline = Color(red: 28 / 255, green: 28 / 255, blue: 33 / 255)
    static let secondary = Color(red: 139 / 255, green: 139 / 255, blue: 148 / 255)
    static let danger = Color(red: 252 / 255, green: 165 / 255, blue: 165 / 255)

    static let tints: [Color] = [
        accent,
        Color(red: 125 / 255, green: 211 / 255, blue: 252 / 255),
        Color(red: 253 / 255, green: 186 / 255, blue: 116 / 255),
        Color(red: 196 / 255, green: 181 / 255, blue: 253 / 255),
        Color(red: 249 / 255, green: 168 / 255, blue: 212 / 255),
        Color(red: 134 / 255, green: 239 / 255, blue: 172 / 255),
        Color(red: 253 / 255, green: 230 / 255, blue: 138 / 255)
    ]

    static func tint(for key: String) -> Color {
        let h = key.unicodeScalars.reduce(UInt32(5381)) { ($0 &* 33) &+ $1.value }
        return tints[Int(h % UInt32(tints.count))]
    }
}

struct RootView: View {
    @EnvironmentObject var player: AudioPlayer
    @State private var tab = 0

    var body: some View {
        TabView(selection: $tab) {
            LibraryView()
                .miniPlayerInset()
                .tabItem { Label("Library", systemImage: "music.note") }
                .tag(0)
            DownloadView()
                .miniPlayerInset()
                .tabItem { Label("Download", systemImage: "arrow.down.circle") }
                .tag(1)
            PlaylistsView()
                .miniPlayerInset()
                .tabItem { Label("Playlists", systemImage: "music.note.list") }
                .tag(2)
        }
        .sheet(isPresented: $player.showNowPlaying) {
            NowPlayingView()
                .presentationDragIndicator(.visible)
        }
        .task { await LibraryStore.shared.repairDownloads() }
    }
}

extension View {
    func miniPlayerInset() -> some View {
        safeAreaInset(edge: .bottom, spacing: 0) { MiniPlayer() }
    }
}
