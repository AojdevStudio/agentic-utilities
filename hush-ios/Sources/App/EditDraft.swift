import Foundation

/// Only what the person changed in the edit form, and the version they changed. It waits in memory
/// while Hush is locked. It holds nothing from the vault that the person did not type.
struct SecretPatch: Equatable {
    var revision: String?
    var key: String?
    var note: String?
    /// The outer nil means unchanged.
    var projectID: ProjectID??
    var value: String?
    /// A save left and its result is unknown.
    var isUnconfirmed = false

    /// Opens the form on the secret as it is.
    static let none = SecretPatch()

    var hasInput: Bool { key != nil || note != nil || projectID != nil || value != nil }
}

/// An edit waiting for a fresh read of its secret.
struct PendingEdit: Equatable {
    let id: SecretID
    var patch: SecretPatch
}

/// Something the person must know before they save again.
enum EditNotice: Equatable {
    case failure(VaultFailure)
    /// A newer version came in under the form. Changed fields are kept and the rest is new.
    case newerVersion
    case unconfirmed
    /// The unconfirmed save did not arrive.
    case notSaved
}

/// The edit form. The stored value is never in it.
struct EditDraft: Equatable {
    let id: SecretID
    private(set) var revision: String
    private(set) var originalKey: String
    private(set) var originalNote: String
    private(set) var originalProjectID: ProjectID?

    var key: String
    var note: String
    var projectID: ProjectID?
    /// Nil keeps the stored value.
    var newValue: String?

    var invalid: NewSecret.Invalid?
    var notice: EditNotice?
    /// Why the check of an unconfirmed save did not work.
    var checkFailure: VaultFailure?

    /// Lays the person's changes over the secret as it is now.
    init(_ detail: SecretDetail, patch: SecretPatch = .none) {
        id = detail.id
        revision = detail.revision
        originalKey = detail.key
        originalNote = detail.note
        originalProjectID = detail.projectID
        key = patch.key ?? detail.key
        note = patch.note ?? detail.note
        projectID = patch.projectID ?? detail.projectID
        newValue = patch.value
        if let base = patch.revision, base != detail.revision { notice = .newerVersion }
    }

    /// The secret is gone. The typed text stays readable, so the person can copy it out.
    init(missing id: SecretID, patch: SecretPatch) {
        self.id = id
        revision = patch.revision ?? ""
        originalKey = ""
        originalNote = ""
        key = patch.key ?? ""
        note = patch.note ?? ""
        projectID = patch.projectID ?? nil
        newValue = patch.value
        notice = .failure(.missing)
    }

    var isChanged: Bool {
        key != originalKey || note != originalNote || projectID != originalProjectID || newValue != nil
    }

    var isUnconfirmed: Bool { notice == .unconfirmed }

    var patch: SecretPatch {
        SecretPatch(
            revision: revision,
            key: key == originalKey ? nil : key,
            note: note == originalNote ? nil : note,
            projectID: projectID == originalProjectID ? nil : .some(projectID),
            value: newValue,
            isUnconfirmed: isUnconfirmed
        )
    }

    func validated(in catalog: Catalog) throws(NewSecret.Invalid) -> SecretEdit {
        try SecretEdit(
            id: id, revision: revision, key: key, value: newValue, note: note,
            projectID: projectID, originalProjectID: originalProjectID, in: catalog
        )
    }
}

/// A short answer to a delete that did not go through.
struct DeleteProblem: Identifiable, Equatable {
    let id = UUID()
    let key: String
    /// Nil when the result is unknown.
    let failure: VaultFailure?
}

extension AppModel {
    // MARK: Edit

    /// Opens the form at once when the secret is on screen. Otherwise it opens after the read.
    func beginEdit(_ id: SecretID) {
        guard store.phase.catalog?.secret(id) != nil else { return }
        // Typed text that still waits for this secret opens instead of an empty edit.
        if pendingEdit?.id != id { pendingEdit = PendingEdit(id: id, patch: .none) }
        selection = id
        openPendingEdit()
        // The row can be selected already with a failed read. Nothing else would start a new one.
        if case .failed(id, _) = detail { Task { await retryDetail() } }
    }

    func cancelEdit() {
        edit = nil
        sheet = nil
    }

    /// The sheet can also close by a swipe, which does not clear the draft.
    func sheetClosed() {
        if sheet == nil { edit = nil }
    }

    /// The secret of a waiting edit is gone. The form still opens, so the typed text can be copied out.
    func openPendingEditOfMissingSecret() {
        guard let pending = pendingEdit, pending.id == selection, pending.patch.hasInput else { return }
        pendingEdit = nil
        edit = EditDraft(missing: pending.id, patch: pending.patch)
        sheet = .edit
    }

    /// Opens a waiting edit once its secret is read. A save that was under way is checked first.
    func openPendingEdit() {
        guard let pending = pendingEdit, case .loaded(let detail) = detail, detail.id == pending.id else { return }
        pendingEdit = nil
        present(detail, patch: pending.patch)
    }

    /// Validates, then sends the edit once. Never retries.
    func saveEdit() async {
        guard !isSaving, var draft = edit, !draft.isUnconfirmed, case .unlocked(let catalog) = store.phase else { return }
        let change: SecretEdit
        do throws(NewSecret.Invalid) {
            change = try draft.validated(in: catalog)
        } catch {
            edit?.invalid = error
            return
        }
        guard draft.isChanged else { return cancelEdit() }
        draft.invalid = nil
        draft.notice = nil
        edit = draft
        let started = epoch
        isSaving = true
        let outcome = await store.update(change)
        guard started == epoch else { return }
        switch outcome {
        case .saved(let saved):
            isSaving = false
            finishEdit(with: saved)
        case .rejected(.conflict):
            // Nothing was written. Bring in the newer version under the changes and let the person decide.
            await reread(draft.patch, of: draft.id, started: started)
        case .rejected(let failure):
            isSaving = false
            edit?.notice = .failure(failure)
        case .unconfirmed:
            isSaving = false
            edit?.notice = .unconfirmed
        }
    }

    /// Reads the secret to learn what an unconfirmed save did. It sends no write.
    func checkUnconfirmedEdit() async {
        guard !isSaving, let draft = edit, draft.isUnconfirmed else { return }
        edit?.checkFailure = nil
        let started = epoch
        isSaving = true
        await reread(draft.patch, of: draft.id, started: started)
    }

    private func reread(_ patch: SecretPatch, of id: SecretID, started: UInt64) async {
        do throws(VaultFailure) {
            let current = try await store.read(id)
            guard started == epoch else { return }
            isSaving = false
            showDetail(current)
            present(current, patch: patch)
        } catch {
            guard started == epoch else { return }
            isSaving = false
            // An unknown save stays unknown until a read works. A secret that is gone settles it.
            if patch.isUnconfirmed, error != .missing {
                edit?.checkFailure = error
            } else {
                edit?.notice = .failure(error)
            }
        }
    }

    /// Shows the form over `detail`, or closes it when an unconfirmed save turns out to be in place.
    private func present(_ detail: SecretDetail, patch: SecretPatch) {
        var draft = EditDraft(detail, patch: patch)
        if patch.isUnconfirmed {
            if let catalog = store.phase.catalog, let change = try? draft.validated(in: catalog), change.matches(detail) {
                return finishEdit(with: detail)
            }
            if draft.notice == nil { draft.notice = .notSaved }
        }
        edit = draft
        sheet = .edit
    }

    private func finishEdit(with saved: SecretDetail) {
        cancelEdit()
        show(saved)
    }

    // MARK: Delete

    /// Asks first. The question names the secret and its project.
    func askToDelete(_ id: SecretID) {
        guard !isDeleting else { return }
        deleteTarget = store.phase.catalog?.secret(id)
    }

    /// Sends the delete once. Never retries.
    func delete(_ secret: SecretSummary) async {
        guard !isDeleting else { return }
        let started = epoch
        isDeleting = true
        let outcome = await store.delete(secret)
        guard started == epoch else { return }
        defer { if started == epoch { isDeleting = false } }
        switch outcome {
        case .deleted:
            if selection == secret.id { selection = nil }
        case .rejected(let failure):
            // The list and the open secret were out of date. Show what is there now.
            if failure == .missing || failure == .conflict { await refresh() }
            guard started == epoch else { return }
            deleteProblem = DeleteProblem(key: secret.key, failure: failure)
        case .unconfirmed:
            deleteProblem = DeleteProblem(key: secret.key, failure: nil)
        }
    }
}
