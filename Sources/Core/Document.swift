import Foundation

struct ParoluError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

struct Chapter: Codable, Hashable {
    var title = "Ĉapitro"
    var paragraphs: [String] = []
    var level = 1
    var page: Int?
    var text: String { paragraphs.joined(separator: "\n\n") }
}

struct ContentsEntry: Codable, Hashable {
    var title: String
    var chapter: Int
    var offset = 0
    var children: [ContentsEntry] = []
}

struct Bookmark: Codable, Identifiable, Hashable {
    var id = UUID()
    var position: Int
    var label: String
    var created = Date()
}

struct Book: Codable, Identifiable, Hashable {
    var id = UUID().uuidString
    var title = "Nova teksto"
    var author = ""
    var description = ""
    var format = "Teksto"
    var sourceName: String?
    var sourceHash: String?
    var classicID: String?
    var cover: Data?
    var chapters: [Chapter] = []
    var contents: [ContentsEntry] = []
    var pdfPageCount: Int?
    var position = 0
    var lastRead: Date?
    var bookmarks: [Bookmark] = []
    var automaticTitle = false
    var transient = false

    var canEdit: Bool { sourceName == nil && classicID == nil && !transient && format == "Teksto" }
    var canRemember: Bool { !transient && chapters.contains { !$0.text.trimmed.isEmpty } }
    var readingText: String { chapters.map(\.text).joined(separator: "\n\n") }

    static func personal(_ text: String = "") -> Book {
        var book = Book(chapters: [Chapter(title: "Nova teksto")], automaticTitle: true)
        book.edit(text)
        return book
    }

    mutating func edit(_ text: String) {
        guard canEdit, !chapters.isEmpty else { return }
        chapters[0].paragraphs = text.lineNormalized.components(separatedBy: "\n\n")
        if automaticTitle {
            let firstLine = text.trimmed.components(separatedBy: .newlines).first ?? ""
            let label = firstLine.trimmed.prefix(70)
            title = label.isEmpty ? "Nova teksto" : String(label)
        }
    }

    mutating func rename(_ name: String) {
        title = name
        automaticTitle = false
    }

    var navigation: [ContentsEntry] {
        if !contents.isEmpty { return contents }
        var index = 0
        func branch(until level: Int) -> [ContentsEntry] {
            var entries = [ContentsEntry]()
            while index < chapters.count, chapters[index].level > level {
                let current = index
                index += 1
                entries.append(ContentsEntry(title: chapters[current].title, chapter: current, children: branch(until: chapters[current].level)))
            }
            return entries
        }
        return branch(until: 0)
    }
}

struct SpeechSettings: Codable, Hashable {
    var rate = 1.0
    var volume = 1.0
    var sentencePause = 150
    var paragraphPause = 400
    var convertXSystem = true
}

enum ReadingStep: Int, CaseIterable, Identifiable, Codable {
    case sentence, paragraph, section, seconds15, seconds30, minute1, minutes2, minutes5
    var id: Self { self }
    var label: String { ["Frazo", "Alineo", "Sekcio", "15 sekundoj", "30 sekundoj", "1 minuto", "2 minutoj", "5 minutoj"][rawValue] }
    var seconds: Int { [0, 0, 0, 15, 30, 60, 120, 300][rawValue] }
}

struct Preferences: Codable {
    var speech = SpeechSettings()
    var showTooltips = true
    var step = ReadingStep.sentence
    var parallelJobs = min(2, Self.maximumJobs)
    var hotkeyEnabled = true
    var hotkey = "R"
    static var maximumJobs: Int { max(1, min(4, ProcessInfo.processInfo.activeProcessorCount)) }
}

extension String {
    var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
    var lineNormalized: String {
        replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .replacingOccurrences(of: "\u{0085}", with: "\n")
            .replacingOccurrences(of: "\u{2028}", with: "\n")
            .replacingOccurrences(of: "\u{2029}", with: "\n")
    }

    func slice(_ range: NSRange) -> String {
        (self as NSString).substring(with: range)
    }
}
