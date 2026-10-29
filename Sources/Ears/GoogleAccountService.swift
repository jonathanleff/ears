import AppKit
import Foundation
import GoogleSignIn
import Security

enum GoogleAccountState: Equatable {
    case unconfigured(String)
    case signedOut
    case connecting
    case connected(String)
    case failed(String)
}

enum GoogleAccountError: LocalizedError {
    case missingConfiguration
    case missingPresentingWindow
    case cancelled
    case missingAccount
    case missingAccessToken

    var errorDescription: String? {
        switch self {
        case .missingConfiguration:
            "Google Docs export is unavailable in this build. You can still copy or export a transcript, or choose a synced transcript folder in Settings to save copies through Google Drive for desktop."
        case .missingPresentingWindow:
            "Google Sign-In needs an active Ears window. Open the transcript window and try again."
        case .cancelled:
            "Google Sign-In was cancelled."
        case .missingAccount:
            "Google Sign-In did not return an account. Try connecting again in Settings."
        case .missingAccessToken:
            "Google did not return an access token. Disconnect the account in Settings, then reconnect."
        }
    }
}

@MainActor
final class GoogleAccountService: ObservableObject {
    static let driveFileScope = "https://www.googleapis.com/auth/drive.file"

    @Published private(set) var state: GoogleAccountState

    private let isConfigured: Bool

    init(bundle: Bundle = .main) {
        guard let clientID = bundle.object(forInfoDictionaryKey: "GIDClientID") as? String,
              !clientID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            isConfigured = false
            state = .unconfigured(GoogleAccountError.missingConfiguration.localizedDescription)
            return
        }
        guard Self.hasExpectedCallbackScheme(clientID: clientID, bundle: bundle),
              Self.hasPersistentSignInEntitlement(bundle: bundle) else {
            isConfigured = false
            state = .unconfigured(GoogleAccountError.missingConfiguration.localizedDescription)
            return
        }

        isConfigured = true
        state = .signedOut
        GIDSignIn.sharedInstance.configuration = GIDConfiguration(clientID: clientID)
        restorePreviousSignIn()
    }

    func handle(_ url: URL) -> Bool {
        GIDSignIn.sharedInstance.handle(url)
    }

    func connect(presenting window: NSWindow?) async throws {
        guard isConfigured else { throw GoogleAccountError.missingConfiguration }
        guard let window else { throw GoogleAccountError.missingPresentingWindow }

        state = .connecting
        do {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                GIDSignIn.sharedInstance.signIn(
                    withPresenting: window,
                    hint: nil,
                    additionalScopes: [Self.driveFileScope]
                ) { result, error in
                    if let error {
                        continuation.resume(throwing: error)
                        return
                    }
                    guard result?.user != nil else {
                        continuation.resume(throwing: GoogleAccountError.missingAccount)
                        return
                    }
                    continuation.resume()
                }
            }
            guard let user = GIDSignIn.sharedInstance.currentUser else {
                throw GoogleAccountError.missingAccount
            }
            state = .connected(user.profile?.email ?? "Google account")
        } catch {
            let mapped = mapSignInError(error)
            state = (mapped as? GoogleAccountError) == .cancelled
                ? .signedOut
                : .failed(mapped.localizedDescription)
            throw mapped
        }
    }

    func accessToken(presenting window: NSWindow?) async throws -> String {
        guard isConfigured else { throw GoogleAccountError.missingConfiguration }
        if GIDSignIn.sharedInstance.currentUser == nil {
            try await connect(presenting: window)
        }
        guard let user = GIDSignIn.sharedInstance.currentUser else {
            throw GoogleAccountError.missingAccount
        }

        if !(user.grantedScopes ?? []).contains(Self.driveFileScope) {
            guard let window else { throw GoogleAccountError.missingPresentingWindow }
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                user.addScopes([Self.driveFileScope], presenting: window) { result, error in
                    if let error {
                        continuation.resume(throwing: error)
                        return
                    }
                    guard result?.user != nil else {
                        continuation.resume(throwing: GoogleAccountError.missingAccount)
                        return
                    }
                    continuation.resume()
                }
            }
            if let scopedUser = GIDSignIn.sharedInstance.currentUser {
                state = .connected(scopedUser.profile?.email ?? "Google account")
            }
        }

        let token: String = try await withCheckedThrowingContinuation { continuation in
            user.refreshTokensIfNeeded { refreshedUser, error in
                if let error {
                    continuation.resume(throwing: error)
                    return
                }
                guard let refreshedUser else {
                    continuation.resume(throwing: GoogleAccountError.missingAccount)
                    return
                }
                let token = refreshedUser.accessToken.tokenString
                guard !token.isEmpty else {
                    continuation.resume(throwing: GoogleAccountError.missingAccessToken)
                    return
                }
                continuation.resume(returning: token)
            }
        }
        if let refreshedUser = GIDSignIn.sharedInstance.currentUser {
            state = .connected(refreshedUser.profile?.email ?? "Google account")
        }
        return token
    }

    func disconnect() async throws {
        guard isConfigured else { throw GoogleAccountError.missingConfiguration }
        guard GIDSignIn.sharedInstance.currentUser != nil else {
            GIDSignIn.sharedInstance.signOut()
            state = .signedOut
            return
        }
        state = .connecting
        do {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                GIDSignIn.sharedInstance.disconnect { error in
                    if let error {
                        continuation.resume(throwing: error)
                    } else {
                        continuation.resume()
                    }
                }
            }
            state = .signedOut
        } catch {
            state = .failed(error.localizedDescription)
            throw error
        }
    }

    private func restorePreviousSignIn() {
        GIDSignIn.sharedInstance.restorePreviousSignIn { [weak self] user, error in
            let email = user?.profile?.email
            let restored = user != nil
            let errorDescription = error?.localizedDescription
            let hasNoPreviousSignIn = error.map { error in
                let nsError = error as NSError
                return nsError.domain == kGIDSignInErrorDomain
                    && nsError.code == GIDSignInError.hasNoAuthInKeychain.rawValue
            } ?? false
            Task { @MainActor [weak self] in
                guard let self else { return }
                if restored {
                    self.state = .connected(email ?? "Google account")
                } else if hasNoPreviousSignIn {
                    self.state = .signedOut
                } else if let errorDescription {
                    self.state = .failed(errorDescription)
                } else {
                    self.state = .signedOut
                }
            }
        }
    }

    private func mapSignInError(_ error: Error) -> Error {
        let nsError = error as NSError
        if nsError.domain == kGIDSignInErrorDomain,
           nsError.code == GIDSignInError.canceled.rawValue {
            return GoogleAccountError.cancelled
        }
        return error
    }

    private static func hasExpectedCallbackScheme(clientID: String, bundle: Bundle) -> Bool {
        let reversedClientID = clientID.split(separator: ".").reversed().joined(separator: ".")
        let urlTypes = bundle.object(forInfoDictionaryKey: "CFBundleURLTypes") as? [[String: Any]] ?? []
        let schemes = urlTypes.flatMap { $0["CFBundleURLSchemes"] as? [String] ?? [] }
        return schemes.contains(reversedClientID)
    }

    private static func hasPersistentSignInEntitlement(bundle: Bundle) -> Bool {
        guard let bundleIdentifier = bundle.bundleIdentifier,
              let task = SecTaskCreateFromSelf(nil),
              let groups = SecTaskCopyValueForEntitlement(
                  task,
                  "keychain-access-groups" as CFString,
                  nil
              ) as? [String] else { return false }
        return groups.contains { group in
            group.hasSuffix(".\(bundleIdentifier)") && !group.hasPrefix("TEAM_ID.")
        }
    }
}
