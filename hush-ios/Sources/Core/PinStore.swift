import Foundation

/// Remembers which secrets are pinned. It writes only their IDs, never a key, a value or a note.
nonisolated struct PinStore {
    static let storageKey = "list.pinnedSecretIDs"

    var defaults: UserDefaults = .standard

    func load() -> Set<SecretID> {
        Set((defaults.stringArray(forKey: Self.storageKey) ?? []).compactMap { UUID(uuidString: $0).map(SecretID.init) })
    }

    func save(_ pins: Set<SecretID>) {
        if pins.isEmpty {
            defaults.removeObject(forKey: Self.storageKey)
        } else {
            defaults.set(pins.map(\.rawValue.uuidString).sorted(), forKey: Self.storageKey)
        }
    }
}
