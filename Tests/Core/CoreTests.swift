import AVFoundation
import XCTest
@testable import Parolu

final class CoreTests: XCTestCase {
    struct Reference: Decodable {
        let Text: String
        let Phonemes: [String]
        let Ids: [[Int64]]
    }

    private func fixture(_ name: String, extension suffix: String) throws -> URL {
        try XCTUnwrap(Bundle(for: Self.self).url(forResource: name, withExtension: suffix, subdirectory: "Fixtures"))
    }

    func testExactVeraPhonemesAndIDs() throws {
        let config = try XCTUnwrap(Bundle.main.url(forResource: "vera", withExtension: "onnx.json", subdirectory: "Runtime"))
        let voice = try VeraConfiguration(data: Data(contentsOf: config))
        let references = try JSONDecoder().decode([Reference].self, from: Data(contentsOf: fixture("vera-phonemes", extension: "json")))
        XCTAssertFalse(references.isEmpty)
        for reference in references {
            let phonemes = try VeraPhonemizer.phonemize(VeraText.convertXDigraphs(reference.Text))
            XCTAssertEqual(phonemes, reference.Phonemes, reference.Text)
            XCTAssertEqual(try phonemes.map(voice.encode), reference.Ids, reference.Text)
        }
    }

    func testSpokenUnitRangesAndUnicode() throws {
        let text = "😀 Ĉu www.ekzemplo.org bone funkcias?\n\nJes, ĝi funkcias."
        let book = Book.personal(text)
        let map = ReadingMap(book)
        let hit = try XCTUnwrap(map.find("ĝi", from: 0))
        XCTAssertEqual(text.slice(hit), "ĝi")
        XCTAssertEqual(TextPipeline.readingStart(text, at: 1), 3)
        XCTAssertEqual(map.sentences.count, 2)
        for unit in map.sentences { XCTAssertEqual(text.slice(unit.range), unit.text) }
        XCTAssertEqual(VeraText.normalize("Ĉapitro VI", convertX: true), "Ĉapitro ses")
        XCTAssertEqual(VeraText.normalize("cxapelo 2 ½", convertX: true), "ĉapelo 2 kaj duono")
        XCTAssertEqual(VeraText.normalize("cxapelo", convertX: false), "cxapelo")
    }

    func testLegacyBinaryWordAndBuiltInSpine() async throws {
        let book = try await DocumentImporter.read(fixture("simple", extension: "doc"))
        XCTAssertTrue(book.chapters.map(\.text).joined().localizedCaseInsensitiveContains("simple"))
        XCTAssertFalse(book.canEdit)
        let catalog = try Classics.catalog()
        XCTAssertEqual(catalog.count, 3)
        for classic in catalog {
            let book = try await classic.book()
            XCTAssertEqual(book.classicID, classic.id)
            XCTAssertFalse(book.chapters.isEmpty)
            XCTAssertNotNil(book.cover)
        }
    }

    func testRTFStylesAndClearedPersonalDocument() throws {
        let source = #"{\rtf1\ansi{\fonttbl{\f0 Arial;}}{\stylesheet{\s0 Normal;}{\s1\outlinelevel0 Heading 1;}}\s1 Unua\par\s0 Saluton mondo.\par\s1 Dua\par\s0 Jen alia alineo.\par}"#
        let imported = try RTFImport.read(Data(source.utf8), title: "Provo")
        XCTAssertEqual(imported.chapters.map(\.title), ["Unua", "Dua"])
        var edited = Book.personal("Prova teksto")
        var state = LibraryState()
        state.remember(edited)
        edited.edit("")
        state.remember(edited)
        XCTAssertEqual(state.books.first?.chapters.first?.text, "")
    }

    func testMarkdownImportsReadableTextAndChapterStructure() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".md")
        defer { try? FileManager.default.removeItem(at: file) }
        try """
        # Unua ĉapitro

        Jen **grava _informo_**.

        Legu la [artikolon][fonto].

        [fonto]: https://example.com/artikolo

        Dua ĉapitro
        ------------

        - Uzu `legilon`.
        - <em>Jen listo.</em>
        """.write(to: file, atomically: true, encoding: .utf8)

        let book = try await DocumentImporter.read(file)
        XCTAssertEqual(book.chapters.map(\.title), ["Unua ĉapitro", "Dua ĉapitro"])
        XCTAssertEqual(book.chapters.map(\.paragraphs), [
            ["Unua ĉapitro", "Jen grava informo.", "Legu la artikolon."],
            ["Dua ĉapitro", "Uzu legilon.", "Jen listo."]
        ])
        XCTAssertTrue(TextPipeline.segment(ReadingMap(book).text).contains { $0.text == "Legu la artikolon." })
    }

    @MainActor
    func testVeraAndWAVExportWithoutPlayback() async throws {
        let engine = try VeraEngine()
        let unit = try await engine.render("Saluton, mi estas Vera.", speech: SpeechSettings(), pauseAfter: 0)
        XCTAssertGreaterThan(unit.count, 24_000)
        XCTAssertTrue(unit.contains { abs(Int($0)) > 1000 })
        let silent = try await engine.render("—", speech: SpeechSettings(), pauseAfter: 0)
        XCTAssertEqual(silent, [Int16](repeating: 0, count: 12_000))

        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = try StateStore(directory: path)
        defer { try? FileManager.default.removeItem(at: path) }
        let exporter = AudiobookExporter(store: store)
        let book = Book.personal("La fenestro restis malfermita. Floroj kuŝis sur la tablo. La ĉambro estis varma.")
        for format in ExportRequest.Encoding.allCases {
            let request = ExportRequest(book: book, chapters: [0], speech: SpeechSettings(), format: format,
                                        separate: false, chapterPause: 1000, name: "Provo ĉ", underscore: false, workers: 1, location: nil)
            var fractions = [Double]()
            let first = try await exporter.export(request, to: path) { fractions.append($0.fraction) }
            XCTAssertEqual(first.count, 1)
            XCTAssertGreaterThanOrEqual(fractions.filter { 0 < $0 && $0 < 0.8 }.count, 2)
            XCTAssertEqual(fractions, fractions.sorted())
            XCTAssertEqual(fractions.filter { $0 >= 1 }, [1])
            XCTAssertEqual(fractions.last, 1)
            let audio = try AVAudioFile(forReading: XCTUnwrap(first.first))
            XCTAssertGreaterThan(audio.length, 1000)
            let reused = try await exporter.export(request, to: path) { _ in }
            XCTAssertEqual(reused, first)
            try Data("unrelated file".utf8).write(to: first[0])
            do {
                _ = try await exporter.export(request, to: path) { _ in }
                XCTFail("An unrelated file must be preserved")
            } catch {
                XCTAssertEqual(try String(contentsOf: first[0], encoding: .utf8), "unrelated file")
            }
        }
    }

    func testLibraryCollectionsSearchAndLastReadOrder() {
        var first = Book.personal("Mia unua libro")
        first.lastRead = Date(timeIntervalSince1970: 10)
        var classic = Book.personal("Klasika verko")
        classic.classicID = "klasika"
        classic.author = "Libor"
        classic.lastRead = Date(timeIntervalSince1970: 20)
        var latest = Book.personal("Mia nova libro")
        latest.lastRead = Date(timeIntervalSince1970: 30)
        var library = LibraryState(books: [first, latest, classic])
        library.hiddenHistory.insert(classic.id)

        XCTAssertEqual(library.books(in: .all, matching: "").map(\.id), [latest.id, classic.id, first.id])
        XCTAssertEqual(library.books(in: .classics, matching: " libor ").map(\.id), [classic.id])
        XCTAssertEqual(library.books(in: .personal, matching: "libro").map(\.id), [latest.id, first.id])
        XCTAssertEqual(library.history.map(\.id), [latest.id, first.id])
    }

    func testRemainingTimeUsesOnlyNewWorkAndKeepsFinalizationOpen() throws {
        var progress = AudiobookExporter.WorkProgress(total: 100, baseline: 40, start: 0)
        XCTAssertNil(progress.status(40, chapter: "", now: 3).remaining)
        XCTAssertEqual(progress.status(55, chapter: "", now: 3).remaining, 9)
        XCTAssertEqual(progress.status(65, chapter: "", now: 4).remaining, 9)
        XCTAssertEqual(try XCTUnwrap(progress.status(70, chapter: "", now: 5).remaining), 8.2, accuracy: 0.001)
        let finalizing = progress.status(100, chapter: "", now: 8)
        XCTAssertLessThan(finalizing.fraction, 1)
        XCTAssertNil(finalizing.remaining)
    }

    func testLibraryRemovalAndBackupRestore() throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = try StateStore(directory: path)
        defer { try? FileManager.default.removeItem(at: path) }
        let first = Book.personal("Unua teksto.")
        let second = Book.personal("Dua teksto.")
        var state = LibraryState()
        state.remember(first, opened: true)
        state.remember(second, opened: true)
        try store.write(state, to: "library.json")
        state.remove(first.id)
        XCTAssertEqual(state.history.map(\.id), [second.id])
        try store.write(state, to: "library.json")
        try Data("bad".utf8).write(to: path.appendingPathComponent("library.json"))
        XCTAssertEqual(try store.read("library.json", as: LibraryState.self)?.books.count, 2)
    }
}
