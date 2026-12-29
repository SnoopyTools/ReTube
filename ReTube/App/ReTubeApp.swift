import SwiftUI
import AVFoundation
import UIKit

/// Lets the player force landscape for fullscreen while the rest of the app
/// rotates freely. PlayerModel sets `orientationMask` and requests a rotation.
final class AppDelegate: NSObject, UIApplicationDelegate {
    static var orientationMask: UIInterfaceOrientationMask = .allButUpsideDown
    func application(_ application: UIApplication,
                     supportedInterfaceOrientationsFor window: UIWindow?) -> UIInterfaceOrientationMask {
        AppDelegate.orientationMask
    }
}

@main
struct ReTubeApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var store = AppStore.shared
    @State private var player = PlayerModel.shared
    @State private var downloads = DownloadManager.shared
    @State private var account = GoogleAccount.shared
    @Environment(\.scenePhase) private var phase

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environment(store)
                .environment(player)
                .environment(downloads)
                .environment(account)
                .preferredColorScheme(store.settings.oledBlack ? .dark : nil)
                .onOpenURL { url in
                    // retube://watch?v=ID or any YouTube link shared to the app
                    let s = url.absoluteString.replacingOccurrences(of: "retube://", with: "https://www.youtube.com/")
                    if let id = youTubeVideoId(from: s) {
                        player.play(VideoItem(id: id, title: "", author: ""))
                    }
                }
                .onChange(of: phase) { _, p in
                    if p == .background { store.saveNow() }
                }
        }
    }
}

struct ContentView: View {
    @Environment(PlayerModel.self) private var player
    @Environment(AppStore.self) private var store

    @State private var playerPath = NavigationPath()

    var body: some View {
        @Bindable var player = player
        TabView {
            NavigationStack { HomeView().withDestinations() }
                .withMiniPlayer()
                .tabItem { Label("Home", systemImage: "house.fill") }
            NavigationStack { ShortsView().withDestinations() }
                .withMiniPlayer()
                .tabItem { Label("Shorts", systemImage: "play.square.stack.fill") }
            NavigationStack { FeedView().withDestinations() }
                .withMiniPlayer()
                .tabItem { Label("Subscriptions", systemImage: "play.rectangle.on.rectangle") }
            NavigationStack { SearchView().withDestinations() }
                .withMiniPlayer()
                .tabItem { Label("Search", systemImage: "magnifyingglass") }
            NavigationStack { LibraryView().withDestinations() }
                .withMiniPlayer()
                .tabItem { Label("Library", systemImage: "books.vertical") }
        }
        .tint(.red)
        .sheet(isPresented: $player.isPresented) {
            NavigationStack(path: $playerPath) { VideoView().withDestinations() }
                .presentationDragIndicator(.visible)
                .environment(AppStore.shared)
                .environment(PlayerModel.shared)
                .environment(DownloadManager.shared)
                .environment(GoogleAccount.shared)
                .preferredColorScheme(store.settings.oledBlack ? .dark : nil)
                // Jump back to the player whenever a new video starts, so tapping a
                // channel's other videos plays them without needing "back".
                .onChange(of: player.current?.id) { playerPath = NavigationPath() }
                .onAppear { playerPath = NavigationPath() }
        }
    }
}

extension View {
    func withDestinations() -> some View {
        navigationDestination(for: Channel.self) { ChannelView(channel: $0) }
    }

    func withMiniPlayer() -> some View {
        safeAreaInset(edge: .bottom, spacing: 0) { MiniPlayer() }
    }
}

struct MiniPlayer: View {
    @Environment(PlayerModel.self) private var player

    var body: some View {
        if let v = player.current, !player.isPresented {
            VStack(spacing: 0) {
                GeometryReader { g in
                    Rectangle().fill(Color.red).frame(width: g.size.width * min(player.progressFraction, 1), height: 2)
                }.frame(height: 2)
                HStack(spacing: 10) {
                    Thumbnail(url: v.thumbnailURL).frame(width: 80)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(v.title.isEmpty ? "Loading…" : v.title).font(.footnote.weight(.semibold)).lineLimit(1)
                        Text(v.author).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                    }
                    Spacer()
                    Button { player.togglePlay() } label: {
                        Image(systemName: player.isPlaying ? "pause.fill" : "play.fill").font(.title3).frame(width: 36, height: 36)
                    }
                    Button { player.close() } label: {
                        Image(systemName: "xmark").font(.body).frame(width: 32, height: 36)
                    }
                }
                .padding(.horizontal, 10).padding(.vertical, 6)
                .contentShape(Rectangle())
                .onTapGesture { player.isPresented = true }
            }
            .foregroundStyle(.primary)
            .background(.bar)
        }
    }
}
