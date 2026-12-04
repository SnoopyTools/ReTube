import Foundation

/// Every channel has a public RSS feed of its latest ~15 uploads. No login, no API key.
enum ChannelRSS {
    static func videos(channelId: String) async throws -> (name: String, videos: [VideoItem]) {
        let url = URL(string: "https://www.youtube.com/feeds/videos.xml?channel_id=\(channelId)")!
        var req = URLRequest(url: url)
        req.cachePolicy = .reloadIgnoringLocalCacheData
        let data = try await HTTP.data(req)
        let p = RSSParser(channelId: channelId)
        let xml = XMLParser(data: data)
        xml.delegate = p
        xml.shouldProcessNamespaces = false
        xml.parse()
        return (p.channelName, p.items)
    }
}

private final class RSSParser: NSObject, XMLParserDelegate {
    let channelId: String
    var channelName = ""
    var items: [VideoItem] = []

    private var inEntry = false
    private var text = ""
    private var cur: [String: String] = [:]
    private var isShort = false
    private var views: Int?

    private static let iso: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    init(channelId: String) { self.channelId = channelId }

    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName qName: String?, attributes: [String: String] = [:]) {
        text = ""
        switch name {
        case "entry":
            inEntry = true; cur = [:]; isShort = false; views = nil
        case "link":
            if inEntry, let href = attributes["href"], href.contains("/shorts/") { isShort = true }
        case "media:statistics":
            views = attributes["views"].flatMap(Int.init)
        default: break
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) { text += string }

    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName qName: String?) {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if inEntry {
            switch name {
            case "yt:videoId", "title", "published", "name": cur[name] = t
            case "entry":
                inEntry = false
                if let id = cur["yt:videoId"] {
                    items.append(VideoItem(
                        id: id, title: cur["title"] ?? "", author: cur["name"] ?? channelName,
                        channelId: channelId,
                        published: cur["published"].flatMap { Self.iso.date(from: $0) },
                        viewsText: views.map(formatViews), isShort: isShort))
                }
            default: break
            }
        } else if name == "title" && channelName.isEmpty {
            channelName = t
        }
    }
}

enum SponsorBlock {
    static let allCategories: [(id: String, name: String)] = [
        ("sponsor", "Sponsor"), ("selfpromo", "Self-promotion"), ("interaction", "Like/subscribe reminder"),
        ("intro", "Intro"), ("outro", "Outro / endcards"), ("preview", "Preview / recap"),
        ("music_offtopic", "Non-music section"), ("filler", "Filler tangent")
    ]

    static func segments(videoId: String, categories: [String]) async -> [SponsorSegment] {
        guard !categories.isEmpty else { return [] }
        let cats = "[" + categories.map { "\"\($0)\"" }.joined(separator: ",") + "]"
        var comps = URLComponents(string: "https://sponsor.ajay.app/api/skipSegments")!
        comps.queryItems = [URLQueryItem(name: "videoID", value: videoId), URLQueryItem(name: "categories", value: cats)]
        guard let url = comps.url,
              let data = try? await HTTP.data(URLRequest(url: url)),     // 404 = no segments
              let arr = (try? JSONSerialization.jsonObject(with: data)) as? [JSONDict] else { return [] }
        return arr.compactMap { s in
            guard let seg = s["segment"] as? [Double], seg.count == 2, let cat = s["category"] as? String,
                  (s["actionType"] as? String ?? "skip") == "skip" else { return nil }
            return SponsorSegment(start: seg[0], end: seg[1], category: cat)
        }.sorted { $0.start < $1.start }
    }

    static func name(for category: String) -> String {
        allCategories.first { $0.id == category }?.name ?? category
    }
}

enum ReturnDislike {
    static func votes(videoId: String) async -> VoteInfo? {
        guard let url = URL(string: "https://returnyoutubedislikeapi.com/votes?videoId=\(videoId)"),
              let j = try? await HTTP.json(URLRequest(url: url)) else { return nil }
        return VoteInfo(likes: JSON.int(j["likes"]), dislikes: JSON.int(j["dislikes"]), viewCount: JSON.int(j["viewCount"]))
    }
}

/// Optional fallback: an Invidious server that proxies streams.
enum Invidious {
    static func streams(videoId: String, instance: String) async throws -> StreamInfo {
        let base = instance.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        guard let url = URL(string: "\(base)/api/v1/videos/\(videoId)?local=true") else {
            throw ReTubeError.message("Invidious: bad instance URL")
        }
        let j = try await HTTP.json(URLRequest(url: url))
        if let err = j["error"] as? String { throw ReTubeError.message("Invidious: \(err)") }
        func abs(_ s: String) -> URL? { s.hasPrefix("http") ? URL(string: s) : URL(string: base + s) }
        var formats: [StreamFormat] = []
        func add(_ list: [JSONDict]) {
            for f in list {
                guard let u = (f["url"] as? String).flatMap(abs), let itag = JSON.int(f["itag"]),
                      let type = f["type"] as? String else { continue }
                let res = (f["resolution"] as? String ?? f["qualityLabel"] as? String ?? "")
                let h = Int(res.prefix { $0.isNumber })
                formats.append(StreamFormat(itag: itag, url: u, mimeType: type.replacingOccurrences(of: "\\\"", with: "\""),
                                            bitrate: JSON.int(f["bitrate"]) ?? 0, width: nil, height: h,
                                            contentLength: JSON.int64(f["clen"]), qualityLabel: res))
            }
        }
        add(j["formatStreams"] as? [JSONDict] ?? [])
        add(j["adaptiveFormats"] as? [JSONDict] ?? [])
        return StreamInfo(videoId: videoId, title: j["title"] as? String ?? "", author: j["author"] as? String ?? "",
                          channelId: j["authorId"] as? String, description: j["description"] as? String ?? "",
                          viewCount: JSON.int(j["viewCount"]), lengthSeconds: JSON.int(j["lengthSeconds"]).map(Double.init),
                          isLive: j["liveNow"] as? Bool ?? false,
                          hlsURL: (j["hlsUrl"] as? String).flatMap(abs), formats: formats, userAgent: nil, source: "Invidious")
    }
}

/// Tries each stream source in turn and reports every failure if they all fail.
enum StreamResolver {
    enum Purpose { case playback, download }

    static func clients(for purpose: Purpose) -> [InnerTube.Client] {
        purpose == .playback ? InnerTube.playbackClients : InnerTube.downloadClients
    }

    static func resolve(videoId: String, purpose: Purpose, invidiousInstance: String,
                        skipping: Set<String> = []) async throws -> StreamInfo {
        var errors: [String] = []
        for c in clients(for: purpose) where !skipping.contains(c.name) {
            do {
                let info = try await InnerTube.player(videoId: videoId, client: c)
                if purpose == .download && info.formats.isEmpty { errors.append("\(c.name): only HLS available"); continue }
                return info
            } catch { errors.append(error.localizedDescription) }
        }
        let inst = invidiousInstance.trimmingCharacters(in: .whitespaces)
        if !inst.isEmpty && !skipping.contains("Invidious") {
            do { return try await Invidious.streams(videoId: videoId, instance: inst) }
            catch { errors.append(error.localizedDescription) }
        }
        throw ReTubeError.message(errors.isEmpty ? "No more stream sources to try." : "Couldn't get this video.\n" + errors.joined(separator: "\n"))
    }
}
