import Foundation
import CryptoKit
#if canImport(Security)
import Security
#endif

/// Persists Structured Cloud OAuth tokens for MCP (`https://mcp.structured.app/mcp`).
///
/// Auth is required: Structured has no public REST API. The MCP server expects a Bearer
/// token from Structured Cloud (Supabase OAuth, scope `email`).
struct StructuredAuthStore: Sendable {
    static let endpoint = URL(string: "https://mcp.structured.app/mcp")!
    static let authorizationServer = URL(string: "https://zgfbpcdjhiakkczmfldk.supabase.co/auth/v1")!
    static let authorizeURL = URL(string: "https://zgfbpcdjhiakkczmfldk.supabase.co/auth/v1/oauth/authorize")!
    static let tokenURL = URL(string: "https://zgfbpcdjhiakkczmfldk.supabase.co/auth/v1/oauth/token")!
    static let registrationURL = URL(string: "https://zgfbpcdjhiakkczmfldk.supabase.co/auth/v1/oauth/clients/register")!
    /// Public dynamic client registered for this app (PKCE, no client secret).
    static let defaultClientID = "f98ff326-fade-4b11-9897-ab3ff682efb6"
    static let redirectURI = URL(string: "todayroutine://structured-oauth")!
    static let scope = "email"

    private let defaults: UserDefaults
    private let accessKey: String
    private let refreshKey: String
    private let expiryKey: String
    private let clientKey: String

    init(defaults: UserDefaults = .standard, namespace: String = "structured.mcp") {
        self.defaults = defaults
        accessKey = namespace + ".access"
        refreshKey = namespace + ".refresh"
        expiryKey = namespace + ".expiry"
        clientKey = namespace + ".clientId"
    }

    var clientID: String {
        get { defaults.string(forKey: clientKey) ?? Self.defaultClientID }
        nonmutating set { defaults.set(newValue, forKey: clientKey) }
    }

    var accessToken: String? {
        get {
            let token = defaults.string(forKey: accessKey)
            guard let token, !token.isEmpty else { return nil }
            return token
        }
        nonmutating set {
            if let newValue, !newValue.isEmpty { defaults.set(newValue, forKey: accessKey) }
            else { defaults.removeObject(forKey: accessKey) }
        }
    }

    var refreshToken: String? {
        get { defaults.string(forKey: refreshKey) }
        nonmutating set {
            if let newValue, !newValue.isEmpty { defaults.set(newValue, forKey: refreshKey) }
            else { defaults.removeObject(forKey: refreshKey) }
        }
    }

    var accessTokenExpiresAt: Date? {
        get {
            let value = defaults.double(forKey: expiryKey)
            return value > 0 ? Date(timeIntervalSince1970: value) : nil
        }
        nonmutating set {
            if let newValue { defaults.set(newValue.timeIntervalSince1970, forKey: expiryKey) }
            else { defaults.removeObject(forKey: expiryKey) }
        }
    }

    var isSignedIn: Bool { accessToken != nil || refreshToken != nil }

    var hasUsableAccessToken: Bool {
        guard let token = accessToken, !token.isEmpty else { return false }
        if let expiry = accessTokenExpiresAt { return expiry.timeIntervalSinceNow > 60 }
        return true
    }

    func clear() {
        accessToken = nil
        refreshToken = nil
        accessTokenExpiresAt = nil
    }

    func storeTokens(access: String, refresh: String?, expiresIn: Int?) {
        accessToken = access
        if let refresh { refreshToken = refresh }
        if let expiresIn, expiresIn > 0 {
            accessTokenExpiresAt = Date().addingTimeInterval(TimeInterval(expiresIn))
        } else {
            accessTokenExpiresAt = nil
        }
    }
}

enum StructuredAuthError: LocalizedError, Equatable {
    case missingToken
    case authorizationFailed(String)
    case tokenExchangeFailed(String)
    case refreshFailed(String)

    var errorDescription: String? {
        switch self {
        case .missingToken: return "Structured Cloud 로그인이 필요합니다."
        case .authorizationFailed(let message): return "Structured 로그인에 실패했습니다. \(message)"
        case .tokenExchangeFailed(let message): return "Structured 토큰 교환에 실패했습니다. \(message)"
        case .refreshFailed(let message): return "Structured 토큰 갱신에 실패했습니다. \(message)"
        }
    }
}

/// OAuth helpers shared by the sign-in UI and MCP client refresh path.
enum StructuredOAuth {
    static func authorizationURL(clientID: String, codeChallenge: String, state: String) -> URL {
        var components = URLComponents(url: StructuredAuthStore.authorizeURL, resolvingAgainstBaseURL: false)!
        components.queryItems = [
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "client_id", value: clientID),
            URLQueryItem(name: "redirect_uri", value: StructuredAuthStore.redirectURI.absoluteString),
            URLQueryItem(name: "scope", value: StructuredAuthStore.scope),
            URLQueryItem(name: "code_challenge", value: codeChallenge),
            URLQueryItem(name: "code_challenge_method", value: "S256"),
            URLQueryItem(name: "state", value: state)
        ]
        return components.url!
    }

    static func exchangeCode(
        code: String,
        codeVerifier: String,
        clientID: String,
        session: URLSession = .shared
    ) async throws -> (access: String, refresh: String?, expiresIn: Int?) {
        var request = URLRequest(url: StructuredAuthStore.tokenURL)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        let body = [
            "grant_type": "authorization_code",
            "code": code,
            "redirect_uri": StructuredAuthStore.redirectURI.absoluteString,
            "client_id": clientID,
            "code_verifier": codeVerifier
        ]
        request.httpBody = formEncode(body).data(using: .utf8)
        let (data, response) = try await session.data(for: request)
        return try parseTokenResponse(data: data, response: response, failure: StructuredAuthError.tokenExchangeFailed)
    }

    static func refresh(
        refreshToken: String,
        clientID: String,
        session: URLSession = .shared
    ) async throws -> (access: String, refresh: String?, expiresIn: Int?) {
        var request = URLRequest(url: StructuredAuthStore.tokenURL)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        let body = [
            "grant_type": "refresh_token",
            "refresh_token": refreshToken,
            "client_id": clientID
        ]
        request.httpBody = formEncode(body).data(using: .utf8)
        let (data, response) = try await session.data(for: request)
        return try parseTokenResponse(data: data, response: response, failure: StructuredAuthError.refreshFailed)
    }

    private static func parseTokenResponse(
        data: Data,
        response: URLResponse,
        failure: (String) -> StructuredAuthError
    ) throws -> (access: String, refresh: String?, expiresIn: Int?) {
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        guard (200..<300).contains(code), let access = json["access_token"] as? String, !access.isEmpty else {
            let message = (json["error_description"] as? String)
                ?? (json["msg"] as? String)
                ?? (json["error"] as? String)
                ?? String(data: data, encoding: .utf8)
                ?? "HTTP \(code)"
            throw failure(message)
        }
        let refresh = json["refresh_token"] as? String
        let expiresIn = json["expires_in"] as? Int
        return (access, refresh, expiresIn)
    }

    static func formEncode(_ values: [String: String]) -> String {
        values
            .sorted { $0.key < $1.key }
            .map { key, value in
                let allowed = CharacterSet.urlQueryAllowed.subtracting(CharacterSet(charactersIn: "&=+?"))
                let k = key.addingPercentEncoding(withAllowedCharacters: allowed) ?? key
                let v = value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
                return "\(k)=\(v)"
            }
            .joined(separator: "&")
    }

    static func makePKCE() -> (verifier: String, challenge: String) {
        var bytes = [UInt8](repeating: 0, count: 32)
        #if canImport(Security)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        #else
        for i in bytes.indices { bytes[i] = UInt8.random(in: 0...255) }
        #endif
        let verifier = Data(bytes).base64URLEncodedString()
        let challenge = Data(SHA256.hash(data: Data(verifier.utf8))).base64URLEncodedString()
        return (verifier, challenge)
    }
}

private extension Data {
    func base64URLEncodedString() -> String {
        base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}
