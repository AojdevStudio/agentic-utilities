import Foundation
import os
import Testing
@testable import Hush

/// A vault that behaves like the bridge over Bitwarden: it checks the revision before an edit, and the
/// key and project before a delete.
private final class Vault: Sendable {
    enum Failure: Sendable { case none, code(String), lostBefore, lostAfter }

    struct State: Sendable {
        var secrets = [Fixture.stripeDetail]
        var failure = Failure.none
        var readFailure: String?
        var writes = 0
    }

    let state = OSAllocatedUnfairLock(initialState: State())

    var writes: Int { state.withLock { $0.writes } }
    var stripe: SecretDetail? { state.withLock { $0.secrets.first { $0.id == Fixture.stripe.id } } }
    func fail(_ failure: Failure) { state.withLock { $0.failure = failure } }
    func failReads(_ code: String?) { state.withLock { $0.readFailure = code } }

    /// Someone else writes.
    func change(key: String? = nil, note: String? = nil) {
        state.withLock { state in
            let old = state.secrets[0]
            state.secrets[0] = SecretDetail(
                id: old.id, key: key ?? old.key, value: old.value, note: note ?? old.note,
                projectID: old.projectID, revision: old.revision + "+")
        }
    }

    func empty() { state.withLock { $0.secrets = [] } }

    func reply(_ request: BridgeRequest) -> Data {
        state.withLock { state in
            switch request {
            case .login: return Reply.login()
            case .catalog:
                return Reply.catalog(Catalog(projects: [Fixture.infra, Fixture.cafe], secrets: state.secrets.map(\.summary)))
            case .read(let id):
                if let code = state.readFailure { return Reply.error(code) }
                return state.secrets.first { $0.id == id }.map(Reply.detail) ?? Reply.error("permission")
            case .create: return Reply.error("invalid_request")
            case .update(let edit):
                state.writes += 1
                if case .code(let code) = state.failure { return Reply.error(code) }
                if case .lostBefore = state.failure { return Reply.error("unknown_write") }
                guard let index = state.secrets.firstIndex(where: { $0.id == edit.id }) else { return Reply.error("missing") }
                let old = state.secrets[index]
                guard old.revision == edit.revision else { return Reply.error("conflict") }
                let new = SecretDetail(
                    id: old.id, key: edit.key, value: edit.value ?? old.value, note: edit.note,
                    projectID: edit.projectID, revision: old.revision + "+")
                state.secrets[index] = new
                if case .lostAfter = state.failure { return Reply.error("unknown_write") }
                return Reply.detail(new)
            case .delete(let secret):
                state.writes += 1
                if case .code(let code) = state.failure { return Reply.error(code) }
                guard let index = state.secrets.firstIndex(where: { $0.id == secret.id }) else { return Reply.error("missing") }
                guard state.secrets[index].summary == secret else { return Reply.error("conflict") }
                state.secrets.remove(at: index)
                if case .lostAfter = state.failure { return Reply.error("unknown_write") }
                return Reply.ok(["id": secret.id.rawValue.uuidString])
            }
        }
    }
}

@MainActor @Suite(.serialized, .timeLimit(.minutes(1))) struct EditAndDeleteTests {
    private let vault = Vault()

    /// Unlocked, with the Stripe secret open.
    private func openModel(before: @escaping @Sendable (BridgeRequest) async -> Void = { _ in }) async -> AppModel {
        let vault = vault
        let backend = FakeBackend { request in
            await before(request)
            return vault.reply(request)
        }
        let store = VaultStore(credentials: FakeCredentialStore(saved: Credential(token: "0.test", region: .us)),
                               deviceAuthenticator: FakeDeviceAuthenticator(), makeConnection: backend.factory)
        let model = AppModel(store: store)
        model.enterForeground()
        await model.restore()
        model.selection = Fixture.stripe.id
        await model.loadDetail(Fixture.stripe.id)
        return model
    }

    private func editing() async -> AppModel {
        let model = await openModel()
        model.beginEdit(Fixture.stripe.id)
        return model
    }

    private func leaveAndReturn(_ model: AppModel) async {
        model.enterBackground()
        #expect(model.edit == nil, "the edit is reachable while locked")
        #expect(model.sheet == nil)
        model.enterForeground()
        await model.unlockByItself()
        if let id = model.selection { await model.loadDetail(id) }
    }

    // MARK: Edit

    @Test func aNoteEditKeepsTheValueAndShowsAtOnce() async {
        let model = await editing()
        #expect(model.sheet == .edit)
        model.edit?.note = " rotate monthly \n"
        await model.saveEdit()

        #expect(vault.stripe?.value == Fixture.stripeDetail.value)
        #expect(vault.stripe?.note == "rotate monthly")
        #expect(model.sheet == nil)
        #expect(model.edit == nil)
        guard case .loaded(let shown) = model.detail else { Issue.record("no open secret"); return }
        #expect(shown.note == "rotate monthly")
        #expect(!model.isRevealed)
    }

    @Test func aRenameMoveAndNewValueReachTheListSearchAndFilter() async {
        let model = await editing()
        model.projectFilter = Fixture.cafe.id
        model.query = "stripe"
        model.edit?.key = " PAYMENTS_KEY "
        model.edit?.projectID = Fixture.infra.id
        model.edit?.newValue = "line one\nline two"
        await model.saveEdit()

        let catalog = model.store.phase.catalog
        #expect(catalog?.secret(Fixture.stripe.id)?.key == "PAYMENTS_KEY")
        #expect(catalog?.secret(Fixture.stripe.id)?.projectIDs == [Fixture.infra.id])
        #expect(vault.stripe?.value == "line one\nline two")
        #expect(model.query.isEmpty, "the search hides the saved secret")
        #expect(model.projectFilter == nil, "the filter hides the saved secret")
        #expect(model.selection == Fixture.stripe.id)
    }

    @Test func anEditFromTheListOpensWhenTheSecretIsRead() async {
        let model = await openModel()
        model.selection = nil
        model.beginEdit(Fixture.stripe.id)
        #expect(model.sheet == nil)
        #expect(model.selection == Fixture.stripe.id)
        await model.loadDetail(Fixture.stripe.id)
        #expect(model.sheet == .edit)

        model.cancelEdit()
        model.selection = nil
        model.beginEdit(Fixture.stripe.id)
        model.selection = nil
        model.selection = Fixture.stripe.id
        await model.loadDetail(Fixture.stripe.id)
        #expect(model.sheet == nil, "an edit the person walked away from opened later")
    }

    /// On a wide screen the list stays usable while the secret loads.
    @Test func aLateEditDoesNotReplaceAnotherSheet() async {
        let model = await openModel()
        model.selection = nil
        model.beginEdit(Fixture.stripe.id)
        model.openCreate()
        model.draft.key = "NEW_ONE"
        await model.loadDetail(Fixture.stripe.id)
        #expect(model.sheet == .create)
        #expect(model.draft.key == "NEW_ONE")
        #expect(model.edit == nil)
        model.cancelCreate()
        await model.retryDetail()
        #expect(model.sheet == nil, "the old request came back later")
    }

    @Test func aFailedEditRequestDoesNotOpenLater() async {
        let model = await openModel()
        model.selection = nil
        vault.failReads("network")
        model.beginEdit(Fixture.stripe.id)
        await model.loadDetail(Fixture.stripe.id)
        vault.failReads(nil)
        await model.retryDetail()
        #expect(model.sheet == nil)
    }

    @Test func emptyFieldsAreCaughtBeforeAnyWrite() async {
        let model = await editing()
        model.edit?.key = "  "
        await model.saveEdit()
        #expect(model.edit?.openProblem == .emptyKey)
        model.edit?.key = "KEY"
        #expect(model.edit?.openProblem == nil, "the message outlived the mistake")
        model.edit?.newValue = ""
        await model.saveEdit()
        #expect(model.edit?.openProblem == .emptyValue)
        model.edit?.newValue = "v"
        #expect(model.edit?.openProblem == nil)
        #expect(vault.writes == 0)
    }

    /// The other person changed the note. My new key stays, their note comes in, and nothing is
    /// written until I save again.
    @Test func aNewerVersionIsNeverOverwrittenSilently() async {
        let model = await editing()
        model.edit?.key = "MINE"
        vault.change(note: "theirs")
        await model.saveEdit()

        #expect(vault.stripe?.key == Fixture.stripe.key)
        #expect(model.edit?.notice == .newerVersion)
        #expect(model.edit?.key == "MINE")
        #expect(model.edit?.note == "theirs")

        await model.saveEdit()
        #expect(vault.stripe?.key == "MINE")
        #expect(vault.stripe?.note == "theirs")
        #expect(model.sheet == nil)
    }

    @Test(arguments: [
        ("read_only", VaultFailure.readOnly), ("missing", .missing), ("network", .network), ("authentication", .authentication),
    ])
    func aRefusedEditKeepsTheForm(code: String, failure: VaultFailure) async {
        let model = await editing()
        model.edit?.note = "mine"
        vault.fail(.code(code))
        await model.saveEdit()
        #expect(model.edit?.notice == .failure(failure))
        #expect(model.edit?.note == "mine")
        #expect(model.sheet == .edit)
        #expect(!model.isSaving)
        #expect(vault.writes == 1)
    }

    @Test(arguments: [true, false])
    func anUnknownSaveIsCheckedAndNeverRetried(arrived: Bool) async {
        let model = await editing()
        model.edit?.newValue = "placeholder-new"
        vault.fail(arrived ? .lostAfter : .lostBefore)
        await model.saveEdit()
        #expect(model.edit?.notice == .unconfirmed)
        await model.saveEdit()
        #expect(vault.writes == 1, "a second write left before the check")

        await model.checkUnconfirmedEdit()
        #expect(vault.writes == 1)
        if arrived {
            #expect(model.sheet == nil)
            #expect(model.edit == nil)
        } else {
            #expect(model.edit?.notice == .notSaved)
            #expect(model.edit?.newValue == "placeholder-new")
            vault.fail(.none)
            await model.saveEdit()
            #expect(vault.stripe?.value == "placeholder-new")
        }
    }

    /// The check reads the secret, and the list, the search and the filter must learn from that read.
    @Test func aCheckedRenameAndMoveReachesTheList() async {
        let model = await editing()
        model.projectFilter = Fixture.cafe.id
        model.edit?.key = "RENAMED"
        model.edit?.projectID = Fixture.infra.id
        vault.fail(.lostAfter)
        await model.saveEdit()
        await model.checkUnconfirmedEdit()
        #expect(model.sheet == nil)
        #expect(model.store.phase.catalog?.secret(Fixture.stripe.id)?.key == "RENAMED")
        #expect(model.projectFilter == nil)
        model.askToDelete(Fixture.stripe.id)
        #expect(model.deleteTarget?.key == "RENAMED")
    }

    @Test func aCheckWithoutANetworkSaysSoAndStaysUnknown() async {
        let model = await editing()
        model.edit?.note = "mine"
        vault.fail(.lostAfter)
        await model.saveEdit()
        vault.failReads("network")
        await model.checkUnconfirmedEdit()
        #expect(model.edit?.isUnconfirmed == true)
        #expect(model.edit?.checkFailure == .network)
        vault.failReads(nil)
        await model.checkUnconfirmedEdit()
        #expect(model.sheet == nil)
        #expect(vault.writes == 1)
    }

    @Test func editingARowWhoseReadFailedReadsItAgain() async {
        vault.failReads("network")
        let model = await openModel()
        #expect(model.detail == .failed(Fixture.stripe.id, .network))
        vault.failReads(nil)
        model.beginEdit(Fixture.stripe.id)
        while model.sheet == nil { await Task.yield() }
        #expect(model.sheet == .edit)
    }

    /// The person types on in the moment after Save. The form must keep what was sent, or the check of a
    /// lost reply compares the wrong text.
    @Test func aKeystrokeAfterSaveDoesNotChangeTheForm() async {
        let (sent, gate) = (Gate(), Gate())
        let model = await openModel { request in
            if case .update = request { await sent.open(); await gate.wait() }
        }
        vault.fail(.lostAfter)
        model.beginEdit(Fixture.stripe.id)
        model.changeEdit(\.note, to: "sent")
        async let save: Void = model.saveEdit()
        await sent.wait()
        #expect(model.isEditFrozen)
        model.changeEdit(\.note, to: "sent and more")
        model.changeEdit(\.newValue, to: "")
        #expect(model.edit?.note == "sent")
        #expect(model.edit?.newValue == nil)

        await gate.open()
        await save
        model.changeEdit(\.note, to: "later")
        #expect(model.edit?.note == "sent", "an unconfirmed save is compared with this")
        await model.checkUnconfirmedEdit()
        #expect(model.sheet == nil, "the save arrived")
        #expect(vault.stripe?.note == "sent")
    }

    /// `==` calls these two spellings equal. The form must still see the change.
    @Test func anotherSpellingOfOneLetterIsAChange() throws {
        let stored = SecretDetail(id: Fixture.stripe.id, key: "caf\u{e9}", value: "v", note: "caf\u{e9}", projectID: Fixture.cafe.id, revision: "1")
        var draft = EditDraft(stored)
        #expect(!draft.isChanged)
        draft.key = "cafe\u{301}"
        #expect(draft.isChanged)
        #expect(draft.patch.key != nil)
        #expect(draft.patch.note == nil)
    }

    // MARK: Leave and return

    @Test func leavingWhileEditingKeepsOnlyWhatWasTyped() async {
        let model = await editing()
        model.edit?.key = "HALF_TYPED"
        model.edit?.newValue = "placeholder-half"
        vault.change(note: "changed while away")
        await leaveAndReturn(model)

        #expect(model.sheet == .edit)
        #expect(model.edit?.key == "HALF_TYPED")
        #expect(model.edit?.newValue == "placeholder-half")
        #expect(model.edit?.note == "changed while away")
        #expect(model.edit?.notice == .newerVersion)
    }

    /// No network right after the unlock. The form is open with the typed text, and waits for a read.
    @Test func typedTextStaysOnScreenWhenTheReadFails() async {
        let model = await editing()
        model.edit?.newValue = "placeholder-half"
        model.enterBackground()
        model.enterForeground()
        vault.failReads("network")
        await model.unlockByItself()
        #expect(model.sheet == .edit)
        #expect(model.edit?.newValue == "placeholder-half")
        #expect(model.edit?.key == Fixture.stripe.key)
        #expect(model.edit?.notice == .failure(.network))
        #expect(model.edit?.canSave == false, "nothing is known about the secret yet")
        await model.saveEdit()
        #expect(vault.writes == 0)

        await leaveAndReturn(model)
        #expect(model.edit?.newValue == "placeholder-half", "a second trip lost it")

        vault.failReads(nil)
        await model.readHeldEdit()
        #expect(model.edit?.heldPatch == nil)
        #expect(model.edit?.notice == nil)
        #expect(model.edit?.note == Fixture.stripeDetail.note)
        await model.saveEdit()
        #expect(vault.stripe?.value == "placeholder-half")
        #expect(vault.stripe?.note == Fixture.stripeDetail.note)
    }

    /// The list still had the secret, and the read a moment later did not find it.
    @Test func typedTextOutlivesASecretThatVanishesDuringTheReturn() async {
        let model = await editing()
        model.edit?.newValue = "placeholder-half"
        model.enterBackground()
        model.enterForeground()
        vault.failReads("permission")
        await model.unlockByItself()
        #expect(model.sheet == .edit)
        #expect(model.edit?.newValue == "placeholder-half")
        #expect(model.edit?.notice == .failure(.missing))
        #expect(model.edit?.canSave == false)
    }

    /// Once the form is closed, nothing of the edit is left to come back over other work.
    @Test func aCancelledEditNeverComesBackOverAnAdd() async {
        let model = await editing()
        model.edit?.newValue = "placeholder-half"
        model.enterBackground()
        model.enterForeground()
        vault.failReads("network")
        await model.unlockByItself()
        model.cancelEdit()

        model.openCreate()
        model.draft.key = "NEW_ONE"
        await leaveAndReturn(model)
        #expect(model.sheet == .create)
        #expect(model.draft.key == "NEW_ONE")
        #expect(model.edit == nil)
    }

    /// The person cancels while the secret is read, and opens the form again. The late answer must not
    /// put the old text back.
    @Test func aLateReadDoesNotReopenACancelledForm() async {
        let gate = Gate()
        let holds = OSAllocatedUnfairLock(initialState: false)
        let model = await openModel { request in
            if case .read = request, holds.withLock({ $0 }) { await gate.wait() }
        }
        model.beginEdit(Fixture.stripe.id)
        model.edit?.note = "old text"
        vault.fail(.lostBefore)
        await model.saveEdit()
        holds.withLock { $0 = true }
        let check = Task { await model.checkUnconfirmedEdit() }
        while !model.isCheckingEdit { await Task.yield() }
        model.cancelEdit()
        #expect(model.sheet == nil)
        model.beginEdit(Fixture.stripe.id)
        #expect(model.edit?.note == Fixture.stripeDetail.note)
        holds.withLock { $0 = false }
        await gate.open()
        await check.value
        #expect(model.edit?.note == Fixture.stripeDetail.note)
        #expect(model.edit?.notice == nil)
    }

    @Test func aRowThatWasDeletedDoesNotComeBackThroughARead() async throws {
        let model = await openModel()
        vault.empty()
        await model.refresh()
        #expect(model.store.phase.catalog?.secrets.isEmpty == true)
        vault.state.withLock { $0.secrets = [Fixture.stripeDetail] }
        _ = try await model.store.read(Fixture.stripe.id)
        #expect(model.store.phase.catalog?.secrets.isEmpty == true)
    }

    @Test func aPatchHoldsNothingThePersonDidNotType() {
        var draft = EditDraft(Fixture.stripeDetail)
        #expect(draft.patch == SecretPatch(revision: "1"))
        draft.projectID = Fixture.infra.id
        #expect(draft.patch == SecretPatch(revision: "1", projectID: .some(Fixture.infra.id)))
    }

    /// The write was on its way when the app left. The return checks it and sends nothing.
    @Test(arguments: [true, false])
    func leavingDuringASaveIsCheckedOnReturn(arrived: Bool) async {
        let gate = Gate()
        let isOpen = OSAllocatedUnfairLock(initialState: false)
        let model = await openModel { request in
            if case .update = request, !isOpen.withLock({ $0 }) { await gate.wait() }
        }
        model.beginEdit(Fixture.stripe.id)
        model.edit?.note = "mine"
        if !arrived { vault.fail(.lostBefore) }
        let save = Task { await model.saveEdit() }
        while !model.isSaving { await Task.yield() }
        model.enterBackground()
        isOpen.withLock { $0 = true }
        await gate.open()
        await save.value
        #expect(model.edit == nil)

        model.enterForeground()
        await model.unlockByItself()
        await model.loadDetail(Fixture.stripe.id)
        #expect(vault.writes == 1)
        #expect(model.sheet == (arrived ? nil : .edit))
        #expect(model.edit?.notice == (arrived ? nil : .notSaved))
        #expect(model.edit?.note == (arrived ? nil : "mine"))
    }

    @Test func anEditOfASecretDeletedWhileAwayKeepsTheTypedText() async {
        let model = await editing()
        model.edit?.newValue = "placeholder-half"
        vault.empty()
        await leaveAndReturn(model)
        #expect(model.sheet == .edit)
        #expect(model.edit?.newValue == "placeholder-half")
        #expect(model.edit?.notice == .failure(.missing))
    }

    @Test func lockErasesAnEdit() async {
        let model = await editing()
        model.edit?.newValue = "placeholder-half"
        model.lock()
        await model.unlock()
        #expect(model.sheet == nil)
        #expect(model.edit == nil)
        #expect(model.editRequest == nil)
    }

    // MARK: Delete

    @Test func aDeleteLeavesTheListAndClosesTheSecret() async throws {
        let model = await openModel()
        model.askToDelete(Fixture.stripe.id)
        let target = try #require(model.deleteTarget)
        #expect(vault.writes == 0)
        await model.delete(target)
        #expect(vault.stripe == nil)
        #expect(model.store.phase.catalog?.secrets.isEmpty == true)
        #expect(model.selection == nil)
        #expect(model.detail == .idle)
        #expect(model.deleteProblem == nil)
    }

    @Test func aRenamedSecretIsNotDeletedAndTheListCatchesUp() async {
        let model = await openModel()
        vault.change(key: "RENAMED")
        await model.delete(Fixture.stripe)
        #expect(vault.stripe != nil)
        #expect(model.deleteProblem?.failure == .conflict)
        #expect(model.store.phase.catalog?.secret(Fixture.stripe.id)?.key == "RENAMED")
        guard case .loaded(let shown) = model.detail else { Issue.record("no open secret"); return }
        #expect(shown.key == "RENAMED", "the open secret kept the old name")
        #expect(!model.isDeleting)
        await model.delete(SecretSummary(id: Fixture.stripe.id, key: "RENAMED", projectIDs: [Fixture.cafe.id]))
        #expect(vault.stripe == nil)
    }

    @Test func aSecretDeletedElsewhereLeavesTheList() async {
        let model = await openModel()
        vault.empty()
        await model.delete(Fixture.stripe)
        #expect(model.deleteProblem?.failure == .missing)
        #expect(model.selection == nil)
        #expect(model.store.phase.catalog?.secrets.isEmpty == true)
    }

    @Test(arguments: [("read_only", VaultFailure.readOnly), ("network", .network)])
    func aRefusedDeleteChangesNothing(code: String, failure: VaultFailure) async {
        let model = await openModel()
        vault.fail(.code(code))
        await model.delete(Fixture.stripe)
        #expect(model.deleteProblem?.failure == failure)
        #expect(model.selection == Fixture.stripe.id)
        #expect(model.store.phase.catalog?.secret(Fixture.stripe.id) != nil)
    }

    @Test func anUnknownDeleteIsReportedAndARefreshSettlesIt() async {
        let model = await openModel()
        vault.fail(.lostAfter)
        await model.delete(Fixture.stripe)
        #expect(model.deleteProblem != nil)
        #expect(model.deleteProblem?.failure == nil)
        #expect(vault.writes == 1)
        await model.refresh()
        #expect(model.store.phase.catalog?.secrets.isEmpty == true)
        #expect(model.selection == nil)
        #expect(vault.writes == 1)
    }

    @Test func aRefreshBringsTheOpenSecretUpToDateMasked() async {
        let model = await openModel()
        model.isRevealed = true
        await model.refresh()
        #expect(model.isRevealed, "nothing changed, so nothing moves")
        vault.change(note: "theirs")
        await model.refresh()
        guard case .loaded(let shown) = model.detail else { Issue.record("no open secret"); return }
        #expect(shown.note == "theirs")
        #expect(!model.isRevealed)
    }

    // MARK: Wire

    @Test func theRequestNeverPrintsAValueAndOmitsAKeptOne() throws {
        let edit = try EditDraft(Fixture.stripeDetail, patch: SecretPatch(value: "placeholder-new")).validated(in: Fixture.catalog)
        #expect(!"\(BridgeRequest.update(edit))".contains("placeholder-new"))
        let kept = try EditDraft(Fixture.stripeDetail, patch: SecretPatch(note: "n")).validated(in: Fixture.catalog)
        let sent = try #require(JSONSerialization.jsonObject(with: BridgeWire.encode(.update(kept))) as? [String: Any])
        #expect(sent["value"] == nil)
        #expect(sent["revision"] as? String == "1")
    }
}
