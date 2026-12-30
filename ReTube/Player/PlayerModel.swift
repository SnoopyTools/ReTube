import Foundation
import AVFoundation
import AVKit
import MediaPlayer
import Network
import Observation
import UIKit

@MainActor
@Observable
final class PlayerModel: NSObject {
    static let shared = PlayerModel()

    let player = AVPlayer()

    var current: VideoItem?
    var info: StreamInfo?
    var localFile: URL?
    var loading = false
    var error: String?
    var isPresented = false
    var isPlaying = false
    var pipActive = false

    var queue: [VideoItem] = []
    var backStack: [BackEntry] = []
    var segments: [SponsorSegment] = []
    var votes: VoteInfo?
    var myRating: String?
    var toast: String?
    /// Whether the on-video prev/next buttons are shown — toggled by tapping the
    /// video, like the system skip controls, and auto-hidden after a few seconds.
    var showSkipControls = false
    /// Where a held rewind/fast-forward button has got to, or nil when neither is held.
    var scanTime: Double?
    var scanForward = true
    /// The landscape, screen-filling layout of the player.
    var isFullScreen = false

    struct BackEntry { let video: VideoItem; let queue: [VideoItem] }

    /// Can we jump to a previously watched video / the next queued one?
    var canGoBack: Bool { !backStack.isEmpty }
    var canGoNext: Bool { !queue.isEmpty }

    var speed: Double = 1.0
    var quality: QualityChoice = .auto
    var currentTime: Double = 0
    var duration: Double = 0

    static let speeds: [Double] = [0.25, 0.5, 0.75, 1, 1.25, 1.5, 1.75, 2, 2.5, 3, 4]

    @ObservationIgnored weak var controller: AVPlayerViewController?
    @ObservationIgnored private var timeObserver: Any?
    @ObservationIgnored private var statusObs: NSKeyValueObservation?
    @ObservationIgnored private var itemStatusObs: NSKeyValueObservation?
    @ObservationIgnored private var lastProgressSave = Date.distantPast
    @ObservationIgnored private var lastSkipped: SponsorSegment?
    @ObservationIgnored private var loadToken = UUID()
    @ObservationIgnored private var triedSources = Set<String>()
    @ObservationIgnored private var failures: [String] = []
    @ObservationIgnored private var toastTask: Task<Void, Never>?
    @ObservationIgnored private let pathMonitor = NWPathMonitor()
    @ObservationIgnored private var onCellular = false

    private var store: AppStore { AppStore.shared }

    override init() {
        super.init()
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
        player.allowsExternalPlayback = true
        player.automaticallyWaitsToMinimizeStalling = true

        timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(seconds: 0.5, preferredTimescale: 600), queue: .main) { [weak self] t in
            MainActor.assumeIsolated { self?.tick(t.seconds) }
        }
        statusObs = player.observe(\.timeControlStatus, options: [.new]) { [weak self] p, _ in
            let playing = p.timeControlStatus != .paused
            Task { @MainActor in
                guard let self else { return }
                self.isPlaying = playing
                self.updateNowPlaying()
            }
        }
        let nc = NotificationCenter.default
        nc.addObserver(self, selector: #selector(didEnd(_:)), name: AVPlayerItem.didPlayToEndTimeNotification, object: nil)
        nc.addObserver(self, selector: #selector(didEnterBackground), name: UIApplication.didEnterBackgroundNotification, object: nil)
        nc.addObserver(self, selector: #selector(willEnterForeground), name: UIApplication.willEnterForegroundNotification, object: nil)

        pathMonitor.pathUpdateHandler = { [weak self] path in
            let cell = path.usesInterfaceType(.cellular) && !path.usesInterfaceType(.wifi)
            Task { @MainActor in self?.onCellular = cell }
        }
        pathMonitor.start(queue: DispatchQueue(label: "retube.path"))
        setupRemoteCommands()
        speed = store.settings.defaultSpeed
    }

    var preferredQuality: QualityChoice {
        onCellular ? store.settings.cellularQuality : store.settings.wifiQuality
    }

    var progressFraction: Double { duration > 0 ? currentTime / duration : 0 }

    // MARK: Loading

    func play(_ video: VideoItem, queue: [VideoItem] = [], recordBack: Bool = true) {
        if current?.id == video.id, localFile == nil, player.currentItem != nil {
            isPresented = true
            return
        }
        // Remember what we're leaving so "Previous" can return to it.
        if recordBack, let cur = current, cur.id != video.id {
            backStack.append(BackEntry(video: cur, queue: self.queue))
            if backStack.count > 50 { backStack.removeFirst(backStack.count - 50) }
        }
        saveProgress(force: true)
        current = video
        self.queue = queue.filter { $0.id != video.id }
        info = nil; localFile = nil; error = nil
        segments = []; votes = nil; myRating = nil; lastSkipped = nil
        currentTime = 0; duration = 0
        cancelScan()
        showSkipControls = false; skipControlsTask?.cancel()
        triedSources = []; failures = []
        quality = preferredQuality
        loading = true
        isPresented = true
        player.replaceCurrentItem(with: nil)
        let token = UUID(); loadToken = token
        let s = store.settings

        Task {
            do {
                let info = try await StreamResolver.resolve(videoId: video.id, purpose: .playback, invidiousInstance: s.invidiousInstance)
                guard token == loadToken else { return }
                self.info = info
                triedSources.insert(info.source)
                // Fill in details the list didn't have.
                var v = video
                if v.title.isEmpty { v.title = info.title }
                if v.author.isEmpty { v.author = info.author }
                if v.channelId == nil { v.channelId = info.channelId }
                if v.durationText == nil, let l = info.lengthSeconds { v.durationText = formatDuration(l) }
                self.current = v
                if let l = info.lengthSeconds { duration = l }
                try await startItem(info: info, at: resumePoint(for: v.id))
                store.recordWatch(v)
            } catch {
                guard token == loadToken else { return }
                self.error = error.localizedDescription
                loading = false
            }
        }
        Task {
            async let segs = s.sponsorBlock ? SponsorBlock.segments(videoId: video.id, categories: s.sponsorCategories) : []
            async let v = s.showDislikes ? ReturnDislike.votes(videoId: video.id) : nil
            let (sg, vt) = await (segs, v)
            guard token == loadToken else { return }
            segments = sg; votes = vt
        }
        if self.queue.isEmpty {
            // Nothing queued from a list: use YouTube's related videos as Up next.
            Task {
                let rel = (try? await InnerTube.related(videoId: video.id)) ?? []
                guard token == loadToken, self.queue.isEmpty else { return }
                let st = store
                self.queue = Array(rel.filter { v in
                    !st.hiddenVideos.contains(v.id) && !(st.settings.hideShorts && v.isShort)
                        && !(v.channelId.map { st.hiddenChannels.contains($0) } ?? false)
                }.prefix(20))
            }
        }
        if GoogleAccount.shared.isSignedIn {
            Task {
                let r = await GoogleAccount.shared.rating(videoId: video.id)
                if token == loadToken { myRating = r }
            }
        }
    }

    func playLocal(_ d: DownloadItem) {
        guard let url = d.fileURL else { return }
        cancelScan()
        saveProgress(force: true)
        let v = VideoItem(id: d.videoId, title: d.title, author: d.author, channelId: d.channelId)
        current = v; info = nil; localFile = url; error = nil; queue = []
        segments = []; votes = nil; lastSkipped = nil
        isPresented = true
        loadToken = UUID()
        let item = AVPlayerItem(url: url)
        item.audioTimePitchAlgorithm = .timeDomain
        player.replaceCurrentItem(with: item)
        let start = resumePoint(for: d.videoId)
        if start > 0 { player.seek(to: CMTime(seconds: start, preferredTimescale: 600)) }
        startPlayback()
        if store.settings.sponsorBlock {
            let token = loadToken, cats = store.settings.sponsorCategories
            Task {
                let s = await SponsorBlock.segments(videoId: d.videoId, categories: cats)
                if token == loadToken { segments = s }
            }
        }
    }

    private func resumePoint(for id: String) -> Double {
        guard store.settings.resumePlayback, let t = store.progress[id], t > 10 else { return 0 }
        if duration > 0 && t > duration - 15 { return 0 }
        return t
    }

    private func startItem(info: StreamInfo, at start: Double) async throws {
        let item = try await makeItem(info: info, quality: quality)
        guard info.videoId == current?.id else { return }
        observe(item)
        player.replaceCurrentItem(with: item)
        if start > 0 { await player.seek(to: CMTime(seconds: start, preferredTimescale: 600)) }
        loading = false
        startPlayback()
    }

    private func startPlayback() {
        player.defaultRate = Float(speed)
        player.play()
        player.rate = Float(speed)
        updateNowPlaying(reloadArtwork: true)
    }

    private func assetOptions(_ info: StreamInfo) -> [String: Any] {
        guard let ua = info.userAgent else { return [:] }
        return ["AVURLAssetHTTPHeaderFieldsKey": ["User-Agent": ua]]
    }

    private func makeItem(info: StreamInfo, quality: QualityChoice) async throws -> AVPlayerItem {
        let opts = assetOptions(info)
        let item: AVPlayerItem
        if let hls = info.hlsURL {
            item = AVPlayerItem(asset: AVURLAsset(url: hls, options: opts))
            if quality != .auto {
                let h = Double(quality.maxHeight)
                item.preferredMaximumResolution = CGSize(width: h * 16 / 9, height: h)
            }
        } else {
            let maxH = quality.maxHeight
            let muxed = info.bestMuxed(maxHeight: maxH)
            let video = info.bestAVCVideo(maxHeight: maxH)
            let audio = info.bestAACAudio
            if let video, let audio, (video.height ?? 0) > (muxed?.height ?? 0) {
                // Combine separate video + audio streams (needed above 360p).
                let vAsset = AVURLAsset(url: video.url, options: opts)
                let aAsset = AVURLAsset(url: audio.url, options: opts)
                let comp = AVMutableComposition()
                guard let vTrack = try await vAsset.loadTracks(withMediaType: .video).first,
                      let aTrack = try await aAsset.loadTracks(withMediaType: .audio).first else {
                    throw ReTubeError.message("Stream had no tracks")
                }
                let dur = try await vAsset.load(.duration)
                let aDur = try await aAsset.load(.duration)
                let range = CMTimeRange(start: .zero, duration: CMTimeMinimum(dur, aDur))
                try comp.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid)?
                    .insertTimeRange(range, of: vTrack, at: .zero)
                try comp.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)?
                    .insertTimeRange(range, of: aTrack, at: .zero)
                item = AVPlayerItem(asset: comp)
            } else if let muxed {
                item = AVPlayerItem(asset: AVURLAsset(url: muxed.url, options: opts))
            } else if let audio {
                item = AVPlayerItem(asset: AVURLAsset(url: audio.url, options: opts))
            } else {
                throw ReTubeError.message("No stream this iPhone can play (\(info.source))")
            }
        }
        item.audioTimePitchAlgorithm = .timeDomain
        return item
    }

    private func observe(_ item: AVPlayerItem) {
        itemStatusObs = item.observe(\.status, options: [.new]) { [weak self] it, _ in
            guard it.status == .failed else { return }
            let msg = it.error?.localizedDescription ?? "Playback failed"
            Task { @MainActor in self?.itemFailed(msg) }
        }
    }

    private func itemFailed(_ msg: String) {
        guard current != nil, localFile == nil, let failed = info else { error = msg; loading = false; return }
        // YouTube refused this source's streams — move on to the next one.
        failures.append("\(failed.source): \(msg)")
        let t = currentTime, token = loadToken, id = failed.videoId
        let skip = triedSources, inst = store.settings.invidiousInstance
        loading = true
        Task {
            do {
                let next = try await StreamResolver.resolve(videoId: id, purpose: .playback, invidiousInstance: inst, skipping: skip)
                guard token == loadToken else { return }
                triedSources.insert(next.source)
                info = next
                try await startItem(info: next, at: t)
            } catch {
                guard token == loadToken else { return }
                self.error = (failures + [error.localizedDescription]).joined(separator: "\n")
                loading = false
            }
        }
    }

    // MARK: Controls

    func togglePlay() {
        if player.timeControlStatus == .paused { player.play(); player.rate = Float(speed) } else { player.pause() }
    }

    func seek(by delta: Double) {
        let t = max(0, player.currentTime().seconds + delta)
        player.seek(to: CMTime(seconds: t, preferredTimescale: 600)) { [weak self] _ in
            Task { @MainActor in self?.updateNowPlaying() }
        }
    }

    func seek(to t: Double) {
        player.seek(to: CMTime(seconds: t, preferredTimescale: 600)) { [weak self] _ in
            Task { @MainActor in self?.updateNowPlaying() }
        }
    }

    @ObservationIgnored private var scanTask: Task<Void, Never>?
    @ObservationIgnored private var scanWasPlaying = false
    @ObservationIgnored private var scanSeeking = false

    /// Start winding through the video. Keeps going, faster the longer it's held, until endScan().
    func beginScan(forward: Bool) {
        guard scanTime == nil, player.currentItem != nil else { return }
        let now = player.currentTime().seconds
        guard now.isFinite else { return }
        skipControlsTask?.cancel()          // keep the buttons up while one is held
        scanWasPlaying = player.timeControlStatus != .paused
        scanForward = forward
        scanTime = now
        scanSeeking = false
        player.pause()
        scanTask = Task { [weak self] in
            var held = 0.0
            while !Task.isCancelled {
                guard let self, let at = self.scanTime else { return }
                let timesSpeed = held < 2 ? 10.0 : held < 5 ? 20.0 : 40.0
                var t = max(0, at + (forward ? 1 : -1) * timesSpeed * 0.25)
                if self.duration > 0 { t = min(t, max(0, self.duration - 1)) }
                self.scanTime = t
                self.showScanFrame(at: t)
                try? await Task.sleep(nanoseconds: 250_000_000)
                held += 0.25
            }
        }
    }

    /// Show the picture near `t`. Skipped while the last one is still loading, so seeks don't pile up.
    private func showScanFrame(at t: Double) {
        guard !scanSeeking else { return }
        scanSeeking = true
        let slack = CMTime(seconds: 1.5, preferredTimescale: 600)
        player.seek(to: CMTime(seconds: t, preferredTimescale: 600), toleranceBefore: slack, toleranceAfter: slack) { [weak self] _ in
            Task { @MainActor in self?.scanSeeking = false }
        }
    }

    /// The button was let go: settle on the exact spot and carry on as before.
    func endScan() {
        guard let t = scanTime else { return }
        cancelScan()
        currentTime = t
        seek(to: t)
        if scanWasPlaying { player.play(); player.rate = Float(speed) }
        scheduleSkipControlsHide()
    }

    private func cancelScan() {
        scanTask?.cancel()
        scanTask = nil
        scanTime = nil
    }

    func setSpeed(_ s: Double) {
        speed = s
        player.defaultRate = Float(s)
        if player.timeControlStatus != .paused { player.rate = Float(s) }
        if store.settings.rememberSpeed { store.settings.defaultSpeed = s }
        updateNowPlaying()
    }

    func setQuality(_ q: QualityChoice) {
        quality = q
        guard let info, let item = player.currentItem else { return }
        if info.hlsURL != nil {
            let h = Double(q.maxHeight)
            item.preferredMaximumResolution = q == .auto ? .zero : CGSize(width: h * 16 / 9, height: h)
        } else {
            let t = player.currentTime().seconds
            loading = true
            Task {
                do { try await startItem(info: info, at: t) }
                catch { self.error = error.localizedDescription; loading = false }
            }
        }
    }

    var qualityOptions: [QualityChoice] {
        guard let info else { return [] }
        if info.hlsURL != nil { return QualityChoice.allCases }
        let hs = Set(info.availableHeights)
        return [.auto] + QualityChoice.allCases.filter { $0 != .auto && hs.contains($0.rawValue) }
    }

    func playNext() {
        guard let next = queue.first else { return }
        play(next, queue: Array(queue.dropFirst()))
    }

    /// Jump back to the video we were watching before this one.
    func playPrevious() {
        guard let entry = backStack.popLast() else { return }
        play(entry.video, queue: entry.queue, recordBack: false)
    }

    @ObservationIgnored private var skipControlsTask: Task<Void, Never>?

    /// Reveal/hide the on-video skip buttons (called when the video is tapped).
    func toggleSkipControls() {
        showSkipControls.toggle()
        scheduleSkipControlsHide()
    }

    private func scheduleSkipControlsHide() {
        skipControlsTask?.cancel()
        if showSkipControls {
            skipControlsTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: 3_500_000_000)
                if !Task.isCancelled { self?.showSkipControls = false }
            }
        }
    }

    private func activeWindowScene() -> UIWindowScene? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        return scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
    }

    func setFullScreen(_ on: Bool) {
        guard isFullScreen != on else { return }
        isFullScreen = on
        setOrientation(allow: on ? .landscape : .allButUpsideDown, rotateTo: on ? .landscapeRight : .portrait)
    }

    /// Allow a set of orientations from now on, and optionally rotate there right now.
    /// Forcing a rotation only works when the permitted set is narrowed (e.g. .landscape).
    func setOrientation(allow mask: UIInterfaceOrientationMask, rotateTo request: UIInterfaceOrientationMask?) {
        AppDelegate.orientationMask = mask
        guard let scene = activeWindowScene() else { return }
        scene.windows.first?.rootViewController?.setNeedsUpdateOfSupportedInterfaceOrientations()
        if let request {
            scene.requestGeometryUpdate(.iOS(interfaceOrientations: request)) { _ in }
        }
    }

    func close() {
        cancelScan()
        saveProgress(force: true)
        loadToken = UUID()
        player.pause()
        player.replaceCurrentItem(with: nil)
        current = nil; info = nil; localFile = nil
        queue = []; backStack = []
        isPresented = false
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
    }

    func showToast(_ s: String) {
        toast = s
        toastTask?.cancel()
        toastTask = Task {
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            if !Task.isCancelled { toast = nil }
        }
    }

    // MARK: Tick: SponsorBlock + progress

    private func tick(_ t: Double) {
        guard scanTime == nil else { return }   // don't skip sponsors or save progress mid-wind
        guard t.isFinite else { return }
        currentTime = t
        if let d = player.currentItem?.duration.seconds, d.isFinite, d > 0 { duration = d }
        for seg in segments where t >= seg.start && t < seg.end - 0.3 {
            if seg.end >= duration - 0.5 && duration > 0 {
                // Segment runs to the end: treat like the video ended.
                if lastSkipped != seg { lastSkipped = seg; showToast("Skipped \(SponsorBlock.name(for: seg.category))") }
                player.seek(to: CMTime(seconds: max(0, duration - 0.2), preferredTimescale: 600))
            } else {
                lastSkipped = seg
                player.seek(to: CMTime(seconds: seg.end, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
                showToast("Skipped \(SponsorBlock.name(for: seg.category))")
            }
            break
        }
        saveProgress(force: false)
    }

    private func saveProgress(force: Bool) {
        guard let id = current?.id, store.settings.resumePlayback else { return }
        guard force || Date().timeIntervalSince(lastProgressSave) > 5 else { return }
        lastProgressSave = Date()
        let t = player.currentTime().seconds
        guard t.isFinite, t > 5 else { return }
        if duration > 0 && t > duration - 15 { store.setProgress(id, nil) } else { store.setProgress(id, t) }
    }

    @objc private func didEnd(_ n: Notification) {
        guard (n.object as? AVPlayerItem) === player.currentItem else { return }
        if let id = current?.id { store.setProgress(id, nil) }
        if store.settings.autoplayNext && !queue.isEmpty { playNext() }
    }

    // MARK: Background & PiP

    @objc private func didEnterBackground() {
        guard current != nil, !pipActive else { return }
        if store.settings.backgroundPlay {
            // Detach the video layer so iOS keeps the audio going.
            controller?.player = nil
        } else {
            player.pause()
        }
    }

    @objc private func willEnterForeground() {
        if controller?.player == nil { controller?.player = player }
    }

    // MARK: Now Playing / lock screen

    @ObservationIgnored private var artwork: MPMediaItemArtwork?
    @ObservationIgnored private var artworkFor: String?

    func updateNowPlaying(reloadArtwork: Bool = false) {
        guard let v = current else { return }
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: v.title,
            MPMediaItemPropertyArtist: v.author,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: player.currentTime().seconds.isFinite ? player.currentTime().seconds : 0,
            MPNowPlayingInfoPropertyPlaybackRate: player.timeControlStatus == .paused ? 0.0 : Double(speed),
            MPNowPlayingInfoPropertyDefaultPlaybackRate: Double(speed),
            MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.video.rawValue
        ]
        if duration > 0 { info[MPMediaItemPropertyPlaybackDuration] = duration }
        if let a = artwork, artworkFor == v.id { info[MPMediaItemPropertyArtwork] = a }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info

        if reloadArtwork || artworkFor != v.id, let url = v.hqThumbnailURL {
            artworkFor = v.id
            artwork = nil
            let id = v.id
            Task {
                guard let data = try? await HTTP.data(URLRequest(url: url)), let img = UIImage(data: data) else { return }
                guard current?.id == id else { return }
                artwork = MPMediaItemArtwork(boundsSize: img.size) { _ in img }
                updateNowPlaying()
            }
        }
    }

    private func setupRemoteCommands() {
        let c = MPRemoteCommandCenter.shared()
        c.playCommand.addTarget { [weak self] _ in
            MainActor.assumeIsolated { self?.player.play(); self?.player.rate = Float(self?.speed ?? 1) }
            return .success
        }
        c.pauseCommand.addTarget { [weak self] _ in
            MainActor.assumeIsolated { self?.player.pause() }
            return .success
        }
        c.togglePlayPauseCommand.addTarget { [weak self] _ in
            MainActor.assumeIsolated { self?.togglePlay() }
            return .success
        }
        c.skipForwardCommand.preferredIntervals = [10]
        c.skipForwardCommand.addTarget { [weak self] _ in
            MainActor.assumeIsolated { self?.seek(by: 10) }
            return .success
        }
        c.skipBackwardCommand.preferredIntervals = [10]
        c.skipBackwardCommand.addTarget { [weak self] _ in
            MainActor.assumeIsolated { self?.seek(by: -10) }
            return .success
        }
        c.changePlaybackPositionCommand.addTarget { [weak self] e in
            guard let e = e as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            MainActor.assumeIsolated { self?.seek(to: e.positionTime) }
            return .success
        }
        c.nextTrackCommand.addTarget { [weak self] _ in
            MainActor.assumeIsolated { self?.playNext() }
            return .success
        }
        c.previousTrackCommand.addTarget { [weak self] _ in
            MainActor.assumeIsolated { self?.playPrevious() }
            return .success
        }
    }
}

extension PlayerModel: AVPlayerViewControllerDelegate {
    nonisolated func playerViewControllerDidStartPictureInPicture(_ playerViewController: AVPlayerViewController) {
        MainActor.assumeIsolated { pipActive = true }
    }

    nonisolated func playerViewControllerDidStopPictureInPicture(_ playerViewController: AVPlayerViewController) {
        MainActor.assumeIsolated { pipActive = false }
    }

    nonisolated func playerViewControllerShouldAutomaticallyDismissAtPictureInPictureStart(_ playerViewController: AVPlayerViewController) -> Bool {
        false
    }

    /// AVKit's own expand button was used: swap its fullscreen for ours, which goes landscape.
    nonisolated func playerViewController(_ playerViewController: AVPlayerViewController,
                                          willBeginFullScreenPresentationWithAnimationCoordinator coordinator: UIViewControllerTransitionCoordinator) {
        MainActor.assumeIsolated {
            let wasPlaying = isPlaying
            coordinator.animate(alongsideTransition: nil) { [weak self] context in
                guard !context.isCancelled else { return }
                MainActor.assumeIsolated {
                    playerViewController.dismiss(animated: false) {
                        MainActor.assumeIsolated {
                            self?.setFullScreen(true)
                            if wasPlaying { self?.player.play() }
                        }
                    }
                }
            }
        }
    }

    nonisolated func playerViewController(_ playerViewController: AVPlayerViewController,
                                          restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void) {
        MainActor.assumeIsolated { isPresented = true }
        completionHandler(true)
    }
}
