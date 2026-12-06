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
        WindowGroup {
            Workspace(model: model)
                .task {
                    model.start()
                    #if os(macOS)
                    shortcut.configure(model)
                    #endif
                }
                .onChange(of: phase) { _, value in if value != .active { model.flush() } }
                #if os(macOS)
                .onChange(of: model.preferences.hotkey) { _, _ in shortcut.configure(model) }
                .onChange(of: model.preferences.hotkeyEnabled) { _, _ in shortcut.configure(model) }
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in
                    model.flush()
                    model.playback.stop()
                }
                .frame(minWidth: 700, minHeight: 470)
                #endif
        }
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("Nova teksto") { model.activate(.personal()) }.keyboardShortcut("n")
                Button("Malfermi dokumenton…") {
                    NotificationCenter.default.post(name: .openDocument, object: nil)
                }.keyboardShortcut("o")
            }
            CommandMenu("Legado") {
                Button("Ludi aŭ paŭzi") { model.play() }.keyboardShortcut(" ", modifiers: .command)
                Button("Aldoni legosignon") { model.bookmark() }.keyboardShortcut("d")
                Button("Trovi en dokumento") {
                    NotificationCenter.default.post(name: .findDocument, object: nil)
                }.keyboardShortcut("f")
            }
        }
        #if os(macOS)
        .defaultSize(width: 1140, height: 760)
        #endif
    }
}

extension Notification.Name {
    static let openDocument = Notification.Name("Parolu.OpenDocument")
    static let findDocument = Notification.Name("Parolu.FindDocument")
}

private struct Workspace: View {
    @ObservedObject var model: AppModel
    @Environment(\.horizontalSizeClass) private var sizeClass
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

    var body: some View {
        NavigationSplitView(columnVisibility: $visibility, preferredCompactColumn: $compactColumn) {
            List {
                ForEach(AppModel.Screen.allCases) { screen in
                    Button { model.screen = screen; compactColumn = .detail } label: {
                        HStack(spacing: 12) {
                            if let artwork = screen.artwork {
                                Image(artwork).resizable().scaledToFit().frame(width: 48, height: 42).accessibilityHidden(true)
                            }
                            Text(screen.rawValue).font(.system(.body, design: .rounded).weight(.semibold))
                        }.frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 3)
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(model.screen == screen ? .isSelected : [])
                    .listRowBackground(model.screen == screen ? Palette.gold.opacity(0.17) : Color.clear)
                    .accessibilityIdentifier("screen-\(String(describing: screen))")
                }
            }
            .navigationTitle("Parolu!")
            .navigationSplitViewColumnWidth(min: 168, ideal: 218, max: 300)
        } detail: {
            ZStack {
                Palette.surface.ignoresSafeArea()
                Group {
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
        .navigationSplitViewStyle(.balanced)
        .tint(Palette.green)
        .fileImporter(isPresented: $importing, allowedContentTypes: kinds, allowsMultipleSelection: true) { result in
            do {
                let urls = try result.get()
                if picker == .audio { model.playback.openAudio(urls); model.screen = .reader }
                else { model.openDocuments(urls) }
            } catch { model.report(error) }
        }
        .alert("Parolu!", isPresented: Binding(get: { model.error != nil }, set: { if !$0 { model.error = nil } })) {
            Button("Bone") { model.error = nil }
        } message: { Text(model.error ?? "") }
        .overlay(alignment: .bottom) {
            if let status = model.importStatus {
                HStack {
                    ProgressView().controlSize(.small)
                    Text(status)
                    Button("Nuligi") { model.cancelImport() }
                }.padding(12).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12)).padding()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .openDocument)) { _ in open(.document) }
        .onReceive(NotificationCenter.default.publisher(for: .findDocument)) { _ in model.screen = .reader; showSearch = true }
    }

    private func open(_ kind: PickerKind) {
        picker = kind
        importing = true
    }
}

enum Palette {
    static let green = Color(red: 0.21, green: 0.47, blue: 0.36)
    static let gold = Color(red: 0.80, green: 0.64, blue: 0.35)
    static let ink = Color(red: 0.08, green: 0.15, blue: 0.18)
    #if os(macOS)
    static let surface = Color(nsColor: .windowBackgroundColor)
    static let card = Color(nsColor: .textBackgroundColor)
    #else
    static let surface = Color(uiColor: .systemGroupedBackground)
    static let card = Color(uiColor: .secondarySystemGroupedBackground)
    #endif
}

struct IconAction: View {
    @Environment(\.horizontalSizeClass) private var sizeClass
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

    private var control: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(icon).resizable().scaledToFit().frame(width: 27, height: 27).accessibilityHidden(true)
                if sizeClass != .compact && !title.isEmpty { Text(title).font(.callout.weight(.medium)) }
            }
            .padding(.horizontal, 7)
            .frame(minWidth: 44, minHeight: 44)
            .background((emphasized ? Palette.gold : Palette.green).opacity(emphasized ? 0.24 : 0.09), in: RoundedRectangle(cornerRadius: 9))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(accessibilityName))
    }
}
