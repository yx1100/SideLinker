import AppKit
import CoreGraphics
import Foundation

/// 便携随航控制器：严格分离「无屏便携会话」与「随航连接动作态」，仅在无物理屏时监听 USB iPad
@MainActor
final class PortableSidecarController {
    enum Phase: Equatable {
        case idle
        case waitingForDummy
        case waitingForUSB
        case waitingForRetry
        case connected
    }

    enum Activity: Equatable {
        case idle
        case connecting
        case disconnecting
    }

    private let defaults: UserDefaults
    private let displayQueue: DispatchQueue
    private let sidecarQueue = DispatchQueue(label: "sidelinker.sidecar")
    private let notify: (String) -> Void
    private let onStateChanged: () -> Void

    private(set) var isPortableSession = false
    private(set) var phase: Phase = .idle
    private(set) var activity: Activity = .idle
    private(set) var deviceSnapshots: [SidecarDeviceSnapshot] = []
    private(set) var lastAttempt: SidecarAttempt?
    private(set) var activeTransport: SidecarTransport = .unknown

    private var usbAttachedSnapshot = false
    private var baseline: Set<CGDirectDisplayID> = []
    private var dummy: VirtualScreen?
    private var dummySpec: DummyDisplaySpec = .initial
    private var ownedDummyIDs: Set<CGDirectDisplayID> = []
    private var isAdaptingDummy = false
    private var lastDummyAdaptDate = Date.distantPast
    private var sidecarDisplay: CGDirectDisplayID?
    private var portableSince = Date()
    private var nextAttempt = Date.distantPast
    private var manualDisconnect = false
    private var loggedWaitingForUSB = false
    private var fastConnectRetriesRemaining = 0
    private var isRemoteBlocking: () -> Bool = { false }

    private var usbMonitor: USBiPadMonitor?
    private var portableTimer: Timer?
    private var fastConnectWorkItem: DispatchWorkItem?
    private var displayObserverWorkItem: DispatchWorkItem?
    private var wakeObserver: NSObjectProtocol?
    private var isRefreshingSnapshots = false

    var isConnecting: Bool { activity != .idle }
    var disconnecting: Bool { activity == .disconnecting }
    var isPortableActive: Bool { isPortableSession }
    var isUSBMonitorRunning: Bool { usbMonitor?.isRunning ?? false }
    var dummyDisplayID: CGDirectDisplayID? { dummy?.id }

    var autoEnabled: Bool {
        get { !defaults.bool(forKey: "autoDisabled") }
        set {
            defaults.set(!newValue, forKey: "autoDisabled")
            if !newValue { leavePortable() }
            evaluate()
            onStateChanged()
        }
    }

    var connectionPolicy: SidecarConnectionPolicy {
        get {
            defaults.string(forKey: "sidecarConnectionPolicy").flatMap(SidecarConnectionPolicy.init(rawValue:)) ?? .wiredOnly
        }
        set {
            defaults.set(newValue.rawValue, forKey: "sidecarConnectionPolicy")
            loggedWaitingForUSB = false
            nextAttempt = .distantPast
            evaluate()
            onStateChanged()
        }
    }

    init(
        defaults: UserDefaults = .standard,
        displayQueue: DispatchQueue,
        notify: @escaping (String) -> Void,
        onStateChanged: @escaping () -> Void
    ) {
        self.defaults = defaults
        self.displayQueue = displayQueue
        self.notify = notify
        self.onStateChanged = onStateChanged
        self.usbMonitor = USBiPadMonitor { [weak self] productName in
            self?.handleNewUSBiPadAttached(productName: productName)
        }
    }

    func start(isRemoteBlocking: @escaping () -> Bool) {
        self.isRemoteBlocking = isRemoteBlocking
        registerDisplayReconfigCallback()
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.loggedWaitingForUSB = false
                self?.refreshAndEvaluate()
            }
        }
        refreshAndEvaluate()
    }

    func stop() {
        stopPortableMonitors()
        displayObserverWorkItem?.cancel()
        displayObserverWorkItem = nil
        if let wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
            self.wakeObserver = nil
        }
        CGDisplayRemoveReconfigurationCallback(displayReconfigCallback, Unmanaged.passUnretained(self).toOpaque())
    }

    func handleScreenUnlocked() {
        loggedWaitingForUSB = false
        guard isPortableSession, !deviceSnapshots.contains(where: \.connected), activity == .idle else {
            refreshSnapshotsOnly()
            return
        }
        nextAttempt = .distantPast
        refreshAndEvaluate()
    }

    func refreshSnapshotsOnly(completion: (() -> Void)? = nil) {
        guard !isRefreshingSnapshots else {
            completion?()
            return
        }
        isRefreshingSnapshots = true
        sidecarQueue.async { [weak self] in
            let snapshots = SidecarService.deviceSnapshots()
            let anyUSB = snapshots.contains(where: \.usbAvailable) || SidecarService.isUSBiPadAttached()
            let connected = snapshots.first(where: \.connected)
            DispatchQueue.main.async {
                guard let self else { return }
                self.isRefreshingSnapshots = false
                self.deviceSnapshots = snapshots
                self.usbAttachedSnapshot = anyUSB
                self.activeTransport = connected?.transport ?? .unknown
                self.onStateChanged()
                completion?()
            }
        }
    }

    func refreshAndEvaluate() {
        refreshSnapshotsOnly { [weak self] in
            self?.evaluate()
        }
    }

    /// 切换虚拟单屏前调用：清除便携模式及 USB 监听，并返回需要排除并等待下线的全部占位屏 ID
    func leaveForRemote() -> Set<CGDirectDisplayID> {
        let excluded = ownedDummyIDs
        leavePortable()
        return excluded
    }

    /// 桌面连着随航进入虚拟单屏时断开随航，防止随航屏被误收进原显示布局
    func disconnectConnectedForRemote() {
        guard deviceSnapshots.contains(where: \.connected) || !DisplayManager.sidecarDisplayIDs().isEmpty else { return }
        Log.write("开启虚拟单屏前断开随航连接")
        sidecarQueue.async { [weak self] in
            for device in SidecarService.connected() {
                _ = SidecarService.disconnect(device)
            }
            let updatedSnapshots = SidecarService.deviceSnapshots()
            let anyUSB = updatedSnapshots.contains(where: \.usbAvailable) || SidecarService.isUSBiPadAttached()
            DispatchQueue.main.async {
                guard let self else { return }
                self.deviceSnapshots = updatedSnapshots
                self.usbAttachedSnapshot = anyUSB
                self.activeTransport = updatedSnapshots.first(where: \.connected)?.transport ?? .unknown
                self.onStateChanged()
            }
        }
    }

    func evaluate() {
        guard !isRemoteBlocking(), activity == .idle, phase != .waitingForDummy else { return }

        let sidecarOn = deviceSnapshots.contains(where: \.connected)
        let displays = Set(DisplayManager.online()).subtracting(ownedDummyIDs)

        if manualDisconnect {
            if isPortableSession { leavePortable() }
            if !displays.isEmpty { manualDisconnect = false }
            onStateChanged()
            return
        }

        guard isPortableSession else {
            if autoEnabled, !sidecarOn, displays.isEmpty || defaults.bool(forKey: "debugForcePortable") {
                enterPortable(baseline: displays)
            }
            return
        }

        let extra = displays.subtracting(baseline).subtracting([sidecarDisplay].compactMap { $0 })
        if sidecarOn {
            if !extra.isEmpty {
                if sidecarDisplay == nil && extra.count == 1, let id = extra.first {
                    // 随航刚连上：读取 iPad 实际分辨率并让占位屏自适应对齐镜像
                    sidecarDisplay = id
                    phase = .connected
                    fastConnectRetriesRemaining = 0
                    let targetSpec = DisplayManager.readDummySpec(for: id)
                    adaptDummy(to: id, targetSpec: targetSpec)
                } else {
                    // 有新的物理显示器接入（含同时连入多块的边界情况），立即退出便携模式并关闭 USB 监听
                    leavePortable()
                }
            } else {
                phase = .connected
                if let id = sidecarDisplay,
                   !isAdaptingDummy,
                   Date().timeIntervalSince(lastDummyAdaptDate) > 3,
                   let targetSpec = DisplayManager.readDummySpec(for: id),
                   !targetSpec.matchesResolution(dummySpec) {
                    adaptDummy(to: id, targetSpec: targetSpec)
                }
            }
            onStateChanged()
            return
        }

        if sidecarDisplay != nil {
            // 随航断开：解除镜像、留给占位屏兜底，10 秒后重连
            sidecarDisplay = nil
            nextAttempt = Date() + 10
            if let dummyID = dummy?.id {
                displayQueue.async { DisplayManager.mirror(dummyID, of: kCGNullDirectDisplay) }
            }
        }

        if !extra.isEmpty {
            leavePortable()
            onStateChanged()
            return
        }

        if connectionPolicy == .wiredOnly && !usbAttachedSnapshot {
            phase = .waitingForUSB
            if !loggedWaitingForUSB {
                loggedWaitingForUSB = true
                Log.write("便携模式待命：仅限有线随航策略，等待通过 USB 数据线连接 iPad")
            }
            onStateChanged()
            return
        }

        loggedWaitingForUSB = false
        if Date() >= nextAttempt {
            connectAutomatically()
        } else {
            phase = .waitingForRetry
            onStateChanged()
        }
    }

    func toggleManual(deviceID: String, policyOverride: SidecarConnectionPolicy? = nil) {
        guard activity == .idle, !isRemoteBlocking() else { return }
        let snapshot = deviceSnapshots.first(where: { $0.id == deviceID })
        let name = snapshot?.name ?? "iPad"
        let wasConnected = snapshot?.connected ?? false
        let policy = policyOverride ?? connectionPolicy

        activity = wasConnected ? .disconnecting : .connecting
        manualDisconnect = wasConnected
        fastConnectRetriesRemaining = 0
        fastConnectWorkItem?.cancel()
        Log.write("手动\(wasConnected ? "断开" : "连接")随航：\(name)")
        onStateChanged()

        sidecarQueue.async { [weak self] in
            let target = SidecarService.devices().first(where: { SidecarService.identifier($0) == deviceID })
            let result: SidecarActionResult
            if let target {
                result = wasConnected
                    ? SidecarService.disconnect(target)
                    : SidecarService.connectFirst(of: [target], policy: policy, log: { Log.write($0) }).result
            } else {
                result = SidecarActionResult(ok: false, transport: .unknown, errorDescription: "未找到目标 iPad 设备")
            }
            let updatedSnapshots = SidecarService.deviceSnapshots()
            let anyUSB = updatedSnapshots.contains(where: \.usbAvailable) || SidecarService.isUSBiPadAttached()

            DispatchQueue.main.async {
                guard let self else { return }
                self.activity = .idle
                self.deviceSnapshots = updatedSnapshots
                self.usbAttachedSnapshot = anyUSB
                self.activeTransport = updatedSnapshots.first(where: \.connected)?.transport ?? result.transport

                if !wasConnected {
                    self.recordAttempt(ok: result.ok, transport: result.transport, errorMessage: result.errorDescription)
                }
                if !result.ok {
                    let detail = result.errorDescription.map { "（\($0)）" } ?? ""
                    Log.write("手动\(wasConnected ? "断开" : "连接")随航失败：\(name)\(detail)")
                    self.notify("\(wasConnected ? "断开" : "连接")随航失败：\(name)\(detail)")
                } else if !wasConnected {
                    self.defaults.set(deviceID, forKey: "preferredDevice")
                    if result.transport == .wireless {
                        Log.write("提示：当前走无线随航，系统将与 iPhone 无线连续互通相机互斥")
                    }
                }
                if self.isPortableSession {
                    self.phase = updatedSnapshots.contains(where: \.connected) ? .connected : .waitingForRetry
                } else {
                    self.phase = .idle
                }
                self.evaluate()
                self.onStateChanged()
            }
        }
    }

    func connectPreferredOrFirst(policyOverride: SidecarConnectionPolicy? = nil) {
        guard activity == .idle, !isRemoteBlocking() else { return }
        if let preferred = defaults.string(forKey: "preferredDevice"),
           let target = deviceSnapshots.first(where: { $0.id == preferred && !$0.connected }) {
            toggleManual(deviceID: target.id, policyOverride: policyOverride)
            return
        }
        if let usbTarget = deviceSnapshots.first(where: { $0.usbAvailable && !$0.connected }) {
            toggleManual(deviceID: usbTarget.id, policyOverride: policyOverride)
            return
        }
        if let first = deviceSnapshots.first(where: { !$0.connected }) {
            toggleManual(deviceID: first.id, policyOverride: policyOverride)
        } else {
            refreshSnapshotsOnly { [weak self] in
                guard let self else { return }
                if let first = self.deviceSnapshots.first(where: { !$0.connected }) {
                    self.toggleManual(deviceID: first.id, policyOverride: policyOverride)
                }
            }
        }
    }

    func disconnectAnyConnected() {
        guard activity == .idle else { return }
        if let connected = deviceSnapshots.first(where: \.connected) {
            toggleManual(deviceID: connected.id)
        }
    }

    private func enterPortable(baseline: Set<CGDirectDisplayID>) {
        isPortableSession = true
        self.baseline = baseline
        portableSince = Date()
        nextAttempt = .distantPast
        loggedWaitingForUSB = false
        dummySpec = .initial
        startPortableMonitors()

        if !defaults.bool(forKey: "noDummy") {
            let initialSpec = DummyDisplaySpec.initial
            let created = VirtualScreen(name: "SideLinker 占位屏", spec: initialSpec, role: .dummy)
            dummy = created
            if let dummyID = created?.id {
                ownedDummyIDs.insert(dummyID)
                phase = .waitingForDummy
                onStateChanged()
                displayQueue.async { [weak self] in
                    let deadline = Date() + 5
                    while !DisplayManager.active().contains(dummyID) && Date() < deadline {
                        Thread.sleep(forTimeInterval: 0.2)
                    }
                    DispatchQueue.main.async {
                        guard let self else { return }
                        if self.isPortableSession && self.phase == .waitingForDummy {
                            self.phase = .waitingForRetry
                        }
                        self.evaluate()
                    }
                }
                return
            }
        }
        phase = .waitingForRetry
        evaluate()
    }

    private func leavePortable() {
        stopPortableMonitors()
        isPortableSession = false
        phase = .idle
        baseline = []
        sidecarDisplay = nil
        dummy = nil
        dummySpec = .initial
        ownedDummyIDs.removeAll()
        isAdaptingDummy = false
        loggedWaitingForUSB = false
        fastConnectRetriesRemaining = 0
    }

    private func startPortableMonitors() {
        usbMonitor?.start()
        if portableTimer == nil {
            portableTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
                Task { @MainActor in
                    self?.refreshAndEvaluate()
                }
            }
        }
    }

    private func stopPortableMonitors() {
        usbMonitor?.stop()
        portableTimer?.invalidate()
        portableTimer = nil
        fastConnectWorkItem?.cancel()
        fastConnectWorkItem = nil
    }

    private func handleNewUSBiPadAttached(productName: String) {
        guard isPortableSession, !isRemoteBlocking(), activity == .idle else { return }
        guard !deviceSnapshots.contains(where: \.connected) else { return }
        manualDisconnect = false
        loggedWaitingForUSB = false
        usbAttachedSnapshot = true
        nextAttempt = .distantPast
        fastConnectRetriesRemaining = 3
        Log.write("检测到新 iPad 通过 USB 接入（\(productName)），准备快速建立有线随航")
        scheduleFastConnect(delay: 0.3)
    }

    private func scheduleFastConnect(delay: TimeInterval) {
        fastConnectWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            self?.refreshAndEvaluate()
        }
        fastConnectWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }

    private func adaptDummy(to sidecarID: CGDirectDisplayID, targetSpec: DummyDisplaySpec?) {
        guard !defaults.bool(forKey: "noDummy") else { return }
        guard let targetSpec else {
            if let dummyID = dummy?.id {
                displayQueue.async { DisplayManager.mirror(dummyID, of: sidecarID) }
            }
            return
        }
        if let existingDummy = dummy, targetSpec.matchesResolution(dummySpec) {
            let dummyID = existingDummy.id
            displayQueue.async { DisplayManager.mirror(dummyID, of: sidecarID) }
            return
        }
        guard !isAdaptingDummy else { return }
        guard let newDummy = VirtualScreen(name: "SideLinker 占位屏", spec: targetSpec, role: .dummy) else {
            if let dummyID = dummy?.id {
                displayQueue.async { DisplayManager.mirror(dummyID, of: sidecarID) }
            }
            return
        }

        ownedDummyIDs.insert(newDummy.id)
        isAdaptingDummy = true
        let previousDummy = dummy
        // 修复 Bug 1：先替换主线程上的强引用，确保后台执行 oldRef = nil 时旧占位屏立即下线而不是白等 5 秒
        self.dummy = newDummy
        Log.write("占位屏自适应 iPad 分辨率：\(targetSpec.descriptionText)")

        displayQueue.async { [weak self] in
            var oldRef: VirtualScreen? = previousDummy
            DisplayManager.activateAndMirrorDummy(newDummy, spec: targetSpec, of: sidecarID, releasing: &oldRef)
            DispatchQueue.main.async {
                guard let self else { return }
                self.isAdaptingDummy = false
                guard self.isPortableSession, self.sidecarDisplay == sidecarID else {
                    if self.dummy === newDummy { self.dummy = nil }
                    self.ownedDummyIDs.remove(newDummy.id)
                    return
                }
                self.dummySpec = targetSpec
                self.ownedDummyIDs = [newDummy.id]
                self.lastDummyAdaptDate = Date()
            }
        }
    }

    private func connectAutomatically() {
        activity = .connecting
        let preferred = defaults.string(forKey: "preferredDevice")
        let policy = connectionPolicy
        let usbMatchedIDs = Set(deviceSnapshots.filter(\.usbAvailable).map(\.id))
        onStateChanged()

        sidecarQueue.async { [weak self] in
            let all = SidecarService.devices()
            // 优先上次设备，其次 USB 已匹配的设备，最后其余设备
            let ordered = all.sorted { lhs, rhs in
                let lid = SidecarService.identifier(lhs)
                let rid = SidecarService.identifier(rhs)
                if (lid == preferred) != (rid == preferred) { return lid == preferred }
                let lUSB = usbMatchedIDs.contains(lid)
                let rUSB = usbMatchedIDs.contains(rid)
                if lUSB != rUSB { return lUSB }
                return false
            }
            let outcome = SidecarService.connectFirst(of: ordered, policy: policy, log: { Log.write($0) })
            let updatedSnapshots = SidecarService.deviceSnapshots()
            let anyUSB = updatedSnapshots.contains(where: \.usbAvailable) || SidecarService.isUSBiPadAttached()

            DispatchQueue.main.async {
                guard let self else { return }
                self.activity = .idle
                self.deviceSnapshots = updatedSnapshots
                self.usbAttachedSnapshot = anyUSB
                self.activeTransport = updatedSnapshots.first(where: \.connected)?.transport ?? outcome.result.transport

                self.recordAttempt(
                    ok: outcome.device != nil,
                    transport: outcome.result.transport,
                    errorMessage: outcome.result.errorDescription
                )
                if let connected = outcome.device {
                    self.fastConnectRetriesRemaining = 0
                    let name = SidecarService.name(connected)
                    self.defaults.set(SidecarService.identifier(connected), forKey: "preferredDevice")
                    Log.write("随航已连接（\(outcome.result.transport.label)）：\(name)")
                    self.notify("随航已连接（\(outcome.result.transport.label)）：\(name)")
                    if self.isPortableSession { self.phase = .connected }
                } else if self.fastConnectRetriesRemaining > 0 {
                    self.fastConnectRetriesRemaining -= 1
                    self.nextAttempt = Date() + 0.5
                    if self.isPortableSession { self.phase = .waitingForRetry }
                    self.scheduleFastConnect(delay: 0.55)
                } else {
                    self.nextAttempt = Date() + (Date().timeIntervalSince(self.portableSince) < 120 ? 5 : 30)
                    Log.write("随航连接失败：\(outcome.result.errorDescription ?? "未知原因")")
                    if self.lastAttempt?.failures == 3 {
                        self.notify("随航已连续 3 次连接失败。请检查：支持数据的 USB-C 线与信任提示，同一 Apple 账户，关闭 Mac 互联网共享和 iPad 个人热点，VPN 允许本地网络。")
                    }
                    if self.isPortableSession { self.phase = .waitingForRetry }
                }
                self.evaluate()
                self.onStateChanged()
            }
        }
    }

    private func recordAttempt(ok: Bool, transport: SidecarTransport, errorMessage: String?) {
        let failures = ok ? 0 : (lastAttempt?.failures ?? 0) + 1
        lastAttempt = SidecarAttempt(
            date: Date(),
            ok: ok,
            failures: failures,
            transport: transport,
            errorMessage: errorMessage
        )
    }

    private func registerDisplayReconfigCallback() {
        CGDisplayRegisterReconfigurationCallback(displayReconfigCallback, Unmanaged.passUnretained(self).toOpaque())
    }

    fileprivate func scheduleReconfigEvaluation() {
        displayObserverWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            self?.refreshAndEvaluate()
        }
        displayObserverWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: item)
    }
}

private func displayReconfigCallback(
    display: CGDirectDisplayID,
    flags: CGDisplayChangeSummaryFlags,
    userInfo: UnsafeMutableRawPointer?
) {
    guard let userInfo else { return }
    let controller = Unmanaged<PortableSidecarController>.fromOpaque(userInfo).takeUnretainedValue()
    DispatchQueue.main.async {
        controller.scheduleReconfigEvaluation()
    }
}
