import Foundation
import os
import Testing
@testable import Hush

/// Edit and delete at the store: what each reply means, and what the list shows after it.
@MainActor @Suite(.timeLimit(.minutes(1))) struct StoreWriteTests {
    /// Unlocked. `reply` answers everything except the sign-in and the list.
    private func unlocked(_ reply: @escaping @Sendable (BridgeRequest) async -> Data) async throws -> (VaultStore, FakeBackend) {
        let backend = FakeBackend { request in
            switch request {
            case .login: Reply.login()
            case .catalog: Reply.catalog(Fixture.catalog)
            default: await reply(request)
            }
        }
        let store = VaultStore(credentials: FakeCredentialStore(saved: Credential(token: "0.test", region: .us)),
                               deviceAuthenticator: FakeDeviceAuthenticator(), makeConnection: backend.factory)
        await store.restore()
        try await store.unlock()
        return (store, backend)
    }

    private func edit(value: String? = nil) throws -> SecretEdit {
        try SecretEdit(
            id: Fixture.stripe.id, revision: "1", key: " RENAMED ", value: value, note: " n ",
            projectID: Fixture.infra.id, originalProjectID: Fixture.cafe.id, in: Fixture.catalog
        )
    }

    @Test func aSavedEditReachesTheList() async throws {
        let (store, _) = try await unlocked { standardReply($0) }
        guard case .saved(let saved) = await store.update(try edit()) else { Issue.record("not saved"); return }
        #expect(saved.key == "RENAMED")
        #expect(saved.note == "n")
        let row = store.phase.catalog?.secret(Fixture.stripe.id)
        #expect(row?.key == "RENAMED")
        #expect(row?.projectIDs == [Fixture.infra.id])
    }

    @Test func aDeletedSecretLeavesTheList() async throws {
        let (store, _) = try await unlocked { standardReply($0) }
        #expect(await store.delete(Fixture.stripe) == .deleted)
        #expect(store.phase.catalog?.secret(Fixture.stripe.id) == nil)
    }

    /// Definite codes mean that nothing changed. Every other answer may hide a write.
    @Test(arguments: [
        ("conflict", VaultFailure.conflict), ("missing", .missing), ("read_only", .readOnly), ("network", .network),
        ("unknown_write", nil), ("internal", nil), ("something_new", nil),
    ] as [(String, VaultFailure?)])
    func aRefusalIsToldApartFromAnUnknownResult(code: String, failure: VaultFailure?) async throws {
        let (store, _) = try await unlocked { _ in Reply.error(code) }
        let list = store.phase.catalog
        #expect(await store.update(try edit()) == (failure.map(EditOutcome.rejected) ?? .unconfirmed))

        let (other, _) = try await unlocked { _ in Reply.error(code) }
        #expect(await other.delete(Fixture.stripe) == (failure.map(DeleteOutcome.rejected) ?? .unconfirmed))
        #expect(other.phase.catalog == nil || other.phase.catalog == list)
    }

    @Test func aReplyAboutAnotherSecretProvesNothing() async throws {
        let (store, _) = try await unlocked { request in
            if case .delete = request { return Reply.ok(["id": UUID().uuidString]) }
            return Reply.detail(SecretDetail(id: SecretID(UUID()), key: "OTHER", value: "v", note: "", projectID: nil, revision: "2"))
        }
        #expect(await store.update(try edit()) == .unconfirmed)
        let (other, _) = try await unlocked { _ in Reply.ok(["id": UUID().uuidString]) }
        #expect(await other.delete(Fixture.stripe) == .unconfirmed)
    }

    /// The write left before the lock, so it may have arrived. The late reply must not touch the locked store.
    @Test func aLockDuringAWriteLeavesItUnknown() async throws {
        let (sent, gate) = (Gate(), Gate())
        let (store, _) = try await unlocked { request in
            await sent.open(); await gate.wait()
            return standardReply(request)
        }
        async let outcome = store.update(try edit())
        await sent.wait()
        store.lock()
        await gate.open()
        #expect(try await outcome == .unconfirmed)
        #expect(store.phase == .locked)
    }

    @Test func aLockDuringADeleteLeavesItUnknown() async throws {
        let (sent, gate) = (Gate(), Gate())
        let (store, _) = try await unlocked { request in
            await sent.open(); await gate.wait()
            return standardReply(request)
        }
        async let outcome = store.delete(Fixture.stripe)
        await sent.wait()
        store.lock()
        await gate.open()
        #expect(await outcome == .unconfirmed)
        #expect(store.phase == .locked)
    }

    @Test func anEditIsCheckedBeforeItIsSent() {
        func problem(key: String = "K", value: String? = nil, projectID: ProjectID? = Fixture.cafe.id) -> NewSecret.Invalid? {
            do throws(NewSecret.Invalid) {
                _ = try SecretEdit(id: Fixture.stripe.id, revision: "1", key: key, value: value, note: "", projectID: projectID,
                                   originalProjectID: Fixture.cafe.id, in: Fixture.catalog)
                return nil
            } catch { return error }
        }
        #expect(problem() == nil)
        #expect(problem(key: " ") == .emptyKey)
        #expect(problem(value: "") == .emptyValue)
        #expect(problem(projectID: nil) == .missingProject)
        #expect(problem(projectID: ProjectID(UUID())) == .unknownProject)
    }

    /// Every request waits until the answer before it is in the list. So no order of answers can bring an
    /// old row back, and the last request has the last word.
    @Test func requestsGoOneAfterTheOther() async throws {
        let (sent, gate) = (Gate(), Gate())
        let log = OSAllocatedUnfairLock(initialState: [String]())
        let backend = FakeBackend { request in
            switch request {
            case .login: return Reply.login()
            case .catalog:
                log.withLock { $0.append("list") }
                if log.withLock({ $0.count }) == 2 { await sent.open(); await gate.wait() }
                return Reply.catalog(Fixture.catalog)
            case .delete: log.withLock { $0.append("delete") }
            case .project: log.withLock { $0.append("project") }
            default: break
            }
            return standardReply(request)
        }
        let store = VaultStore(credentials: FakeCredentialStore(saved: Credential(token: "0.test", region: .us)),
                               deviceAuthenticator: FakeDeviceAuthenticator(), makeConnection: backend.factory)
        await store.restore()
        try await store.unlock()
        let refresh = Task { try await store.refresh() }
        await sent.wait()
        let delete = Task { await store.delete(Fixture.stripe) }
        for _ in 0 ..< 20 { await Task.yield() }
        #expect(log.withLock { $0 } == ["list", "list"], "the delete left before the list was in")
        await gate.open()
        try await refresh.value
        #expect(await delete.value == .deleted)
        #expect(store.phase.catalog?.secret(Fixture.stripe.id) == nil)
        try await store.refresh()
        #expect(store.phase.catalog?.secret(Fixture.stripe.id) != nil, "the newest list counts")
    }

    /// A request that still waits when Hush locks is never sent, and the next session does not wait for it.
    @Test func aLockDropsWhatStillWaits() async throws {
        let (sent, gate) = (Gate(), Gate())
        let deletes = OSAllocatedUnfairLock(initialState: 0)
        let (store, _) = try await unlocked { request in
            if case .read = request { await sent.open(); await gate.wait() }
            if case .delete = request { deletes.withLock { $0 += 1 } }
            return standardReply(request)
        }
        let read = Task { try? await store.read(Fixture.stripe.id) }
        await sent.wait()
        let delete = Task { await store.delete(Fixture.stripe) }
        for _ in 0 ..< 20 { await Task.yield() }
        store.lock()
        try await store.unlock()
        try await store.refresh()
        #expect(await delete.value == .rejected(.locked), "it does not wait for the old request")
        await gate.open()
        #expect(await read.value == nil)
        #expect(deletes.withLock { $0 } == 0)
    }

    /// The add waited behind a list that brought the same key in. It never left, so nothing is pending.
    @Test func anAddThatStillWaitsIsNoAttemptYet() async throws {
        let (sent, gate) = (Gate(), Gate())
        let creates = OSAllocatedUnfairLock(initialState: 0)
        let (store, _) = try await unlocked { request in
            if case .read = request { await sent.open(); await gate.wait() }
            if case .create = request { creates.withLock { $0 += 1 } }
            return standardReply(request)
        }
        let read = Task { try? await store.read(Fixture.stripe.id) }
        await sent.wait()
        let draft = try NewSecret(key: "NEW", value: "v", note: nil, projectID: Fixture.cafe.id, in: Fixture.catalog)
        let create = Task { await store.create(draft) }
        for _ in 0 ..< 20 { await Task.yield() }
        #expect(store.pendingCreate == nil)
        store.lock()
        #expect(await create.value == .rejected(.locked))
        #expect(store.pendingCreate == nil)
        await gate.open()
        _ = await read.value
        #expect(creates.withLock { $0 } == 0)
    }

    /// A delete compares the bytes of the key, so the row must hold them.
    @Test func aReadBringsAnotherSpellingOfAKeyIntoTheList() async throws {
        let old = SecretSummary(id: Fixture.stripe.id, key: "caf\u{e9}", projectIDs: [Fixture.cafe.id])
        let backend = FakeBackend { request in
            switch request {
            case .login: Reply.login()
            case .catalog: Reply.catalog(Catalog(projects: Fixture.catalog.projects, secrets: [old]))
            default: Reply.detail(SecretDetail(id: old.id, key: "cafe\u{301}", value: "v", note: "", projectID: Fixture.cafe.id, revision: "2"))
            }
        }
        let store = VaultStore(credentials: FakeCredentialStore(saved: Credential(token: "0.test", region: .us)),
                               deviceAuthenticator: FakeDeviceAuthenticator(), makeConnection: backend.factory)
        await store.restore()
        try await store.unlock()
        _ = try await store.read(old.id)
        #expect(store.phase.catalog?.secret(old.id).map { Array($0.key.utf8) } == Array("cafe\u{301}".utf8))
    }

    /// The list named this secret, so a refused read means that it is gone or out of reach.
    @Test func aReadOfAListedSecretThatIsRefusedMeansItIsMissing() async throws {
        let (store, _) = try await unlocked { _ in Reply.error("permission") }
        await #expect(throws: VaultFailure.missing) { try await store.read(Fixture.stripe.id) }
    }

    @Test func theRequestOmitsAKeptValueAndNeverPrintsANewOne() throws {
        let replaced = BridgeRequest.update(try edit(value: "placeholder-new"))
        #expect(!"\(replaced)".contains("placeholder-new"))
        #expect(!String(reflecting: replaced).contains("placeholder-new"))
        let kept = try BridgeWire.encode(.update(try edit()))
        let sent = try #require(JSONSerialization.jsonObject(with: kept) as? [String: Any])
        #expect(sent["value"] == nil)
        #expect(sent["revision"] as? String == "1")
    }

    @Test func anEditIsRecognizedInAReadOnlyWhenEverythingMatches() throws {
        let asked = try edit(value: "caf\u{e9}")
        func stored(value: String, note: String = "n", id: SecretID = Fixture.stripe.id) -> SecretDetail {
            SecretDetail(id: id, key: "RENAMED", value: value, note: note, projectID: Fixture.infra.id, revision: "2")
        }
        #expect(asked.matches(stored(value: "caf\u{e9}")))
        #expect(!asked.matches(stored(value: "cafe\u{301}")), "equal text, different bytes")
        #expect(!asked.matches(stored(value: "caf\u{e9}", note: "other")))
        #expect(try edit().matches(stored(value: "anything")), "a kept value is not compared")
        // Bitwarden allows a second secret with the same key in the same project.
        #expect(!asked.matches(stored(value: "caf\u{e9}", id: SecretID(UUID()))), "a twin is not this secret")
    }
}
