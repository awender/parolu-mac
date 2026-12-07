import Foundation

struct LibraryState: Codable {
    enum BookCollection: String, CaseIterable {
        case all = "Ĉiuj libroj"
        case classics = "Klasikaj verkoj"
        case personal = "Mia biblioteko"
    }

    var books: [Book] = []
    var currentID: String?
    var hiddenHistory: Set<String> = []
    var positionGeneration: UUID?

    var history: [Book] {
        books.filter { $0.lastRead != nil && !hiddenHistory.contains($0.id) }
            .sorted { ($0.lastRead ?? .distantPast) > ($1.lastRead ?? .distantPast) }
    }

    func books(in collection: BookCollection, matching query: String) -> [Book] {
        let query = query.trimmed
        return books.filter { book in
            let included: Bool
            switch collection {
            case .all: included = true
            case .classics: included = book.classicID != nil
            case .personal: included = book.classicID == nil
            }
            return included && (query.isEmpty || book.title.localizedCaseInsensitiveContains(query) ||
                                book.author.localizedCaseInsensitiveContains(query))
        }.sorted { ($0.lastRead ?? .distantPast) > ($1.lastRead ?? .distantPast) }
    }

    mutating func remember(_ book: Book, opened: Bool = false) {
        let existing = books.firstIndex { $0.id == book.id }
        guard !book.transient, existing != nil || book.canRemember else { return }
        var book = book
        book.lastRead = Date()
        if let existing { books[existing] = book }
        else { books.append(book) }
        if opened { hiddenHistory.remove(book.id) }
        currentID = book.id
    }

    mutating func remove(_ id: String) {
        guard books.contains(where: { $0.id == id && $0.classicID == nil }) else { return }
        books.removeAll { $0.id == id }
        hiddenHistory.remove(id)
        if currentID == id { currentID = nil }
    }
}

struct StateStore: Sendable {
    let directory: URL
    init(directory: URL? = nil) throws {
        if let directory { self.directory = directory }
        else {
            self.directory = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                         appropriateFor: nil, create: true).appendingPathComponent("Parolu", isDirectory: true)
        }
        try FileManager.default.createDirectory(at: self.directory, withIntermediateDirectories: true)
    }

    func read<T: Decodable>(_ name: String, as type: T.Type, matching: (T) -> Bool = { _ in true }) throws -> T? {
        let path = directory.appendingPathComponent(name)
        var exists = false
        var readable = false
        for candidate in [path, path.appendingPathExtension("bak")] where FileManager.default.fileExists(atPath: candidate.path) {
            exists = true
            if let bytes = try? Data(contentsOf: candidate), let decoded = try? JSONDecoder().decode(type, from: bytes) {
                if matching(decoded) { return decoded }
                readable = true
            }
        }
        if exists && !readable {
            throw ParoluError("La konservitaj datumoj estas difektitaj: \(name).")
        }
        return nil
    }

    func write<T: Codable>(_ value: T, to name: String, updatingBackup: ((T) -> T?)? = nil) throws {
        let path = directory.appendingPathComponent(name)
        let encoder = JSONEncoder()
        let updated = try encoder.encode(value)
        if FileManager.default.fileExists(atPath: path.path) {
            let previous = try Data(contentsOf: path)
            // Preserve a healthy existing backup when replacing an unreadable primary.
            if let decoded = try? JSONDecoder().decode(T.self, from: previous) {
                let backup: Data
                if let refreshed = updatingBackup?(decoded) { backup = try encoder.encode(refreshed) }
                else { backup = previous }
                try backup.write(to: path.appendingPathExtension("bak"), options: .atomic)
            }
        }
        try updated.write(to: path, options: .atomic)
    }
}

struct ReadingPositions: Codable {
    struct Entry: Codable {
        let position: Int
        let lastRead: Date
    }

    let generation: UUID
    let entries: [String: Entry]

    init(_ library: LibraryState, generation: UUID) {
        self.generation = generation
        var entries = [String: Entry]()
        for book in library.books {
            if let lastRead = book.lastRead {
                entries[book.id] = Entry(position: book.position, lastRead: lastRead)
            }
        }
        self.entries = entries
    }

    func restore(in library: inout LibraryState) {
        // A checkpoint is valid only for the library snapshot it was written against.
        guard generation == library.positionGeneration else { return }
        for index in library.books.indices {
            guard let entry = entries[library.books[index].id] else { continue }
            library.books[index].position = entry.position
            library.books[index].lastRead = entry.lastRead
        }
    }
}

final class LibraryWriter: @unchecked Sendable {
    private let store: StateStore
    private let queue = DispatchQueue(label: "Parolu.LibraryWriter", qos: .utility)
    // The generation and counters are accessed only on queue.
    private var generation: UUID?
    private var savedLibrary = 0
    private var savedPositions = 0

    init(store: StateStore, generation: UUID?) {
        self.store = store
        self.generation = generation
    }

    func save(_ library: LibraryState, changes: Int, positions: Int) async throws {
        try await withCheckedThrowingContinuation { (completion: CheckedContinuation<Void, Error>) in
            queue.async {
                completion.resume(with: Result { try self.write(library, changes: changes, positions: positions) })
            }
        }
    }

    func finish(_ library: LibraryState, changes: Int, positions: Int) throws {
        try queue.sync { try write(library, changes: changes, positions: positions) }
    }

    private func write(_ library: LibraryState, changes: Int, positions: Int) throws {
        if changes > savedLibrary || (generation == nil && positions > savedPositions) {
            var snapshot = library
            let nextGeneration = UUID()
            snapshot.positionGeneration = nextGeneration
            try store.write(snapshot, to: "library.json") { previous in
                let previousGeneration = previous.positionGeneration
                guard let checkpoint = try? self.store.read("reading-positions.json", as: ReadingPositions.self,
                                                             matching: { $0.generation == previousGeneration }) else { return nil }
                var backup = previous
                checkpoint.restore(in: &backup)
                return backup
            }
            generation = nextGeneration
            savedLibrary = changes
            savedPositions = positions
        } else if positions > savedPositions, let generation {
            try store.write(ReadingPositions(library, generation: generation), to: "reading-positions.json")
            savedPositions = positions
        }
    }
}

enum Classics {
    struct Entry: Decodable, Identifiable {
        let id: String
        let file: String
        let title: String
        let author: String
        let description: String
        let cover: String?

        enum CodingKeys: String, CodingKey {
            case id = "Id", file = "File", title = "Title", author = "Author", description = "Description", cover = "Cover"
        }

        func book() async throws -> Book {
            guard let file = Bundle.main.url(forResource: file, withExtension: nil, subdirectory: "Books") else {
                throw ParoluError("Mankas la klasika verko “\(title)”.")
            }
            var book = try await DocumentImporter.read(file)
            book.id = "classic:" + id
            book.classicID = id
            book.title = title
            book.author = author
            book.description = description
            if book.cover == nil, let cover, let url = Bundle.main.url(forResource: cover, withExtension: nil, subdirectory: "Books") {
                book.cover = try Data(contentsOf: url)
            }
            return book
        }
    }

    static func catalog() throws -> [Entry] {
        guard let file = Bundle.main.url(forResource: "catalog", withExtension: "json", subdirectory: "Books") else {
            throw ParoluError("Mankas la katalogo de klasikaj verkoj.")
        }
        return try JSONDecoder().decode([Entry].self, from: Data(contentsOf: file))
    }
}
