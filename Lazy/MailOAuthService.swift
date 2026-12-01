//
//  MailOAuthService.swift
//  Clicky
//
//  M6.1 — OAuth2 authorization-code + PKCE for mail providers, ported from
//  Lazy's Phase 4 engine (app/providers/oauth.py): a loopback HTTP listener
//  on an ephemeral local port catches the browser redirect, tokens are
//  exchanged/refreshed here and live ONLY in the macOS Keychain. Google
//  desktop clients require "localhost" in the redirect (not 127.0.0.1) —
//  same quirk Lazy worked around.
//

import AppKit
import CryptoKit
import Foundation
import Network

// MARK: - Client config (seeded from Lazy's Google Cloud project)

/// The OAuth client id/secret pair for one provider. Gmail's comes from
/// Lazy's existing Google Cloud Desktop client (copied into Clicky's
/// Application Support at seed time); Outlook's is entered by the user after
/// they register an Azure app.
struct OAuthClientConfig {
    let clientId: String
    let clientSecret: String
}

enum MailOAuthClients {

    /// `~/Library/Application Support/com.yourcompany.leanring-buddy/mail-clients.json`
    static var clientsFileURL: URL {
        FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("com.yourcompany.leanring-buddy", isDirectory: true)
            .appendingPathComponent("mail-clients.json")
    }

    static func config(for provider: MailProvider) -> OAuthClientConfig? {
        guard let data = try? Data(contentsOf: clientsFileURL),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let providerJSON = json[provider.rawValue] as? [String: Any],
              let clientId = providerJSON["clientId"] as? String,
              !clientId.isEmpty
        else {
            return nil
        }
        let clientSecret = (providerJSON["clientSecret"] as? String) ?? ""
        return OAuthClientConfig(clientId: clientId, clientSecret: clientSecret)
    }
}

// MARK: - Loopback server

/// One-shot loopback HTTP listener: waits for the OAuth redirect GET, checks
/// the state param, answers with a "you can close this tab" page, and hands
/// the code back. Everything runs on the main actor; the NW callbacks hop in.
final class LoopbackOAuthServer {

    private var listener: NWListener?
    private var continuation: CheckedContinuation<String?, Never>?
    private var didResume = false
    private var didNotifyPort = false

    /// The ephemeral port the listener bound (valid once `onPortReady` fired).
    private(set) var port: UInt16 = 0

    /// Starts the listener, calls `onPortReady` (returns false to abort),
    /// then waits for the redirect code — nil on timeout/abort/failure.
    func waitForCode(
        expectedState: String,
        timeoutSeconds: TimeInterval = 300,
        onPortReady: @escaping (UInt16) -> Bool
    ) async -> String? {
        await withCheckedContinuation { continuation in
            self.continuation = continuation

            let parameters = NWParameters.tcp
            parameters.allowLocalEndpointReuse = true
            guard let portZero = NWEndpoint.Port(rawValue: 0),
                  let listener = try? NWListener(using: parameters, on: portZero)
            else {
                MailOAuthService.log("🪝 OAuth loopback: listener creation failed")
                self.resume(with: nil)
                return
            }
            self.listener = listener

            listener.newConnectionHandler = { [weak self] connection in
                Task { @MainActor [weak self] in
                    self?.handle(connection, expectedState: expectedState)
                }
            }
            listener.stateUpdateHandler = { [weak self] state in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    switch state {
                    case .ready:
                        guard !self.didNotifyPort else { return }
                        self.didNotifyPort = true
                        guard let boundPort = listener.port?.rawValue,
                              onPortReady(boundPort)
                        else {
                            MailOAuthService.log("🪝 OAuth loopback: port ready but setup aborted")
                            self.resume(with: nil)
                            return
                        }
                        self.port = boundPort
                    case .failed(let error):
                        MailOAuthService.log("🪝 OAuth loopback: listener failed — \(error)")
                        self.resume(with: nil)
                    default:
                        break
                    }
                }
            }
            listener.start(queue: .main)

            DispatchQueue.main.asyncAfter(deadline: .now() + timeoutSeconds) { [weak self] in
                self?.resume(with: nil)
            }
        }
    }

    private func handle(_ connection: NWConnection, expectedState: String) {
        connection.start(queue: .main)
        receiveRequest(connection, buffer: Data(), expectedState: expectedState)
    }

    private func receiveRequest(_ connection: NWConnection, buffer: Data, expectedState: String) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] data, _, isComplete, error in
            Task { @MainActor [weak self] in
                guard let self else { return }
                var buffer = buffer
                if let data { buffer.append(data) }
                if let headerEnd = buffer.range(of: Data("\r\n\r\n".utf8)) {
                    let requestHead = String(data: buffer[..<headerEnd.lowerBound], encoding: .utf8) ?? ""
                    self.respondAndExtractCode(requestHead, connection: connection, expectedState: expectedState)
                } else if error != nil || isComplete || buffer.count > 16_384 {
                    connection.cancel()
                } else {
                    self.receiveRequest(connection, buffer: buffer, expectedState: expectedState)
                }
            }
        }
    }

    private func respondAndExtractCode(_ requestHead: String, connection: NWConnection, expectedState: String) {
        // First line: "GET /?code=…&state=… HTTP/1.1"
        let firstLine = requestHead.components(separatedBy: "\r\n").first ?? ""
        let headParts = firstLine.components(separatedBy: " ")
        var receivedCode: String?
        var rejectedForStateMismatch = false
        if headParts.count >= 2,
           let components = URLComponents(string: "http://localhost" + headParts[1]),
           let items = components.queryItems {
            let state = items.first(where: { $0.name == "state" })?.value
            let code = items.first(where: { $0.name == "code" })?.value
            let stateMatches = (state == expectedState)
            if let code, stateMatches {
                receivedCode = code
            } else if code != nil || (state != nil && !stateMatches) {
                // The OAuth callback arrived but its state isn't ours — the
                // 2026-11 reconnect bug: a `+` in the state was form-decoded
                // to a space by the provider and echoed back as %20. FAIL
                // FAST: resume the listener immediately instead of waiting
                // out the 5-minute timeout that held `connectingProviders`
                // (re-clicking Connect did nothing for those 5 minutes).
                // Prefixes only — the state is our own CSRF nonce, never a
                // credential. A request with NO state and NO code (favicon,
                // prefetch) still falls through and keeps waiting below.
                MailOAuthService.log("🪝 OAuth loopback: state mismatch — rejecting redirect (expected \(expectedState.prefix(12))…, got \(state.map { String($0.prefix(12)) } ?? "none"))")
                receivedCode = nil
                rejectedForStateMismatch = true
            }
        }

        let page: String
        if receivedCode != nil {
            page = "<html><body style='font-family: -apple-system; padding: 40px;'><h2>✅ Signed in</h2><p>You can close this tab and return to Lazy.</p></body></html>"
        } else {
            page = "<html><body style='font-family: -apple-system; padding: 40px;'><h2>⚠️ Sign-in failed</h2><p>This tab can be closed — the error is reported back to Lazy.</p></body></html>"
        }
        let body = Data(page.utf8)
        let head = Data("HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n".utf8)
        connection.send(content: head + body, completion: .contentProcessed { _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { connection.cancel() }
        })

        if let receivedCode {
            MailOAuthService.log("🪝 OAuth loopback: received authorization code")
            resume(with: receivedCode)
        } else if rejectedForStateMismatch {
            // Fail fast (see above): connect() returns nil NOW instead of
            // hanging for the full timeout.
            resume(with: nil)
        } else if firstLine.contains("error=") {
            // A stray GET (favicon, prefetch) shouldn't kill the flow — only
            // fail when the request actually carried OAuth error params.
            MailOAuthService.log("🪝 OAuth loopback: browser reported an error — \(firstLine.prefix(160))")
            resume(with: nil)
        }
    }

    private func resume(with code: String?) {
        guard !didResume else { return }
        didResume = true
        listener?.cancel()
        listener = nil
        continuation?.resume(returning: code)
        continuation = nil
    }
}

// MARK: - OAuth service

enum MailOAuthService {

    /// Mail-reconnect fix, Phase 0: every decisive mail/OAuth diagnostic
    /// reaches brain.log as well as the console. The 2026-11 reconnect
    /// post-mortem needed Safari-history archaeology because ZERO 📧/🪝
    /// lines had ever landed in brain.log — evidence rule: reports start at
    /// brain.log, and the console dies with Xcode. Never called with a
    /// token, secret or success-response body (those contain credentials).
    static func log(_ message: String) {
        print(message)
        BrainLog.line(message)
    }

    /// Why the last token call failed, for the Settings last-error chip.
    /// `invalid_grant` means the provider revoked or EXPIRED the refresh
    /// token (Google expires Testing-status apps' tokens after 7 days —
    /// the recurring-disconnect signature) — a very different message from
    /// a network blip. Set on EVERY nil-return path of `validTokens` and
    /// `refresh`, and read immediately after a nil, so it is always the
    /// reason for the failure being handled (MainActor like everything
    /// here; never cleared, because only nil results ever read it).
    static var lastTokenFailureReason: String?

    // Provider endpoints — exactly Lazy's Phase 4 sets.
    private static func authorizeURLString(for provider: MailProvider) -> String {
        switch provider {
        case .gmail: return "https://accounts.google.com/o/oauth2/v2/auth"
        case .outlook: return "https://login.microsoftonline.com/common/oauth2/v2.0/authorize"
        }
    }

    private static func tokenURL(for provider: MailProvider) -> URL? {
        switch provider {
        case .gmail: return URL(string: "https://oauth2.googleapis.com/token")
        case .outlook: return URL(string: "https://login.microsoftonline.com/common/oauth2/v2.0/token")
        }
    }

    private static func revokeURL(for provider: MailProvider) -> URL? {
        switch provider {
        case .gmail: return URL(string: "https://oauth2.googleapis.com/revoke")
        case .outlook: return URL(string: "https://login.microsoftonline.com/common/oauth2/v2.0/revoke")
        }
    }

    /// Send + read scopes, requested together at first consent (Lazy added
    /// compose later and had to re-consent; asking once avoids that).
    static func scopes(for provider: MailProvider) -> String {
        switch provider {
        case .gmail:
            return [
                "https://www.googleapis.com/auth/gmail.readonly",
                "https://www.googleapis.com/auth/gmail.compose"
            ].joined(separator: " ")
        case .outlook:
            return ["Mail.Read", "Mail.Send", "offline_access", "openid", "email"].joined(separator: " ")
        }
    }

    // MARK: Stored tokens (Keychain only)

    /// Reads the stored tokens. The Keychain read runs OFF the main thread
    /// (M9.3 B5): SecItem's decrypt blocked main for 3–4.1 s per episode in
    /// the M7.3 stall dumps. service/account are hoisted OUT of the
    /// @Sendable closure (MainActor-isolated members under default
    /// isolation — reading them inside would demand an await; probed — the
    /// hoisted form is warning-clean). Parsing stays on the caller's actor.
    static func storedTokens(for provider: MailProvider) async -> OAuthTokens? {
        await storedTokens(grant: .mail(provider))
    }

    static func storedTokens(grant: OAuthGrant) async -> OAuthTokens? {
        let service = KeychainStore.mailService
        let account = grant.keychainAccount
        let dictionary = await Task.detached {
            KeychainStore.loadJSON(service: service, account: account)
        }.value
        guard let dictionary else { return nil }
        return OAuthTokens(dictionary: dictionary)
    }

    static func storeTokens(_ tokens: OAuthTokens, for provider: MailProvider) {
        storeTokens(tokens, grant: .mail(provider))
    }

    static func storeTokens(_ tokens: OAuthTokens, grant: OAuthGrant) {
        KeychainStore.saveJSON(
            service: KeychainStore.mailService,
            account: grant.keychainAccount,
            object: tokens.dictionary
        )
    }

    static func deleteTokens(for provider: MailProvider) {
        deleteTokens(grant: .mail(provider))
    }

    static func deleteTokens(grant: OAuthGrant) {
        KeychainStore.delete(service: KeychainStore.mailService, account: grant.keychainAccount)
    }

    // MARK: Full interactive connect

    /// Runs the browser flow end-to-end. Returns fresh tokens, or nil when
    /// the user cancels, the client config is missing, or the exchange fails.
    static func connect(_ provider: MailProvider) async -> OAuthTokens? {
        await connect(grant: .mail(provider))
    }

    static func connect(grant: OAuthGrant) async -> OAuthTokens? {
        let provider = grant.clientProvider
        guard let config = MailOAuthClients.config(for: provider) else {
            log("📧 OAuth(\(grant.label)): no OAuth client configured — \(provider == .outlook ? "register an Azure app and put its id in mail-clients.json" : "seed mail-clients.json")")
            return nil
        }

        let state = randomState()
        let pkce = pkcePair()
        let server = LoopbackOAuthServer()

        let code = await server.waitForCode(expectedState: state) { port in
            guard let url = buildAuthorizeURL(
                provider: provider,
                scopes: grant.scopes,
                config: config,
                redirectURI: redirectURI(provider: provider, port: port),
                state: state,
                codeChallenge: pkce.challenge
            ) else { return false }
            log("📧 OAuth(\(grant.label)): opening browser to sign in")
            NSWorkspace.shared.open(url)
            return true
        }
        guard let code else {
            // Cancel, 5-min timeout, or a rejected callback (state mismatch —
            // fail-fast now lands here immediately). The 🪝 lines above name
            // which; this is the umbrella line.
            log("📧 OAuth(\(grant.label)): sign-in did not finish — cancelled, timed out, or rejected (see the 🪝 lines above)")
            return nil
        }

        let redirectURIValue = redirectURI(provider: provider, port: server.port)
        guard let tokens = await exchangeCode(
            code,
            grant: grant,
            config: config,
            codeVerifier: pkce.verifier,
            redirectURI: redirectURIValue
        ) else { return nil }

        storeTokens(tokens, grant: grant)
        log("📧 OAuth(\(grant.label)): connected — access token stored in Keychain")
        return tokens
    }

    /// Returns valid tokens, transparently refreshing when the access token
    /// expires within 60 s. Nil = refresh failed → reconnect needed.
    static func validTokens(for provider: MailProvider) async -> OAuthTokens? {
        await validTokens(grant: .mail(provider))
    }

    static func validTokens(grant: OAuthGrant) async -> OAuthTokens? {
        // M7.3 — the Keychain read runs OFF the main thread (stall dumps
        // 2026-10-22 named this exact chain). service/account hoisted out
        // of the @Sendable closure (see storedTokens).
        let service = KeychainStore.mailService
        let account = grant.keychainAccount
        let dictionary = await Task.detached {
            KeychainStore.loadJSON(service: service, account: account)
        }.value
        guard let dictionary, let tokens = OAuthTokens(dictionary: dictionary) else {
            lastTokenFailureReason = "No \(grant.tokenNoun) tokens in the Keychain — reconnect in Home → Settings → \(grant.reconnectPlace)"
            return nil
        }
        if tokens.expiresAt.timeIntervalSinceNow > 60 {
            return tokens
        }
        return await refresh(grant: grant)
    }

    static func refresh(_ provider: MailProvider) async -> OAuthTokens? {
        await refresh(grant: .mail(provider))
    }

    static func refresh(grant: OAuthGrant) async -> OAuthTokens? {
        // M7.3 — same off-main Keychain read as validTokens.
        let provider = grant.clientProvider
        let place = grant.reconnectPlace
        let service = KeychainStore.mailService
        let account = grant.keychainAccount
        let currentDictionary = await Task.detached {
            KeychainStore.loadJSON(service: service, account: account)
        }.value
        guard let config = MailOAuthClients.config(for: provider),
              let currentDictionary,
              let current = OAuthTokens(dictionary: currentDictionary),
              !current.refreshToken.isEmpty,
              let tokenURL = tokenURL(for: provider)
        else {
            lastTokenFailureReason = "No refresh token stored — reconnect in Home → Settings → \(place)"
            log("📧 OAuth(\(grant.label)): refresh impossible — no refresh token stored")
            return nil
        }

        let parameters: [String: String] = [
            "grant_type": "refresh_token",
            "refresh_token": current.refreshToken,
            "client_id": config.clientId,
            "client_secret": config.clientSecret
        ]
        let response = await postFormDetailed(url: tokenURL, parameters: parameters)
        guard case .ok(let json) = response,
              var refreshed = parseTokens(json: json, previousRefreshToken: current.refreshToken)
        else {
            // Word the chip with the REAL cause: `invalid_grant` means the
            // provider revoked or EXPIRED the refresh token (Google's
            // 7-day Testing-status expiry — the recurring-disconnect
            // signature), not a network blip. postFormDetailed already
            // logged the non-2xx error body (error JSON only — a success
            // body carries tokens and is never logged).
            if case .rejected(let status, let body) = response {
                if body.contains("invalid_grant") {
                    lastTokenFailureReason = "Sign-in revoked or expired (invalid_grant) — reconnect in Home → Settings → \(place)"
                } else {
                    lastTokenFailureReason = "Token endpoint rejected the refresh (\(status)) — reconnect in Home → Settings → \(place)"
                }
            } else if case .unreachable(let why) = response {
                lastTokenFailureReason = "Token refresh failed: \(why)"
            } else {
                lastTokenFailureReason = "Token refresh failed — reconnect in Home → Settings → \(place)"
            }
            log("📧 OAuth(\(grant.label)): token refresh failed — \(lastTokenFailureReason ?? "unknown reason")")
            return nil
        }
        if refreshed.refreshToken.isEmpty {
            refreshed.refreshToken = current.refreshToken
        }
        storeTokens(refreshed, grant: grant)
        return refreshed
    }

    /// Best-effort revocation on disconnect (Lazy's revoke was non-fatal too).
    /// Async because the token read is off-main; the caller sequences this
    /// BEFORE deleting the tokens, so revocation can never race the wipe.
    static func revoke(_ provider: MailProvider) async {
        await revoke(grant: .mail(provider))
    }

    static func revoke(grant: OAuthGrant) async {
        guard let tokens = await storedTokens(grant: grant),
              let revokeURL = revokeURL(for: grant.clientProvider)
        else { return }
        let token = tokens.refreshToken.isEmpty ? tokens.accessToken : tokens.refreshToken
        var request = URLRequest(url: revokeURL)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = formEncode(["token": token])
        let label = grant.label
        Task {
            _ = try? await URLSession.shared.data(for: request)
            log("📧 OAuth(\(label)): revocation sent (non-fatal on failure)")
        }
    }

    // MARK: - Exchange helpers

    private static func exchangeCode(
        _ code: String,
        grant: OAuthGrant,
        config: OAuthClientConfig,
        codeVerifier: String,
        redirectURI: String
    ) async -> OAuthTokens? {
        guard let tokenURL = tokenURL(for: grant.clientProvider) else { return nil }
        let parameters: [String: String] = [
            "grant_type": "authorization_code",
            "code": code,
            "client_id": config.clientId,
            "client_secret": config.clientSecret,
            "redirect_uri": redirectURI,
            "code_verifier": codeVerifier
        ]
        guard let json = await postForm(url: tokenURL, parameters: parameters),
              let tokens = parseTokens(json: json, previousRefreshToken: nil)
        else {
            log("📧 OAuth(\(grant.label)): code exchange failed")
            return nil
        }
        return tokens
    }

    private static func postForm(url: URL, parameters: [String: String]) async -> [String: Any]? {
        switch await postFormDetailed(url: url, parameters: parameters) {
        case .ok(let json): return json
        case .rejected, .unreachable: return nil
        }
    }

    /// The raw token-endpoint outcome — `refresh` needs to tell an
    /// `invalid_grant` rejection (provider revoked/expired the token) from
    /// a network blip to word the chip honestly. Non-2xx bodies are OAuth
    /// ERROR JSON and never contain tokens, so logging them verbatim is
    /// safe; success bodies are never logged.
    private enum TokenEndpointResult {
        case ok([String: Any])
        case rejected(status: Int, body: String)
        case unreachable(String)
    }

    private static func postFormDetailed(url: URL, parameters: [String: String]) async -> TokenEndpointResult {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = formEncode(parameters)
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                return .unreachable("no HTTP response")
            }
            guard (200..<300).contains(http.statusCode) else {
                let bodyText = String(data: data.prefix(300), encoding: .utf8) ?? ""
                log("📧 OAuth: token endpoint \(http.statusCode) — \(bodyText)")
                return .rejected(status: http.statusCode, body: bodyText)
            }
            guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                return .unreachable("token endpoint reply was not JSON")
            }
            return .ok(json)
        } catch {
            log("📧 OAuth: token request failed — \(error.localizedDescription)")
            return .unreachable(error.localizedDescription)
        }
    }

    private static func parseTokens(json: [String: Any], previousRefreshToken: String?) -> OAuthTokens? {
        guard let accessToken = json["access_token"] as? String, !accessToken.isEmpty else { return nil }
        let expiresIn: Double
        if let expiresInInt = json["expires_in"] as? Int {
            expiresIn = Double(expiresInInt)
        } else if let expiresInDouble = json["expires_in"] as? Double {
            expiresIn = expiresInDouble
        } else if let expiresInString = json["expires_in"] as? String, let parsed = Double(expiresInString) {
            expiresIn = parsed
        } else {
            expiresIn = 3600
        }
        let refreshToken = (json["refresh_token"] as? String) ?? previousRefreshToken ?? ""
        let scope = (json["scope"] as? String) ?? ""
        return OAuthTokens(
            accessToken: accessToken,
            refreshToken: refreshToken,
            expiresAt: Date().addingTimeInterval(expiresIn),
            scope: scope
        )
    }

    // MARK: - URL / crypto helpers

    /// Google desktop clients redirect on "localhost"; Microsoft uses
    /// 127.0.0.1 (Lazy chose the host by provider the same way).
    private static func redirectURI(provider: MailProvider, port: UInt16) -> String {
        let host = provider == .gmail ? "localhost" : "127.0.0.1"
        return "http://\(host):\(port)/"
    }

    private static func buildAuthorizeURL(
        provider: MailProvider,
        scopes: String,
        config: OAuthClientConfig,
        redirectURI: String,
        state: String,
        codeChallenge: String
    ) -> URL? {
        var components = URLComponents(string: authorizeURLString(for: provider))
        var items: [URLQueryItem] = [
            URLQueryItem(name: "client_id", value: config.clientId),
            URLQueryItem(name: "redirect_uri", value: redirectURI),
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "scope", value: scopes),
            URLQueryItem(name: "state", value: state),
            URLQueryItem(name: "code_challenge", value: codeChallenge),
            URLQueryItem(name: "code_challenge_method", value: "S256"),
            URLQueryItem(name: "prompt", value: "consent")
        ]
        if provider == .gmail {
            items.append(URLQueryItem(name: "access_type", value: "offline"))
            items.append(URLQueryItem(name: "include_granted_scopes", value: "true"))
        }
        components?.queryItems = items
        return components?.url
    }

    private static func formEncode(_ parameters: [String: String]) -> Data {
        var components = URLComponents()
        components.queryItems = parameters.map { URLQueryItem(name: $0.key, value: $0.value) }
        return components.percentEncodedQuery?.data(using: .utf8) ?? Data()
    }

    private static func randomState() -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        // base64URL, NOT standard base64 — the 2026-11 reconnect bug: a
        // `+` in the state is form-decoded to a space by the provider's
        // redirect handling and echoed back as %20 → state mismatch → that
        // sign-in was rejected (~50 % of attempts; every failed OAuth
        // callback in Safari history carried %20, every successful one had
        // none). Lazy used `secrets.token_urlsafe(32)`, which never emits
        // `+` — this restores that. Same helper PKCE already uses.
        return Data(bytes).base64URLEncodedString()
    }

    private static func pkcePair() -> (verifier: String, challenge: String) {
        var bytes = [UInt8](repeating: 0, count: 32)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        let verifier = Data(bytes).base64URLEncodedString()
        let challengeData = Data(SHA256.hash(data: Data(verifier.utf8)))
        return (verifier, challengeData.base64URLEncodedString())
    }
}

// MARK: - base64url (Gmail uses it for bodies and raw messages)

extension Data {
    func base64URLEncodedString() -> String {
        base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    init?(base64URLEncoded string: String) {
        var base64 = string
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let remainder = base64.count % 4
        if remainder != 0 {
            base64.append(String(repeating: "=", count: 4 - remainder))
        }
        self.init(base64Encoded: base64)
    }
}


// MARK: - Grants (C11)

/// One OAuth sign-in: which provider's client and endpoints it uses, which
/// scopes it asks for, and where its tokens live. Mail grants keep their
/// exact pre-C11 values (log label = provider raw value, Keychain account
/// `<provider>:tokens`), so mail behaves byte-identically; C11 adds a
/// separate Google grant for Calendar + Drive that reuses the SAME Google
/// OAuth client (no new credential) but keeps its own token, so connecting
/// or disconnecting it never touches mail.
struct OAuthGrant {
    let label: String
    let clientProvider: MailProvider
    let keychainAccount: String
    let scopes: String
    /// Settings card named in "reconnect in Home → Settings → …".
    let reconnectPlace: String
    /// "mail" / "Google" — for the no-tokens chip.
    let tokenNoun: String

    static func mail(_ provider: MailProvider) -> OAuthGrant {
        OAuthGrant(
            label: provider.rawValue,
            clientProvider: provider,
            keychainAccount: provider.keychainAccount,
            scopes: MailOAuthService.scopes(for: provider),
            reconnectPlace: "Mail",
            tokenNoun: "mail"
        )
    }

    static let googleWorkspace = OAuthGrant(
        label: "google",
        clientProvider: .gmail,
        keychainAccount: "google:tokens",
        scopes: [
            "openid",
            "email",
            "https://www.googleapis.com/auth/calendar.events",
            "https://www.googleapis.com/auth/drive.readonly"
        ].joined(separator: " "),
        reconnectPlace: "Connectors",
        tokenNoun: "Google"
    )
}
