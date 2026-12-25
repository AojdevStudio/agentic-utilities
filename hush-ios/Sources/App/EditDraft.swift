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
}

/// An unfinished edit, put aside while Hush is locked.
struct UnfinishedEdit: Equatable {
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
    /// Set after an unlock, until the secret is read again. The form shows the typed text and waits.
    private(set) var heldPatch: SecretPatch?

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

    /// Shows typed text without the secret itself. `known` is its row in the list, if it still has one.
    private init(_ id: SecretID, known: SecretSummary?, patch: SecretPatch) {
        self.id = id
        revision = patch.revision ?? ""
        originalKey = known?.key ?? ""
        originalNote = ""
        originalProjectID = known?.projectIDs.first
        key = patch.key ?? originalKey
        note = patch.note ?? ""
        projectID = patch.projectID ?? originalProjectID
        newValue = patch.value
    }

    /// The form right after an unlock. It opens at once, so typed text never waits out of sight.
    static func held(_ edit: UnfinishedEdit, known: SecretSummary?) -> EditDraft {
        var draft = EditDraft(edit.id, known: known, patch: edit.patch)
        draft.heldPatch = edit.patch
        return draft
    }

    /// The secret is gone. The typed text stays, so the person can copy it out.
    static func missing(_ id: SecretID, known: SecretSummary?, patch: SecretPatch) -> EditDraft {
        var draft = EditDraft(id, known: known, patch: patch)
        draft.notice = .failure(.missing)
        return draft
    }

    /// `==` also calls two different spellings of one accented letter equal.
    private static func same(_ typed: String, _ original: String) -> Bool { typed.utf8.elementsEqual(original.utf8) }

    var isChanged: Bool {
        !Self.same(key, originalKey) || !Self.same(note, originalNote) || projectID != originalProjectID || newValue != nil
    }

    /// What the last save complained about, until the person fixes that field.
    var openProblem: NewSecret.Invalid? {
        switch invalid {
        case .emptyKey where !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty: nil
        case .emptyValue where newValue?.isEmpty != true: nil
        case .missingProject where projectID != nil: nil
        default: invalid
        }
    }

    var isUnconfirmed: Bool { notice == .unconfirmed }

    var canSave: Bool {
        isChanged && heldPatch == nil && !isUnconfirmed && notice != .failure(.missing)
    }

    var patch: SecretPatch {
        // Without the secret, the form cannot tell what changed.
        heldPatch ?? SecretPatch(
            revision: revision,
            key: Self.same(key, originalKey) ? nil : key,
            note: Self.same(note, originalNote) ? nil : note,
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
        editRequest = id
        selection = id
        openRequestedEdit()
        // The row can be selected already with a failed read. Nothing else would start a new one.
        if case .failed(id, _) = detail { Task { await retryDetail() } }
    }

    func openRequestedEdit() {
        guard let id = editRequest, case .loaded(let detail) = detail, detail.id == id else { return }
        editRequest = nil
        // On a wide screen the person can open another sheet while the secret loads. That one stays.
        guard sheet == nil else { return }
        present(detail, patch: .none)
    }

    /// A save that left, or one that is still checked, compares with the form. It must hold what was sent.
    var isEditFrozen: Bool {
        isSaving || isCheckingEdit || edit?.isUnconfirmed == true || edit?.heldPatch != nil
    }

    /// Every change from the form comes through here. A late one is dropped, not kept beside the save.
    func changeEdit<Value>(_ path: WritableKeyPath<EditDraft, Value>, to value: Value) {
        guard !isEditFrozen else { return }
        edit?[keyPath: path] = value
    }

    func cancelEdit() {
        editGeneration &+= 1
        isCheckingEdit = false
        edit = nil
        if sheet == .edit { sheet = nil }
    }

    /// The sheet can also close by a swipe, which does not clear the draft.
    func sheetClosed() {
        if sheet != .edit, edit != nil { cancelEdit() }
    }

    /// Brings an unfinished edit back after the unlock, in an open form.
    func resume(_ unfinished: UnfinishedEdit, in catalog: Catalog) {
        let known = catalog.secret(unfinished.id)
        if known != nil { selection = unfinished.id }
        edit = known == nil
            ? .missing(unfinished.id, known: nil, patch: unfinished.patch)
            : .held(unfinished, known: known)
        sheet = .edit
    }

    /// Reads the secret for a form that came back after an unlock.
    func readHeldEdit() async {
        guard !isCheckingEdit, let draft = edit, let patch = draft.heldPatch else { return }
        edit?.notice = nil
        await reread(patch, of: draft.id)
    }

    /// Validates, then sends the edit once. Never retries.
    func saveEdit() async {
        guard !isSaving, !isCheckingEdit, var draft = edit, draft.canSave, case .unlocked(let catalog) = store.phase else { return }
        let change: SecretEdit
        do throws(NewSecret.Invalid) {
            change = try draft.validated(in: catalog)
        } catch {
            edit?.invalid = error
            return
        }
        draft.invalid = nil
        draft.notice = nil
        edit = draft
        let started = epoch
        isSaving = true
        let outcome = await store.update(change)
        guard started == epoch else { return }
        isSaving = false
        switch outcome {
        case .saved(let saved):
            finishEdit(with: saved)
        case .rejected(.conflict):
            // Nothing was written. Bring in the newer version under the changes and let the person decide.
            await reread(draft.patch, of: draft.id)
        case .rejected(let failure):
            edit?.notice = .failure(failure)
        case .unconfirmed:
            edit?.notice = .unconfirmed
        }
    }

    /// Reads the secret to learn what an unconfirmed save did. It sends no write.
    func checkUnconfirmedEdit() async {
        guard !isSaving, !isCheckingEdit, let draft = edit, draft.isUnconfirmed else { return }
        edit?.checkFailure = nil
        await reread(draft.patch, of: draft.id)
    }

    /// Lays `patch` over a fresh read. The person can cancel the form meanwhile, and then the answer is dropped.
    private func reread(_ patch: SecretPatch, of id: SecretID) async {
        editGeneration &+= 1
        let (started, request) = (epoch, editGeneration)
        isCheckingEdit = true
        do throws(VaultFailure) {
            let current = try await store.read(id)
            guard started == epoch, request == editGeneration else { return }
            isCheckingEdit = false
            showDetail(current)
            present(current, patch: patch)
        } catch {
            guard started == epoch, request == editGeneration else { return }
            isCheckingEdit = false
            if error == .missing {
                edit = .missing(id, known: store.phase.catalog?.secret(id), patch: patch)
            } else if edit?.isUnconfirmed == true {
                // An unknown save stays unknown until a read works.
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
