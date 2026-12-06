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
        let book = Book.personal("La fenestro restis malfermita.")
        for format in ExportRequest.Encoding.allCases {
            let request = ExportRequest(book: book, chapters: [0], speech: SpeechSettings(), format: format,
                                        separate: false, chapterPause: 1000, name: "Provo ĉ", underscore: false, workers: 1, location: nil)
            let first = try await exporter.export(request, to: path) { _ in }
            XCTAssertEqual(first.count, 1)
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
