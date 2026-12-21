import Foundation

/// The launcher's calculator: sums ("12 × 3"), percentages ("20% of 85", "80 + 10%", "15% off 60") and units
/// ("10 km in miles", "72f to c"). Anything else is nil, after one pass over at most `maxLength` characters.
nonisolated struct LauncherCalculation: Equatable, Sendable {
    /// What was typed.
    let expression: String
    /// The answer as shown: thousands grouped, with its unit.
    let answer: String
    /// The answer to copy: the number alone.
    let plain: String

    /// Longer isn't a sum anyone types, and it bounds how deep brackets can nest.
    private static let maxLength = 200

    static func evaluate(_ query: String, locale: Locale = .current) -> LauncherCalculation? {
        guard query.utf8.count <= maxLength, query.utf8.contains(where: { (48...57).contains($0) }) else { return nil }
        let expression = query.trimmingCharacters(in: CharacterSet(charactersIn: " ="))
        let text = expression.lowercased().filter { !"$€£".contains($0) }

        if let (value, unit) = LauncherUnits.convert(text, evaluate: { number($0, locale: locale)?.value }) {
            // Four decimals, or six digits for less than one.
            let precision: NumberFormatStyleConfiguration.Precision = abs(value) >= 1 ? .fractionLength(0...4) : .significantDigits(1...6)
            return LauncherCalculation(expression: expression, answer: "\(format(value, precision, grouped: true, locale: locale)) \(unit)",
                                       plain: format(value, precision, grouped: false, locale: locale))
        }
        guard let (value, isSum) = number(text, locale: locale), isSum else { return nil }
        // Fifteen digits is what a Double holds exactly, so 0.1 + 0.2 shows 0.3.
        return LauncherCalculation(expression: expression, answer: format(value, .significantDigits(1...15), grouped: true, locale: locale),
                                   plain: format(value, .significantDigits(1...15), grouped: false, locale: locale))
    }

    /// The value of the whole of `text`, and whether there was anything to work out in it.
    private static func number(_ text: String, locale: Locale) -> (value: Double, isSum: Bool)? {
        var parser = LauncherSumParser(text, decimalComma: locale.decimalSeparator == ",")
        guard let value = parser.sum()?.value, parser.isAtEnd, value.isFinite else { return nil }
        return (value, parser.operations > 0)
    }

    private static func format(_ value: Double, _ precision: NumberFormatStyleConfiguration.Precision, grouped: Bool, locale: Locale) -> String {
        let size = abs(value)
        let style = FloatingPointFormatStyle<Double>(locale: locale).grouping(grouped ? .automatic : .never)
        guard size == 0 || (1e-6..<1e15).contains(size) else {
            return value.formatted(style.notation(.scientific).precision(.significantDigits(1...10)))
        }
        return value.formatted(style.precision(precision))
    }
}

/// Reads a sum straight from its characters, lowest precedence first: + −, then × ÷ and "of", then signs, then powers.
private nonisolated struct LauncherSumParser {
    struct Term {
        var value: Double
        /// "10%", which + and − take of what's on their left.
        var isPercent = false
    }

    private let text: [Character]
    private let decimalComma: Bool
    private var position = 0
    private(set) var operations = 0

    init(_ text: String, decimalComma: Bool) {
        self.text = Array(text)
        self.decimalComma = decimalComma
    }

    /// Nothing but spaces left.
    var isAtEnd: Bool { next == nil }

    /// The next character that isn't a space.
    private var next: Character? { text[position...].first { $0 != " " } }

    /// Moves past `word` if it's next. A word must end there: "of" isn't the start of "office".
    private mutating func take(_ word: String) -> Bool {
        let start = text[position...].firstIndex { $0 != " " } ?? text.endIndex
        guard text[start...].starts(with: word) else { return false }
        let end = start + word.count
        if word.last!.isLetter, end < text.endIndex, text[end].isLetter { return false }
        position = end
        return true
    }

    private mutating func take(anyOf words: String...) -> Bool {
        for word in words where take(word) { return true }
        return false
    }

    mutating func sum() -> Term? {
        guard var left = product() else { return nil }
        while true {
            let sign: Double
            if take(anyOf: "+", "plus") { sign = 1 }
            else if take(anyOf: "-", "−", "–", "minus") { sign = -1 }
            else { return left }
            guard let right = product() else { return nil }
            operations += 1
            let amount = right.isPercent && !left.isPercent ? left.value * right.value : right.value
            let result = left.value + sign * amount
            // What's left of rounding is zero: 0.3 − 0.1 × 3.
            let isZero = abs(result) < 1e-15 * max(abs(left.value), abs(amount))
            left = Term(value: isZero ? 0 : result, isPercent: left.isPercent && right.isPercent)
        }
    }

    private mutating func product() -> Term? {
        guard var left = signed() else { return nil }
        while true {
            let apply: (Double, Double) -> Double
            if take(anyOf: "*", "×", "·", "x", "times", "of") { apply = { $0 * $1 } }
            else if take(anyOf: "/", "÷", "divided by", "over") { apply = { $0 / $1 } }
            else if take("off") { apply = { (1 - $0) * $1 } }
            else if take(anyOf: "%", "mod") { apply = { fmod($0, $1) } }
            // 2(3 + 4), 2 pi. "plus" and "minus" are the sum's.
            else if let next, next == "(" || next == "√" || next.isLetter, !startsSumWord { apply = { $0 * $1 } }
            else { return left }
            guard let right = signed() else { return nil }
            operations += 1
            left = Term(value: apply(left.value, right.value))
        }
    }

    private var startsSumWord: Bool {
        var copy = self
        return copy.take(anyOf: "plus", "minus")
    }

    private mutating func signed() -> Term? {
        if take(anyOf: "-", "−", "–") {
            guard var term = signed() else { return nil }
            term.value = -term.value
            return term
        }
        if take("+") { return signed() }
        guard var term = atom() else { return nil }
        while take("!") {
            let value = term.value
            guard value >= 0, value <= 170, value == value.rounded() else { return nil }
            term = Term(value: tgamma(value + 1).rounded())
            operations += 1
        }
        if take(anyOf: "^", "**") {
            guard let power = signed() else { return nil }
            term = Term(value: pow(term.value, power.value))
            operations += 1
        }
        // "20% of 85" is a percentage; "20 % 3" is a remainder, which `product` reads.
        var copy = self
        if copy.take("%"), copy.next?.isNumber != true, copy.next != "(" {
            self = copy
            operations += 1
            return Term(value: term.value / 100, isPercent: true)
        }
        return term
    }

    private mutating func atom() -> Term? {
        if take("(") {
            guard let inner = sum() else { return nil }
            // A bracket not closed yet closes at the end, so the answer shows while typing.
            guard take(")") || isAtEnd else { return nil }
            return inner
        }
        for (name, function) in Self.functions where take(name) {
            operations += 1
            return atom().map { Term(value: function($0.value)) }
        }
        for (name, value) in Self.constants where take(name) { return Term(value: value) }
        return number().map { Term(value: $0) }
    }

    private static let constants: [(String, Double)] = [("pi", .pi), ("π", .pi), ("e", M_E)]
    private static let functions: [(String, (Double) -> Double)] = [
        ("sqrt", { $0.squareRoot() }), ("√", { $0.squareRoot() }), ("abs", { abs($0) }), ("round", { $0.rounded() }),
        ("floor", { $0.rounded(.down) }), ("ceil", { $0.rounded(.up) }), ("ln", { log($0) }), ("log", { log10($0) }),
        ("sin", { sin($0) }), ("cos", { cos($0) }), ("tan", { tan($0) }),
    ]

    private mutating func number() -> Double? {
        guard let start = text[position...].firstIndex(where: { $0 != " " }) else { return nil }
        var index = start
        var digits = ""
        func isDigit(_ index: Int) -> Bool { index < text.endIndex && text[index].isASCII && text[index].isNumber }
        while index < text.endIndex {
            let character = text[index]
            if isDigit(index) {
                digits.append(character)
            } else if character == "." || (character == "," && decimalComma) {
                guard !digits.contains(".") else { return nil }
                digits.append(".")
            } else if character == "," {
                // A thousands comma: a digit before it and exactly three after.
                guard index > start, !digits.contains("."), isDigit(index + 1), isDigit(index + 2), isDigit(index + 3),
                      !isDigit(index + 4) else { return nil }
            } else if character == "e", isDigit(index + 1) || (index + 1 < text.endIndex && "+-".contains(text[index + 1]) && isDigit(index + 2)) {
                digits += String(text[index...(index + 1)])
                index += 2
                while isDigit(index) { digits.append(text[index]); index += 1 }
                break
            } else {
                break
            }
            index += 1
        }
        guard let value = Double(digits) else { return nil }
        position = index
        return value
    }
}

/// Unit conversions, with exact factors: Foundation's mile is 1609.34 m, which makes 1 mile 5,279.99 feet.
private nonisolated enum LauncherUnits {
    enum Kind { case length, mass, volume, temperature, time, data, speed, area }

    struct Unit {
        let kind: Kind
        /// How the answer names it.
        let symbol: String
        /// In the kind's base unit: value × factor + offset.
        let factor: Double
        var offset = 0.0
    }

    /// "<sum> <unit> to <unit>".
    static func convert(_ text: String, evaluate: (String) -> Double?) -> (value: Double, unit: String)? {
        for word in [" to ", " in ", " as "] {
            // The last one: "10 in in cm".
            guard let split = text.range(of: word, options: .backwards),
                  let target = units[text[split.upperBound...].trimmingCharacters(in: .whitespaces)] else { continue }
            let left = text[..<split.lowerBound].trimmingCharacters(in: .whitespaces)
            // The unit is the longest name the left side ends with: "5.5 fl oz", "(2 + 3) km", "10 m2".
            func unit(from start: String.Index) -> Unit? { units[left[start...].trimmingCharacters(in: .whitespaces)] }
            guard let start = left.indices.first(where: { unit(from: $0) != nil }), let source = unit(from: start),
                  source.kind == target.kind, let amount = evaluate(String(left[..<start])) else { return nil }
            return ((amount * source.factor + source.offset - target.offset) / target.factor, target.symbol)
        }
        return nil
    }

    private static let units: [String: Unit] = {
        var units: [String: Unit] = [:]
        /// `names` are separated by commas; the first is the symbol, as it's written.
        func add(_ kind: Kind, _ factor: Double, _ names: String, offset: Double = 0) {
            let names = names.split(separator: ",").map(String.init)
            for name in names { units[name.lowercased()] = Unit(kind: kind, symbol: names[0], factor: factor, offset: offset) }
        }
        add(.length, 0.001, "mm,millimeter,millimeters,millimetre,millimetres")
        add(.length, 0.01, "cm,centimeter,centimeters,centimetre,centimetres")
        add(.length, 1, "m,meter,meters,metre,metres")
        add(.length, 1000, "km,kilometer,kilometers,kilometre,kilometres")
        add(.length, 0.0254, "in,inch,inches,\",″")
        add(.length, 0.3048, "ft,foot,feet,',′")
        add(.length, 0.9144, "yd,yard,yards")
        add(.length, 1609.344, "mi,mile,miles")
        add(.length, 1852, "nmi,nautical mile,nautical miles")

        add(.mass, 0.001, "mg,milligram,milligrams")
        add(.mass, 1, "g,gram,grams")
        add(.mass, 1000, "kg,kilo,kilos,kilogram,kilograms")
        add(.mass, 1_000_000, "t,tonne,tonnes,metric ton,metric tons")
        add(.mass, 28.349523125, "oz,ounce,ounces")
        add(.mass, 453.59237, "lb,lbs,pound,pounds")
        add(.mass, 6350.29318, "st,stone")
        add(.mass, 907_184.74, "ton,tons")

        add(.volume, 0.001, "mL,milliliter,milliliters,millilitre,millilitres")
        add(.volume, 1, "L,liter,liters,litre,litres")
        add(.volume, 0.00492892159375, "tsp,teaspoon,teaspoons")
        add(.volume, 0.01478676478125, "tbsp,tablespoon,tablespoons")
        add(.volume, 0.0295735295625, "fl oz,floz,fluid ounce,fluid ounces")
        add(.volume, 0.2365882365, "cups,cup")
        add(.volume, 0.473176473, "pt,pint,pints")
        add(.volume, 0.946352946, "qt,quart,quarts")
        add(.volume, 3.785411784, "gal,gallon,gallons")

        add(.temperature, 1, "K,kelvin")
        add(.temperature, 1, "°C,c,celsius", offset: 273.15)
        add(.temperature, 5.0 / 9, "°F,f,fahrenheit", offset: 459.67 * 5 / 9)

        add(.time, 0.001, "ms,millisecond,milliseconds")
        add(.time, 1, "s,sec,secs,second,seconds")
        add(.time, 60, "min,mins,minute,minutes")
        add(.time, 3600, "hr,h,hrs,hour,hours")
        add(.time, 86_400, "days,d,day")
        add(.time, 604_800, "weeks,wk,week")
        add(.time, 31_536_000, "years,yr,yrs,year")

        for (index, prefix) in ["K", "M", "G", "T", "P"].enumerated() {
            add(.data, pow(1000, Double(index + 1)), "\(prefix)B")
            add(.data, pow(1024, Double(index + 1)), "\(prefix)iB")
        }
        add(.data, 1, "bytes,b,byte")

        add(.speed, 1, "m/s,mps")
        add(.speed, 1 / 3.6, "km/h,kph,kmh")
        add(.speed, 0.44704, "mph")
        add(.speed, 1852.0 / 3600, "knots,kn,knot")

        add(.area, 1, "m²,m2,sq m,sqm,square meter,square meters,square metre,square metres")
        add(.area, 0.09290304, "ft²,ft2,sq ft,sqft,square foot,square feet")
        add(.area, 1_000_000, "km²,km2,sq km,square kilometer,square kilometers")
        add(.area, 2_589_988.110336, "mi²,mi2,sq mi,square mile,square miles")
        add(.area, 4046.8564224, "acres,acre")
        add(.area, 10_000, "ha,hectare,hectares")
        return units
    }()
}
