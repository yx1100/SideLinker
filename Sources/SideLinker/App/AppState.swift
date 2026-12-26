import Foundation
import Observation

struct SidecarAttempt: Equatable, Sendable {
    let date: Date
    let ok: Bool
    let failures: Int
    let transport: SidecarTransport
    let errorMessage: String?
}

/// 设置窗口和引导页共享的响应式状态快照与操作回调
@Observable
@MainActor
final class AppState {
    var sidecarSupported = true
    var sidecarDevices: [SidecarDeviceSnapshot] = []
    var sidecarConnectionPolicy: SidecarConnectionPolicy = .wiredOnly
    var autoConnect = true
    var sidecarBusy = false
    var sidecarAttempt: SidecarAttempt?
    var activeTransport: SidecarTransport = .unknown
    var isHeadless = false
    var hasSystemFallback = false
    var usbReadiness: SidecarUSBReadiness = .none

    var remoteActive = false
    var activePreset: DisplayPreset?
    var selectedPreset: DisplayPreset = .standard
    var customPresets: [DisplayPreset] = []
    var isPortrait = false
    var remoteBusy = false
    var remoteRestoringLocked = false
    var remoteAutoRestore = true

    var launchAtLogin = false
    var preventDisplaySleep = true
    var restoreShortcutAvailable = true

    var setAutoConnect: (Bool) -> Void = { _ in }
    var setSidecarConnectionPolicy: (SidecarConnectionPolicy) -> Void = { _ in }
    var toggleSidecar: (String) -> Void = { _ in }
    var toggleRemote: () -> Void = {}
    var setSelectedPreset: (DisplayPreset) -> Void = { _ in }
    var setPortrait: (Bool) -> Void = { _ in }
    var addCustomPreset: (DisplayPreset) -> Void = { _ in }
    var removeCustomPreset: (String) -> Void = { _ in }
    var setRemoteAutoRestore: (Bool) -> Void = { _ in }
    var setLaunchAtLogin: (Bool) -> Void = { _ in }
    var setPreventDisplaySleep: (Bool) -> Void = { _ in }
    var showTour: () -> Void = {}
}
