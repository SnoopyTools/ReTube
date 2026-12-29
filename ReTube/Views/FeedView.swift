import SwiftUI

struct FeedView: View {
    @Environment(AppStore.self) private var store
    @State private var showImport = false
    @State private var showChannels = false
    @State private var showSettings = false

    var body: some View {
        Group {
            if store.subscriptions.isEmpty {
                emptyState
            } else {
                feedList
            }
        }
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if !store.subscriptions.isEmpty {
                ToolbarItem(placement: .topBarLeading) {
                    Button { showChannels = true } label: { Label("Channels", systemImage: "person.2.fill") }
                }
            }
            ToolbarItemGroup(placement: .topBarTrailing) {
                if !store.subscriptions.isEmpty {
                    if store.feedLoading { ProgressView() }
                    else { Button { Task { await store.refreshFeed() } } label: { Image(systemName: "arrow.clockwise") } }
                }
                Button { showSettings = true } label: { Image(systemName: "gearshape") }
            }
        }
        .sheet(isPresented: $showSettings) {
            NavigationStack { SettingsView() }
                .environment(AppStore.shared)
                .environment(GoogleAccount.shared)
                .preferredColorScheme(store.settings.oledBlack ? .dark : nil)
        }
        .sheet(isPresented: $showImport) { NavigationStack { ImportView() } }
        .sheet(isPresented: $showChannels) {
            NavigationStack { ChannelsSheet().withDestinations() }
                .environment(AppStore.shared).environment(GoogleAccount.shared)
        }
        .task {
            if store.feedUpdated == nil || Date().timeIntervalSince(store.feedUpdated!) > 15 * 60 {
                await store.refreshFeed()
            }
        }
    }

    private var videos: [VideoItem] { store.visibleFeed }

    private var feedList: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 18, pinnedViews: []) {
                if store.feed.isEmpty && store.feedLoading {
                    ProgressView("Loading \(store.subscriptions.count) channels…").frame(maxWidth: .infinity).padding(.top, 60)
                }
                if !store.feedErrors.isEmpty {
                    DisclosureGroup("\(store.feedErrors.count) channel(s) didn't load") {
                        ForEach(store.feedErrors, id: \.self) { Text($0).font(.caption2).foregroundStyle(.secondary) }
                    }
                    .font(.caption).padding(.horizontal)
                }
                let list = videos
                ForEach(list) { v in
                    VideoCard(video: v, queue: list).padding(.horizontal)
                }
            }
            .padding(.vertical)
        }
        .refreshable { await store.refreshFeed() }
        .oledBackground()
    }

    private var emptyState: some View {
        VStack(spacing: 18) {
            Image(systemName: "play.rectangle.on.rectangle").font(.system(size: 56)).foregroundStyle(.red)
            Text("No subscriptions yet").font(.title3.weight(.semibold))
            Text("Bring your YouTube subscriptions across, or search for channels and tap Subscribe. Everything is stored on this phone.")
                .multilineTextAlignment(.center).foregroundStyle(.secondary).padding(.horizontal, 30)
            Button { showImport = true } label: {
                Label("Import subscriptions", systemImage: "square.and.arrow.down").frame(maxWidth: 260)
            }
            .buttonStyle(.borderedProminent).controlSize(.large)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .oledBackground()
    }
}

struct ChannelView: View {
    let channel: Channel
    @Environment(AppStore.self) private var store
    @State private var page: InnerTube.ChannelPage?
    @State private var videos: [VideoItem] = []
    @State private var continuation: String?
    @State private var loadingMore = false
    @State private var error: String?

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 18) {
                HStack(spacing: 14) {
                    Avatar(url: page?.channel.avatarURL ?? channel.avatarURL, name: displayName, size: 64)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(displayName).font(.title3.weight(.bold)).lineLimit(2)
                        if let s = page?.subscriberText { Text(s).font(.caption).foregroundStyle(.secondary) }
                    }
                    Spacer()
                }
                SubscribeButton(channel: Channel(id: channel.id, name: displayName, avatarURL: page?.channel.avatarURL ?? channel.avatarURL))
                if let d = page?.description, !d.isEmpty {
                    Text(d).font(.footnote).foregroundStyle(.secondary).lineLimit(3)
                }
                if let error { Text(error).font(.caption).foregroundStyle(.orange) }
                if page == nil && error == nil { ProgressView().frame(maxWidth: .infinity).padding(.top, 40) }
                let shown = store.settings.hideShorts ? videos.filter { !$0.isShort } : videos
                ForEach(shown) { v in
                    VideoCard(video: v, queue: shown)
                        .onAppear { if v.id == shown.last?.id { Task { await loadMore() } } }
                }
                if loadingMore { ProgressView().frame(maxWidth: .infinity) }
            }
            .padding()
        }
        .oledBackground()
        .navigationTitle(displayName)
        .navigationBarTitleDisplayMode(.inline)
        .task { await load() }
    }

    private var displayName: String {
        let n = page?.channel.name ?? ""
        return n.isEmpty ? channel.name : n
    }

    private func load() async {
        guard page == nil else { return }
        do {
            let p = try await InnerTube.channel(channel.id)
            page = p
            videos = p.videos
            continuation = p.continuation
            store.updateAvatar(channelId: channel.id, url: p.channel.avatarURL)
            if videos.isEmpty { try await loadRSS() }
        } catch {
            do { try await loadRSS() } catch { self.error = error.localizedDescription }
        }
    }

    private func loadRSS() async throws {
        let r = try await ChannelRSS.videos(channelId: channel.id)
        if page == nil {
            page = InnerTube.ChannelPage(channel: Channel(id: channel.id, name: r.name), description: nil, subscriberText: nil, videos: [], continuation: nil)
        }
        videos = r.videos
        continuation = nil
    }

    private func loadMore() async {
        guard let c = continuation, !loadingMore else { return }
        loadingMore = true
        defer { loadingMore = false }
        if let p = try? await InnerTube.channel(channel.id, continuation: c) {
            let more = p.videos.map { v -> VideoItem in var v = v; v.author = displayName; return v }
            videos = InnerTube.dedupe(videos + more)
            continuation = p.continuation == c ? nil : p.continuation
        } else {
            continuation = nil
        }
    }
}
