import SwiftUI

struct LibraryView: View {
    @Environment(AppStore.self) private var store
    @Environment(DownloadManager.self) private var downloads

    var body: some View {
        List {
            Section {
                NavigationLink { DownloadsView() } label: {
                    Label {
                        HStack {
                            Text("Downloads")
                            Spacer()
                            let active = downloads.items.filter { $0.state == .downloading || $0.state == .merging || $0.state == .queued }.count
                            if active > 0 { Text("\(active) active").font(.caption).foregroundStyle(.red) }
                            else { Text("\(downloads.items.filter { $0.state == .done }.count)").foregroundStyle(.secondary) }
                        }
                    } icon: { Image(systemName: "arrow.down.circle") }
                }
                NavigationLink { VideoListView(title: "Watch Later", videos: store.watchLater, kind: .watchLater) } label: {
                    Label { HStack { Text("Watch Later"); Spacer(); Text("\(store.watchLater.count)").foregroundStyle(.secondary) } } icon: { Image(systemName: "clock") }
                }
                NavigationLink { VideoListView(title: "History", videos: store.history.map(\.video), kind: .history) } label: {
                    Label { HStack { Text("History"); Spacer(); Text("\(store.history.count)").foregroundStyle(.secondary) } } icon: { Image(systemName: "clock.arrow.circlepath") }
                }
            }
            if let last = store.history.first(where: { (store.progress[$0.id] ?? 0) > 0 }) {
                Section("Continue watching") {
                    VideoRow(video: last.video)
                }
            }
            Section("Subscriptions (\(store.subscriptions.count))") {
                ForEach(store.subscriptions) { c in
                    NavigationLink(value: c) {
                        HStack(spacing: 12) {
                            Avatar(url: c.avatarURL, name: c.name, size: 34)
                            Text(c.name)
                        }
                    }
                }
                .onDelete { idx in
                    for i in idx { SubscribeButton.toggle(store.subscriptions[i], store: store, account: GoogleAccount.shared) }
                }
            }
        }
        .oledBackground()
        .navigationTitle("Library")
    }
}

struct VideoListView: View {
    enum Kind { case history, watchLater }
    let title: String
    let videos: [VideoItem]
    let kind: Kind
    @Environment(AppStore.self) private var store

    var body: some View {
        let list = kind == .history ? store.history.map(\.video) : store.watchLater
        List {
            if list.isEmpty {
                Text(kind == .history ? "Nothing watched yet." : "Long-press any video and choose Watch Later.")
                    .foregroundStyle(.secondary)
            }
            ForEach(list) { v in VideoRow(video: v, queue: kind == .watchLater ? list : []) }
                .onDelete { idx in
                    let ids = idx.map { list[$0].id }
                    if kind == .history { store.history.removeAll { ids.contains($0.id) } }
                    else { store.watchLater.removeAll { ids.contains($0.id) } }
                }
        }
        .listStyle(.plain)
        .oledBackground()
        .navigationTitle(title)
        .toolbar {
            if !list.isEmpty {
                Menu {
                    if kind == .watchLater {
                        Button { if let f = list.first { PlayerModel.shared.play(f, queue: Array(list.dropFirst())) } } label: {
                            Label("Play all", systemImage: "play.fill")
                        }
                    }
                    Button(role: .destructive) {
                        if kind == .history { store.history = []; store.progress = [:] } else { store.watchLater = [] }
                    } label: { Label("Clear all", systemImage: "trash") }
                } label: { Image(systemName: "ellipsis.circle") }
            }
        }
    }
}

struct DownloadsView: View {
    @Environment(DownloadManager.self) private var downloads
    @State private var message: String?

    var body: some View {
        List {
            if downloads.items.isEmpty {
                Text("Downloads appear here. Long-press a video, or use the Download button under the player.")
                    .foregroundStyle(.secondary)
            }
            ForEach(downloads.items) { d in
                HStack(spacing: 10) {
                    Thumbnail(url: URL(string: "https://i.ytimg.com/vi/\(d.videoId)/mqdefault.jpg"),
                              duration: d.kind == .audio ? "AUDIO" : d.qualityLabel)
                        .frame(width: 120)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(d.title).font(.subheadline.weight(.medium)).lineLimit(2)
                        switch d.state {
                        case .queued: Text("Waiting…").font(.caption).foregroundStyle(.secondary)
                        case .downloading:
                            ProgressView(value: d.progress)
                            Text("\(Int(d.progress * 100))% · \(ByteCountFormatter.string(fromByteCount: d.bytes, countStyle: .file))")
                                .font(.caption2).foregroundStyle(.secondary)
                        case .merging: Text("Merging video and audio…").font(.caption).foregroundStyle(.secondary)
                        case .done: Text("\(d.author) · \(ByteCountFormatter.string(fromByteCount: d.bytes, countStyle: .file))")
                                .font(.caption).foregroundStyle(.secondary)
                        case .failed: Text(d.error ?? "Failed").font(.caption).foregroundStyle(.orange).lineLimit(3)
                        }
                    }
                }
                .contentShape(Rectangle())
                .onTapGesture { if d.state == .done { PlayerModel.shared.playLocal(d) } }
                .swipeActions {
                    Button(role: .destructive) { downloads.delete(d) } label: { Label("Delete", systemImage: "trash") }
                }
                .contextMenu {
                    if d.state == .done {
                        Button { PlayerModel.shared.playLocal(d) } label: { Label("Play", systemImage: "play.fill") }
                        if d.kind == .video {
                            Button { Task { message = await downloads.saveToPhotos(d) } } label: { Label("Save to Photos", systemImage: "photo.on.rectangle") }
                        }
                        if let url = d.fileURL { ShareLink(item: url) { Label("Share / Save to Files", systemImage: "square.and.arrow.up") } }
                    }
                    if d.state == .failed {
                        Button { downloads.retry(d) } label: { Label("Retry", systemImage: "arrow.clockwise") }
                    }
                    Button(role: .destructive) { downloads.delete(d) } label: { Label("Delete", systemImage: "trash") }
                }
            }
            Section {
                Text("Files are also in the Files app under ReTube ▸ Downloads. Keep ReTube open while downloading.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
        .oledBackground()
        .navigationTitle("Downloads")
        .alert(message ?? "", isPresented: Binding(get: { message != nil }, set: { if !$0 { message = nil } })) {
            Button("OK", role: .cancel) {}
        }
    }
}
