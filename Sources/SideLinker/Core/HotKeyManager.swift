import Carbon.HIToolbox
import Foundation

/// 全局紧急恢复快捷键 ⌃⌥⌘R：单屏开启时物理屏全关、菜单栏在不可见的虚拟屏上，在 Mac 前可直接盲按恢复。
/// 使用 Carbon 热键，不需要辅助功能权限。
final class HotKeyManager {
    static let shortcutDisplay = "⌃⌥⌘R"

    private var hotKeyRef: EventHotKeyRef?
    private var handlerRef: EventHandlerRef?
    private let onTrigger: () -> Void
    private(set) var isRegistered = false

    init(onTrigger: @escaping () -> Void) {
        self.onTrigger = onTrigger
        register()
    }

    deinit {
        if let hotKeyRef { UnregisterEventHotKey(hotKeyRef) }
        if let handlerRef { RemoveEventHandler(handlerRef) }
    }

    private func register() {
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let handlerStatus = InstallEventHandler(
            GetApplicationEventTarget(),
            { _, _, context in
                guard let context else { return noErr }
                let manager = Unmanaged<HotKeyManager>.fromOpaque(context).takeUnretainedValue()
                DispatchQueue.main.async { manager.onTrigger() }
                return noErr
            },
            1,
            &spec,
            Unmanaged.passUnretained(self).toOpaque(),
            &handlerRef
        )
        guard handlerStatus == noErr else {
            Log.write("安装热键处理器失败：\(handlerStatus)")
            return
        }

        let id = EventHotKeyID(signature: OSType(0x534C_4E4B), id: 1) // 'SLNK'
        let status = RegisterEventHotKey(
            UInt32(kVK_ANSI_R),
            UInt32(controlKey | optionKey | cmdKey),
            id,
            GetApplicationEventTarget(),
            0,
            &hotKeyRef
        )
        isRegistered = status == noErr
        if !isRegistered {
            Log.write("紧急恢复快捷键注册失败：\(status)")
        }
    }
}
