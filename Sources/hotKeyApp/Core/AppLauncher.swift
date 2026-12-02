import AppKit
import ApplicationServices
import Carbon.HIToolbox

/// 激活已运行的目标应用，或切回上一个前台应用。
/// 监听前台应用变化，维护切回所需的应用历史。
final class AppLauncher {

    static let shared = AppLauncher()

    /// 当前前台 App(除本 App 外)。
    private var currentFrontApp: NSRunningApplication?
    /// 上一个前台 App(用于 toggle 切回)。
    private var previousFrontApp: NSRunningApplication?

    /// 最近一次快捷键请求的进程和按键时间，用于关联前台通知、统计耗时及识别手动切换。
    private var pendingActivation: (processIdentifier: pid_t, eventTime: TimeInterval)?

    /// 记录正在跨桌面的快捷键及目的窗口。桌面动画期间连按同一键时，等待窗口真正获得焦点。
    private var pendingWindowSwitch: (bindingID: String, pid: pid_t, windowID: CGWindowID, eventTime: TimeInterval)?

    /// 保存应用离开前的焦点窗口句柄，切回时抬起同一个窗口；不读取窗口标题或内容。
    /// 最多缓存 16 个进程，系统内存紧张时可自动淘汰，缓存缺失不影响常规应用切换。
    private let focusedWindows = NSCache<NSNumber, AXUIElement>()

    private init() {
        focusedWindows.countLimit = 16
    }

    // MARK: - 前台变化监听

    func startObserving() {
        let nc = NSWorkspace.shared.notificationCenter
        nc.addObserver(self,
                       selector: #selector(activeAppChanged(_:)),
                       name: NSWorkspace.didActivateApplicationNotification,
                       object: nil)
        // 初始化当前前台
        currentFrontApp = NSWorkspace.shared.frontmostApplication
    }

    @objc private func activeAppChanged(_ note: Notification) {
        guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey]
                as? NSRunningApplication else { return }
        recordFrontApplication(app)
    }

    /// 合并前台通知与按键时读取的实时前台状态，避免快速切回时上一应用的记录尚未更新。
    private func recordFrontApplication(_ app: NSRunningApplication) {
        // 忽略本 App(accessory,一般不会成为 frontmost,但保险起见)
        if app.processIdentifier == NSRunningApplication.current.processIdentifier {
            // 打开设置窗口属于手动操作，后续切回不沿用此前缓存的窗口。
            focusedWindows.removeAllObjects()
            return
        }
        let isRequestedActivation = pendingActivation?.processIdentifier == app.processIdentifier
        if let pending = pendingActivation, pending.processIdentifier == app.processIdentifier {
            NSLog("[hotKeyApp] 目标应用已在前台 app=%@ total_ms=%.2f",
                  app.bundleIdentifier ?? "", (GetCurrentEventTime() - pending.eventTime) * 1000)
            pendingActivation = nil
        }
        // 前台变化:旧的 current 变成 previous
        if app != currentFrontApp {
            // 用户手动切换应用后清空快照，防止抬起早于该次手动操作的旧窗口。
            if !isRequestedActivation { focusedWindows.removeAllObjects() }
            previousFrontApp = currentFrontApp
            currentFrontApp = app
        }
    }

    // MARK: - 处理一次快捷键命中

    /// 仅处理已运行的目标应用。目标未运行时直接返回，保留当前窗口和前台切换记录。
    /// 目标已运行时按配置激活或切回，并记录按键投递到系统前台通知的耗时。
    func handle(binding: Binding, toggleEnabled: Bool, eventTime: TimeInterval) {
        guard let running = runningApp(for: binding.target) else { return }
        let trusted = AXIsProcessTrusted()
        let front = NSWorkspace.shared.frontmostApplication
        var focused: AXUIElement?
        if let front {
            recordFrontApplication(front)
            if trusted {
                let element = AXUIElementCreateApplication(front.processIdentifier)
                AXUIElementSetMessagingTimeout(element, 0.01)
                focused = ShortcutWindow.readWindow(element, attribute: kAXFocusedWindowAttribute as CFString)
                if let focused {
                    focusedWindows.setObject(focused, forKey: NSNumber(value: front.processIdentifier))
                }
            }
        }

        if let pending = pendingWindowSwitch, pending.bindingID == binding.id,
           eventTime - pending.eventTime < 1.5 {
            // 确认进程、窗口和可见状态后即可切回；应用没有响应时，超时后允许再次按键重试。
            guard front?.processIdentifier == pending.pid, let focused,
                  let actual = ShortcutWindow(focused, pid: pending.pid),
                  actual.id == pending.windowID, actual.isOnScreen else { return }
        }
        pendingWindowSwitch = nil
        pendingActivation = nil

        let window = targetWindow(for: running, trusted: trusted)
        let isFront = front?.processIdentifier == running.processIdentifier
        if isFront && (window.map { $0.isOnScreen && $0.hasFocus(focused) } ?? true) {
            guard toggleEnabled, let previous = previousFrontApp,
                  previous.processIdentifier != running.processIdentifier, !previous.isTerminated else { return }
            focus(previous, window: targetWindow(for: previous, trusted: trusted), bindingID: binding.id,
                  eventTime: eventTime, restoreFrontmost: trusted)
        } else {
            focus(running, window: window, bindingID: binding.id, eventTime: eventTime, restoreFrontmost: false)
        }
    }

    /// 使用已有辅助功能授权查找窗口。隐藏应用沿用常规唤回行为，缓存失效时重新读取窗口。
    private func targetWindow(for app: NSRunningApplication, trusted: Bool) -> ShortcutWindow? {
        guard trusted, !app.isHidden else { return nil }
        let pid = app.processIdentifier
        let key = NSNumber(value: pid)
        let application = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(application, 0.03)
        let window = ShortcutWindow.find(pid: pid, application: application, preferred: focusedWindows.object(forKey: key))
        if let window {
            focusedWindows.setObject(window.element, forKey: key)
        } else {
            focusedWindows.removeObject(forKey: key)
        }
        return window
    }

    /// 正向激活和切回共用同一窗口选择。跨桌面请求携带窗口标识，同桌面保留快捷激活路径。
    private func focus(_ app: NSRunningApplication, window: ShortcutWindow?, bindingID: String,
                       eventTime: TimeInterval, restoreFrontmost: Bool) {
        let pid = app.processIdentifier
        pendingActivation = (pid, eventTime)
        // 跨桌面和前台应用焦点缺失时，均按窗口标识显式请求键盘焦点。
        if let window, (!window.isOnScreen || app.isActive), window.focus(in: pid) {
            if !window.isOnScreen {
                pendingWindowSwitch = (bindingID, pid, window.id, eventTime)
            }
            NSLog("[hotKeyApp] 请求激活目标窗口 app=%@ window=%u", app.bundleIdentifier ?? "", window.id)
            return
        }
        // 普通的同桌面切入直接激活应用；切回或修复已在前台的窗口焦点时才需要额外置前。
        if restoreFrontmost || app.isActive {
            window?.raise()
        }
        if restoreFrontmost {
            let element = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(element, 0.03)
            if AXUIElementSetAttributeValue(element, kAXFrontmostAttribute as CFString, kCFBooleanTrue) == .success {
                return
            }
        }
        activate(app, eventTime: eventTime)
    }

    /// 优先激活主窗口和键盘焦点窗口，避免每次切换都抬起目标应用的全部窗口。
    /// 请求成功和前台通知都不代表窗口已完成绘制，日志只统计系统投递及激活通知的耗时。
    private func activate(_ app: NSRunningApplication, eventTime: TimeInterval) {
        let requestTime = GetCurrentEventTime()
        let accepted = app.activate(options: [])
        NSLog("[hotKeyApp] 激活请求 app=%@ dispatch_ms=%.2f request_ms=%.2f accepted=%d",
              app.bundleIdentifier ?? "", (requestTime - eventTime) * 1000,
              (GetCurrentEventTime() - requestTime) * 1000, accepted)
        if !accepted {
            pendingActivation = nil
        }
    }

    /// 按应用标识或应用包路径匹配有效进程，跳过已退出但尚留在系统列表中的实例。
    private func runningApp(for target: AppTarget) -> NSRunningApplication? {
        // 1) 优先用 bundle id
        if let bid = target.bundleIdentifier, !bid.isEmpty {
            let matches = NSRunningApplication
                .runningApplications(withBundleIdentifier: bid)
            if let first = matches.first(where: { !$0.isTerminated }) { return first }
        }
        // 2) 回退:按可执行 bundleURL 路径匹配
        if let path = target.path, !path.isEmpty {
            let url = URL(fileURLWithPath: path)
            for app in NSWorkspace.shared.runningApplications {
                if !app.isTerminated, app.bundleURL == url { return app }
            }
        }
        return nil
    }
}
