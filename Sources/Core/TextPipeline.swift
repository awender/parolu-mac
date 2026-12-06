import Foundation

struct TextUnit: Equatable {
    let text: String
    let range: NSRange
    let paragraphEnd: Bool
}

enum TextPipeline {
    static let url = #"(?:https?://|www\.)[^\s<>/?#—]+(?:[/?#][^\s<>]*)?"#
    static let email = #"[\w.+-]+@[\w.-]+\.[\p{L}]{2,}"#
    static let protected = regex(url + "|" + email + #"|(?<!\p{L})(?:ekz\.|k\.t\.p\.|ktp\.|t\.e\.|t\.n\.|s-ro\.|s-ino\.|d-ro\.)|\d+\.\d+"#, [.caseInsensitive])
    static let units = regex(#"[^\S\n]*[^\n]+?(?:[.!?…]+["'”’»)]*(?=\s|$)|\n+|$)"#)

    static func regex(_ pattern: String, _ options: NSRegularExpression.Options = []) -> NSRegularExpression {
        try! NSRegularExpression(pattern: pattern, options: options)
    }

    static func replace(_ expression: NSRegularExpression, in text: String, _ transform: (NSTextCheckingResult) -> String) -> String {
        let result = NSMutableString(string: text)
        for match in expression.matches(in: text, range: NSRange(location: 0, length: text.utf16.count)).reversed() {
            result.replaceCharacters(in: match.range, with: transform(match))
        }
        return result as String
    }

    static func segment(_ original: String, from start: Int = 0, to end: Int? = nil, maximum: Int = 1200) -> [TextUnit] {
        let full = original as NSString
        let lower = min(max(0, start), full.length)
        let upper = min(full.length, max(lower, end ?? full.length))
        let input = full.substring(with: NSRange(location: lower, length: upper - lower))
        let source = input as NSString
        var masked = Array(input.utf16)
        let bounds = NSRange(location: 0, length: source.length)
        for match in protected.matches(in: input, range: bounds) {
            let value = source.substring(with: match.range).lowercased()
            let isURL = value.hasPrefix("http") || value.hasPrefix("www.")
            for index in match.range.location..<NSMaxRange(match.range) where masked[index] == 46 {
                if index + 1 != NSMaxRange(match.range) || !isURL { masked[index] = 0xe000 }
            }
        }
        return units.matches(in: String(decoding: masked, as: UTF16.self), range: bounds).flatMap { match -> [TextUnit] in
            let raw = source.substring(with: match.range)
            let trimmed = raw.trimmed
            guard !trimmed.isEmpty else { return [] }
            let rawText = raw as NSString
            let left = rawText.range(of: trimmed, options: .literal).location
            var whitespace = NSMaxRange(match.range)
            var paragraph = raw.hasSuffix("\n") || whitespace == source.length
            while !paragraph, whitespace < source.length,
                  let rune = UnicodeScalar(source.character(at: whitespace)), rune.properties.isWhitespace {
                paragraph = rune.value == 10
                whitespace += 1
            }
            let content = trimmed as NSString
            var offset = 0
            var result: [TextUnit] = []
            while offset < content.length {
                var length = min(maximum, content.length - offset)
                if offset + length < content.length {
                    let space = content.range(of: " ", options: .backwards, range: NSRange(location: offset, length: length))
                    if space.location != NSNotFound, space.location > offset {
                        length = space.location - offset
                    } else if (0xd800...0xdbff).contains(content.character(at: offset + length - 1)) {
                        length -= 1
                    }
                }
                let range = NSRange(location: offset, length: length)
                result.append(TextUnit(text: content.substring(with: range),
                                       range: NSRange(location: lower + match.range.location + left + offset, length: length),
                                       paragraphEnd: paragraph && offset + length == content.length))
                offset += length
                while offset < content.length, let scalar = UnicodeScalar(content.character(at: offset)), scalar.properties.isWhitespace { offset += 1 }
            }
            return result
        }
    }

    static func hasSpokenContent(_ text: String) -> Bool {
        text.unicodeScalars.contains {
            (48...57).contains($0.value) || [.uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .otherLetter].contains($0.properties.generalCategory)
        }
    }

    static func readingStart(_ text: String, at position: Int) -> Int {
        let words = regex(#"[\p{L}\p{M}\p{N}]+(?:[’ʼ'-][\p{L}\p{M}\p{N}]+)*"#)
        let length = text.utf16.count
        return words.matches(in: text, range: NSRange(location: 0, length: length))
            .first { NSMaxRange($0.range) > max(position, 0) }?.range.location ?? length
    }

    static func preview(_ text: String, at position: Int) -> String {
        let start = readingStart(text, at: position)
        let rest = (text as NSString).substring(from: start)
        let words = rest.split(whereSeparator: \.isWhitespace)
        var preview = ""
        for word in words {
            if !preview.isEmpty && preview.utf16.count + word.utf16.count > 85 { return preview + "…" }
            preview += (preview.isEmpty ? "" : " ") + word
        }
        return preview
    }
}

struct ReadingMap {
    let text: String
    let starts: [Int]
    let sentences: [TextUnit]
    let paragraphs: [Int]
    let sections: [Int]
    let pages: [Int: Int]

    init(_ book: Book) {
        let text = book.chapters.map(\.text).joined(separator: "\n\n")
        let sentences = TextPipeline.segment(text, maximum: Int.max).filter {
            TextPipeline.hasSpokenContent(VeraText.normalize($0.text, convertX: false))
        }
        var starts = [Int]()
        var paragraphs = [Int]()
        var pages = [Int: Int]()
        var offset = 0
        for chapter in book.chapters {
            starts.append(offset)
            for paragraph in chapter.paragraphs {
                let end = offset + paragraph.utf16.count
                if let first = Self.lowerBound(sentences, value: offset, key: { $0.range.location }),
                   sentences[first].range.location < end {
                    paragraphs.append(first)
                    if let page = chapter.page, pages[page] == nil { pages[page] = first }
                }
                offset = end + 2
            }
            if chapter.paragraphs.isEmpty { offset += 2 }
        }
        var sections = Set<Int>()
        func add(_ entries: [ContentsEntry]) {
            for item in entries {
                if starts.indices.contains(item.chapter),
                   let index = Self.lowerBound(sentences, value: starts[item.chapter] + item.offset, key: { NSMaxRange($0.range) - 1 }) {
                    sections.insert(index)
                }
                add(item.children)
            }
        }
        if book.format != "pdf", !book.contents.isEmpty || book.chapters.count > 1 {
            if !sentences.isEmpty { sections.insert(0) }
            add(book.navigation)
        }
        self.text = text
        self.sentences = sentences
        self.starts = starts
        self.paragraphs = paragraphs
        self.sections = sections.sorted()
        self.pages = pages
    }

    private static func lowerBound(_ units: [TextUnit], value: Int, key: (TextUnit) -> Int) -> Int? {
        var low = 0
        var high = units.count
        while low < high {
            let mid = low + (high - low) / 2
            if key(units[mid]) < value { low = mid + 1 } else { high = mid }
        }
        return low == units.count ? nil : low
    }

    func index(at position: Int) -> Int? {
        Self.lowerBound(sentences, value: position) { NSMaxRange($0.range) - 1 } ?? sentences.indices.last
    }

    func move(from position: Int, direction: Int, step: ReadingStep, speech: SpeechSettings) -> Int? {
        guard let current = index(at: position) else { return nil }
        var target = current
        switch step {
        case .sentence:
            target = min(sentences.count - 1, max(0, current + direction))
        case .paragraph, .section:
            let points = step == .paragraph ? paragraphs : sections
            let index = (points.lastIndex { $0 <= current } ?? -1) + direction
            if points.indices.contains(index) { target = points[index] }
        default:
            var elapsed = 0.0
            var next = current + direction
            while sentences.indices.contains(next) {
                let unit = sentences[min(next, next - direction)]
                let characters = unit.text.filter { $0.isLetter || $0.isNumber }.count
                let pause = unit.paragraphEnd ? speech.paragraphPause : speech.sentencePause
                let duration = max(0.15, Double(characters) / (12 * min(2, max(0.5, speech.rate)))) + Double(pause) / 1000
                if elapsed + duration >= Double(step.seconds) {
                    let nearerPrevious = elapsed > 0 && Double(step.seconds) - elapsed < elapsed + duration - Double(step.seconds)
                    return sentences[nearerPrevious ? next - direction : next].range.location
                }
                elapsed += duration
                target = next
                next += direction
            }
        }
        return target == current ? nil : sentences[target].range.location
    }

    func find(_ query: String, from position: Int) -> NSRange? {
        guard !query.trimmed.isEmpty else { return nil }
        let source = text as NSString
        let start = min(source.length, max(position, 0))
        let result = source.range(of: query, options: .caseInsensitive, range: NSRange(location: start, length: source.length - start))
        if result.location != NSNotFound { return result }
        let wrapped = source.range(of: query, options: .caseInsensitive)
        return wrapped.location == NSNotFound ? nil : wrapped
    }
}
