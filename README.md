# hotKeyApp

给常用 Mac 应用分配全局快捷键，在已运行的应用之间快速切换。

例如，把 `⌘⌥S` 绑定到 Safari，按下时会把正在运行的 Safari 切到前台。开启“再次按下切回”后，再按同一个快捷键即可返回上一个应用。Safari 未运行时，按下快捷键不会启动它。

## 主要功能

- 自定义多组全局快捷键，使用图形界面录制按键和选择应用。
- 激活已经运行的应用。
- 可选的再次按下切回功能，方便在两个应用之间往返。
- 从已安装应用、Dock 和正在运行的应用中选择目标，也支持手动选择 `.app`。
- 支持“飞书会议”等拥有独立应用标识的子应用。
- 菜单栏一键暂停或恢复所有快捷键，配置会保留。
- 可设置登录后自动启动；日常运行只显示菜单栏图标。

## 使用方法

1. 启动 `hotKeyApp.app`，点击菜单栏的键盘图标，打开“设置…”。
2. 点击“添加”，录制含修饰键的快捷键，例如 `⌘⌥S`。
3. 选择目标应用并保存。
4. 当目标应用已运行时，按下快捷键将它切到前台。
5. 按需开启再次按下切回和开机自启动。

已授予 hotKeyApp 辅助功能权限时，快捷键优先恢复上次使用的窗口。窗口位于其他桌面或外接显示器上的其他空间时，快捷键会请求 macOS 切换到该窗口所在的空间。这个行为只作用于 hotKeyApp 的快捷键。

首次启动且没有绑定时，设置窗口会自动打开。可以为浏览器、编辑器、聊天软件等分别设置快捷键。

## 环境与构建

- macOS 13 或更新版本。
- Swift 5.9 或更新版本及 Xcode Command Line Tools。
- 使用系统框架，无第三方包依赖。已授权辅助功能时优先从较早的键盘事件层接收已配置的快捷键，其他情况下通过 Carbon 接收。

在项目目录执行：

```bash
./build_app.sh
```

构建结果位于 `build/hotKeyApp.app`。构建并启动可使用：

```bash
./build_app.sh --run
```

当前脚本保留作者本机的固定安装路径和代码签名身份。签名证书为 `InputHoldSwitcher Local Code Signing`，应用标识为 `com.hotkeyapp.launcher`；缺少原证书时脚本会停止。其他 Mac 需要先适配 [构建脚本](build_app.sh) 中的签名身份及 `INSTALL_PATH`，并长期保持所选身份和安装位置一致。

SwiftPM 缓存位于 `~/Library/Caches/hotKeyApp/SwiftPM`，用于后续增量构建。

## 配置与常见问题

配置保存在 `~/Library/Application Support/hotKeyApp/config.json`。暂停快捷键或退出软件不会删除绑定。

**快捷键没有反应？** 确认目标应用正在运行，检查是否启用了全部快捷键，以及该组合是否与 macOS 或其他软件冲突。

**列表中找不到应用？** 使用“选择其他…”选择 `.app`。子应用也可以先启动或放入 Dock，再回到设置中选择。

**再次按下没有切回？** 确认已开启切回功能，并且之前的前台应用仍在运行。

**跨桌面切换**。在“系统设置 → 隐私与安全性 → 辅助功能”中可为 hotKeyApp 授权。窗口切换使用按需加载的 macOS 私有接口；缺少授权、找不到可用窗口或系统接口不可用时，快捷键会回退到应用级激活。

## 源码导航

- [应用切换](Sources/hotKeyApp/Core/AppLauncher.swift)
- [全局快捷键管理](Sources/hotKeyApp/Core/HotKeyManager.swift)
- [应用选择与绑定界面](Sources/hotKeyApp/UI/BindingEditSheet.swift)
- [配置保存](Sources/hotKeyApp/Core/ConfigStore.swift)
