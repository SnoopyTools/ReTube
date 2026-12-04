import Foundation

/// Talks to YouTube's internal "InnerTube" API — the same one the official apps use.
/// If YouTube changes something and playback breaks, the client versions below are
/// the first thing to update.
enum InnerTube {
    static let base = "https://www.youtube.com/youtubei/v1/"

    struct Client {
        let name: String
        let nameId: String
        let version: String
        let userAgent: String
        let extra: JSONDict

        func context(hl: String = "en", gl: String = "GB", visitorData: String? = nil) -> JSONDict {
            var c: JSONDict = ["clientName": name, "clientVersion": version, "hl": hl, "gl": gl]
            for (k, v) in extra { c[k] = v }
            if let visitorData { c["visitorData"] = visitorData }
            return ["client": c]
        }

        func headers(visitor: String?) -> [String: String] {
            var h = ["User-Agent": userAgent,
                     "X-YouTube-Client-Name": nameId,
                     "X-YouTube-Client-Version": version,
                     "Origin": "https://www.youtube.com"]
            if let visitor { h["X-Goog-Visitor-Id"] = visitor }
            return h
        }
        var headers: [String: String] { headers(visitor: nil) }
    }

    /// visionOS client — direct stream URLs, no PO token or JS player needed (yt-dlp's first choice, late 2026).
    static let visionOS = Client(
        name: "VISIONOS", nameId: "101", version: "1.02",
        userAgent: "Mozilla/5.0 (Macintosh; Intel Mac OS X 15_7_3) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/26.0 Safari/605.1.15",
        extra: ["deviceMake": "Apple", "deviceModel": "RealityDevice17,1", "osName": "visionOS", "osVersion": "26.5.23O471"])

    /// Android VR client — without a PO token only format 18 (360p muxed) and HLS are allowed.
    static let androidVR = Client(
        name: "ANDROID_VR", nameId: "28", version: "1.65.10",
        userAgent: "com.google.android.apps.youtube.vr.oculus/1.65.10 (Linux; U; Android 12L; eureka-user Build/SQ3A.220605.009.A1) gzip",
        extra: ["deviceMake": "Oculus", "deviceModel": "Quest 3", "androidSdkVersion": 32, "osName": "Android", "osVersion": "12L"])

    /// iOS client — HLS manifest, but YouTube now wants a PO token for it, so it's tried last.
    static let ios = Client(
        name: "IOS", nameId: "5", version: "21.26.4",
        userAgent: "com.google.ios.youtube/21.26.4 (iPhone16,2; U; CPU iOS 18_3_2 like Mac OS X;)",
        extra: ["deviceMake": "Apple", "deviceModel": "iPhone16,2", "osName": "iPhone", "osVersion": "18.3.2.22D82"])

    /// Order to try clients in. Edit this when YouTube changes things.
    static let playbackClients: [Client] = [visionOS, androidVR, ios]
    static let downloadClients: [Client] = [visionOS, androidVR]

    /// Web client — used for search and channel pages.
    static let web = Client(
        name: "WEB", nameId: "1", version: "2.20251120.01.00",
        userAgent: "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.1 Safari/605.1.15",
        extra: [:])

    // MARK: Visitor ID
    // YouTube answers "Sign in to confirm you're not a bot" to player requests that
    // carry no visitor ID, even from a home connection. Get one and reuse it.

    static func visitorData(forceNew: Bool = false) async -> String? {
        let d = UserDefaults.standard
        if !forceNew, let v = d.string(forKey: "yt.visitorData"),
           let at = d.object(forKey: "yt.visitorDataAt") as? Date, Date().timeIntervalSince(at) < 3 * 86400 {
            return v
        }
        let url = URL(string: base + "visitor_id?prettyPrint=false")!
        guard let j = try? await HTTP.json(.jsonPOST(url, body: ["context": web.context()], headers: web.headers)),
              let v = JSON.dig(j, "responseContext", "visitorData") as? String, !v.isEmpty else {
            return d.string(forKey: "yt.visitorData")
        }
        d.set(v, forKey: "yt.visitorData")
        d.set(Date(), forKey: "yt.visitorDataAt")
        return v
    }

    static func isBotCheck(_ e: Error) -> Bool {
        let m = e.localizedDescription.lowercased()
        return m.contains("not a bot") || m.contains("unusual traffic") || m.contains("http 429")
    }

    // MARK: Player

    static func player(videoId: String, client: Client) async throws -> StreamInfo {
        do {
            return try await player(videoId: videoId, client: client, visitor: await visitorData())
        } catch where isBotCheck(error) {
            // Stale or flagged visitor ID — get a fresh one and try once more.
            return try await player(videoId: videoId, client: client, visitor: await visitorData(forceNew: true))
        }
    }

    private static func player(videoId: String, client: Client, visitor: String?) async throws -> StreamInfo {
        let url = URL(string: base + "player?prettyPrint=false")!
        let body: JSONDict = [
            "context": client.context(visitorData: visitor),
            "videoId": videoId,
            "contentCheckOk": true,
            "racyCheckOk": true,
            "playbackContext": ["contentPlaybackContext": ["html5Preference": "HTML5_PREF_WANTS"]]
        ]
        let j = try await HTTP.json(.jsonPOST(url, body: body, headers: client.headers(visitor: visitor)))

        let status = JSON.dig(j, "playabilityStatus", "status") as? String ?? "UNKNOWN"
        guard status == "OK" else {
            let reason = JSON.dig(j, "playabilityStatus", "reason") as? String
                ?? JSON.text(JSON.dig(j, "playabilityStatus", "errorScreen", "playerErrorMessageRenderer", "reason"))
                ?? status
            throw ReTubeError.message("\(client.name): \(reason)")
        }

        let details = j["videoDetails"] as? JSONDict ?? [:]
        let streaming = j["streamingData"] as? JSONDict ?? [:]
        var formats: [StreamFormat] = []
        for key in ["formats", "adaptiveFormats"] {
            for f in streaming[key] as? [JSONDict] ?? [] {
                guard let us = f["url"] as? String, let u = URL(string: us),
                      let itag = JSON.int(f["itag"]), let mime = f["mimeType"] as? String else { continue }
                formats.append(StreamFormat(
                    itag: itag, url: u, mimeType: mime,
                    bitrate: JSON.int(f["bitrate"]) ?? 0,
                    width: JSON.int(f["width"]), height: JSON.int(f["height"]),
                    contentLength: JSON.int64(f["contentLength"]),
                    qualityLabel: f["qualityLabel"] as? String))
            }
        }
        if client.name == "ANDROID_VR" {
            formats = formats.filter { $0.itag == 18 }   // everything else needs a PO token now
        }
        let hls = (streaming["hlsManifestUrl"] as? String).flatMap(URL.init(string:))
        if hls == nil && formats.isEmpty {
            throw ReTubeError.message("\(client.name): no playable streams returned")
        }
        return StreamInfo(
            videoId: videoId,
            title: details["title"] as? String ?? "",
            author: details["author"] as? String ?? "",
            channelId: details["channelId"] as? String,
            description: details["shortDescription"] as? String ?? "",
            viewCount: JSON.int(details["viewCount"]),
            lengthSeconds: JSON.int(details["lengthSeconds"]).map(Double.init),
            isLive: details["isLive"] as? Bool ?? false,
            hlsURL: hls, formats: formats, userAgent: client.userAgent,
            source: client.name)
    }

    // MARK: Search

    struct SearchPage {
        var videos: [VideoItem]
        var channels: [Channel]
        var continuation: String?
    }

    static func search(_ query: String, continuation: String? = nil) async throws -> SearchPage {
        let url = URL(string: base + "search?prettyPrint=false")!
        var body: JSONDict = ["context": web.context()]
        if let c = continuation { body["continuation"] = c } else { body["query"] = query }
        let j = try await HTTP.json(.jsonPOST(url, body: body, headers: web.headers))

        let videos = JSON.findAll("videoRenderer", in: j).compactMap(parseVideoRenderer)
        let channels: [Channel] = JSON.findAll("channelRenderer", in: j).compactMap { c in
            guard let id = c["channelId"] as? String else { return nil }
            return Channel(id: id, name: JSON.text(c["title"]) ?? id, avatarURL: JSON.bestThumbnail(c["thumbnail"]))
        }
        let token = JSON.findAll("continuationCommand", in: j).compactMap { $0["token"] as? String }.last
        return SearchPage(videos: dedupe(videos), channels: channels, continuation: token)
    }

    static func parseVideoRenderer(_ v: JSONDict) -> VideoItem? {
        guard let id = v["videoId"] as? String else { return nil }
        let ownerRuns = JSON.dig(v, "ownerText", "runs") as? [JSONDict] ?? JSON.dig(v, "longBylineText", "runs") as? [JSONDict] ?? []
        let channelId = JSON.dig(ownerRuns.first, "navigationEndpoint", "browseEndpoint", "browseId") as? String
        let isShort = JSON.dig(v, "navigationEndpoint", "reelWatchEndpoint") != nil
        let isLive = (JSON.findAll("metadataBadgeRenderer", in: v["badges"]).contains { ($0["style"] as? String)?.contains("LIVE") == true })
        return VideoItem(
            id: id,
            title: JSON.text(v["title"]) ?? "",
            author: ownerRuns.first?["text"] as? String ?? "",
            channelId: channelId,
            publishedText: JSON.text(v["publishedTimeText"]),
            durationText: isLive ? "LIVE" : JSON.text(v["lengthText"]),
            viewsText: JSON.text(v["shortViewCountText"]) ?? JSON.text(v["viewCountText"]),
            isShort: isShort)
    }

    /// Newer YouTube layouts use "lockupViewModel" instead of videoRenderer.
    static func parseLockup(_ l: JSONDict) -> VideoItem? {
        guard let id = l["contentId"] as? String, id.count == 11,
              (l["contentType"] as? String)?.contains("VIDEO") ?? true else { return nil }
        let meta = JSON.dig(l, "metadata", "lockupMetadataViewModel") as? JSONDict
        let title = JSON.text(meta?["title"]) ?? ""
        var lines: [String] = []
        for row in JSON.dig(meta, "metadata", "contentMetadataViewModel", "metadataRows") as? [JSONDict] ?? [] {
            for part in row["metadataParts"] as? [JSONDict] ?? [] {
                if let t = JSON.text(part["text"]), !t.isEmpty { lines.append(t) }
            }
        }
        let views = lines.first { $0.contains("view") || $0.contains("watching") }
        let ago = lines.first { $0.contains("ago") || $0.hasPrefix("Streamed") }
        let author = lines.first { $0 != views && $0 != ago } ?? ""
        let channelId = JSON.findAll("browseEndpoint", in: l["metadata"])
            .compactMap { $0["browseId"] as? String }.first(where: isChannelId)
        let badges = JSON.findAll("thumbnailBadgeViewModel", in: l).compactMap { $0["text"] as? String }
        let isShort = JSON.findFirst("reelWatchEndpoint", in: l) != nil
        return VideoItem(id: id, title: title, author: author, channelId: channelId,
                         publishedText: ago, durationText: badges.first, viewsText: views, isShort: isShort)
    }

    // MARK: Related videos (the list beside a video on YouTube)

    static func related(videoId: String) async throws -> [VideoItem] {
        let url = URL(string: base + "next?prettyPrint=false")!
        let visitor = await visitorData()
        let body: JSONDict = ["context": web.context(visitorData: visitor), "videoId": videoId]
        let j = try await HTTP.json(.jsonPOST(url, body: body, headers: web.headers(visitor: visitor)))
        let secondary = JSON.dig(j, "contents", "twoColumnWatchNextResults", "secondaryResults") ?? j
        var vids = JSON.findAll("compactVideoRenderer", in: secondary).compactMap(parseCompact)
        vids += JSON.findAll("lockupViewModel", in: secondary).compactMap(parseLockup)
        vids += JSON.findAll("videoRenderer", in: secondary).compactMap(parseVideoRenderer)
        return dedupe(vids).filter { $0.id != videoId }
    }

    static func parseCompact(_ v: JSONDict) -> VideoItem? {
        guard let id = v["videoId"] as? String else { return nil }
        let runs = JSON.dig(v, "longBylineText", "runs") as? [JSONDict] ?? JSON.dig(v, "shortBylineText", "runs") as? [JSONDict] ?? []
        return VideoItem(
            id: id, title: JSON.text(v["title"]) ?? "",
            author: runs.first?["text"] as? String ?? "",
            channelId: JSON.dig(runs.first, "navigationEndpoint", "browseEndpoint", "browseId") as? String,
            publishedText: JSON.text(v["publishedTimeText"]),
            durationText: JSON.text(v["lengthText"]),
            viewsText: JSON.text(v["shortViewCountText"]) ?? JSON.text(v["viewCountText"]))
    }

    // MARK: Channel

    struct ChannelPage {
        var channel: Channel
        var description: String?
        var subscriberText: String?
        var videos: [VideoItem]
        var continuation: String?
    }

    /// Videos tab of a channel. Falls back to the RSS feed if YouTube's layout can't be read.
    static func channel(_ id: String, continuation: String? = nil) async throws -> ChannelPage {
        let url = URL(string: base + "browse?prettyPrint=false")!
        var body: JSONDict = ["context": web.context()]
        if let c = continuation { body["continuation"] = c } else {
            body["browseId"] = id
            body["params"] = "EgZ2aWRlb3PyBgQKAjoA"   // "Videos" tab
        }
        let j = try await HTTP.json(.jsonPOST(url, body: body, headers: web.headers))

        let meta = JSON.dig(j, "metadata", "channelMetadataRenderer") as? JSONDict
        let name = meta?["title"] as? String ?? ""
        let avatar = JSON.bestThumbnail(meta?["avatar"])
        var videos = JSON.findAll("videoRenderer", in: j).compactMap(parseVideoRenderer)
        if videos.isEmpty {
            videos = JSON.findAll("lockupViewModel", in: j).compactMap(parseLockup)
        }
        for i in videos.indices {
            if videos[i].author.isEmpty { videos[i].author = name }
            if videos[i].channelId == nil { videos[i].channelId = id }
        }
        let subs = (JSON.findFirst("subscriberCountText", in: JSON.dig(j, "header")) ).flatMap { JSON.text($0) }
        let token = JSON.findAll("continuationCommand", in: j).compactMap { $0["token"] as? String }.last
        return ChannelPage(channel: Channel(id: id, name: name, avatarURL: avatar),
                           description: meta?["description"] as? String,
                           subscriberText: subs, videos: dedupe(videos), continuation: token)
    }

    static func dedupe(_ v: [VideoItem]) -> [VideoItem] {
        var seen = Set<String>()
        return v.filter { seen.insert($0.id).inserted }
    }
}
