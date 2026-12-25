import Foundation
import os
import Testing
import UIKit
@testable import Hush

@MainActor @Suite(.serialized, .timeLimit(.minutes(1))) struct ListActionsTests {
    private let pasteboard = UIPasteboard.withUniqueName()
    private let defaults = UserDefaults(suiteName: "ListActionsTests-\(UUID().uuidString)")!

    /// Unlocked, with nothing open. `secrets` is what the vault has now, and `reply` answers reads.
    private func openModel(
        lifetime: Duration = .seconds(30),
        reply: @escaping @Sendable (SecretID) async -> Data = { _ in Reply.detail(Fixture.stripeDetail) },
        secrets: @escaping @Sendable () -> [SecretSummary] = { [Fixture.stripe] }
    ) async -> AppModel {
        let backend = FakeBackend { request in
            switch request {
            case .login: Reply.login()
            case .read(let id): await reply(id)
            case .delete(let secret): Reply.ok(["id": secret.id.rawValue.uuidString])
            default: Reply.catalog(Catalog(projects: [Fixture.infra, Fixture.cafe], secrets: secrets()))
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

    /// Text that was copied later stays, also when it comes from the value box of a form.
    @Test func aSlowCopyDoesNotReplaceANewerOne() async {
        for newer in ["typed", "key"] {
            let (sent, gate) = (Gate(), Gate())
            let model = await openModel { _ in
                await sent.open(); await gate.wait()
                return Reply.detail(Fixture.stripeDetail)
            }
            async let copy: Void = model.copyValue(of: Fixture.stripe.id)
            await sent.wait()
            if newer == "typed" { model.copyTyped(newer) } else { model.copyPlain(newer) }
            await gate.open()
            await copy
            #expect(pasteboard.string == newer)
            #expect(model.copiedSecret == nil)
            #expect(model.copying == nil)
        }
    }

    /// The first of two copies fails after the second tap. Only the second one counts.
    @Test func aFailedCopyDoesNotCancelANewerOne() async {
        let (sent, gate) = (Gate(), Gate())
        let reads = OSAllocatedUnfairLock(initialState: 0)
        let model = await openModel { _ in
            let isFirst = reads.withLock { $0 += 1; return $0 == 1 }
            guard isFirst else { return Reply.detail(Fixture.stripeDetail) }
            await sent.open(); await gate.wait()
            return Reply.error("network")
        }
        async let first: Void = model.copyValue(of: Fixture.stripe.id)
        await sent.wait()
        await model.copyValue(of: Fixture.stripe.id)
        #expect(reads.withLock { $0 } == 1, "a second tap on a waiting row asks nothing")
        model.hideCopied()
        async let second: Void = model.copyValue(of: Fixture.stripe.id)
        await gate.open()
        await first
        await second
        #expect(model.copyProblem == nil)
        #expect(model.copiedSecret == Fixture.stripe.id)
        #expect(pasteboard.string == Fixture.stripeDetail.value)
    }

    /// The Copy menu of iOS writes to the pasteboard without Hush. What the person took last stays.
    @Test func aSlowCopyDoesNotReplaceACopyByTheSystem() async {
        let (sent, gate) = (Gate(), Gate())
        let model = await openModel { _ in
            await sent.open(); await gate.wait()
            return Reply.detail(Fixture.stripeDetail)
        }
        async let copy: Void = model.copyValue(of: Fixture.stripe.id)
        await sent.wait()
        pasteboard.string = "selected text"
        await gate.open()
        await copy
        #expect(pasteboard.string == "selected text")
        #expect(model.copiedSecret == nil)
        #expect(model.copying == nil)
        #expect(model.copyProblem == nil)
    }

    /// Only one thing is on the clipboard, so only one label says "Copied".
    @Test func onlyTheLastCopySaysCopied() async {
        let model = await openModel()
        model.selection = Fixture.stripe.id
        await model.loadDetail(Fixture.stripe.id)
        model.copyNote("a note")
        #expect(model.copiedText == .note)
        model.copyValue()
        #expect(model.copiedText == nil)
        #expect(model.copiedSecret == Fixture.stripe.id)
        model.copyPlain("KEY", as: .key)
        #expect(model.copiedText == .key)
        #expect(model.copiedSecret == nil)
        let copies = model.copies
        model.copyValue()
        model.copyValue()
        #expect(model.copies == copies + 2)
        model.copyPlain("KEY", as: .key)
        model.selection = nil
        #expect(model.copiedText == nil, "another secret would say it")
        model.copyPlain("KEY", as: .key)
        model.clipboardChanged()
        #expect(model.copiedText == .key, "nothing else was copied")
        pasteboard.string = "from another app"
        model.clipboardChanged()
        #expect(model.copiedText == nil)
        model.copyNote("a note")
        pasteboard.string = "from another app"
        model.clipboardChanged()
        #expect(model.copiedText == nil)
        model.copyNote("a note")
        model.lock()
        #expect(model.copiedText == nil)
    }

    /// Another app copied while a copy waits, and iOS said nothing. The next tap on the same row is a new copy.
    @Test func aTapAfterACopyByAnotherAppCopiesAgain() async {
        let (sent, gate) = (Gate(), Gate())
        let model = await openModel { _ in
            await sent.open(); await gate.wait()
            return Reply.detail(Fixture.stripeDetail)
        }
        async let first: Void = model.copyValue(of: Fixture.stripe.id)
        await sent.wait()
        pasteboard.string = "from another app"
        let before = model.copyGeneration
        async let second: Void = model.copyValue(of: Fixture.stripe.id)
        for _ in 0 ..< 20 { await Task.yield() }
        #expect(model.copyGeneration != before, "the second copy did not start")
        await gate.open()
        await first
        await second
        #expect(pasteboard.string == Fixture.stripeDetail.value)
        #expect(model.copiedSecret == Fixture.stripe.id)
    }

    /// The value before must not end its 30 seconds in the middle of a newer copy and take that one with it.
    @Test func aNewCopyTakesTheOneBeforeOffThePasteboard() async {
        let (sent, gate) = (Gate(), Gate())
        let model = await openModel { _ in
            await sent.open(); await gate.wait()
            return Reply.detail(Fixture.stripeDetail)
        }
        model.copyTyped("older")
        async let copy: Void = model.copyValue(of: Fixture.stripe.id)
        await sent.wait()
        #expect(!pasteboard.hasStrings)
        await gate.open()
        await copy
        #expect(pasteboard.string == Fixture.stripeDetail.value)
        #expect(model.copiedSecret == Fixture.stripe.id)
    }

    /// Text that was taken elsewhere ends the copy that waits: no late failure, and the row can be tapped again.
    @Test func aCopyByTheSystemEndsTheOneThatWaits() async {
        let (sent, gate) = (Gate(), Gate())
        let reads = OSAllocatedUnfairLock(initialState: 0)
        let model = await openModel { _ in
            let isFirst = reads.withLock { $0 += 1; return $0 == 1 }
            guard isFirst else { return Reply.detail(Fixture.stripeDetail) }
            await sent.open(); await gate.wait()
            return Reply.error("network")
        }
        async let first: Void = model.copyValue(of: Fixture.stripe.id)
        await sent.wait()
        pasteboard.string = "selected text"
        model.clipboardChanged()
        #expect(model.copying == nil)
        async let second: Void = model.copyValue(of: Fixture.stripe.id)
        await gate.open()
        await first
        await second
        #expect(model.copyProblem == nil)
        #expect(pasteboard.string == Fixture.stripeDetail.value)
    }

    /// Nobody tells Hush about it, as with an app beside it on an iPad.
    @Test func aFailureAfterACopyElsewhereSaysNothing() async {
        let (sent, gate) = (Gate(), Gate())
        let model = await openModel { _ in
            await sent.open(); await gate.wait()
            return Reply.error("network")
        }
        async let copy: Void = model.copyValue(of: Fixture.stripe.id)
        await sent.wait()
        pasteboard.string = "from another app"
        await gate.open()
        await copy
        #expect(model.copyProblem == nil)
        #expect(model.copying == nil)
    }

    /// A failure stays until it was read. One that still waits behind a form is out of date.
    @Test func aFailureOnScreenStaysWhenSomethingElseIsCopied() async {
        for isOpen in [false, true] {
            let model = await openModel { _ in Reply.error("network") }
            if isOpen { model.openCreate() }
            await model.copyValue(of: Fixture.stripe.id)
            #expect(model.copyProblem != nil)
            pasteboard.string = "from another app"
            model.enterForeground()
            #expect((model.copyProblem == nil) == isOpen)
        }
    }

    /// It waited behind a form, and another app copied something meanwhile without a word to Hush.
    @Test func aFailureThatWaitedIsDroppedAfterACopyElsewhere() async {
        for isCopiedElsewhere in [true, false] {
            let model = await openModel { _ in Reply.error("network") }
            model.openCreate()
            await model.copyValue(of: Fixture.stripe.id)
            #expect(model.copyProblem != nil)
            #expect(model.listAlert == nil)
            if isCopiedElsewhere { pasteboard.string = "from another app" }
            model.cancelCreate()
            #expect(model.listAlert == (isCopiedElsewhere ? nil : .copy))
        }
    }

    @Test func theCopiedMarkGoesAwayWithoutANotice() async throws {
        let model = await openModel()
        await model.copyValue(of: Fixture.stripe.id)
        pasteboard.string = "from another app"
        let end = ContinuousClock.now + .seconds(5)
        while model.copiedSecret != nil, ContinuousClock.now < end { try await Task.sleep(for: .milliseconds(50)) }
        #expect(model.copiedSecret == nil)
    }

    @Test func theCopiedMarkFollowsThePasteboard() async {
        let model = await openModel()
        await model.copyValue(of: Fixture.stripe.id)
        model.clipboardChanged()
        #expect(model.copiedSecret == Fixture.stripe.id)
        pasteboard.string = "something else"
        model.clipboardChanged()
        #expect(model.copiedSecret == nil)
        #expect(pasteboard.string == "something else")
    }

    /// The open secret can be older than the vault, so its row reads it again like every other row.
    @Test func aRowCopyOfTheOpenSecretTakesTheCurrentValue() async {
        let value = OSAllocatedUnfairLock(initialState: "old")
        let model = await openModel { id in
            Reply.detail(SecretDetail(id: id, key: Fixture.stripe.key, value: value.withLock { $0 }, note: "",
                                      projectID: Fixture.stripeDetail.projectID, revision: "1"))
        }
        model.selection = Fixture.stripe.id
        await model.loadDetail(Fixture.stripe.id)
        model.isRevealed = true
        value.withLock { $0 = "rotated" }
        await model.copyValue(of: Fixture.stripe.id)
        #expect(pasteboard.string == "rotated")
        // The secret beside the list shows that version too, masked, so its own Copy cannot bring the old one back.
        #expect(!model.isRevealed)
        #expect(model.copiedSecret == Fixture.stripe.id)
        model.copyValue()
        #expect(pasteboard.string == "rotated")
    }

    /// Copied from the list, changed elsewhere, then opened. The value on the pasteboard is not the one on screen.
    @Test func aSecretThatChangedSinceItsCopyDoesNotSayCopied() async throws {
        let (value, revision) = (OSAllocatedUnfairLock(initialState: "old"), OSAllocatedUnfairLock(initialState: "1"))
        let model = await openModel { id in
            Reply.detail(SecretDetail(id: id, key: Fixture.stripe.key, value: value.withLock { $0 }, note: "",
                                      projectID: Fixture.stripeDetail.projectID, revision: revision.withLock { $0 }))
        }
        await model.copyValue(of: Fixture.stripe.id)
        value.withLock { $0 = "rotated" }
        revision.withLock { $0 = "2" }
        model.selection = Fixture.stripe.id
        await model.loadDetail(Fixture.stripe.id)
        guard case .loaded(let open) = model.detail else { Issue.record("not loaded"); return }
        #expect(model.copiedSecret == Fixture.stripe.id, "the row was copied")
        #expect(!model.isCopied(open))
        model.copyValue()
        #expect(model.isCopied(open))
        #expect(pasteboard.string == "rotated")
    }

    /// The version on screen is the one that was copied, so nothing on screen changes.
    @Test func aRowCopyOfTheSameVersionLeavesTheOpenSecretAlone() async {
        let model = await openModel()
        model.selection = Fixture.stripe.id
        await model.loadDetail(Fixture.stripe.id)
        model.isRevealed = true
        await model.copyValue(of: Fixture.stripe.id)
        #expect(model.isRevealed)
        #expect(model.copiedSecret == Fixture.stripe.id)
    }

    /// The mark of one row has nothing to do with a newer version of another one.
    @Test func aNewerOpenSecretKeepsTheMarkOfAnotherRow() async {
        let model = await openModel()
        let other = SecretID(UUID())
        model.showCopied(other)
        model.showDetail(Fixture.stripeDetail)
        #expect(model.copiedSecret == other)
        model.showCopied(Fixture.stripe.id)
        model.showDetail(Fixture.stripeDetail)
        #expect(model.copiedSecret == nil)
    }

    @Test func aNewerCopyTakesAnOldFailureAway() async {
        let model = await openModel { _ in Reply.error("network") }
        model.openCreate()
        await model.copyValue(of: Fixture.stripe.id)
        #expect(model.copyProblem != nil)
        model.copyTyped("typed")
        #expect(model.copyProblem == nil)
    }

    /// Forget token was cut short: the token is gone and the pins are not. The next start finishes it.
    @Test func pinsWithoutATokenAreForgottenAtTheStart() async {
        PinStore(defaults: defaults).save([Fixture.stripe.id])
        let store = VaultStore(credentials: FakeCredentialStore(), deviceAuthenticator: FakeDeviceAuthenticator(),
                               makeConnection: FakeBackend().factory)
        let model = AppModel(store: store, clipboard: Clipboard(pasteboard: pasteboard), pinStore: PinStore(defaults: defaults))
        await model.restore()
        #expect(model.pins.isEmpty)
        #expect(PinStore(defaults: defaults).load().isEmpty)
    }

    @Test func aFailedCopyWaitsForAnOpenSheet() async {
        let model = await openModel { _ in Reply.error("network") }
        model.openCreate()
        await model.copyValue(of: Fixture.stripe.id)
        #expect(model.copyProblem != nil)
        #expect(model.visibleCopyProblem == nil)
    }

    @Test func pinsOfSecretsThatThisVaultDoesNotHaveAreForgotten() async {
        let secrets = OSAllocatedUnfairLock(initialState: [Fixture.stripe])
        let stray = SecretID(UUID())
        PinStore(defaults: defaults).save([Fixture.stripe.id, stray])
        let model = await openModel(secrets: { secrets.withLock { $0 } })
        #expect(PinStore(defaults: defaults).load() == [Fixture.stripe.id])

        secrets.withLock { $0 = [] }
        await model.refresh()
        #expect(PinStore(defaults: defaults).load().isEmpty)
    }

    @Test func anotherTokenForgetsThePinsOfTheOldVault() async {
        let secrets = OSAllocatedUnfairLock(initialState: [Fixture.stripe])
        let model = await openModel(secrets: { secrets.withLock { $0 } })
        model.togglePin(Fixture.stripe.id)
        model.lock()
        secrets.withLock { $0 = [] }
        model.beginReplacingToken()
        model.tokenDraft = "0.other"
        #expect(await model.connect(region: .us))
        #expect(PinStore(defaults: defaults).load().isEmpty)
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
