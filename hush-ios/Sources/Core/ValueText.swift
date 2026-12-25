import Foundation

/// How to make a new random value. The symbols need no escaping inside quotes or after `KEY=`.
nonisolated struct ValueRecipe: Equatable, Sendable {
    static let lengths = 8...128

    var length = 32
    var hasSymbols = true

    private static let letters = [Array("abcdefghijklmnopqrstuvwxyz"), Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ"), Array("0123456789")]
    private static let symbols = Array("-_.~@%+=:,")

    /// Holds at least one character of every kind. The system generator is cryptographically secure.
    func makeValue() -> String {
        let kinds = Self.letters + (hasSymbols ? [Self.symbols] : [])
        let all = kinds.flatMap(\.self)
        let count = min(max(length, Self.lengths.lowerBound), Self.lengths.upperBound)
        // A new draw keeps every accepted value equally likely. Placing one of each kind would not.
        while true {
            let value = (0..<count).map { _ in all[Int.random(in: all.indices)] }
            if kinds.allSatisfy({ kind in value.contains(where: kind.contains) }) { return String(value) }
        }
    }
}

nonisolated enum ValueText {
    /// `value` without the space or line break that a copy often adds at the ends. Nil when there is
    /// nothing to remove, or when the value has several lines, where an end line break can belong to it.
    static func withoutStrayEnds(_ value: String) -> String? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != value, !trimmed.contains(where: \.isNewline) else { return nil }
        return trimmed
    }

    /// Says how much is there without showing any of it.
    static func size(of value: String) -> (characters: Int, lines: Int) {
        (value.count, value.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).count)
    }
}
