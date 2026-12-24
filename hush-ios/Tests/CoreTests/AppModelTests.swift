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
                                 value: "later-value", note: "", projectID: Fixture.infra.id)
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
        await model.loadDetail(later.id)
        #expect(model.detail == .loaded(later))

        await gate.open()
        await earlier.value
        #expect(model.selection == later.id)
        #expect(model.detail == .loaded(later))
    }
}
