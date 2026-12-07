import SwiftUI
#if os(macOS)
import AppKit
#else
import UIKit
#endif

struct ReaderScreen: View {
    @ObservedObject var model: AppModel
    @ObservedObject var playback: Playback
    @Binding var showSearch: Bool
    var open: () -> Void
    var audio: () -> Void
    @State private var showContents = false
    @State private var showPage = false
    @State private var page = ""
    @State private var dragProgress: Double?

    var body: some View {
        VStack(spacing: 12) {
            header
            if showSearch {
                HStack {
                    TextField("Trovi en la dokumento", text: $model.search).textFieldStyle(.roundedBorder)
                        .onSubmit(model.find)
                    Button("Trovi sekvan", action: model.find)
                    Button("Fermi") { showSearch = false }
                }.padding(.horizontal)
            }
            if playback.fileTitle == nil {
                ReaderText(model: model, highlight: playback.range)
                    .background(Palette.card, in: RoundedRectangle(cornerRadius: 16))
                    .clipShape(RoundedRectangle(cornerRadius: 16))
                    .padding(.horizontal)
                    .accessibilityIdentifier("reader-text")
            } else {
                VStack(spacing: 16) {
                    Image("audio-file").resizable().scaledToFit().frame(width: 84).accessibilityHidden(true)
                    Text(playback.fileTitle ?? "").font(.title2.weight(.semibold))
                    Slider(value: Binding(get: { min(playback.elapsed, playback.duration) }, set: playback.seek),
                           in: 0...max(1, playback.duration))
                        .accessibilityLabel("Pozicio en la sondosiero")
                    HStack { Text(time(playback.elapsed)); Spacer(); Text(time(playback.duration)) }
                        .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }.padding(24).frame(maxHeight: .infinity)
                    .background(Palette.card, in: RoundedRectangle(cornerRadius: 16))
                    .padding(.horizontal)
            }
            transport
        }
        .padding(.vertical, 12)
        .sheet(isPresented: $showContents) {
            NavigationStack {
                List(flatten(model.book.navigation)) { entry in
                    Button {
                        guard model.map.starts.indices.contains(entry.chapter) else { return }
                        model.playback.stop()
                        model.move(to: model.map.starts[entry.chapter] + entry.offset)
                        showContents = false
                    } label: { Text(entry.title).padding(.leading, CGFloat(entry.depth) * 14) }
                }
                .navigationTitle("Enhavtabelo")
                .toolbar { Button("Fermi") { showContents = false } }
                .frame(minWidth: 280, idealWidth: 480, minHeight: 340)
            }
        }
        .alert("Iri al paĝo", isPresented: $showPage) {
            TextField("Paĝnumero", text: $page)
            Button("Iri") {
                if let number = Int(page), let index = model.map.pages[number] {
                    model.playback.stop()
                    model.move(to: model.map.sentences[index].range.location)
                } else {
                    model.error = "Neniu legebla teksto sur tiu paĝo."
                }
            }
            Button("Nuligi", role: .cancel) {}
        } message: { Text("Paĝoj 1–\(model.book.pdfPageCount ?? 0)") }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 12) {
                BookCover(data: model.book.cover, key: model.book.id, width: 42, height: 55)
                VStack(alignment: .leading, spacing: 4) {
                    Text(playback.fileTitle ?? model.book.title).font(.system(.title2, design: .serif).weight(.semibold))
                        .lineLimit(2).accessibilityAddTraits(.isHeader).accessibilityIdentifier("reader-book-title")
                    Text(model.book.author.nonEmpty ?? (model.book.canEdit ? "Mia teksto" : model.book.format.uppercased()))
                        .foregroundStyle(.secondary).font(.subheadline)
                }
                Spacer(minLength: 0)
                Menu("Dokumento") {
                    Button("Nova teksto") { model.activate(.personal()) }
                    Button("Malfermi dokumenton…", action: open)
                    Button("Malfermi sondosierojn…", action: audio)
                    Button("Trovi en dokumento") { showSearch.toggle() }
                    Button("Enhavtabelo") { showContents = true }.disabled(model.book.chapters.isEmpty)
                    if model.book.pdfPageCount != nil { Button("Iri al paĝo…") { showPage = true } }
                    Button("Aldoni legosignon", action: model.bookmark).disabled(!model.book.canRemember)
                    Button("Krei sonlibron") { model.show(.export) }.disabled(!model.book.canRemember)
                    if playback.fileTitle != nil { Button("Reveni al la teksto") { playback.documentMode() } }
                }
            }
            ViewThatFits(in: .horizontal) {
                HStack {
                    icon("new-document", "Nova", "New document") { model.activate(.personal()) }
                    icon("open-document", "Malfermi", "Open document", open)
                    icon("audio-file", "Sondosieroj", "Open audio files", audio)
                    icon("search", "Trovi", "Find in document") { showSearch.toggle() }
                }
                HStack(spacing: 8) {
                    icon("new-document", "", "New document") { model.activate(.personal()) }
                    icon("open-document", "", "Open document", open)
                    icon("audio-file", "", "Open audio files", audio)
                    icon("search", "", "Find in document") { showSearch.toggle() }
                }
            }
        }
        .padding(.horizontal)
    }

    private var transport: some View {
        VStack(spacing: 8) {
            Canvas { context, size in
                let samples = playback.waveform
                if samples.isEmpty {
                    var path = Path()
                    path.move(to: CGPoint(x: 0, y: size.height / 2))
                    path.addLine(to: CGPoint(x: size.width, y: size.height / 2))
                    context.stroke(path, with: .color(Palette.green.opacity(0.35)), lineWidth: 1)
                } else {
                    let step = size.width / Double(samples.count)
                    for (index, sample) in samples.enumerated() {
                        let height = max(1, sample * size.height)
                        let rect = CGRect(x: Double(index) * step, y: (size.height - height) / 2, width: max(1, step - 1), height: height)
                        context.fill(Path(roundedRect: rect, cornerRadius: 2), with: .color(Palette.green))
                    }
                }
            }.frame(height: 32).accessibilityHidden(true)
            if playback.fileTitle == nil, !model.map.text.isEmpty {
                HStack {
                    Slider(value: Binding(get: { dragProgress ?? readingProgress }, set: { fraction in
                        if dragProgress == nil { seekDocument(fraction) }
                        else { dragProgress = fraction }
                    }), in: 0...1, onEditingChanged: { editing in
                        if editing { dragProgress = readingProgress }
                        else if let fraction = dragProgress {
                            dragProgress = nil
                            seekDocument(fraction)
                        }
                    }).accessibilityLabel("Pozicio en la dokumento")
                    Text((dragProgress ?? readingProgress).formatted(.percent.precision(.fractionLength(0))))
                        .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 7) {
                    playbackButtons
                    repeatButton
                    Spacer(minLength: 0)
                    stepPicker
                }
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 7) {
                        playbackButtons
                        Spacer(minLength: 0)
                        stepPicker
                    }
                    repeatButton
                }
            }
        }
        .padding(10)
        .background(Palette.card, in: RoundedRectangle(cornerRadius: 13))
        .padding(.horizontal)
    }

    private var playbackButtons: some View {
        HStack(spacing: 7) {
            icon("back", "", playback.fileTitle == nil ? "Previous reading position" : "Seek backward") { model.jump(-1) }
            let active = playback.status == .playing || playback.status == .preparing
            IconAction(icon: active ? "pause" : "play", title: active ? "Paŭzi" : "Ludi",
                       english: active ? "Pause playback" : playback.status == .paused ? "Resume playback" : "Start playback",
                       showHelp: model.preferences.showTooltips, emphasized: true, action: model.play)
                .disabled(playback.fileTitle == nil && mapEmpty)
            icon("stop", "", "Stop playback", model.stopReading)
            icon("forward", "", playback.fileTitle == nil ? "Next reading position" : "Seek forward") { model.jump(1) }
        }
    }

    private var repeatButton: some View {
        Button(action: model.repeatReading) {
            Text(playback.fileTitle == nil ? "Ripeti frazon" : "Al la komenco de la sondosiero")
                #if os(iOS)
                .frame(minHeight: 44)
                #endif
        }
        .disabled(playback.fileTitle == nil && model.map.sentences.isEmpty)
    }

    @ViewBuilder
    private var stepPicker: some View {
        if playback.fileTitle == nil {
            Picker("Paŝo", selection: $model.preferences.step) {
                ForEach(ReadingStep.allCases) { Text($0.label).tag($0) }
            }.labelsHidden().fixedSize()
        } else {
            Picker("Paŝo", selection: $playback.fileStep) {
                ForEach([15, 30, 60], id: \.self) { Text("\($0) s").tag($0) }
            }.labelsHidden().fixedSize()
        }
    }

    private var readingProgress: Double {
        Double(model.book.position) / Double(max(1, model.map.text.utf16.count))
    }

    private func seekDocument(_ fraction: Double) {
        let active = playback.status == .playing || playback.status == .preparing
        let offset = Int(fraction * Double(model.map.text.utf16.count))
        let start = model.map.index(at: offset).map { model.map.sentences[$0].range.location } ?? offset
        playback.stop()
        model.move(to: start)
        if active { model.play() }
    }

    private var mapEmpty: Bool { model.map.text.trimmed.isEmpty }
    private func icon(_ image: String, _ title: String, _ english: String, _ action: @escaping () -> Void) -> some View {
        IconAction(icon: image, title: title, english: english, showHelp: model.preferences.showTooltips, action: action)
    }
    private func time(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "0:00" }
        let seconds = Int(seconds)
        return String(format: "%d:%02d", seconds / 60, seconds % 60)
    }

    private struct Row: Identifiable {
        let id = UUID()
        let title: String
        let chapter: Int
        let offset: Int
        let depth: Int
    }
    private func flatten(_ entries: [ContentsEntry], depth: Int = 0) -> [Row] {
        entries.flatMap { [Row(title: $0.title, chapter: $0.chapter, offset: $0.offset, depth: depth)] + flatten($0.children, depth: depth + 1) }
    }
}

struct BookCover: View {
    let data: Data?
    let key: String
    let width: CGFloat
    let height: CGFloat

    var body: some View {
        Group {
            if let data, let image = load(data) { image.resizable().scaledToFill() }
            else {
                let index = key.utf8.reduce(0) { ($0 * 31 + Int($1)) % 10 } + 1
                Image(String(format: "cover-%02d", index)).resizable().scaledToFill()
            }
        }
        .frame(width: width, height: height)
        .clipShape(RoundedRectangle(cornerRadius: 5))
        .accessibilityHidden(true)
    }

    private func load(_ data: Data) -> Image? {
        #if os(macOS)
        NSImage(data: data).map(Image.init(nsImage:))
        #else
        UIImage(data: data).map(Image.init(uiImage:))
        #endif
    }
}
