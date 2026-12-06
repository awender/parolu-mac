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

    func configure(_ model: AppModel) {
        self.model = model
        if let hotkey { UnregisterEventHotKey(hotkey); self.hotkey = nil }
        guard !ProcessInfo.processInfo.arguments.contains("--parolu-ui-test"), model.preferences.hotkeyEnabled,
              let key = Self.codes[model.preferences.hotkey] else { return }
        if handler == nil {
            var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
            InstallEventHandler(GetApplicationEventTarget(), { _, event, user in
                guard let user else { return OSStatus(eventNotHandledErr) }
                var identifier = EventHotKeyID()
                let result = GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                                               nil, MemoryLayout<EventHotKeyID>.size, nil, &identifier)
                guard result == noErr, identifier.signature == 0x50524c55 else { return OSStatus(eventNotHandledErr) }
                let handler = Unmanaged<ReadingShortcut>.fromOpaque(user).takeUnretainedValue()
                Task { @MainActor in handler.read() }
                return noErr
            }, 1, &spec, Unmanaged.passUnretained(self).toOpaque(), &handler)
        }
        let result = RegisterEventHotKey(UInt32(key), UInt32(controlKey | shiftKey),
                                        EventHotKeyID(signature: 0x50524c55, id: 1), GetApplicationEventTarget(), 0, &hotkey)
        if result != noErr { model.error = "La fona klavkombino ne disponeblas." }
    }

    static func requestAccess() {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true]
        _ = AXIsProcessTrustedWithOptions(options as CFDictionary)
    }

    private func read() {
        guard let model else { return }
        if model.playback.status != .stopped {
            model.playback.toggle()
            return
        }
        guard AXIsProcessTrusted(), let process = NSWorkspace.shared.frontmostApplication, process.processIdentifier != getpid() else { return }
        let application = AXUIElementCreateApplication(process.processIdentifier)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(application, kAXFocusedUIElementAttribute as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return }
        let focused = unsafeBitCast(value, to: AXUIElement.self)
        var role: CFTypeRef?
        _ = AXUIElementCopyAttributeValue(focused, kAXSubroleAttribute as CFString, &role)
        if role as? String == kAXSecureTextFieldSubrole { return }
        var selection: CFTypeRef?
        guard AXUIElementCopyAttributeValue(focused, kAXSelectedTextAttribute as CFString, &selection) == .success,
              let text = selection as? String, !text.trimmed.isEmpty else { return }
        model.playback.read(text, from: 0, speech: model.preferences.speech, reportPosition: false)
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
