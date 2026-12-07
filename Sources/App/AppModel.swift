import Foundation
import SwiftUI

@MainActor
final class AppModel: ObservableObject {
    enum Screen: String, CaseIterable, Identifiable {
        case reader = "Legilo", library = "Biblioteko", classics = "Klasikaj verkoj", export = "Sonlibroj"
        case history = "Historio", bookmarks = "Legosignoj", settings = "Agordoj", help = "Helpo", about = "Pri"
        var id: Self { self }
        var artwork: String? {
            switch self {
            case .reader: return "nav-legilo"
            case .library: return "nav-biblioteko"
            case .export: return "nav-sonlibroj"
            case .history: return "nav-historio"
            case .bookmarks: return "nav-legosignoj"
            case .settings: return "nav-agordoj"
            case .help: return "nav-helpo"
            case .about: return "nav-pri"
            case .classics: return nil
            }
        }
    }

    @Published private(set) var screen: Screen = .reader
    @Published private(set) var book = Book.personal()
    @Published private(set) var map = ReadingMap(Book.personal())
    @Published private(set) var library = LibraryState()
    @Published private(set) var classics = [Classics.Entry]()
    @Published var preferences = Preferences() {
        didSet { if started { savePreferences() } }
    }
    @Published var error: String?
    @Published var importStatus: String?
    @Published var search = ""
    @Published private(set) var selection = NSRange(location: 0, length: 0)
    @Published private(set) var focusRange: NSRange?
    @Published private(set) var exportStatus: ExportStatus?
    @Published private(set) var exportFormID = UUID()
    @Published private(set) var importing = false
    @Published private(set) var exporting = false
    @Published var choosingExportDestination = false
    let playback: Playback
    private var store: StateStore?
    private var exporter: AudiobookExporter?
    private var lastExport: ExportRequest?
    private var exportResults = [String: ExportResult]()
    private var lastSearch: (query: String, end: Int)?
    private var searchSelection = false
    private var spokenRange: NSRange?
    private var importTask: Task<Void, Never>?
    private var exportTask: Task<Void, Never>?
    private var saveTask: Task<Void, Never>?
    private var libraryWriter: LibraryWriter?
    private var libraryChanges = 0
    private var positionChanges = 0
    private var started = false
    private var libraryReady = false

    struct ExportResult {
        let text: String
        let files: [URL]
        let directory: URL

        func filesExist() -> Bool {
            let scoped = directory.startAccessingSecurityScopedResource()
            defer { if scoped { directory.stopAccessingSecurityScopedResource() } }
            return !files.isEmpty && files.allSatisfy { FileManager.default.fileExists(atPath: $0.path) }
        }
    }

    var exported: ExportResult? {
        guard !exporting, let result = exportResults[book.id], result.text.utf8.elementsEqual(map.text.utf8),
              result.filesExist() else { return nil }
        return result
    }

    var restoredExport: ExportRequest? {
        guard let lastExport, lastExport.matchesDocument(book.id, text: map.text) else { return nil }
        return lastExport
    }

    var canReadExternalSelection: Bool { libraryReady && !exporting && !importing && !choosingExportDestination }

    init(playback: Playback? = nil) {
        self.playback = playback ?? Playback()
    }

    func start(in storage: URL? = nil) {
        guard !started else { return }
        defer { started = true }
        playback.onError = { [weak self] in self?.report($0) }
        playback.onUnit = { [weak self] range in
            self?.spokenRange = range
            self?.rememberPosition(range.location)
        }
        do {
            let uiTest = ProcessInfo.processInfo.arguments.contains("--parolu-ui-test")
            let directory = storage ?? (uiTest ? FileManager.default.temporaryDirectory.appendingPathComponent("Parolu-UITests-\(UUID().uuidString)") : nil)
            let store = try StateStore(directory: directory)
            self.store = store
            exporter = AudiobookExporter(store: store)
            preferences = try store.read("settings.json", as: Preferences.self) ?? Preferences()
            library = try store.read("library.json", as: LibraryState.self) ?? LibraryState()
            do {
                let generation = library.positionGeneration
                let progress = try store.read("reading-positions.json", as: ReadingPositions.self) { $0.generation == generation }
                progress?.restore(in: &library)
            } catch { report(error) }
            libraryWriter = LibraryWriter(store: store, generation: library.positionGeneration)
            libraryReady = true
            lastExport = try store.read("last-export.json", as: ExportRequest.self)
            classics = try Classics.catalog()
            if let existing = library.books.first(where: { $0.id == library.currentID }) { activate(existing, opened: false) }
            if uiTest {
                var sample = Book.personal("La fenestro restis malfermita.\n\nMia fratino metis freŝajn florojn sur la kuirejan tablon.\n\nĈu vi jam trovis la ŝlosilon de la malantaŭa pordo?")
                sample.id = "00000000-0000-4000-8000-000000000001"
                activate(sample)
            }
        } catch { report(error) }
    }

    func show(_ destination: Screen) {
        guard !exporting || destination == screen else { return }
        screen = destination
    }

    func activate(_ selected: Book, opened: Bool = true) {
        guard libraryReady, !exporting else { return }
        playback.documentMode()
        book = selected
        map = ReadingMap(selected)
        selection = NSRange(location: min(selected.position, map.text.utf16.count), length: 0)
        focusRange = selection
        resetSearchPosition()
        spokenRange = nil
        exportStatus = nil
        exportFormID = UUID()
        if opened {
            library.remember(selected, opened: true)
            screen = .reader
            scheduleSave()
        }
        search = ""
    }

    func updateText(_ text: String, replacing edit: NSRange? = nil) {
        guard !exporting, book.canEdit, !map.text.utf8.elementsEqual(text.utf8) else { return }
        playback.documentMode()
        book.edit(text, replacing: edit)
        map = ReadingMap(book)
        resetSearchPosition()
        spokenRange = nil
        exportStatus = nil
        exportFormID = UUID()
        book.position = min(book.position, map.text.utf16.count)
        library.remember(book)
        scheduleSave()
    }

    func move(to position: Int, scroll: Bool = true) {
        guard !exporting else { return }
        resetSearchPosition()
        spokenRange = nil
        rememberPosition(position)
        if scroll {
            selection = NSRange(location: book.position, length: 0)
            focusRange = selection
        }
    }

    private func rememberPosition(_ position: Int) {
        guard !exporting else { return }
        book.position = min(max(0, position), map.text.utf16.count)
        guard !book.transient, library.books.contains(where: { $0.id == book.id }) else { return }
        library.remember(book)
        scheduleSave(libraryChanged: false)
    }

    func jump(_ direction: Int) {
        guard !exporting else { return }
        if playback.fileTitle != nil { playback.jumpAudio(direction); return }
        guard let next = map.move(from: book.position, direction: direction, step: preferences.step, speech: preferences.speech) else { return }
        let active = playback.status == .playing || playback.status == .preparing
        playback.stop()
        move(to: next)
        if active { play() }
    }

    func find() {
        guard !exporting, !search.trimmed.isEmpty else { return }
        let start = lastSearch.flatMap { $0.query == search ? $0.end : nil } ?? book.position
        guard let result = map.find(search, from: start) else {
            error = "Neniu kongrua teksto."
            return
        }
        playback.documentMode()
        spokenRange = nil
        let sentence = map.index(at: result.location).map { map.sentences[$0].range.location }
        rememberPosition(sentence ?? result.location)
        lastSearch = (search, NSMaxRange(result))
        searchSelection = true
        selection = result
        focusRange = result
    }

    private func resetSearchPosition() {
        lastSearch = nil
        searchSelection = false
    }

    func play() {
        guard !exporting else { return }
        if playback.isPreview { playback.stop() }
        if playback.fileTitle != nil || playback.status != .stopped { playback.toggle(); return }
        if searchSelection {
            let start = book.position
            searchSelection = false
            selection = NSRange(location: start, length: 0)
            focusRange = selection
            playback.read(map.text, from: start, speech: preferences.speech)
            return
        }
        let start = selection.length > 0 ? selection.location : TextPipeline.readingStart(map.text, at: book.position)
        let end = selection.length > 0 ? min(NSMaxRange(selection), map.text.utf16.count) : nil
        playback.read(map.text, from: start, to: end, speech: preferences.speech)
    }

    func preview() {
        guard !exporting else { return }
        playback.read("Saluton! Mi estas Vera, la esperanta voĉo de Parolu!", from: 0, speech: preferences.speech, reportPosition: false)
    }

    func stopReading() {
        guard !exporting else { return }
        let shouldReset = !playback.isPreview && playback.fileTitle == nil
        playback.stop()
        if shouldReset { move(to: map.starts.last { $0 <= book.position } ?? 0) }
    }

    func repeatReading() {
        guard !exporting else { return }
        if playback.fileTitle != nil { playback.repeatFile(); return }
        let range = spokenRange ?? map.index(at: book.position).map { map.sentences[$0].range }
        guard let range else { return }
        move(to: range.location)
        playback.read(map.text, from: range.location, to: NSMaxRange(range), speech: preferences.speech)
    }

    func readExternalSelection(_ text: String) {
        guard canReadExternalSelection else { return }
        guard !text.trimmed.isEmpty else {
            error = "Elektu tekston en la alia aplikaĵo kaj provu denove."
            return
        }
        var selected = Book.personal(text)
        selected.title = "Elektita teksto"
        selected.format = "elekto"
        selected.transient = true
        activate(selected, opened: false)
        play()
    }

    func select(_ range: NSRange) {
        guard !exporting else { return }
        resetSearchPosition()
        focusRange = nil
        selection = range
        if playback.status == .stopped {
            spokenRange = nil
            rememberPosition(range.location)
        }
    }

    func bookmark() {
        guard !exporting else { return }
        let label = TextPipeline.preview(map.text, at: book.position)
        guard !label.isEmpty, book.canRemember else { return }
        guard !book.bookmarks.contains(where: { $0.position == book.position }) else { return }
        book.bookmarks.append(Bookmark(position: book.position, label: label))
        library.remember(book)
        scheduleSave()
    }

    func removeBookmark(_ bookmark: Bookmark, from item: Book) {
        guard !exporting, let index = library.books.firstIndex(where: { $0.id == item.id }) else { return }
        library.books[index].bookmarks.removeAll { $0.id == bookmark.id }
        if book.id == item.id { book.bookmarks = library.books[index].bookmarks }
        scheduleSave()
    }

    func rename(_ item: Book, to name: String) {
        guard !exporting, item.classicID == nil, !name.trimmed.isEmpty,
              let index = library.books.firstIndex(where: { $0.id == item.id }) else { return }
        library.books[index].rename(name.trimmed)
        if book.id == item.id { book.rename(name.trimmed) }
        scheduleSave()
    }

    func remove(_ item: Book) {
        guard !exporting, item.classicID == nil else { return }
        library.remove(item.id)
        if book.id == item.id { activate(.personal()) }
        scheduleSave()
    }

    func hideHistory(_ item: Book) {
        guard !exporting else { return }
        library.hiddenHistory.insert(item.id)
        scheduleSave()
    }

    func openDocuments(_ files: [URL]) {
        load {
            var loaded: Book?
            for url in files {
                try Task.checkCancellation()
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                let task = Task.detached {
                    try await DocumentImporter.read(url) { [weak self] label in
                        Task { @MainActor in self?.importStatus = label }
                    }
                }
                let book = try await withTaskCancellationHandler(operation: { try await task.value }, onCancel: { task.cancel() })
                if let existing = self.library.books.first(where: { $0.classicID == nil && $0.sourceHash == book.sourceHash }) {
                    loaded = existing
                } else {
                    self.library.remember(book)
                    loaded = book
                }
            }
            return loaded
        }
    }

    func openClassic(_ entry: Classics.Entry) {
        guard !exporting else { return }
        if let stored = library.books.first(where: { $0.classicID == entry.id }) { activate(stored); return }
        load {
            let task = Task.detached { try await entry.book() }
            return try await withTaskCancellationHandler(operation: { try await task.value }, onCancel: { task.cancel() })
        }
    }

    private func load(_ operation: @escaping () async throws -> Book?) {
        guard !exporting, !importing, libraryReady else { return }
        importing = true
        importStatus = "Malfermo de dokumento…"
        importTask = Task {
            defer { importing = false; importStatus = nil; importTask = nil }
            do {
                if let result = try await operation() { activate(result) }
            } catch is CancellationError {} catch { report(error) }
            scheduleSave()
        }
    }

    func cancelImport() { importTask?.cancel() }

    func openAudio(_ files: [URL]) {
        guard !exporting, !files.isEmpty else { return }
        playback.openAudio(files)
        show(.reader)
    }

    func playExported() {
        guard let result = exported else { return }
        playback.openAudio(result.files, accessing: result.directory)
        show(.reader)
    }

    func startExport(_ request: ExportRequest, to url: URL) {
        guard !exporting, !importing, !choosingExportDestination, let exporter,
              request.matchesDocument(book.id, text: map.text), request.matchesChapters(of: book) else { return }
        screen = .export
        exporting = true
        playback.stop()
        exportStatus = ExportStatus(fraction: 0, chapter: "Preparado…", remaining: nil, reused: false)
        exportTask = Task {
            defer { exporting = false; exportTask = nil }
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            do {
                try store?.write(request, to: "last-export.json")
                lastExport = request
                try Task.checkCancellation()
                let files = try await exporter.export(request, to: url) { [weak self] status in
                    self?.exportStatus = status
                }
                exportResults[request.book.id] = ExportResult(text: request.book.readingText, files: files, directory: url)
            } catch is CancellationError {
                exportStatus = nil
            } catch {
                exportStatus = nil
                report(error)
            }
        }
    }

    func cancelExport() { exportTask?.cancel() }
    func report(_ issue: Error) { error = issue.localizedDescription }

    private func savePreferences() {
        guard libraryReady else { return }
        do { try store?.write(preferences, to: "settings.json") } catch { report(error) }
    }

    private func scheduleSave(libraryChanged: Bool = true) {
        if libraryChanged { libraryChanges += 1 }
        else { positionChanges += 1 }
        guard saveTask == nil else { return }
        saveTask = Task {
            do {
                try await Task.sleep(for: .milliseconds(300))
                try Task.checkCancellation()
                saveTask = nil
                await saveInBackground()
            } catch {}
        }
    }

    func saveInBackground() async {
        saveTask?.cancel()
        saveTask = nil
        do {
            try await libraryWriter?.save(library, changes: libraryChanges, positions: positionChanges)
        } catch { report(error) }
    }

    func flush() {
        saveTask?.cancel()
        saveTask = nil
        do {
            try libraryWriter?.finish(library, changes: libraryChanges, positions: positionChanges)
        } catch { report(error) }
    }
}
