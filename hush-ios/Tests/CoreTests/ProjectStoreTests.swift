import Foundation
import os
import Testing
@testable import Hush

@MainActor @Suite(.serialized, .timeLimit(.minutes(1))) struct ProjectStoreTests {
    private let sent = OSAllocatedUnfairLock(initialState: [ProjectEdit]())

    private func unlocked(_ reply: @escaping @Sendable (ProjectEdit) async -> Data) async throws -> VaultStore {
        let sent = sent
        let backend = FakeBackend { request in
            switch request {
            case .login: return Reply.login()
            case .project(let edit):
                sent.withLock { $0.append(edit) }
                return await reply(edit)
            default: return Reply.catalog(Catalog(projects: [Fixture.infra, Fixture.cafe], secrets: [Fixture.stripe]))
            }
        }
        let store = VaultStore(credentials: FakeCredentialStore(saved: Credential(token: "0.test", region: .us)),
                               deviceAuthenticator: FakeDeviceAuthenticator(), makeConnection: backend.factory)
        await store.restore()
        try await store.unlock()
        return store
    }

    @Test func aNewProjectAndARenameReachTheList() async throws {
        let id = UUID()
        let store = try await unlocked { edit in
            Reply.ok(["id": (edit.id?.rawValue ?? id).uuidString, "name": edit.name])
        }
        let shop = Project(id: ProjectID(id), name: "Shop")
        #expect(await store.saveProject(ProjectEdit(id: nil, name: "Shop")) == .saved(shop))
        #expect(store.phase.catalog?.project(shop.id) == shop)
        _ = await store.saveProject(ProjectEdit(id: Fixture.cafe.id, name: "Bakery"))
        #expect(store.phase.catalog?.project(Fixture.cafe.id)?.name == "Bakery")
        #expect(store.phase.catalog?.projects.count == 3)
        #expect(store.phase.catalog?.secrets == [Fixture.stripe])
    }

    /// Only a clear refusal means that nothing was written. Nothing is sent a second time.
    @Test(arguments: [("read_only", ProjectOutcome.rejected(.readOnly)), ("network", .rejected(.network)), ("unknown_write", .unconfirmed)])
    func aProjectThatWasNotConfirmedLeavesTheListAlone(code: String, outcome: ProjectOutcome) async throws {
        let store = try await unlocked { _ in Reply.error(code) }
        let before = store.phase
        #expect(await store.saveProject(ProjectEdit(id: nil, name: "Shop")) == outcome)
        #expect(store.phase == before)
        #expect(sent.withLock { $0.count } == 1)
    }

    @Test func aRenameThatAnswersWithAnotherIDStaysUnknown() async throws {
        let store = try await unlocked { edit in Reply.ok(["id": UUID().uuidString, "name": edit.name]) }
        #expect(await store.saveProject(ProjectEdit(id: Fixture.cafe.id, name: "Bakery")) == .unconfirmed)
        #expect(store.phase.catalog?.project(Fixture.cafe.id)?.name != "Bakery")
    }

    @Test func aLockWhileAProjectIsOnItsWayStaysUnknown() async throws {
        let (left, gate) = (Gate(), Gate())
        let store = try await unlocked { edit in
            await left.open(); await gate.wait()
            return Reply.ok(["id": UUID().uuidString, "name": edit.name])
        }
        let save = Task { await store.saveProject(ProjectEdit(id: nil, name: "Shop")) }
        await left.wait()
        store.lock()
        await gate.open()
        #expect(await save.value == .unconfirmed)
        #expect(store.phase == .locked)
    }

    /// A printed request does not show the name. A project name can say what it is for.
    @Test func theRequestCarriesTheIDOnlyForARename() throws {
        let new = try JSONSerialization.jsonObject(with: BridgeWire.encode(.project(ProjectEdit(id: nil, name: "Shop")))) as? [String: String]
        #expect(new == ["op": "project", "name": "Shop"])
        let rename = try JSONSerialization.jsonObject(with: BridgeWire.encode(.project(ProjectEdit(id: Fixture.cafe.id, name: "Shop")))) as? [String: String]
        #expect(rename?["id"]?.lowercased() == Fixture.cafe.id.rawValue.uuidString.lowercased())
        #expect(!"\(BridgeRequest.project(ProjectEdit(id: nil, name: "Shop")))".contains("Shop"))
    }
}
