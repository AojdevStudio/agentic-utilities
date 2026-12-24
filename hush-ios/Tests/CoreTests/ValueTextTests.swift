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
