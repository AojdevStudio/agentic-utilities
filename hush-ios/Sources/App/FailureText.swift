import SwiftUI
import UIKit

/// Where a failure happened. The same failure reads differently on the connect screen and in the vault.
enum FailureContext {
    case connect, unlock, vault, add
}

extension VaultFailure {
    /// Plain words for the user. Never includes raw bridge, SDK, or Keychain text.
    func message(in context: FailureContext) -> String {
        switch self {
        case .invalidInput:
            "Check the values and try again."
        case .invalidToken:
            context == .unlock
                ? "Bitwarden rejected the saved access token. Replace it, or forget it and connect again."
                : "Bitwarden did not accept this access token. Use a machine account access token from Secrets Manager."
        case .authentication:
            context == .vault || context == .add
                ? "Bitwarden ended the session. Lock and unlock to sign in again."
                : "Sign in failed. The token may be expired or revoked, or it belongs to the other region."
        case .permission:
            context == .add
                ? "Your access token cannot save in this project. In Bitwarden, give its machine account write access to the project, then try again."
                : "This machine account does not have access to that project or secret."
        case .network:
            switch context {
            case .connect: "Hush could not reach Bitwarden. Check your connection and the region."
            case .unlock: "Hush could not reach Bitwarden. It keeps no secrets on this device, so it needs a connection to open."
            case .vault, .add: "Hush could not reach Bitwarden. Check your connection, then try again."
            }
        case .locked:
            "Hush locked. Unlock to continue."
        case .notConfigured:
            "No access token is saved on this device. Connect again."
        case .deviceAuthenticationCancelled:
            context == .connect
                ? "Hush did not sign in, because the Face ID or passcode prompt was cancelled."
                : "Unlock was cancelled."
        case .deviceAuthenticationUnavailable:
            "Hush needs a device passcode. Turn on a passcode in Settings, then try again."
        case .deviceAuthenticationFailed:
            "Face ID or passcode did not match. Try again."
        case .createPending:
            "An earlier add is unconfirmed. Refresh and review it before you add another secret."
        case .missing:
            "This secret is no longer in Bitwarden, or your access token can no longer open it."
        case .conflict:
            "This secret changed in Bitwarden after Hush opened it. Nothing was changed."
        case .readOnly:
            "Your access token can read this but not change it. In Bitwarden, give its machine account write access to the project, then try again."
        case .generic:
            "Something went wrong. Try again."
        }
    }

    /// True when the fix is in the Settings app, so the view offers a button to open it.
    var needsSystemSettings: Bool { self == .deviceAuthenticationUnavailable }
}

/// A failure line with an Open Settings button when the fix is a device passcode.
struct FailureMessage: View {
    let failure: VaultFailure
    let context: FailureContext
    @Environment(\.openURL) private var openURL

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(failure.message(in: context), systemImage: "exclamationmark.triangle")
                .foregroundStyle(Color.hushDanger)
            if failure.needsSystemSettings, let url = URL(string: UIApplication.openSettingsURLString) {
                Button("Open Settings") { openURL(url) }
            }
        }
        .accessibilityIdentifier("failure-message")
    }
}

extension NewSecret.Invalid {
    var message: String {
        switch self {
        case .emptyKey: "Enter a key."
        case .emptyValue: "Enter a value."
        case .longKey: "This key is too long. Bitwarden takes \(SecretLimits.key.characters.formatted()) characters, fewer with accents, emoji or other alphabets."
        case .longValue: "This value is too long. Bitwarden takes \(SecretLimits.value.characters.formatted()) characters, fewer with accents, emoji or other alphabets."
        case .longNote: "This note is too long. Bitwarden takes \(SecretLimits.note.characters.formatted()) characters, fewer with accents, emoji or other alphabets."
        case .missingProject: "Choose a project."
        case .unknownProject: "That project is no longer available. Choose another."
        }
    }
}

extension Region {
    var name: String {
        switch self {
        case .us: "United States"
        case .eu: "European Union"
        }
    }

    /// Bitwarden's web app for this region.
    var webVault: URL {
        switch self {
        case .us: URL(string: "https://vault.bitwarden.com")!
        case .eu: URL(string: "https://vault.bitwarden.eu")!
        }
    }

    var shortName: String {
        switch self {
        case .us: "US"
        case .eu: "EU"
        }
    }
}
