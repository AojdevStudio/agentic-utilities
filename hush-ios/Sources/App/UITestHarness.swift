#if DEBUG
import Foundation
import LocalAuthentication
import os

/// Debug builds only. When UI tests set `HUSH_UI_TEST_SCENARIO`, the app runs against an in-memory
/// fake of the external boundaries: bridge, Keychain, and device authentication. Release builds
/// compile none of this. It proves view behavior only, never a live Bitwarden connection.
enum UITestHarness {
    enum Scenario: String {
        /// No saved token. Any non-empty token connects.
        case fresh
        /// A token is saved. Unlock succeeds without a prompt.
        case saved
        /// Like `saved`, but the first device prompt is cancelled.
        case cancelledUnlock
        /// Like `saved`, but the second device prompt is cancelled.
        case cancelledReturn
        /// Like `saved`, but every create is stored and its reply is lost.
        case lostCreateReply
        /// Like `saved`, but every edit and delete is stored and its reply is lost.
        case lostWriteReply
        /// Like `saved`, but the token may not change anything.
        case readOnly
        /// Like `saved`, but someone else changes the note just before the first save of an edit.
        case changedElsewhere
        /// Like `saved`, but a delete takes 40 seconds and its reply is lost.
        case lateDelete
        /// Like `saved`, but with names, a value and a note that are far longer than a screen is wide.
        case longText

        /// Which device prompt the user cancels, counted from 1.
        var cancelledLoad: Int? {
            switch self {
            case .cancelledUnlock: 1
            case .cancelledReturn: 2
            case .fresh, .saved, .lostCreateReply, .lostWriteReply, .readOnly, .changedElsewhere, .lateDelete, .longText: nil
            }
        }
    }

    @MainActor static func store(environment: [String: String] = ProcessInfo.processInfo.environment) -> VaultStore? {
        guard let raw = environment["HUSH_UI_TEST_SCENARIO"], let scenario = Scenario(rawValue: raw) else { return nil }
        // A test that failed in dark mode must not leave it on for the next one. A launch argument still counts.
        UserDefaults.standard.removeObject(forKey: AppearanceKey.darkMode)
        let server = FakeServer(scenario: scenario)
        return VaultStore(
            credentials: FakeCredentials(saved: scenario != .fresh, cancelledLoad: scenario.cancelledLoad),
            deviceAuthenticator: FakeAuthenticator(),
            makeConnection: { _ in FakeConnection(server: server) }
        )
    }

    /// Outlives a slow UI test runner, which can take more than 30 seconds from Copy to Paste.
    @MainActor static func clipboard(environment: [String: String] = ProcessInfo.processInfo.environment) -> Clipboard? {
        guard environment["HUSH_UI_TEST_SCENARIO"].flatMap(Scenario.init) != nil else { return nil }
        return Clipboard(lifetime: .seconds(300))
    }
}

/// Placeholder vault. Two secrets share a key and project on purpose.
private final class FakeServer: Sendable {
    let organizationID = UUID()
    private struct Row: Sendable {
        let id = UUID()
        var key: String
        var value: String
        var note: String
        var projectID: UUID
        var revision = UUID().uuidString
    }

    private struct State: Sendable {
        var projects: [(id: UUID, name: String)]
        var rows: [Row]
    }

    private let losesCreateReply: Bool
    private let losesWriteReply: Bool
    let isDeleteLate: Bool
    private let isReadOnly: Bool
    private let changesOnce: OSAllocatedUnfairLock<String?>
    private let state: OSAllocatedUnfairLock<State>

    init(scenario: UITestHarness.Scenario) {
        losesCreateReply = scenario == .lostCreateReply
        losesWriteReply = scenario == .lostWriteReply || scenario == .lateDelete
        isDeleteLate = scenario == .lateDelete
        isReadOnly = scenario == .readOnly
        changesOnce = OSAllocatedUnfairLock(initialState: scenario == .changedElsewhere ? "note from someone else" : nil)
        let alpha = UUID()
        let beta = UUID()
        let long = scenario == .longText
        let longRow = Row(
            key: "AN_EXAMPLE_KEY_THAT_GOES_ON_FOR_MUCH_LONGER_THAN_ANY_PHONE_IS_WIDE",
            value: (1 ... 40).map { "placeholder-line-\($0)-" + String(repeating: "x", count: 60) }.joined(separator: "\n"),
            note: String(repeating: "A placeholder note that keeps going. ", count: 30), projectID: beta
        )
        state = OSAllocatedUnfairLock(initialState: State(
            projects: [(alpha, "Example Alpha"), (beta, long ? "Example Beta with a project name that is far too long for one line" : "Example Beta")],
            rows: (long ? [longRow] : []) + [
                Row(key: "EXAMPLE_TOKEN", value: "placeholder-one", note: "placeholder note", projectID: alpha),
                Row(key: "EXAMPLE_TOKEN", value: "placeholder-two", note: "", projectID: alpha),
                Row(key: "EXAMPLE_TOKEN", value: "placeholder-three", note: "", projectID: beta),
                Row(key: "SAMPLE_URL", value: "placeholder-four", note: "", projectID: beta),
            ]
        ))
    }

    func catalog() -> Data {
        state.withLock { state in
            reply(ok: [
                "projects": state.projects.map { ["id": $0.id.uuidString, "name": $0.name] },
                "secrets": state.rows.map { ["id": $0.id.uuidString, "key": $0.key, "projectIDs": [$0.projectID.uuidString]] },
            ])
        }
    }

    func read(_ id: SecretID) -> Data {
        state.withLock { state in
            guard let row = state.rows.first(where: { $0.id == id.rawValue }) else { return reply(error: "permission") }
            return detail(row)
        }
    }

    func create(_ draft: NewSecret) -> Data {
        guard !isReadOnly else { return reply(error: "permission") }
        let row = Row(key: draft.key, value: draft.value, note: draft.note ?? "", projectID: draft.projectID.rawValue)
        state.withLock { $0.rows.append(row) }
        return losesCreateReply ? reply(error: "unknown_create") : detail(row)
    }

    func update(_ edit: SecretEdit) -> Data {
        state.withLock { state in
            guard let index = state.rows.firstIndex(where: { $0.id == edit.id.rawValue }) else { return reply(error: "missing") }
            guard !isReadOnly else { return reply(error: "read_only") }
            guard state.rows[index].revision == edit.revision else { return reply(error: "conflict") }
            if let someone = changesOnce.withLock({ change in defer { change = nil }; return change }) {
                state.rows[index].note = someone
                state.rows[index].revision = UUID().uuidString
                return reply(error: "conflict")
            }
            state.rows[index].key = edit.key
            state.rows[index].note = edit.note
            if let value = edit.value { state.rows[index].value = value }
            if let project = edit.projectID { state.rows[index].projectID = project.rawValue }
            state.rows[index].revision = UUID().uuidString
            return losesWriteReply ? reply(error: "unknown_write") : detail(state.rows[index])
        }
    }

    func delete(_ secret: SecretSummary) -> Data {
        state.withLock { state in
            guard let index = state.rows.firstIndex(where: { $0.id == secret.id.rawValue }) else { return reply(error: "missing") }
            guard state.rows[index].key.utf8.elementsEqual(secret.key.utf8),
                  state.rows[index].projectID == secret.projectIDs.first?.rawValue else { return reply(error: "conflict") }
            guard !isReadOnly else { return reply(error: "read_only") }
            state.rows.remove(at: index)
            return losesWriteReply ? reply(error: "unknown_write") : reply(ok: ["id": secret.id.rawValue.uuidString])
        }
    }

    func save(_ project: ProjectEdit) -> Data {
        guard !isReadOnly else { return reply(error: "read_only") }
        return state.withLock { state in
            let id = project.id?.rawValue ?? UUID()
            // Bitwarden answers a rename of an unknown project with "not found". The bridge calls every refusal
            // of a project save `read_only`, see its contract.
            guard project.id == nil || state.projects.contains(where: { $0.id == id }) else { return reply(error: "read_only") }
            state.projects.removeAll { $0.id == id }
            state.projects.append((id, project.name))
            return losesWriteReply ? reply(error: "unknown_write") : reply(ok: ["id": id.uuidString, "name": project.name])
        }
    }

    private func detail(_ row: Row) -> Data {
        reply(ok: ["id": row.id.uuidString, "key": row.key, "value": row.value, "note": row.note, "projectID": row.projectID.uuidString, "revision": row.revision])
    }
}

private func reply(ok data: Any) -> Data {
    (try? JSONSerialization.data(withJSONObject: ["ok": true, "data": data])) ?? Data()
}

private func reply(error code: String) -> Data {
    (try? JSONSerialization.data(withJSONObject: ["ok": false, "error": ["code": code]])) ?? Data()
}

private final class FakeConnection: SecretConnection {
    private let server: FakeServer
    private let closed = OSAllocatedUnfairLock(initialState: false)

    init(server: FakeServer) { self.server = server }

    func send(_ request: BridgeRequest) async throws -> Data {
        if closed.withLock({ $0 }) { throw VaultFailure.locked }
        // A real reply takes time, and the form is on screen meanwhile. Instant replies once hid a freeze.
        switch request {
        case .delete where server.isDeleteLate: try? await Task.sleep(for: .seconds(40))
        case .create, .update, .delete, .project: try? await Task.sleep(for: .milliseconds(300))
        case .login, .catalog, .read: break
        }
        return switch request {
        case .login: reply(ok: ["organizationID": server.organizationID.uuidString])
        case .catalog: server.catalog()
        case .read(let id): server.read(id)
        case .create(let draft): server.create(draft)
        case .update(let edit): server.update(edit)
        case .delete(let secret): server.delete(secret)
        case .project(let project): server.save(project)
        }
    }

    func close() { closed.withLock { $0 = true } }
}

private final class FakeCredentials: CredentialStore {
    private let saved: OSAllocatedUnfairLock<Credential?>
    private let loads = OSAllocatedUnfairLock(initialState: 0)
    private let cancelledLoad: Int?

    init(saved: Bool, cancelledLoad: Int?) {
        self.cancelledLoad = cancelledLoad
        self.saved = OSAllocatedUnfairLock(initialState: saved ? Credential(token: "ui-test-placeholder", region: .us) : nil)
    }

    func hasCredential() async -> Bool { saved.withLock { $0 != nil } }

    func load() async throws(VaultFailure) -> Credential {
        let load = loads.withLock { count in
            count += 1
            return count
        }
        if load == cancelledLoad { throw .deviceAuthenticationCancelled }
        guard let credential = saved.withLock({ $0 }) else { throw .notConfigured }
        return credential
    }

    func save(_ credential: Credential, approval: DeviceApproval) async throws(VaultFailure) { saved.withLock { $0 = credential } }

    func delete() async throws(VaultFailure) { saved.withLock { $0 = nil } }
}

private struct FakeAuthenticator: DeviceAuthenticator {
    func authenticate() async throws(VaultFailure) -> DeviceApproval { DeviceApproval(context: LAContext()) }
}
#endif
