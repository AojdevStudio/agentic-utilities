import Testing
@testable import Hush

struct ValueTextTests {
    @Test(arguments: [8, 12, 32, 128], [true, false])
    func aGeneratedValueHasTheLengthAndEveryKind(length: Int, hasSymbols: Bool) {
        let recipe = ValueRecipe(length: length, hasSymbols: hasSymbols)
        var seen = Set<String>()
        for _ in 0..<200 {
            let value = recipe.makeValue()
            #expect(value.count == length)
            let symbols = value.filter { !$0.isLetter && !$0.isNumber }
            let needsEscaping = Set("\"'`$\\!#& \n")
            #expect(!value.filter(\.isLowercase).isEmpty)
            #expect(!value.filter(\.isUppercase).isEmpty)
            #expect(!value.filter(\.isNumber).isEmpty)
            #expect(symbols.isEmpty != hasSymbols)
            #expect(needsEscaping.isDisjoint(with: value))
            seen.insert(value)
        }
        #expect(seen.count == 200)
    }

    @Test(arguments: [(0, 8), (1_000, 128)])
    func aLengthOutsideTheRangeIsPulledIn(asked: Int, given: Int) {
        #expect(ValueRecipe(length: asked).makeValue().count == given)
    }

    /// A certificate ends with a line break that belongs to it, so only one-line values get the offer.
    @Test(arguments: [
        ("token\n", "token"), (" token", "token"), ("token\r\n", "token"), ("two words ", "two words"),
        ("token", nil), ("", nil), (" \n", nil), ("-----BEGIN-----\nabc\n-----END-----\n", nil),
    ] as [(String, String?)])
    func strayEndsAreFoundOnOneLineValues(value: String, clean: String?) {
        #expect(ValueText.withoutStrayEnds(value) == clean)
    }

    @Test func theSizeCountsLines() {
        let (one, three) = (ValueText.size(of: "abc"), ValueText.size(of: "a\nb\r\nc"))
        #expect(one == (3, 1))
        #expect(three == (5, 3))
    }
}

struct SecretLimitsTests {
    private func problem(key: String = "KEY", value: String = "v", note: String? = nil) -> NewSecret.Invalid? {
        do throws(NewSecret.Invalid) {
            _ = try NewSecret(key: key, value: value, note: note, projectID: Fixture.infra.id, in: Fixture.catalog)
            return nil
        } catch { return error }
    }

    /// The same limits as Bridge/contract.md, so the person hears about them before anything is sent.
    @Test func theLongestTextsPassAndOneMoreIsNamed() {
        #expect(problem(key: String(repeating: "k", count: 500)) == nil)
        #expect(problem(key: String(repeating: "k", count: 501)) == .longKey)
        #expect(problem(value: String(repeating: "v", count: 25_000)) == nil)
        #expect(problem(value: String(repeating: "v", count: 25_001)) == .longValue)
        #expect(problem(note: String(repeating: "n", count: 7_000)) == nil)
        #expect(problem(note: String(repeating: "n", count: 7_001)) == .longNote)
        // One character on screen can be several scalars, and Bitwarden counts scalars.
        #expect(problem(key: String(repeating: "e\u{301}", count: 251)) == .longKey)
        // The server takes 1000, 35000 and 10000 characters of encrypted text. That is 687, 26191 and 7439 bytes.
        #expect(problem(key: String(repeating: "鍵", count: 229)) == nil)
        #expect(problem(key: String(repeating: "鍵", count: 230)) == .longKey)
        #expect(problem(value: String(repeating: "鍵", count: 8_730)) == nil)
        #expect(problem(value: String(repeating: "鍵", count: 8_731)) == .longValue)
        #expect(problem(note: String(repeating: "鍵", count: 2_479)) == nil)
        #expect(problem(note: String(repeating: "鍵", count: 2_480)) == .longNote)
    }

    @Test func aBlankNoteIsNoNote() throws {
        let secret = try NewSecret(key: "KEY", value: " v ", note: " \n ", projectID: Fixture.infra.id, in: Fixture.catalog)
        #expect(secret.note == nil)
        #expect(secret.value == " v ")
    }

    @Test func aLongValueIsNamedUntilItIsShorter() {
        let long = String(repeating: "v", count: 25_001)
        let id = Fixture.infra.id
        #expect(!NewSecret.Invalid.longValue.isFixed(key: "K", value: long, note: "", projectID: id, in: Fixture.catalog))
        #expect(NewSecret.Invalid.longValue.isFixed(key: "K", value: "v", note: "", projectID: id, in: Fixture.catalog))
        #expect(NewSecret.Invalid.longKey.isFixed(key: "", value: "v", note: "", projectID: id, in: Fixture.catalog))
    }
}
