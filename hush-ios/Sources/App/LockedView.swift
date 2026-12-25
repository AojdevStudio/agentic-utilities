import SwiftUI

/// A token is saved. The device prompt shows by itself once per visit. Unlock is the way back in after
/// a cancelled prompt or the user's own Lock.
struct LockedView: View {
    @Bindable var model: AppModel
    @State private var confirmingForget = false

    private var isUnlocking: Bool { model.store.phase == .unlocking }
    private var isOffline: Bool { model.unlockFailure == .network }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    VStack(alignment: .leading, spacing: 8) {
                        HushWordmark()
                        Text("Locked").foregroundStyle(Color.hushSecondary)
                    }
                    .listRowBackground(Color.clear)
                    // The section clips its rows to a rounded shape. The side insets keep the text clear of it.
                    .listRowInsets(EdgeInsets(top: 0, leading: 20, bottom: 0, trailing: 20))
                }

                Section {
                    Button {
                        Task { await model.unlock() }
                    } label: {
                        Label(
                            isUnlocking ? "Unlocking" : isOffline ? "Try again" : "Unlock",
                            systemImage: isOffline ? "arrow.clockwise" : "faceid"
                        )
                            .frame(maxWidth: .infinity)
                    }
                    .hushFilledButton()
                    .disabled(isUnlocking)
                    .keyboardShortcut(.defaultAction)
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets())
                    .accessibilityIdentifier("unlock-button")
                }

                if let failure = model.unlockFailure {
                    Section { FailureMessage(failure: failure, context: .unlock) }
                }
                if let failure = model.forgetFailure {
                    Section { FailureMessage(failure: failure, context: .unlock) }
                }

                if let attempt = model.store.pendingCreate {
                    Section { PendingCreateNotice(attempt: attempt) }
                }

                Section {
                    Button("Replace access token") { model.beginReplacingToken() }
                        .disabled(isUnlocking)
                        .accessibilityIdentifier("replace-token-button")
                    Button("Forget saved token", role: .destructive) { confirmingForget = true }
                        .foregroundStyle(isUnlocking ? Color.hushSecondary : Color.hushDanger)
                        .disabled(isUnlocking)
                        .accessibilityIdentifier("forget-button")
                }
            }
            .hushListBackground()
            .confirmationDialog("Forget the saved token?", isPresented: $confirmingForget, titleVisibility: .visible) {
                Button("Forget", role: .destructive) { Task { await model.forget() } }
            } message: {
                Text("Hush deletes the token from this device. Secrets in Bitwarden do not change.")
            }
        }
    }
}
