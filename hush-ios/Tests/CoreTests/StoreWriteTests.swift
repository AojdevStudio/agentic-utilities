import Foundation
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
