import Foundation

// Esperanto IPA rules adapted from Parolu! Windows and ONNX Player.
enum VeraPhonemizer {
    private static let alphabet = "abcĉdefgĝhĥijĵklmnopqrsŝtuŭvwxyz"
    private static let vowels = "aeiou"
    private static let weak = Set("la ĉu ĉi ia je dum tra ke aŭ ĉar kaj sed nek se ju des mi ci li ŝi ĝi ni vi ili oni si eble jen".split(separator: " ").map(String.init))
    private static let weakUnlessFinal = Set("""
        ne de antaŭ apud ol ĉe da al el en ĝis inter kun laŭ per preter pri por post pro sen sub sur mia cia lia ŝia ĝia nia via ilia sia miaj ciaj liaj ŝiaj ĝiaj niaj viaj iliaj siaj esti estas estis estos estus povas povis povos povus devas devis devos devus iras iris iros irus metas metis metos metus havi havas havis havos kia kie kiel kio kiu kiuj kiam tio
        """.split(separator: " ").map(String.init))
    private static let withArticle: Set<String> = ["al", "el", "en", "de"]
    private static let abbreviations = [
        "d-ro": "doktˈoɾo", "d-rino": "dˌoktoɾˈino", "s-ro": "sinjˈoɾo", "s-rino": "sˌinjorˈino",
        "f-ino": "fɾaʊlˈino", "f-lo": "fɾaʊlˈo", "n-ro": "numˈeɾo", "ekz": "ekzˈemple", "ekz-e": "ekzˈemple",
        "ktp": "kaɪtˈiʲelplˌu", "k.t.p": "kaɪtˈiʲelplˌu", "nro": "numˈero", "akk": "alinˈome",
        "anst": "anstˈataʊ", "uea": "ˌuˌeˈa", "ii": "dˈu", "−": "mˈaɪnəs"
    ]
    private static let digits = ["nˈul", "ˈunu", "dˈu", "tərˈi", "kvˈar", "kvˈin", "sˈes", "sˈep", "ˈok", "nˈaʊ"]
    private static let expression = TextPipeline.regex(#"\n[^\S\n]*\n(?:[^\S\n]*\n)*|[^\S\n]+|\n|k\.t\.p\b|[\p{L}]+(?:['-][\p{L}]+)*'?|[0-9]+(?:,[0-9]+)?(?:-?a(?:j?n?)\b)?|[!?]+|\.{2,}|."#, [.caseInsensitive])
    private static let punctuation = ".,:;!?…—–-−+&=/ %@()[]{}«»„“”\"‘’'"

    static func prepare(_ text: String) -> String {
        text.unicodeScalars.map { scalar -> String in
            let glyph = String(scalar)
            if let lower = glyph.lowercased().first, alphabet.contains(lower) || lower.asciiDigit
                || scalar.properties.isWhitespace || punctuation.contains(glyph) { return glyph }
            if glyph == "―" { return "—" }
            let base = glyph.decomposedStringWithCanonicalMapping.unicodeScalars.first!
            return base.isASCII && CharacterSet.letters.contains(base) ? String(base) : " "
        }.joined().trimmed
    }

    static func phonemize(_ text: String) throws -> [String] {
        let normalized = text.precomposedStringWithCanonicalMapping.replacingOccurrences(of: "’", with: "'").lineNormalized
        let matches = expression.matches(in: normalized, range: NSRange(location: 0, length: normalized.utf16.count))
        let tokens = matches.map { normalized.slice($0.range) }
        var sentences = [String]()
        var sentence = ""
        var clause = [(word: String, joined: Bool)]()

        func endClause(_ punctuation: Character? = nil, sentenceEnd: Bool) throws {
            var index = 0
            while index < clause.count {
                let (word, joined) = clause[index]
                let final = index == clause.count - 1
                if index > 0 && !joined { sentence.append(" ") }
                if !final, !clause[index + 1].joined, clause[index + 1].word == "la", withArticle.contains(word) {
                    sentence += try pronounceWord(word + "la", primary: false)
                    index += 1
                } else if !final, clause[index + 1].word == "de", word == "pere" || word == "fare" {
                    sentence += word == "pere" ? "pˌeɾedˌe" : "fˌaɾedˌe"
                    index += 1
                } else {
                    sentence += try pronounce(word, final: final)
                }
                index += 1
            }
            clause.removeAll(keepingCapacity: true)
            guard !sentence.isEmpty else { return }
            if let punctuation { sentence.append(punctuation) }
            if sentenceEnd {
                sentences.append(sentence.trimmed)
                sentence = ""
            } else if punctuation != nil {
                sentence.append(" ")
            }
        }

        for (index, token) in tokens.enumerated() {
            try Task.checkCancellation()
            guard let first = token.first else { continue }
            let following = index + 1 < tokens.count ? tokens[index + 1] : ""
            if first.isLetter || first.asciiDigit {
                let word = token.lowercased()
                let parts = abbreviations[word] != nil || first.asciiDigit ? [word] : word.components(separatedBy: "-")
                clause.append(contentsOf: parts.enumerated().map { ($0.element, $0.offset > 0) })
            } else if token.filter({ $0 == "\n" }).count >= 2 {
                try endClause(sentenceEnd: true)
            } else if first == "." {
                let previous = clause.last?.word
                let next = tokens.dropFirst(index + 1).first { $0.first.map { !$0.isWhitespace && !"(\"«“„".contains($0) } ?? false }?.first
                if token.count > 1 {
                    try endClause(sentenceEnd: false)
                } else if previous == "ekz" || previous == "anst" || (next?.isLowercase == true && !following.contains("\n")) {
                    continue
                } else if following.first.map({ $0.isLetter || $0.isNumber }) == true {
                    clause.append(("punkto", false))
                } else {
                    try endClause(".", sentenceEnd: true)
                }
            } else if first == "!" || first == "?" {
                try endClause(first, sentenceEnd: true)
            } else if ",:;".contains(first) {
                try endClause(first, sentenceEnd: false)
            } else if first == "…" {
                try endClause(sentenceEnd: false)
            } else if first == "—" || first == "–" {
                if index > 0, tokens[index - 1].first?.isWhitespace == true, following.first?.isWhitespace == true {
                    try endClause(";", sentenceEnd: false)
                }
            } else if first == "−" {
                clause.append(("−", false))
            } else if first == "-", following.first?.asciiDigit == true {
                let offset = matches[index].range.location
                let source = normalized as NSString
                let previous = offset > 0 ? UnicodeScalar(source.character(at: offset - 1)) : nil
                if let previous, (48...57).contains(previous.value) { clause.append(("streketo", false)) }
                else if previous.map({ CharacterSet.letters.contains($0) }) != true { clause.append(("minus", false)) }
            } else if let replacement = ["+": "plus", "&": "kaj!", "=": "egala", "/": "oblikvo", "%": "procento", "@": "ĉe!"][first] {
                clause.append((replacement, false))
            } else if !first.isWhitespace && !"()[]{}«»„“”\"‘’'-".contains(first) {
                throw ParoluError("Nesubtenata signo ĉe pozicio \(matches[index].range.location + 1): '\(token)'.")
            }
        }
        try endClause(sentenceEnd: true)
        guard !sentences.isEmpty else { throw ParoluError("La teksto ne enhavas elparoleblajn sonojn.") }
        return sentences
    }

    private static func pronounce(_ word: String, final: Bool) throws -> String {
        if word.first?.asciiDigit == true { return try pronounceNumber(word) }
        if let abbreviation = abbreviations[word] { return abbreviation }
        if word == "pli" || word == "plej" { return word == "pli" ? "plˌi" : "plˌeɪ" }
        if word == "l'" { return "lˈa" }
        if word.hasPrefix("l'") { return "l" + (try pronounceWord(String(word.dropFirst(2)))) }
        let elided = word.hasSuffix("'")
        var letters = word.trimmingCharacters(in: CharacterSet(charactersIn: "!'")).replacingOccurrences(of: "'", with: "")
        let primary = word.hasSuffix("!") || (!weak.contains(letters) && (final || !weakUnlessFinal.contains(letters)))
        if let letter = letters.first, letters.count == 1, !vowels.contains(letter) {
            letters = ["q": "kwo", "w": "duoblavo", "x": "ikso", "y": "ipsilono"][letters] ?? letters + "o"
        }
        if letters == "ll" { letters = "l" }
        return try pronounceWord(letters, primary: primary, finalStress: elided)
    }

    private static func pronounceWord(_ word: String, primary: Bool = true, finalStress: Bool = false) throws -> String {
        let letters = Array(word)
        var sounds = [String]()
        var syllables = [Int]()
        var index = 0
        while index < letters.count {
            let letter = letters[index]
            let previous = index > 0 ? letters[index - 1] : "\0"
            let next = index + 1 < letters.count ? letters[index + 1] : "\0"
            guard alphabet.contains(letter) else { throw ParoluError("Nesubtenata esperanta litero '\(letter)' en “\(word)”.") }
            if vowels.contains(letter) { syllables.append(sounds.count) }
            var sound: String
            switch letter {
            case "r": sound = previous == "r" || next == "r" || vowels.contains(previous) || previous == "j" || previous == "ŭ" ? "r" : "ɾ"
            case "i" where vowels.contains(next): sound = "iʲ"
            case "x": sound = index == 0 ? "z" : "ks"
            default: sound = ["c": "ts", "ĉ": "tʃ", "g": "ɡ", "ĝ": "dʒ", "ĥ": "x", "ĵ": "ʒ", "ŝ": "ʃ", "ŭ": "w", "q": "k", "y": "j"][letter] ?? String(letter)
            }
            if "aeou".contains(letter) && next == "j" {
                sound += "ɪ"
                index += 1
            } else if "ae".contains(letter) && next == "ŭ" {
                sound += "ʊ"
                index += 1
            } else if letter == "h" && next == "h" {
                sound = "x"
                index += 1
            } else if letter == "q" && next == "u" {
                sound = "kv"
                index += 1
            }
            sounds.append(sound)
            index += 1
        }
        if syllables.isEmpty { return try letters.map { try pronounce(String($0), final: true) }.joined() }
        let tonic = max(0, syllables.count - (finalStress ? 1 : 2))
        if primary || syllables.count > 1 { sounds[syllables[tonic]] = (primary ? "ˈ" : "ˌ") + sounds[syllables[tonic]] }
        for index in stride(from: 0, to: tonic - 1, by: 2) {
            sounds[syllables[index]] = "ˌ" + sounds[syllables[index]]
        }
        return sounds.joined()
    }

    private static func pronounceNumber(_ token: String) throws -> String {
        let suffixAt = token.firstIndex(of: "a") ?? token.endIndex
        let suffix = token[suffixAt...].replacingOccurrences(of: "j", with: "ɪ")
        let parts = token[..<suffixAt].trimmingCharacters(in: CharacterSet(charactersIn: "-")).split(separator: ",", omittingEmptySubsequences: false)
        guard parts.allSatisfy({ !$0.isEmpty }) else { throw ParoluError("Skribu ĉi tiun nombron per esperantaj vortoj.") }
        let byDigit = parts[0].count > 12
        let number = byDigit ? 0 : Int(parts[0]) ?? 0
        var result = byDigit ? parts[0].compactMap { $0.wholeNumberValue.map { digits[$0] } }.joined(separator: " ") : numberWords(number, beforeFraction: parts.count > 1)
        if parts.count > 1 {
            result += parts[1].first == "0" ? " komˌo " : " komo "
            result += parts[1].compactMap { digit in digit.wholeNumberValue.map { $0 == 0 ? "nul" : digits[$0] } }.joined(separator: " ")
        }
        if !suffix.isEmpty {
            if number % 100 == 0 { return result + " " + suffix }
            if result.hasSuffix("i") { result += "ʲ" }
            result += suffix
        }
        return result
    }

    private static func numberWords(_ number: Int, beforeFraction: Bool = false) -> String {
        if number < 10 { return beforeFraction && number == 0 ? "nˌul" : digits[number] }
        if number < 100 {
            let (tens, ones) = (number / 10, number % 10)
            return (tens == 1 ? (ones == 0 ? "dˈek" : "dek") : digits[tens] + "dek") + (ones == 0 ? "" : digits[ones])
        }
        if number < 1000 {
            let (hundreds, rest) = (number / 100, number % 100)
            return (hundreds == 1 ? "tsˈent" : digits[hundreds] + "tsent") + (rest == 0 ? "" : " " + numberWords(rest))
        }
        let group = number >= 1_000_000_000 ? 1_000_000_000 : number >= 1_000_000 ? 1_000_000 : 1000
        let (count, rest) = (number / group, number % group)
        let name: String
        switch group {
        case 1000: name = count == 1 ? "mˈil" : "mˌil"
        case 1_000_000: name = count == 1 ? "mˌiliʲˈono" : "miliʲˈono"
        default: name = count == 1 ? "mˌiliʲˈardo" : "miliʲˈardo"
        }
        return (group == 1000 && count == 1 ? "" : numberWords(count) + " ") + name + (rest == 0 ? "" : " " + numberWords(rest))
    }
}

private extension Character {
    var asciiDigit: Bool { asciiValue.map { (48...57).contains($0) } ?? false }
}
