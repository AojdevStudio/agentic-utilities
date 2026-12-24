import Foundation
import os
import Testing
import UIKit
@testable import Hush

@MainActor @Suite(.serialized, .timeLimit(.minutes(1))) struct ListActionsTests {
    private let pasteboard = UIPasteboard.withUniqueName()
    private let defaults = UserDefaults(suiteName: "ListActionsTests-\(UUID().uuidString)")!

    /// Unlocked, with nothing open. `reply` answers reads.
    private func openModel(
        lifetime: Duration = .seconds(30),
        reply: @escaping @Sendable (SecretID) async -> Data = { _ in Reply.detail(Fixture.stripeDetail) }
    ) async -> AppModel {
        let backend = FakeBackend { request in
            switch request {
            case .login: Reply.login()
            case .read(let id): await reply(id)
            case .delete(let secret): Reply.ok(["id": secret.id.rawValue.uuidString])
            default: Reply.catalog(Catalog(projects: [Fixture.infra, Fixture.cafe], secrets: [Fixture.stripe]))
            }
        }
        let store = VaultStore(credentials: FakeCredentialStore(saved: Credential(token: "0.test", region: .us)),
                               deviceAuthenticator: FakeDeviceAuthenticator(), makeConnection: backend.factory)
        let model = AppModel(store: store, clipboard: Clipboard(pasteboard: pasteboard, lifetime: lifetime),
                             pinStore: PinStore(defaults: defaults))
        model.enterForeground()
        await model.restore()
        return model
    }

    @Test func aRowCopyPutsTheValueOnThePasteboardAndNowhereElse() async {
        let model = await openModel()
        await model.copyValue(of: Fixture.stripe.id)
        #expect(pasteboard.string == Fixture.stripeDetail.value)
        #expect(model.copiedSecret == Fixture.stripe.id)
        #expect(model.copying == nil)
        #expect(model.detail == .idle)
        #expect(model.selection == nil)
    }

    @Test func theCopiedMarkGoesAwayWithTheValue() async throws {
        let model = await openModel(lifetime: .milliseconds(50))
        await model.copyValue(of: Fixture.stripe.id)
        while model.copiedSecret != nil { try await Task.sleep(for: .milliseconds(10)) }
        #expect(model.copiedSecret == nil)
    }

    @Test func aCopyThatFailsNamesTheSecretAndKeepsThePasteboard() async {
        pasteboard.string = "mine"
        let model = await openModel { _ in Reply.error("network") }
        await model.copyValue(of: Fixture.stripe.id)
        #expect(model.copyProblem?.secret.id == Fixture.stripe.id)
        #expect(model.copyProblem?.failure == .network)
        #expect(model.copiedSecret == nil)
        #expect(pasteboard.string == "mine")
    }

    /// The app locked while the value was on its way. It must not land on the pasteboard afterwards.
    @Test func aValueThatArrivesAfterTheLockIsDropped() async {
        let (sent, gate) = (Gate(), Gate())
        pasteboard.string = "mine"
        let model = await openModel { _ in
            await sent.open(); await gate.wait()
            return Reply.detail(Fixture.stripeDetail)
        }
        async let copy: Void = model.copyValue(of: Fixture.stripe.id)
        await sent.wait()
        #expect(model.copying == Fixture.stripe.id)
        model.enterBackground()
        await gate.open()
        await copy
        #expect(pasteboard.string == "mine")
        #expect(model.copying == nil)
        #expect(model.copyProblem == nil)
    }

    @Test func copyingAKeyTakesTheCopiedMarkAway() async {
        let model = await openModel()
        await model.copyValue(of: Fixture.stripe.id)
        model.copyPlain(Fixture.stripe.key)
        #expect(pasteboard.string == Fixture.stripe.key)
        #expect(model.copiedSecret == nil)
        model.lock()
        #expect(pasteboard.string == Fixture.stripe.key, "a key is not a secret, so a lock leaves it")
    }

    @Test func pinsStayAfterARestartAndHoldOnlyIDs() async {
        let model = await openModel()
        model.togglePin(Fixture.stripe.id)
        model.lock()
        #expect(PinStore(defaults: defaults).load() == [Fixture.stripe.id])
        #expect(defaults.stringArray(forKey: PinStore.storageKey) == [Fixture.stripe.id.rawValue.uuidString])

        let next = await openModel()
        #expect(next.isPinned(Fixture.stripe.id))
        next.togglePin(Fixture.stripe.id)
        #expect(defaults.object(forKey: PinStore.storageKey) == nil)
    }

    @Test func aDeleteAndAForgottenTokenDropThePin() async {
        let model = await openModel()
        model.togglePin(Fixture.stripe.id)
        await model.delete(Fixture.stripe)
        #expect(!model.isPinned(Fixture.stripe.id))
        model.togglePin(Fixture.stripe.id)
        await model.forget()
        #expect(PinStore(defaults: defaults).load().isEmpty)
    }
}
