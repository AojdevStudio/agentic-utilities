# Hush Core API

This is the contract between the Core files and the app views. Everything here lives in the single app module `Hush`. Tests use `@testable import Hush`. Nothing is `public`.

## Files

| File | What it owns |
|---|---|
| `Domain.swift` | IDs, `Region`, `VaultIdentity`, `Project`, `SecretSummary`, `Catalog`, `SecretDetail`, `NewSecret`, `SecretEdit`, `CreateAttempt`, `CreateOutcome`, `EditOutcome`, `DeleteOutcome`, `ProjectEdit`, `ProjectOutcome`, `VaultFailure`, `SessionPhase`. Pure values. |
| `ValueText.swift` | `ValueRecipe` makes a random value. `ValueText` finds stray ends and counts lines. Pure values. |
| `BridgeWire.swift` | `BridgeRequest`, the JSON request encoder, and the reply decoder. No C. |
| `SecretConnection.swift` | The `SecretConnection` protocol. Tests use a fake. |
| `SDKConnection.swift` | Production `SecretConnection` over the `HushBridge` C module, and `VaultStore.live()`. The only file that imports `HushBridge`. |
| `VaultStore.swift` | `@MainActor @Observable` session state. The only object views call for vault work. |
| `DeviceSecurity.swift` | `Credential`, `CredentialStore`, `KeychainCredentialStore`, `DeviceAuthenticator`, `LocalDeviceAuthenticator`. |
| `Clipboard.swift` | `@MainActor` local, expiring pasteboard copy. |
| `PinStore.swift` | The IDs of pinned secrets in `UserDefaults`. Never a key, a value or a note. |

## Values

```swift
struct SecretID: Hashable, Codable, Sendable { let rawValue: UUID }
struct ProjectID: Hashable, Codable, Sendable { let rawValue: UUID }

enum Region: String, Codable, CaseIterable, Sendable { case us, eu }
// Not a secret. The app may keep the last picked region in @AppStorage.
struct VaultIdentity: Hashable, Sendable { let region: Region; let organizationID: UUID }

struct Project: Identifiable, Hashable, Sendable { let id: ProjectID; let name: String }
struct SecretSummary: Identifiable, Hashable, Sendable { let id: SecretID; let key: String; let projectIDs: [ProjectID] }

struct Catalog: Hashable, Sendable {
    init(projects: [Project], secrets: [SecretSummary])   // sorts both by name, then by ID
    let projects: [Project]
    let secrets: [SecretSummary]
    func project(_ id: ProjectID) -> Project?
    func matching(query: String, project: ProjectID?) -> [SecretSummary]
}
```

`matching` is pure. It trims the query. An empty query keeps every row. A row matches when each word of the query is in its key or in the name of one of its projects, so two words can match in different places. A word of four or more characters also matches the start of the ID. Case and diacritics are ignored. `project` keeps only rows in that project. Two secrets with the same key stay two rows with two IDs.

```swift
struct SecretDetail: Identifiable, Hashable, Sendable {
    let id: SecretID; let key: String; let value: String; let note: String; let projectID: ProjectID?
    let revision: String   // opaque, changes with every write
}
```

`description`, `debugDescription`, and the mirror redact `value`. The store never keeps a detail. The view that asked for it owns it and must drop it on lock and on background.

```swift
struct NewSecret: Sendable {
    init(key: String, value: String, note: String?, projectID: ProjectID?, in catalog: Catalog) throws(NewSecret.Invalid)
    let key: String       // trimmed
    let value: String     // as typed, must not be empty
    let note: String?     // trimmed, nil when blank
    let projectID: ProjectID
    enum Invalid: Error { case emptyKey, longKey, emptyValue, longValue, longNote, missingProject, unknownProject }
}
```

Errors are checked in this order: key, value, note, project. `SecretLimits` holds the lengths that Bitwarden takes. Use `Invalid` to mark form fields. `Invalid.isFixed` says whether the person fixed that field since.

## Session

```swift
enum SessionPhase: Hashable, Sendable {
    case disconnected        // no saved credential
    case locked              // a credential is saved, no live session
    case unlocking           // connect or unlock is running
    case unlocked(Catalog)
}

@MainActor @Observable final class VaultStore {
    static func live() -> VaultStore           // production wiring
    private(set) var phase: SessionPhase       // starts .disconnected
    private(set) var pendingCreate: CreateAttempt?
    private(set) var canAcknowledgePendingCreate: Bool
    private(set) var vaultIdentity: VaultIdentity?
    private(set) var pendingCreateSettled: Bool

    func restore() async                       // at launch: .disconnected -> .locked if a credential is saved. No prompt.
    func connect(token: String, region: Region) async throws(VaultFailure)
    func unlock() async throws(VaultFailure)
    func refresh() async throws(VaultFailure)
    func read(_ id: SecretID) async throws(VaultFailure) -> SecretDetail
    func create(_ draft: NewSecret) async -> CreateOutcome
    func update(_ edit: SecretEdit) async -> EditOutcome
    func delete(_ secret: SecretSummary) async -> DeleteOutcome
    func saveProject(_ edit: ProjectEdit) async -> ProjectOutcome
    func acknowledgePendingCreate() throws(VaultFailure)
    func lock()                                // synchronous
    func forget() async throws(VaultFailure)
}
```

### What each call does

- `connect`: asks for device authentication, signs in with the token, loads the catalog, then saves token and region as one Keychain record. The prompt comes first, so nobody else can use a token that waits on the connect screen. The record is saved only when all four steps pass. Any failure leaves the old saved credential as it was. Callable from `.disconnected` or `.locked` (replace a token). On success the phase is `.unlocked`.
- `unlock`: reads the saved credential (this shows the device authentication prompt), signs in, and loads the catalog. A cancelled prompt throws `.deviceAuthenticationCancelled` and keeps the credential. A rejected token throws `.invalidToken` and keeps the credential. Offer `forget()` then `connect` to replace it.
- `refresh`: reloads the catalog. Needs `.unlocked`.
- `read`: fetches one secret with its value. No value is cached. The catalog row takes the key and project of the read. Throws `.missing` when the secret is gone or out of reach.
- `create`: see below.
- `update`: sends one `SecretEdit`. The bridge reads first and refuses when the revision differs. A change that lands between that read and the write is not seen. A nil value keeps the stored one. Returns `.saved` with the new detail and updates the catalog, `.rejected` when nothing was written, or `.unconfirmed`. Never call it again on `.unconfirmed`. Read the secret and compare.
- `delete`: sends one delete for the ID, key, and project of a `SecretSummary`. Returns `.deleted` and removes the row, `.rejected`, or `.unconfirmed`. Refresh to settle an unconfirmed one.
- `saveProject`: makes a project when `ProjectEdit.id` is nil, or renames that one. Sends once. Returns `.saved` with the project and updates the catalog, `.rejected` when nothing was written, or `.unconfirmed`. Never call it again on `.unconfirmed`. Refresh, then look for the new name under the ID of a rename. For a new project look for the name, which must not have been in the catalog before.
- Requests go one at a time, in the order of the calls. Each answer is in the catalog before the next request leaves. A call that still waits when Hush locks is never sent.
- `lock`: sets the phase at once (`.locked`, or `.disconnected` when nothing is saved) and drops the live session. Calls still in flight cannot unlock or repopulate the store. Reads drop late values and throw `.locked`. Call it when the scene goes to the background. A create in flight ends `.unconfirmed` with its metadata attempt.
- `forget`: drops the session and deletes the saved credential without contacting the server. Ends in `.disconnected`. It keeps any pending create attempt.

### Create

```swift
struct CreateAttempt: Identifiable, Hashable, Sendable {
    let id: UUID; let key: String; let projectID: ProjectID; let priorIDs: Set<SecretID>; let startedAt: Date; let vaultIdentity: VaultIdentity
    func candidates(in catalog: Catalog) -> [SecretSummary]   // new IDs with the same key and project
}

enum CreateOutcome: Hashable, Sendable {
    case created(SecretDetail)       // the store also adds the summary to the catalog
    case rejected(VaultFailure)      // nothing was written. Keep the draft.
    case unconfirmed(CreateAttempt)  // the server may or may not have it
}
```

Rules:

1. One create is sent at most once. There is no automatic retry.
2. While `pendingCreate` is set, `create` returns `.rejected(.createPending)` without sending.
3. While the create is in flight, `pendingCreateSettled` is false. Show that Hush is waiting for a reply. A refresh that began before it settled cannot enable acknowledgment.
4. After `.unconfirmed`, the user refreshes the original vault. Only a successful `refresh()` with the attempt's region and organization sets `canAcknowledgePendingCreate`. Show `attempt.candidates(in: catalog)` as evidence, not proof.
5. `acknowledgePendingCreate()` clears the attempt only while the original vault is unlocked and refreshed. Otherwise it throws `.createPending`. Locking or changing the session resets review permission. A rotated token for the same region and organization can review the attempt after a new refresh.
6. The attempt holds only key, project, prior IDs, start time, and vault identity, in memory. It survives lock and forget. It never holds the token, value, or note. `vaultIdentity` is nil outside a live signed-in session.

## Failures

```swift
enum VaultFailure: Error, Hashable, Sendable {
    case invalidInput, invalidToken, authentication, permission, network, locked,
         notConfigured, deviceAuthenticationCancelled, deviceAuthenticationUnavailable,
         deviceAuthenticationFailed, createPending, missing, conflict, readOnly, generic
}
```

Raw bridge, SDK, and Keychain errors never reach the views. A malformed bridge reply is `.generic`. A bridge `locked` or `internal` code, or a malformed reply, also locks the store because the session may be poisoned.

## Clipboard

```swift
@MainActor final class Clipboard {
    init(pasteboard: UIPasteboard = .general, lifetime: Duration = .seconds(30))
    let lifetime: Duration
    func copy(_ value: String)   // localOnly: true, expirationDate: now + lifetime
    func copyPlain(_ text: String)   // a key or an ID: no expiry, and a lock leaves it
    func clearIfOwned()          // clears only if nothing else was copied since
    var holdsOurs: Bool          // false as soon as anything else was copied
    var changeCount: Int         // changes with every copy, also by iOS or another app
}
```

`copy` also schedules `clearIfOwned` after the lifetime. Call `clearIfOwned` on lock if you want the value gone before the system expiry. Call `release` when the app leaves the foreground, so another app can paste the value until the system expiry. After `release`, `clearIfOwned` skips the value. Call `reclaim` when the app is active again, so the next `clearIfOwned` clears it if nothing was copied after it.

## Pins

`PinStore` keeps pinned secrets as a list of UUID strings under `list.pinnedSecretIDs`. The app removes the pins of secrets that the vault does not have after every sign-in, unlock and refresh. Forget token removes them all.

## Bridge wire format (Core side)

Core sends one UTF-8 JSON object per `hush_session_call`:

| Request | JSON | `data` on success |
|---|---|---|
| login | `{"op":"login","token":"…"}` | `{"organizationID":"uuid"}` |
| catalog | `{"op":"catalog"}` | `{"projects":[{"id","name"}],"secrets":[{"id","key","projectIDs":[…]}]}` |
| read | `{"op":"read","id":"uuid"}` | `{"id","key","value","note","projectID","revision"}` (`projectID` may be null) |
| create | `{"op":"create","key","value","note","projectID"}` | same as read |
| update | `{"op":"update","id","revision","key","value"?,"note","projectID"?}` | same as read |
| delete | `{"op":"delete","id","key","projectID"?}` | `{"id":"uuid"}` |
| project | `{"op":"project","id"?,"name"}` | `{"id","name"}` |

Replies: `{"ok":true,"data":…}` or `{"ok":false,"error":{"code":"…"}}`. Codes: `invalid_request`, `invalid_token`, `authentication`, `permission`, `network`, `locked`, `unknown_create`, `missing`, `conflict`, `read_only`, `unknown_write`, `internal`. This matches `Bridge/contract.md`. For a write, `invalid_request`, `authentication`, `permission`, `locked`, `network`, `missing`, `conflict` and `read_only` count as rejected: nothing was written. Every other failure of a write is unconfirmed.

The bridge also rejects with `invalid_request` a key or a project name over 500 characters, a value over 25000, a note over 7000, or a note that is only whitespace. `NewSecret`, `SecretEdit` and the project question check the same limits before anything is sent, and the server's own limit on the encrypted text (see `TextLimit` and Bridge/contract.md).

## Build needs

- The `HushBridge` XCFramework headers must ship a `module.modulemap` that declares `module HushBridge`, so `import HushBridge` works in `SDKConnection.swift`.
- Link frameworks: Security, LocalAuthentication, UIKit, Observation.
- iOS 17 or later (`OSAllocatedUnfairLock`, `@Observable`).
- Works with Swift 6 strict concurrency, with default actor isolation set to either `nonisolated` or `MainActor`.

After a lock, a list that still shows a secret does not prove that an earlier delete failed. The delete can still be on its way.
