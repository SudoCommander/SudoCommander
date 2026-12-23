// Shows shortcuts the way the current keyboard layout prints them.
import Carbon.HIToolbox
import Foundation

/// Characters of the current keyboard layout, for shortcut labels.
///
/// AppKit shows a menu key equivalent as the character of the SAME physical
/// key on the current layout: the "\" of Compare Directories becomes "#" on a
/// German keyboard, and that key fires the command. The help table prints
/// its static key strings through `display(_:)` so both agree.
enum KeyboardLayout {
    /// The key that prints "\" on the US layout.
    static let backslashKeyCode: UInt16 = 42

    /// The unmodified character the current layout prints for `keyCode`.
    static func character(forKeyCode keyCode: UInt16) -> String? {
        guard let source = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue(),
              let layoutPointer = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else {
            return nil
        }
        // +0 reference, owned by `source` for the duration of this call.
        let layoutData = Unmanaged<CFData>.fromOpaque(layoutPointer).takeUnretainedValue() as Data
        return layoutData.withUnsafeBytes { bytes -> String? in
            guard let layout = bytes.baseAddress?.assumingMemoryBound(to: UCKeyboardLayout.self) else { return nil }
            var deadKeyState: UInt32 = 0
            var length = 0
            var characters = [UniChar](repeating: 0, count: 4)
            let status = UCKeyTranslate(
                layout, keyCode, UInt16(kUCKeyActionDisplay), 0, UInt32(LMGetKbdType()),
                OptionBits(kUCKeyTranslateNoDeadKeysMask), &deadKeyState, characters.count, &length, &characters)
            guard status == noErr, length > 0 else { return nil }
            return String(utf16CodeUnits: characters, count: length)
        }
    }

    /// `shortcut` with "\" replaced by the current layout's character for
    /// that key ("⌘\" → "⌘#" on a German keyboard); other strings unchanged.
    static func display(_ shortcut: String) -> String {
        guard shortcut.contains("\\"),
              let character = character(forKeyCode: backslashKeyCode), !character.isEmpty else {
            return shortcut
        }
        return shortcut.replacingOccurrences(of: "\\", with: character)
    }
}
