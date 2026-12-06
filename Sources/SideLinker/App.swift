import AppKit
import Carbon.HIToolbox
import SwiftUI
import ServiceManagement
import UserNotifications

enum VirtualSingleScreenPolicy {
    static func shouldEnter(enabled: Bool, hasScreen: Bool, needsReapply: Bool) -> Bool {
        enabled && (!hasScreen || needsReapply)
    }
}

/// 菜单栏 App：无屏时自动连随航；可随时手动切换虚拟单屏并恢复原显示布局
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let defaults = UserDefaults.standard
    private let work = DispatchQueue(label: "sidelinker.work") // 显示配置和随航连接都会阻塞等待，串行放在这里
    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private var remoteWatchers: [any RemoteSessionWatcher] = []
    private var remoteRestore = RemoteRestoreSchedule(grace: 10)
    private var remoteEnabled = false
    private var remoteScreen: VirtualScreen?
    private var remoteNeedsReapply = false // 恢复途中重新开启且恢复被锁屏打断：解锁后重新应用单屏
    private var postRestoreGuard: PostRestoreGuard? // 退出单屏后短时防止系统异步改动分辨率
    private var busy = false // 显示配置切换中，暂停自动判断
    private var sigterm: DispatchSourceSignal?

    /// 单屏是否在生效：虚拟屏还在，或物理屏还关着（例如 App 崩溃后重启）
    private var remoteApplied: Bool { remoteScreen != nil || Displays.hasSavedLayout }

    // 便携随航状态
    private var portable = false
    private var baseline: Set<CGDirectDisplayID> = [] // 进入时已有的显示器：真实无屏时为空，调试模式下是本机物理屏
    private var dummy: VirtualScreen?
    private var sidecarDisplay: CGDirectDisplayID?
    private var portableSince = Date()
    private var nextAttempt = Date.distantPast
    private var connecting = false
    private var disconnecting = false // connecting 为真时，正在做的是断开
    private var sidecarAttempt: SettingsModel.Attempt? // 最近一次连接尝试，自动和手动都记
    private var manualDisconnect = false // 用户在无显示器时主动断开随航：不再自动重连，直到有显示器或用户再次连接

    private let model = SettingsModel()
    private var settingsWindow: NSWindow?
    private var tourWindow: NSWindow?
    private var previousApp: NSRunningApplication? // 打开菜单前处于前台的 App
    private var hotKey: EventHotKeyRef?
    private var hotKeyRegistered = false
    static let restoreShortcut = "⌃⌥⌘R"

    private let customSizesKey = "customScreenSizes"

    private var customScreenSizes: [ScreenSize] {
        get {
            guard let data = defaults.data(forKey: customSizesKey),
                  let decoded = try? JSONDecoder().decode([ScreenSize].self, from: data) else { return [] }
            return decoded
        }
        set {
            if let data = try? JSONEncoder().encode(newValue) {
                defaults.set(data, forKey: customSizesKey)
            }
        }
    }

    /// 虚拟屏的尺寸，在设置窗口里选
    private var screenSize: ScreenSize {
        get { ScreenSize.from(id: defaults.string(forKey: "screenSize"), custom: customScreenSizes) }
        set { defaults.set(newValue.id, forKey: "screenSize") }
    }
    private var activeSize: ScreenSize? // 开启虚拟单屏显示时虚拟屏的尺寸

    private var autoEnabled: Bool {
        get { !defaults.bool(forKey: "autoDisabled") }
        set { defaults.set(!newValue, forKey: "autoDisabled") }
    }

    private var crossDeskAutoRestore: Bool {
        get { defaults.object(forKey: "crossDeskAutoRestore") as? Bool ?? true }
        set { defaults.set(newValue, forKey: "crossDeskAutoRestore") }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        if let id = Bundle.main.bundleIdentifier, NSRunningApplication.runningApplications(withBundleIdentifier: id).count > 1 {
            exit(0)
        }
        Log.write("启动")
        LoginItem.migrate()
        bindModel()
        registerRestoreShortcut()
        HangGuard.start()
        refreshIcon()
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu
        if Bundle.main.bundleIdentifier != nil {
            UNUserNotificationCenter.current().requestAuthorization(options: [.alert]) { _, _ in }
        }

        // launchd 停止 App 时也先恢复显示器
        signal(SIGTERM, SIG_IGN)
        sigterm = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        sigterm?.setEventHandler { NSApp.terminate(nil) }
        sigterm?.resume()

        let crossDesk = CrossDeskLogWatcher()
        crossDesk.onEvent = { [weak self] event in self?.handleRemoteSession(event) }
        remoteWatchers = [crossDesk]
        remoteWatchers.forEach { $0.start() }

        // 上次异常退出时物理屏可能还关着：remoteApplied 为真，tickRemote 会恢复物理屏
        Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            self?.tickRemote()
        }
        Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            self?.evaluatePortable()
            self?.refreshIcon()
            self?.publish()
        }
        if !defaults.bool(forKey: "tourShown") { showTour() }
    }

    /// 在启动台或「应用程序」里再次打开 SideLinker 时显示设置窗口
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showSettings()
        return false
    }

    func applicationWillTerminate(_ notification: Notification) {
        Log.write("退出")
        var screen = remoteScreen
        remoteScreen = nil
        work.sync {
            if Displays.hasSavedLayout || screen != nil { _ = Displays.restore(releasing: &screen) }
        }
    }

    // MARK: 虚拟单屏

    /// 每 2 秒对齐一次：用户可随时更改开关请求；显示事务串行收尾，锁屏时等解锁后再补做
    private func tickRemote() {
        let now = Date()
        if remoteRestore.due(now: now), remoteEnabled {
            remoteEnabled = false
            Log.write("CrossDesk 会话未重连，自动恢复物理显示器")
        }
        let locked = Session.isLocked
        guard !busy, !locked else {
            if settingsWindow?.isVisible == true { publish() }
            return
        }
        if VirtualSingleScreenPolicy.shouldEnter(enabled: remoteEnabled, hasScreen: remoteScreen != nil, needsReapply: remoteNeedsReapply) {
            // 随航连接/断开正在后台队列执行时等它收尾再切单屏，避免队列交错
            if !connecting { enterRemote() }
        } else if !remoteEnabled && remoteApplied {
            exitRemote()
        } else if !remoteEnabled && !portable && Displays.pendingReady() {
            restorePendingDisplays()
        } else if !remoteEnabled, var guardState = postRestoreGuard {
            let mismatched = Displays.mismatchedRows(in: guardState.rows)
            let decision = guardState.evaluate(locked: locked, hasMismatch: !mismatched.isEmpty, now: now)
            switch decision {
            case .wait:
                postRestoreGuard = guardState
            case .reapply:
                postRestoreGuard = guardState
                reapplyPostRestore(mismatched)
            case .clear:
                postRestoreGuard = nil
            }
        }
        if settingsWindow?.isVisible == true { publish() }
    }

    private func handleRemoteSession(_ event: RemoteSessionEvent) {
        switch event {
        case .connected:
            let wasPending = remoteRestore.restoreAt != nil
            remoteRestore.connected()
            if wasPending { Log.write("CrossDesk 已重新连接，取消自动恢复") }
        case .disconnected:
            guard crossDeskAutoRestore, remoteEnabled else { return }
            let wasPending = remoteRestore.restoreAt != nil
            remoteRestore.disconnected(remoteEnabled: remoteEnabled, now: Date())
            if !wasPending, remoteRestore.restoreAt != nil {
                Log.write("CrossDesk 最后控制端已断开，将在 \(Int(remoteRestore.grace)) 秒后恢复物理显示器")
            }
        }
    }

    /// 单屏结束时没接回的显示器后来接上了：按记录还原它的位置和分辨率
    private func restorePendingDisplays() {
        busy = true
        work.async {
            Displays.restorePending()
            DispatchQueue.main.async {
                self.busy = false
                if self.settingsWindow?.isVisible == true { self.publish() }
            }
        }
    }

    private func enterRemote() {
        postRestoreGuard = nil
        let existingScreen = remoteNeedsReapply ? remoteScreen : nil
        let size = existingScreen == nil ? screenSize : (activeSize ?? screenSize)
        let physicalIDs = Displays.online().filter { $0 != dummy?.id && $0 != remoteScreen?.id }
        let modes = Displays.modeSnapshots(of: physicalIDs)
        leavePortable()
        let screen: VirtualScreen
        if let existingScreen {
            screen = existingScreen
        } else {
            guard let created = VirtualScreen(name: "SideLinker 虚拟显示器", width: UInt32(size.width), height: UInt32(size.height),
                                              ppi: 264, productID: 1) else {
                remoteEnabled = false
                remoteNeedsReapply = false
                Log.write("虚拟显示器创建失败")
                notify("虚拟显示器创建失败")
                return
            }
            screen = created
        }
        remoteNeedsReapply = false
        remoteScreen = screen
        activeSize = size
        busy = true
        Log.write("\(existingScreen == nil ? "开启" : "重新应用")单屏显示：\(size.summary)")
        work.async {
            let allOff = Displays.enterSingleScreen(screen, modes: modes)
            DispatchQueue.main.async {
                self.busy = false
                self.refreshIcon()
                self.publish()
                self.syncOpenMenu()
                if !allOff {
                    Log.write("部分显示器无法停用，已改为镜像显示")
                    self.notify("部分显示器无法停用，已改为镜像显示")
                }
            }
        }
    }

    private func exitRemote() {
        var screen = remoteScreen
        remoteScreen = nil
        remoteNeedsReapply = false
        busy = true
        work.async {
            let (restored, expected) = Displays.restore(releasing: &screen)
            DispatchQueue.main.async {
                self.busy = false
                guard restored else {
                    Log.write("恢复物理显示器时处于锁屏，解锁后按最新开关请求重试")
                    self.remoteScreen = screen // 恢复途中被锁屏：留着虚拟屏，解锁后按最新请求恢复或重进单屏
                    self.remoteNeedsReapply = true
                    self.publish()
                    self.syncOpenMenu()
                    return
                }
                Log.write("已恢复物理显示器")
                self.activeSize = nil
                if !expected.isEmpty {
                    self.postRestoreGuard = PostRestoreGuard(rows: expected, now: Date())
                }
                self.refreshIcon()
                self.publish()
                self.syncOpenMenu()
            }
        }
    }

    /// 退出单屏后若分辨率被系统异步顶回默认模式，重新按原记录还原
    private func reapplyPostRestore(_ mismatched: [[Int]]) {
        guard !mismatched.isEmpty else { return }
        Log.write("检测到恢复后显示器分辨率偏移，重新还原：\(mismatched.map { $0[0] })")
        busy = true
        work.async {
            Displays.applyLayout(mismatched)
            DispatchQueue.main.async {
                self.busy = false
                if self.settingsWindow?.isVisible == true { self.publish() }
            }
        }
    }

    // MARK: 便携随航

    private func evaluatePortable() {
        // 虚拟单屏关掉的物理屏不算「没有显示器」
        guard !busy, !connecting, !remoteEnabled, !remoteApplied else { return }
        let sidecarOn = !Sidecar.connected().isEmpty
        let displays = Set(Displays.online()).subtracting([dummy?.id, remoteScreen?.id].compactMap { $0 })
        if manualDisconnect {
            if portable { leavePortable() }
            if !displays.isEmpty { manualDisconnect = false }
            return
        }

        guard portable else {
            // 随航未连接，且除本 App 的虚拟屏外没有任何显示器
            if autoEnabled, !sidecarOn, displays.isEmpty || defaults.bool(forKey: "debugForcePortable") {
                enterPortable(baseline: displays)
            }
            return
        }
        let extra = displays.subtracting(baseline).subtracting([sidecarDisplay].compactMap { $0 })
        if sidecarOn {
            if sidecarDisplay == nil, extra.count == 1, let id = extra.first {
                // 随航刚连上：占位屏改为它的镜像，iPad 成为唯一屏幕
                sidecarDisplay = id
                if let dummyID = dummy?.id { work.async { Displays.mirror(dummyID, of: id) } }
            } else if sidecarDisplay != nil, !extra.isEmpty {
                leavePortable() // 接上了物理显示器
            }
            return
        }
        if sidecarDisplay != nil {
            // 随航断开：占位屏顶上，10 秒后重连
            sidecarDisplay = nil
            nextAttempt = Date() + 10
            if let dummyID = dummy?.id { work.async { Displays.mirror(dummyID, of: kCGNullDirectDisplay) } }
        }
        if !extra.isEmpty {
            leavePortable()
        } else if Date() >= nextAttempt {
            connectSidecar()
        }
    }

    private func enterPortable(baseline: Set<CGDirectDisplayID>) {
        portable = true
        self.baseline = baseline
        portableSince = Date()
        nextAttempt = .distantPast
        // 原作者发现完全无屏时随航不稳定，先放一块占位屏；实测不需要可用 noDummy 关掉
        if !defaults.bool(forKey: "noDummy") {
            dummy = VirtualScreen(name: "SideLinker 占位屏", width: 1920, height: 1080, ppi: 92, productID: 2)
        }
        evaluatePortable()
    }

    private func leavePortable() {
        portable = false
        baseline = []
        sidecarDisplay = nil
        dummy = nil
    }

    /// 按「上次连上的设备优先」依次尝试
    private func connectSidecar() {
        connecting = true
        let preferred = defaults.string(forKey: "preferredDevice")
        work.async {
            let all = Sidecar.devices()
            let ordered = all.filter { Sidecar.identifier($0) == preferred } + all.filter { Sidecar.identifier($0) != preferred }
            let connected = Sidecar.connectFirst(of: ordered)
            DispatchQueue.main.async {
                self.connecting = false
                // 前 2 分钟每 5 秒重试，之后每 30 秒
                self.nextAttempt = Date() + (Date().timeIntervalSince(self.portableSince) < 120 ? 5 : 30)
                Log.write(connected.map { "随航已连接：\(Sidecar.name($0))" } ?? "随航连接失败，稍后重试")
                self.recordSidecarAttempt(ok: connected != nil)
                if connected == nil, self.sidecarAttempt?.failures == 3 { // 每轮失败只提醒一次
                    self.notify("随航已连续 3 次连接失败。请检查：Mac 和 iPad 登录同一 Apple 账户，两台设备都打开 Wi-Fi、蓝牙和接力，iPad 关闭个人热点并保持解锁、靠近 Mac。")
                }
                if let connected {
                    self.defaults.set(Sidecar.identifier(connected), forKey: "preferredDevice")
                    self.notify("随航已连接：\(Sidecar.name(connected))")
                    if !self.remoteEnabled && !self.remoteApplied { self.evaluatePortable() }
                    self.refreshIcon()
                }
                if self.remoteEnabled && self.remoteScreen == nil { self.tickRemote() }
            }
        }
    }

    // MARK: 菜单

    private enum State { case remote, restoring, sidecar(String), connecting, waiting, idle }

    private func currentState() -> State {
        if remoteEnabled || remoteApplied { return remoteEnabled ? .remote : .restoring }
        if let device = Sidecar.connected().first { return .sidecar(Sidecar.name(device)) }
        if connecting { return .connecting }
        return portable ? .waiting : .idle
    }

    private func refreshIcon() {
        let name: String
        switch currentState() {
        case .remote, .restoring: name = "rectangle.inset.filled"
        case .sidecar: name = "ipad.landscape.badge.play"
        case .connecting, .waiting: name = "ipad.and.arrow.forward"
        case .idle: name = "ipad.landscape"
        }
        // SF Symbol 的外框带留白，按 17pt 字号、中等粗细绘制，和菜单栏其他图标观感一致
        guard let image = NSImage(systemSymbolName: name, accessibilityDescription: "SideLinker")?
            .withSymbolConfiguration(.init(pointSize: 17, weight: .medium)) else { return }
        image.isTemplate = true
        statusItem.button?.image = image
    }

    /// 第一组列出随航连接和虚拟单屏状态；下方可随时切换虚拟单屏。
    /// 可点的是「虚拟单屏显示」「设置…」和「退出」
    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        refreshIcon()
        publish()

        let sidecar = model.sidecarDevices.filter(\.connected)
        var status: [NSMenuItem] = []
        if !sidecar.isEmpty { status.append(info("随航已连接", symbol: "ipad.landscape.badge.play")) }
        if remoteApplied {
            status.append(info(remoteEnabled ? "正在使用虚拟单屏显示" : "正在恢复物理显示器",
                               detail: Session.isLocked && !remoteEnabled ? "将在解锁后继续" : "",
                               symbol: "rectangle.inset.filled"))
        } else if remoteEnabled {
            status.append(info("正在开启虚拟单屏显示", symbol: "rectangle.inset.filled"))
        }
        if status.isEmpty {
            let failures = sidecarAttempt?.failures ?? 0
            status.append(info(connecting ? (disconnecting ? "正在断开随航…" : "正在连接随航…") : portable ? "正在等待 iPad" : "未建立连接",
                               detail: portable && !connecting && failures > 0 ? "已连续失败 \(failures) 次，将自动重试" : ""))
        }
        status.first?.tag = 1
        status.forEach(menu.addItem)

        menu.addItem(.separator())
        menu.addItem(.sectionHeader(title: connecting ? "随航 · " + (disconnecting ? "正在断开…" : "正在连接…")
                                    : sidecar.isEmpty ? "随航 · 未连接" : "随航 · 已连接"))
        // 单屏显示期间物理屏已停用，此时再接随航会打乱恢复，不提供操作
        for device in model.sidecarDevices {
            let item = NSMenuItem(title: (device.connected ? "断开 " : "连接 ") + device.name,
                                  action: #selector(sidecarItemClicked(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = device.id
            item.isEnabled = !connecting && !remoteApplied
            item.image = NSImage(systemSymbolName: device.connected ? "ipad.landscape.badge.play" : "ipad.landscape", accessibilityDescription: nil)
            menu.addItem(item)
        }

        menu.addItem(.separator())
        menu.addItem(.sectionHeader(title: "虚拟显示"))
        let toggle = NSMenuItem()
        toggle.tag = 2
        toggle.view = SwitchRow(title: "虚拟单屏显示", detail: (activeSize ?? screenSize).summary,
                                symbol: "rectangle.inset.filled", on: remoteEnabled, enabled: true,
                                target: self, action: #selector(toggleRemote))
        menu.addItem(toggle)

        menu.addItem(.separator())
        let settings = NSMenuItem(title: "设置…", action: #selector(showSettings), keyEquivalent: ",")
        settings.target = self
        menu.addItem(settings)
        menu.addItem(NSMenuItem(title: "退出 SideLinker", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
    }

    /// 和控制中心一样，拨动开关后菜单保持打开，原地刷新内容
    /// 菜单栏 App 不在前台时，菜单里的开关按非活跃窗口绘制成灰色。打开菜单时临时切到前台，关闭后还给原来的 App
    func menuWillOpen(_ menu: NSMenu) {
        let front = NSWorkspace.shared.frontmostApplication
        previousApp = front == .current ? nil : front
        NSApp.activate(ignoringOtherApps: true)
    }

    func menuDidClose(_ menu: NSMenu) {
        let app = previousApp
        previousApp = nil
        // 菜单项的动作在关闭后才执行：点了「设置…」时保持在前台
        DispatchQueue.main.async { if self.settingsWindow?.isKeyWindow != true { app?.activate() } }
    }

    @objc private func sidecarItemClicked(_ item: NSMenuItem) {
        if let id = item.representedObject as? String { toggleSidecar(id) }
    }

    /// 手动连接或断开一台 iPad 的随航。连接和断开都会阻塞，放在后台队列
    private func recordSidecarAttempt(ok: Bool) {
        sidecarAttempt = .init(date: Date(), ok: ok, failures: ok ? 0 : (sidecarAttempt?.failures ?? 0) + 1)
    }

    private func toggleSidecar(_ id: String) {
        guard !connecting, !remoteApplied, let device = Sidecar.devices().first(where: { Sidecar.identifier($0) == id }) else { return }
        let name = Sidecar.name(device)
        let wasConnected = Sidecar.connected().contains { Sidecar.identifier($0) == id }
        connecting = true
        disconnecting = wasConnected
        manualDisconnect = wasConnected
        Log.write("手动\(wasConnected ? "断开" : "连接")随航：\(name)")
        refreshIcon()
        work.async {
            let ok = wasConnected ? Sidecar.disconnect(device) : Sidecar.connectFirst(of: [device]) != nil
            DispatchQueue.main.async {
                self.connecting = false
                self.disconnecting = false
                if !wasConnected { self.recordSidecarAttempt(ok: ok) }
                if !ok {
                    Log.write("手动\(wasConnected ? "断开" : "连接")随航失败：\(name)")
                    self.notify("\(wasConnected ? "断开" : "连接")随航失败：\(name)")
                } else if !wasConnected {
                    self.defaults.set(id, forKey: "preferredDevice")
                }
                self.refreshIcon()
                self.publish()
                if self.remoteEnabled && self.remoteScreen == nil { self.tickRemote() }
            }
        }
    }

    @objc private func toggleRemote() {
        model.toggleRemote()
        syncOpenMenu()
    }

    /// 菜单展开期间就地同步开关和状态行，避免 removeAllItems() 销毁交互中的 SwitchRow
    private func syncOpenMenu() {
        guard let menu = statusItem.menu else { return }
        if let statusItem = menu.item(withTag: 1) {
            if remoteApplied {
                statusItem.title = remoteEnabled ? "正在使用虚拟单屏显示" : "正在恢复物理显示器"
                if #available(macOS 14.4, *) {
                    statusItem.subtitle = Session.isLocked && !remoteEnabled ? "将在解锁后继续" : ""
                }
            } else {
                statusItem.title = remoteEnabled ? "正在开启虚拟单屏显示" : model.sidecarDevices.contains(where: \.connected) ? "随航已连接" : "未建立连接"
                if #available(macOS 14.4, *) { statusItem.subtitle = "" }
            }
        }
        if let row = menu.item(withTag: 2)?.view as? SwitchRow {
            row.update(on: remoteEnabled, enabled: true)
        }
        for item in menu.items where item.representedObject is String {
            item.isEnabled = !connecting && !remoteApplied
        }
    }

    /// 不可点的信息行
    private func info(_ title: String, detail: String = "", symbol: String? = nil) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        if let symbol { item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil) }
        if #available(macOS 14.4, *), !detail.isEmpty { item.subtitle = detail }
        return item
    }

    // MARK: 设置窗口

    @objc private func showSettings() {
        if settingsWindow == nil {
            let window = NSWindow(contentViewController: NSHostingController(rootView: SettingsView(model: model)))
            window.title = "SideLinker 设置"
            window.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
            window.isReleasedWhenClosed = false
            window.titlebarAppearsTransparent = true
            window.titleVisibility = .hidden
            window.setContentSize(NSSize(width: 700, height: 520))
            window.center()
            settingsWindow = window
        }
        publish()
        // LSUIElement 应用从菜单栏打开窗口时，需要显式置前，否则会被其他 App 的窗口挡住
        NSApp.activate(ignoringOtherApps: true)
        settingsWindow?.makeKeyAndOrderFront(nil)
    }

    /// 功能介绍：首次启动时显示，之后可在设置的「通用」中再次打开
    private func showTour() {
        defaults.set(true, forKey: "tourShown")
        if tourWindow == nil {
            let window = NSWindow(contentViewController: NSHostingController(rootView: TourView(model: model) { [weak self] in
                self?.tourWindow?.close()
            }))
            window.styleMask = [.titled, .closable, .fullSizeContentView]
            window.isReleasedWhenClosed = false
            window.titlebarAppearsTransparent = true
            window.titleVisibility = .hidden
            window.center()
            tourWindow = window
        }
        publish()
        NSApp.activate(ignoringOtherApps: true)
        tourWindow?.makeKeyAndOrderFront(nil)
    }

    /// 把当前状态写进设置窗口的模型
    private func publish() {
        // SidecarCore 每次调用 devices/connectedDevices 可能返回新对象实例，不能用引用比较，用 identifier 匹配
        let connectedIDs = Set(Sidecar.connected().map { Sidecar.identifier($0) })
        // 只在值变化时赋值：每次赋值都会让设置窗口整页重新布局
        update(\.sidecarDevices, Sidecar.devices().map {
            .init(id: Sidecar.identifier($0), name: Sidecar.name($0), connected: connectedIDs.contains(Sidecar.identifier($0)))
        })
        update(\.autoConnect, autoEnabled)
        update(\.sidecarBusy, connecting || remoteApplied)
        update(\.sidecarAttempt, sidecarAttempt)
        update(\.remoteActive, remoteEnabled)
        update(\.crossDeskAutoRestore, crossDeskAutoRestore)
        update(\.activeSize, activeSize)
        update(\.busy, busy || (remoteApplied && !remoteEnabled) || (remoteEnabled && remoteScreen == nil))
        update(\.customScreenSizes, customScreenSizes)
        update(\.screenSize, screenSize)
        update(\.launchAtLogin, LoginItem.isEnabled)
        update(\.restoreShortcutAvailable, hotKeyRegistered)
    }

    private func update<T: Equatable>(_ key: ReferenceWritableKeyPath<SettingsModel, T>, _ value: T) {
        if model[keyPath: key] != value { model[keyPath: key] = value }
    }

    /// 全局快捷键 ⌃⌥⌘R：单屏开启时物理屏全关、菜单栏在看不见的虚拟屏上，在 Mac 前可以盲按恢复。
    /// Carbon 热键不需要辅助功能权限
    private func registerRestoreShortcut() {
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, _, context in
            guard let context else { return noErr }
            let app = Unmanaged<AppDelegate>.fromOpaque(context).takeUnretainedValue()
            DispatchQueue.main.async { app.emergencyRestore() }
            return noErr
        }, 1, &spec, Unmanaged.passUnretained(self).toOpaque(), nil)
        let id = EventHotKeyID(signature: OSType(0x534C_4E4B), id: 1) // 'SLNK'
        let status = RegisterEventHotKey(UInt32(kVK_ANSI_R), UInt32(controlKey | optionKey | cmdKey), id,
                                         GetApplicationEventTarget(), 0, &hotKey)
        hotKeyRegistered = status == noErr
        if !hotKeyRegistered { Log.write("紧急恢复快捷键注册失败：\(status)") }
    }

    private func emergencyRestore() {
        Log.write("按下紧急恢复快捷键")
        guard remoteEnabled || remoteApplied else { return }
        remoteEnabled = false
        remoteRestore.cancel()
        tickRemote() // 正在切换时由下一次轮询执行恢复
        refreshIcon()
        publish()
    }

    private func bindModel() {
        model.setAutoConnect = { [weak self] on in
            guard let self else { return }
            autoEnabled = on
            if !on { leavePortable() }
            publish()
        }
        model.toggleSidecar = { [weak self] id in self?.toggleSidecar(id) }
        model.toggleRemote = { [weak self] in
            guard let self else { return }
            // 事务执行期间也允许反向选择，当前事务结束后由 tickRemote 对齐最新请求
            remoteRestore.cancel()
            if remoteEnabled {
                Log.write("手动关闭单屏显示")
                remoteEnabled = false
            } else {
                remoteEnabled = true
            }
            tickRemote()
            refreshIcon()
            publish()
        }
        model.showTour = { [weak self] in self?.showTour() }
        model.setCrossDeskAutoRestore = { [weak self] on in
            guard let self else { return }
            crossDeskAutoRestore = on
            if !on { remoteRestore.cancel() }
            publish()
        }
        model.setScreenSize = { [weak self] size in
            guard let self else { return }
            screenSize = size
            publish()
        }
        model.addCustomScreenSize = { [weak self] size in
            guard let self else { return }
            var list = customScreenSizes
            list.append(size)
            customScreenSizes = list
            screenSize = size
            publish()
        }
        model.removeCustomScreenSize = { [weak self] id in
            guard let self else { return }
            var list = customScreenSizes
            list.removeAll { $0.id == id }
            customScreenSizes = list
            if defaults.string(forKey: "screenSize") == id {
                screenSize = .standard
            }
            publish()
        }
        model.setLaunchAtLogin = { [weak self] on in
            guard let self else { return }
            do {
                if on { try LoginItem.enable() } else { try LoginItem.disable() }
            } catch {
                notify("设置登录时启动失败：\(error.localizedDescription)")
            }
            publish()
        }
    }

    private func notify(_ text: String) {
        guard Bundle.main.bundleIdentifier != nil else { print(text); return }
        let content = UNMutableNotificationContent()
        content.title = "SideLinker"
        content.body = text
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
    }
}

/// 菜单里的开关行：图标、标题（可带副标题）和右侧的滑动开关，样式参照控制中心
private final class SwitchRow: NSView {
    private let icon: NSImageView
    private let name: NSTextField
    private let toggle = NSSwitch()

    init(title: String, detail: String?, symbol: String, on: Bool, enabled: Bool, target: AnyObject, action: Selector) {
        icon = NSImageView(image: NSImage(systemSymbolName: symbol, accessibilityDescription: nil) ?? NSImage())
        name = NSTextField(labelWithString: title)
        super.init(frame: NSRect(x: 0, y: 0, width: 260, height: detail == nil ? 28 : 40))
        autoresizingMask = .width // 跟随菜单宽度

        icon.contentTintColor = enabled ? .labelColor : .disabledControlTextColor
        name.font = .menuFont(ofSize: 0)
        name.textColor = enabled ? .labelColor : .disabledControlTextColor
        let texts = NSStackView(views: [name])
        texts.orientation = .vertical
        texts.alignment = .leading
        texts.spacing = 1
        if let detail {
            let sub = NSTextField(labelWithString: detail)
            sub.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
            sub.textColor = .secondaryLabelColor
            texts.addArrangedSubview(sub)
        }
        toggle.controlSize = .mini
        toggle.state = on ? .on : .off
        toggle.isEnabled = enabled
        toggle.target = target
        toggle.action = action

        let row = NSStackView(views: [icon, texts, NSView(), toggle])
        row.spacing = 6
        row.edgeInsets = NSEdgeInsets(top: 0, left: 14, bottom: 0, right: 14)
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: leadingAnchor), row.trailingAnchor.constraint(equalTo: trailingAnchor),
            row.topAnchor.constraint(equalTo: topAnchor), row.bottomAnchor.constraint(equalTo: bottomAnchor),
            icon.widthAnchor.constraint(equalToConstant: 16),
        ])
        frame.size.width = max(frame.width, fittingSize.width) // 副标题较长时撑宽菜单，不截断
    }

    func update(on: Bool, enabled: Bool) {
        toggle.state = on ? .on : .off
        toggle.isEnabled = enabled
        icon.contentTintColor = enabled ? .labelColor : .disabledControlTextColor
        name.textColor = enabled ? .labelColor : .disabledControlTextColor
    }

    required init?(coder: NSCoder) { fatalError() }
}

/// 运行日志：~/Library/Logs/SideLinker.log，可在「控制台」App 中查看。超过 1 MB 时改名为 SideLinker.old.log 重新开始
enum Log {
    static let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/SideLinker.log")
    private static let queue = DispatchQueue(label: "sidelinker.log")
    private static let formatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return formatter
    }()

    static func write(_ text: String) {
        let now = Date()
        // 叶子串行队列：既保证 DateFormatter 和文件写入线程安全，也避免主线程退出前丢日志
        queue.sync { append("\(formatter.string(from: now)) \(text)\n") }
    }

    /// 主线程卡住时由其他线程调用（与 write 共用串行队列，不会交错）
    static func writeNow(_ text: String) {
        write(text)
    }

    private static func append(_ line: String) {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let size = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? Int ?? 0
        if size > 1_000_000 {
            let old = url.deletingLastPathComponent().appendingPathComponent("SideLinker.old.log")
            try? FileManager.default.removeItem(at: old)
            try? FileManager.default.moveItem(at: url, to: old)
        }
        guard let handle = try? FileHandle(forWritingTo: url) else {
            try? Data(line.utf8).write(to: url)
            return
        }
        handle.seekToEndOfFile()
        handle.write(Data(line.utf8))
        try? handle.close()
    }
}

/// 主线程卡住超过 limit 秒就结束进程，由 launchd 重新拉起，启动后按记录恢复物理屏。
/// 正常退出时 applicationWillTerminate 恢复显示器最多阻塞约 35 秒，limit 要大于它。
/// 不是 launchd 启动的（未开启登录时启动）没人拉起，只记日志
enum HangGuard {
    private static let queue = DispatchQueue(label: "sidelinker.hang-guard")
    private static var lastBeat = DispatchTime.now() // 只在 queue 上读写；DispatchTime 睡眠时不走，唤醒后不会误判

    static func start(limit: Double = 60) {
        let underLaunchd = ProcessInfo.processInfo.environment["XPC_SERVICE_NAME"] == LoginItem.label
        var reported = false
        lastBeat = .now() // 先于计时器赋值：静态变量在首次读取时才初始化，晚于 handler 里的 now() 会让减法溢出
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: 5)
        timer.setEventHandler {
            let stalled = Double(DispatchTime.now().uptimeNanoseconds - lastBeat.uptimeNanoseconds) / 1e9
            if stalled > limit && !reported {
                reported = true
                Log.writeNow("主线程无响应 \(Int(stalled)) 秒" + (underLaunchd ? "，结束进程等待重新启动" : "，未开启登录时启动，无法自动恢复"))
                if underLaunchd { _exit(1) }
            }
            DispatchQueue.main.async { queue.async { lastBeat = .now(); reported = false } }
        }
        timer.resume()
        self.timer = timer
    }
    private static var timer: DispatchSourceTimer?
}

/// 登录时启动：~/Library/LaunchAgents 下的 LaunchAgent，崩溃后由 launchd 拉起并恢复显示器。
/// 不用 SMAppService：它按注册时的签名校验，ad-hoc 签名每次构建都会变，重装后会被拒绝启动（OS_REASON_CODESIGNING）
enum LoginItem {
    static let label = "com.yx1100.sidelinker"
    private static let plist = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/LaunchAgents/\(label).plist")

    static var isEnabled: Bool { FileManager.default.fileExists(atPath: plist.path) }

    static func enable() throws {
        guard let program = Bundle.main.executablePath else { return }
        let job: [String: Any] = [
            "Label": label,
            "ProgramArguments": [program],
            "RunAtLoad": true,
            "KeepAlive": ["SuccessfulExit": false], // 从菜单正常退出则不拉起
            "LimitLoadToSessionType": "Aqua",
            "ProcessType": "Interactive",
        ]
        try FileManager.default.createDirectory(at: plist.deletingLastPathComponent(), withIntermediateDirectories: true)
        try PropertyListSerialization.data(fromPropertyList: job, format: .xml, options: 0).write(to: plist)
        // 立即加载，之后安装新版时可以由 launchd 启动；RunAtLoad 拉起的第二个实例会因重复运行自行退出
        launchctl(["bootstrap", "gui/\(getuid())", plist.path])
    }

    /// 只删配置文件，不卸载任务：卸载会结束正在运行的 App。本次登录内任务仍然有效，下次登录起不再启动
    static func disable() throws {
        try FileManager.default.removeItem(at: plist)
    }

    /// 旧版用 SMAppService 注册过登录项：注销后改为 LaunchAgent
    static func migrate() {
        let old = SMAppService.agent(plistName: "\(label).plist")
        guard old.status == .enabled || old.status == .requiresApproval else { return }
        try? old.unregister()
        try? enable()
        Log.write("登录项已改为 LaunchAgent")
    }

    private static func launchctl(_ arguments: [String]) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        process.arguments = arguments
        try? process.run()
        process.waitUntilExit()
    }
}
