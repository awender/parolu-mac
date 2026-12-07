import SwiftUI
import UniformTypeIdentifiers

struct ExportScreen: View {
    @ObservedObject var model: AppModel
    @State private var ordered = [Int]()
    @State private var selected = Set<Int>()
    @State private var encoding = ExportRequest.Encoding.mp3
    @State private var separate = true
    @State private var name = ""
    @State private var underscore = false
    @State private var pause = 1000
    @State private var destination: URL?
    @State private var bookmark: Data?

    var body: some View {
        if model.book.chapters.isEmpty || !model.book.canRemember {
            ContentUnavailableView("Malfermu dokumenton", systemImage: "book.closed",
                                   description: Text("Elektu la dokumenton aŭ verkon por la sonlibro."))
        } else {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    HStack(alignment: .top, spacing: 14) {
                        BookCover(data: model.book.cover, key: model.book.id, width: 58, height: 77)
                        VStack(alignment: .leading) {
                            Text(model.book.title).font(.system(.title2, design: .serif).weight(.semibold))
                            Text(model.book.author).foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 0)
                    }.padding(16).background(Palette.card, in: RoundedRectangle(cornerRadius: 14))
                    chapterEditor
                    options
                    if let status = model.exportStatus {
                        ProgressView(value: status.fraction) {
                            Text(status.reused ? "\(status.chapter) · Reuzita" : status.chapter)
                        } currentValueLabel: {
                            let percent = Int((status.fraction * 100).rounded(.down))
                            if let remaining = status.remaining, model.exporting {
                                Text("\(percent) % · Restas ĉirkaŭ \(Int(remaining.rounded())) s")
                            } else {
                                Text("\(percent) %")
                            }
                        }
                    }
                    if let result = model.exported {
                        Button("Ludi la kreitajn sondosierojn", action: model.playExported)
                        ExportFileLinks(result: result).id(result.files)
                    }
                    if model.exporting {
                        Button("Nuligi generadon", role: .cancel, action: model.cancelExport)
                    } else {
                        IconAction(icon: "export", title: "Generi sonlibron", english: "Generate audiobook",
                                   showHelp: model.preferences.showTooltips, emphasized: true, alwaysShowsTitle: true, action: generate)
                            .disabled(selected.isEmpty || model.importing)
                    }
                }.frame(maxWidth: 850).padding(16)
            }
            .fileImporter(isPresented: $model.choosingExportDestination, allowedContentTypes: [.folder]) { result in
                model.choosingExportDestination = false
                do {
                    let url = try result.get()
                    let scoped = url.startAccessingSecurityScopedResource()
                    defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                    #if os(macOS)
                    let data = try url.bookmarkData(options: [.withSecurityScope], includingResourceValuesForKeys: nil, relativeTo: nil)
                    #else
                    let data = try url.bookmarkData(options: [.minimalBookmark], includingResourceValuesForKeys: nil, relativeTo: nil)
                    #endif
                    bookmark = data
                    destination = url
                } catch { model.report(error) }
            }
            .onAppear(perform: restore)
        }
    }

    private var chapterEditor: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Ĉapitroj").font(.headline).accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier("export-chapters-title")
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Button("Elekti ĉiujn") { selected = Set(ordered) }
                    Button("Malelekti ĉiujn") { selected.removeAll() }
                }.buttonStyle(.borderless)
                ForEach(ordered, id: \.self) { index in
                    HStack(spacing: 12) {
                        Toggle(model.book.chapters[index].title, isOn: Binding(
                            get: { selected.contains(index) },
                            set: { if $0 { selected.insert(index) } else { selected.remove(index) } }
                        ))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        Menu {
                            Button("Movi supren") { move(index, by: -1) }.disabled(index == ordered.first)
                            Button("Movi malsupren") { move(index, by: 1) }.disabled(index == ordered.last)
                        } label: {
                            #if os(iOS)
                            Text("Ordo").frame(minWidth: 44, minHeight: 44)
                            #else
                            Text("Ordo")
                            #endif
                        }
                        .fixedSize()
                    }.padding(.vertical, 3)
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(12)
        .background(Palette.card, in: RoundedRectangle(cornerRadius: 12))
        .disabled(model.exporting)
    }

    private var options: some View {
        GroupBox("Eligo") {
            VStack(alignment: .leading, spacing: 10) {
                TextField("Dosiernomo", text: $name).textFieldStyle(.roundedBorder)
                Picker("Formo", selection: $encoding) {
                    ForEach(ExportRequest.Encoding.allCases, id: \.self) { Text($0.rawValue.uppercased()).tag($0) }
                }.pickerStyle(.segmented)
                Toggle("Aparta dosiero por ĉiu ĉapitro", isOn: $separate)
                if separate { Toggle("Substreko en ĉapitrodosiernomoj", isOn: $underscore) }
                else {
                    Stepper("Ĉapitra paŭzo · \(pause) ms", value: $pause, in: 0...5000, step: 250)
                }
                Stepper("Paralelaj taskoj · \(model.preferences.parallelJobs)", value: $model.preferences.parallelJobs, in: 1...Preferences.maximumJobs)
                Button(destination.map { "Dosierujo · \($0.lastPathComponent)" } ?? "Elekti eligan dosierujon…") {
                    model.choosingExportDestination = true
                }
            }
            .padding(.vertical, 6)
        }.disabled(model.exporting)
    }

    private func move(_ index: Int, by direction: Int) {
        guard let from = ordered.firstIndex(of: index), ordered.indices.contains(from + direction) else { return }
        ordered.swapAt(from, from + direction)
    }

    private func restore() {
        guard ordered.isEmpty else { return }
        ordered = Array(model.book.chapters.indices)
        selected = Set(ordered)
        name = model.book.title
        guard let previous = model.restoredExport else { return }
        if previous.matchesChapters(of: model.book) {
            var prior = Set<Int>()
            let restored = previous.chapters.filter { ordered.contains($0) && prior.insert($0).inserted }
            ordered = restored + ordered.filter { !prior.contains($0) }
            selected = prior
        }
        encoding = previous.format
        separate = previous.separate
        name = previous.name
        underscore = previous.underscore
        pause = previous.chapterPause
        if let location = previous.location {
            var stale = false
            #if os(macOS)
            let options: URL.BookmarkResolutionOptions = [.withSecurityScope, .withoutUI]
            #else
            let options: URL.BookmarkResolutionOptions = [.withoutUI]
            #endif
            destination = try? URL(resolvingBookmarkData: location, options: options, relativeTo: nil, bookmarkDataIsStale: &stale)
            if !stale { bookmark = location }
        }
    }

    private func generate() {
        guard let destination else { model.choosingExportDestination = true; return }
        let request = ExportRequest(book: model.book, chapters: ordered.filter { selected.contains($0) },
                                    speech: model.preferences.speech, format: encoding, separate: separate, chapterPause: pause,
                                    name: name, underscore: underscore, workers: model.preferences.parallelJobs, location: bookmark)
        model.startExport(request, to: destination)
    }
}

private struct ExportFileLinks: View {
    let result: AppModel.ExportResult
    @State private var scoped = false

    var body: some View {
        VStack(alignment: .leading) {
            ForEach(result.files, id: \.self) { file in
                ShareLink(item: file) { Text(file.lastPathComponent).lineLimit(1) }
            }
        }
        .onAppear { if !scoped { scoped = result.directory.startAccessingSecurityScopedResource() } }
        .onDisappear {
            if scoped {
                result.directory.stopAccessingSecurityScopedResource()
                scoped = false
            }
        }
    }
}
