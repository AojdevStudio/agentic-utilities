import Foundation
import os
import Testing
import SwiftUI
import UIKit
@testable import Hush

@MainActor @Suite(.serialized, .timeLimit(.minutes(1))) struct AppModelTests {
    @Test(arguments: [false, true])
    func automaticSessionCleanupClearsOnlyOurClipboard(foreignCopy: Bool) async throws {
        let pasteboard = UIPasteboard.general
        let previous = pasteboard.items
        defer { pasteboard.items = previous }
        let poisoned = OSAllocatedUnfairLock(initialState: false)
        let backend = FakeBackend { request in
            poisoned.withLock { $0 } ? Reply.error("internal") : standardReply(request)
        }
        let store = VaultStore(credentials: FakeCredentialStore(),
                               deviceAuthenticator: FakeDeviceAuthenticator(), makeConnection: backend.factory)
        let model = AppModel(store: store)
        try await store.connect(token: "0.test", region: .us)
        model.selection = Fixture.stripe.id
        await model.loadDetail(Fixture.stripe.id)
        model.copyValue()
        #expect(pasteboard.string == Fixture.stripeDetail.value)
        if foreignCopy { pasteboard.string = "someone-elses-copy" }

        let controller = UIHostingController(rootView: RootView(model: model))
        let window = UIWindow(frame: UIScreen.main.bounds)
        window.rootViewController = controller
        window.makeKeyAndVisible()
        controller.view.layoutIfNeeded()
        defer { window.isHidden = true; window.rootViewController = nil }

        poisoned.withLock { $0 = true }
        await model.refresh()
        #expect(store.phase == .locked)
        for _ in 0..<100 where model.detail != .idle {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(model.detail == .idle)

        if foreignCopy {
            #expect(pasteboard.string == "someone-elses-copy")
        } else {
            #expect(!pasteboard.hasStrings)
        }
    }

    @Test func leavingTheAppKeepsTheCopiedValueForPasting() async throws {
        let pasteboard = UIPasteboard.general
        let previous = pasteboard.items
        defer { pasteboard.items = previous }
        let backend = FakeBackend()
        let store = VaultStore(credentials: FakeCredentialStore(),
                               deviceAuthenticator: FakeDeviceAuthenticator(), makeConnection: backend.factory)
        let model = AppModel(store: store)
        try await store.connect(token: "0.test", region: .us)
        model.selection = Fixture.stripe.id
        await model.loadDetail(Fixture.stripe.id)
        model.copyValue()

        let controller = UIHostingController(rootView: RootView(model: model))
        let window = UIWindow(frame: UIScreen.main.bounds)
        window.rootViewController = controller
        window.makeKeyAndVisible()
        controller.view.layoutIfNeeded()
        defer { window.isHidden = true; window.rootViewController = nil }

        model.enterBackground()
        controller.view.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(100))

        #expect(store.phase == .locked)
        #expect(model.detail == .idle)
        #expect(pasteboard.string == Fixture.stripeDetail.value)

        model.enterForeground()
        model.lock()
        #expect(!pasteboard.hasStrings)
    }

    private func savedModel(loadFailure: VaultFailure? = nil) -> (AppModel, FakeCredentialStore) {
        let credentials = FakeCredentialStore(saved: Credential(token: "0.test", region: .us), loadFailure: loadFailure)
        let store = VaultStore(credentials: credentials, deviceAuthenticator: FakeDeviceAuthenticator(),
                               makeConnection: FakeBackend().factory)
        return (AppModel(store: store), credentials)
    }

    /// The scene can turn active before or after the saved token is found. Either order prompts once.
    @Test(arguments: [false, true])
    func openingTheAppUnlocksWithoutATap(activeFirst: Bool) async {
        let (model, credentials) = savedModel()
        if activeFirst { model.enterForeground() }
        await model.restore()
        #expect(credentials.loads == (activeFirst ? 1 : 0))
        model.enterForeground()
        await model.unlockByItself()
        #expect(credentials.loads == 1)
        #expect(model.store.phase.catalog != nil)
    }

    @Test func returningToTheAppUnlocksWithoutATap() async {
        let (model, credentials) = savedModel()
        model.enterForeground()
        await model.restore()
        model.enterBackground()
        #expect(model.store.phase == .locked)
        await model.unlockByItself()
        #expect(credentials.loads == 1, "prompted off screen")
        model.enterForeground()
        await model.unlockByItself()
        #expect(credentials.loads == 2)
        #expect(model.store.phase.catalog != nil)
    }

    /// Leaving again before the prompt starts must not use up the visit's one prompt.
    @Test func aSceneOnItsWayOutKeepsThePromptForLater() async {
        let (model, credentials) = savedModel()
        model.enterForeground()
        model.resignActive()
        await model.restore()
        #expect(credentials.loads == 0)
        model.enterForeground()
        await model.unlockByItself()
        #expect(credentials.loads == 1)
        #expect(model.store.phase.catalog != nil)
    }

    /// The prompt itself makes the scene inactive, then active. That must not show it again.
    @Test func aCancelledPromptComesBackOnlyOnTheNextVisit() async {
        let (model, credentials) = savedModel(loadFailure: .deviceAuthenticationCancelled)
        model.enterForeground()
        await model.restore()
        #expect(model.unlockFailure == .deviceAuthenticationCancelled)
        for _ in 0..<3 {
            model.resignActive()
            model.enterForeground()
            await model.unlockByItself()
        }
        #expect(credentials.loads == 1)
        model.enterBackground()
        model.enterForeground()
        await model.unlockByItself()
        #expect(credentials.loads == 2)
    }

    @Test func theUsersOwnLockStaysLockedUntilTheyLeave() async {
        let (model, credentials) = savedModel()
        model.enterForeground()
        await model.restore()
        model.lock()
        model.enterForeground()
        await model.unlockByItself()
        #expect(model.store.phase == .locked)
        #expect(credentials.loads == 1)
        await model.unlock()
        #expect(model.store.phase.catalog != nil)
    }

    // MARK: Leaving in the middle of something

    /// An unlocked model with the add form open and every field filled.
    private func modelWhileAdding(
        backend: FakeBackend = FakeBackend(), loadFailure: VaultFailure? = nil
    ) async throws -> (AppModel, FakeCredentialStore) {
        let credentials = FakeCredentialStore(loadFailure: loadFailure)
        let store = VaultStore(credentials: credentials, deviceAuthenticator: FakeDeviceAuthenticator(),
                               makeConnection: backend.factory)
        let model = AppModel(store: store)
        model.enterForeground()
        await model.restore()
        model.tokenDraft = "0.test"
        #expect(await model.connect(region: .us))
        model.selection = Fixture.stripe.id
        model.openCreate()
        model.draft.key = "HALF_TYPED"
        model.draft.value = "placeholder-half"
        model.draft.note = "from the other app"
        model.draft.projectID = Fixture.cafe.id
        return (model, credentials)
    }

    private func leaveAndReturn(_ model: AppModel) async {
        model.enterBackground()
        model.enterForeground()
        await model.unlockByItself()
    }

    @Test func leavingWhileAddingBringsTheFormBackAfterTheUnlock() async throws {
        let (model, _) = try await modelWhileAdding()
        let typed = model.draft

        model.enterBackground()
        #expect(model.store.phase == .locked)
        #expect(model.sheet == nil)
        #expect(model.draft == Draft(), "the typed text is reachable while locked")
        #expect(model.selection == nil)

        model.enterForeground()
        await model.unlockByItself()
        #expect(model.sheet == .create)
        #expect(model.draft == typed)
        #expect(model.selection == Fixture.stripe.id)
        #expect(!model.isRevealed)
        #expect(model.detail == .idle)
    }

    /// The form waits through a cancelled prompt, and through leaving again from the lock screen.
    @Test func theFormSurvivesACancelledUnlock() async throws {
        let (model, credentials) = try await modelWhileAdding(loadFailure: .deviceAuthenticationCancelled)
        let typed = model.draft
        await leaveAndReturn(model)
        #expect(model.store.phase == .locked)
        #expect(model.draft == Draft())
        await leaveAndReturn(model)
        #expect(model.store.phase == .locked)

        credentials.allowLoads()
        await model.unlock()
        #expect(model.sheet == .create)
        #expect(model.draft == typed)
    }

    enum Ending: CaseIterable { case lock, cancel, save }

    /// A form that ended before the person left does not come back.
    @Test(arguments: Ending.allCases)
    func aFinishedFormStaysGone(ending: Ending) async throws {
        let (model, _) = try await modelWhileAdding()
        switch ending {
        case .lock: model.lock()
        case .cancel: model.cancelCreate()
        case .save: await model.saveDraft()
        }
        await leaveAndReturn(model)
        #expect(model.store.phase.catalog != nil)
        #expect(model.sheet == nil)
        #expect(model.draft == Draft())
    }

    enum Erasure: CaseIterable { case lock, forget, newToken }

    /// The form waits behind the lock screen. Each of these erases it there, so a later unlock finds
    /// nothing. The store locks itself before that unlock, because leaving again would replace the form.
    @Test(arguments: Erasure.allCases)
    func aWaitingFormIsErased(by erasure: Erasure) async throws {
        let (model, credentials) = try await modelWhileAdding(loadFailure: .deviceAuthenticationCancelled)
        await leaveAndReturn(model)
        #expect(model.store.phase == .locked)
        switch erasure {
        case .lock:
            model.lock()
        case .forget:
            await model.forget()
            try await model.store.connect(token: "0.test", region: .us)
        case .newToken:
            model.beginReplacingToken()
            model.tokenDraft = "0.other"
            #expect(await model.connect(region: .us))
        }
        model.store.lock()
        credentials.allowLoads()
        await model.unlock()
        #expect(model.store.phase.catalog != nil)
        #expect(model.sheet == nil)
        #expect(model.draft == Draft())
        #expect(model.selection == nil)
    }

    /// Settings leads there too. The vault closes first, and Cancel ends on the lock screen with the old token.
    @Test func replacingTheTokenFromSettingsLocksFirst() async throws {
        let (model, _) = try await modelWhileAdding()
        model.sheet = .settings
        model.replaceToken()
        #expect(model.store.phase == .locked)
        #expect(model.route == .connect)
        #expect(model.sheet == nil)
        #expect(model.draft == Draft())
        // The person copies the new token in Bitwarden and comes back.
        model.enterBackground()
        model.enterForeground()
        await model.unlockByItself()
        #expect(model.route == .connect, "Face ID must not come up over the new token")
        model.cancelReplacingToken()
        #expect(model.route == .locked)
        await model.unlock()
        #expect(model.store.phase.catalog != nil)
        #expect(model.sheet == nil, "the form that Settings closed came back")
    }

    /// Cmd-S works beside the question of Generate. The value must not leave before the person decided.
    @Test func saveWaitsForTheQuestionOfGenerate() async throws {
        let (model, _) = try await modelWhileAdding()
        model.isAskingToGenerate = true
        await model.saveDraft()
        #expect(model.sheet == .create)
        #expect(model.store.pendingCreate == nil)
        model.sheet = nil
        #expect(!model.isAskingToGenerate, "a question goes with its form")
    }

    /// The old token stays when a new one does not work, so the work that waits for it stays too.
    @Test func aReplacementThatFailsKeepsTheUnfinishedAdd() async throws {
        let isRejecting = OSAllocatedUnfairLock(initialState: false)
        let backend = FakeBackend { request in
            if request.isCatalog { return Reply.catalog(Fixture.catalog) }
            return isRejecting.withLock { $0 } ? Reply.error("invalid_token") : Reply.login()
        }
        let (model, _) = try await modelWhileAdding(backend: backend)
        model.enterBackground()
        isRejecting.withLock { $0 = true }
        model.beginReplacingToken()
        model.tokenDraft = "0.bad"
        #expect(await !model.connect(region: .us))
        isRejecting.withLock { $0 = false }
        model.cancelReplacingToken()
        model.enterForeground()
        await model.unlock()
        #expect(model.sheet == .create)
        #expect(model.draft.key == "HALF_TYPED")
    }

    /// The token can be replaced and Hush locked before the answer. Old work must not open in another vault.
    @Test func unfinishedWorkDoesNotOpenInAnotherVault() async throws {
        let organization = OSAllocatedUnfairLock(initialState: Fixture.organizationID)
        let backend = FakeBackend { request in
            request.isCatalog ? Reply.catalog(Fixture.catalog) : Reply.login(organizationID: organization.withLock { $0 })
        }
        let (model, _) = try await modelWhileAdding(backend: backend)
        model.enterBackground()
        organization.withLock { $0 = UUID() }
        model.enterForeground()
        await model.unlock()
        #expect(model.store.phase.catalog != nil)
        #expect(model.sheet == nil)
        #expect(model.draft == Draft())
    }

    /// Save was tapped while a refresh ran, and then the app went away. Nothing was sent, so the form comes back.
    @Test func anAddThatNeverLeftComesBackAfterTheUnlock() async throws {
        let (sent, gate) = (Gate(), Gate())
        let lists = OSAllocatedUnfairLock(initialState: 0)
        let backend = FakeBackend { request in
            if request.isCatalog, lists.withLock({ $0 += 1; return $0 }) == 2 { await sent.open(); await gate.wait() }
            return standardReply(request)
        }
        let (model, _) = try await modelWhileAdding(backend: backend)
        let refresh = Task { await model.refresh() }
        await sent.wait()
        let save = Task { await model.saveDraft() }
        for _ in 0 ..< 20 { await Task.yield() }
        #expect(model.isSaving)
        model.enterBackground()
        await gate.open()
        _ = await refresh.value
        await save.value
        model.enterForeground()
        await model.unlockByItself()
        #expect(model.sheet == .create)
        #expect(model.draft.key == "HALF_TYPED")
        #expect(!model.isSaving)
        #expect(model.store.pendingCreate == nil)
        #expect(backend.createCount == 0)
    }

    /// The project can disappear while the app is away. The rest of the form stays, and it asks again.
    @Test func aMissingProjectIsAskedForAgain() async throws {
        let removed = OSAllocatedUnfairLock(initialState: false)
        let backend = FakeBackend { request in
            if request.isCatalog, removed.withLock({ $0 }) {
                return Reply.catalog(Catalog(projects: [Fixture.infra], secrets: [Fixture.infraDatabase]))
            }
            return standardReply(request)
        }
        let (model, _) = try await modelWhileAdding(backend: backend)
        removed.withLock { $0 = true }

        await leaveAndReturn(model)
        #expect(model.sheet == .create)
        #expect(model.draft.projectID == nil)
        #expect(model.draft.invalid == .unknownProject)
        #expect(model.draft.key == "HALF_TYPED")
        #expect(model.draft.value == "placeholder-half")
        #expect(model.draft.note == "from the other app")
        #expect(model.selection == nil, "the open secret is gone too")
    }

    /// A save that already left has no known result. The form must not come back and invite a second one.
    @Test func leavingDuringASaveDoesNotBringTheFormBack() async throws {
        let gate = Gate()
        let backend = FakeBackend { request in
            if case .create = request { await gate.wait() }
            return standardReply(request)
        }
        let (model, _) = try await modelWhileAdding(backend: backend)
        let save = Task { await model.saveDraft() }
        _ = await backend.requests.next { if case .create = $0 { true } else { false } }

        await leaveAndReturn(model)
        await gate.open()
        await save.value
        #expect(model.store.phase.catalog != nil)
        #expect(model.sheet == nil)
        #expect(model.draft == Draft())
        #expect(model.store.pendingCreate?.key == "HALF_TYPED")
    }

    /// The connect screen shows nothing from the vault, so it stays as it was, first run or replacing.
    @Test(arguments: [false, true])
    func leavingWhileTypingATokenKeepsIt(replacing: Bool) async {
        let (saved, _) = savedModel(loadFailure: .deviceAuthenticationCancelled)
        let model = replacing ? saved : AppModel(store: VaultStore(
            credentials: FakeCredentialStore(), deviceAuthenticator: FakeDeviceAuthenticator(),
            makeConnection: FakeBackend().factory))
        model.enterForeground()
        await model.restore()
        if replacing { model.beginReplacingToken() }
        model.tokenDraft = "0.half"

        await leaveAndReturn(model)
        #expect(model.route == .connect)
        #expect(model.tokenDraft == "0.half")
        #expect(model.isReplacingToken == replacing)

        if replacing {
            model.cancelReplacingToken()
            #expect(model.route == .locked)
            #expect(model.tokenDraft.isEmpty)
        }
    }

    @Test(arguments: [false, true])
    func refreshedProjectsKeepOnlyAnExistingFilter(removed: Bool) async throws {
        let refreshed = OSAllocatedUnfairLock(initialState: false)
        let backend = FakeBackend { request in
            if request.isCatalog, refreshed.withLock({ $0 }) {
                return Reply.catalog(Catalog(projects: [Fixture.infra], secrets: [Fixture.infraDatabase]))
            }
            return standardReply(request)
        }
        let store = VaultStore(credentials: FakeCredentialStore(),
                               deviceAuthenticator: FakeDeviceAuthenticator(), makeConnection: backend.factory)
        let model = AppModel(store: store)
        try await store.connect(token: "0.test", region: .us)
        model.projectFilter = removed ? Fixture.cafe.id : Fixture.infra.id
        refreshed.withLock { $0 = true }

        await model.refresh()
        #expect(model.projectFilter == (removed ? nil : Fixture.infra.id))
        model.openCreate()
        #expect(model.draft.projectID == Fixture.infra.id)
    }

    @Test func createIgnoresAFilterOutsideTheCurrentCatalog() async throws {
        let backend = FakeBackend()
        let store = VaultStore(credentials: FakeCredentialStore(),
                               deviceAuthenticator: FakeDeviceAuthenticator(), makeConnection: backend.factory)
        let model = AppModel(store: store)
        try await store.connect(token: "0.test", region: .us)
        model.projectFilter = ProjectID(UUID())

        model.openCreate()
        #expect(model.draft.projectID == nil)
    }

    @Test func earlierDetailReplyDoesNotReplaceTheNewSelection() async throws {
        let gate = Gate()
        let later = SecretDetail(id: Fixture.infraDatabase.id, key: Fixture.infraDatabase.key,
                                 value: "later-value", note: "", projectID: Fixture.infra.id, revision: "1")
        let backend = FakeBackend { request in
            if case .read(let id) = request {
                if id == Fixture.stripe.id {
                    await gate.wait()
                    return Reply.detail(Fixture.stripeDetail)
                }
                if id == later.id { return Reply.detail(later) }
            }
            return standardReply(request)
        }
        let store = VaultStore(credentials: FakeCredentialStore(),
                               deviceAuthenticator: FakeDeviceAuthenticator(), makeConnection: backend.factory)
        let model = AppModel(store: store)
        try await store.connect(token: "0.test", region: .us)
        model.selection = Fixture.stripe.id
        let earlier = Task { await model.loadDetail(Fixture.stripe.id) }
        _ = await backend.requests.next { request in
            if case .read(let id) = request { id == Fixture.stripe.id } else { false }
        }
        model.selection = later.id
        let newer = Task { await model.loadDetail(later.id) }
        for _ in 0 ..< 20 { await Task.yield() }
        #expect(model.detail == .loading(later.id))

        await gate.open()
        await earlier.value
        #expect(model.detail != .loaded(Fixture.stripeDetail))
        await newer.value
        #expect(model.selection == later.id)
        #expect(model.detail == .loaded(later))
    }
}
