import AuthenticationServices
import Foundation
import UIKit

/// Presents an `ASWebAuthenticationSession` for MCP OAuth 2.1 + PKCE sign-in.
@MainActor
final class MCPOAuthWebSession: NSObject, ASWebAuthenticationPresentationContextProviding {
    static let callbackScheme = "ios-local-llm"
    static let redirectURI = "ios-local-llm://mcp-oauth/callback"

    private var activeSession: ASWebAuthenticationSession?

    func cancel() {
        activeSession?.cancel()
        activeSession = nil
    }

    func authorize(url: URL, ephemeral: Bool = true) async throws -> URL {
        // Cancel any prior in-flight browser session so its continuation never leaks.
        cancel()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let session = ASWebAuthenticationSession(
                    url: url,
                    callbackURLScheme: Self.callbackScheme
                ) { [weak self] callbackURL, error in
                    Task { @MainActor in
                        self?.activeSession = nil
                        if let callbackURL {
                            continuation.resume(returning: callbackURL)
                        } else if let asError = error as? ASWebAuthenticationSessionError,
                                  asError.code == .canceledLogin {
                            continuation.resume(throwing: CancellationError())
                        } else if let error {
                            continuation.resume(throwing: error)
                        } else {
                            continuation.resume(throwing: CancellationError())
                        }
                    }
                }
                session.presentationContextProvider = self
                session.prefersEphemeralWebBrowserSession = ephemeral
                self.activeSession = session
                if !session.start() {
                    self.activeSession = nil
                    continuation.resume(throwing: NSError(
                        domain: "MCPOAuthWebSession",
                        code: -1,
                        userInfo: [NSLocalizedDescriptionKey: "Could not start the authentication browser session."]
                    ))
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.cancel()
            }
        }
    }

    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        let scenes = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
        if let active = scenes.first(where: { $0.activationState == .foregroundActive }),
           let window = active.windows.first(where: { $0.isKeyWindow }) ?? active.windows.first {
            return window
        }
        if let inactive = scenes.first(where: { $0.activationState == .foregroundInactive }),
           let window = inactive.windows.first(where: { $0.isKeyWindow }) ?? inactive.windows.first {
            return window
        }
        if let fallback = scenes.first?.windows.first {
            return fallback
        }
        return ASPresentationAnchor()
    }
}
