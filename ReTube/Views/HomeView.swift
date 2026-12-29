import SwiftUI
import Observation

/// Builds "For You" on the phone: related videos of what you've watched lately,
/// mixed together, minus anything watched or hidden.
@MainActor
@Observable
final class HomeModel {
    static let shared = HomeModel()

    var forYou: [VideoItem] = []
    var loading = false
    var error: String?
    @ObservationIgnored private var builtAt: Date?
    @ObservationIgnored private var builtFromHistory: String?

    private static var cacheURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("ReTube/foryou.json")
    }

    init() {
        if let d = try? Data(contentsOf: Self.cacheURL), let v = try? JSONDecoder().decode([VideoItem].self, from: d) { forYou = v }
    }

    var needsRefresh: Bool {
        let store = AppStore.shared
        guard let builtAt else { return true }
        let historyKey = store.history.prefix(3).map(\.id).joined()
        return Date().timeIntervalSince(builtAt) > 3600 || (historyKey != builtFromHistory && Date().timeIntervalSince(builtAt) > 120)
    }

    func refresh() async {
        guard !loading else { return }
        let store = AppStore.shared
        loading = true; error = nil
        defer { loading = false }

        // Seeds: recent history (one per channel), topped up with newest subscription uploads.
        var seeds: [VideoItem] = []
        var seenChannels = Set<String>()
        for h in store.history.prefix(40) where seeds.count < 8 {
            let key = h.video.channelId ?? h.video.author
            if seenChannels.insert(key).inserted { seeds.append(h.video) }
        }
        for v in store.visibleFeed.prefix(30) where seeds.count < 10 {
            let key = v.channelId ?? v.author
            if seenChannels.insert(key).inserted { seeds.append(v) }
        }
        guard !seeds.isEmpty else {
            error = "Watch a few videos or add subscriptions and suggestions will appear here."
            return
        }

        var lists: [[VideoItem]] = []
        await withTaskGroup(of: [VideoItem].self) { g in
            for s in seeds { g.addTask { (try? await InnerTube.related(videoId: s.id)) ?? [] } }
            for await l in g where !l.isEmpty { lists.append(l) }
        }
        guard !lists.isEmpty else {
            error = "Couldn't load suggestions right now. Pull down to try again."
            return
        }

        // Round-robin mix so no single seed dominates.
        let watched = Set(store.history.map(\.id))
        var out: [VideoItem] = []
        var seen = Set<String>()
        var idx = 0
        while out.count < 120 {
            var progressed = false
            for l in lists where idx < l.count {
                progressed = true
                let v = l[idx]
                guard seen.insert(v.id).inserted, !watched.contains(v.id), !store.hiddenVideos.contains(v.id),
                      !(v.channelId.map { store.hiddenChannels.contains($0) } ?? false),
                      !v.isShort else { continue }
                out.append(v)
            }
            if !progressed { break }
            idx += 1
        }
        forYou = out
        builtAt = Date()
        builtFromHistory = store.history.prefix(3).map(\.id).joined()
        if let d = try? JSONEncoder().encode(out) { try? d.write(to: Self.cacheURL, options: .atomic) }
    }

    func hide(_ v: VideoItem) {
        AppStore.shared.hiddenVideos.insert(v.id)
        forYou.removeAll { $0.id == v.id }
    }

    func hideChannel(_ v: VideoItem) {
        guard let c = v.channelId else { hide(v); return }
        AppStore.shared.hiddenChannels.insert(c)
        forYou.removeAll { $0.channelId == c }
    }
}

struct HomeView: View {
    @Environment(AppStore.self) private var store
    @State private var home = HomeModel.shared
    @State private var showSettings = false

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 22) {
                if !continueWatching.isEmpty {
                    shelf("Continue watching", continueWatching)
                }
                HStack {
                    Text("For you").font(.title3.weight(.bold))
                    Spacer()
                    if home.loading { ProgressView() }
                }
                .padding(.horizontal)
                if let e = home.error, home.forYou.isEmpty {
                    Text(e).font(.footnote).foregroundStyle(.secondary).padding(.horizontal)
                }
                let list = home.forYou.filter { !store.hiddenVideos.contains($0.id) }
                ForEach(list) { v in
                    VideoCard(video: v, queue: list, suggestion: true)
                        .padding(.horizontal)
                }
            }
            .padding(.vertical)
        }
        .refreshable { await home.refresh() }
        .oledBackground()
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button { showSettings = true } label: { Image(systemName: "gearshape") }
            }
        }
        .sheet(isPresented: $showSettings) {
            NavigationStack { SettingsView() }
                .environment(AppStore.shared)
                .environment(GoogleAccount.shared)
                .preferredColorScheme(store.settings.oledBlack ? .dark : nil)
        }
        .task { if home.needsRefresh { await home.refresh() } }
    }

    private var continueWatching: [VideoItem] {
        store.history.prefix(30).filter { (store.progress[$0.id] ?? 0) > 10 }.prefix(10).map(\.video)
    }

    private func shelf(_ title: String, _ videos: [VideoItem]) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title).font(.title3.weight(.bold)).padding(.horizontal)
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: 12) {
                    ForEach(videos) { v in
                        VideoCard(video: v, queue: videos).frame(width: 250)
                    }
                }
                .padding(.horizontal)
            }
        }
    }
}

/// One button's worth of channels: searchable list, tap to open.
struct ChannelsSheet: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var filter = ""

    var body: some View {
        let list = filter.isEmpty ? store.subscriptions
            : store.subscriptions.filter { $0.name.localizedCaseInsensitiveContains(filter) }
        List {
            ForEach(list) { c in
                NavigationLink(value: c) {
                    HStack(spacing: 12) {
                        Avatar(url: c.avatarURL, name: c.name, size: 40)
                        Text(c.name)
                    }
                }
            }
            .onDelete { idx in
                for i in idx { SubscribeButton.toggle(list[i], store: store, account: GoogleAccount.shared) }
            }
        }
        .listStyle(.insetGrouped)
        .oledBackground()
        .searchable(text: $filter, placement: .navigationBarDrawer(displayMode: .always), prompt: "Find a channel")
        .navigationTitle("Channels (\(store.subscriptions.count))")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { ToolbarItem(placement: .topBarTrailing) { Button("Done") { dismiss() } } }
    }
}
