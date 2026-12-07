import SwiftUI
#if os(macOS)
import AppKit
#else
import UIKit
#endif

struct LibraryScreen: View {
    @ObservedObject var model: AppModel
    let screen: AppModel.Screen
    let open: () -> Void
    @State private var query = ""
    @State private var collection = LibraryState.BookCollection.all
    @State private var editing: Book?
    @State private var pendingRemoval: Book?
    @State private var name = ""

    private var books: [Book] {
        if screen == .history { return model.library.history.filter { matches($0.title, $0.author) } }
        return model.library.books(in: collection, matching: query)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                TextField("Serĉi laŭ titolo aŭ aŭtoro", text: $query).textFieldStyle(.roundedBorder)
                if screen == .library { Button("Importi…", action: open) }
            }
            if screen == .library {
                Picker("Kolekto", selection: $collection) {
                    ForEach(LibraryState.BookCollection.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }.pickerStyle(.menu).accessibilityIdentifier("library-collection")
            }
            if screen == .classics {
                ScrollView {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 235), spacing: 16)], spacing: 16) {
                        ForEach(model.classics.filter { matches($0.title, $0.author) }) { entry in
                            let stored = model.library.books.first { $0.classicID == entry.id }
                            Button { model.openClassic(entry) } label: {
                                card(title: entry.title, author: entry.author, detail: entry.description, cover: stored?.cover ?? classicCover(entry), key: entry.id)
                            }.buttonStyle(.plain).accessibilityIdentifier("classic-\(entry.id)")
                        }
                    }
                }
            } else if screen == .bookmarks {
                let saved = model.library.books.filter { !$0.bookmarks.isEmpty && matches($0.title, $0.author) }
                if saved.isEmpty {
                    ContentUnavailableView("Neniuj legosignoj", systemImage: "bookmark")
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 12) {
                            ForEach(saved) { book in
                                Text(book.title).font(.headline).accessibilityAddTraits(.isHeader)
                                ForEach(book.bookmarks) { bookmark in
                                    HStack {
                                        Button(bookmark.label) { model.activate(book); model.move(to: bookmark.position) }
                                            .buttonStyle(.plain)
                                            .frame(maxWidth: .infinity, alignment: .leading)
                                        Button("Forigi", role: .destructive) { model.removeBookmark(bookmark, from: book) }
                                    }.padding(10).background(Palette.card, in: RoundedRectangle(cornerRadius: 10))
                                }
                            }
                        }
                    }
                }
            } else if books.isEmpty {
                ContentUnavailableView(screen == .history ? "Neniu leghistorio" : "Neniuj dokumentoj", systemImage: "books.vertical")
            } else {
                ScrollView {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 235), spacing: 16)], spacing: 16) {
                        ForEach(books) { item in
                            VStack(alignment: .leading, spacing: 0) {
                                Button { model.activate(item) } label: {
                                    let length = item.chapters.reduce(0) { $0 + $1.text.utf16.count + 2 }
                                    card(title: item.title, author: item.author, detail: "\(min(100, item.position * 100 / max(1, length))) % · \(item.format.uppercased())", cover: item.cover, key: item.id)
                                }.buttonStyle(.plain)
                                HStack {
                                    Spacer()
                                    Menu("Agoj") {
                                        if screen == .history {
                                            Button("Kaŝi el historio") { model.hideHistory(item) }
                                        }
                                        if item.classicID == nil {
                                            Button("Alinomi…") { editing = item; name = item.title }
                                            Button("Forigi el biblioteko…", role: .destructive) { pendingRemoval = item }
                                                .disabled(model.exporting)
                                        }
                                    }.fixedSize()
                                }.padding([.horizontal, .bottom], 12)
                            }.background(Palette.card, in: RoundedRectangle(cornerRadius: 14))
                        }
                    }
                }
            }
        }
        .padding(16)
        .alert("Alinomi dokumenton", isPresented: Binding(get: { editing != nil }, set: { if !$0 { editing = nil } })) {
            TextField("Titolo", text: $name)
            Button("Konservi") { if let editing { model.rename(editing, to: name) } }
            Button("Nuligi", role: .cancel) {}
        }
        .alert("Forigi el biblioteko?", isPresented: Binding(get: { pendingRemoval != nil }, set: { if !$0 { pendingRemoval = nil } })) {
            Button("Forigi", role: .destructive) { if let pendingRemoval { model.remove(pendingRemoval) } }
            Button("Nuligi", role: .cancel) {}
        } message: { Text("Ankaŭ foriĝos la leghistorio kaj legosignoj de la dokumento.") }
        .onChange(of: screen) { _, _ in query = "" }
    }

    private func matches(_ title: String, _ author: String) -> Bool {
        query.trimmed.isEmpty || title.localizedCaseInsensitiveContains(query) || author.localizedCaseInsensitiveContains(query)
    }

    private func classicCover(_ entry: Classics.Entry) -> Data? {
        guard let name = entry.cover, let path = Bundle.main.url(forResource: name, withExtension: nil, subdirectory: "Books") else { return nil }
        return try? Data(contentsOf: path)
    }

    private func card(title: String, author: String, detail: String, cover: Data?, key: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            BookCover(data: cover, key: key, width: 63, height: 88)
            VStack(alignment: .leading, spacing: 5) {
                Text(title).font(.system(.headline, design: .serif)).lineLimit(3)
                if !author.isEmpty { Text(author).font(.subheadline).foregroundStyle(.secondary) }
                Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(4)
            }
            Spacer(minLength: 0)
        }
        .padding(12)
        .frame(maxWidth: .infinity, minHeight: 112, alignment: .leading)
        .background(Palette.card, in: RoundedRectangle(cornerRadius: 14))
        .contentShape(Rectangle())
    }
}
