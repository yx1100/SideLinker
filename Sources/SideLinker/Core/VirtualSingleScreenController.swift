import Foundation
import CoreGraphics

enum VirtualSingleScreenPolicy {
    static func shouldEnter(enabled: Bool, hasScreen: Bool, needsReapply: Bool) -> Bool {
        enabled && (!hasScreen || needsReapply)
    }
}

/// 虚拟单屏控制器：全部显示配置事务都在独立 displayQueue 上串行执行，完全隔离于 Sidecar 阻塞操作
@MainActor
final class VirtualSingleScreenController {
    let displayQueue = DispatchQueue(label: "sidelinker.display")

    private let defaults: UserDefaults
    private let notify: (String) -> Void
    private let onStateChanged: () -> Void
    private let prepareForSingleScreen: () -> Set<CGDirectDisplayID>

    var isSidecarConnecting: () -> Bool = { false }
    var isPortableActive: () -> Bool = { false }

    private var remoteRestore = RemoteRestoreSchedule(grace: 10)
    private var remoteScreen: VirtualScreen?
    private var remoteNeedsReapply = false
    private var postRestoreGuard: PostRestoreGuard?
    private var pendingSwitchPreset: DisplayPreset?
    private var timer: Timer?

    private(set) var desiredEnabled = false
    private(set) var activePreset: DisplayPreset?
    private(set) var busy = false

    private let customPresetsKey = "customScreenSizes"
    private let selectedPresetKey = "screenSize"
    private let autoRestoreKey = "crossDeskAutoRestore"

    var isApplied: Bool { remoteScreen != nil || DisplayManager.hasSavedLayout }

    var isRestoringLocked: Bool {
        Session.isLocked && !desiredEnabled && isApplied
    }

    var customPresets: [DisplayPreset] {
        get {
            guard let data = defaults.data(forKey: customPresetsKey),
                  let decoded = try? JSONDecoder().decode([DisplayPreset].self, from: data) else {
                return []
            }
            return decoded
        }
        set {
            if let data = try? JSONEncoder().encode(newValue) {
                defaults.set(data, forKey: customPresetsKey)
            }
            onStateChanged()
        }
    }

    var selectedPreset: DisplayPreset {
        get { DisplayPreset.from(id: defaults.string(forKey: selectedPresetKey), custom: customPresets) }
        set {
            defaults.set(newValue.id, forKey: selectedPresetKey)
            if desiredEnabled, remoteScreen != nil, activePreset != newValue {
                requestHotSwitch(to: newValue)
            } else {
                onStateChanged()
            }
        }
    }

    var autoRestoreOnDisconnect: Bool {
        get { defaults.object(forKey: autoRestoreKey) as? Bool ?? true }
        set {
            defaults.set(newValue, forKey: autoRestoreKey)
            if !newValue { remoteRestore.cancel() }
            onStateChanged()
        }
    }

    init(
        defaults: UserDefaults = .standard,
        notify: @escaping (String) -> Void,
        prepareForSingleScreen: @escaping () -> Set<CGDirectDisplayID>,
        onStateChanged: @escaping () -> Void
    ) {
        self.defaults = defaults
        self.notify = notify
        self.prepareForSingleScreen = prepareForSingleScreen
        self.onStateChanged = onStateChanged
    }

    func start() {
        // 每 2 秒对齐状态：包含恢复被锁屏打断后的解锁重算、断连自动恢复及防系统覆盖分辨率/位置
        timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.tick()
            }
        }
    }

    func stop() {
        timer?.invalidate()
        timer = nil
    }

    /// 进程退出时同步恢复物理屏，只阻塞在 displayQueue 上，不会受到 Sidecar 连接超时的影响
    func terminateSync() {
        var screen = remoteScreen
        remoteScreen = nil
        displayQueue.sync {
            if DisplayManager.hasSavedLayout || screen != nil {
                _ = DisplayManager.restore(releasing: &screen)
            }
        }
    }

    func toggle() {
        remoteRestore.cancel()
        if desiredEnabled {
            Log.write("手动关闭单屏显示")
            desiredEnabled = false
            pendingSwitchPreset = nil
        } else {
            desiredEnabled = true
        }
        tick()
        onStateChanged()
    }

    func emergencyRestore() {
        Log.write("按下紧急恢复快捷键")
        guard desiredEnabled || isApplied else { return }
        desiredEnabled = false
        pendingSwitchPreset = nil
        remoteRestore.cancel()
        tick()
        onStateChanged()
    }

    func addCustomPreset(_ preset: DisplayPreset) {
        var list = customPresets
        list.append(preset)
        customPresets = list
        selectedPreset = preset
    }

    func removeCustomPreset(id: String) {
        var list = customPresets
        list.removeAll { $0.id == id }
        customPresets = list
        if defaults.string(forKey: selectedPresetKey) == id {
            selectedPreset = .standard
        } else {
            onStateChanged()
        }
    }

    func handleRemoteSession(_ event: RemoteSessionEvent, provider: String) {
        switch event {
        case .connected:
            let wasPending = remoteRestore.restoreAt != nil
            remoteRestore.connected()
            if wasPending { Log.write("\(provider) 已重新连接，取消自动恢复") }
        case .disconnected:
            guard autoRestoreOnDisconnect, desiredEnabled else { return }
            let wasPending = remoteRestore.restoreAt != nil
            remoteRestore.disconnected(remoteEnabled: desiredEnabled, now: Date())
            if !wasPending, remoteRestore.restoreAt != nil {
                Log.write("\(provider) 最后控制端已断开，将在 \(Int(remoteRestore.grace)) 秒后恢复物理显示器")
            }
        }
    }

    func tick(sidecarConnecting: Bool? = nil, portableActive: Bool? = nil) {
        let effectiveSidecarConnecting = sidecarConnecting ?? isSidecarConnecting()
        let effectivePortableActive = portableActive ?? isPortableActive()
        let now = Date()
        if remoteRestore.due(now: now), desiredEnabled {
            desiredEnabled = false
            pendingSwitchPreset = nil
            Log.write("远程控制端未重连，自动恢复物理显示器")
        }

        let locked = Session.isLocked
        guard !busy, !locked else {
            onStateChanged()
            return
        }

        if VirtualSingleScreenPolicy.shouldEnter(
            enabled: desiredEnabled,
            hasScreen: remoteScreen != nil,
            needsReapply: remoteNeedsReapply
        ) {
            if !effectiveSidecarConnecting { enter() }
        } else if desiredEnabled, let targetPreset = pendingSwitchPreset, remoteScreen != nil {
            pendingSwitchPreset = nil
            performHotSwitch(to: targetPreset)
        } else if !desiredEnabled && isApplied {
            exit()
        } else if !desiredEnabled && !effectivePortableActive && DisplayManager.pendingReady() {
            restorePendingDisplays()
        } else if !desiredEnabled, var guardState = postRestoreGuard {
            let mismatched = DisplayManager.mismatchedRecords(in: guardState.records)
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
        onStateChanged()
    }

    private func requestHotSwitch(to preset: DisplayPreset) {
        if busy || Session.isLocked {
            pendingSwitchPreset = preset
            onStateChanged()
            return
        }
        performHotSwitch(to: preset)
    }

    private func performHotSwitch(to preset: DisplayPreset) {
        guard let oldScreen = remoteScreen else { return }
        guard let newScreen = VirtualScreen(preset: preset) else {
            Log.write("热切换虚拟显示器失败：\(preset.summary)")
            notify("切换虚拟显示器尺寸失败")
            return
        }
        let previousScreen = oldScreen
        remoteScreen = newScreen
        activePreset = preset
        busy = true
        Log.write("热切换虚拟单屏尺寸：\(preset.summary)")
        onStateChanged()

        displayQueue.async { [weak self] in
            var oldRef: VirtualScreen? = previousScreen
            DisplayManager.switchVirtualScreen(from: &oldRef, to: newScreen, preset: preset)
            DispatchQueue.main.async {
                guard let self else { return }
                self.busy = false
                self.onStateChanged()
                if let pending = self.pendingSwitchPreset, pending != preset {
                    self.pendingSwitchPreset = nil
                    self.performHotSwitch(to: pending)
                }
            }
        }
    }

    private func enter() {
        postRestoreGuard = nil
        let existingScreen = remoteNeedsReapply ? remoteScreen : nil
        let preset = existingScreen == nil ? selectedPreset : (activePreset ?? selectedPreset)
        let excludedDummyIDs = prepareForSingleScreen()
        var excludedAll = excludedDummyIDs
        if let existingID = remoteScreen?.id, existingScreen == nil {
            excludedAll.insert(existingID)
        }

        // 修复 P0-2：先在创建新虚拟屏之前采集物理屏快照，并排除掉所有虚拟/占位屏 ID
        let physicalIDs = DisplayManager.online().filter { !excludedAll.contains($0) }
        let capturedRecords = DisplayManager.captureRecords(of: physicalIDs)

        let screen: VirtualScreen
        if let existingScreen {
            screen = existingScreen
        } else {
            guard let created = VirtualScreen(preset: preset) else {
                desiredEnabled = false
                remoteNeedsReapply = false
                Log.write("虚拟显示器创建失败：\(preset.summary)")
                notify("虚拟显示器创建失败")
                onStateChanged()
                return
            }
            screen = created
        }

        remoteNeedsReapply = false
        remoteScreen = screen
        activePreset = preset
        busy = true
        Log.write("\(existingScreen == nil ? "开启" : "重新应用")单屏显示：\(preset.summary)")
        onStateChanged()

        displayQueue.async { [weak self] in
            let allOff = DisplayManager.enterSingleScreen(
                screen,
                preset: preset,
                preCapturedRecords: capturedRecords,
                excludingIDs: excludedDummyIDs
            )
            DispatchQueue.main.async {
                guard let self else { return }
                self.busy = false
                self.onStateChanged()
                if !allOff {
                    Log.write("部分显示器无法停用，已改为镜像显示")
                    self.notify("部分显示器无法停用，已改为镜像显示")
                }
                if let pending = self.pendingSwitchPreset, pending != preset, self.desiredEnabled {
                    self.pendingSwitchPreset = nil
                    self.performHotSwitch(to: pending)
                }
            }
        }
    }

    private func exit() {
        let screenToRelease = remoteScreen
        remoteScreen = nil
        remoteNeedsReapply = false
        busy = true
        onStateChanged()

        displayQueue.async { [weak self] in
            var screen = screenToRelease
            let (restored, expected) = DisplayManager.restore(releasing: &screen)
            DispatchQueue.main.async {
                guard let self else { return }
                self.busy = false
                guard restored else {
                    Log.write("恢复物理显示器时处于锁屏，解锁后按最新开关请求重试")
                    self.remoteScreen = screen
                    self.remoteNeedsReapply = true
                    self.onStateChanged()
                    return
                }
                Log.write("已恢复物理显示器")
                self.activePreset = nil
                if !expected.isEmpty {
                    self.postRestoreGuard = PostRestoreGuard(records: expected, now: Date())
                }
                self.onStateChanged()
            }
        }
    }

    private func restorePendingDisplays() {
        busy = true
        displayQueue.async { [weak self] in
            DisplayManager.restorePending()
            DispatchQueue.main.async {
                self?.busy = false
                self?.onStateChanged()
            }
        }
    }

    private func reapplyPostRestore(_ mismatched: [SavedDisplayRecord]) {
        guard !mismatched.isEmpty else { return }
        Log.write("检测到恢复后显示器布局偏移，重新还原：\(mismatched.map(\.displayID))")
        busy = true
        displayQueue.async { [weak self] in
            DisplayManager.applyLayout(mismatched)
            DispatchQueue.main.async {
                self?.busy = false
                self?.onStateChanged()
            }
        }
    }
}
