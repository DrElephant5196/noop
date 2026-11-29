import Foundation
import AuthenticationServices
import StrandImport
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

/// Networking for the Strava lane: interactive OAuth (ASWebAuthenticationSession), token refresh, and the
/// handful of API calls the sync needs. Pure request building / parsing lives in `StrandImport.StravaAPI`.
final class StravaClient: NSObject, ASWebAuthenticationPresentationContextProviding {
    private let credentials: StravaAppCredentials
    private let session: URLSession
    private var anchor: ASPresentationAnchor?
    /// Keeps the web session alive while it is on screen.
    private var webSession: ASWebAuthenticationSession?

    init(credentials: StravaAppCredentials, session: URLSession = .shared) {
        self.credentials = credentials
        self.session = session
    }

    // MARK: - OAuth

    @MainActor
    func authorize() async throws -> StravaTokens {
        anchor = Self.keyWindowAnchor()
        let state = UUID().uuidString
        let url = StravaOAuth.authorizeURL(clientId: credentials.clientId, state: state)
        let callback: URL = try await withCheckedThrowingContinuation { cont in
            let ws = ASWebAuthenticationSession(url: url, callbackURLScheme: StravaOAuth.callbackScheme) { url, err in
                if let url { cont.resume(returning: url) }
                else { cont.resume(throwing: StravaError.authFailed(err?.localizedDescription ?? "cancelled")) }
            }
            ws.presentationContextProvider = self
            ws.prefersEphemeralWebBrowserSession = false
            self.webSession = ws
            if !ws.start() { cont.resume(throwing: StravaError.authFailed("couldn't open the sign-in page")) }
        }
        webSession = nil
        let cb = try StravaOAuth.parseCallback(callback, expectedState: state)
        let data = try await send(StravaOAuth.tokenExchangeRequest(credentials, code: cb.code), isAuth: true)
        let tokens = try StravaOAuth.parseTokenResponse(data, grantedScope: cb.grantedScope)
        guard StravaKeychain.saveTokens(tokens) else { throw StravaError.tokenExchangeFailed("Keychain write failed") }
        return tokens
    }

    /// A valid access token, refreshing (and re-saving the rotated refresh token) when needed.
    func validAccessToken(forceRefresh: Bool = false) async throws -> String {
        guard let t = StravaKeychain.tokens else { throw StravaError.notConnected }
        if !forceRefresh && !t.isExpired() { return t.accessToken }
        let data = try await send(StravaOAuth.refreshRequest(credentials, refreshToken: t.refreshToken), isAuth: true)
        var fresh = try StravaOAuth.parseTokenResponse(data)
        fresh.athleteName = t.athleteName
        fresh.scope = t.scope
        guard StravaKeychain.saveTokens(fresh) else { throw StravaError.tokenExchangeFailed("Keychain write failed") }
        return fresh.accessToken
    }

    // MARK: - API

    func activities(after: Int) async throws -> [StravaActivity] {
        var all: [StravaActivity] = []
        for page in 1...20 {   // 20 × 100 = 2,000 activities max per sync; plenty for a 30-day window
            let batch = try StravaParse.activities(try await authed { StravaRequests.listActivities(token: $0, after: after, page: page) })
            all.append(contentsOf: batch)
            if batch.count < 100 { break }
        }
        return all
    }

    func streams(for a: StravaActivity) async throws -> StravaStreams {
        do {
            let data = try await authed { StravaRequests.streams(token: $0, activityId: a.id) }
            return try StravaParse.streams(data, start: a.start)
        } catch StravaError.http(404, _) {
            return StravaStreams()   // manual activities have no streams
        }
    }

    /// Upload a TCX and wait (up to ~1 min) for Strava to process it.
    func upload(tcx: Data, name: String, externalId: String, description: String?) async throws -> StravaParse.UploadState {
        let first = try StravaParse.uploadState(try await authed {
            StravaRequests.upload(token: $0, tcx: tcx, name: name, externalId: externalId, description: description)
        })
        guard case .processing(let uid) = first else { return first }
        for _ in 0..<12 {
            try await Task.sleep(nanoseconds: 5_000_000_000)
            let s = try StravaParse.uploadState(try await authed { StravaRequests.uploadStatus(token: $0, uploadId: uid) })
            if case .processing = s { continue }
            return s
        }
        return first   // still processing; Strava will finish it on its own
    }

    // MARK: - Plumbing

    /// Run an authed request; on a 401 refresh once and retry.
    private func authed(_ build: (String) -> URLRequest) async throws -> Data {
        let token = try await validAccessToken()
        do {
            return try await send(build(token), isAuth: false)
        } catch StravaError.http(401, _) {
            let fresh = try await validAccessToken(forceRefresh: true)
            return try await send(build(fresh), isAuth: false)
        }
    }

    private func send(_ req: URLRequest, isAuth: Bool) async throws -> Data {
        let (data, resp): (Data, URLResponse)
        do { (data, resp) = try await session.data(for: req) }
        catch { throw StravaError.network(error.localizedDescription) }
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        if code == 429 { throw StravaError.rateLimited }
        guard (200..<300).contains(code) else {
            let body = String(data: data, encoding: .utf8) ?? ""
            if isAuth { throw StravaError.tokenExchangeFailed("HTTP \(code): \(body)") }
            throw StravaError.http(code, String(body.prefix(300)))
        }
        return data
    }

    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        anchor ?? ASPresentationAnchor()
    }

    @MainActor private static func keyWindowAnchor() -> ASPresentationAnchor {
        #if os(iOS)
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let scene = scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
        return scene?.keyWindow ?? scene?.windows.first ?? ASPresentationAnchor()
        #else
        return NSApplication.shared.keyWindow ?? NSApplication.shared.windows.first ?? ASPresentationAnchor()
        #endif
    }
}
