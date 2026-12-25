import AppKit
import CoreGraphics
import Foundation

/// 无屏便携随航控制器（策略 B：强语义显示器拓扑分类 + 待命零占位屏 + 按需锚点屏 1:1 镜像 + 事件驱动状态机）
@MainActor
final class PortableSidecarController {
    enum Phase: Equatable {
        case idle
        case waitingForUSB
        case preparingAnchor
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
    private(set) var isHeadless = false
    private(set) var hasSystemFallback = false
    private(set) var phase: Phase = .idle
    private(set) var activity: Activity = .idle
    private(set) var deviceSnapshots: [SidecarDeviceSnapshot] = []
    private(set) var usbReadiness: SidecarUSBReadiness = .none
    private(set) var lastAttempt: SidecarAttempt?
    private(set) var activeTransport: SidecarTransport = .unknown

    private var usbAttachedSnapshot = false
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
    private var sidecarObserverWorkItem: DispatchWorkItem?
    private var wakeObserver: NSObjectProtocol?
    private var devicesChangedObserver: NSObjectProtocol?
    private var connectedChangedObserver: NSObjectProtocol?
    private var isRefreshingSnapshots = false
    private var pendingRefreshEvaluate = false
    private var pendingRefreshForceRelay = false

    var isConnecting: Bool { activity != .idle }
    var disconnecting: Bool { activity == .disconnecting }
    var isPortableActive: Bool { isPortableSession }
    var isUSBMonitorRunning: Bool { usbMonitor?.isRunning ?? false }
    var dummyDisplayID: CGDirectDisplayID? { dummy?.id }
    var hasAnchorDummy: Bool { dummy != nil }

    var autoEnabled: Bool {
        get { !defaults.bool(forKey: "autoDisabled") }
        set {
            defaults.set(!newValue, forKey: "autoDisabled")
            if !newValue {
                manualDisconnect = false
                leavePortable()
            }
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
        registerSidecarNotifications()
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
        releaseAnchorDummy()
        displayObserverWorkItem?.cancel()
        displayObserverWorkItem = nil
        sidecarObserverWorkItem?.cancel()
        sidecarObserverWorkItem = nil
        if let wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
            self.wakeObserver = nil
        }
        if let devicesChangedObserver {
            NotificationCenter.default.removeObserver(devicesChangedObserver)
            self.devicesChangedObserver = nil
        }
        if let connectedChangedObserver {
            NotificationCenter.default.removeObserver(connectedChangedObserver)
            self.connectedChangedObserver = nil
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

    func refreshSnapshotsOnly(forceRelay: Bool = false, completion: (() -> Void)? = nil) {
        guard !isRefreshingSnapshots else {
            if forceRelay { pendingRefreshForceRelay = true }
            completion?()
            return
        }
        isRefreshingSnapshots = true
        sidecarQueue.async { [weak self] in
            let readiness = SidecarService.usbReadiness()
            let snapshots = SidecarService.deviceSnapshots(forceRefresh: forceRelay)
            let anyUSB = readiness.isAttached || snapshots.contains(where: \.usbAvailable)
            let connected = snapshots.first(where: \.connected)
            DispatchQueue.main.async {
                guard let self else { return }
                let previousReadiness = self.usbReadiness
                let previousDeviceIDs = Set(self.deviceSnapshots.map(\.id))
                let newDeviceIDs = Set(snapshots.map(\.id))

                self.isRefreshingSnapshots = false
                self.usbReadiness = readiness
                self.deviceSnapshots = snapshots
                self.usbAttachedSnapshot = anyUSB
                self.activeTransport = connected?.transport ?? .unknown

                if self.isPortableSession,
                   !self.manualDisconnect,
                   connected == nil,
                   Self.shouldClearBackoff(
                       previousReadiness: previousReadiness,
                       newReadiness: readiness,
                       previousDeviceIDs: previousDeviceIDs,
                       newDeviceIDs: newDeviceIDs
                   ) {
                    self.nextAttempt = .distantPast
                }

                self.onStateChanged()
                completion?()

                if self.pendingRefreshEvaluate || self.pendingRefreshForceRelay {
                    let shouldEvaluate = self.pendingRefreshEvaluate
                    let shouldForce = self.pendingRefreshForceRelay
                    self.pendingRefreshEvaluate = false
                    self.pendingRefreshForceRelay = false
                    if shouldEvaluate {
                        self.refreshAndEvaluate(forceRelay: shouldForce)
                    } else {
                        self.refreshSnapshotsOnly(forceRelay: shouldForce)
                    }
                }
            }
        }
    }

    func refreshAndEvaluate(forceRelay: Bool = false) {
        if isRefreshingSnapshots {
            pendingRefreshEvaluate = true
            if forceRelay { pendingRefreshForceRelay = true }
            return
        }
        refreshSnapshotsOnly(forceRelay: forceRelay) { [weak self] in
            self?.evaluate()
        }
    }

    /// 切换虚拟单屏前调用：清除便携模式、锚点屏及 USB 监听，并返回需要排除并等待下线的全部占位屏 ID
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
            let readiness = SidecarService.usbReadiness()
            let updatedSnapshots = SidecarService.deviceSnapshots()
            let anyUSB = readiness.isAttached || updatedSnapshots.contains(where: \.usbAvailable)
            DispatchQueue.main.async {
                guard let self else { return }
                self.usbReadiness = readiness
                self.deviceSnapshots = updatedSnapshots
                self.usbAttachedSnapshot = anyUSB
                self.activeTransport = updatedSnapshots.first(where: \.connected)?.transport ?? .unknown
                self.onStateChanged()
            }
        }
    }

    /// 仅根据显示器拓扑与策略判断当前是否属于「无物理屏便携态」
    nonisolated static func shouldOperateHeadless(topology: DisplayTopologySnapshot, debugForcePortable: Bool) -> Bool {
        topology.isHeadless || debugForcePortable
    }

    /// USB 通道从未就绪跃迁为数据链路就绪，或有线状态下新发现随航设备时，立即打断退避等待
    nonisolated static func shouldClearBackoff(
        previousReadiness: SidecarUSBReadiness,
        newReadiness: SidecarUSBReadiness,
        previousDeviceIDs: Set<String>,
        newDeviceIDs: Set<String>
    ) -> Bool {
        if !previousReadiness.isLinkReady && newReadiness.isLinkReady {
            return true
        }
        if newReadiness.isAttached && !newDeviceIDs.subtracting(previousDeviceIDs).isEmpty {
            return true
        }
        return false
    }

    func evaluate() {
        guard !isRemoteBlocking(), activity == .idle, phase != .preparingAnchor else { return }

        let topology = DisplayManager.topology(ownedVirtualIDs: ownedDummyIDs)
        isHeadless = topology.isHeadless
        hasSystemFallback = topology.hasSystemFallback
        let effectiveHeadless = Self.shouldOperateHeadless(
            topology: topology,
            debugForcePortable: defaults.bool(forKey: "debugForcePortable")
        )
        let sidecarOn = deviceSnapshots.contains(where: \.connected)

        if manualDisconnect {
            if !effectiveHeadless {
                manualDisconnect = false
            } else {
                releaseAnchorDummy()
                stopPortableTimer()
                isPortableSession = false
                phase = .idle
                sidecarDisplay = nil
                if autoEnabled {
                    usbMonitor?.start()
                } else {
                    usbMonitor?.stop()
                }
                onStateChanged()
                return
            }
        }

        guard isPortableSession else {
            if autoEnabled, !sidecarOn, effectiveHeadless {
                enterPortable(hasSystemFallback: topology.hasSystemFallback)
                return
            }
            if sidecarOn && effectiveHeadless {
                syncConnectedSidecarDisplay(topology: topology)
            } else if !sidecarOn && dummy != nil {
                releaseAnchorDummy()
            }
            onStateChanged()
            return
        }

        // 物理显示器重新接入：立即退出无屏便携模式、停止 USB 监听并释放锚点屏（保留原生随航扩展屏或回到桌面）
        if !effectiveHeadless {
            Log.write("检测到物理显示器接入（\(topology.physical.sorted())），退出无屏便携模式")
            leavePortable()
            onStateChanged()
            return
        }

        if sidecarOn {
            phase = .connected
            fastConnectRetriesRemaining = 0
            syncConnectedSidecarDisplay(topology: topology)
            onStateChanged()
            return
        }

        if sidecarDisplay != nil {
            // 随航已断开：立刻释放锚点屏，把无屏待命交回给 macOS 系统兜底屏
            sidecarDisplay = nil
            releaseAnchorDummy()
            if usbAttachedSnapshot {
                nextAttempt = Date() + 10
            }
        }

        if connectionPolicy == .wiredOnly && !usbAttachedSnapshot {
            releaseAnchorDummy()
            phase = .waitingForUSB
            if !loggedWaitingForUSB {
                loggedWaitingForUSB = true
                let fallbackHint = topology.hasSystemFallback ? "（系统无屏兜底屏运行中，待命零占位屏）" : ""
                Log.write("无物理显示器便携待命\(fallbackHint)：仅限有线随航策略，等待通过 USB 数据线连接 iPad")
            }
            onStateChanged()
            return
        }

        loggedWaitingForUSB = false
        if Date() >= nextAttempt {
            prepareAnchorAndConnectAutomatically()
        } else {
            if fastConnectRetriesRemaining == 0 {
                releaseAnchorDummy()
            }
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

        if wasConnected {
            executeManualToggle(deviceID: deviceID, name: name, wasConnected: true, policy: policy)
            return
        }

        let topology = DisplayManager.topology(ownedVirtualIDs: ownedDummyIDs)
        let effectiveHeadless = Self.shouldOperateHeadless(
            topology: topology,
            debugForcePortable: defaults.bool(forKey: "debugForcePortable")
        )
        if effectiveHeadless {
            ensureAnchorDummy(updatePhase: false) { [weak self] _ in
                self?.executeManualToggle(deviceID: deviceID, name: name, wasConnected: false, policy: policy)
            }
        } else {
            executeManualToggle(deviceID: deviceID, name: name, wasConnected: false, policy: policy)
        }
    }

    private func executeManualToggle(
        deviceID: String,
        name: String,
        wasConnected: Bool,
        policy: SidecarConnectionPolicy
    ) {
        sidecarQueue.async { [weak self] in
            var devices = SidecarService.devices()
            if !wasConnected, !devices.contains(where: { SidecarService.identifier($0) == deviceID }) {
                devices = SidecarService.devices(forceRefresh: true)
            }
            let target = devices.first(where: { SidecarService.identifier($0) == deviceID })
            let result: SidecarActionResult
            if let target {
                result = wasConnected
                    ? SidecarService.disconnect(target)
                    : SidecarService.connectFirst(of: [target], policy: policy, log: { Log.write($0) }).result
            } else {
                result = SidecarActionResult(ok: false, transport: .unknown, errorDescription: "未找到目标 iPad 设备")
            }
            let readiness = SidecarService.usbReadiness()
            let updatedSnapshots = SidecarService.deviceSnapshots()
            let anyUSB = readiness.isAttached || updatedSnapshots.contains(where: \.usbAvailable)

            DispatchQueue.main.async {
                guard let self else { return }
                self.activity = .idle
                self.usbReadiness = readiness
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
                    if !wasConnected && !updatedSnapshots.contains(where: \.connected) {
                        self.releaseAnchorDummy()
                    }
                } else if !wasConnected {
                    self.defaults.set(deviceID, forKey: "preferredDevice")
                    if result.transport == .wireless {
                        Log.write("提示：当前走无线随航，系统将与 iPhone 无线连续互通相机互斥")
                    }
                } else {
                    self.sidecarDisplay = nil
                    self.releaseAnchorDummy()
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
            refreshSnapshotsOnly(forceRelay: true) { [weak self] in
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

    private func enterPortable(hasSystemFallback: Bool) {
        isPortableSession = true
        portableSince = Date()
        nextAttempt = .distantPast
        loggedWaitingForUSB = false
        startPortableMonitors()
        let fallbackDesc = hasSystemFallback ? "（已识别系统无屏兜底屏，待命不创建占位屏）" : ""
        Log.write("进入无屏便携模式\(fallbackDesc)")
        evaluate()
    }

    private func leavePortable() {
        stopPortableMonitors()
        isPortableSession = false
        phase = .idle
        sidecarDisplay = nil
        loggedWaitingForUSB = false
        fastConnectRetriesRemaining = 0
        releaseAnchorDummy()
    }

    private func startPortableMonitors() {
        usbMonitor?.start()
        if portableTimer == nil {
            // 事件驱动为主（IOKit + SidecarCore 通知 + DisplayReconfig），10 秒定时器仅作低频兜底
            portableTimer = Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { [weak self] _ in
                Task { @MainActor in
                    self?.refreshAndEvaluate()
                }
            }
        }
    }

    private func stopPortableTimer() {
        portableTimer?.invalidate()
        portableTimer = nil
        fastConnectWorkItem?.cancel()
        fastConnectWorkItem = nil
    }

    private func stopPortableMonitors() {
        usbMonitor?.stop()
        stopPortableTimer()
    }

    private func releaseAnchorDummy() {
        guard dummy != nil || !ownedDummyIDs.isEmpty else { return }
        dummy = nil
        dummySpec = .initial
        ownedDummyIDs.removeAll()
        isAdaptingDummy = false
        Log.write("已释放随航锚点虚拟屏")
    }

    private func ensureAnchorDummy(updatePhase: Bool, completion: @escaping @MainActor (Bool) -> Void) {
        guard !defaults.bool(forKey: "noDummy") else {
            completion(true)
            return
        }
        if dummy != nil {
            completion(true)
            return
        }
        let initialSpec = DummyDisplaySpec.initial
        guard let created = VirtualScreen(name: "SideLinker 锚点屏", spec: initialSpec, role: .dummy) else {
            Log.write("创建随航锚点虚拟屏失败")
            completion(false)
            return
        }
        dummy = created
        dummySpec = initialSpec
        ownedDummyIDs.insert(created.id)
        if updatePhase {
            phase = .preparingAnchor
        }
        Log.write("已按需创建随航锚点虚拟屏（display \(created.id)），防止系统销毁兜底屏后随航主动断开")
        onStateChanged()

        let dummyID = created.id
        displayQueue.async { [weak self] in
            let deadline = Date() + 5
            while !DisplayManager.active().contains(dummyID) && Date() < deadline {
                Thread.sleep(forTimeInterval: 0.1)
            }
            DispatchQueue.main.async {
                guard let self else { return }
                completion(self.dummy === created)
            }
        }
    }

    private func prepareAnchorAndConnectAutomatically() {
        ensureAnchorDummy(updatePhase: true) { [weak self] ready in
            guard let self else { return }
            guard ready,
                  self.isPortableSession,
                  !self.isRemoteBlocking(),
                  self.activity == .idle,
                  !self.deviceSnapshots.contains(where: \.connected) else {
                if !self.deviceSnapshots.contains(where: \.connected) {
                    self.releaseAnchorDummy()
                }
                if self.phase == .preparingAnchor {
                    self.phase = .waitingForRetry
                }
                self.evaluate()
                return
            }
            let latestTopology = DisplayManager.topology(ownedVirtualIDs: self.ownedDummyIDs)
            guard Self.shouldOperateHeadless(
                topology: latestTopology,
                debugForcePortable: self.defaults.bool(forKey: "debugForcePortable")
            ) else {
                self.leavePortable()
                self.onStateChanged()
                return
            }
            self.connectAutomatically()
        }
    }

    private func syncConnectedSidecarDisplay(topology: DisplayTopologySnapshot) {
        let resolvedSidecarID = topology.sidecar.first
            ?? SidecarService.connectedDisplayIDs().first
            ?? sidecarDisplay
        guard let id = resolvedSidecarID else { return }

        let isNewlyDiscovered = sidecarDisplay != id
        sidecarDisplay = id

        if dummy == nil && !defaults.bool(forKey: "noDummy") {
            let targetSpec = DisplayManager.readDummySpec(for: id) ?? .initial
            if let anchor = VirtualScreen(name: "SideLinker 锚点屏", spec: targetSpec, role: .dummy) {
                dummy = anchor
                dummySpec = targetSpec
                ownedDummyIDs.insert(anchor.id)
                let anchorID = anchor.id
                displayQueue.async {
                    let deadline = Date() + 5
                    while !DisplayManager.active().contains(anchorID) && Date() < deadline {
                        Thread.sleep(forTimeInterval: 0.1)
                    }
                    DisplayManager.mirror(anchorID, of: id)
                }
                Log.write("已为已连接随航补建 1:1 锚点镜像屏：\(targetSpec.descriptionText)")
            }
            return
        }

        if isNewlyDiscovered {
            let targetSpec = DisplayManager.readDummySpec(for: id)
            adaptDummy(to: id, targetSpec: targetSpec)
        } else if !isAdaptingDummy,
                  Date().timeIntervalSince(lastDummyAdaptDate) > 3,
                  let targetSpec = DisplayManager.readDummySpec(for: id),
                  !targetSpec.matchesResolution(dummySpec) {
            adaptDummy(to: id, targetSpec: targetSpec)
        }
    }

    private func handleNewUSBiPadAttached(productName: String) {
        guard !isRemoteBlocking(), activity == .idle else { return }
        guard !deviceSnapshots.contains(where: \.connected) else { return }
        let topology = DisplayManager.topology(ownedVirtualIDs: ownedDummyIDs)
        guard autoEnabled, Self.shouldOperateHeadless(
            topology: topology,
            debugForcePortable: defaults.bool(forKey: "debugForcePortable")
        ) else { return }

        manualDisconnect = false
        loggedWaitingForUSB = false
        usbAttachedSnapshot = true
        portableSince = Date()
        nextAttempt = .distantPast
        fastConnectRetriesRemaining = 3
        if !isPortableSession {
            isPortableSession = true
            startPortableMonitors()
        }
        Log.write("检测到新 iPad 通过 USB 接入（\(productName)），准备快速建立有线随航")
        scheduleFastConnect(delay: 0.35, forceRelay: true)
    }

    private func scheduleFastConnect(delay: TimeInterval, forceRelay: Bool = false) {
        fastConnectWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            self?.refreshAndEvaluate(forceRelay: forceRelay)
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
        guard let newDummy = VirtualScreen(name: "SideLinker 锚点屏", spec: targetSpec, role: .dummy) else {
            if let dummyID = dummy?.id {
                displayQueue.async { DisplayManager.mirror(dummyID, of: sidecarID) }
            }
            return
        }

        ownedDummyIDs.insert(newDummy.id)
        isAdaptingDummy = true
        let previousDummy = dummy
        // 先替换主线程上的强引用，确保后台释放 oldRef 时旧锚点屏立即下线且全程至少维持 2 块在线屏
        self.dummy = newDummy
        Log.write("锚点屏自适应 iPad 分辨率并 1:1 镜像：\(targetSpec.descriptionText)")

        displayQueue.async { [weak self] in
            var oldRef: VirtualScreen? = previousDummy
            DisplayManager.activateAndMirrorDummy(newDummy, spec: targetSpec, of: sidecarID, releasing: &oldRef)
            DispatchQueue.main.async {
                guard let self else { return }
                self.isAdaptingDummy = false
                guard self.sidecarDisplay == sidecarID,
                      self.deviceSnapshots.contains(where: \.connected) else {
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
            var all = SidecarService.devices()
            let currentReadiness = SidecarService.usbReadiness()
            if all.isEmpty && currentReadiness.isAttached {
                all = SidecarService.devices(forceRefresh: true)
            }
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
            let outcome: (device: NSObject?, result: SidecarActionResult)
            if ordered.isEmpty {
                let hint: String
                switch currentReadiness {
                case .physicalOnly:
                    hint = "已检测到 iPad USB 连接，但数据通道未就绪（请解锁 iPad 并点击「信任此电脑」，或更换支持数据的 USB-C 线）"
                case .wiredLinkReady:
                    hint = "iPad USB 链路已就绪，但随航服务尚未发现设备（请确认同一 Apple 账户且双方均已开启 Wi-Fi 与蓝牙）"
                case .none:
                    hint = "未发现可用的 iPad 设备"
                }
                outcome = (nil, SidecarActionResult(ok: false, transport: .unknown, errorDescription: hint))
            } else {
                outcome = SidecarService.connectFirst(of: ordered, policy: policy, log: { Log.write($0) })
            }

            let updatedReadiness = SidecarService.usbReadiness()
            let updatedSnapshots = SidecarService.deviceSnapshots()
            let anyUSB = updatedReadiness.isAttached || updatedSnapshots.contains(where: \.usbAvailable)

            DispatchQueue.main.async {
                guard let self else { return }
                self.activity = .idle
                self.usbReadiness = updatedReadiness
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
                } else if self.fastConnectRetriesRemaining > 0 && anyUSB {
                    self.fastConnectRetriesRemaining -= 1
                    self.nextAttempt = Date() + 0.6
                    if self.isPortableSession { self.phase = .waitingForRetry }
                    self.scheduleFastConnect(delay: 0.65, forceRelay: true)
                } else {
                    // 进入退避等待期时释放锚点屏，避免未连接状态下长期占用虚拟屏
                    self.releaseAnchorDummy()
                    self.nextAttempt = Date() + (Date().timeIntervalSince(self.portableSince) < 120 ? 5 : 30)
                    Log.write("随航连接失败：\(outcome.result.errorDescription ?? "未知原因")")
                    if self.lastAttempt?.failures == 3 {
                        self.notify("随航已连续 3 次连接失败。请检查：支持数据的 USB-C 线与信任提示，同一 Apple 账户，Wi-Fi 与蓝牙均已开启，关闭 Mac 互联网共享和 iPad 个人热点。")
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

    private func registerSidecarNotifications() {
        let center = NotificationCenter.default
        devicesChangedObserver = center.addObserver(
            forName: SidecarService.devicesChangedNotificationName,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.scheduleSidecarNotificationEvaluation()
            }
        }
        connectedChangedObserver = center.addObserver(
            forName: SidecarService.connectedDevicesChangedNotificationName,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.scheduleSidecarNotificationEvaluation()
            }
        }
    }

    fileprivate func scheduleReconfigEvaluation() {
        displayObserverWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            self?.refreshAndEvaluate()
        }
        displayObserverWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: item)
    }

    private func scheduleSidecarNotificationEvaluation() {
        sidecarObserverWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            self?.refreshAndEvaluate()
        }
        sidecarObserverWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: item)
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
