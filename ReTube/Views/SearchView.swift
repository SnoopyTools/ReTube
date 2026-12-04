import SwiftUI

struct SearchView: View {
    @Environment(AppStore.self) private var store
    @State private var query = ""
    @State private var videos: [VideoItem] = []
    @State private var channels: [Channel] = []
    @State private var continuation: String?
    @State private var loading = false
    @State private var error: String?
    @State private var lastQuery = ""
    @AppStorage("recentSearches") private var recentRaw = ""

    private var recent: [String] { recentRaw.split(separator: "\n").map(String.init) }

    var body: some View {
        List {
            if lastQuery.isEmpty {
                if !recent.isEmpty {
                    Section {
                        ForEach(recent, id: \.self) { r in
                            Button { query = r; Task { await run(r) } } label: {
                                Label(r, systemImage: "clock.arrow.circlepath").foregroundStyle(.primary)
                            }
                        }
                        .onDelete { idx in
                            var list = recent; list.remove(atOffsets: idx); recentRaw = list.joined(separator: "\n")
                        }
                    } header: { Text("Recent") }
                }
                Section {
                    Text("Tip: paste a YouTube link here to play it straight away.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            } else {
                if let error { Text(error).foregroundStyle(.orange).font(.footnote) }
                if !channels.isEmpty {
                    Section("Channels") {
                        ForEach(channels) { c in
                            HStack {
                                NavigationLink(value: c) {
                                    HStack(spacing: 12) {
                                        Avatar(url: c.avatarURL, name: c.name, size: 44)
                                        Text(c.name).font(.subheadline.weight(.semibold))
                                    }
                                }
                                SubscribeButton(channel: c)
                            }
                        }
                    }
                }
                let shown = store.settings.hideShorts ? videos.filter { !$0.isShort } : videos
                Section(channels.isEmpty ? "" : "Videos") {
                    ForEach(shown) { v in
                        VStack(alignment: .leading, spacing: 6) {
                            VideoCard(video: v, queue: shown)
                            if let cid = v.channelId {
                                NavigationLink(value: Channel(id: cid, name: v.author)) {
                                    Text("More from \(v.author)").font(.caption2).foregroundStyle(.secondary)
                                }
                            }
                        }
                        .listRowSeparator(.hidden)
                        .onAppear { if v.id == shown.last?.id { Task { await more() } } }
                    }
                }
                if loading { HStack { Spacer(); ProgressView(); Spacer() }.listRowSeparator(.hidden) }
            }
        }
        .listStyle(.plain)
        .oledBackground()
        .navigationTitle("Search")
        .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search or paste a link")
        .onSubmit(of: .search) { Task { await run(query) } }
        .onChange(of: query) { _, q in if q.isEmpty { lastQuery = ""; videos = []; channels = [] } }
    }

    private func run(_ q: String) async {
        let q = q.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return }
        if let id = youTubeVideoId(from: q) {
            PlayerModel.shared.play(VideoItem(id: id, title: "", author: ""))
            return
        }
        var list = recent.filter { $0 != q }; list.insert(q, at: 0)
        recentRaw = list.prefix(15).joined(separator: "\n")
        lastQuery = q
        loading = true; error = nil; videos = []; channels = []; continuation = nil
        defer { loading = false }
        do {
            let page = try await InnerTube.search(q)
            guard lastQuery == q else { return }
            videos = page.videos; channels = page.channels; continuation = page.continuation
            if videos.isEmpty && channels.isEmpty { error = "No results." }
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func more() async {
        guard let c = continuation, !loading else { return }
        loading = true
        defer { loading = false }
        let q = lastQuery
        if let page = try? await InnerTube.search(q, continuation: c), lastQuery == q {
            videos = InnerTube.dedupe(videos + page.videos)
            continuation = page.continuation == c ? nil : page.continuation
        } else {
            continuation = nil
        }
    }
}
