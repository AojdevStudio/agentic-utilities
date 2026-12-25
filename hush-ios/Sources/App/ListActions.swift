import Foundation

/// A copy from the list that did not work.
struct CopyProblem: Identifiable, Equatable {
    let id = UUID()
    let secret: SecretSummary
    let failure: VaultFailure
}

/// Text beside the value that has its own copy action on screen.
enum CopiedText { case key, id, note, organization }

extension AppModel {
    // MARK: Copy

    /// Copies a value without opening the secret. The value goes to the pasteboard and nowhere else.
    /// The last copy wins, also over one from another screen.
    func copyValue(of id: SecretID) async {
        // iOS can be silent about a copy by another app. The copy that waits is over then, and this one counts.
        clipboardChanged()
        guard copying != id, sentDelete?.id != id, let secret = store.phase.catalog?.secret(id) else { return }
        hideCopied()
        // The value before goes now. Its end after 30 seconds would look like a newer copy.
        clipboard.clearIfOwned()
        let request = copyGeneration
        copyStartedAt = clipboard.changeCount
        copying = id
        do throws(VaultFailure) {
            let fetched = try await store.read(id)
            clipboardChanged()
            guard request == copyGeneration else { return }
            // An older version on screen would be marked as copied, and its Copy would bring the old value back.
            if case .loaded(let open) = detail, open.id == id, open != fetched { showDetail(fetched) }
            copy(fetched)
        } catch {
            clipboardChanged()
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
        showCopied(secret.id, revision: secret.revision)
    }

    /// A key or an ID. Neither is secret, so it stays on the pasteboard like any other copied text.
    func copyPlain(_ text: String, as shown: CopiedText? = nil) {
        hideCopied()
        clipboard.copyPlain(text)
        if let shown { showCopied(shown) }
    }

    /// A note can hold something private, so it leaves the pasteboard like a value.
    func copyNote(_ note: String) {
        hideCopied()
        clipboard.copy(note)
        showCopied(.note)
    }

    /// The pasteboard may hold something else now, also from the Copy menu of iOS or another app, which do not
    /// come through here. A copy that waits, or a failure nobody saw yet, is over then. "Copied" goes away
    /// with its value.
    func clipboardChanged() {
        if copying != nil || copyProblem != nil && listAlert != .copy, clipboard.changeCount != copyStartedAt { hideCopied() }
        if copiedSecret != nil, !clipboard.holdsOurs { copiedSecret = nil }
        if copiedText != nil, clipboard.changeCount != copiedTextChange { hideCopied() }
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
