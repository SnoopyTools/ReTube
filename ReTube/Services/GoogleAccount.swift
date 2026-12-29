import Foundation
import AuthenticationServices
import CryptoKit
import Observation
import UIKit

/// Optional Google sign-in (OAuth + YouTube Data API v3), like ProTube used.
/// Needs your own iOS OAuth client ID from Google Cloud Console.
@MainActor
@Observable
final class GoogleAccount: NSObject {
    static let shared = GoogleAccount()

    private(set) var isSignedIn = false
    private(set) var accountName: String?
    var busy = false
    var lastMessage: String?

    @ObservationIgnored private var session: ASWebAuthenticationSession?
    @ObservationIgnored private let defaults = UserDefaults.standard

    private var accessToken: String? {
        get { defaults.string(forKey: "g.access") }
        set { defaults.set(newValue, forKey: "g.access") }
    }
    private var refreshToken: String? {
        get { defaults.string(forKey: "g.refresh") }
        set { defaults.set(newValue, forKey: "g.refresh") }
    }
    private var expiry: Date {
        get { defaults.object(forKey: "g.expiry") as? Date ?? .distantPast }
        set { defaults.set(newValue, forKey: "g.expiry") }
    }

    override init() {
        super.init()
        isSignedIn = defaults.string(forKey: "g.refresh") != nil
        accountName = defaults.string(forKey: "g.name")
    }

    private var clientId: String { AppStore.shared.settings.googleClientId.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// "123-abc.apps.googleusercontent.com" -> "com.googleusercontent.apps.123-abc"
    private var redirectScheme: String {
        let prefix = clientId.replacingOccurrences(of: ".apps.googleusercontent.com", with: "")
        return "com.googleusercontent.apps." + prefix
    }
    private var redirectURI: String { redirectScheme + ":/oauth2redirect" }

    // MARK: Sign in / out

    func signIn() async {
        guard clientId.hasSuffix(".apps.googleusercontent.com") else {
            lastMessage = "Enter your iOS OAuth client ID first (it ends in .apps.googleusercontent.com)."
            return
        }
        busy = true
        defer { busy = false }
        let verifier = Self.randomString(64)
        let challenge = Data(SHA256.hash(data: Data(verifier.utf8))).base64URL
        var comps = URLComponents(string: "https://accounts.google.com/o/oauth2/v2/auth")!
        comps.queryItems = [
            .init(name: "client_id", value: clientId),
            .init(name: "redirect_uri", value: redirectURI),
            .init(name: "response_type", value: "code"),
            .init(name: "scope", value: "https://www.googleapis.com/auth/youtube"),
            .init(name: "code_challenge", value: challenge),
            .init(name: "code_challenge_method", value: "S256"),
            .init(name: "access_type", value: "offline"),
            .init(name: "prompt", value: "consent")
        ]
        do {
            let callback: URL = try await withCheckedThrowingContinuation { cont in
                let s = ASWebAuthenticationSession(url: comps.url!, callbackURLScheme: redirectScheme) { url, err in
                    if let url { cont.resume(returning: url) }
                    else { cont.resume(throwing: err ?? ReTubeError.message("Sign-in cancelled")) }
                }
                s.presentationContextProvider = self
                s.prefersEphemeralWebBrowserSession = false
                self.session = s
                if !s.start() { cont.resume(throwing: ReTubeError.message("Couldn't open the Google sign-in sheet")) }
            }
            guard let code = URLComponents(url: callback, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "code" })?.value else {
                throw ReTubeError.message("Google didn't return a sign-in code")
            }
            try await tokenRequest([
                "code": code, "client_id": clientId, "redirect_uri": redirectURI,
                "grant_type": "authorization_code", "code_verifier": verifier
            ])
            isSignedIn = refreshToken != nil
            await loadAccountName()
            lastMessage = "Signed in."
        } catch {
            if (error as? ASWebAuthenticationSessionError)?.code == .canceledLogin { return }
            lastMessage = error.localizedDescription
        }
    }

    func signOut() {
        if let t = refreshToken ?? accessToken,
           let url = URL(string: "https://oauth2.googleapis.com/revoke?token=\(t)") {
            var r = URLRequest(url: url); r.httpMethod = "POST"
            Task { _ = try? await HTTP.session.data(for: r) }
        }
        accessToken = nil; refreshToken = nil; expiry = .distantPast
        defaults.removeObject(forKey: "g.name")
        accountName = nil
        isSignedIn = false
    }

    private func tokenRequest(_ params: [String: String]) async throws {
        var r = URLRequest(url: URL(string: "https://oauth2.googleapis.com/token")!)
        r.httpMethod = "POST"
        r.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        r.httpBody = params.map { "\($0.key)=\($0.value.formEncoded)" }.joined(separator: "&").data(using: .utf8)
        let (data, _) = try await HTTP.session.data(for: r)
        guard let j = JSON.parse(data) else { throw ReTubeError.message("Bad token response") }
        if let err = j["error"] as? String {
            throw ReTubeError.message("Google: \(j["error_description"] as? String ?? err)")
        }
        accessToken = j["access_token"] as? String
        if let rt = j["refresh_token"] as? String { refreshToken = rt }
        expiry = Date().addingTimeInterval(Double(JSON.int(j["expires_in"]) ?? 3600) - 60)
    }

    private func validToken() async throws -> String {
        if let t = accessToken, expiry > Date() { return t }
        guard let rt = refreshToken else { throw ReTubeError.message("Not signed in") }
        do {
            try await tokenRequest(["client_id": clientId, "refresh_token": rt, "grant_type": "refresh_token"])
        } catch {
            signOut()
            throw ReTubeError.message("Your Google sign-in expired — sign in again. (\(error.localizedDescription))")
        }
        guard let t = accessToken else { throw ReTubeError.message("Not signed in") }
        return t
    }

    // MARK: YouTube Data API

    private func api(_ path: String, method: String = "GET", query: [String: String] = [:], body: JSONDict? = nil) async throws -> JSONDict {
        var comps = URLComponents(string: "https://www.googleapis.com/youtube/v3/" + path)!
        comps.queryItems = query.map { URLQueryItem(name: $0.key, value: $0.value) }
        var r = URLRequest(url: comps.url!)
        r.httpMethod = method
        r.setValue("Bearer \(try await validToken())", forHTTPHeaderField: "Authorization")
        if let body {
            r.setValue("application/json", forHTTPHeaderField: "Content-Type")
            r.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        let (data, resp) = try await HTTP.session.data(for: r)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        let j = JSON.parse(data) ?? [:]
        guard (200..<300).contains(code) else {
            let msg = JSON.dig(j, "error", "message") as? String ?? "HTTP \(code)"
            throw ReTubeError.message("YouTube API: \(msg)")
        }
        return j
    }

    private func loadAccountName() async {
        if let j = try? await api("channels", query: ["part": "snippet", "mine": "true"]),
           let name = JSON.dig(j, "items", 0, "snippet", "title") as? String {
            accountName = name
            defaults.set(name, forKey: "g.name")
        }
    }

    /// YouTube's subscription list can skip channels between pages, more so with large lists.
    /// Each sort order skips different ones, so read all three and combine them.
    func fetchSubscriptions() async throws -> [Channel] {
        var out: [Channel] = []
        var seen = Set<String>()
        for (n, order) in ["alphabetical", "relevance", "unread"].enumerated() {
            do {
                var page: String?
                repeat {
                    var q = ["part": "snippet", "mine": "true", "maxResults": "50", "order": order]
                    if let page { q["pageToken"] = page }
                    let j = try await api("subscriptions", query: q)
                    for item in j["items"] as? [JSONDict] ?? [] {
                        guard let id = JSON.dig(item, "snippet", "resourceId", "channelId") as? String,
                              seen.insert(id).inserted else { continue }
                        out.append(Channel(id: id, name: JSON.dig(item, "snippet", "title") as? String ?? id,
                                           avatarURL: JSON.dig(item, "snippet", "thumbnails", "default", "url") as? String))
                    }
                    page = j["nextPageToken"] as? String
                } while page != nil
            } catch {
                if n == 0 { throw error }   // the extra passes are a bonus
            }
        }
        return out
    }

    func subscribe(channelId: String) async throws {
        _ = try await api("subscriptions", method: "POST", query: ["part": "snippet"],
                          body: ["snippet": ["resourceId": ["kind": "youtube#channel", "channelId": channelId]]])
    }

    func unsubscribe(channelId: String) async throws {
        let j = try await api("subscriptions", query: ["part": "id", "mine": "true", "forChannelId": channelId])
        guard let subId = JSON.dig(j, "items", 0, "id") as? String else { return }
        _ = try await api("subscriptions", method: "DELETE", query: ["id": subId])
    }

    /// rating: "like", "dislike" or "none"
    func rate(videoId: String, rating: String) async throws {
        _ = try await api("videos/rate", method: "POST", query: ["id": videoId, "rating": rating])
    }

    func rating(videoId: String) async -> String? {
        guard let j = try? await api("videos/getRating", query: ["id": videoId]) else { return nil }
        return JSON.dig(j, "items", 0, "rating") as? String
    }

    private static func randomString(_ n: Int) -> String {
        let chars = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        return String((0..<n).map { _ in chars.randomElement()! })
    }
}

extension GoogleAccount: ASWebAuthenticationPresentationContextProviding {
    nonisolated func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        MainActor.assumeIsolated {
            UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
                .flatMap { $0.windows }.first { $0.isKeyWindow } ?? ASPresentationAnchor()
        }
    }
}

extension Data {
    var base64URL: String {
        base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
}

extension String {
    var formEncoded: String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return addingPercentEncoding(withAllowedCharacters: allowed) ?? self
    }
}
