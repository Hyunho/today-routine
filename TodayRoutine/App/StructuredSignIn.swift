import Foundation
import AuthenticationServices

#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

/// Starts Structured Cloud OAuth (PKCE) for MCP access and stores tokens.
@MainActor final class StructuredSignInController: NSObject, ASWebAuthenticationPresentationContextProviding {
    private let auth: StructuredAuthStore
    private var session: ASWebAuthenticationSession?

    init(auth: StructuredAuthStore = StructuredAuthStore()) {
        self.auth = auth
    }

    func signIn() async throws {
        let pkce = StructuredOAuth.makePKCE()
        let state = UUID().uuidString
        let url = StructuredOAuth.authorizationURL(
            clientID: auth.clientID,
            codeChallenge: pkce.challenge,
            state: state
        )
        let callback = try await startSession(url: url)
        guard let components = URLComponents(url: callback, resolvingAgainstBaseURL: false) else {
            throw StructuredAuthError.authorizationFailed("잘못된 콜백")
        }
        let items = Dictionary(uniqueKeysWithValues: (components.queryItems ?? []).compactMap { item in
            guard let value = item.value else { return nil }
            return (item.name, value)
        })
        if let error = items["error"] {
            throw StructuredAuthError.authorizationFailed(items["error_description"] ?? error)
        }
        guard let code = items["code"], !code.isEmpty else {
            throw StructuredAuthError.authorizationFailed("authorization code 없음")
        }
        if let returnedState = items["state"], returnedState != state {
            throw StructuredAuthError.authorizationFailed("state 불일치")
        }
        let tokens = try await StructuredOAuth.exchangeCode(
            code: code,
            codeVerifier: pkce.verifier,
            clientID: auth.clientID
        )
        auth.storeTokens(access: tokens.access, refresh: tokens.refresh, expiresIn: tokens.expiresIn)
    }

    func signOut() {
        auth.clear()
    }

    private func startSession(url: URL) async throws -> URL {
        try await withCheckedThrowingContinuation { continuation in
            let session = ASWebAuthenticationSession(
                url: url,
                callbackURLScheme: StructuredAuthStore.redirectURI.scheme
            ) { callback, error in
                if let error {
                    continuation.resume(throwing: StructuredAuthError.authorizationFailed(error.localizedDescription))
                    return
                }
                guard let callback else {
                    continuation.resume(throwing: StructuredAuthError.authorizationFailed("콜백 없음"))
                    return
                }
                continuation.resume(returning: callback)
            }
            session.presentationContextProvider = self
            session.prefersEphemeralWebBrowserSession = false
            self.session = session
            if !session.start() {
                continuation.resume(throwing: StructuredAuthError.authorizationFailed("브라우저를 열 수 없습니다."))
            }
        }
    }

    nonisolated func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        #if os(iOS)
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        if let window = scenes.flatMap(\.windows).first(where: \.isKeyWindow) { return window }
        if let window = scenes.flatMap(\.windows).first { return window }
        return ASPresentationAnchor()
        #elseif os(macOS)
        return NSApplication.shared.keyWindow ?? NSApplication.shared.windows.first ?? ASPresentationAnchor()
        #else
        return ASPresentationAnchor()
        #endif
    }
}
