import SwiftUI
import UIKit

struct Thumbnail: View {
    let url: URL?
    var duration: String?
    var progress: Double?

    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            AsyncImage(url: url, transaction: Transaction(animation: .easeIn(duration: 0.15))) { phase in
                if let img = phase.image {
                    img.resizable().aspectRatio(16 / 9, contentMode: .fill)
                } else {
                    Rectangle().fill(Color.gray.opacity(0.2))
                }
            }
            .aspectRatio(16 / 9, contentMode: .fit)
            .clipped()

            if let duration, !duration.isEmpty {
                Text(duration)
                    .font(.caption2.weight(.semibold).monospacedDigit())
                    .padding(.horizontal, 4).padding(.vertical, 2)
                    .background(duration == "LIVE" ? Color.red : Color.black.opacity(0.8), in: RoundedRectangle(cornerRadius: 4))
                    .foregroundStyle(.white)
                    .padding(6)
            }
            if let progress, progress > 0.01 {
                GeometryReader { g in
                    VStack {
                        Spacer()
                        ZStack(alignment: .leading) {
                            Rectangle().fill(Color.white.opacity(0.35))
                            Rectangle().fill(Color.red).frame(width: g.size.width * min(progress, 1))
                        }.frame(height: 3)
                    }
                }
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 10))
    }
}

struct Avatar: View {
    let url: String?
    let name: String
    var size: CGFloat = 36

    var body: some View {
        Group {
            if let url, let u = URL(string: url) {
                AsyncImage(url: u) { phase in
                    if let img = phase.image { img.resizable().scaledToFill() } else { placeholder }
                }
            } else {
                placeholder
            }
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
    }

    private var placeholder: some View {
        ZStack {
            Circle().fill(color)
            Text(String(name.prefix(1)).uppercased())
                .font(.system(size: size * 0.45, weight: .semibold))
                .foregroundStyle(.white)
        }
    }

    private var color: Color {
        let colors: [Color] = [.red, .orange, .green, .teal, .blue, .indigo, .purple, .pink, .brown]
        let h = name.unicodeScalars.reduce(0) { ($0 &* 31 &+ Int($1.value)) & 0xFFFF }
        return colors[h % colors.count]
    }
}

/// Large YouTube-style card.
struct VideoCard: View {
    let video: VideoItem
    var queue: [VideoItem] = []
    var suggestion = false
    @Environment(AppStore.self) private var store

    var body: some View {
        Button {
            PlayerModel.shared.play(video, queue: upNext)
        } label: {
            VStack(alignment: .leading, spacing: 8) {
                Thumbnail(url: video.thumbnailURL, duration: video.isShort ? "SHORT" : video.durationText, progress: progress)
                HStack(alignment: .top, spacing: 10) {
                    Avatar(url: store.channelAvatar(video.channelId), name: video.author, size: 38)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(video.title).font(.subheadline.weight(.semibold)).lineLimit(2)
                            .foregroundStyle(.primary).multilineTextAlignment(.leading)
                        Text(video.subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                    Spacer(minLength: 0)
                }
                .padding(10)
                .background(Color.secondary.opacity(0.12), in: RoundedRectangle(cornerRadius: 12))
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .contextMenu {
            VideoMenu(video: video)
            if suggestion {
                Divider()
                Button { HomeModel.shared.hide(video) } label: { Label("Not interested", systemImage: "hand.thumbsdown") }
                Button { HomeModel.shared.hideChannel(video) } label: { Label("Don't suggest this channel", systemImage: "person.crop.circle.badge.minus") }
            }
        }
    }

    private var upNext: [VideoItem] {
        guard let i = queue.firstIndex(where: { $0.id == video.id }) else { return [] }
        return Array(queue[(i + 1)...].prefix(50))
    }

    private var progress: Double? {
        guard let t = store.progress[video.id], let secs = parseDuration(video.durationText), secs > 0 else { return nil }
        return t / secs
    }
}

/// Compact row for history, queues, channel lists.
struct VideoRow: View {
    let video: VideoItem
    var queue: [VideoItem] = []

    var body: some View {
        Button {
            let i = queue.firstIndex(where: { $0.id == video.id }).map { $0 + 1 } ?? queue.count
            PlayerModel.shared.play(video, queue: i < queue.count ? Array(queue[i...].prefix(50)) : [])
        } label: {
            HStack(alignment: .top, spacing: 10) {
                Thumbnail(url: video.thumbnailURL, duration: video.durationText).frame(width: 150)
                VStack(alignment: .leading, spacing: 3) {
                    Text(video.title).font(.subheadline.weight(.medium)).lineLimit(3).multilineTextAlignment(.leading)
                    Text(video.subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                }
                Spacer(minLength: 0)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .contextMenu { VideoMenu(video: video) }
    }
}

struct VideoMenu: View {
    let video: VideoItem
    @Environment(AppStore.self) private var store

    var body: some View {
        Button { PlayerModel.shared.play(video) } label: { Label("Play", systemImage: "play.fill") }
        Button { store.toggleWatchLater(video) } label: {
            store.watchLater.contains { $0.id == video.id }
                ? Label("Remove from Watch Later", systemImage: "clock.badge.xmark")
                : Label("Watch Later", systemImage: "clock")
        }
        Menu {
            Button("Video (\(store.settings.downloadQuality.label))") {
                DownloadManager.shared.enqueue(video, kind: .video, quality: store.settings.downloadQuality)
            }
            Button("Audio only") { DownloadManager.shared.enqueue(video, kind: .audio, quality: .auto) }
        } label: { Label("Download", systemImage: "arrow.down.circle") }
        ShareLink(item: video.watchURL) { Label("Share", systemImage: "square.and.arrow.up") }
        Button { UIPasteboard.general.url = video.watchURL } label: { Label("Copy Link", systemImage: "link") }
    }
}

func parseDuration(_ s: String?) -> Double? {
    guard let s, !s.isEmpty else { return nil }
    let parts = s.split(separator: ":").compactMap { Double($0) }
    guard !parts.isEmpty, parts.count == s.split(separator: ":").count else { return nil }
    return parts.reduce(0) { $0 * 60 + $1 }
}

/// Pulls a video id out of any YouTube link (watch, youtu.be, shorts, embed, live).
func youTubeVideoId(from text: String) -> String? {
    let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let comps = URLComponents(string: t), let host = comps.host?.lowercased(),
          host.contains("youtube.com") || host.contains("youtu.be") else { return nil }
    if let v = comps.queryItems?.first(where: { $0.name == "v" })?.value, v.count == 11 { return v }
    let segs = comps.path.split(separator: "/").map(String.init)
    if host.contains("youtu.be"), let first = segs.first, first.count == 11 { return first }
    if segs.count >= 2, ["shorts", "embed", "live", "v"].contains(segs[0]), segs[1].count == 11 { return segs[1] }
    return nil
}

struct BlackBackground: ViewModifier {
    @Environment(AppStore.self) private var store
    func body(content: Content) -> some View {
        if store.settings.oledBlack {
            content.scrollContentBackground(.hidden).background(Color.black)
        } else {
            content
        }
    }
}

extension View {
    func oledBackground() -> some View { modifier(BlackBackground()) }
}
