import AppKit
import ApplicationServices
import Carbon.HIToolbox

/// 负责:打开未运行的 App、激活已运行的 App、toggle 切回上一个 App。
/// 同时监听前台 App 变化以维护「上一个前台 App」。
final class AppLauncher {

    static let shared = AppLauncher()

    /// 当前前台 App(除本 App 外)。
    private var currentFrontApp: NSRunningApplication?
    /// 上一个前台 App(用于 toggle 切回)。
    private var previousFrontApp: NSRunningApplication?

    /// 最近一次快捷键请求的进程和按键时间，用于关联前台通知、统计耗时及识别手动切换。
    private var pendingActivation: (processIdentifier: pid_t, eventTime: TimeInterval)?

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
        // 忽略本 App(accessory,一般不会成为 frontmost,但保险起见)
        if app.processIdentifier == NSRunningApplication.current.processIdentifier {
            // 打开设置窗口属于手动操作，后续切回不沿用此前缓存的窗口。
            focusedWindows.removeAllObjects()
            return
        }
        let isRequestedActivation = pendingActivation?.processIdentifier == app.processIdentifier
        if let pending = pendingActivation, pending.processIdentifier == app.processIdentifier {
            NSLog("[hotKeyApp] 收到前台通知 app=%@ total_ms=%.2f",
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

    /// 根据绑定执行打开、激活或切回，并记录按键投递到系统前台通知的耗时。
    func handle(binding: Binding, toggleEnabled: Bool, eventTime: TimeInterval) {
        pendingActivation = nil
        rememberFrontWindow()
        let target = binding.target

        // 先尝试找到正在运行的目标实例。
        if let running = runningApp(for: target) {
            let isFront = running.isActive

            if isFront {
                // 已在最前台
                if toggleEnabled, let prev = previousFrontApp,
                   prev.processIdentifier != running.processIdentifier,
                   !prev.isTerminated {
                    restorePreviousApplication(prev, eventTime: eventTime)
                }
                // toggle 关闭时:什么都不做
            } else {
                activate(running, eventTime: eventTime)
            }
            return
        }

        // 未运行 → 打开
        launch(target: target)
    }

    // MARK: - 定位运行中的 App

    /// 已授权时记录当前应用的焦点窗口，用于恢复用户实际离开的窗口。
    /// 单次系统通信设置 10 毫秒超时；未授权、无窗口或读取失败时直接跳过，不阻塞基础功能。
    private func rememberFrontWindow() {
        guard AXIsProcessTrusted(), let front = NSWorkspace.shared.frontmostApplication else { return }
        let element = AXUIElementCreateApplication(front.processIdentifier)
        AXUIElementSetMessagingTimeout(element, 0.01)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXFocusedWindowAttribute as CFString,
                                           &value) == .success,
              let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return }
        let window = unsafeBitCast(value, to: AXUIElement.self)
        AXUIElementSetMessagingTimeout(window, 0.03)
        focusedWindows.setObject(window, forKey: NSNumber(value: front.processIdentifier))
    }

    /// 切回前按进程标识重新取得上一应用；已有辅助功能授权时，直接请求它恢复前台状态。
    /// 先准备离开前的焦点窗口，再请求应用恢复前台状态，避免切换过程中才等待窗口处理置前请求。
    /// 窗口控制不读取窗口内容；设置通信超时，失败则常规激活，关闭或失效的窗口会从缓存移除。
    /// 未授权时不弹出权限请求，继续支持原有的不需要辅助功能授权的快捷键切换。
    private func restorePreviousApplication(_ previous: NSRunningApplication,
                                            eventTime: TimeInterval) {
        guard let app = NSRunningApplication(processIdentifier: previous.processIdentifier),
              !app.isTerminated else { return }
        if AXIsProcessTrusted() {
            let element = AXUIElementCreateApplication(app.processIdentifier)
            AXUIElementSetMessagingTimeout(element, 0.03)
            pendingActivation = (app.processIdentifier, eventTime)
            let requestTime = GetCurrentEventTime()
            let key = NSNumber(value: app.processIdentifier)
            if let window = focusedWindows.object(forKey: key) {
                let windowStatus = AXUIElementPerformAction(window, kAXRaiseAction as CFString)
                NSLog("[hotKeyApp] 原窗口置前 app=%@ status=%d",
                      app.bundleIdentifier ?? "", windowStatus.rawValue)
                if windowStatus != .success { focusedWindows.removeObject(forKey: key) }
            }
            let status = AXUIElementSetAttributeValue(element, kAXFrontmostAttribute as CFString,
                                                       kCFBooleanTrue)
            NSLog("[hotKeyApp] 窗口切回 app=%@ dispatch_ms=%.2f request_ms=%.2f status=%d",
                  app.bundleIdentifier ?? "", (requestTime - eventTime) * 1000,
                  (GetCurrentEventTime() - requestTime) * 1000, status.rawValue)
            if status == .success { return }
        }
        activate(app, eventTime: eventTime)
    }

    /// 优先激活主窗口和键盘焦点窗口，避免每次切换都抬起目标应用的全部窗口。
    /// 请求成功和前台通知都不代表窗口已完成绘制，日志只统计系统投递及激活通知的耗时。
    private func activate(_ app: NSRunningApplication, eventTime: TimeInterval) {
        pendingActivation = (app.processIdentifier, eventTime)
        let requestTime = GetCurrentEventTime()
        let accepted = app.activate(options: [])
        NSLog("[hotKeyApp] 激活请求 app=%@ dispatch_ms=%.2f request_ms=%.2f accepted=%d",
              app.bundleIdentifier ?? "", (requestTime - eventTime) * 1000,
              (GetCurrentEventTime() - requestTime) * 1000, accepted)
        if !accepted {
            pendingActivation = nil
        }
    }

    private func runningApp(for target: AppTarget) -> NSRunningApplication? {
        // 1) 优先用 bundle id
        if let bid = target.bundleIdentifier, !bid.isEmpty {
            let matches = NSRunningApplication
                .runningApplications(withBundleIdentifier: bid)
            if let first = matches.first { return first }
        }
        // 2) 回退:按可执行 bundleURL 路径匹配
        if let path = target.path, !path.isEmpty {
            let url = URL(fileURLWithPath: path)
            for app in NSWorkspace.shared.runningApplications {
                if app.bundleURL == url { return app }
            }
        }
        return nil
    }

    // MARK: - 打开未运行的 App

    private func launch(target: AppTarget) {
        let url = resolveAppURL(for: target)
        guard let appURL = url else {
            NSLog("[hotKeyApp] 找不到目标 App: \(target)")
            return
        }
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        NSWorkspace.shared.openApplication(at: appURL, configuration: config) { _, error in
            if let error = error {
                NSLog("[hotKeyApp] 打开 App 失败: \(error)")
            }
        }
    }

    /// 解析目标 App 的磁盘 URL:优先 bundle id,回退 path。
    private func resolveAppURL(for target: AppTarget) -> URL? {
        if let bid = target.bundleIdentifier, !bid.isEmpty,
           let url = NSWorkspace.shared
            .urlForApplication(withBundleIdentifier: bid) {
            return url
        }
        if let path = target.path, !path.isEmpty {
            let url = URL(fileURLWithPath: path)
            if FileManager.default.fileExists(atPath: path) {
                return url
            }
        }
        return nil
    }
}
