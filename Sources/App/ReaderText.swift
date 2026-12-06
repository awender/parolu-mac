import SwiftUI
#if os(macOS)
import AppKit

struct ReaderText: NSViewRepresentable {
    @ObservedObject var model: AppModel
    let highlight: NSRange?
    final class Coordinator: NSObject, NSTextViewDelegate {
        var owner: ReaderText
        var updating = false
        var focus: NSRange?
        var highlight: NSRange?
        init(_ value: ReaderText) { owner = value }
        func textDidChange(_ notification: Notification) {
            guard !updating, let view = notification.object as? NSTextView else { return }
            owner.model.updateText(view.string)
        }
        func textViewDidChangeSelection(_ notification: Notification) {
            guard !updating, let view = notification.object as? NSTextView else { return }
            owner.model.select(view.selectedRange())
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        let view = NSTextView(usingTextLayoutManager: false)
        view.frame = NSRect(x: 0, y: 0, width: 1, height: 1)
        view.minSize = .zero
        view.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        view.isVerticallyResizable = true
        view.isHorizontallyResizable = false
        view.autoresizingMask = [.width]
        view.textContainer?.widthTracksTextView = true
        scroll.documentView = view
        view.delegate = context.coordinator
        view.isRichText = false
        view.allowsUndo = true
        view.drawsBackground = false
        view.isAutomaticSpellingCorrectionEnabled = false
        view.isContinuousSpellCheckingEnabled = false
        view.font = .systemFont(ofSize: 18)
        view.textColor = .labelColor
        view.textContainerInset = NSSize(width: 20, height: 18)
        view.setAccessibilityLabel("Dokumenta teksto")
        scroll.drawsBackground = false
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let view = scroll.documentView as? NSTextView else { return }
        let coordinator = context.coordinator
        coordinator.owner = self
        coordinator.updating = true
        defer { coordinator.updating = false }
        let changed = view.string != model.map.text
        if changed { view.string = model.map.text; coordinator.focus = nil }
        view.isEditable = model.book.canEdit
        let bounds = NSRange(location: 0, length: view.string.utf16.count)
        if coordinator.highlight != highlight || changed {
            view.layoutManager?.removeTemporaryAttribute(.backgroundColor, forCharacterRange: bounds)
            if let highlight, NSMaxRange(highlight) <= bounds.length {
                view.layoutManager?.addTemporaryAttribute(.backgroundColor, value: NSColor.systemYellow.withAlphaComponent(0.35), forCharacterRange: highlight)
                view.scrollRangeToVisible(highlight)
            }
            coordinator.highlight = highlight
        }
        if let focus = model.focusRange, focus != coordinator.focus, NSMaxRange(focus) <= bounds.length {
            view.setSelectedRange(focus)
            view.scrollRangeToVisible(focus)
            coordinator.focus = focus
        }
    }
}

#else
import UIKit

struct ReaderText: UIViewRepresentable {
    @ObservedObject var model: AppModel
    let highlight: NSRange?
    final class Coordinator: NSObject, UITextViewDelegate {
        var owner: ReaderText
        var updating = false
        var focus: NSRange?
        var highlight: NSRange?
        init(_ value: ReaderText) { owner = value }
        func textViewDidChange(_ view: UITextView) {
            if !updating { owner.model.updateText(view.text) }
        }
        func textViewDidChangeSelection(_ view: UITextView) {
            if !updating { owner.model.select(view.selectedRange) }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> UITextView {
        let view = UITextView(usingTextLayoutManager: false)
        view.delegate = context.coordinator
        view.textColor = .label
        view.backgroundColor = .clear
        view.font = .preferredFont(forTextStyle: .body)
        view.adjustsFontForContentSizeCategory = true
        view.autocorrectionType = .no
        view.spellCheckingType = .no
        view.keyboardDismissMode = .interactive
        view.textContainerInset = UIEdgeInsets(top: 14, left: 16, bottom: 14, right: 16)
        view.accessibilityLabel = "Dokumenta teksto"
        return view
    }

    func updateUIView(_ view: UITextView, context: Context) {
        let coordinator = context.coordinator
        coordinator.owner = self
        coordinator.updating = true
        defer { coordinator.updating = false }
        let changed = view.text != model.map.text
        if changed { view.text = model.map.text; coordinator.focus = nil }
        view.isEditable = model.book.canEdit
        let bounds = NSRange(location: 0, length: view.text.utf16.count)
        if coordinator.highlight != highlight || changed {
            view.layoutManager.removeTemporaryAttribute(.backgroundColor, forCharacterRange: bounds)
            if let highlight, NSMaxRange(highlight) <= bounds.length {
                view.layoutManager.addTemporaryAttribute(.backgroundColor, value: UIColor.systemYellow.withAlphaComponent(0.35), forCharacterRange: highlight)
                view.scrollRangeToVisible(highlight)
            }
            coordinator.highlight = highlight
        }
        if let focus = model.focusRange, focus != coordinator.focus, NSMaxRange(focus) <= bounds.length {
            view.selectedRange = focus
            view.scrollRangeToVisible(focus)
            coordinator.focus = focus
        }
    }
}
#endif
