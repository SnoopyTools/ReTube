import Foundation
import Observation
import SwiftUI

enum QualityChoice: Int, Codable, CaseIterable, Identifiable {
    case auto = 0, p2160 = 2160, p1440 = 1440, p1080 = 1080, p720 = 720, p480 = 480, p360 = 360, p240 = 240
    var id: Int { rawValue }
    var label: String { self == .auto ? "Auto" : "\(rawValue)p" }
    var maxHeight: Int { self == .auto ? 4320 : rawValue }
}

struct AppSettings: Codable, Equatable {
    var wifiQuality: QualityChoice = .auto
    var cellularQuality: QualityChoice = .p720
    var defaultSpeed: Double = 1.0
    var rememberSpeed: Bool = true
    var backgroundPlay: Bool = true
    var autoPiP: Bool = true
    var sponsorBlock: Bool = true
    var sponsorCategories: [String] = ["sponsor", "selfpromo", "interaction"]
    var showDislikes: Bool = true
    var hideShorts: Bool = true
    var autoplayNext: Bool = false
    var resumePlayback: Bool = true
    var oledBlack: Bool = false
    var downloadQuality: QualityChoice = .p1080
    var invidiousInstance: String = ""
    var googleClientId: String = ""
    var syncToAccount: Bool = true

    init() {}

    // Tolerant decoding so new settings never wipe old ones.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = AppSettings()
        wifiQuality = (try? c.decode(QualityChoice.self, forKey: .wifiQuality)) ?? d.wifiQuality
        cellularQuality = (try? c.decode(QualityChoice.self, forKey: .cellularQuality)) ?? d.cellularQuality
        defaultSpeed = (try? c.decode(Double.self, forKey: .defaultSpeed)) ?? d.defaultSpeed
        rememberSpeed = (try? c.decode(Bool.self, forKey: .rememberSpeed)) ?? d.rememberSpeed
        backgroundPlay = (try? c.decode(Bool.self, forKey: .backgroundPlay)) ?? d.backgroundPlay
        autoPiP = (try? c.decode(Bool.self, forKey: .autoPiP)) ?? d.autoPiP
        sponsorBlock = (try? c.decode(Bool.self, forKey: .sponsorBlock)) ?? d.sponsorBlock
        sponsorCategories = (try? c.decode([String].self, forKey: .sponsorCategories)) ?? d.sponsorCategories
        showDislikes = (try? c.decode(Bool.self, forKey: .showDislikes)) ?? d.showDislikes
        hideShorts = (try? c.decode(Bool.self, forKey: .hideShorts)) ?? d.hideShorts
        autoplayNext = (try? c.decode(Bool.self, forKey: .autoplayNext)) ?? d.autoplayNext
        resumePlayback = (try? c.decode(Bool.self, forKey: .resumePlayback)) ?? d.resumePlayback
        oledBlack = (try? c.decode(Bool.self, forKey: .oledBlack)) ?? d.oledBlack
        downloadQuality = (try? c.decode(QualityChoice.self, forKey: .downloadQuality)) ?? d.downloadQuality
        invidiousInstance = (try? c.decode(String.self, forKey: .invidiousInstance)) ?? d.invidiousInstance
        googleClientId = (try? c.decode(String.self, forKey: .googleClientId)) ?? d.googleClientId
        syncToAccount = (try? c.decode(Bool.self, forKey: .syncToAccount)) ?? d.syncToAccount
    }
}

struct Backup: Codable {
    var version = 1
    var subscriptions: [Channel]
    var history: [HistoryEntry]
    var watchLater: [VideoItem]?
    var progress: [String: Double]
    var settings: AppSettings
    var hiddenVideos: [String]?
    var hiddenChannels: [String]?
}

@MainActor
@Observable
final class AppStore {
    static let shared = AppStore()

    var subscriptions: [Channel] = [] { didSet { scheduleSave() } }
    var history: [HistoryEntry] = [] { didSet { scheduleSave() } }
    var watchLater: [VideoItem] = [] { didSet { scheduleSave() } }
    var progress: [String: Double] = [:] { didSet { scheduleSave() } }
    var settings = AppSettings() { didSet { scheduleSave() } }
    var hiddenVideos: Set<String> = [] { didSet { scheduleSave() } }
    var hiddenChannels: Set<String> = [] { didSet { scheduleSave() } }

    // Feed (cached separately, not part of backups)
    var feed: [VideoItem] = []
    var feedUpdated: Date?
    var feedLoading = false
    var feedErrors: [String] = []

    @ObservationIgnored private var saveTask: Task<Void, Never>?
    @ObservationIgnored private var loading = false

    private static var dir: URL {
        let d = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("ReTube", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }
    private static var stateURL: URL { dir.appendingPathComponent("state.json") }
    private static var feedURL: URL { dir.appendingPathComponent("feed.json") }

    init() {
        loading = true
        if let data = try? Data(contentsOf: Self.stateURL), let b = try? JSONDecoder().decode(Backup.self, from: data) {
            apply(b)
        }
        if let data = try? Data(contentsOf: Self.feedURL), let f = try? JSONDecoder().decode([VideoItem].self, from: data) {
            feed = f
        }
        loading = false
    }

    private func apply(_ b: Backup) {
        subscriptions = b.subscriptions
        history = b.history
        watchLater = b.watchLater ?? []
        progress = b.progress
        settings = b.settings
        hiddenVideos = Set(b.hiddenVideos ?? [])
        hiddenChannels = Set(b.hiddenChannels ?? [])
    }

    var backup: Backup {
        Backup(subscriptions: subscriptions, history: history, watchLater: watchLater, progress: progress, settings: settings,
               hiddenVideos: Array(hiddenVideos), hiddenChannels: Array(hiddenChannels))
    }

    private func scheduleSave() {
        guard !loading else { return }
        saveTask?.cancel()
        saveTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 600_000_000)
            guard !Task.isCancelled else { return }
            self?.saveNow()
        }
    }

    func saveNow() {
        if let data = try? JSONEncoder().encode(backup) { try? data.write(to: Self.stateURL, options: .atomic) }
    }

    func exportBackup() -> URL? {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? enc.encode(backup) else { return nil }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("ReTube-backup.json")
        try? data.write(to: url)
        return url
    }

    func restoreBackup(from data: Data) throws {
        let b = try JSONDecoder().decode(Backup.self, from: data)
        apply(b)
        saveNow()
    }

    // MARK: Subscriptions

    func isSubscribed(_ id: String) -> Bool { subscriptions.contains { $0.id == id } }

    /// The channel's logo, if we know it (subscribed channels carry one).
    func channelAvatar(_ id: String?) -> String? {
        guard let id else { return nil }
        return subscriptions.first { $0.id == id }?.avatarURL
    }

    func subscribe(_ c: Channel) {
        if let i = subscriptions.firstIndex(where: { $0.id == c.id }) {
            if subscriptions[i].avatarURL == nil, c.avatarURL != nil { subscriptions[i].avatarURL = c.avatarURL }
            return
        }
        subscriptions.append(c)
        subscriptions.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    func unsubscribe(_ id: String) {
        subscriptions.removeAll { $0.id == id }
        feed.removeAll { $0.channelId == id }
    }

    @discardableResult
    func importChannels(_ list: [Channel]) -> Int {
        var added = 0
        for c in list where !isSubscribed(c.id) {
            subscriptions.append(c); added += 1
        }
        subscriptions.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        return added
    }

    func updateAvatar(channelId: String, url: String?) {
        guard let url, let i = subscriptions.firstIndex(where: { $0.id == channelId }), subscriptions[i].avatarURL != url else { return }
        subscriptions[i].avatarURL = url
    }

    // MARK: History / progress

    func recordWatch(_ v: VideoItem) {
        history.removeAll { $0.video.id == v.id }
        history.insert(HistoryEntry(video: v, watchedAt: Date()), at: 0)
        if history.count > 500 { history.removeLast(history.count - 500) }
    }

    func setProgress(_ id: String, _ t: Double?) {
        if let t { progress[id] = t } else { progress.removeValue(forKey: id) }
        if progress.count > 1000 {
            let keep = Set(history.prefix(800).map { $0.id })
            progress = progress.filter { keep.contains($0.key) }
        }
    }

    func toggleWatchLater(_ v: VideoItem) {
        if let i = watchLater.firstIndex(where: { $0.id == v.id }) { watchLater.remove(at: i) }
        else { watchLater.insert(v, at: 0) }
    }

    // MARK: Feed

    /// Subscriptions feed with Shorts always removed — Shorts live in their own tab.
    var visibleFeed: [VideoItem] {
        feed.filter { !$0.isShort }
    }

    /// Only the Shorts from the subscriptions feed, for the Shorts tab.
    var shortsFeed: [VideoItem] {
        feed.filter { $0.isShort }
    }

    /// "3 days ago" -> a date, so channel-page videos sort sensibly among the RSS ones.
    private static func approximateDate(_ text: String?) -> Date? {
        guard let text, let r = text.range(of: #"\d+ (second|minute|hour|day|week|month|year)"#, options: .regularExpression) else { return nil }
        let parts = text[r].split(separator: " ")
        let units: [Substring: Double] = ["second": 1, "minute": 60, "hour": 3600, "day": 86400,
                                          "week": 604800, "month": 2_629_800, "year": 31_557_600]
        guard let n = Double(parts[0]), let unit = units[parts[1]] else { return nil }
        return Date(timeIntervalSinceNow: -n * unit)
    }

    func refreshFeed() async {
        guard !feedLoading, !subscriptions.isEmpty else { return }
        feedLoading = true
        feedErrors = []
        let subs = subscriptions
        var all: [VideoItem] = []
        var errors: [String] = []
        var failed: [Channel] = []
        await withTaskGroup(of: (Channel, Result<[VideoItem], Error>).self) { group in
            var iterator = subs.makeIterator()
            func addNext() {
                if let c = iterator.next() {
                    group.addTask {
                        do { return (c, .success(try await ChannelRSS.videos(channelId: c.id).videos)) }
                        catch { return (c, .failure(error)) }
                    }
                }
            }
            for _ in 0..<6 { addNext() }
            while let res = await group.next() {
                let (c, r) = res
                switch r {
                case .success(let v): all.append(contentsOf: v)
                case .failure: failed.append(c)
                }
                addNext()
            }
        }
        // YouTube often refuses some RSS requests when many arrive together. Go back over those
        // one at a time, then try the channel page, and failing that keep what we had before.
        for c in failed {
            do {
                try await Task.sleep(for: .milliseconds(250))
                all.append(contentsOf: try await ChannelRSS.videos(channelId: c.id).videos)
                continue
            } catch {}
            let old = feed.filter { $0.channelId == c.id }
            do {
                var v = Array(try await InnerTube.channel(c.id).videos.prefix(15))
                for i in v.indices { v[i].published = Self.approximateDate(v[i].publishedText) }
                all.append(contentsOf: v.isEmpty ? old : v)
            } catch {
                all.append(contentsOf: old)
                errors.append("\(c.name): \(error.localizedDescription)")
            }
        }
        all.sort { ($0.published ?? .distantPast) > ($1.published ?? .distantPast) }
        feed = InnerTube.dedupe(all)
        feedUpdated = Date()
        feedErrors = errors
        feedLoading = false
        if let data = try? JSONEncoder().encode(feed) { try? data.write(to: Self.feedURL, options: .atomic) }
    }
}
