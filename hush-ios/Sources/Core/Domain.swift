import Foundation

// Pure vault values. Nothing in this file talks to the bridge, the Keychain, or UIKit.

/// Encodes as a bare UUID string, like `ProjectID`.
nonisolated struct SecretID: Hashable, Codable, Sendable {
    let rawValue: UUID

    init(_ rawValue: UUID) { self.rawValue = rawValue }

    init(from decoder: any Decoder) throws {
        rawValue = try decoder.singleValueContainer().decode(UUID.self)
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

nonisolated struct ProjectID: Hashable, Codable, Sendable {
    let rawValue: UUID

    init(_ rawValue: UUID) { self.rawValue = rawValue }

    init(from decoder: any Decoder) throws {
        rawValue = try decoder.singleValueContainer().decode(UUID.self)
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

/// Not a secret.
nonisolated enum Region: String, Codable, CaseIterable, Sendable {
    case us, eu

    var bridgeCode: UInt32 {
        switch self {
        case .us: 0
        case .eu: 1
        }
    }
}

/// The server vault behind a session. Token rotation does not change this identity.
nonisolated struct VaultIdentity: Hashable, Sendable {
    let region: Region
    let organizationID: UUID
}

nonisolated struct Project: Identifiable, Hashable, Sendable {
    let id: ProjectID
    let name: String
}

/// A new project, or a new name for the one with this ID.
nonisolated struct ProjectEdit: Hashable, Sendable {
    let id: ProjectID?
    let name: String
}

nonisolated enum ProjectOutcome: Equatable, Sendable {
    case saved(Project)
    /// Nothing was written.
    case rejected(VaultFailure)
    /// Bitwarden may have it.
    case unconfirmed
}

/// Secret metadata. Never holds a value or a note.
nonisolated struct SecretSummary: Identifiable, Hashable, Sendable {
    let id: SecretID
    let key: String
    let projectIDs: [ProjectID]
}

/// Metadata from one refresh. Rows are sorted by name, then by ID, so equal names keep a stable order.
nonisolated struct Catalog: Hashable, Sendable {
    let projects: [Project]
    let secrets: [SecretSummary]
    private let projectsByID: [ProjectID: Project]

    init(projects: [Project], secrets: [SecretSummary]) {
        self.projects = projects.sorted { Self.precedes($0.name, $0.id.rawValue, $1.name, $1.id.rawValue) }
        self.secrets = secrets.sorted { Self.precedes($0.key, $0.id.rawValue, $1.key, $1.id.rawValue) }
        projectsByID = Dictionary(projects.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    }

    func project(_ id: ProjectID) -> Project? { projectsByID[id] }

    /// Rows where every word of `query` is in the key or a project name, ignoring case and diacritics,
    /// or starts the ID. Limited to `project` when one is given.
    func matching(query: String, project: ProjectID?) -> [SecretSummary] {
        let words = query.split(whereSeparator: \.isWhitespace).map(String.init)
        return secrets.filter { secret in
            if let project, !secret.projectIDs.contains(project) { return false }
            return words.allSatisfy { word in
                Self.contains(secret.key, word)
                    || secret.projectIDs.contains { projectsByID[$0].map { Self.contains($0.name, word) } ?? false }
                    // Shorter words would find IDs by chance.
                    || word.count >= 4 && secret.id.rawValue.uuidString.hasPrefix(word.uppercased())
            }
        }
    }

    func secret(_ id: SecretID) -> SecretSummary? { secrets.first { $0.id == id } }

    /// Adds the row, or replaces the one with the same ID.
    func adding(_ secret: SecretSummary) -> Catalog {
        Catalog(projects: projects, secrets: secrets.filter { $0.id != secret.id } + [secret])
    }

    /// Adds the project, or replaces the one with the same ID.
    func adding(_ project: Project) -> Catalog {
        Catalog(projects: projects.filter { $0.id != project.id } + [project], secrets: secrets)
    }

    func removing(_ id: SecretID) -> Catalog {
        Catalog(projects: projects, secrets: secrets.filter { $0.id != id })
    }

    private static func contains(_ haystack: String, _ needle: String) -> Bool {
        haystack.range(of: needle, options: [.caseInsensitive, .diacriticInsensitive]) != nil
    }

    private static func precedes(_ lhs: String, _ lhsID: UUID, _ rhs: String, _ rhsID: UUID) -> Bool {
        switch lhs.localizedStandardCompare(rhs) {
        case .orderedAscending: true
        case .orderedDescending: false
        case .orderedSame: lhsID.uuidString < rhsID.uuidString
        }
    }
}

/// One secret with its value. Printing or reflecting it never shows the value.
nonisolated struct SecretDetail: Identifiable, Hashable, Sendable {
    let id: SecretID
    let key: String
    let value: String
    let note: String
    let projectID: ProjectID?
    /// Opaque. Changes with every write, so an edit can tell that a newer version exists.
    let revision: String

    var summary: SecretSummary {
        SecretSummary(id: id, key: key, projectIDs: projectID.map { [$0] } ?? [])
    }
}

extension SecretDetail: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    var description: String { "SecretDetail(id: \(id.rawValue), key: \(key), value: <redacted>)" }
    var debugDescription: String { description }
    var customMirror: Mirror { Mirror(self, children: ["id": id, "key": key], displayStyle: .struct) }
}

/// A validated draft for `VaultStore.create`. Printing it never shows the value or note.
nonisolated struct NewSecret: Sendable {
    let key: String
    let value: String
    let note: String?
    let projectID: ProjectID

    enum Invalid: Error, Hashable, Sendable {
        case emptyKey, longKey, emptyValue, longValue, longNote, missingProject, unknownProject

        /// True once the person fixed the field that this is about. A nil value is one that stays as it is.
        func isFixed(key: String, value: String?, note: String, projectID: ProjectID?, in catalog: Catalog) -> Bool {
            switch self {
            case .emptyKey: !Self.trim(key).isEmpty
            case .longKey: SecretLimits.key.fits(Self.trim(key))
            case .emptyValue: value?.isEmpty != true
            case .longValue: SecretLimits.value.fits(value ?? "")
            case .longNote: SecretLimits.note.fits(Self.trim(note))
            case .missingProject, .unknownProject: projectID.flatMap { catalog.project($0) } != nil
            }
        }

        private static func trim(_ text: String) -> String { text.trimmingCharacters(in: .whitespacesAndNewlines) }
    }

    /// Trims the key, and the note as Bitwarden does. Keeps the value as typed. The project must exist in `catalog`.
    init(key: String, value: String, note: String?, projectID: ProjectID?, in catalog: Catalog) throws(Invalid) {
        self.key = try SecretLimits.check(key: key)
        try SecretLimits.check(value: value)
        self.value = value
        let trimmedNote = try SecretLimits.check(note: note ?? "")
        self.note = trimmedNote.isEmpty ? nil : trimmedNote
        guard let projectID else { throw .missingProject }
        guard catalog.project(projectID) != nil else { throw .unknownProject }
        self.projectID = projectID
    }
}

/// The SDK counts characters. The server counts the encrypted text, where accents, emoji and other scripts
/// take more room.
nonisolated struct TextLimit: Sendable {
    let characters: Int
    let encrypted: Int

    func fits(_ text: String) -> Bool {
        // "2.<iv>|<text>|<mac>" in base64. AES fills the text up to the next full block of 16 bytes.
        let blocks = (text.utf8.count / 16 + 1) * 16
        return text.unicodeScalars.count <= characters && 72 + (blocks + 2) / 3 * 4 <= encrypted
    }
}

/// What Bitwarden accepts. See Bridge/contract.md. A project name has the limit of a key.
nonisolated enum SecretLimits {
    static let key = TextLimit(characters: 500, encrypted: 1_000)
    static let value = TextLimit(characters: 25_000, encrypted: 35_000)
    static let note = TextLimit(characters: 7_000, encrypted: 10_000)

    /// Returns the trimmed key.
    @discardableResult
    static func check(key: String) throws(NewSecret.Invalid) -> String {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw .emptyKey }
        guard Self.key.fits(trimmed) else { throw .longKey }
        return trimmed
    }

    /// Nil is a value that stays as it is.
    static func check(value: String?) throws(NewSecret.Invalid) {
        guard let value else { return }
        guard !value.isEmpty else { throw .emptyValue }
        guard Self.value.fits(value) else { throw .longValue }
    }

    /// Returns the trimmed note.
    @discardableResult
    static func check(note: String) throws(NewSecret.Invalid) -> String {
        let trimmed = note.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Self.note.fits(trimmed) else { throw .longNote }
        return trimmed
    }
}

extension NewSecret: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    var description: String { "NewSecret(key: \(key), value: <redacted>)" }
    var debugDescription: String { description }
    var customMirror: Mirror { Mirror(self, children: ["key": key, "projectID": projectID], displayStyle: .struct) }
}

/// A validated edit for `VaultStore.update`. A nil value keeps the stored one. Printing it never
/// shows the value or note.
nonisolated struct SecretEdit: Sendable {
    let id: SecretID
    let revision: String
    let key: String
    let value: String?
    let note: String
    let projectID: ProjectID?

    /// Trims the key, and the note as Bitwarden does. A secret that has no project may stay without one.
    init(
        id: SecretID, revision: String, key: String, value: String?, note: String,
        projectID: ProjectID?, originalProjectID: ProjectID?, in catalog: Catalog
    ) throws(NewSecret.Invalid) {
        self.key = try SecretLimits.check(key: key)
        try SecretLimits.check(value: value)
        self.note = try SecretLimits.check(note: note)
        if projectID != originalProjectID {
            guard let projectID else { throw .missingProject }
            guard catalog.project(projectID) != nil else { throw .unknownProject }
        }
        self.id = id
        self.revision = revision
        self.value = value
        self.projectID = projectID
    }

    /// True when `detail` is this secret and already holds everything this edit asked for.
    func matches(_ detail: SecretDetail) -> Bool {
        // `==` also calls two different spellings of one accented letter equal. The bytes must match.
        detail.id == id && detail.key.utf8.elementsEqual(key.utf8) && detail.projectID == projectID
            && detail.note.trimmingCharacters(in: .whitespacesAndNewlines).utf8.elementsEqual(note.utf8)
            && value.map { detail.value.utf8.elementsEqual($0.utf8) } != false
    }
}

extension SecretEdit: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    var description: String { "SecretEdit(id: \(id.rawValue), key: \(key), value: <redacted>)" }
    var debugDescription: String { description }
    var customMirror: Mirror { Mirror(self, children: ["id": id, "key": key], displayStyle: .struct) }
}

nonisolated enum EditOutcome: Hashable, Sendable {
    case saved(SecretDetail)
    case rejected(VaultFailure)
    /// The server may or may not have the change. Never retried automatically.
    case unconfirmed
}

nonisolated enum DeleteOutcome: Hashable, Sendable {
    case deleted
    case rejected(VaultFailure)
    /// The server may or may not have deleted it. Never retried automatically.
    case unconfirmed
}

/// A create whose result is unknown. Metadata only, held in memory only.
nonisolated struct CreateAttempt: Identifiable, Hashable, Sendable {
    let id: UUID
    let key: String
    let projectID: ProjectID
    let priorIDs: Set<SecretID>
    let startedAt: Date
    let vaultIdentity: VaultIdentity

    /// Secrets that were not there before the attempt and share its key and project.
    /// Evidence for the user to review, not proof that this attempt wrote them.
    func candidates(in catalog: Catalog) -> [SecretSummary] {
        catalog.secrets.filter {
            !priorIDs.contains($0.id) && $0.key == key && $0.projectIDs.contains(projectID)
        }
    }
}

nonisolated enum CreateOutcome: Hashable, Sendable {
    case created(SecretDetail)
    case rejected(VaultFailure)
    /// The server may or may not have the secret. Never retried automatically.
    case unconfirmed(CreateAttempt)
}

/// Every failure the views can see. Raw bridge, SDK, and Keychain errors never pass through.
nonisolated enum VaultFailure: Error, Hashable, Sendable {
    case invalidInput
    case invalidToken
    case authentication
    case permission
    case network
    case locked
    case notConfigured
    case deviceAuthenticationCancelled
    case deviceAuthenticationUnavailable
    case deviceAuthenticationFailed
    case createPending
    /// The secret is gone, or the token lost access to it.
    case missing
    /// The secret changed in Bitwarden after Hush read it. Nothing was written.
    case conflict
    /// The token may read this secret and not write it.
    case readOnly
    case generic
}

nonisolated enum SessionPhase: Hashable, Sendable {
    case disconnected
    case locked
    case unlocking
    case unlocked(Catalog)
}
