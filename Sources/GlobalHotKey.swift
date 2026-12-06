// GlobalHotKey.swift —— 盖上幕布的全局快捷键（Carbon RegisterEventHotKey）
//
// 默认没有。用户在「设置 › 离开模式」里录一个，存成 keyCode + Carbon 修饰键（Prefs.awayHotKey）。
// RegisterEventHotKey 不要辅助功能权限，也不经过 CGEvent tap：按下时系统把事件投到本 App 的主线程，
// 别的 App 收不到这次按键。必须带 ⌘ / ⌃ / ⌥ 之一，免得单个字母键被整机吞掉。
// 组合键被别的 App 或系统占了时注册失败：写日志；在设置页录的那一次，录完当场提示换一个。

import AppKit
import Carbon.HIToolbox

/// 一个快捷键：虚拟键码 + Carbon 修饰键（cmdKey / optionKey / controlKey / shiftKey）
struct HotKeyCombo: Equatable {
    let keyCode: UInt32
    let modifiers: UInt32

    /// 录快捷键时用：没带 ⌘ / ⌃ / ⌥ 的不收
    init?(event: NSEvent) {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        var m: UInt32 = 0
        if flags.contains(.command) { m |= UInt32(cmdKey) }
        if flags.contains(.option) { m |= UInt32(optionKey) }
        if flags.contains(.control) { m |= UInt32(controlKey) }
        if flags.contains(.shift) { m |= UInt32(shiftKey) }
        guard m & UInt32(cmdKey | optionKey | controlKey) != 0 else { return nil }
        self.init(keyCode: UInt32(event.keyCode), modifiers: m)
    }

    /// 录快捷键时单按 Esc：取消
    static func isCancel(_ event: NSEvent) -> Bool {
        Int(event.keyCode) == kVK_Escape && event.modifierFlags.intersection([.command, .option, .control]).isEmpty
    }

    init(keyCode: UInt32, modifiers: UInt32) {
        self.keyCode = keyCode
        self.modifiers = modifiers
    }

    /// 菜单里那种写法：⌃⌥⌘L
    var display: String {
        var s = ""
        if modifiers & UInt32(controlKey) != 0 { s += "⌃" }
        if modifiers & UInt32(optionKey) != 0 { s += "⌥" }
        if modifiers & UInt32(shiftKey) != 0 { s += "⇧" }
        if modifiers & UInt32(cmdKey) != 0 { s += "⌘" }
        return s + Self.keyName(keyCode)
    }

    private static let specialKeys: [Int: String] = [
        kVK_Space: "空格", kVK_Return: "↩", kVK_Tab: "⇥", kVK_Delete: "⌫", kVK_ForwardDelete: "⌦", kVK_Escape: "⎋",
        kVK_LeftArrow: "←", kVK_RightArrow: "→", kVK_UpArrow: "↑", kVK_DownArrow: "↓",
        kVK_Home: "↖", kVK_End: "↘", kVK_PageUp: "⇞", kVK_PageDown: "⇟",
        kVK_F1: "F1", kVK_F2: "F2", kVK_F3: "F3", kVK_F4: "F4", kVK_F5: "F5", kVK_F6: "F6",
        kVK_F7: "F7", kVK_F8: "F8", kVK_F9: "F9", kVK_F10: "F10", kVK_F11: "F11", kVK_F12: "F12",
    ]

    /// 按当前键盘布局把键码换成字（UCKeyTranslate），换不出来写键码
    private static func keyName(_ code: UInt32) -> String {
        if let s = specialKeys[Int(code)] { return s }
        guard let source = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue(),
              let raw = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else { return "#\(code)" }
        let data = Unmanaged<CFData>.fromOpaque(raw).takeUnretainedValue() as Data
        var dead: UInt32 = 0
        var chars = [UniChar](repeating: 0, count: 4)
        var length = 0
        let status = data.withUnsafeBytes { buf -> OSStatus in
            guard let layout = buf.baseAddress?.assumingMemoryBound(to: UCKeyboardLayout.self) else { return -1 }
            return UCKeyTranslate(layout, UInt16(code), UInt16(kUCKeyActionDisplay), 0, UInt32(LMGetKbdType()),
                                  OptionBits(kUCKeyTranslateNoDeadKeysBit), &dead, chars.count, &length, &chars)
        }
        guard status == noErr, length > 0 else { return "#\(code)" }
        return String(utf16CodeUnits: chars, count: length).uppercased()
    }
}

/// 只管一个快捷键：register 换成新的（nil = 取消），按下时调 onPress
@MainActor
final class GlobalHotKey {
    var onPress: (() -> Void)?
    private var hotKey: EventHotKeyRef?
    private var handler: EventHandlerRef?
    /// 现在注册上的那个；注册失败或没设是 nil
    private(set) var registered: HotKeyCombo?

    /// 'LCAW'：LockCurtain Away
    private static let signature: OSType = 0x4C43_4157

    /// 返回注册上没有（nil 永远算成功）
    @discardableResult
    func register(_ combo: HotKeyCombo?) -> Bool {
        if let hotKey { UnregisterEventHotKey(hotKey) }
        hotKey = nil
        registered = nil
        guard let combo else { return true }
        installHandler()
        let status = RegisterEventHotKey(combo.keyCode, combo.modifiers, EventHotKeyID(signature: Self.signature, id: 1),
                                         GetApplicationEventTarget(), 0, &hotKey)
        guard status == noErr else {
            NSLog("hotkey: %@ 没注册上（%d，可能被别的 App 占了）", combo.display, status)
            hotKey = nil
            return false
        }
        registered = combo
        NSLog("hotkey: %@ -> 盖上幕布", combo.display)
        return true
    }

    private func installHandler() {
        guard handler == nil else { return }
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        // Carbon 事件投在主线程；userData 是 self，GlobalHotKey 跟着 AppDelegate 活到退出
        InstallEventHandler(GetApplicationEventTarget(), { _, _, userData in
            guard let userData else { return OSStatus(eventNotHandledErr) }
            let me = Unmanaged<GlobalHotKey>.fromOpaque(userData).takeUnretainedValue()
            MainActor.assumeIsolated { me.onPress?() }
            return noErr
        }, 1, &spec, Unmanaged.passUnretained(self).toOpaque(), &handler)
    }
}
