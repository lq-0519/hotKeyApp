import AppKit
import ApplicationServices
import Darwin

/// 一次快捷键处理期间的目标窗口及其显示状态。每次按键重新向窗口服务器确认归属和可见性。
struct ShortcutWindow {
    /// 应用提供的辅助功能窗口，用于恢复主窗口并抬到同一应用的其他窗口前面。
    let element: AXUIElement
    /// 窗口服务器分配的标识，用于指定要切到的窗口，不依赖显示器顺序或桌面编号。
    let id: CGWindowID
    /// 当前任一显示器正在显示的桌面是否包含该窗口。被其他窗口遮挡也属于在屏幕上。
    let isOnScreen: Bool

    /// 辅助功能与进程查询接口均从此系统框架解析，避免引入固定的私有链接依赖。
    private static let applicationServices = "/System/Library/Frameworks/ApplicationServices.framework/ApplicationServices"

    /// 从辅助功能窗口取得窗口服务器标识。系统接口不可用时保留原来的应用级激活。
    private static let getWindowID: (@convention(c) (AXUIElement, UnsafeMutablePointer<CGWindowID>) -> AXError)? =
        loadSymbol("_AXUIElementGetWindow", from: applicationServices)

    /// 将应用 PID 转为窗口服务器所需的进程序列号。Swift SDK 已停止直接导入这个旧接口。
    private static let getProcessSerial: (@convention(c) (pid_t, UnsafeMutablePointer<ProcessSerialNumber>) -> OSStatus)? =
        loadSymbol("GetProcessForPID", from: applicationServices)

    /// 指定用户选中的窗口进入前台，让窗口服务器处理该窗口所在显示器和空间。
    private static let setFrontWindow: (@convention(c) (UnsafeMutablePointer<ProcessSerialNumber>, CGWindowID, UInt32) -> CGError)? =
        loadSymbol("_SLPSSetFrontProcessWithOptions", from: "/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight")

    /// 按需解析系统接口并在应用存活期间保留框架句柄，系统升级后缺少符号也能启动。
    private static func loadSymbol<T>(_ name: String, from path: String) -> T? {
        guard let handle = dlopen(path, RTLD_LAZY | RTLD_LOCAL),
              let symbol = dlsym(handle, name) else { return nil }
        return unsafeBitCast(symbol, to: T.self)
    }

    /// 只接受仍属于目标进程的窗口，避免复用已关闭窗口的缓存，也不主动展开最小化窗口。
    init?(_ window: AXUIElement, pid: pid_t) {
        AXUIElementSetMessagingTimeout(window, 0.03)
        var id = kCGNullWindowID
        guard Self.getWindowID?(window, &id) == .success, id != kCGNullWindowID,
              let info = CGWindowListCopyWindowInfo(.optionIncludingWindow, id) as? [[String: Any]],
              let record = info.first(where: { ($0[kCGWindowNumber as String] as? CGWindowID) == id }),
              (record[kCGWindowOwnerPID as String] as? pid_t) == pid else { return nil }
        let onScreen = record[kCGWindowIsOnscreen as String] as? Bool ?? false
        if !onScreen {
            var minimized: CFTypeRef?
            if AXUIElementCopyAttributeValue(window, kAXMinimizedAttribute as CFString, &minimized) == .success,
               minimized as? Bool == true { return nil }
        }
        self.id = id
        self.element = window
        self.isOnScreen = onScreen
    }

    /// 以有界的通信时间读取应用的焦点或主窗口，不请求新权限，也不读取窗口标题和内容。
    static func readWindow(_ app: AXUIElement, attribute: CFString) -> AXUIElement? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, attribute, &value) == .success,
              let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return unsafeBitCast(value, to: AXUIElement.self)
    }

    /// 依次尝试离开前的窗口、实时焦点和主窗口。部分后台应用只通过窗口列表暴露项目窗口。
    static func find(pid: pid_t, application: AXUIElement, preferred: AXUIElement?) -> ShortcutWindow? {
        if let preferred, let window = Self(preferred, pid: pid) { return window }
        for attribute in [kAXFocusedWindowAttribute, kAXMainWindowAttribute] {
            if let element = readWindow(application, attribute: attribute as CFString),
               let window = Self(element, pid: pid) { return window }
        }
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(application, kAXWindowsAttribute as CFString, &value) == .success,
              let elements = value as? [AXUIElement] else { return nil }
        return elements.lazy.compactMap { Self($0, pid: pid) }.first
    }

    /// 用窗口标识比对实际键盘焦点，兼容应用重建同一个窗口的辅助功能对象。
    func hasFocus(_ focused: AXUIElement?) -> Bool {
        guard let focused else { return false }
        if CFEqual(element, focused) { return true }
        var focusedID = kCGNullWindowID
        return Self.getWindowID?(focused, &focusedID) == .success && focusedID == id
    }

    /// 用户按键时按进程和窗口请求切换空间。0x200 表示用户发起的切换，只选择指定窗口。
    func switchToSpace(of pid: pid_t) -> Bool {
        guard let setFrontWindow = Self.setFrontWindow, let getProcessSerial = Self.getProcessSerial else { return false }
        var serial = ProcessSerialNumber()
        guard getProcessSerial(pid, &serial) == noErr else { return false }
        return setFrontWindow(&serial, id, 0x200) == .success
    }

    /// 让应用选中并抬起已有窗口，以便键盘输入进入对应的项目或文档。
    func raise() {
        AXUIElementSetAttributeValue(element, kAXMainAttribute as CFString, kCFBooleanTrue)
        AXUIElementPerformAction(element, kAXRaiseAction as CFString)
    }
}
