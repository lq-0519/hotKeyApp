import AppKit
import Carbon.HIToolbox

/// 全局快捷键管理:基于 Carbon RegisterEventHotKey。
/// - 不需要辅助功能权限。
/// - 进程内安装一次 EventHandler,按 hotKeyID 路由到对应回调。
final class HotKeyManager {

    static let shared = HotKeyManager()

    /// 命中回调：传递绑定标识和系统记录的按键时间，用于测量按键到前台切换的耗时。
    var onHotKey: ((String, TimeInterval) -> Void)?

    /// 已注册的热键引用,便于注销。
    private struct Registered {
        let ref: EventHotKeyRef
        let bindingID: String
    }

    /// hotKeyID.id -> 注册信息
    private var registered: [UInt32: Registered] = [:]
    /// 递增的 hotKeyID,避免冲突。
    private var nextID: UInt32 = 1

    private var handlerInstalled = false
    /// 四字符签名 'HTKY'
    private let signature: OSType = 0x48544B59

    private init() {}

    // MARK: - 安装 EventHandler

    /// 在应用事件入口监听系统热键，并检查安装结果，保证注册失败时能向调用方报告。
    private func installHandlerIfNeeded() {
        guard !handlerInstalled else { return }

        var eventType = EventTypeSpec(eventClass: OSType(kEventClassKeyboard),
                                      eventKind: UInt32(kEventHotKeyPressed))

        // C 回调:通过 userData 拿到 self,再取出 hotKeyID 路由。
        let selfPtr = Unmanaged.passUnretained(self).toOpaque()

        let status = InstallEventHandler(
            GetApplicationEventTarget(),
            { (_, eventRef, userData) -> OSStatus in
                guard let eventRef = eventRef, let userData = userData else {
                    return OSStatus(eventNotHandledErr)
                }
                let manager = Unmanaged<HotKeyManager>
                    .fromOpaque(userData).takeUnretainedValue()

                var hkID = EventHotKeyID()
                let status = GetEventParameter(
                    eventRef,
                    EventParamName(kEventParamDirectObject),
                    EventParamType(typeEventHotKeyID),
                    nil,
                    MemoryLayout<EventHotKeyID>.size,
                    nil,
                    &hkID
                )
                guard status == noErr else { return status }
                guard hkID.signature == manager.signature else {
                    return OSStatus(eventNotHandledErr)
                }
                manager.dispatch(hotKeyRawID: hkID.id, eventTime: GetEventTime(eventRef))
                return noErr
            },
            1,
            &eventType,
            selfPtr,
            nil
        )
        handlerInstalled = status == noErr
        if !handlerInstalled {
            NSLog("[hotKeyApp] 安装热键处理器失败 status=\(status)")
        }
    }

    /// Carbon 在主线程回调时立即处理热键，保留当前系统按键上下文和原始事件时间。
    /// 不依赖松开通知维护按住状态，防止遗漏通知后阻塞后续按键。
    private func dispatch(hotKeyRawID: UInt32, eventTime: TimeInterval) {
        guard let reg = registered[hotKeyRawID] else { return }
        let bindingID = reg.bindingID
        NSLog("[hotKeyApp] 热键命中 binding=%@ event_delay_ms=%.2f main=%d",
              bindingID, (GetCurrentEventTime() - eventTime) * 1000, Thread.isMainThread)
        onHotKey?(bindingID, eventTime)
    }

    // MARK: - 注册 / 注销

    /// 用一组 binding 全量重注册(先清空再注册)。
    /// 返回注册失败的 binding id 列表(例如键位被系统占用)。
    @discardableResult
    func reload(bindings: [Binding]) -> [String] {
        installHandlerIfNeeded()
        unregisterAll()
        guard handlerInstalled else { return bindings.map(\.id) }

        var failed: [String] = []
        for binding in bindings {
            if !register(binding) {
                failed.append(binding.id)
            }
        }
        return failed
    }

    /// 注册单条 binding。成功返回 true。
    private func register(_ binding: Binding) -> Bool {
        let combo = binding.keyCombo
        let myID = nextID
        nextID &+= 1

        let hotKeyID = EventHotKeyID(signature: signature, id: myID)
        var ref: EventHotKeyRef?

        let status = RegisterEventHotKey(
            combo.keyCode,
            combo.carbonModifierMask,
            hotKeyID,
            GetApplicationEventTarget(),
            0,
            &ref
        )

        guard status == noErr, let ref = ref else {
            NSLog("[hotKeyApp] 注册热键失败 (\(combo.displayString)) status=\(status)")
            return false
        }
        registered[myID] = Registered(ref: ref, bindingID: binding.id)
        return true
    }

    /// 注销全部热键并清空注册记录，保证配置重载时旧绑定不再参与事件路由。
    func unregisterAll() {
        for (_, reg) in registered {
            UnregisterEventHotKey(reg.ref)
        }
        registered.removeAll()
    }
}
