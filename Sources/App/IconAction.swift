import SwiftUI
#if os(macOS)
import AppKit
#else
import UIKit
#endif

struct IconAction: View {
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var sizeClass
    #endif
    let icon: String
    let title: String
    let english: String
    let showHelp: Bool
    var emphasized = false
    var alwaysShowsTitle = false
    var action: () -> Void

    private var caption: String {
        #if os(iOS)
        sizeClass == .compact && !alwaysShowsTitle ? "" : title
        #else
        title
        #endif
    }

    var body: some View {
        let color = emphasized ? Palette.gold.opacity(0.24) : Palette.green.opacity(0.09)
        let button = NativeIconButton(icon: icon, title: caption, english: english, showHelp: showHelp, action: action)
            .frame(minWidth: 44, minHeight: 44)
            .fixedSize(horizontal: true, vertical: false)
            .background(color, in: RoundedRectangle(cornerRadius: 9))
        #if os(macOS)
        button
        #else
        if showHelp { button.contextMenu { Text(english) } }
        else { button }
        #endif
    }
}

#if os(macOS)
private struct NativeIconButton: NSViewRepresentable {
    let icon: String
    let title: String
    let english: String
    let showHelp: Bool
    let action: () -> Void

    final class Coordinator: NSObject {
        var action: () -> Void
        init(action: @escaping () -> Void) { self.action = action }
        @objc func activate() { action() }
    }

    func makeCoordinator() -> Coordinator { Coordinator(action: action) }

    func makeNSView(context: Context) -> NSButton {
        let view = NSButton()
        view.isBordered = false
        view.setButtonType(.momentaryPushIn)
        view.target = context.coordinator
        view.action = #selector(Coordinator.activate)
        view.font = .systemFont(ofSize: 13, weight: .medium)
        return view
    }

    func updateNSView(_ view: NSButton, context: Context) {
        context.coordinator.action = action
        view.isEnabled = context.environment.isEnabled
        view.title = title
        view.imagePosition = title.isEmpty ? .imageOnly : .imageLeading
        if let source = NSImage(named: NSImage.Name(icon)), let image = source.copy() as? NSImage {
            image.size = NSSize(width: 27, height: 27)
            view.image = image
        }
        view.toolTip = showHelp ? english : nil
        view.setAccessibilityLabel(english)
        view.setAccessibilityHelp(showHelp ? english : nil)
        if #available(macOS 26, *) {
            _ = view.cell?.accessibilitySetOverrideValue("en", forAttribute: .languageAttribute)
        }
        view.invalidateIntrinsicContentSize()
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSButton, context: Context) -> CGSize? {
        CGSize(width: max(44, nsView.intrinsicContentSize.width + 12), height: 44)
    }
}
#else
private struct NativeIconButton: UIViewRepresentable {
    let icon: String
    let title: String
    let english: String
    let showHelp: Bool
    let action: () -> Void

    final class Coordinator {
        var action: () -> Void
        init(action: @escaping () -> Void) { self.action = action }
    }

    func makeCoordinator() -> Coordinator { Coordinator(action: action) }

    func makeUIView(context: Context) -> UIButton {
        let coordinator = context.coordinator
        return UIButton(configuration: .plain(), primaryAction: UIAction { [weak coordinator] _ in coordinator?.action() })
    }

    func updateUIView(_ view: UIButton, context: Context) {
        context.coordinator.action = action
        var configuration = UIButton.Configuration.plain()
        configuration.title = title.isEmpty ? nil : title
        if let image = UIImage(named: icon) {
            let size = CGSize(width: 27, height: 27)
            configuration.image = UIGraphicsImageRenderer(size: size).image { _ in
                image.draw(in: CGRect(origin: .zero, size: size))
            }.withRenderingMode(.alwaysOriginal)
        }
        configuration.imagePadding = title.isEmpty ? 0 : 6
        configuration.contentInsets = NSDirectionalEdgeInsets(top: 6, leading: 7, bottom: 6, trailing: 7)
        view.configuration = configuration
        view.isEnabled = context.environment.isEnabled
        view.accessibilityLabel = english
        view.accessibilityLanguage = "en"
        view.invalidateIntrinsicContentSize()
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UIButton, context: Context) -> CGSize? {
        CGSize(width: max(44, uiView.intrinsicContentSize.width), height: max(44, uiView.intrinsicContentSize.height))
    }
}
#endif
