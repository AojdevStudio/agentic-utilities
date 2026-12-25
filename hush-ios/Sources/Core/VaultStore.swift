import Foundation
import Observation

/// The app's one vault session. Views read `phase` and call these methods. API.md has the contract.
///
/// Every session change bumps `generation` first. Every await is followed by a generation check,
/// so a call that started before `lock()` or `forget()` can never unlock or repopulate the store.
/// A stale create returns only its metadata attempt.
@MainActor @Observable final class VaultStore {
    private(set) var phase: SessionPhase = .disconnected
    private(set) var pendingCreate: CreateAttempt?
    private(set) var canAcknowledgePendingCreate = false
    private(set) var vaultIdentity: VaultIdentity?
    private(set) var pendingCreateSettled = false

    @ObservationIgnored private let credentials: any CredentialStore
    @ObservationIgnored private let deviceAuthenticator: any DeviceAuthenticator
    @ObservationIgnored private let makeConnection: ConnectionFactory
    @ObservationIgnored private var connection: (any SecretConnection)?
    @ObservationIgnored private var generation: UInt64 = 0
    /// One request at a time, each with its answer in the list before the next one leaves. So an older
    /// answer never covers a newer one. Every session has its own, so a new one never waits for an old one.
    @ObservationIgnored private var turns = Turns()
    @ObservationIgnored private var hasSavedCredential = false

    init(credentials: any CredentialStore, deviceAuthenticator: any DeviceAuthenticator, makeConnection: @escaping ConnectionFactory) {
        self.credentials = credentials
        self.deviceAuthenticator = deviceAuthenticator
        self.makeConnection = makeConnection
    }

    func restore() async {
        guard phase == .disconnected else { return }
        let saved = await credentials.hasCredential()
        // A lock while this looked changes nothing about what is saved, so only the phase counts.
        guard phase == .disconnected else { return }
        hasSavedCredential = saved
        if saved { phase = .locked }
    }

    func connect(token: String, region: Region) async throws(VaultFailure) {
        let started = beginSession()
        let connection = makeConnection(region)
        self.connection = connection
        do throws(VaultFailure) {
            // The prompt comes first. A typed token can wait on the connect screen while the app is away,
            // and someone else holding the phone must not sign in with it.
            let approval = try await deviceAuthenticator.authenticate()
            defer { approval.context.invalidate() }
            try ensureCurrent(started)
            let catalog = try await signIn(token: token, region: region, on: connection, started: started)
            try await credentials.save(Credential(token: token, region: region), approval: approval)
            hasSavedCredential = true
            if started != generation, phase == .disconnected { phase = .locked }
            try ensureCurrent(started)
            phase = .unlocked(catalog)
        } catch {
            endSession(started)
            throw error
        }
    }

    func unlock() async throws(VaultFailure) {
        switch phase {
        case .unlocked: return
        case .unlocking: throw .locked
        case .disconnected: throw .notConfigured
        case .locked: break
        }
        let started = beginSession()
        let credential: Credential
        do throws(VaultFailure) {
            credential = try await credentials.load()
            try ensureCurrent(started)
        } catch {
            if error == .notConfigured { hasSavedCredential = false }
            endSession(started)
            throw error
        }
        let connection = makeConnection(credential.region)
        self.connection = connection
        do throws(VaultFailure) {
            phase = .unlocked(try await signIn(token: credential.token, region: credential.region, on: connection, started: started))
        } catch {
            endSession(started)
            throw error
        }
    }

    func refresh() async throws(VaultFailure) {
        // Before the wait: a refresh that began while a create ran does not count as looking at its result.
        let reviewable = pendingCreateSettled && pendingCreate?.vaultIdentity == vaultIdentity
            ? pendingCreate?.id : nil
        let (connection, started, turns) = try await nextTurn()
        defer { turns.end() }
        let data: BridgeWire.CatalogData = try await call(.catalog, on: connection, started: started)
        phase = .unlocked(data.catalog)
        if let reviewable, pendingCreate?.id == reviewable { canAcknowledgePendingCreate = true }
    }

    func read(_ id: SecretID) async throws(VaultFailure) -> SecretDetail {
        let (connection, started, turns) = try await nextTurn()
        defer { turns.end() }
        let data: BridgeWire.DetailData
        do {
            data = try await call(.read(id), on: connection, started: started)
        } catch {
            // The catalog listed this secret, so a refusal means that it is gone or out of reach now.
            throw error == .permission ? .missing : error
        }
        guard data.id == id else { throw failure(for: BridgeError.malformed) }
        // A read is newer than the list. Without this, the list keeps an old name or project.
        // `==` calls two spellings of one accented letter equal, and a delete compares the bytes of the key.
        let row = data.detail.summary
        if let current = phase.catalog, let old = current.secret(id),
           old != row || !old.key.utf8.elementsEqual(row.key.utf8) {
            phase = .unlocked(current.adding(row))
        }
        return data.detail
    }

    func create(_ draft: NewSecret) async -> CreateOutcome {
        guard pendingCreate == nil else { return .rejected(.createPending) }
        guard let (connection, started, turns) = try? await nextTurn() else { return .rejected(.locked) }
        defer { turns.end() }
        // From here on it leaves at once, so the attempt starts with the list as it is now.
        guard pendingCreate == nil else { return .rejected(.createPending) }
        guard let catalog = phase.catalog, let vaultIdentity else { return .rejected(.locked) }
        guard catalog.project(draft.projectID) != nil else { return .rejected(.invalidInput) }

        let attempt = CreateAttempt(
            id: UUID(), key: draft.key, projectID: draft.projectID,
            priorIDs: Set(catalog.secrets.map(\.id)), startedAt: .now, vaultIdentity: vaultIdentity
        )
        pendingCreate = attempt
        pendingCreateSettled = false
        canAcknowledgePendingCreate = false
        defer { if pendingCreate?.id == attempt.id { pendingCreateSettled = true } }

        do {
            let reply = try await connection.send(.create(draft))
            guard started == generation else { return .unconfirmed(attempt) }
            let detail = try BridgeWire.decode(BridgeWire.DetailData.self, from: reply).detail
            pendingCreate = nil
            changeList { $0.adding(detail.summary) }
            return .created(detail)
        } catch {
            guard started == generation else { return .unconfirmed(attempt) }
            let failure = failure(for: error)
            if Self.provesNothingWritten(error) {
                pendingCreate = nil
                return .rejected(failure)
            }
            return .unconfirmed(attempt)
        }
    }

    /// Sends one edit. The bridge reads first and refuses when the revision differs. A change that lands
    /// between that read and the write is not seen, because Bitwarden has no conditional write.
    func update(_ edit: SecretEdit) async -> EditOutcome {
        guard let (connection, started, turns) = try? await nextTurn() else { return .rejected(.locked) }
        defer { turns.end() }
        do {
            let reply = try await connection.send(.update(edit))
            guard started == generation else { return .unconfirmed }
            let detail = try BridgeWire.decode(BridgeWire.DetailData.self, from: reply).detail
            guard detail.id == edit.id else { throw BridgeError.malformed }
            changeList { $0.adding(detail.summary) }
            return .saved(detail)
        } catch {
            guard started == generation else { return .unconfirmed }
            let failure = failure(for: error)
            return Self.provesNothingWritten(error) ? .rejected(failure) : .unconfirmed
        }
    }

    /// Sends one delete. It goes ahead only while the secret still has the key and project of `secret`.
    func delete(_ secret: SecretSummary) async -> DeleteOutcome {
        guard let (connection, started, turns) = try? await nextTurn() else { return .rejected(.locked) }
        defer { turns.end() }
        do {
            let reply = try await connection.send(.delete(secret))
            guard started == generation else { return .unconfirmed }
            let deleted = try BridgeWire.decode(BridgeWire.DeletedData.self, from: reply)
            guard deleted.id == secret.id else { throw BridgeError.malformed }
            changeList { $0.removing(secret.id) }
            return .deleted
        } catch {
            guard started == generation else { return .unconfirmed }
            let failure = failure(for: error)
            return Self.provesNothingWritten(error) ? .rejected(failure) : .unconfirmed
        }
    }

    /// Makes or renames one project. Sends once and never retries.
    func saveProject(_ edit: ProjectEdit) async -> ProjectOutcome {
        guard let (connection, started, turns) = try? await nextTurn() else { return .rejected(.locked) }
        defer { turns.end() }
        do {
            let reply = try await connection.send(.project(edit))
            guard started == generation else { return .unconfirmed }
            let data = try BridgeWire.decode(BridgeWire.ProjectData.self, from: reply)
            guard edit.id == nil || data.id == edit.id else { throw BridgeError.malformed }
            let saved = Project(id: data.id, name: data.name)
            changeList { $0.adding(saved) }
            return .saved(saved)
        } catch {
            guard started == generation else { return .unconfirmed }
            let failure = failure(for: error)
            return Self.provesNothingWritten(error) ? .rejected(failure) : .unconfirmed
        }
    }

    func acknowledgePendingCreate() throws(VaultFailure) {
        guard let attempt = pendingCreate else { return }
        guard case .unlocked = phase, vaultIdentity == attempt.vaultIdentity,
              canAcknowledgePendingCreate else { throw .createPending }
        pendingCreate = nil
        canAcknowledgePendingCreate = false
    }

    func lock() {
        invalidate()
        phase = restingPhase
    }

    func forget() async throws(VaultFailure) {
        lock()
        let started = generation
        try await credentials.delete()
        hasSavedCredential = false
        if started == generation { phase = .disconnected }
    }

    /// Puts something the server confirmed into the list.
    private func changeList(_ change: (Catalog) -> Catalog) {
        guard let current = phase.catalog else { return }
        phase = .unlocked(change(current))
    }

    private var restingPhase: SessionPhase { hasSavedCredential ? .locked : .disconnected }

    private func invalidate() {
        generation &+= 1
        connection?.close()
        connection = nil
        vaultIdentity = nil
        canAcknowledgePendingCreate = false
        turns.cancel()
        turns = Turns()
    }

    private func beginSession() -> UInt64 {
        invalidate()
        phase = .unlocking
        return generation
    }

    private func endSession(_ started: UInt64) {
        guard started == generation else { return }
        lock()
    }

    private func ensureCurrent(_ started: UInt64) throws(VaultFailure) {
        guard started == generation else { throw .locked }
    }

    /// Waits for the requests before it. Call `end` on the turns when the answer is in the list. A lock
    /// meanwhile throws, and then nothing was sent.
    private func nextTurn() async throws(VaultFailure) -> (any SecretConnection, UInt64, Turns) {
        guard case .unlocked = phase, let connection else { throw .locked }
        let (started, turns) = (generation, turns)
        await turns.take()
        guard started == generation else {
            turns.end()
            throw .locked
        }
        return (connection, started, turns)
    }

    private func signIn(
        token: String, region: Region, on connection: any SecretConnection, started: UInt64
    ) async throws(VaultFailure) -> Catalog {
        let login: BridgeWire.LoginData = try await call(.login(token: token), on: connection, started: started)
        let data: BridgeWire.CatalogData = try await call(.catalog, on: connection, started: started)
        vaultIdentity = VaultIdentity(region: region, organizationID: login.organizationID)
        return data.catalog
    }

    private func call<Payload: Decodable>(
        _ request: BridgeRequest, on connection: any SecretConnection, started: UInt64
    ) async throws(VaultFailure) -> Payload {
        let reply: Data
        do {
            reply = try await connection.send(request)
        } catch {
            try ensureCurrent(started)
            throw failure(for: error)
        }
        try ensureCurrent(started)
        do {
            return try BridgeWire.decode(Payload.self, from: reply)
        } catch {
            throw failure(for: error)
        }
    }

    /// Maps a send or decode error to a view-safe failure, and locks when the session may be poisoned.
    private func failure(for error: any Error) -> VaultFailure {
        switch error {
        case let bridge as BridgeError:
            if bridge.poisonsSession { lock() }
            return bridge.failure
        case let failure as VaultFailure:
            if failure == .locked { lock() }
            return failure
        default:
            return .generic
        }
    }

    private static func provesNothingWritten(_ error: any Error) -> Bool {
        switch error {
        case let bridge as BridgeError: bridge.provesNothingWritten
        case let failure as VaultFailure: failure == .locked
        default: false
        }
    }
}

/// Lets one caller through at a time, in the order they came.
@MainActor private final class Turns {
    private var isTaken = false
    private var isCancelled = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    func take() async {
        guard isTaken, !isCancelled else { return isTaken = true }
        await withCheckedContinuation { waiting.append($0) }
    }

    /// The session is over. Everyone who waits goes on at once, sees that, and sends nothing.
    func cancel() {
        isCancelled = true
        waiting.forEach { $0.resume() }
        waiting = []
    }

    func end() {
        if waiting.isEmpty { isTaken = false } else { waiting.removeFirst().resume() }
    }
}
