import Foundation

/// A copy from the list that did not work.
struct CopyProblem: Identifiable, Equatable {
    let id = UUID()
    let secret: SecretSummary
    let failure: VaultFailure
}

extension AppModel {
    // MARK: Copy

    /// Copies a value without opening the secret. The value goes to the pasteboard and nowhere else.
    /// The last copy wins, also over one from another screen.
    func copyValue(of id: SecretID) async {
        guard copying != id, sentDelete?.id != id, let secret = store.phase.catalog?.secret(id) else { return }
        copyGeneration &+= 1
        // The Copy menu of iOS does not come through here, so the pasteboard itself is asked too.
        let (request, seen) = (copyGeneration, clipboard.changeCount)
        copying = id
        do throws(VaultFailure) {
            let fetched = try await store.read(id)
            guard request == copyGeneration else { return }
            guard seen == clipboard.changeCount else { return copying = nil }
            copy(fetched)
        } catch {
            guard request == copyGeneration else { return }
            copying = nil
            copyProblem = CopyProblem(secret: secret, failure: error)
        }
    }

    /// Copies the value of the open secret.
    func copyValue() {
        guard case .loaded(let current) = detail, current.id == selection else { return }
        copy(current)
    }

    private func copy(_ secret: SecretDetail) {
        hideCopied()
        clipboard.copy(secret.value)
        showCopied(secret.id)
    }

    /// A key or an ID. Neither is secret, so it stays on the pasteboard like any other copied text.
    func copyPlain(_ text: String) {
        hideCopied()
        clipboard.copyPlain(text)
    }

    /// A note can hold something private, so it leaves the pasteboard like a value.
    func copyNote(_ note: String) {
        hideCopied()
        clipboard.copy(note)
    }

    /// Something changed the pasteboard. "Copied" goes away when it holds something else now.
    func clipboardChanged() {
        if copiedSecret != nil, !clipboard.holdsOurs { copiedSecret = nil }
    }

    // MARK: Pins

    func isPinned(_ id: SecretID) -> Bool { pins.contains(id) }

    func togglePin(_ id: SecretID) {
        pins.formSymmetricDifference([id])
    }

    /// Forgets pins of secrets that this vault does not have: deleted elsewhere, or from another account.
    func dropStrayPins() {
        guard let catalog = store.phase.catalog else { return }
        let known = pins.filter { catalog.secret($0) != nil }
        if known != pins { pins = known }
    }
}
