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
    /// The last tap wins.
    func copyValue(of id: SecretID) async {
        guard let secret = store.phase.catalog?.secret(id) else { return }
        if case .loaded(let current) = detail, current.id == id { return copy(current) }
        let started = epoch
        copying = id
        do throws(VaultFailure) {
            let fetched = try await store.read(id)
            guard started == epoch, copying == id else { return }
            copying = nil
            copy(fetched)
        } catch {
            guard started == epoch, copying == id else { return }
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
        // A slower copy that started earlier must not replace this one.
        copying = nil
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

    // MARK: Pins

    func isPinned(_ id: SecretID) -> Bool { pins.contains(id) }

    func togglePin(_ id: SecretID) {
        pins.formSymmetricDifference([id])
    }
}
