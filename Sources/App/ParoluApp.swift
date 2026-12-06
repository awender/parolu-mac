import SwiftUI
import UniformTypeIdentifiers
#if os(macOS)
import AppKit
#endif

@main
struct ParoluApp: App {
    @StateObject private var model = AppModel()
    @Environment(\.scenePhase) private var phase
    #if os(macOS)
    @StateObject private var shortcut = ReadingShortcut()
    #endif

    var body: some Scene {
        WindowGroup { root }
            .commands { ParoluCommands(model: model) }
            #if os(macOS)
            .defaultSize(width: 1140, height: 760)
            #endif
    }

    private var root: some View {
        let workspace = Workspace(model: model)
            .task { model.start() }
            .onChange(of: phase) { _, value in
                if value != .active { model.flush() }
            }
        #if os(macOS)
        return workspace
            .onChange(of: model.preferences.hotkey, initial: true) { _, _ in shortcut.configure(model) }
            .onChange(of: model.preferences.hotkeyEnabled) { _, _ in shortcut.configure(model) }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in
                model.flush()
                model.playback.stop()
            }
            .frame(minWidth: 700, minHeight: 470)
        #else
        return workspace
        #endif
    }
}

private struct ParoluCommands: Commands {
    @ObservedObject var model: AppModel
    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button("Nova teksto") { model.activate(.personal()) }.keyboardShortcut("n")
            Button("Malfermi dokumenton…") {
                NotificationCenter.default.post(name: .openDocument, object: nil)
            }.keyboardShortcut("o")
        }
        CommandMenu("Legado") {
            Button("Ludi aŭ paŭzi") { model.play() }.keyboardShortcut(.space, modifiers: .command)
            Button("Aldoni legosignon") { model.bookmark() }.keyboardShortcut("d")
            Button("Trovi en dokumento") {
                NotificationCenter.default.post(name: .findDocument, object: nil)
            }.keyboardShortcut("f")
        }
    }
}

extension Notification.Name {
    static let openDocument = Notification.Name("Parolu.OpenDocument")
    static let findDocument = Notification.Name("Parolu.FindDocument")
}

private struct Workspace: View {
    @ObservedObject var model: AppModel
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var sizeClass
    #endif
    @State private var visibility = NavigationSplitViewVisibility.all
    @State private var compactColumn = NavigationSplitViewColumn.detail
    @State private var picker: PickerKind?
    @State private var importing = false
    @State private var showSearch = false

    enum PickerKind { case document, audio }

    private var kinds: [UTType] {
        switch picker {
        case .audio: return [.audio]
        case .document, .none: return DocumentImporter.extensions.compactMap { UTType(filenameExtension: $0) }
        }
    }

    private var hasError: Binding<Bool> {
        Binding(get: { model.error != nil }, set: { if !$0 { model.error = nil } })
    }

    var body: some View {
        navigation
            .fileImporter(isPresented: $importing, allowedContentTypes: kinds, allowsMultipleSelection: true, onCompletion: imported)
            .alert("Parolu!", isPresented: hasError) {
                Button("Bone") { model.error = nil }
            } message: { Text(model.error ?? "") }
            .overlay(alignment: .bottom) { importProgress }
            .onReceive(NotificationCenter.default.publisher(for: .openDocument)) { _ in open(.document) }
            .onReceive(NotificationCenter.default.publisher(for: .findDocument)) { _ in
                model.screen = .reader
                showSearch = true
            }
    }

    private var navigation: some View {
        #if os(iOS)
        NavigationSplitView(preferredCompactColumn: $compactColumn) {
            sidebar
        } detail: {
            detail
        }
        .navigationSplitViewStyle(.balanced)
        .tint(Palette.green)
        #else
        NavigationSplitView(columnVisibility: $visibility) { sidebar } detail: { detail }
            .navigationSplitViewStyle(.balanced)
            .tint(Palette.green)
        #endif
    }

    private var sidebar: some View {
        List {
            ForEach(AppModel.Screen.allCases) { screen in
                sidebarRow(screen)
            }
        }
        .navigationTitle("Parolu!")
        .navigationSplitViewColumnWidth(min: 168, ideal: 218, max: 300)
    }

    private func sidebarRow(_ screen: AppModel.Screen) -> some View {
        let selected = model.screen == screen
        return Button {
            model.screen = screen
            compactColumn = .detail
        } label: {
            HStack(spacing: 12) {
                if let artwork = screen.artwork {
                    Image(artwork).resizable().scaledToFit().frame(width: 48, height: 42).accessibilityHidden(true)
                }
                Text(screen.rawValue).font(.system(.body, design: .rounded).weight(.semibold))
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 3)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .listRowBackground(selected ? Palette.gold.opacity(0.17) : Color.clear)
        .accessibilityIdentifier("screen-\(String(describing: screen))")
    }

    private var detail: some View {
        ZStack {
            Palette.surface.ignoresSafeArea()
            destination
        }
        .navigationTitle(model.screen.rawValue)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if sizeClass == .compact {
                ToolbarItem(placement: .topBarTrailing) {
                    Menu("Menuo") {
                        ForEach(AppModel.Screen.allCases) { screen in Button(screen.rawValue) { model.screen = screen } }
                    }.accessibilityIdentifier("screen-menu")
                }
            }
        }
        #endif
    }

    @ViewBuilder
    private var destination: some View {
        switch model.screen {
        case .reader:
            ReaderScreen(model: model, playback: model.playback, showSearch: $showSearch,
                         open: { open(.document) }, audio: { open(.audio) })
        case .library, .classics, .history, .bookmarks:
            LibraryScreen(model: model, screen: model.screen, open: { open(.document) })
        case .export: ExportScreen(model: model).id(model.book.id)
        case .settings: PreferencesScreen(model: model)
        case .help: InformationScreen(about: false)
        case .about: InformationScreen(about: true)
        }
    }

    @ViewBuilder
    private var importProgress: some View {
        if let status = model.importStatus {
            HStack {
                ProgressView().controlSize(.small)
                Text(status)
                Button("Nuligi") { model.cancelImport() }
            }.padding(12).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12)).padding()
        }
    }

    private func imported(_ result: Result<[URL], Error>) {
        do {
            let urls = try result.get()
            if picker == .audio {
                model.playback.openAudio(urls)
                model.screen = .reader
            } else {
                model.openDocuments(urls)
            }
        } catch { model.report(error) }
    }

    private func open(_ kind: PickerKind) {
        picker = kind
        importing = true
    }
}

enum Palette {
    static let green = Color(red: 0.21, green: 0.47, blue: 0.36)
    static let gold = Color(red: 0.80, green: 0.64, blue: 0.35)
    #if os(macOS)
    static let surface = Color(nsColor: .windowBackgroundColor)
    static let card = Color(nsColor: .textBackgroundColor)
    #else
    static let surface = Color(uiColor: .systemGroupedBackground)
    static let card = Color(uiColor: .secondarySystemGroupedBackground)
    #endif
}

struct IconAction: View {
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var sizeClass
    #endif
    let icon: String
    let title: String
    let english: String
    let showHelp: Bool
    var emphasized = false
    var action: () -> Void

    private var accessibilityName: AttributedString {
        var text = AttributedString(english)
        text.accessibilitySpeechLanguage = "en"
        return text
    }

    var body: some View {
        #if os(macOS)
        control.help(showHelp ? english : "")
        #else
        if showHelp { control.contextMenu { Text(english) } }
        else { control }
        #endif
    }

    private var showsTitle: Bool {
        #if os(iOS)
        !title.isEmpty && sizeClass != .compact
        #else
        !title.isEmpty
        #endif
    }

    private var control: some View {
        let color = emphasized ? Palette.gold.opacity(0.24) : Palette.green.opacity(0.09)
        return Button(action: action) {
            HStack(spacing: 6) {
                Image(icon).resizable().scaledToFit().frame(width: 27, height: 27).accessibilityHidden(true)
                if showsTitle { Text(title).font(.callout.weight(.medium)) }
            }
            .padding(.horizontal, 7)
            .frame(minWidth: 44, minHeight: 44)
            .background(color, in: RoundedRectangle(cornerRadius: 9))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(accessibilityName))
    }
}
