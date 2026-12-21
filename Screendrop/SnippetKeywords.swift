/// Spots a snippet's keyword at the end of what was typed. It holds only the last few characters, one more than the
/// longest keyword, and forgets them at every click, shortcut, arrow, Return, Tab or Escape.
nonisolated struct SnippetKeywordMatcher {
    /// A shorter keyword would go off in the middle of ordinary words.
    static let minimumLength = 2

    /// Longest first, so "my;sig" wins over ";sig" when both end what was typed.
    private let keywords: [(keyword: [Character], id: String)]
    private var typed: [Character] = []

    init(_ keywords: [(keyword: String, id: String)] = []) {
        self.keywords = keywords.map { (Array($0.keyword), $0.id) }
            .filter { $0.0.count >= Self.minimumLength }
            .sorted { $0.0.count > $1.0.count }
    }

    var isEmpty: Bool { keywords.isEmpty }

    /// The one of `others` that can't work beside `keyword`: ";sig" goes off before ";sign" is typed out, and of two
    /// that are the same only one goes off.
    static func clash(of keyword: String, with others: [String]) -> String? {
        func hides(_ one: String, _ other: String) -> Bool {
            var matcher = SnippetKeywordMatcher([(one, one)])
            return other.enumerated().contains { index, character in
                matcher.type(String(character)) != nil && (index < other.count - 1 || one.count == other.count)
            }
        }
        return others.first { hides($0, keyword) || hides(keyword, $0) }
    }

    /// The snippet whose keyword `text` just finished, and how many characters to delete.
    mutating func type(_ text: String) -> (id: String, length: Int)? {
        // Return, Tab and Escape are control characters; arrows and function keys are in a private range.
        guard !text.isEmpty, text.unicodeScalars.allSatisfy({ $0.value >= 0x20 && $0.value != 0x7F && !(0xF700...0xF8FF).contains($0.value) }) else {
            typed = []
            return nil
        }
        typed += text
        for (keyword, id) in keywords where typed.count >= keyword.count && typed.suffix(keyword.count).elementsEqual(keyword) {
            // "brb" isn't the end of "abrb"; ";sig" goes off anywhere.
            let before = typed.dropLast(keyword.count).last
            if let before, before.isLetter || before.isNumber, keyword[0].isLetter || keyword[0].isNumber { continue }
            typed = []
            return (id, keyword.count)
        }
        typed = typed.suffix(keywords.first?.keyword.count ?? 0)
        return nil
    }

    mutating func deleteBackward(byWord: Bool = false) {
        if byWord { reset() }
        else { _ = typed.popLast() }
    }

    mutating func reset() {
        typed = []
    }
}
