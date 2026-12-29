import SwiftUI
import UniformTypeIdentifiers

struct SettingsView: View {
    @Environment(AppStore.self) private var store
    @Environment(GoogleAccount.self) private var account
    @State private var showImport = false

    /// e.g. "1.0 (build 11)". CFBundleVersion is set to the CI run number at build time.
    static var appVersion: String {
        let info = Bundle.main.infoDictionary
        let short = info?["CFBundleShortVersionString"] as? String ?? "1.0"
        let build = info?["CFBundleVersion"] as? String ?? "1"
        return "\(short) (build \(build))"
    }

    var body: some View {
        @Bindable var store = store
        Form {
            Section("Playback") {
                Toggle("Background play", isOn: $store.settings.backgroundPlay)
                Toggle("Picture-in-picture when leaving the app", isOn: $store.settings.autoPiP)
                Picker("Quality on Wi-Fi", selection: $store.settings.wifiQuality) {
                    ForEach(QualityChoice.allCases) { Text($0.label).tag($0) }
                }
                Picker("Quality on mobile data", selection: $store.settings.cellularQuality) {
                    ForEach(QualityChoice.allCases) { Text($0.label).tag($0) }
                }
                Picker("Default speed", selection: $store.settings.defaultSpeed) {
                    ForEach(PlayerModel.speeds, id: \.self) { Text(speedLabel($0)).tag($0) }
                }
                Toggle("Remember last speed", isOn: $store.settings.rememberSpeed)
                Toggle("Resume where I left off", isOn: $store.settings.resumePlayback)
                Toggle("Autoplay next video", isOn: $store.settings.autoplayNext)
            }

            Section {
                Toggle("Skip segments automatically", isOn: $store.settings.sponsorBlock)
                if store.settings.sponsorBlock {
                    ForEach(SponsorBlock.allCategories, id: \.id) { cat in
                        Toggle(cat.name, isOn: Binding(
                            get: { store.settings.sponsorCategories.contains(cat.id) },
                            set: { on in
                                store.settings.sponsorCategories.removeAll { $0 == cat.id }
                                if on { store.settings.sponsorCategories.append(cat.id) }
                            }))
                        .font(.subheadline)
                    }
                }
            } header: { Text("SponsorBlock") } footer: { Text("Segments are crowd-sourced at sponsor.ajay.app.") }

            Section("Feed & look") {
                Toggle("Hide Shorts", isOn: $store.settings.hideShorts)
                Toggle("Show dislike counts", isOn: $store.settings.showDislikes)
                Toggle("Pure black theme", isOn: $store.settings.oledBlack)
            }

            Section {
                Picker("Download quality", selection: $store.settings.downloadQuality) {
                    ForEach([QualityChoice.p1080, .p720, .p480, .p360]) { Text($0.label).tag($0) }
                }
            } header: { Text("Downloads") } footer: { Text("1080p is the highest quality iOS can merge without re-encoding.") }

            Section {
                Button { showImport = true } label: { Label("Import subscriptions", systemImage: "square.and.arrow.down") }
                if let url = store.exportBackup() {
                    ShareLink(item: url) { Label("Export backup", systemImage: "square.and.arrow.up") }
                }
            } header: { Text("Subscriptions & backup") } footer: {
                Text("\(store.subscriptions.count) channels. A backup holds subscriptions, history, Watch Later and settings — keep one in Files in case LiveContainer loses ReTube's data.")
            }

            GoogleAccountSection()

            Section {
                TextField("https://invidious.example.com", text: $store.settings.invidiousInstance)
                    .textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL)
            } header: { Text("Fallback stream server (optional)") } footer: {
                Text("If YouTube blocks direct playback, ReTube can fetch streams from an Invidious server. Leave blank to skip.")
            }

            Section("About") {
                LabeledContent("Version", value: Self.appVersion)
                Link("Source on GitHub", destination: URL(string: "https://github.com/SnoopyTools/ReTube")!)
            }
        }
        .oledBackground()
        .navigationTitle("Settings")
        .sheet(isPresented: $showImport) { NavigationStack { ImportView() } }
    }
}

struct GoogleAccountSection: View {
    @Environment(AppStore.self) private var store
    @Environment(GoogleAccount.self) private var account
    @State private var importing = false
    @State private var result: String?
    @State private var showHelp = false

    var body: some View {
        @Bindable var store = store
        Section {
            if account.isSignedIn {
                LabeledContent("Signed in", value: account.accountName ?? "Google account")
                Button {
                    Task {
                        importing = true
                        defer { importing = false }
                        do {
                            let subs = try await account.fetchSubscriptions()
                            let n = store.importChannels(subs)
                            for s in subs { store.updateAvatar(channelId: s.id, url: s.avatarURL) }
                            result = "Imported \(n) new of \(subs.count) subscriptions."
                            Task { await store.refreshFeed() }
                        } catch { result = error.localizedDescription }
                    }
                } label: {
                    HStack { Label("Import my YouTube subscriptions", systemImage: "arrow.down.doc"); if importing { Spacer(); ProgressView() } }
                }
                Toggle("Sync subscribe / unsubscribe to YouTube", isOn: $store.settings.syncToAccount)
                Button("Sign out", role: .destructive) { account.signOut() }
            } else {
                TextField("iOS OAuth client ID", text: $store.settings.googleClientId)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                    .font(.footnote.monospaced())
                Button {
                    Task { await account.signIn() }
                } label: {
                    HStack { Label("Sign in with Google", systemImage: "person.crop.circle.badge.checkmark"); if account.busy { Spacer(); ProgressView() } }
                }
                Button("How do I get a client ID?") { showHelp = true }.font(.footnote)
            }
            if let m = result ?? account.lastMessage { Text(m).font(.footnote).foregroundStyle(.secondary) }
        } header: { Text("Google account (optional)") } footer: {
            Text("Lets ReTube read your real subscriptions, like videos and keep subscribe/unsubscribe in sync. Playback never needs it.")
        }
        .sheet(isPresented: $showHelp) { NavigationStack { ClientIdHelp() } }
    }
}

struct ClientIdHelp: View {
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        List {
            Section {
                step(1, "Open console.cloud.google.com and create a project (any name, e.g. ReTube).")
                step(2, "APIs & Services ▸ Library ▸ search “YouTube Data API v3” ▸ Enable.")
                step(3, "APIs & Services ▸ OAuth consent screen (Google Auth Platform) ▸ External. Fill in the app name and your email. Under Audience, add your own Google address as a test user, then press Publish app so sign-in doesn't expire every 7 days.")
                step(4, "Clients (Credentials) ▸ Create OAuth client ID ▸ Application type: iOS. Bundle ID: com.snoopytools.retube.")
                step(5, "Copy the Client ID (ends in .apps.googleusercontent.com) and paste it into ReTube.")
                step(6, "Tap Sign in with Google. Google will warn the app isn't verified — tap Advanced ▸ Go to ReTube. That's expected for your own project.")
            }
            Section {
                Text("Free daily API quota is about 10,000 units: importing subscriptions costs ~1 per 50 channels, a like or subscribe costs 50.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
        .navigationTitle("Google client ID")
        .toolbar { Button("Done") { dismiss() } }
    }

    private func step(_ n: Int, _ s: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Text("\(n)").font(.footnote.weight(.bold)).frame(width: 22, height: 22).background(Circle().fill(Color.red.opacity(0.2)))
            Text(s).font(.subheadline)
        }
    }
}

struct ImportView: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var picking = false
    @State private var message: String?

    var body: some View {
        List {
            Section {
                Button { picking = true } label: { Label("Choose a file…", systemImage: "folder") }
                if let message { Text(message).font(.footnote) }
            } footer: {
                Text("Accepts subscriptions.csv from Google Takeout, NewPipe/FreeTube exports (.json, .opml) and ReTube backups.")
            }
            Section("Get your file from Google Takeout") {
                Text("1. Go to takeout.google.com in Safari.")
                Text("2. Tap Deselect all, then tick YouTube and YouTube Music.")
                Text("3. Tap “All YouTube data included” ▸ Deselect all ▸ tick subscriptions ▸ OK.")
                Text("4. Next step ▸ Create export. Google emails a link to a .zip.")
                Text("5. Open the zip in Files, then pick Takeout ▸ YouTube and YouTube Music ▸ subscriptions ▸ subscriptions.csv here.")
            }
            .font(.footnote)
        }
        .navigationTitle("Import")
        .toolbar { Button("Done") { dismiss() } }
        .fileImporter(isPresented: $picking, allowedContentTypes: [.commaSeparatedText, .json, .xml, .plainText, .text, .data]) { res in
            switch res {
            case .success(let url):
                let ok = url.startAccessingSecurityScopedResource()
                defer { if ok { url.stopAccessingSecurityScopedResource() } }
                do {
                    let data = try Data(contentsOf: url)
                    switch try SubscriptionImporter.parse(data: data, filename: url.lastPathComponent) {
                    case .channels(let list):
                        let n = store.importChannels(list)
                        message = "Added \(n) new channels (\(list.count) in file)."
                        Task { await store.refreshFeed() }
                    case .backup(let d):
                        try store.restoreBackup(from: d)
                        message = "Backup restored: \(store.subscriptions.count) channels."
                        Task { await store.refreshFeed() }
                    }
                } catch {
                    message = error.localizedDescription
                }
            case .failure(let e):
                message = e.localizedDescription
            }
        }
    }
}
