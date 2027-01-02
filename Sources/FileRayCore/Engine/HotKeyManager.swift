import Foundation
import Carbon

/// 基于 Carbon `RegisterEventHotKey` 的全局快捷键管理器。
/// 优点：无需 Accessibility（辅助功能）权限即可全局响应。
public final class HotKeyManager {
    private var hotKeyRef: EventHotKeyRef?
    private var eventHandlerRef: EventHandlerRef?
    private var onTrigger: (() -> Void)?

    private static let hotKeyID = EventHotKeyID(signature: OSType(0x46524159), id: 1) // "FRAY"

    public init() {}

    /// 注册默认全局快捷键 `Option + Space`
    public func registerDefault(onTrigger: @escaping () -> Void) {
        register(keyCode: UInt32(kVK_Space), modifiers: UInt32(optionKey), onTrigger: onTrigger)
    }

    public func register(keyCode: UInt32, modifiers: UInt32, onTrigger: @escaping () -> Void) {
        unregister()
        self.onTrigger = onTrigger

        var eventType = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )

        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        let statusHandler = InstallEventHandler(
            GetApplicationEventTarget(),
            { _, event, userData -> OSStatus in
                guard let userData, let event else { return noErr }
                var hotKeyID = EventHotKeyID()
                let err = GetEventParameter(
                    event,
                    EventParamName(kEventParamDirectObject),
                    EventParamType(typeEventHotKeyID),
                    nil,
                    MemoryLayout<EventHotKeyID>.size,
                    nil,
                    &hotKeyID
                )
                guard err == noErr,
                      hotKeyID.signature == HotKeyManager.hotKeyID.signature,
                      hotKeyID.id == HotKeyManager.hotKeyID.id else {
                    return noErr
                }
                let manager = Unmanaged<HotKeyManager>.fromOpaque(userData).takeUnretainedValue()
                DispatchQueue.main.async {
                    manager.onTrigger?()
                }
                return noErr
            },
            1,
            &eventType,
            selfPtr,
            &eventHandlerRef
        )

        guard statusHandler == noErr else { return }

        RegisterEventHotKey(
            keyCode,
            modifiers,
            Self.hotKeyID,
            GetApplicationEventTarget(),
            0,
            &hotKeyRef
        )
    }

    public func unregister() {
        if let hotKeyRef {
            UnregisterEventHotKey(hotKeyRef)
            self.hotKeyRef = nil
        }
        if let eventHandlerRef {
            RemoveEventHandler(eventHandlerRef)
            self.eventHandlerRef = nil
        }
        onTrigger = nil
    }

    deinit {
        unregister()
    }
}
