import Observation
import SwiftUI

/// What the root view shows.
enum Route: Equatable {
    case launching
    case connect
    case locked
    case vault(Catalog)
}

/// One fetched secret, owned here and never by the store. Cleared on lock and background.
enum DetailState: Equatable {
    case idle
    case loading(SecretID)
    case loaded(SecretDetail)
    case failed(SecretID, VaultFailure)

    var id: SecretID? {
        switch self {
        case .idle: nil
        case .loading(let id), .failed(let id, _): id
        case .loaded(let detail): detail.id
        }
    }
}

/// The add form. It lives only in memory and is cleared on lock. The background lock keeps it aside
/// in `Unfinished`.
struct Draft: Equatable {
    var key = ""
    var value = ""
    var isValueHidden = false
    var note = ""
    var projectID: ProjectID?
    var invalid: NewSecret.Invalid?
    var failure: VaultFailure?

    var hasTypedText: Bool { !key.isEmpty || !value.isEmpty || !note.isEmpty }

    /// What the last save complained about, until the person fixes that field.
    func openProblem(in catalog: Catalog) -> NewSecret.Invalid? {
        invalid?.isFixed(key: key, value: value, note: note, projectID: projectID, in: catalog) == true ? nil : invalid
    }

    /// Secrets that this add would double. Bitwarden allows it, and then the two rows look the same.
    func sameSecrets(in catalog: Catalog) -> [SecretSummary] {
        let key = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let projectID, !key.isEmpty else { return [] }
        return catalog.secrets.filter { $0.key == key && $0.projectIDs.contains(projectID) }
    }
}

/// What the person was in the middle of when the app went to the background. The next unlock puts it
/// back. It lives only in memory, and no view reads it. It never holds a value from the vault.
struct Unfinished {
    /// Where the work belongs. A token that was replaced during a lock can open another vault.
    let vault: VaultIdentity?
    /// Set when the add form was open.
    var draft: Draft?
    /// Set when the edit form was open.
    var edit: UnfinishedEdit?
    /// Set when the result of a delete was not known.
    var delete: SecretSummary?
    /// Set when the result of a project save was not known.
    var project: ProjectNaming?
    var selection: SecretID?
}

/// What the list can have to say, the most pressing first.
enum ListAlert { case delete, copy, project }

enum Sheet: String, Identifiable {
    case create, edit, settings
    var id: String { rawValue }
}

extension SessionPhase {
    var catalog: Catalog? {
        if case .unlocked(let catalog) = self { catalog } else { nil }
    }
}

/// App state for the views: route, selection, the open detail, the add draft, and sheets.
/// Vault work goes only through `store`. Every async result is checked against a generation
/// so a reply that started before a lock, or before a newer request, never repopulates the screen.
@MainActor @Observable final class AppModel {
    let store: VaultStore

    private(set) var hasRestored = false
    var isReplacingToken = false
    private(set) var isConnecting = false
    var tokenDraft = ""
    private(set) var connectFailure: VaultFailure?
    private(set) var unlockFailure: VaultFailure?
    private(set) var forgetFailure: VaultFailure?

    var query = ""
    var projectFilter: ProjectID?
    var selection: SecretID? {
        didSet {
            guard selection != oldValue else { return }
            isRevealed = false
            if editRequest != selection { editRequest = nil }
            // The labels that say "Copied" belong to the secret from before.
            if selection != oldValue { copiedText = nil }
            if detail.id != selection {
                detailGeneration &+= 1
                detail = .idle
            }
        }
    }
    var detail: DetailState = .idle
    var isRevealed = false
    var copiedSecret: SecretID?
    /// The version of it. The open secret can be read again meanwhile and have another value.
    private var copiedRevision: String?
    /// Counts copied values, so the same one twice is felt twice.
    private(set) var copies = 0
    /// A key, an ID or a note that was copied a moment ago.
    private(set) var copiedText: CopiedText?
    @ObservationIgnored private var copiedTextNotice: Task<Void, Never>?
    /// The clipboard as it was right after that copy.
    @ObservationIgnored private(set) var copiedTextChange = 0
    /// A copy from the list that waits for its value.
    var copying: SecretID?
    /// Bumped by every copy and by a lock, so a value that arrives later is dropped.
    @ObservationIgnored var copyGeneration: UInt64 = 0
    /// The state of the pasteboard when the last copy from the list began.
    @ObservationIgnored var copyStartedAt = 0
    var copyProblem: CopyProblem? { didSet { updateListAlert() } }
    var visibleCopyProblem: CopyProblem? {
        get { listAlert == .copy ? copyProblem : nil }
        set { copyProblem = newValue }
    }
    var pins: Set<SecretID> { didSet { pinStore.save(pins) } }

    var sheet: Sheet? {
        didSet {
            // An Edit that still waits for its secret gives way to whatever the person opened since.
            defer { updateListAlert() }
            if sheet != oldValue {
                sheetGeneration &+= 1
                isAskingToDiscard = false
                isAskingToGenerate = false
                // The question of a form goes with the form.
                if projectNaming?.place != .list { isNamingProject = false }
                // The form that would show it is gone, so the list does.
                projectProblem?.naming.place = .list
            }
            guard sheet != nil else { return }
            editRequest = nil
        }
    }
    /// Bumped when a sheet opens or closes, so an answer knows whether its form is still the open one.
    @ObservationIgnored private(set) var sheetGeneration: UInt64 = 0
    /// The `sheetGeneration` that the question for a project name was asked in.
    @ObservationIgnored var projectNamingSheet: UInt64 = 0
    var draft = Draft()
    var isSaving = false
    var edit: EditDraft?
    /// The form reads the secret again. No write is under way.
    var isCheckingEdit = false
    /// Opens the form when this secret is read. It holds no typed text.
    var editRequest: SecretID?
    /// Bumped when the form closes or reads again, so a late answer is dropped.
    @ObservationIgnored var editGeneration: UInt64 = 0
    /// The secret the delete question is about.
    var deleteTarget: SecretSummary? { didSet { updateListAlert() } }
    var isDeleting = false
    var deleteProblem: DeleteProblem? { didSet { updateListAlert() } }
    /// Set by the sheet itself. A sheet that closed before it came up never was on screen, and iOS then
    /// does not report that it closed.
    var isSheetOnScreen = false { didSet { updateListAlert() } }
    var isSheetGone: Bool { sheet == nil && !isSheetOnScreen }
    /// The answer that the list shows now. iOS shows one alert at a time and drops one that comes up behind
    /// a sheet or beside another. So this one stays until the person dismisses it, and then the next follows.
    private(set) var listAlert: ListAlert?
    var visibleDeleteProblem: DeleteProblem? {
        get { listAlert == .delete ? deleteProblem : nil }
        set { deleteProblem = newValue }
    }
    /// A delete that waits for its reply.
    var sentDelete: SecretSummary?
    /// Saves that wait for their reply. A lock does not call them back, so it does not clear this.
    /// It counts, because a second save of one secret can leave before the first reply is in.
    @ObservationIgnored var savesOnTheWay: [SecretID: Int] = [:]
    /// Deletes that wait for their reply, also across a lock.
    var deletesOnTheWay: Set<SecretID> = []
    /// Projects whose reply is not in, each with its vault. A lock does not call them back, so they stay here.
    @ObservationIgnored var projectsOnTheWay: [RunningProject] = []
    var projectNaming: ProjectNaming?
    var isNamingProject = false { didSet { updateListAlert() } }
    var projectProblem: ProjectProblem? { didSet { updateListAlert() } }
    var sentProject: SentProject?
    /// The unknown project that is looked for right now. A lock meanwhile keeps its name.
    var checkedProject: SentProject?
    /// Cancel asks about typed text. An answer to a project waits for that.
    var isAskingToDiscard = false
    /// Generate asks before it replaces typed text. Save and an answer to a project wait for that too.
    var isAskingToGenerate = false
    private(set) var isRefreshing = false
    private(set) var vaultFailure: VaultFailure?

    @ObservationIgnored let clipboard: Clipboard
    @ObservationIgnored private let pinStore: PinStore
    /// Takes "Copied" away when the pasteboard drops the value.
    @ObservationIgnored private var copiedNotice: Task<Void, Never>?
    /// The scene is on screen. The device prompt fails when it is not.
    @ObservationIgnored private var isActive = false
    /// The prompt may show by itself once per visit, so a cancelled prompt cannot loop.
    @ObservationIgnored private var canPromptByItself = true
    @ObservationIgnored var unfinished: Unfinished?
    /// Bumped whenever the vault view is cleared. Every async call compares against it.
    @ObservationIgnored private(set) var epoch: UInt64 = 0
    /// Bumped for each detail request, so read A finishing after read B is dropped.
    @ObservationIgnored private var detailGeneration: UInt64 = 0

    init(store: VaultStore, clipboard: Clipboard = Clipboard(), pinStore: PinStore = PinStore()) {
        self.store = store
        self.clipboard = clipboard
        self.pinStore = pinStore
        pins = pinStore.load()
    }

    var route: Route {
        guard hasRestored else { return .launching }
        switch store.phase {
        case .disconnected: return .connect
        case .locked: return isReplacingToken ? .connect : .locked
        case .unlocking: return isConnecting ? .connect : .locked
        case .unlocked(let catalog): return .vault(catalog)
        }
    }

    // MARK: Session

    func restore() async {
        await store.restore()
        // The app can stop after Forget deleted the token and before the pins were gone.
        if store.phase == .disconnected { pins = [] }
        hasRestored = true
        await unlockByItself()
    }

    /// Shows the device prompt without a tap when a saved token is locked. The user's own Lock stays
    /// locked until they leave the app.
    func unlockByItself() async {
        guard isActive, hasRestored, canPromptByItself, !isReplacingToken, store.phase == .locked else { return }
        canPromptByItself = false
        await unlock()
    }

    /// Connects with the typed token. Returns true on success so the view can remember the region.
    func connect(region: Region) async -> Bool {
        let token = tokenDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty, !isConnecting else { return false }
        let started = epoch
        isConnecting = true
        connectFailure = nil
        defer { if started == epoch { isConnecting = false } }
        do throws(VaultFailure) {
            try await store.connect(token: token, region: region)
            // The unfinished work belongs to the old token. Until the new one is saved, it can still come back.
            unfinished = nil
            guard started == epoch else { return false }
            tokenDraft = ""
            isReplacingToken = false
            unlockFailure = nil
            canPromptByItself = false
            dropStrayPins()
            return true
        } catch {
            if started == epoch { connectFailure = error }
            return false
        }
    }

    func unlock() async {
        let started = epoch
        unlockFailure = nil
        forgetFailure = nil
        do throws(VaultFailure) {
            try await store.unlock()
            dropStrayPins()
            if resumeUnfinished() { await readHeldEdit() }
        } catch {
            if started == epoch { unlockFailure = error }
        }
    }

    func beginReplacingToken() {
        tokenDraft = ""
        connectFailure = nil
        isReplacingToken = true
    }

    /// From Settings. The vault of the old token closes first, as with the Lock button.
    func replaceToken() {
        lock()
        beginReplacingToken()
    }

    func cancelReplacingToken() {
        tokenDraft = ""
        connectFailure = nil
        isReplacingToken = false
    }

    func forget() async {
        forgetFailure = nil
        lock()
        do throws(VaultFailure) {
            try await store.forget()
            // Until here the token can still be used, and then an unknown delete still needs its name.
            unfinished = nil
            isReplacingToken = false
            unlockFailure = nil
            pins = []
        } catch {
            forgetFailure = error
        }
    }

    /// Locks now. Drops the detail, both drafts, sheets, and our clipboard value.
    func lock() {
        canPromptByItself = false
        // The typed text goes. A delete or a project that may still arrive keeps its name for the unlock.
        unfinished = (currentWork ?? unfinished).map { Unfinished(vault: $0.vault, delete: $0.delete, project: $0.project) }
        store.lock()
        clearVault()
    }

    /// Scene went to the background. Release the copied value to its system expiry, so another app
    /// can paste it. Then lock and clear every secret on screen. Unfinished input waits for the unlock.
    func enterBackground() {
        clipboard.release()
        let waiting = currentWork ?? unfinished
        // The connect screen shows nothing from a vault, so a half-typed token can stay in its field.
        let isTypingToken = route == .connect && !isConnecting
        lock()
        unfinished = waiting
        isActive = false
        canPromptByItself = true
        if !isTypingToken {
            tokenDraft = ""
            isReplacingToken = false
        }
        isConnecting = false
        connectFailure = nil
    }

    /// A save that still waits for an earlier request has not left, so its form comes back after the unlock.
    private var isDraftUnsent: Bool { sheet == .create && (!isSaving || store.pendingCreate == nil) }

    /// Nil while locked. A save that already left is not unfinished: its result is unknown, and
    /// `pendingCreate` tracks it.
    private var currentWork: Unfinished? {
        guard store.phase.catalog != nil else { return nil }
        var editing: UnfinishedEdit?
        if sheet == .edit, let edit {
            editing = UnfinishedEdit(id: edit.id, patch: edit.patch)
            // Unlike an add, an edit can be checked after the unlock: the secret has an ID to read.
            if isSaving { editing?.patch.isUnconfirmed = true }
        }
        let unknownDelete = sentDelete ?? deleteProblem.flatMap { $0.failure == nil ? $0.secret : nil }
        let unknownProject = (sentProject ?? checkedProject).map(placed)
            ?? projectProblem.flatMap { $0.reason == .unconfirmed ? $0.naming : nil }
        return Unfinished(
            vault: store.vaultIdentity, draft: isDraftUnsent ? draft : nil, edit: editing, delete: unknownDelete,
            project: unknownProject, selection: selection
        )
    }

    /// True when an edit came back and needs a read.
    private func resumeUnfinished() -> Bool {
        guard let work = unfinished, let catalog = store.phase.catalog else { return false }
        unfinished = nil
        guard work.vault == store.vaultIdentity else { return false }
        // Runs last, when it is clear which form came back.
        defer { resumeProject(work.project, in: catalog) }
        // Gone from the list means the delete worked. Otherwise it may still be on its way.
        if let secret = work.delete, catalog.secret(secret.id) != nil {
            deleteProblem = DeleteProblem(secret: secret, failure: nil)
        }
        if let editing = work.edit {
            resume(editing, in: catalog)
            return true
        }
        if let id = work.selection, catalog.secret(id) != nil { selection = id }
        guard var draft = work.draft else { return false }
        if let project = draft.projectID, catalog.project(project) == nil {
            draft.projectID = nil
            draft.invalid = .unknownProject
        }
        self.draft = draft
        sheet = .create
        return false
    }

    /// A project that the vault does not show yet may still be on its way.
    private func resumeProject(_ project: ProjectNaming?, in catalog: Catalog) {
        guard var naming = project, !naming.isDone(in: catalog) else { return }
        // A question of the list waits there. It is not about the form that came back.
        let form: ProjectNaming.Place = switch sheet {
        case .create: .add
        case .edit: .edit
        case .settings, nil: .list
        }
        if naming.place != form { naming.place = .list }
        projectProblem = ProjectProblem(naming: naming, reason: .unconfirmed)
    }

    /// Scene is on its way out, or covered by a system prompt. Do not start a prompt now. It would fail
    /// and use up this visit's one.
    func resignActive() {
        isActive = false
    }

    /// Scene is active again. Take back a copied value that is still on the pasteboard, so Lock clears it.
    func enterForeground() {
        isActive = true
        clipboard.reclaim()
        clipboardChanged()
    }

    /// Drops everything that came from an unlocked session. Also called when the store locks itself.
    func clearVault() {
        clipboard.clearIfOwned()
        epoch &+= 1
        detailGeneration &+= 1
        sheet = nil
        isSheetOnScreen = false
        draft = Draft()
        isSaving = false
        edit = nil
        editRequest = nil
        editGeneration &+= 1
        isCheckingEdit = false
        deleteTarget = nil
        isDeleting = false
        sentDelete = nil
        deleteProblem = nil
        isRefreshing = false
        hideCopied()
        copyProblem = nil
        projectNaming = nil
        isNamingProject = false
        projectProblem = nil
        sentProject = nil
        checkedProject = nil
        vaultFailure = nil
        selection = nil
        detail = .idle
        isRevealed = false
    }

    /// The one place that decides what comes up over the list. A sheet goes first, then a question that the
    /// person opened, then the answers, one at a time. An edit form that waits for its secret comes last.
    private func updateListAlert() {
        // A failed copy that waited is out of date once something else was copied, also by another app.
        let isCopyCurrent = listAlert == .copy || clipboard.changeCount == copyStartedAt
        let waiting: [ListAlert?] = [
            deleteProblem == nil ? nil : .delete, copyProblem != nil && isCopyCurrent ? .copy : nil,
            projectProblem?.naming.place == .list ? .project : nil,
        ]
        if !isSheetGone || isAskingOnList {
            listAlert = nil
        } else if listAlert == nil || !waiting.contains(listAlert) {
            listAlert = waiting.compactMap(\.self).first
        }
        // Not in the same moment: a tap on "Try again" first clears the answer and then asks its question.
        if editRequest != nil { Task { [weak self] in self?.openRequestedEdit() } }
    }

    /// The delete question or the question for a project name.
    var isAskingOnList: Bool { deleteTarget != nil || (isNamingProject && projectNaming?.place == .list) }

    // MARK: Vault

    /// True once this call brought in a new list.
    @discardableResult func refresh() async -> Bool {
        guard !isRefreshing else { return false }
        let started = epoch
        isRefreshing = true
        defer { if started == epoch { isRefreshing = false } }
        do throws(VaultFailure) {
            try await store.refresh()
            guard started == epoch else { return false }
            vaultFailure = nil
            dropStrayPins()
            if let filter = projectFilter, let catalog = store.phase.catalog, catalog.project(filter) == nil {
                projectFilter = nil
            }
            if let id = selection, store.phase.catalog?.secret(id) == nil { selection = nil }
            await reloadOpenSecret()
            return true
        } catch {
            if started == epoch { vaultFailure = error }
            return false
        }
    }

    /// The open secret can be older than the list. A newer version comes in masked. A form stays alone.
    private func reloadOpenSecret() async {
        guard sheet == nil, case .loaded(let old) = detail else { return }
        let request = detailGeneration
        do throws(VaultFailure) {
            let fetched = try await store.read(old.id)
            guard request == detailGeneration, selection == old.id, sheet == nil, fetched != old else { return }
            showDetail(fetched)
        } catch {
            guard request == detailGeneration, selection == old.id, sheet == nil, error == .missing else { return }
            detail = .failed(old.id, error)
            isRevealed = false
            if copiedSecret == old.id { copiedSecret = nil }
        }
    }

    /// Puts a fetched or written secret on screen, masked.
    func showDetail(_ fetched: SecretDetail) {
        detailGeneration &+= 1
        detail = .loaded(fetched)
        isRevealed = false
        // The copy is of the version before. Another row keeps its mark.
        if copiedSecret == fetched.id { copiedSecret = nil }
        copiedText = nil
    }

    /// Fetches the selected secret on demand. Skips the fetch when it is already on screen.
    func loadDetail(_ id: SecretID) async {
        if case .loaded(let current) = detail, current.id == id { return }
        detailGeneration &+= 1
        let request = detailGeneration
        detail = .loading(id)
        isRevealed = false
        do throws(VaultFailure) {
            let fetched = try await store.read(id)
            guard request == detailGeneration, selection == id, !Task.isCancelled else { return }
            detail = .loaded(fetched)
            openRequestedEdit()
        } catch {
            guard request == detailGeneration, selection == id, !Task.isCancelled else { return }
            detail = .failed(id, error)
            // A later Try again only shows the secret. It must not open a form nobody asked for by then.
            editRequest = nil
        }
    }

    func retryDetail() async {
        guard let id = selection else { return }
        detailGeneration &+= 1
        detail = .idle
        await loadDetail(id)
    }

    /// Something else is on the pasteboard now, or will be. A copy that still waits is dropped, and so is
    /// the failure of an older one.
    func hideCopied() {
        copyGeneration &+= 1
        copying = nil
        copyProblem = nil
        copiedNotice?.cancel()
        copiedSecret = nil
        copiedTextNotice?.cancel()
        copiedText = nil
    }

    /// The label of that text says "Copied" for two seconds, or until something else is copied.
    func showCopied(_ text: CopiedText) {
        copiedText = text
        copiedTextChange = clipboard.changeCount
        copiedTextNotice?.cancel()
        copiedTextNotice = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            if !Task.isCancelled { self?.copiedText = nil }
        }
    }

    /// True when the value on the pasteboard is the one of this version.
    func isCopied(_ secret: SecretDetail) -> Bool {
        copiedSecret == secret.id && (copiedRevision ?? secret.revision) == secret.revision
    }

    func showCopied(_ id: SecretID, revision: String? = nil) {
        copiedSecret = id
        copiedRevision = revision
        copies += 1
        copiedNotice?.cancel()
        copiedNotice = Task { [weak self, lifetime = clipboard.lifetime] in
            let end = ContinuousClock.now + lifetime
            // iOS says nothing when another app beside Hush, or another device, copies. So look every second.
            while !Task.isCancelled, self?.copiedSecret == id, ContinuousClock.now < end {
                self?.clipboardChanged()
                try? await Task.sleep(for: min(.seconds(1), end - ContinuousClock.now))
            }
            if !Task.isCancelled, self?.copiedSecret == id { self?.copiedSecret = nil }
        }
    }

    /// A copy from the value editor follows the same rules: this device only, 30 seconds, gone with a lock.
    func copyTyped(_ text: String) {
        hideCopied()
        clipboard.copy(text)
    }

    /// A question or a message about a project is over this form. Cmd-S works beside it, so Save waits.
    func isAsking(in place: ProjectNaming.Place) -> Bool {
        isNamingProject || isAskingToGenerate || projectProblem?.naming.place == place
    }

    // MARK: Add

    /// A keyboard shortcut works beside an alert, and iOS drops a sheet that comes up there.
    var canOpenSheet: Bool { listAlert == nil && !isAskingOnList }

    func openSettings() {
        if canOpenSheet { sheet = .settings }
    }

    func openCreate() {
        guard canOpenSheet, !isDeleting, case .unlocked(let catalog) = store.phase else { return }
        if draft.projectID == nil {
            draft.projectID = projectFilter.flatMap { catalog.project($0)?.id }
                ?? (catalog.projects.count == 1 ? catalog.projects.first?.id : nil)
        }
        draft.failure = nil
        sheet = .create
    }

    /// Every change from the add form comes through here. A late one is dropped, because the save has left.
    func changeDraft<Value>(_ path: WritableKeyPath<Draft, Value>, to value: Value) {
        guard !isSaving else { return }
        draft[keyPath: path] = value
    }

    func cancelCreate() {
        // Save by keyboard can start while the question about typed text is still open.
        guard !isSaving else { return }
        draft = Draft()
        sheet = nil
    }

    /// Moves the typed value and note into the edit form of a secret that exists already.
    func editInstead(_ secret: SecretSummary) async {
        // A second tap comes when the draft is empty already. It must not replace the edit.
        guard sheet == .create, !isSaving, !isDeleteOnTheWay(secret.id), let catalog = store.phase.catalog else { return }
        let patch = SecretPatch(
            target: secret,
            // The same check as in Save. A character can look like a space and still hold an accent.
            note: draft.note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : draft.note,
            value: draft.value.isEmpty ? nil : draft.value,
            isValueHidden: draft.isValueHidden && !draft.value.isEmpty
        )
        draft = Draft()
        resume(UnfinishedEdit(id: secret.id, patch: patch), in: catalog)
        await readHeldEdit()
    }

    /// Validates, then sends the create once. Never retries.
    func saveDraft() async {
        guard !isSaving, !isFormWaitingForProject, !isAsking(in: .add), case .unlocked(let catalog) = store.phase else { return }
        let note = draft.note.isEmpty ? nil : draft.note
        let secret: NewSecret
        do throws(NewSecret.Invalid) {
            secret = try NewSecret(key: draft.key, value: draft.value, note: note, projectID: draft.projectID, in: catalog)
        } catch {
            draft.invalid = error
            return
        }
        draft.invalid = nil
        draft.failure = nil
        let started = epoch
        isSaving = true
        let outcome = await store.create(secret)
        guard started == epoch else { return }
        isSaving = false
        switch outcome {
        case .created(let created):
            draft = Draft()
            sheet = nil
            show(created)
        case .rejected(let failure):
            draft.failure = failure
        case .unconfirmed:
            // The server may have it. Keep key and project for review, drop the value and note.
            draft.value = ""
            draft.isValueHidden = false
            draft.note = ""
            sheet = nil
        }
    }

    func acknowledgePendingCreate() {
        do throws(VaultFailure) {
            try store.acknowledgePendingCreate()
            draft = Draft()
        } catch {
            vaultFailure = error
        }
    }

    /// Opens the secret a write returned, without a second read. The search and the filter clear only
    /// when they would hide it.
    func show(_ written: SecretDetail) {
        let isHidden = store.phase.catalog?.matching(query: query, project: projectFilter)
            .contains { $0.id == written.id } != true
        if isHidden {
            query = ""
            if let filter = projectFilter, written.projectID != filter { projectFilter = nil }
        }
        selection = written.id
        showDetail(written)
    }
}
