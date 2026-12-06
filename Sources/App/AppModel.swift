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

    @Published var screen: Screen = .reader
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
    @Published var selection = NSRange(location: 0, length: 0)
    @Published var focusRange: NSRange?
    @Published var exportStatus: ExportStatus?
    @Published var exported = [URL]()
    @Published var lastExport: ExportRequest?
    @Published var importing = false
    @Published var exporting = false
    let playback = Playback()
    private var store: StateStore?
    private var exporter: AudiobookExporter?
    private var importTask: Task<Void, Never>?
    private var exportTask: Task<Void, Never>?
    private var saveTask: Task<Void, Never>?
    private var started = false
    private var libraryReady = false

    func start() {
        guard !started else { return }
        defer { started = true }
        playback.onError = { [weak self] in self?.report($0) }
        playback.onPosition = { [weak self] in self?.move(to: $0, scroll: false) }
        do {
            let uiTest = ProcessInfo.processInfo.arguments.contains("--parolu-ui-test")
            let directory = uiTest ? FileManager.default.temporaryDirectory.appendingPathComponent("Parolu-UITests-\(UUID().uuidString)") : nil
            let store = try StateStore(directory: directory)
            self.store = store
            exporter = AudiobookExporter(store: store)
            preferences = try store.read("settings.json", as: Preferences.self) ?? Preferences()
            library = try store.read("library.json", as: LibraryState.self) ?? LibraryState()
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

    func activate(_ selected: Book, opened: Bool = true) {
        guard libraryReady else { return }
        playback.documentMode()
        book = selected
        map = ReadingMap(selected)
        selection = NSRange(location: min(selected.position, map.text.utf16.count), length: 0)
        focusRange = selection
        library.remember(selected, opened: opened)
        if opened { screen = .reader }
        search = ""
        scheduleSave()
    }

    func updateText(_ text: String) {
        guard book.canEdit, map.text != text else { return }
        playback.documentMode()
        book.edit(text)
        map = ReadingMap(book)
        book.position = min(book.position, map.text.utf16.count)
        library.remember(book)
        scheduleSave()
    }

    func move(to position: Int, scroll: Bool = true) {
        book.position = min(max(0, position), map.text.utf16.count)
        if scroll {
            selection = NSRange(location: book.position, length: 0)
            focusRange = selection
        }
        library.remember(book)
        scheduleSave()
    }

    func jump(_ direction: Int) {
        if playback.fileTitle != nil { playback.jumpAudio(direction); return }
        guard let next = map.move(from: book.position, direction: direction, step: preferences.step, speech: preferences.speech) else { return }
        let active = playback.status == .playing || playback.status == .preparing
        playback.stop()
        move(to: next)
        if active { play() }
    }

    func find() {
        guard let result = map.find(search, from: NSMaxRange(selection)) else {
            if !search.trimmed.isEmpty { error = "Neniu kongrua teksto." }
            return
        }
        move(to: result.location, scroll: false)
        selection = result
        focusRange = result
    }

    func play() {
        if playback.fileTitle != nil || playback.status != .stopped { playback.toggle(); return }
        let start = selection.length > 0 ? selection.location : TextPipeline.readingStart(map.text, at: book.position)
        let end = selection.length > 0 ? min(NSMaxRange(selection), map.text.utf16.count) : nil
        playback.read(map.text, from: start, to: end, speech: preferences.speech)
    }

    func preview() {
        playback.read("Saluton! Mi estas Vera, la esperanta voĉo de Parolu!", from: 0, speech: preferences.speech, reportPosition: false)
    }

    func select(_ range: NSRange) {
        selection = range
        if playback.status == .stopped { move(to: range.location, scroll: false) }
    }

    func bookmark() {
        let label = TextPipeline.preview(map.text, at: book.position)
        guard !label.isEmpty, book.canRemember else { return }
        guard !book.bookmarks.contains(where: { $0.position == book.position }) else { return }
        book.bookmarks.append(Bookmark(position: book.position, label: label))
        library.remember(book)
        scheduleSave()
    }

    func removeBookmark(_ bookmark: Bookmark, from item: Book) {
        guard let index = library.books.firstIndex(where: { $0.id == item.id }) else { return }
        library.books[index].bookmarks.removeAll { $0.id == bookmark.id }
        if book.id == item.id { book.bookmarks = library.books[index].bookmarks }
        scheduleSave()
    }

    func rename(_ item: Book, to name: String) {
        guard item.classicID == nil, !name.trimmed.isEmpty,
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
        if let stored = library.books.first(where: { $0.classicID == entry.id }) { activate(stored); return }
        load {
            let task = Task.detached { try await entry.book() }
            return try await withTaskCancellationHandler(operation: { try await task.value }, onCancel: { task.cancel() })
        }
    }

    private func load(_ operation: @escaping () async throws -> Book?) {
        guard !importing, libraryReady else { return }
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

    func startExport(_ request: ExportRequest, to url: URL) {
        guard !exporting, let exporter else { return }
        do { try store?.write(request, to: "last-export.json") } catch { report(error); return }
        lastExport = request
        exporting = true
        exported = []
        exportStatus = ExportStatus(fraction: 0, chapter: "Preparado…", remaining: nil, reused: false)
        exportTask = Task {
            defer { exporting = false; exportTask = nil }
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            do {
                exported = try await exporter.export(request, to: url) { [weak self] status in
                    Task { @MainActor in self?.exportStatus = status }
                }
            } catch is CancellationError {
                exportStatus = nil
            } catch {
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

    private func scheduleSave() {
        saveTask?.cancel()
        saveTask = Task {
            do {
                try await Task.sleep(for: .milliseconds(300))
                flush()
            } catch {}
        }
    }

    func flush() {
        guard libraryReady else { return }
        do { try store?.write(library, to: "library.json") } catch { report(error) }
    }
}
