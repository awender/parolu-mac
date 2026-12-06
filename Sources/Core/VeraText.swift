import Foundation

enum VeraText {
    static func normalize(_ original: String, convertX: Bool) -> String {
        var text = original.precomposedStringWithCanonicalMapping
            .replacingOccurrences(of: "\u{00a0}", with: " ")
            .replacingOccurrences(of: "\u{00ad}", with: "")
        text = TextPipeline.replace(TextPipeline.regex(TextPipeline.url, [.caseInsensitive]), in: text) { _ in " retadreso " }
        text = TextPipeline.replace(TextPipeline.regex(TextPipeline.email), in: text) { _ in " retpoŝta adreso " }
        text = VeraPhonemizer.prepare(expandUnicodeNumbers(expandRoman(text)))
        return convertX ? convertXDigraphs(text) : text
    }

    private static let xLetters = TextPipeline.regex("[cghjsuCGHJSU][xX]")
    static func convertXDigraphs(_ text: String) -> String {
        let map: [Character: String] = ["c": "ĉ", "g": "ĝ", "h": "ĥ", "j": "ĵ", "s": "ŝ", "u": "ŭ",
                                         "C": "Ĉ", "G": "Ĝ", "H": "Ĥ", "J": "Ĵ", "S": "Ŝ", "U": "Ŭ"]
        return TextPipeline.replace(xLetters, in: text) { map[text.slice($0.range).first!]! }
    }

    private static func match(_ expression: NSRegularExpression, _ text: String) -> NSTextCheckingResult? {
        expression.firstMatch(in: text, range: NSRange(location: 0, length: text.utf16.count))
    }

    private static func group(_ result: NSTextCheckingResult?, _ name: String) -> NSRange? {
        guard let range = result?.range(withName: name), range.location != NSNotFound else { return nil }
        return range
    }

    private static func expandRoman(_ text: String) -> String {
        let r = RomanPatterns.self
        return TextPipeline.replace(r.romanToken, in: text) { found in
            let original = text.slice(found.range)
            let token = original.precomposedStringWithCompatibilityMapping
            let roman = token.uppercased()
            guard token == roman, match(r.canonicalRoman, roman) != nil else { return original }

            let ns = text as NSString
            let before = ns.substring(to: found.range.location)
            let after = ns.substring(from: NSMaxRange(found.range))
            let suffix = after.drop(while: \.isWhitespace)
            let atHeadingEnd = suffix.allSatisfy { $0 == "." } || after.trimmed.allSatisfy { $0 == "." }
            let bracketed = (before.hasSuffix("(") && after.hasPrefix(")")) || (before.hasSuffix("[") && after.hasPrefix("]"))
            // Swift equality is canonical. The compatibility-folded scalar sequences must be compared literally.
            let symbol = Array(original.utf16) != Array(token.utf16)
            let pronoun = ["MI", "LI", "VI"].contains(roman)
            let unambiguous = !pronoun && roman != "MIX" && roman != "CX" &&
                (roman.count >= 3 || (roman.count == 2 && roman.allSatisfy { "IVX".contains($0) }))
            let label = match(r.numberedLabel, before)
            let labelIndex = label?.range.location ?? 0
            let labelStartsUnit = labelIndex == before.prefix(while: \.isWhitespace).utf16.count
            let labelHasColon = group(label, "colon") != nil
            let subtitle = labelStartsUnit && labelHasColon && before.trimmed.hasSuffix(":") && suffix.hasPrefix("(")
            let prefix = (before as NSString).substring(to: labelIndex)
            let trimmed = prefix.trimmed
            let heading = trimmed.isEmpty || trimmed.last.map { ":;—".contains($0) } == true ||
                (trimmed.last.map { "'‘“«\"".contains($0) } == true &&
                 trimmed.dropLast().last.map { !$0.isLetter && !$0.isNumber } != false)
            let afterLabel = label != nil && (symbol || !pronoun || atHeadingEnd || bracketed ||
                suffix.hasPrefix(":") || subtitle || (roman == "VI" && heading))

            let context = beforeOpenIdentifierQuote(before)
            if match(r.literalIdentifier, before) != nil || (context != before && match(r.literalIdentifier, context) != nil) { return original }
            let name = match(r.nameBeforeNumber, before)
            let properName = name != nil
            let uppercaseName = match(r.uppercaseHeadingName, before) != nil
            let regnalName = match(r.titledName, before) != nil || ((properName || uppercaseName) && match(r.nameTerritory, after) != nil)
            let weak = match(r.weakIdentifier, before) ?? match(r.weakIdentifier, context)
            if weak != nil && !((afterLabel || regnalName) && group(weak, "colon") != nil) { return original }

            let nameWord = group(name, "name").map { before.slice($0) } ?? ""
            let shortRegnal = properName && label == nil &&
                (["I", "V", "X"].contains(roman) || (roman == "VI" && !nameWord.hasSuffix("e"))) &&
                (!nameWord.hasSuffix("u") || (suffix.isEmpty && ["I", "VI"].contains(roman)) || match(r.regnalAction, after) != nil) &&
                match(r.commonNonName, convertXDigraphs(nameWord)) == nil
            let afterName = regnalName || (properName && (unambiguous || (roman == "VI" && atHeadingEnd) || shortRegnal)) ||
                (uppercaseName && unambiguous && atHeadingEnd)
            let standalone = unambiguous && atHeadingEnd && before.trimmed.isEmpty
            guard symbol || afterLabel || afterName || standalone ||
                    (roman == "VI" && inlineLabel(label, prefix: prefix, suffix: after)) else { return original }
            let values: [Character: Int] = ["M": 1000, "D": 500, "C": 100, "L": 50, "X": 10, "V": 5, "I": 1]
            var (number, previous) = (0, 0)
            for digit in roman.reversed() {
                let current = values[digit]!
                number += current < previous ? -current : current
                previous = current
            }
            return numberName(number)
        }
    }

    private static func inlineLabel(_ label: NSTextCheckingResult?, prefix: String, suffix: String) -> Bool {
        let r = RomanPatterns.self
        guard group(label, "structural") != nil, group(label, "plural") == nil, group(label, "colon") == nil else { return false }
        let enclosed = (prefix.hasSuffix("(") && suffix.hasPrefix(")")) || (prefix.hasSuffix("[") && suffix.hasPrefix("]"))
        guard prefix.isEmpty || prefix.last?.isWhitespace == true || enclosed,
              match(r.literalIdentifier, prefix) == nil, match(r.weakIdentifier, prefix) == nil else { return false }
        if enclosed || match(r.finiteVerbBeforeLabel, prefix) != nil || match(r.subjectBeforeLabel, prefix) != nil { return true }
        let predicate = match(r.followingPredicate, suffix)
        let remainder = (suffix as NSString).substring(from: predicate?.range.length ?? 0)
        let copula = group(predicate, "copula") != nil
        if group(label, "accusative") == nil, match(r.subjectLabelPrefix, prefix) != nil,
           !(copula && match(r.pluralPredicateAdjective, remainder) != nil) { return true }
        if predicate != nil {
            return group(predicate, "impersonal") != nil || (!copula && match(r.postposedSubject, remainder) != nil)
        }
        return match(r.followingSubject, suffix) != nil || match(r.anyFollowingPredicate, suffix) == nil
    }

    private static func beforeOpenIdentifierQuote(_ text: String) -> String {
        guard let opener = match(RomanPatterns.openIdentifierQuote, text) else { return text }
        let prefix = (text as NSString).substring(to: opener.range.location)
        let quote = (text as NSString).character(at: opener.range.location)
        if quote == 34 && prefix.filter({ $0 == "\"" }).count % 2 != 0 { return text }
        if quote == 39 {
            guard prefix.last.map({ !$0.isLetter && !$0.isNumber }) != false else { return text }
            let chars = Array(prefix) + ["'"]
            var open = false
            for i in 0..<(chars.count - 1) where chars[i] == "'" {
                let followsWord = i > 0 && (chars[i - 1].isLetter || chars[i - 1].isNumber)
                let next = chars[i + 1]
                if !followsWord || (open && next != "'" && !next.isLetter && !next.isNumber) { open.toggle() }
            }
            if open { return text }
        }
        return prefix + " "
    }

    private static func expandUnicodeNumbers(_ text: String) -> String {
        let scalars = Array(text.unicodeScalars)
        var result = ""
        var afterWholeNumber = false
        for (index, scalar) in scalars.enumerated() {
            let category = scalar.properties.generalCategory
            if !scalar.isASCII, let value = scalar.properties.numericValue {
                if (0x2160...0x217f).contains(scalar.value) {
                    result += String(scalar).precomposedStringWithCompatibilityMapping
                } else if category == .decimalNumber {
                    result += String(Int(value))
                } else {
                    if afterWholeNumber, value > 0, value < 1 {
                        while result.last?.isWhitespace == true { result.removeLast() }
                        result += " kaj "
                    } else if index > 0, isWord(scalars[index - 1]) || scalars[index - 1].properties.numericValue != nil {
                        result += " "
                    }
                    result += unicodeNumberName(value)
                    if index + 1 < scalars.count, isWord(scalars[index + 1]) { result += " " }
                }
            } else {
                result.unicodeScalars.append(scalar)
            }
            if category != .spaceSeparator && scalar.value != 9 { afterWholeNumber = category == .decimalNumber }
        }
        return result
    }

    private static func isWord(_ scalar: UnicodeScalar) -> Bool {
        CharacterSet.letters.contains(scalar) || scalar.properties.generalCategory == .decimalNumber
    }

    private static func unicodeNumberName(_ value: Double) -> String {
        if let integer = Int(exactly: value) { return numberName(integer) }
        for denominator in 2...320 {
            let scaled = value * Double(denominator)
            let rounded = scaled.rounded()
            guard abs(scaled - rounded) <= 1e-9, let numerator = Int(exactly: rounded) else { continue }
            let unit = numberName(denominator).replacingOccurrences(of: " ", with: "-") + "ono"
            if numerator == 1 { return unit }
            if numerator == -1 { return "minus " + unit }
            return numberName(numerator) + " " + unit + "j"
        }
        return String(value)
    }

    private static func numberName(_ value: Int) -> String {
        let digits = ["nul", "unu", "du", "tri", "kvar", "kvin", "ses", "sep", "ok", "naŭ"]
        if value < 0 { return "minus " + (value == Int.min ? String(String(value).dropFirst()) : numberName(-value)) }
        if value < 10 { return digits[value] }
        if value < 100 { return (value / 10 == 1 ? "dek" : digits[value / 10] + "dek") + (value % 10 == 0 ? "" : " " + digits[value % 10]) }
        if value < 1000 { return (value / 100 == 1 ? "cent" : digits[value / 100] + "cent") + (value % 100 == 0 ? "" : " " + numberName(value % 100)) }
        for (scale, name) in [(1_000_000_000_000, "biliono"), (1_000_000_000, "miliardo"), (1_000_000, "miliono"), (1000, "mil")] where value >= scale {
            let count = value / scale
            let head = scale == 1000 && count == 1 ? "mil" : numberName(count) + " " + name + (scale != 1000 && count > 1 ? "j" : "")
            return head + (value % scale == 0 ? "" : " " + numberName(value % scale))
        }
        return String(value)
    }
}
