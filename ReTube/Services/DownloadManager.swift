import Foundation
import AVFoundation
import Observation
import Photos

struct DownloadItem: Codable, Identifiable, Hashable {
    enum Kind: String, Codable { case video, audio }
    enum State: String, Codable { case queued, downloading, merging, done, failed }

    var id = UUID()
    var videoId: String
    var title: String
    var author: String
    var channelId: String?
    var kind: Kind
    var qualityLabel: String
    var state: State = .queued
    var progress: Double = 0
    var bytes: Int64 = 0
    var error: String?
    var fileName: String?
    var createdAt = Date()

    var fileURL: URL? { fileName.map { DownloadManager.folder.appendingPathComponent($0) } }
}

/// Downloads in 10 MB ranges (YouTube throttles one big request), then merges
/// video + audio into a single .mp4 with AVFoundation.
@MainActor
@Observable
final class DownloadManager {
    static let shared = DownloadManager()

    var items: [DownloadItem] = []
    @ObservationIgnored private var running = false
    @ObservationIgnored private var cancelled = Set<UUID>()

    nonisolated static var folder: URL {
        let d = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("Downloads", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }
    private static var indexURL: URL { folder.appendingPathComponent(".index.json") }
    private static var tmp: URL {
        let d = FileManager.default.temporaryDirectory.appendingPathComponent("dl", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    init() {
        if let data = try? Data(contentsOf: Self.indexURL), let list = try? JSONDecoder().decode([DownloadItem].self, from: data) {
            items = list.map { var i = $0; if i.state != .done { i.state = .failed; i.error = i.error ?? "Interrupted" }; return i }
        }
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(items) { try? data.write(to: Self.indexURL, options: .atomic) }
    }

    func isDownloaded(_ videoId: String) -> DownloadItem? {
        items.first { $0.videoId == videoId && $0.state == .done && $0.fileURL.map { FileManager.default.fileExists(atPath: $0.path) } == true }
    }

    func enqueue(_ v: VideoItem, kind: DownloadItem.Kind, quality: QualityChoice) {
        let label = kind == .audio ? "Audio" : quality.label
        items.insert(DownloadItem(videoId: v.id, title: v.title, author: v.author, channelId: v.channelId, kind: kind, qualityLabel: label), at: 0)
        persist()
        pump(quality: quality)
    }

    func retry(_ item: DownloadItem) {
        guard let i = items.firstIndex(where: { $0.id == item.id }) else { return }
        items[i].state = .queued; items[i].error = nil; items[i].progress = 0
        pump(quality: QualityChoice(rawValue: Int(item.qualityLabel.dropLast()) ?? 1080) ?? .p1080)
    }

    func delete(_ item: DownloadItem) {
        cancelled.insert(item.id)
        if let url = item.fileURL { try? FileManager.default.removeItem(at: url) }
        items.removeAll { $0.id == item.id }
        persist()
    }

    func saveToPhotos(_ item: DownloadItem) async -> String {
        guard let url = item.fileURL else { return "File missing" }
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard status == .authorized || status == .limited else { return "ReTube needs permission to add to Photos (Settings ▸ Privacy ▸ Photos)." }
        do {
            try await PHPhotoLibrary.shared().performChanges {
                PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: url)
            }
            return "Saved to Photos"
        } catch {
            return "Couldn't save: \(error.localizedDescription)"
        }
    }

    // MARK: Worker

    private var qualityFor: [UUID: QualityChoice] = [:]

    private func pump(quality: QualityChoice) {
        for i in items where i.state == .queued && qualityFor[i.id] == nil { qualityFor[i.id] = quality }
        guard !running else { return }
        running = true
        Task {
            while let idx = items.lastIndex(where: { $0.state == .queued }) {
                let item = items[idx]
                await run(item, quality: qualityFor[item.id] ?? .p1080)
            }
            running = false
        }
    }

    private func update(_ id: UUID, _ f: (inout DownloadItem) -> Void) {
        guard let i = items.firstIndex(where: { $0.id == id }) else { return }
        f(&items[i])
    }

    private func run(_ item: DownloadItem, quality: QualityChoice) async {
        update(item.id) { $0.state = .downloading; $0.progress = 0 }
        do {
            let info = try await StreamResolver.resolve(videoId: item.videoId, purpose: .download,
                                                        invidiousInstance: AppStore.shared.settings.invidiousInstance)
            let safe = Self.safeName("\(item.title) [\(item.videoId)]")
            let ua = info.userAgent
            if item.kind == .audio {
                guard let a = info.bestAACAudio else { throw ReTubeError.message("No AAC audio stream") }
                let out = Self.folder.appendingPathComponent(safe + ".m4a")
                try await fetch(a, to: out, ua: ua, id: item.id, weight: (0, 1))
                finish(item.id, file: out)
                return
            }
            let maxH = quality.maxHeight
            let video = info.bestAVCVideo(maxHeight: maxH)
            let muxed = info.bestMuxed(maxHeight: maxH)
            let out = Self.folder.appendingPathComponent(safe + ".mp4")
            if let video, let audio = info.bestAACAudio, (video.height ?? 0) > (muxed?.height ?? 0) {
                let vTmp = Self.tmp.appendingPathComponent(item.id.uuidString + ".v.mp4")
                let aTmp = Self.tmp.appendingPathComponent(item.id.uuidString + ".a.m4a")
                defer { try? FileManager.default.removeItem(at: vTmp); try? FileManager.default.removeItem(at: aTmp) }
                let vSize = Double(video.contentLength ?? 1), aSize = Double(audio.contentLength ?? 1)
                let vShare = vSize / (vSize + aSize)
                try await fetch(video, to: vTmp, ua: ua, id: item.id, weight: (0, vShare * 0.97))
                try await fetch(audio, to: aTmp, ua: ua, id: item.id, weight: (vShare * 0.97, (1 - vShare) * 0.97))
                update(item.id) { $0.state = .merging }
                try await Self.merge(video: vTmp, audio: aTmp, to: out)
                update(item.id) { $0.qualityLabel = video.qualityLabel ?? $0.qualityLabel }
            } else if let muxed {
                try await fetch(muxed, to: out, ua: ua, id: item.id, weight: (0, 1))
                update(item.id) { $0.qualityLabel = muxed.qualityLabel ?? $0.qualityLabel }
            } else {
                throw ReTubeError.message("No downloadable MP4 stream")
            }
            finish(item.id, file: out)
        } catch {
            update(item.id) { $0.state = .failed; $0.error = error.localizedDescription }
            persist()
        }
    }

    private func finish(_ id: UUID, file: URL) {
        update(id) { $0.state = .done; $0.progress = 1; $0.fileName = file.lastPathComponent
            $0.bytes = (try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? Int64) ?? 0 }
        persist()
    }

    private func fetch(_ f: StreamFormat, to dest: URL, ua: String?, id: UUID, weight: (Double, Double)) async throws {
        try? FileManager.default.removeItem(at: dest)
        FileManager.default.createFile(atPath: dest.path, contents: nil)
        let handle = try FileHandle(forWritingTo: dest)
        defer { try? handle.close() }
        let chunk: Int64 = 10 * 1024 * 1024
        var offset: Int64 = 0
        var total = f.contentLength
        while total == nil || offset < total! {
            if cancelled.contains(id) { throw ReTubeError.message("Cancelled") }
            var req = URLRequest(url: f.url)
            req.setValue("bytes=\(offset)-\(offset + chunk - 1)", forHTTPHeaderField: "Range")
            if let ua { req.setValue(ua, forHTTPHeaderField: "User-Agent") }
            req.timeoutInterval = 60
            var attempt = 0
            var data = Data()
            var resp: URLResponse?
            while true {
                do { (data, resp) = try await HTTP.session.data(for: req); break }
                catch { attempt += 1; if attempt >= 3 { throw error }; try await Task.sleep(nanoseconds: 1_000_000_000) }
            }
            let http = resp as? HTTPURLResponse
            guard let code = http?.statusCode, code == 200 || code == 206 else {
                throw ReTubeError.message("Download refused (HTTP \(http?.statusCode ?? 0))")
            }
            if total == nil {
                if let cr = http?.value(forHTTPHeaderField: "Content-Range"), let slash = cr.lastIndex(of: "/") {
                    total = Int64(cr[cr.index(after: slash)...])
                }
                if code == 200 { total = Int64(data.count) }
            }
            try handle.write(contentsOf: data)
            offset += Int64(data.count)
            if data.isEmpty { break }
            let frac = total.map { Double(offset) / Double(max($0, 1)) } ?? 0
            update(id) { $0.progress = weight.0 + weight.1 * min(frac, 1); $0.bytes = offset }
            if code == 200 { break }
        }
    }

    private static func merge(video: URL, audio: URL, to out: URL) async throws {
        try? FileManager.default.removeItem(at: out)
        let vAsset = AVURLAsset(url: video), aAsset = AVURLAsset(url: audio)
        guard let vt = try await vAsset.loadTracks(withMediaType: .video).first,
              let at = try await aAsset.loadTracks(withMediaType: .audio).first else {
            throw ReTubeError.message("Merge failed: missing tracks")
        }
        let comp = AVMutableComposition()
        let dur = CMTimeMinimum(try await vAsset.load(.duration), try await aAsset.load(.duration))
        let range = CMTimeRange(start: .zero, duration: dur)
        try comp.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid)?.insertTimeRange(range, of: vt, at: .zero)
        try comp.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)?.insertTimeRange(range, of: at, at: .zero)
        guard let export = AVAssetExportSession(asset: comp, presetName: AVAssetExportPresetPassthrough) else {
            throw ReTubeError.message("Merge failed: exporter unavailable")
        }
        export.outputURL = out
        export.outputFileType = .mp4
        await export.export()
        if export.status != .completed {
            throw ReTubeError.message("Merge failed: \(export.error?.localizedDescription ?? "unknown")")
        }
    }

    private static func safeName(_ s: String) -> String {
        let bad = CharacterSet(charactersIn: "/\\?%*|\"<>:#&'")
        let cleaned = s.components(separatedBy: bad).joined(separator: " ")
        return String(cleaned.prefix(120)).trimmingCharacters(in: .whitespaces)
    }
}
