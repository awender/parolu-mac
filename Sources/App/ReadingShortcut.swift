#if os(macOS)
import AppKit
import ApplicationServices
import Carbon
import SwiftUI

@MainActor
final class ReadingShortcut: ObservableObject {
    private var hotkey: EventHotKeyRef?
    private var handler: EventHandlerRef?
    private weak var model: AppModel?
    private var held = false

    func configure(_ model: AppModel) {
        self.model = model
        held = false
        if let hotkey { UnregisterEventHotKey(hotkey); self.hotkey = nil }
        guard !ProcessInfo.processInfo.arguments.contains("--parolu-ui-test"), model.preferences.hotkeyEnabled,
              let key = Self.codes[model.preferences.hotkey] else { return }
        if handler == nil {
            let events = [kEventHotKeyPressed, kEventHotKeyReleased].map {
                EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32($0))
            }
            InstallEventHandler(GetApplicationEventTarget(), { _, event, user in
                guard let user else { return OSStatus(eventNotHandledErr) }
                var identifier = EventHotKeyID()
                let result = GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                                               nil, MemoryLayout<EventHotKeyID>.size, nil, &identifier)
                guard result == noErr, identifier.signature == 0x50524c55 else { return OSStatus(eventNotHandledErr) }
                let handler = Unmanaged<ReadingShortcut>.fromOpaque(user).takeUnretainedValue()
                let pressed = GetEventKind(event) == UInt32(kEventHotKeyPressed)
                DispatchQueue.main.async { handler.receive(pressed: pressed) }
                return noErr
            }, UInt32(events.count), events, Unmanaged.passUnretained(self).toOpaque(), &handler)
        }
        let result = RegisterEventHotKey(UInt32(key), UInt32(controlKey | shiftKey),
                                        EventHotKeyID(signature: 0x50524c55, id: 1), GetApplicationEventTarget(), 0, &hotkey)
        if result != noErr { model.error = "La fona klavkombino ne disponeblas." }
    }

    static func requestAccess() {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true]
        _ = AXIsProcessTrustedWithOptions(options as CFDictionary)
    }

    private func receive(pressed: Bool) {
        guard pressed else { held = false; return }
        guard !held else { return }
        held = true
        guard let model, model.canReadExternalSelection else { return }
        guard AXIsProcessTrusted() else {
            model.error = "Permesu al Parolu! uzi Alireblecon en Sistemagordoj, sub Privateco kaj sekureco."
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        let text = selectedText() ?? ""
        model.readExternalSelection(text)
        if text.trimmed.isEmpty { NSApp.activate(ignoringOtherApps: true) }
    }

    private func selectedText() -> String? {
        guard let process = NSWorkspace.shared.frontmostApplication, process.processIdentifier != getpid() else { return nil }
        let application = AXUIElementCreateApplication(process.processIdentifier)
        AXUIElementSetMessagingTimeout(application, 0.5)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(application, kAXFocusedUIElementAttribute as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        let focused = unsafeBitCast(value, to: AXUIElement.self)
        AXUIElementSetMessagingTimeout(focused, 0.5)
        var role: CFTypeRef?
        _ = AXUIElementCopyAttributeValue(focused, kAXSubroleAttribute as CFString, &role)
        if role as? String == kAXSecureTextFieldSubrole { return nil }
        var selection: CFTypeRef?
        guard AXUIElementCopyAttributeValue(focused, kAXSelectedTextAttribute as CFString, &selection) == .success else { return nil }
        return selection as? String
    }

    private static let codes: [String: Int] = [
        "A": kVK_ANSI_A, "B": kVK_ANSI_B, "C": kVK_ANSI_C, "D": kVK_ANSI_D, "E": kVK_ANSI_E, "F": kVK_ANSI_F,
        "G": kVK_ANSI_G, "H": kVK_ANSI_H, "I": kVK_ANSI_I, "J": kVK_ANSI_J, "K": kVK_ANSI_K, "L": kVK_ANSI_L,
        "M": kVK_ANSI_M, "N": kVK_ANSI_N, "O": kVK_ANSI_O, "P": kVK_ANSI_P, "Q": kVK_ANSI_Q, "R": kVK_ANSI_R,
        "S": kVK_ANSI_S, "T": kVK_ANSI_T, "U": kVK_ANSI_U, "V": kVK_ANSI_V, "W": kVK_ANSI_W, "X": kVK_ANSI_X,
        "Y": kVK_ANSI_Y, "Z": kVK_ANSI_Z
    ]
}
#endif
