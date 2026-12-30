import SwiftUI
import AVKit

struct PlayerSurface: UIViewControllerRepresentable {
    let model: PlayerModel
    let autoPiP: Bool

    func makeCoordinator() -> Coordinator { Coordinator(model: model) }

    func makeUIViewController(context: Context) -> AVPlayerViewController {
        // Fresh controller each time, sharing the one AVPlayer — so the player view can
        // move between the inline and fullscreen layouts without reparent conflicts.
        let vc = AVPlayerViewController()
        vc.player = model.player
        vc.delegate = model
        vc.allowsPictureInPicturePlayback = true
        vc.canStartPictureInPictureAutomaticallyFromInline = autoPiP
        vc.updatesNowPlayingInfoCenter = false
        vc.entersFullScreenWhenPlaybackBegins = false
        vc.exitsFullScreenWhenPlaybackEnds = true
        vc.speeds = PlayerModel.speeds.map { AVPlaybackSpeed(rate: Float($0), localizedName: speedLabel($0)) }
        // AVKit's own expand button opens a separate player that never rotates by itself.
        // Hide it where possible; PlayerModel redirects it to our fullscreen otherwise.
        if vc.responds(to: NSSelectorFromString("setAllowsEnteringFullScreen:")) {
            vc.setValue(false, forKey: "allowsEnteringFullScreen")
        }
        // A non-consuming tap lets us reveal our skip buttons in step with the
        // system controls without swallowing taps meant for AVKit.
        let tap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleTap))
        tap.delegate = context.coordinator
        tap.cancelsTouchesInView = false
        vc.view.addGestureRecognizer(tap)
        model.controller = vc
        return vc
    }

    func updateUIViewController(_ vc: AVPlayerViewController, context: Context) {
        vc.canStartPictureInPictureAutomaticallyFromInline = autoPiP
        if vc.player == nil && UIApplication.shared.applicationState != .background { vc.player = model.player }
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        let model: PlayerModel
        init(model: PlayerModel) { self.model = model }
        @objc func handleTap() { MainActor.assumeIsolated { model.toggleSkipControls() } }
        func gestureRecognizer(_ g: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }
    }
}

/// Rewinds or fast-forwards for as long as it's held down.
struct HoldToScanButton: View {
    @Environment(PlayerModel.self) private var player
    let forward: Bool
    // Resets itself on release and also if the system cancels the touch, so winding can't get stuck on.
    @GestureState private var held = false

    var body: some View {
        Image(systemName: forward ? "forward.fill" : "backward.fill")
            .font(.title3.weight(.semibold))
            .foregroundStyle(.white)
            .frame(width: 44, height: 44)
            .background(held ? Color.red.opacity(0.8) : Color.black.opacity(0.4), in: Circle())
            .contentShape(Circle())
            .gesture(DragGesture(minimumDistance: 0).updating($held) { _, state, _ in state = true })
            .onChange(of: held) { _, down in
                if down { player.beginScan(forward: forward) } else { player.endScan() }
            }
            .onDisappear { if held { player.endScan() } }
            .accessibilityLabel(forward ? "Fast forward" : "Rewind")
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { player.seek(by: forward ? 10 : -10) }
    }
}

func speedLabel(_ s: Double) -> String {
    s == floor(s) ? "\(Int(s))×" : "\(s)×".replacingOccurrences(of: "0.", with: ".")
}

struct VideoView: View {
    @Environment(PlayerModel.self) private var player
    @Environment(AppStore.self) private var store
    @Environment(DownloadManager.self) private var downloads
    @Environment(GoogleAccount.self) private var account
    @Environment(\.dismiss) private var dismiss
    @State private var showDescription = false
    @State private var path = NavigationPath()

    private var fullScreen: Bool { player.isFullScreen }

    var body: some View {
        // A ZStack rather than a Group, so onDisappear belongs to the whole screen and
        // can't fire (and undo the rotation) when the two layouts swap.
        ZStack {
            if fullScreen {
                sidewaysPlayer
            } else {
                NavigationStack(path: $path) {
                    VStack(spacing: 0) {
                        playerPane.aspectRatio(16 / 9, contentMode: .fit)
                        ScrollView {
                            VStack(alignment: .leading, spacing: 14) {
                                if let err = player.error { errorBox(err) }
                                if let v = player.current {
                                    header(v)
                                    transport(v)
                                    actions(v)
                                    if !player.segments.isEmpty { sponsorList }
                                    if let d = player.info?.description, !d.isEmpty { description(d) }
                                    if !player.queue.isEmpty { upNext }
                                }
                            }
                            .padding()
                        }
                    }
                    .oledBackground()
                    .toolbar {
                        ToolbarItem(placement: .topBarLeading) {
                            Button { dismiss() } label: { Image(systemName: "chevron.down") }
                        }
                        ToolbarItem(placement: .topBarTrailing) {
                            Button { player.close() } label: { Image(systemName: "xmark") }
                        }
                    }
                    .navigationBarTitleDisplayMode(.inline)
                    .withDestinations()
                }
            }
        }
        .statusBar(hidden: fullScreen)
        .persistentSystemOverlays(fullScreen ? .hidden : .automatic)
        .animation(.easeInOut, value: player.toast)
        .animation(.easeInOut, value: player.showSkipControls)
        .onChange(of: player.current?.id) { path = NavigationPath() }
        .onDisappear {
            if fullScreen { player.setFullScreen(false) }
        }
    }

    /// Fills the screen in landscape. If the system hasn't rotated the window (it can refuse),
    /// the space is still taller than wide, so the player itself is turned a quarter turn.
    private var sidewaysPlayer: some View {
        GeometryReader { geo in
            let w = geo.size.width, h = geo.size.height
            let turn = h > w
            playerPane
                .frame(width: turn ? h : w, height: turn ? w : h)
                .rotationEffect(.degrees(turn ? 90 : 0))
                .position(x: w / 2, y: h / 2)
        }
        .background(Color.black)
        .ignoresSafeArea()
    }

    private var playerPane: some View {
        ZStack {
            Color.black
            PlayerSurface(model: player, autoPiP: store.settings.autoPiP)
            if player.loading && player.error == nil {
                ProgressView().tint(.white).controlSize(.large)
            }
            if let toast = player.toast {
                VStack {
                    Spacer()
                    Text(toast).font(.footnote.weight(.semibold))
                        .padding(.horizontal, 12).padding(.vertical, 7)
                        .background(.ultraThinMaterial, in: Capsule())
                        .padding(.bottom, 48)
                }
                .transition(.opacity)
                .allowsHitTesting(false)
            }
            // On-video controls to jump between videos — shown only while the
            // player controls are up (tap the video), then auto-hidden.
            if player.showSkipControls {
                // Hold-to-wind buttons sit just above them.
                HStack {
                    VStack(spacing: 8) {
                        HoldToScanButton(forward: false)
                        Button { player.playPrevious() } label: { skipOverlay("backward.end.fill") }
                            .opacity(player.canGoBack ? 1 : 0).disabled(!player.canGoBack)
                        Color.clear.frame(width: 44, height: 44).allowsHitTesting(false)
                    }
                    Spacer()
                    VStack(spacing: 8) {
                        HoldToScanButton(forward: true)
                        Button { player.playNext() } label: { skipOverlay("forward.end.fill") }
                            .opacity(player.canGoNext ? 1 : 0).disabled(!player.canGoNext)
                        Color.clear.frame(width: 44, height: 44).allowsHitTesting(false)
                    }
                }
                .padding(.horizontal, 10)
                .transition(.opacity)
            }
            if let t = player.scanTime {
                Label(formatDuration(t), systemImage: player.scanForward ? "forward.fill" : "backward.fill")
                    .font(.title3.weight(.semibold).monospacedDigit())
                    .foregroundStyle(.white)
                    .padding(.horizontal, 16).padding(.vertical, 10)
                    .background(.black.opacity(0.7), in: Capsule())
                    .allowsHitTesting(false)
            }
            // Enter-fullscreen control on the video, shown along with the other controls.
            if !fullScreen && player.showSkipControls {
                Button { player.setFullScreen(true) } label: { skipOverlay("arrow.up.left.and.arrow.down.right") }
                    .accessibilityLabel("Fullscreen")
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
                    .padding(.trailing, 10).padding(.bottom, 44)
                    .transition(.opacity)
            }
            // Exit-fullscreen control, kept available while rotated.
            if fullScreen {
                VStack {
                    HStack {
                        Spacer()
                        Button { player.setFullScreen(false) } label: {
                            Image(systemName: "arrow.down.right.and.arrow.up.left")
                                .font(.callout.weight(.semibold))
                                .foregroundStyle(.white)
                                .frame(width: 40, height: 40)
                                .background(.black.opacity(0.45), in: Circle())
                        }
                    }
                    Spacer()
                }
                .padding(10)
            }
        }
    }

    private func errorBox(_ err: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("Playback problem", systemImage: "exclamationmark.triangle.fill").font(.headline).foregroundStyle(.orange)
            Text(err).font(.caption.monospaced()).textSelection(.enabled)
            HStack {
                Button("Try again") { if let v = player.current { let q = player.queue; player.current = nil; player.play(v, queue: q) } }
                    .buttonStyle(.borderedProminent)
                Button("Copy error") { UIPasteboard.general.string = err }.buttonStyle(.bordered)
            }
        }
        .padding()
        .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 12))
    }

    private func header(_ v: VideoItem) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(v.title.isEmpty ? (player.info?.title ?? "Loading…") : v.title).font(.headline)
            HStack(spacing: 12) {
                if let views = player.info?.viewCount ?? player.votes?.viewCount { Text(formatViews(views)) }
                if let src = player.info?.source { Text("via \(src)").foregroundStyle(.tertiary) }
                if player.localFile != nil { Label("Offline", systemImage: "arrow.down.circle.fill") }
            }
            .font(.caption).foregroundStyle(.secondary)

            if let cid = v.channelId ?? player.info?.channelId {
                let ch = store.subscriptions.first { $0.id == cid } ?? Channel(id: cid, name: v.author.isEmpty ? (player.info?.author ?? "") : v.author)
                HStack {
                    NavigationLink(value: ch) {
                        HStack(spacing: 10) {
                            Avatar(url: ch.avatarURL, name: ch.name, size: 34)
                            Text(ch.name).font(.subheadline.weight(.semibold)).lineLimit(1)
                        }
                    }
                    .buttonStyle(.plain)
                    Spacer()
                    SubscribeButton(channel: ch)
                }
            }
        }
    }

    private func skipOverlay(_ icon: String) -> some View {
        Image(systemName: icon)
            .font(.title3.weight(.semibold))
            .foregroundStyle(.white)
            .frame(width: 44, height: 44)
            .background(.black.opacity(0.4), in: Circle())
    }

    private func transport(_ v: VideoItem) -> some View {
        HStack {
            Button { player.setFullScreen(true) } label: {
                pill("Fullscreen", "arrow.up.left.and.arrow.down.right")
            }
            Spacer()
        }
        .buttonStyle(.plain)
    }

    private func actions(_ v: VideoItem) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                likePill(v)
                Menu {
                    ForEach(PlayerModel.speeds, id: \.self) { s in
                        Button { player.setSpeed(s) } label: {
                            if s == player.speed { Label(speedLabel(s), systemImage: "checkmark") } else { Text(speedLabel(s)) }
                        }
                    }
                } label: { pill(speedLabel(player.speed), "gauge.with.dots.needle.33percent") }

                if player.localFile == nil {
                    Menu {
                        ForEach(player.qualityOptions) { q in
                            Button { player.setQuality(q) } label: {
                                if q == player.quality { Label(q.label, systemImage: "checkmark") } else { Text(q.label) }
                            }
                        }
                    } label: { pill(player.quality.label, "slider.horizontal.3") }

                    Menu {
                        ForEach([QualityChoice.p1080, .p720, .p480, .p360], id: \.self) { q in
                            Button("Video \(q.label)") { DownloadManager.shared.enqueue(v, kind: .video, quality: q); player.showToast("Download started") }
                        }
                        Button("Audio only") { DownloadManager.shared.enqueue(v, kind: .audio, quality: .auto); player.showToast("Download started") }
                    } label: { pill(downloads.isDownloaded(v.id) != nil ? "Saved" : "Download", "arrow.down.circle") }
                }

                Button { store.toggleWatchLater(v) } label: {
                    pill("Later", store.watchLater.contains { $0.id == v.id } ? "clock.fill" : "clock")
                }
                ShareLink(item: v.watchURL) { pill("Share", "square.and.arrow.up") }
                Button {
                    UIPasteboard.general.url = URL(string: "https://youtu.be/\(v.id)?t=\(Int(player.currentTime))")
                    player.showToast("Link at \(formatDuration(player.currentTime)) copied")
                } label: { pill("Copy @time", "link") }
            }
            .buttonStyle(.plain)
        }
    }

    @ViewBuilder
    private func likePill(_ v: VideoItem) -> some View {
        let likes = player.votes?.likes.map(formatCount) ?? "Like"
        let dislikes = player.votes?.dislikes.map(formatCount)
        HStack(spacing: 0) {
            Button {
                guard account.isSignedIn else { player.showToast("Sign in to Google in Settings to like"); return }
                let new = player.myRating == "like" ? "none" : "like"
                Task {
                    do { try await account.rate(videoId: v.id, rating: new); player.myRating = new }
                    catch { player.showToast(error.localizedDescription) }
                }
            } label: {
                Label(likes, systemImage: player.myRating == "like" ? "hand.thumbsup.fill" : "hand.thumbsup")
                    .padding(.leading, 12).padding(.trailing, 8)
            }
            if store.settings.showDislikes, let dislikes {
                Divider().frame(height: 18)
                Label(dislikes, systemImage: "hand.thumbsdown")
                    .padding(.leading, 8).padding(.trailing, 12)
            }
        }
        .font(.footnote.weight(.medium))
        .frame(height: 34)
        .background(Color.secondary.opacity(0.15), in: Capsule())
    }

    private func pill(_ text: String, _ icon: String) -> some View {
        Label(text, systemImage: icon)
            .font(.footnote.weight(.medium))
            .padding(.horizontal, 12).frame(height: 34)
            .background(Color.secondary.opacity(0.15), in: Capsule())
    }

    private var sponsorList: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("SponsorBlock — skipping \(player.segments.count) segment\(player.segments.count == 1 ? "" : "s")", systemImage: "forward.end.alt")
                .font(.subheadline.weight(.semibold))
            if player.duration > 0 {
                GeometryReader { g in
                    ZStack(alignment: .leading) {
                        Capsule().fill(Color.secondary.opacity(0.2))
                        ForEach(player.segments, id: \.self) { s in
                            Rectangle().fill(Color.green)
                                .frame(width: max(2, g.size.width * (s.end - s.start) / player.duration))
                                .offset(x: g.size.width * s.start / player.duration)
                        }
                        Rectangle().fill(Color.red).frame(width: 2).offset(x: g.size.width * min(player.progressFraction, 1))
                    }
                }
                .frame(height: 6).clipShape(Capsule())
            }
            ForEach(player.segments, id: \.self) { s in
                Button { player.seek(to: s.start) } label: {
                    HStack {
                        Text(SponsorBlock.name(for: s.category))
                        Spacer()
                        Text("\(formatDuration(s.start)) – \(formatDuration(s.end))").monospacedDigit()
                    }
                    .font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .padding(12)
        .background(Color.green.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
    }

    private func description(_ d: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(LocalizedStringKey(d))   // makes links tappable
                .font(.footnote)
                .lineLimit(showDescription ? nil : 4)
                .textSelection(.enabled)
            Button(showDescription ? "Show less" : "Show more") { withAnimation { showDescription.toggle() } }
                .font(.footnote.weight(.semibold))
        }
        .padding(12)
        .background(Color.secondary.opacity(0.1), in: RoundedRectangle(cornerRadius: 12))
    }

    private var upNext: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Up next").font(.headline)
                Spacer()
                Button { player.playNext() } label: { Label("Play next", systemImage: "forward.fill") }.font(.footnote)
            }
            ForEach(player.queue.prefix(20)) { v in VideoRow(video: v, queue: player.queue) }
        }
    }
}

struct SubscribeButton: View {
    let channel: Channel
    @Environment(AppStore.self) private var store
    @Environment(GoogleAccount.self) private var account

    var body: some View {
        let subbed = store.isSubscribed(channel.id)
        Button {
            Self.toggle(channel, store: store, account: account)
        } label: {
            Text(subbed ? "Subscribed" : "Subscribe")
                .font(.footnote.weight(.semibold))
                .padding(.horizontal, 14).frame(height: 32)
                .background(subbed ? Color.secondary.opacity(0.2) : Color.primary, in: Capsule())
                .foregroundStyle(subbed ? Color.primary : Color(uiColor: .systemBackground))
        }
        .buttonStyle(.plain)
    }

    @MainActor
    static func toggle(_ c: Channel, store: AppStore, account: GoogleAccount) {
        let subbing = !store.isSubscribed(c.id)
        if subbing { store.subscribe(c) } else { store.unsubscribe(c.id) }
        guard account.isSignedIn, store.settings.syncToAccount else { return }
        Task {
            do {
                if subbing { try await account.subscribe(channelId: c.id) } else { try await account.unsubscribe(channelId: c.id) }
            } catch {
                PlayerModel.shared.showToast("Saved locally — Google sync failed: \(error.localizedDescription)")
            }
        }
    }
}
