import SwiftUI

/// Dedicated Shorts tab — shows only the Shorts from your subscriptions feed.
/// Shorts are filtered out of Home and Subscriptions and collected here instead.
struct ShortsView: View {
    @Environment(AppStore.self) private var store

    private var shorts: [VideoItem] { store.shortsFeed }

    var body: some View {
        Group {
            if store.subscriptions.isEmpty {
                empty("No subscriptions yet",
                      "Subscribe to channels and their Shorts will show up here.")
            } else if shorts.isEmpty {
                empty(store.feedLoading ? "Loading Shorts…" : "No Shorts",
                      store.feedLoading ? "Fetching the latest from your subscriptions."
                                        : "None of your subscriptions have posted Shorts recently.")
            } else {
                list
            }
        }
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                if store.feedLoading { ProgressView() }
                else { Button { Task { await store.refreshFeed() } } label: { Image(systemName: "arrow.clockwise") } }
            }
        }
        .task {
            if store.feedUpdated == nil || Date().timeIntervalSince(store.feedUpdated!) > 15 * 60 {
                await store.refreshFeed()
            }
        }
    }

    private var list: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 18) {
                let list = shorts
                ForEach(list) { v in
                    VideoCard(video: v, queue: list).padding(.horizontal)
                }
            }
            .padding(.vertical)
        }
        .refreshable { await store.refreshFeed() }
        .oledBackground()
    }

    private func empty(_ title: String, _ subtitle: String) -> some View {
        VStack(spacing: 16) {
            Image(systemName: "play.square.stack").font(.system(size: 52)).foregroundStyle(.red)
            Text(title).font(.title3.weight(.semibold))
            Text(subtitle)
                .multilineTextAlignment(.center).foregroundStyle(.secondary).padding(.horizontal, 30)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .oledBackground()
    }
}
