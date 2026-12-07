import XCTest
@testable import Parolu

final class ReadingAndExportTests: XCTestCase {
    @MainActor
    func testSearchReplacesPendingAudioAndStartsAtTheMatchedSentence() async throws {
        let render = HeldRender("Unua frazo.")
        let (model, path) = makeModel(render)
        defer { render.release(); model.playback.stop() }
        defer { try? FileManager.default.removeItem(at: path) }
        model.activate(.personal("Unua frazo. Jen grava teksto. Tria frazo."))
        let matched = model.map.sentences[1]
        model.play()
        try await waitFor { render.waiting }

        model.search = "grava"
        model.find()
        XCTAssertEqual(model.playback.status, .stopped)
        XCTAssertEqual(model.book.position, matched.range.location)
        XCTAssertEqual(model.map.text.slice(model.selection), "grava")
        XCTAssertEqual(model.focusRange, model.selection)
        model.flush()
        let saved = try StateStore(directory: path).read("library.json", as: LibraryState.self)
        XCTAssertEqual(saved?.books.first?.position, matched.range.location)

        render.release()
        model.play()
        try await waitFor { render.calls.contains("Tria frazo.") && model.playback.range == matched.range }
        XCTAssertEqual(render.calls.prefix(3), ["Unua frazo.", "Jen grava teksto.", "Tria frazo."])
        XCTAssertEqual(model.book.position, matched.range.location)
    }

    @MainActor
    func testPauseResumeAndStopWhileTheNextSentenceIsBeingGenerated() async throws {
        for stopDuringSynthesis in [false, true] {
            let render = HeldRender("Dua frazo.")
            let (model, path) = makeModel(render)
            defer { render.release(); model.playback.stop() }
            defer { try? FileManager.default.removeItem(at: path) }
            model.activate(.personal("Unua frazo. Dua frazo."))
            model.play()
            try await waitFor {
                render.waiting && model.playback.range == model.map.sentences[0].range && model.playback.status == .preparing
            }
            model.play()
            XCTAssertEqual(model.playback.status, .paused)
            model.play()
            XCTAssertEqual(model.playback.status, .preparing)
            if stopDuringSynthesis {
                model.stopReading()
                render.release()
                try await waitFor { render.finishedHeldUnit }
                await Task.yield()
                XCTAssertEqual(model.playback.status, .stopped)
                XCTAssertNil(model.playback.range)
                XCTAssertEqual(model.book.position, 0)
            } else {
                model.play()
                render.release()
                try await waitFor { model.playback.range == model.map.sentences[1].range }
                XCTAssertEqual(model.playback.status, .paused)
                model.play()
                try await waitFor { model.playback.status == .playing }
            }
        }
    }

    @MainActor
    func testRepeatReadsOneSentenceAndOnlyUserStopResetsTheChapter() async throws {
        let render = HeldRender("")
        let (model, path) = makeModel(render)
        defer { model.playback.stop() }
        defer { try? FileManager.default.removeItem(at: path) }
        let book = Book(chapters: [Chapter(paragraphs: ["Unua ĉapitro."]),
                                   Chapter(paragraphs: ["Dua ĉapitro. Ripetenda frazo. Lasta frazo."])])
        model.activate(book)
        let sentence = model.map.sentences[2]
        model.move(to: sentence.range.location)
        model.repeatReading()
        try await waitFor { model.playback.status == .playing }
        XCTAssertEqual(render.calls, ["Ripetenda frazo."])
        XCTAssertEqual(model.playback.range, sentence.range)
        model.playback.stop()
        XCTAssertEqual(model.book.position, sentence.range.location)
        model.stopReading()
        XCTAssertEqual(model.book.position, model.map.starts[1])
        XCTAssertEqual(model.selection, NSRange(location: model.map.starts[1], length: 0))
        XCTAssertNil(model.playback.range)
    }

    @MainActor
    func testExternalSelectionReplacesPendingPlaybackAndKeepsLibraryPosition() async throws {
        let render = HeldRender("Jam legata frazo.")
        let (model, path) = makeModel(render)
        defer { render.release(); model.playback.stop() }
        defer { try? FileManager.default.removeItem(at: path) }
        let document = Book.personal("Jam legata frazo.")
        model.activate(document)
        model.play()
        try await waitFor { render.waiting }
        model.readExternalSelection("")
        XCTAssertEqual(model.playback.status, .preparing)
        XCTAssertEqual(model.book.id, document.id)
        XCTAssertNotNil(model.error)

        model.readExternalSelection("Elektita ekstera frazo.")
        render.release()
        try await waitFor { render.finishedHeldUnit && model.playback.status == .playing }
        XCTAssertEqual(model.map.text, "Elektita ekstera frazo.")
        XCTAssertTrue(model.book.transient)
        XCTAssertEqual(model.library.books.map(\.id), [document.id])
        XCTAssertEqual(model.library.currentID, document.id)
        XCTAssertEqual(model.map.text.slice(try XCTUnwrap(model.playback.range)), "Elektita ekstera frazo.")
    }

    @MainActor
    func testExportLocksActionsAndKeepsFilesWithTheirDocumentVersion() async throws {
        let render = HeldRender("Originala frazo.")
        let (model, path) = makeModel(render)
        defer { render.release(); model.playback.stop() }
        defer { try? FileManager.default.removeItem(at: path) }
        var source = Book.personal("Originala frazo. Dua frazo.")
        source.chapters.append(Chapter(title: "Dua ĉapitro", paragraphs: ["Tria frazo. Kvara frazo."]))
        let other = Book.personal("Alia dokumento.")
        model.activate(source)
        model.play()
        try await waitFor { render.waiting }
        model.show(.export)
        let request = ExportRequest(book: source, chapters: [1, 0], speech: model.preferences.speech, format: .wav,
                                    separate: true, chapterPause: 1000, name: "Versia provo", underscore: false, workers: 2, location: nil)
        model.startExport(request, to: path)
        XCTAssertTrue(model.exporting)
        XCTAssertEqual(model.playback.status, .stopped)
        model.activate(other)
        model.openDocuments([path.appendingPathComponent("missing.txt")])
        model.updateText("Malpermesita redakto")
        model.play()
        model.preview()
        model.show(.reader)
        XCTAssertEqual(model.screen, .export)
        XCTAssertEqual(model.book.id, source.id)
        XCTAssertEqual(model.map.text, source.readingText)
        XCTAssertFalse(model.importing)
        XCTAssertEqual(model.playback.status, .stopped)
        render.release()

        try await waitFor(timeout: .seconds(90)) { !model.exporting }
        XCTAssertNil(model.error)
        let result = try XCTUnwrap(model.exported)
        XCTAssertEqual(result.files.count, 2)
        XCTAssertEqual(model.restoredExport?.chapters, [1, 0])
        model.activate(other)
        XCTAssertNil(model.exported)
        XCTAssertNil(model.restoredExport)
        model.playExported()
        XCTAssertNil(model.playback.fileTitle)

        model.activate(source)
        XCTAssertEqual(model.exported?.files, result.files)
        model.playExported()
        XCTAssertEqual(model.playback.fileTitle, result.files[0].deletingPathExtension().lastPathComponent)
        model.play()
        model.playback.seek(0.25)
        model.repeatReading()
        XCTAssertEqual(model.playback.elapsed, 0)
        XCTAssertEqual(model.playback.status, .paused)
        model.stopReading()
        model.repeatReading()
        XCTAssertEqual(model.playback.elapsed, 0)
        XCTAssertEqual(model.playback.status, .playing)

        var retitled = source
        retitled.chapters[1].title = "Nova titolo"
        model.activate(retitled)
        XCTAssertEqual(model.exported?.files, result.files)
        XCTAssertFalse(try XCTUnwrap(model.restoredExport).matchesChapters(of: retitled))
        model.updateText("Nova enhavo.")
        XCTAssertNil(model.exported)
        XCTAssertNil(model.restoredExport)
        XCTAssertTrue(result.filesExist())

        model.activate(source)
        let cancelled = ExportRequest(book: source, chapters: [0], speech: model.preferences.speech, format: .mp3,
                                      separate: false, chapterPause: 500, name: "Interrompita provo",
                                      underscore: false, workers: 1, location: nil)
        model.startExport(cancelled, to: path)
        model.cancelExport()
        try await waitFor { !model.exporting }
        XCTAssertNil(model.exportStatus)
        XCTAssertEqual(model.restoredExport?.name, cancelled.name)
        XCTAssertEqual(model.exported?.files, result.files)
        model.flush()
        let reopened = AppModel()
        reopened.start(in: path)
        XCTAssertEqual(reopened.book.id, source.id)
        XCTAssertEqual(reopened.restoredExport, cancelled)
        model.activate(other)
        XCTAssertEqual(model.book.id, other.id)
    }

    @MainActor
    private func makeModel(_ render: HeldRender) -> (AppModel, URL) {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let playback = Playback(render: { text, _, _ in await render.render(text) }, muted: true)
        let model = AppModel(playback: playback)
        model.start(in: path)
        return (model, path)
    }

    @MainActor
    private func waitFor(timeout: Duration = .seconds(8), _ condition: () -> Bool) async throws {
        let clock = ContinuousClock()
        let end = clock.now + timeout
        while !condition() {
            guard clock.now < end else { throw ParoluError("Timed out waiting for the playback or export transition.") }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
}

@MainActor
private final class HeldRender {
    private let heldText: String
    private var gate: CheckedContinuation<Void, Never>?
    private var released = false
    private(set) var finishedHeldUnit = false
    private(set) var calls = [String]()
    var waiting: Bool { gate != nil }

    init(_ text: String) { heldText = text }

    func render(_ text: String) async -> [Int16] {
        calls.append(text)
        if text == heldText {
            if !released { await withCheckedContinuation { gate = $0 } }
            finishedHeldUnit = true
        }
        return [Int16](repeating: 0, count: VeraEngine.sampleRate / 2)
    }

    func release() {
        released = true
        gate?.resume()
        gate = nil
    }
}
