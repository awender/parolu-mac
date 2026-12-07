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
        private var editRange: NSRange?
        init(_ value: ReaderText) { owner = value }
        func textView(_ view: NSTextView, shouldChangeTextIn affectedCharRange: NSRange, replacementString: String?) -> Bool {
            if !updating { editRange = affectedCharRange }
            return true
        }
        func textDidChange(_ notification: Notification) {
            guard !updating, let view = notification.object as? NSTextView else { return }
            let range = editRange
            editRange = nil
            owner.model.updateText(view.string, replacing: range)
        }
        func textViewDidChangeSelection(_ notification: Notification) {
            guard !updating, let view = notification.object as? NSTextView else { return }
            focus = nil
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
        view.isEditable = model.book.canEdit && !model.exporting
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

private final class ReaderLayoutManager: NSLayoutManager {
    private var spokenRange: NSRange?

    func showSpokenRange(_ range: NSRange?) {
        let previous = spokenRange
        spokenRange = range
        let bounds = NSRange(location: 0, length: textStorage?.length ?? 0)
        if let previous {
            let dirty = NSIntersectionRange(previous, bounds)
            if dirty.length > 0 { invalidateDisplay(forCharacterRange: dirty) }
        }
        if let range { invalidateDisplay(forCharacterRange: range) }
    }

    override func drawBackground(forGlyphRange glyphsToShow: NSRange, at origin: CGPoint) {
        super.drawBackground(forGlyphRange: glyphsToShow, at: origin)
        guard let spokenRange, NSMaxRange(spokenRange) <= (textStorage?.length ?? 0),
              let container = textContainers.first, let context = UIGraphicsGetCurrentContext() else { return }
        let spokenGlyphs = glyphRange(forCharacterRange: spokenRange, actualCharacterRange: nil)
        let visible = NSIntersectionRange(spokenGlyphs, glyphsToShow)
        guard visible.length > 0 else { return }
        context.saveGState()
        defer { context.restoreGState() }
        context.setFillColor(UIColor.systemYellow.withAlphaComponent(0.35).cgColor)
        enumerateEnclosingRects(forGlyphRange: visible, withinSelectedGlyphRange: NSRange(location: NSNotFound, length: 0),
                                in: container) { rect, _ in
            context.fill(rect.offsetBy(dx: origin.x, dy: origin.y))
        }
    }
}

struct ReaderText: UIViewRepresentable {
    @ObservedObject var model: AppModel
    let highlight: NSRange?
    final class Coordinator: NSObject, UITextViewDelegate {
        var owner: ReaderText
        var updating = false
        var focus: NSRange?
        var highlight: NSRange?
        private var editRange: NSRange?
        init(_ value: ReaderText) { owner = value }
        func textView(_ view: UITextView, shouldChangeTextIn range: NSRange, replacementText text: String) -> Bool {
            if !updating { editRange = range }
            return true
        }
        func textViewDidChange(_ view: UITextView) {
            guard !updating else { return }
            let range = editRange
            editRange = nil
            owner.model.updateText(view.text, replacing: range)
        }
        func textViewDidChangeSelection(_ view: UITextView) {
            if !updating {
                focus = nil
                owner.model.select(view.selectedRange)
            }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> UITextView {
        let storage = NSTextStorage()
        let layout = ReaderLayoutManager()
        let container = NSTextContainer(size: CGSize(width: 0, height: CGFloat.greatestFiniteMagnitude))
        container.widthTracksTextView = true
        storage.addLayoutManager(layout)
        layout.addTextContainer(container)
        let view = UITextView(frame: .zero, textContainer: container)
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
        view.isEditable = model.book.canEdit && !model.exporting
        let bounds = NSRange(location: 0, length: view.text.utf16.count)
        if coordinator.highlight != highlight || changed {
            let visible = highlight.flatMap { $0.length > 0 && NSMaxRange($0) <= bounds.length ? $0 : nil }
            (view.layoutManager as? ReaderLayoutManager)?.showSpokenRange(visible)
            if let visible { view.scrollRangeToVisible(visible) }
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
