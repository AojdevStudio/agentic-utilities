import Foundation

/// Only what the person changed in the edit form, and the version they changed. It waits in memory
/// while Hush is locked. It holds nothing from the vault that the person did not type, apart from the
/// row they picked.
struct SecretPatch: Equatable {
    /// The row the person chose by its key and project. The list can be older than the vault.
    var target: SecretSummary?
    var revision: String?
    var key: String?
    var note: String?
    /// The outer nil means unchanged.
    var projectID: ProjectID??
    var value: String?
    var isValueHidden = false
    /// A save left and its result is unknown.
    var isUnconfirmed = false

    var hasTypedText: Bool { key != nil || note != nil || projectID != nil || value?.isEmpty == false }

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
    /// The secret has another key or project than the row the person chose.
    case otherThanChosen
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
    var newValue: String? {
        didSet { if newValue == nil { isValueHidden = false } }
    }
    var isValueHidden = false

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
        isValueHidden = patch.isValueHidden
        if let base = patch.revision, base != detail.revision { notice = .newerVersion }
        if let target = patch.target, !Self.same(target.key, detail.key) || target.projectIDs.first != detail.projectID {
            notice = .otherThanChosen
        }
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
        isValueHidden = patch.isValueHidden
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

    /// Other secrets with this key in the chosen project, once the person changed one of the two.
    func sameSecrets(in catalog: Catalog) -> [SecretSummary] {
        guard let projectID, !Self.same(key, originalKey) || projectID != originalProjectID else { return [] }
        let typed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        return catalog.secrets.filter { $0.id != id && $0.key == typed && $0.projectIDs.contains(projectID) }
    }

    /// What the last save complained about, until the person fixes that field.
    func openProblem(in catalog: Catalog) -> NewSecret.Invalid? {
        // The project it already had, or none, is always a valid one to keep.
        if invalid == .unknownProject, projectID == originalProjectID { return nil }
        return invalid?.isFixed(key: key, value: newValue, note: note, projectID: projectID, in: catalog) == true ? nil : invalid
    }

    var isUnconfirmed: Bool { notice == .unconfirmed }

    var canSave: Bool {
        isChanged && heldPatch == nil && !isUnconfirmed && notice != .failure(.missing)
    }

    var patch: SecretPatch {
        // Without the secret, the form cannot tell what changed.
        if var heldPatch {
            heldPatch.isValueHidden = isValueHidden
            return heldPatch
        }
        return SecretPatch(
            revision: revision,
            key: Self.same(key, originalKey) ? nil : key,
            note: Self.same(note, originalNote) ? nil : note,
            projectID: projectID == originalProjectID ? nil : .some(projectID),
            value: newValue,
            isValueHidden: isValueHidden,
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
    let secret: SecretSummary
    /// Nil when the result is unknown.
    let failure: VaultFailure?
}

extension AppModel {
    // MARK: Edit

    /// Opens the form at once when the secret is on screen. Otherwise it opens after the read.
    func beginEdit(_ id: SecretID) {
        guard !isDeleting, sheet == nil, let secret = store.phase.catalog?.secret(id) else { return }
        guard !isDeleteOnTheWay(id) else {
            // An older Edit that still waits must not open instead of this one.
            editRequest = nil
            deleteProblem = DeleteProblem(secret: secret, failure: nil)
            return
        }
        editRequest = id
        selection = id
        openRequestedEdit()
        // The row can be selected already with a failed read. Nothing else would start a new one.
        if case .failed(id, _) = detail { Task { await retryDetail() } }
    }

    /// Waits for the read, and until nothing else is on screen. iOS drops a sheet that comes up beside an alert.
    func openRequestedEdit() {
        guard let id = editRequest, isSheetGone, listAlert == nil, !isAskingOnList, store.phase.catalog != nil,
              case .loaded(let detail) = detail, detail.id == id else { return }
        editRequest = nil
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
        guard !isSaving else { return }
        editGeneration &+= 1
        isCheckingEdit = false
        edit = nil
        if sheet == .edit { sheet = nil }
    }

    /// The sheet can also close by a swipe, which does not clear the draft.
    func sheetClosed() {
        isSheetOnScreen = false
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
        guard !isCheckingEdit, let draft = edit, draft.heldPatch != nil else { return }
        edit?.notice = nil
        await reread(draft.patch, of: draft.id)
    }

    /// Validates, then sends the edit once. Never retries.
    func saveEdit() async {
        guard !isSaving, !isCheckingEdit, !isFormWaitingForProject, !isNamingProject, !isAskingToGenerate, var draft = edit, draft.canSave,
              case .unlocked(let catalog) = store.phase else { return }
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
        savesOnTheWay[draft.id, default: 0] += 1
        let outcome = await store.update(change)
        let others = savesOnTheWay[draft.id, default: 1] - 1
        savesOnTheWay[draft.id] = others > 0 ? others : nil
        guard started == epoch else {
            // Hush locked while this waited for its turn. Nothing left, so nothing is unknown.
            if case .rejected = outcome, others == 0, unfinished?.edit?.id == draft.id { unfinished?.edit?.patch.isUnconfirmed = false }
            return
        }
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
        // A save that is still on its way now can arrive after this read looked.
        let isSaveOnTheWay = savesOnTheWay[id, default: 0] > 0
        isCheckingEdit = true
        do throws(VaultFailure) {
            let current = try await store.read(id)
            guard started == epoch, request == editGeneration else { return }
            isCheckingEdit = false
            showDetail(current)
            present(current, patch: withLiveHiding(patch), isSaveOnTheWay: isSaveOnTheWay)
        } catch {
            guard started == epoch, request == editGeneration else { return }
            isCheckingEdit = false
            if error == .missing {
                edit = .missing(id, known: store.phase.catalog?.secret(id), patch: withLiveHiding(patch))
            } else if edit?.isUnconfirmed == true {
                // An unknown save stays unknown until a read works.
                edit?.checkFailure = error
            } else {
                edit?.notice = .failure(error)
            }
        }
    }

    /// The person can tap Hide while the read runs. The newest choice counts.
    private func withLiveHiding(_ patch: SecretPatch) -> SecretPatch {
        var patch = patch
        if let edit { patch.isValueHidden = edit.isValueHidden }
        return patch
    }

    /// Shows the form over `detail`, or closes it when an unconfirmed save turns out to be in place.
    private func present(_ detail: SecretDetail, patch: SecretPatch, isSaveOnTheWay: Bool = false) {
        var draft = EditDraft(detail, patch: patch)
        if patch.isUnconfirmed {
            if let catalog = store.phase.catalog, let change = try? draft.validated(in: catalog), change.matches(detail) {
                return finishEdit(with: detail)
            }
            // A save that left before a lock can still arrive, so an old version proves nothing yet.
            if isSaveOnTheWay || savesOnTheWay[draft.id, default: 0] > 0 {
                draft.notice = .unconfirmed
            } else if draft.notice == nil {
                draft.notice = .notSaved
            }
        }
        edit = draft
        sheet = .edit
    }

    private func finishEdit(with saved: SecretDetail) {
        cancelEdit()
        show(saved)
    }

    // MARK: Delete

    /// A lock does not call a delete back. Until its reply is in, it can still remove this secret.
    func isDeleteOnTheWay(_ id: SecretID) -> Bool { deletesOnTheWay.contains(id) }

    /// Asks first. The question names the secret and its project.
    func askToDelete(_ id: SecretID) {
        guard !isDeleting, let secret = store.phase.catalog?.secret(id) else { return }
        editRequest = nil
        if isDeleteOnTheWay(id) {
            deleteProblem = DeleteProblem(secret: secret, failure: nil)
        } else {
            deleteTarget = secret
        }
    }

    /// Sends the delete once. Never retries.
    func delete(_ secret: SecretSummary) async {
        guard !isDeleting, !isDeleteOnTheWay(secret.id) else { return }
        let started = epoch
        isDeleting = true
        deletesOnTheWay.insert(secret.id)
        // An Edit that still waits for its secret must not open over the answer.
        editRequest = nil
        sentDelete = secret
        let outcome = await store.delete(secret)
        deletesOnTheWay.remove(secret.id)
        guard started == epoch else {
            // Hush locked while this waited for its turn. Nothing left, so nothing is unknown.
            if case .rejected = outcome, unfinished?.delete?.id == secret.id { unfinished?.delete = nil }
            return
        }
        // The reply is in, so a lock from here on must not call this delete unknown.
        sentDelete = nil
        defer { if started == epoch { isDeleting = false } }
        switch outcome {
        case .deleted:
            if selection == secret.id { selection = nil }
            pins.remove(secret.id)
        case .rejected(let failure):
            // The list and the open secret were out of date. Show what is there now.
            if failure == .missing || failure == .conflict { await refresh() }
            guard started == epoch else { return }
            deleteProblem = DeleteProblem(secret: secret, failure: failure)
        case .unconfirmed:
            deleteProblem = DeleteProblem(secret: secret, failure: nil)
        }
    }
}
