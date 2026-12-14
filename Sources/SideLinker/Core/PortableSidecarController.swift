import AppKit
import CoreGraphics
import Foundation

/// 便携随航控制器：在独立 sidecarQueue 上执行 Sidecar XPC，绝不堵塞显示器恢复与 App 退出
@MainActor
final class PortableSidecarController {
    enum Phase: Equatable {
        case idle
        case waitingForDummy
        case waitingForUSB
        case waitingForRetry
        case connecting
        case connected
    }

    private let defaults: UserDefaults
    private let displayQueue: DispatchQueue
    private let sidecarQueue = DispatchQueue(label: "sidelinker.sidecar")
    private let notify: (String) -> Void
    private let onStateChanged: () -> Void

    private(set) var phase: Phase = .idle
    private(set) var deviceSnapshots: [SidecarDeviceSnapshot] = []
    private(set) var disconnecting = false
    private(set) var lastAttempt: SidecarAttempt?
    private(set) var activeTransport: SidecarTransport = .unknown

    private var baseline: Set<CGDirectDisplayID> = []
    private var dummy: VirtualScreen?
    private var sidecarDisplay: CGDirectDisplayID?
    private var portableSince = Date()
    private var nextAttempt = Date.distantPast
    private var manualDisconnect = false
    private var loggedWaitingForUSB = false
    private var isRemoteBlocking: () -> Bool = { false }

    private var displayObserverWorkItem: DispatchWorkItem?
    private var wakeObserver: NSObjectProtocol?
    private var fallbackTimer: Timer?
    private var isRefreshingSnapshots = false

    var isConnecting: Bool { phase == .connecting }
    var isPortableActive: Bool { phase != .idle }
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
        fallbackTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.refreshAndEvaluate()
            }
        }
        refreshAndEvaluate()
    }

    func stop() {
        fallbackTimer?.invalidate()
        fallbackTimer = nil
        if let wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
            self.wakeObserver = nil
        }
        CGDisplayRemoveReconfigurationCallback(displayReconfigCallback, Unmanaged.passUnretained(self).toOpaque())
    }

    func refreshSnapshotsOnly(completion: (() -> Void)? = nil) {
        guard !isRefreshingSnapshots else {
            completion?()
            return
        }
        isRefreshingSnapshots = true
        sidecarQueue.async { [weak self] in
            let snapshots = SidecarService.deviceSnapshots()
            let connected = snapshots.first(where: \.connected)
            DispatchQueue.main.async {
                guard let self else { return }
                self.isRefreshingSnapshots = false
                self.deviceSnapshots = snapshots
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

    /// 切换虚拟单屏前调用：清除便携模式并返回需要排除并等待下线的占位屏 ID
    func leaveForRemote() -> Set<CGDirectDisplayID> {
        let excluded: Set<CGDirectDisplayID> = dummy.map { [$0.id] } ?? []
        leavePortable()
        return excluded
    }

    func evaluate() {
        guard !isRemoteBlocking(), phase != .connecting, phase != .waitingForDummy else { return }

        let sidecarOn = deviceSnapshots.contains(where: \.connected)
        let displays = Set(DisplayManager.online()).subtracting([dummy?.id].compactMap { $0 })

        if manualDisconnect {
            if isPortableActive { leavePortable() }
            if !displays.isEmpty { manualDisconnect = false }
            onStateChanged()
            return
        }

        guard isPortableActive else {
            if autoEnabled, !sidecarOn, displays.isEmpty || defaults.bool(forKey: "debugForcePortable") {
                enterPortable(baseline: displays)
            }
            return
        }

        let extra = displays.subtracting(baseline).subtracting([sidecarDisplay].compactMap { $0 })
        if sidecarOn {
            if !extra.isEmpty {
                if sidecarDisplay == nil && extra.count == 1, let id = extra.first {
                    // 随航刚连上：记录随航显示器 ID；使用 4:3 占位屏镜像作为系统保活
                    sidecarDisplay = id
                    phase = .connected
                    if let dummyID = dummy?.id {
                        displayQueue.async { DisplayManager.mirror(dummyID, of: id) }
                    }
                } else {
                    // 有新的物理显示器接入（含同时连入多块的边界情况），立即退出便携模式
                    leavePortable()
                }
            } else {
                phase = .connected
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

        if connectionPolicy == .wiredOnly && !deviceSnapshots.contains(where: \.usbAvailable) && !SidecarService.isUSBiPadAttached() {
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

    func toggleManual(deviceID: String) {
        guard phase != .connecting, !isRemoteBlocking() else { return }
        let snapshot = deviceSnapshots.first(where: { $0.id == deviceID })
        let name = snapshot?.name ?? "iPad"
        let wasConnected = snapshot?.connected ?? false
        let policy = connectionPolicy

        phase = .connecting
        disconnecting = wasConnected
        manualDisconnect = wasConnected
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

            DispatchQueue.main.async {
                guard let self else { return }
                self.disconnecting = false
                self.deviceSnapshots = updatedSnapshots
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
                self.phase = updatedSnapshots.contains(where: \.connected) ? .connected : .idle
                self.evaluate()
                self.onStateChanged()
            }
        }
    }

    private func enterPortable(baseline: Set<CGDirectDisplayID>) {
        self.baseline = baseline
        portableSince = Date()
        nextAttempt = .distantPast
        loggedWaitingForUSB = false

        if !defaults.bool(forKey: "noDummy") {
            // 使用 4:3 尺寸占位屏，镜像到 iPad 时避免 16:9 比例失真
            let created = VirtualScreen(
                name: "SideLinker 占位屏",
                width: 2048,
                height: 1536,
                ppi: 132,
                hiDPI: false,
                refreshRate: 60,
                role: .dummy
            )
            dummy = created
            if let dummyID = created?.id {
                phase = .waitingForDummy
                onStateChanged()
                displayQueue.async { [weak self] in
                    let deadline = Date() + 5
                    while !DisplayManager.active().contains(dummyID) && Date() < deadline {
                        Thread.sleep(forTimeInterval: 0.2)
                    }
                    DispatchQueue.main.async {
                        guard let self else { return }
                        if self.phase == .waitingForDummy {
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
        phase = .idle
        baseline = []
        sidecarDisplay = nil
        dummy = nil
        loggedWaitingForUSB = false
    }

    private func connectAutomatically() {
        phase = .connecting
        disconnecting = false
        let preferred = defaults.string(forKey: "preferredDevice")
        let policy = connectionPolicy
        onStateChanged()

        sidecarQueue.async { [weak self] in
            let all = SidecarService.devices()
            let ordered = all.filter { SidecarService.identifier($0) == preferred }
                + all.filter { SidecarService.identifier($0) != preferred }
            let outcome = SidecarService.connectFirst(of: ordered, policy: policy, log: { Log.write($0) })
            let updatedSnapshots = SidecarService.deviceSnapshots()

            DispatchQueue.main.async {
                guard let self else { return }
                self.deviceSnapshots = updatedSnapshots
                self.activeTransport = updatedSnapshots.first(where: \.connected)?.transport ?? outcome.result.transport
                // 前 2 分钟每 5 秒重试，之后每 30 秒
                self.nextAttempt = Date() + (Date().timeIntervalSince(self.portableSince) < 120 ? 5 : 30)

                self.recordAttempt(
                    ok: outcome.device != nil,
                    transport: outcome.result.transport,
                    errorMessage: outcome.result.errorDescription
                )
                if let connected = outcome.device {
                    let name = SidecarService.name(connected)
                    self.defaults.set(SidecarService.identifier(connected), forKey: "preferredDevice")
                    Log.write("随航已连接（\(outcome.result.transport.label)）：\(name)")
                    self.notify("随航已连接（\(outcome.result.transport.label)）：\(name)")
                    self.phase = .connected
                } else {
                    Log.write("随航连接失败：\(outcome.result.errorDescription ?? "未知原因")")
                    if self.lastAttempt?.failures == 3 {
                        self.notify("随航已连续 3 次连接失败。请检查：支持数据的 USB-C 线与信任提示，同一 Apple 账户，关闭 Mac 互联网共享和 iPad 个人热点，VPN 允许本地网络。")
                    }
                    self.phase = .waitingForRetry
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
