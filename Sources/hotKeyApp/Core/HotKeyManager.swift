import AppKit
import ApplicationServices
import Carbon.HIToolbox

/// 管理用户配置的全局快捷键。已有辅助功能授权时优先在 HID 层处理按键，
/// 避免新按下的键到了系统会话层被误判为长按重复。Carbon 注册负责保留原有键位检查，
/// 并处理未被 HID 入口消费的事件，因此未授权或入口不可用时快捷键也能继续工作。
final class HotKeyManager {

    static let shared = HotKeyManager()

    /// 命中回调：传递绑定标识及事件时间，用于观察快捷键触发后应用进入前台的耗时。
    var onHotKey: ((String, TimeInterval) -> Void)?

    /// 已注册的热键引用,便于注销。
    private struct Registered {
        let ref: EventHotKeyRef
        let bindingID: String
    }

    /// hotKeyID.id -> 注册信息
    private var registered: [UInt32: Registered] = [:]

    /// 仅索引 Carbon 成功注册且带修饰键的组合。先按物理键码过滤，再按完整修饰键集合匹配。
    private var earlyHotKeys: [UInt32: [Set<KeyCombo.Modifier>: UInt32]] = [:]

    /// HID 入口已拦截按下的键码，用于拦截同一次按住产生的重复事件及对应的松开事件。
    /// 新的非重复按下始终重新判断，避免一次松开漏发后，同一按键永久无法触发。
    private var consumedKeys: Set<UInt32> = []

    /// HID 事件端口，负责启用、恢复及关闭较早的键盘事件入口。
    private var keyboardTap: CFMachPort?
    /// 主运行循环上的 HID 事件来源，保证事件回调与快捷键注册在同一线程维护状态。
    private var keyboardSource: CFRunLoopSource?

    /// 每次安装最多自动恢复一次系统超时，连续超时后由 Carbon 接手。
    private var recoveredTapAfterTimeout = false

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
                manager.dispatch(hotKeyRawID: hkID.id, eventTime: GetEventTime(eventRef), source: "Carbon")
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

    /// 两个入口复用同一绑定分发。HID 回调排队期间如果绑定被注销，旧事件不会再触发切换。
    private func dispatch(hotKeyRawID: UInt32, eventTime: TimeInterval, source: String) {
        guard let reg = registered[hotKeyRawID] else { return }
        let bindingID = reg.bindingID
        NSLog("[hotKeyApp] 热键命中 binding=%@ source=%@ event_delay_ms=%.2f main=%d",
              bindingID, source, (GetCurrentEventTime() - eventTime) * 1000, Thread.isMainThread)
        onHotKey?(bindingID, eventTime)
    }

    // MARK: - HID 事件入口

    /// 仅使用已有辅助功能授权。只在会话层处理之前安装入口，创建失败时保留 Carbon，且不弹权限请求。
    private func installKeyboardTap() {
        guard !earlyHotKeys.isEmpty, AXIsProcessTrusted() else { return }

        let mask = (CGEventMask(1) << CGEventType.keyDown.rawValue)
                 | (CGEventMask(1) << CGEventType.keyUp.rawValue)
        let context = Unmanaged.passUnretained(self).toOpaque()
        guard let tap = CGEvent.tapCreate(
            tap: .cghidEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: { _, type, event, context in
                guard let context else { return Unmanaged.passUnretained(event) }
                let manager = Unmanaged<HotKeyManager>.fromOpaque(context).takeUnretainedValue()
                return manager.consumeKeyboardEvent(type, event: event)
                    ? nil : Unmanaged.passUnretained(event)
            },
            userInfo: context
        ) else {
            NSLog("[hotKeyApp] HID 快捷键入口创建失败，使用 Carbon")
            return
        }
        guard let source = CFMachPortCreateRunLoopSource(nil, tap, 0) else {
            CFMachPortInvalidate(tap)
            return
        }

        keyboardTap = tap
        keyboardSource = source
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        if !CGEvent.tapIsEnabled(tap: tap) {
            removeKeyboardTap()
            NSLog("[hotKeyApp] HID 快捷键入口未能启用，使用 Carbon")
        }
    }

    /// 只拦截已登记组合的一次按下及其对应释放，其他事件原样交给系统。
    /// 被拦截的按下不会再到达 Carbon。应用激活排到回调结束之后，避免阻塞系统键盘事件分发。
    private func consumeKeyboardEvent(_ type: CGEventType, event: CGEvent) -> Bool {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            consumedKeys.removeAll()
            if type == .tapDisabledByTimeout, !recoveredTapAfterTimeout, let tap = keyboardTap {
                recoveredTapAfterTimeout = true
                CGEvent.tapEnable(tap: tap, enable: true)
            }
            return false
        }

        guard type == .keyDown || type == .keyUp else { return false }
        let keyCode = UInt32(truncatingIfNeeded: event.getIntegerValueField(.keyboardEventKeycode))
        if type == .keyUp {
            // 即使先松开 Option，仍按键码匹配并清理本次按下。
            return consumedKeys.remove(keyCode) != nil
        }
        if event.getIntegerValueField(.keyboardEventAutorepeat) != 0 {
            return consumedKeys.contains(keyCode)
        }

        consumedKeys.remove(keyCode)
        guard let candidates = earlyHotKeys[keyCode] else { return false }
        var modifiers: Set<KeyCombo.Modifier> = []
        let flags = event.flags
        if flags.contains(.maskCommand) { modifiers.insert(.command) }
        if flags.contains(.maskAlternate) { modifiers.insert(.option) }
        if flags.contains(.maskControl) { modifiers.insert(.control) }
        if flags.contains(.maskShift) { modifiers.insert(.shift) }
        guard let id = candidates[modifiers] else { return false }

        consumedKeys.insert(keyCode)
        let eventTime = GetCurrentEventTime()
        DispatchQueue.main.async { [weak self] in
            self?.dispatch(hotKeyRawID: id, eventTime: eventTime, source: "HID")
        }
        return true
    }

    /// 停止 HID 入口并清空按住状态，保证禁用快捷键或重新加载时不拦截旧组合。
    private func removeKeyboardTap() {
        if let tap = keyboardTap {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
        }
        if let source = keyboardSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
        }
        keyboardTap = nil
        keyboardSource = nil
        consumedKeys.removeAll()
        recoveredTapAfterTimeout = false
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
        installKeyboardTap()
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
        if combo.hasModifier {
            earlyHotKeys[combo.keyCode, default: [:]][combo.modifiers] = myID
        }
        return true
    }

    /// 注销全部热键并清空注册记录，保证配置重载时旧绑定不再参与事件路由。
    func unregisterAll() {
        removeKeyboardTap()
        for (_, reg) in registered {
            UnregisterEventHotKey(reg.ref)
        }
        registered.removeAll()
        earlyHotKeys.removeAll()
    }
}
