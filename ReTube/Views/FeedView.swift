import SwiftUI

struct FeedView: View {
    @Environment(AppStore.self) private var store
    @State private var showImport = false
    @State private var filterChannel: Channel?

    var body: some View {
        Group {
            if store.subscriptions.isEmpty {
                emptyState
            } else {
                feedList
            }
        }
        .navigationTitle("ReTube")
        .toolbar {
            if !store.subscriptions.isEmpty {
                ToolbarItem(placement: .topBarTrailing) {
                    if store.feedLoading { ProgressView() }
                    else { Button { Task { await store.refreshFeed() } } label: { Image(systemName: "arrow.clockwise") } }
                }
            }
        }
        .sheet(isPresented: $showImport) { NavigationStack { ImportView() } }
        .task {
            if store.feedUpdated == nil || Date().timeIntervalSince(store.feedUpdated!) > 15 * 60 {
                await store.refreshFeed()
            }
        }
    }

    private var videos: [VideoItem] {
        let v = store.visibleFeed
        guard let f = filterChannel else { return v }
        return v.filter { $0.channelId == f.id }
    }

    private var feedList: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 18, pinnedViews: []) {
                channelStrip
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

    private var channelStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 14) {
                Button { filterChannel = nil } label: {
                    VStack(spacing: 4) {
                        ZStack {
                            Circle().fill(filterChannel == nil ? Color.red : Color.secondary.opacity(0.2))
                            Image(systemName: "square.grid.2x2.fill").foregroundStyle(filterChannel == nil ? .white : .primary)
                        }.frame(width: 52, height: 52)
                        Text("All").font(.caption2).lineLimit(1)
                    }.frame(width: 60)
                }
                ForEach(store.subscriptions) { c in
                    Button { filterChannel = filterChannel?.id == c.id ? nil : c } label: {
                        VStack(spacing: 4) {
                            Avatar(url: c.avatarURL, name: c.name, size: 52)
                                .overlay(Circle().stroke(Color.red, lineWidth: filterChannel?.id == c.id ? 3 : 0))
                            Text(c.name).font(.caption2).lineLimit(1)
                        }.frame(width: 60)
                    }
                    .contextMenu {
                        NavigationLink(value: c) { Label("Open channel", systemImage: "person.crop.square") }
                    }
                }
            }
            .padding(.horizontal)
            .buttonStyle(.plain)
        }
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
