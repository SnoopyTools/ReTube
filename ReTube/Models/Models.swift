import Foundation

struct VideoItem: Codable, Identifiable, Hashable {
    var id: String              // YouTube video id
    var title: String
    var author: String
    var channelId: String?
    var published: Date?
    var publishedText: String?
    var durationText: String?
    var viewsText: String?
    var isShort: Bool = false

    var thumbnailURL: URL? { URL(string: "https://i.ytimg.com/vi/\(id)/mqdefault.jpg") }
    var hqThumbnailURL: URL? { URL(string: "https://i.ytimg.com/vi/\(id)/hqdefault.jpg") }
    var watchURL: URL { URL(string: "https://www.youtube.com/watch?v=\(id)")! }

    var subtitle: String {
        var parts: [String] = []
        if !author.isEmpty { parts.append(author) }
        if let v = viewsText, !v.isEmpty { parts.append(v) }
        if let p = publishedText, !p.isEmpty {
            parts.append(p)
        } else if let d = published {
            parts.append(RelativeDateTimeFormatter().localizedString(for: d, relativeTo: Date()))
        }
        return parts.joined(separator: " · ")
    }
}

struct Channel: Codable, Identifiable, Hashable {
    var id: String              // UC... channel id
    var name: String
    var avatarURL: String?

    var url: URL { URL(string: "https://www.youtube.com/channel/\(id)")! }
}

struct HistoryEntry: Codable, Identifiable, Hashable {
    var video: VideoItem
    var watchedAt: Date
    var id: String { video.id }
}

struct StreamFormat: Hashable {
    var itag: Int
    var url: URL
    var mimeType: String
    var bitrate: Int
    var width: Int?
    var height: Int?
    var contentLength: Int64?
    var qualityLabel: String?

    var hasVideo: Bool { mimeType.hasPrefix("video/") }
    var isAudioOnly: Bool { mimeType.hasPrefix("audio/") }
    /// Muxed formats (video + audio in one file) list two codecs.
    var isMuxed: Bool { hasVideo && mimeType.contains(",") }
    var isMP4: Bool { mimeType.contains("mp4") }
    var isAVC: Bool { mimeType.contains("avc1") }
    var isAAC: Bool { mimeType.contains("mp4a") }
}

struct StreamInfo {
    var videoId: String
    var title: String
    var author: String
    var channelId: String?
    var description: String
    var viewCount: Int?
    var lengthSeconds: Double?
    var isLive: Bool = false
    var hlsURL: URL?
    var formats: [StreamFormat]
    var userAgent: String?
    var source: String

    var asVideoItem: VideoItem {
        VideoItem(id: videoId, title: title, author: author, channelId: channelId,
                  durationText: lengthSeconds.map { formatDuration($0) },
                  viewsText: viewCount.map { formatViews($0) })
    }

    /// Best muxed (video+audio) mp4 at or below a height.
    func bestMuxed(maxHeight: Int) -> StreamFormat? {
        let muxed = formats.filter { $0.isMuxed && $0.isMP4 }
        return muxed.filter { ($0.height ?? 0) <= maxHeight }.max { ($0.height ?? 0) < ($1.height ?? 0) }
            ?? muxed.min { ($0.height ?? 0) < ($1.height ?? 0) }
    }

    /// Best AVC (H.264) video-only stream at or below a height — playable/mergeable by AVFoundation.
    func bestAVCVideo(maxHeight: Int) -> StreamFormat? {
        let vids = formats.filter { $0.hasVideo && !$0.isMuxed && $0.isAVC }
        let fit = vids.filter { ($0.height ?? 0) <= maxHeight }
        return fit.max { (($0.height ?? 0), $0.bitrate) < (($1.height ?? 0), $1.bitrate) }
            ?? vids.min { ($0.height ?? 0) < ($1.height ?? 0) }
    }

    var bestAACAudio: StreamFormat? {
        formats.filter { $0.isAudioOnly && $0.isAAC }.max { $0.bitrate < $1.bitrate }
    }

    /// Heights available for AVFoundation-compatible playback/downloads.
    var availableHeights: [Int] {
        let hs = formats.filter { $0.hasVideo && ($0.isAVC || $0.isMuxed) }.compactMap { $0.height }
        return Array(Set(hs)).sorted(by: >)
    }
}

struct SponsorSegment: Codable, Hashable {
    var start: Double
    var end: Double
    var category: String
}

struct VoteInfo: Codable {
    var likes: Int?
    var dislikes: Int?
    var viewCount: Int?
}

enum ReTubeError: LocalizedError {
    case message(String)
    var errorDescription: String? {
        switch self { case .message(let m): return m }
    }
}

// MARK: - Formatting

func formatDuration(_ seconds: Double) -> String {
    guard seconds.isFinite, seconds >= 0 else { return "" }
    let s = Int(seconds)
    let h = s / 3600, m = (s % 3600) / 60, sec = s % 60
    return h > 0 ? String(format: "%d:%02d:%02d", h, m, sec) : String(format: "%d:%02d", m, sec)
}

func formatViews(_ n: Int) -> String {
    formatCount(n) + " views"
}

func formatCount(_ n: Int) -> String {
    switch n {
    case 1_000_000_000...: return String(format: "%.1fB", Double(n) / 1e9)
    case 1_000_000...: return String(format: "%.1fM", Double(n) / 1e6)
    case 1_000...: return String(format: "%.1fK", Double(n) / 1e3)
    default: return "\(n)"
    }
}

func isChannelId(_ s: String) -> Bool {
    s.count == 24 && s.hasPrefix("UC")
}
