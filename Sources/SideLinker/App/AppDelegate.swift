import AppKit
import SwiftUI
import UserNotifications

/// 应用生命周期与各子控制器装配中心
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let defaults = UserDefaults.standard
    private let state = AppState()
    private let sleepGuard = SleepGuard()

    private var remoteController: VirtualSingleScreenController!
    private var portableController: PortableSidecarController!
    private var menuBarController: MenuBarController!
    private var hotKeyManager: HotKeyManager!
    private var remoteWatchers: [any RemoteSessionWatcher] = []
    private var sigterm: DispatchSourceSignal?
    private var screenUnlockObserver: NSObjectProtocol?
    private var screensWakeObserver: NSObjectProtocol?

    private let preventSleepKey = "preventDisplaySleep"
    private var preventDisplaySleep: Bool {
        get { defaults.object(forKey: preventSleepKey) as? Bool ?? true }
        set {
            defaults.set(newValue, forKey: preventSleepKey)
            syncState()
        }
    }

    private var settingsWindow: NSWindow?
    private var tourWindow: NSWindow?

    func applicationDidFinishLaunching(_ notification: Notification) {
        if let id = Bundle.main.bundleIdentifier,
           NSRunningApplication.runningApplications(withBundleIdentifier: id).count > 1 {
            exit(0)
        }

        Log.write("启动 v\(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "3.3.0")")
        LoginItem.migrate()
        LoginItem.syncExecutablePathIfNeeded()
        HangGuard.start()

        setupControllers()
        bindState()
        syncState()

        if Bundle.main.bundleIdentifier != nil {
            UNUserNotificationCenter.current().requestAuthorization(options: [.alert]) { _, _ in }
        }

        // launchd 停止 App 时确保同步恢复物理显示器
        signal(SIGTERM, SIG_IGN)
        let termSource = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        termSource.setEventHandler { NSApp.terminate(nil) }
        termSource.resume()
        sigterm = termSource

        // 监听系统解锁与屏幕唤醒，零延迟执行恢复与随航重连
        screenUnlockObserver = DistributedNotificationCenter.default().addObserver(
            forName: NSNotification.Name("com.apple.screenIsUnlocked"),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.handleUnlockOrWake(source: "屏幕解锁")
            }
        }
        screensWakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.screensDidWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.handleUnlockOrWake(source: "屏幕唤醒")
            }
        }

        let watchers: [any RemoteSessionWatcher] = [
            CrossDeskLogWatcher(),
            ScreenSharingSessionWatcher(),
            RustDeskLogWatcher(),
        ]
        for watcher in watchers {
            watcher.onEvent = { [weak self, weak watcher] event in
                guard let self, let provider = watcher?.providerName else { return }
                self.remoteController.handleRemoteSession(event, provider: provider)
            }
            watcher.start()
        }
        remoteWatchers = watchers

        remoteController.start()
        portableController.start { [weak self] in
            guard let self else { return true }
            return self.remoteController.busy
                || self.remoteController.desiredEnabled
                || self.remoteController.isApplied
                || self.portableController.isConnecting
        }

        if !defaults.bool(forKey: "tourShown") {
            showTour()
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showSettings()
        return false
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls {
            guard let command = AutomationCommand.parse(url: url) else {
                Log.write("忽略未识别的 URL 指令：\(url.absoluteString)")
                continue
            }
            executeAutomationCommand(command)
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        Log.writeSync("退出")
        if let screenUnlockObserver {
            DistributedNotificationCenter.default().removeObserver(screenUnlockObserver)
            self.screenUnlockObserver = nil
        }
        if let screensWakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(screensWakeObserver)
            self.screensWakeObserver = nil
        }
        portableController?.stop()
        remoteController?.stop()
        remoteController?.terminateSync()
        sleepGuard.release()
        Log.flushSync()
    }

    private func handleUnlockOrWake(source: String) {
        Log.write("收到\(source)事件，立即同步显示与随航状态")
        remoteController.tick()
        portableController.handleScreenUnlocked()
    }

    private func executeAutomationCommand(_ command: AutomationCommand) {
        Log.write("执行自动化指令：\(command)")
        switch command {
        case .remoteOn(let presetID, let portrait):
            remoteController.turnOn(presetID: presetID, portrait: portrait)
        case .remoteOff:
            remoteController.turnOff()
        case .remoteToggle:
            remoteController.toggle()
        case .remoteSetPreset(let id):
            remoteController.selectedPreset = DisplayPreset.from(id: id, custom: remoteController.customPresets)
        case .remoteRotate:
            remoteController.toggleOrientation()
        case .sidecarConnect(let policy):
            portableController.connectPreferredOrFirst(policyOverride: policy)
        case .sidecarDisconnect:
            portableController.disconnectAnyConnected()
        case .openSettings:
            showSettings()
        }
    }

    private func setupControllers() {
        remoteController = VirtualSingleScreenController(
            defaults: defaults,
            notify: { [weak self] text in self?.notify(text) },
            prepareForSingleScreen: { [weak self] in
                self?.portableController.leaveForRemote() ?? []
            },
            onStateChanged: { [weak self] in
                self?.syncState()
            }
        )

        portableController = PortableSidecarController(
            defaults: defaults,
            displayQueue: remoteController.displayQueue,
            notify: { [weak self] text in self?.notify(text) },
            onStateChanged: { [weak self] in
                guard let self else { return }
                if self.remoteController.desiredEnabled && !self.remoteController.isApplied && !self.portableController.isConnecting {
                    self.remoteController.tick(
                        sidecarConnecting: false,
                        portableActive: self.portableController.isPortableActive
                    )
                }
                self.syncState()
            }
        )

        remoteController.isSidecarConnecting = { [weak self] in
            self?.portableController.isConnecting ?? false
        }
        remoteController.isSidecarConnected = { [weak self] in
            self?.portableController.deviceSnapshots.contains(where: \.connected) ?? false
        }
        remoteController.isPortableActive = { [weak self] in
            self?.portableController.isPortableActive ?? false
        }
        remoteController.disconnectSidecarForRemote = { [weak self] in
            self?.portableController.disconnectConnectedForRemote()
        }

        menuBarController = MenuBarController(
            snapshotProvider: { [weak self] in
                guard let self else {
                    return MenuBarSnapshot(
                        sidecarDevices: [],
                        activeTransport: .unknown,
                        portablePhase: .idle,
                        isHeadless: false,
                        usbReadiness: .none,
                        disconnecting: false,
                        attemptFailures: 0,
                        remoteDesired: false,
                        remoteApplied: false,
                        remoteBusy: false,
                        remoteLocked: false,
                        displayPreset: .standard,
                        selectedPreset: .standard,
                        customPresets: [],
                        isPortrait: false
                    )
                }
                return MenuBarSnapshot(
                    sidecarDevices: self.portableController.deviceSnapshots,
                    activeTransport: self.portableController.activeTransport,
                    portablePhase: self.portableController.phase,
                    isHeadless: self.portableController.isHeadless,
                    usbReadiness: self.portableController.usbReadiness,
                    disconnecting: self.portableController.disconnecting,
                    attemptFailures: self.portableController.lastAttempt?.failures ?? 0,
                    remoteDesired: self.remoteController.desiredEnabled,
                    remoteApplied: self.remoteController.isApplied,
                    remoteBusy: self.remoteController.busy,
                    remoteLocked: self.remoteController.isRestoringLocked,
                    displayPreset: self.remoteController.activePreset ?? self.remoteController.effectiveSelectedPreset,
                    selectedPreset: self.remoteController.selectedPreset,
                    customPresets: self.remoteController.customPresets,
                    isPortrait: self.remoteController.isPortrait
                )
            },
            onToggleSidecar: { [weak self] id in
                self?.portableController.toggleManual(deviceID: id)
            },
            onToggleRemote: { [weak self] in
                self?.remoteController.toggle()
            },
            onSelectPreset: { [weak self] preset in
                self?.remoteController.selectedPreset = preset
            },
            onToggleOrientation: { [weak self] in
                self?.remoteController.toggleOrientation()
            },
            onOpenSettings: { [weak self] in
                self?.showSettings()
            },
            onWillOpenMenu: { [weak self] in
                self?.portableController.refreshSnapshotsOnly()
            },
            isSettingsWindowKey: { [weak self] in
                self?.settingsWindow?.isKeyWindow == true || self?.tourWindow?.isKeyWindow == true
            }
        )

        hotKeyManager = HotKeyManager { [weak self] in
            self?.remoteController.emergencyRestore()
        }
    }

    private func bindState() {
        state.setAutoConnect = { [weak self] on in
            self?.portableController.autoEnabled = on
        }
        state.setSidecarConnectionPolicy = { [weak self] policy in
            self?.portableController.connectionPolicy = policy
        }
        state.toggleSidecar = { [weak self] id in
            self?.portableController.toggleManual(deviceID: id)
        }
        state.toggleRemote = { [weak self] in
            self?.remoteController.toggle()
        }
        state.setSelectedPreset = { [weak self] preset in
            self?.remoteController.selectedPreset = preset
        }
        state.setPortrait = { [weak self] portrait in
            self?.remoteController.isPortrait = portrait
        }
        state.addCustomPreset = { [weak self] preset in
            self?.remoteController.addCustomPreset(preset)
        }
        state.removeCustomPreset = { [weak self] id in
            self?.remoteController.removeCustomPreset(id: id)
        }
        state.setRemoteAutoRestore = { [weak self] on in
            self?.remoteController.autoRestoreOnDisconnect = on
        }
        state.setLaunchAtLogin = { [weak self] on in
            guard let self else { return }
            do {
                if on { try LoginItem.enable() } else { try LoginItem.disable() }
            } catch {
                notify("设置登录时启动失败：\(error.localizedDescription)")
            }
            syncState()
        }
        state.setPreventDisplaySleep = { [weak self] on in
            self?.preventDisplaySleep = on
        }
        state.showTour = { [weak self] in
            self?.showTour()
        }
    }

    private func syncState() {
        assignIfChanged(\.sidecarSupported, SidecarService.isSupported)
        assignIfChanged(\.sidecarDevices, portableController.deviceSnapshots)
        assignIfChanged(\.sidecarConnectionPolicy, portableController.connectionPolicy)
        assignIfChanged(\.autoConnect, portableController.autoEnabled)
        assignIfChanged(\.sidecarBusy, portableController.isConnecting || remoteController.isApplied || remoteController.desiredEnabled)
        assignIfChanged(\.sidecarAttempt, portableController.lastAttempt)
        assignIfChanged(\.activeTransport, portableController.activeTransport)
        assignIfChanged(\.isHeadless, portableController.isHeadless)
        assignIfChanged(\.hasSystemFallback, portableController.hasSystemFallback)
        assignIfChanged(\.usbReadiness, portableController.usbReadiness)

        assignIfChanged(\.remoteActive, remoteController.desiredEnabled)
        assignIfChanged(\.activePreset, remoteController.activePreset)
        assignIfChanged(\.customPresets, remoteController.customPresets)
        assignIfChanged(\.selectedPreset, remoteController.selectedPreset)
        assignIfChanged(\.isPortrait, remoteController.isPortrait)
        assignIfChanged(
            \.remoteBusy,
            remoteController.busy
                || (remoteController.isApplied && !remoteController.desiredEnabled)
                || (remoteController.desiredEnabled && remoteController.activePreset == nil)
        )
        assignIfChanged(\.remoteRestoringLocked, remoteController.isRestoringLocked)
        assignIfChanged(\.remoteAutoRestore, remoteController.autoRestoreOnDisconnect)

        assignIfChanged(\.launchAtLogin, LoginItem.isEnabled)
        assignIfChanged(\.preventDisplaySleep, preventDisplaySleep)
        assignIfChanged(\.restoreShortcutAvailable, hotKeyManager.isRegistered)

        let shouldHoldSleep = preventDisplaySleep
            && (portableController.isPortableSession || remoteController.desiredEnabled || remoteController.isApplied)
        let sleepReason = (remoteController.desiredEnabled || remoteController.isApplied)
            ? "SideLinker 虚拟单屏运行中"
            : "SideLinker 无屏便携随航运行中"
        sleepGuard.update(shouldHold: shouldHoldSleep, reason: sleepReason)

        menuBarController?.refresh()
    }

    private func assignIfChanged<T: Equatable>(_ keyPath: ReferenceWritableKeyPath<AppState, T>, _ value: T) {
        if state[keyPath: keyPath] != value {
            state[keyPath: keyPath] = value
        }
    }

    private func showSettings() {
        if settingsWindow == nil {
            let window = NSWindow(contentViewController: NSHostingController(rootView: SettingsView(state: state)))
            window.title = "SideLinker 设置"
            window.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
            window.isReleasedWhenClosed = false
            window.titlebarAppearsTransparent = true
            window.toolbarStyle = .unified
            window.setContentSize(NSSize(width: 740, height: 540))
            window.center()
            settingsWindow = window
        }
        portableController.refreshSnapshotsOnly()
        syncState()
        NSApp.activate()
        settingsWindow?.makeKeyAndOrderFront(nil)
    }

    private func showTour() {
        defaults.set(true, forKey: "tourShown")
        if tourWindow == nil {
            let window = NSWindow(contentViewController: NSHostingController(rootView: TourView(state: state) { [weak self] in
                self?.tourWindow?.close()
            }))
            window.styleMask = [.titled, .closable, .fullSizeContentView]
            window.isReleasedWhenClosed = false
            window.titlebarAppearsTransparent = true
            window.titleVisibility = .hidden
            window.center()
            tourWindow = window
        }
        syncState()
        NSApp.activate()
        tourWindow?.makeKeyAndOrderFront(nil)
    }

    private func notify(_ text: String) {
        guard Bundle.main.bundleIdentifier != nil else {
            print(text)
            return
        }
        let content = UNMutableNotificationContent()
        content.title = "SideLinker"
        content.body = text
        UNUserNotificationCenter.current().add(
            UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        )
    }
}
