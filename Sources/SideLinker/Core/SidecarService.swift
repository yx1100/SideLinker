import CGPrivate
import Darwin
import Foundation
import IOKit
import ObjectiveC

enum SidecarConnectionPolicy: String, CaseIterable, Codable, Identifiable, Sendable {
    case wiredOnly
    case preferWired

    var id: String { rawValue }

    var title: String {
        switch self {
        case .wiredOnly: "仅限有线（推荐）"
        case .preferWired: "优先有线，无有线时回退无线"
        }
    }

    var subtitle: String {
        switch self {
        case .wiredOnly: "强制走 USB 有线随航，避免占用无线点对点通道而中断 iPhone 无线连续互通相机麦克风"
        case .preferWired: "有 USB 线时优先走有线，未插线或有线失败时自动回退无线随航"
        }
    }
}

enum SidecarTransport: String, Equatable, Sendable {
    case wired
    case wireless
    case unknown

    var label: String {
        switch self {
        case .wired: "有线 USB"
        case .wireless: "无线 Wi-Fi"
        case .unknown: "已连接"
        }
    }
}

struct SidecarDeviceSnapshot: Identifiable, Equatable, Sendable {
    let id: String
    let name: String
    let connected: Bool
    let usbAvailable: Bool
    let transport: SidecarTransport
}

struct SidecarActionResult: Equatable, Sendable {
    let ok: Bool
    let transport: SidecarTransport
    let errorDescription: String?
}

enum SidecarPolicyPlanner {
    /// 返回需要依次尝试的传输方式列表：true 表示有线，false 表示无线
    static func planAttempts(policy: SidecarConnectionPolicy, usbAvailable: Bool) -> [Bool] {
        switch policy {
        case .wiredOnly:
            usbAvailable ? [true] : []
        case .preferWired:
            usbAvailable ? [true, false] : [false]
        }
    }
}

/// SidecarCore 私有框架封装与 USB/网络通道探测。connect/disconnect 会阻塞等待结果，只能在后台队列调用。
enum SidecarService {
    typealias CompletionBlock = @convention(block) (NSError?) -> Void

    private static let managerClass: NSObject.Type? = {
        guard dlopen("/System/Library/PrivateFrameworks/SidecarCore.framework/SidecarCore", RTLD_LAZY) != nil else {
            return nil
        }
        return NSClassFromString("SidecarDisplayManager") as? NSObject.Type
    }()

    private static let manager: NSObject? = {
        guard let cls = managerClass else { return nil }
        let sel = Selector(("sharedManager"))
        guard (cls as AnyObject).responds(to: sel) else { return nil }
        return cls.perform(sel)?.takeUnretainedValue() as? NSObject
    }()

    static var isSupported: Bool {
        guard let cls = managerClass else { return false }
        let sel = Selector(("isSupported"))
        guard let method = class_getClassMethod(cls, sel) else { return manager != nil }
        let fn = unsafeBitCast(method_getImplementation(method), to: (@convention(c) (AnyClass, Selector) -> ObjCBool).self)
        return fn(cls, sel).boolValue
    }

    /// 可连接的设备，排除同样出现在列表里的 Vision Pro
    static func devices() -> [NSObject] { list("devices").filter { !isRealityDevice($0) } }
    static func connected() -> [NSObject] { list("connectedDevices") }

    static func name(_ device: NSObject) -> String {
        let sel = Selector(("name"))
        guard device.responds(to: sel),
              let value = device.perform(sel)?.takeUnretainedValue() as? String else {
            return "未知设备"
        }
        return value
    }

    static func identifier(_ device: NSObject) -> String {
        let sel = Selector(("identifier"))
        guard device.responds(to: sel),
              let value = device.perform(sel)?.takeUnretainedValue() else {
            return name(device)
        }
        return "\(value)"
    }

    /// 采集当前设备列表与通道快照（应在后台队列调用，避免主线程阻塞在 XPC）
    static func deviceSnapshots() -> [SidecarDeviceSnapshot] {
        let allDevices = devices()
        let connectedIDs = Set(connected().map { identifier($0) })
        let attachedNames = USBiPadMonitor.attachediPadNames()
        let anriActive = hasActiveInterface(withPrefix: "anri")
        let globalUSB = anriActive || !attachedNames.isEmpty
        let activeTransport = connectedIDs.isEmpty ? .unknown : detectActiveTransport()

        let perDeviceMatches: [Bool] = allDevices.map { device in
            let deviceName = name(device)
            return attachedNames.contains { usbName in
                deviceName.localizedCaseInsensitiveContains(usbName) || usbName.localizedCaseInsensitiveContains(deviceName)
            }
        }
        let hasSpecificMatch = perDeviceMatches.contains(true)

        return zip(allDevices, perDeviceMatches).map { device, matched in
            let id = identifier(device)
            let isConnected = connectedIDs.contains(id)
            let usbAvailable = allDevices.count <= 1
                ? globalUSB
                : (hasSpecificMatch ? matched : globalUSB)
            return SidecarDeviceSnapshot(
                id: id,
                name: name(device),
                connected: isConnected,
                usbAvailable: usbAvailable,
                transport: isConnected ? activeTransport : .unknown
            )
        }
    }

    /// 检查是否有 Apple iPad 通过 USB 数据总线或 USB 伴生网卡接入
    static func isUSBiPadAttached() -> Bool {
        hasActiveInterface(withPrefix: "anri") || !USBiPadMonitor.attachediPadNames().isEmpty
    }

    /// 识别当前随航实际使用的传输通道：anri*/anpi* 活跃优先判定为有线，否则若 llw0 活跃判定为无线
    static func detectActiveTransport() -> SidecarTransport {
        if hasActiveWiredInterface() { return .wired }
        if isInterfaceActive("llw0") { return .wireless }
        return .unknown
    }

    static func evaluateInterfaceActive(mediaResult: Int32, flags: Int32) -> Bool {
        if mediaResult >= 0 { return mediaResult == 1 }
        return (flags & IFF_UP) != 0 && (flags & IFF_RUNNING) != 0
    }

    static func isInterfaceActive(_ name: String) -> Bool {
        let media = name.withCString { SLInterfaceMediaActive($0) }
        if media >= 0 { return media == 1 }

        var addrs: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&addrs) == 0, let first = addrs else { return false }
        defer { freeifaddrs(first) }
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let current = cursor {
            let ifa = current.pointee
            if let cname = ifa.ifa_name, String(cString: cname) == name,
               evaluateInterfaceActive(mediaResult: -1, flags: Int32(ifa.ifa_flags)) {
                return true
            }
            cursor = ifa.ifa_next
        }
        return false
    }

    static func hasActiveInterface(withPrefix prefix: String) -> Bool {
        var addrs: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&addrs) == 0, let first = addrs else { return false }
        defer { freeifaddrs(first) }

        var seen: Set<String> = []
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let current = cursor {
            let ifa = current.pointee
            if let cname = ifa.ifa_name {
                let name = String(cString: cname)
                if name.hasPrefix(prefix), seen.insert(name).inserted, isInterfaceActive(name) {
                    return true
                }
            }
            cursor = ifa.ifa_next
        }
        return false
    }

    static func hasActiveWiredInterface() -> Bool {
        hasActiveInterface(withPrefix: "anri") || hasActiveInterface(withPrefix: "anpi")
    }

    /// 按连接策略与设备顺序尝试建立随航连接
    static func connectFirst(
        of devices: [NSObject],
        policy: SidecarConnectionPolicy = .wiredOnly,
        log: (String) -> Void = { _ in }
    ) -> (device: NSObject?, result: SidecarActionResult) {
        let usbAttached = isUSBiPadAttached()
        let attempts = SidecarPolicyPlanner.planAttempts(policy: policy, usbAvailable: usbAttached)
        guard !attempts.isEmpty else {
            let msg = "未检测到 USB 有线连接的 iPad（请确认使用支持数据传输的 USB-C 线直连 Mac，并在 iPad 上信任此电脑）"
            log(msg)
            return (nil, SidecarActionResult(ok: false, transport: .unknown, errorDescription: msg))
        }

        var lastError: String?
        for wired in attempts {
            for device in devices {
                log("尝试\(wired ? "有线" : "无线")连接 \(name(device))…")
                let result = connect(device, wired: wired)
                if result.ok { return (device, result) }
                if let err = result.errorDescription { lastError = err }
            }
        }
        return (nil, SidecarActionResult(ok: false, transport: .unknown, errorDescription: lastError))
    }

    static func connect(_ device: NSObject, wired: Bool, timeout: TimeInterval = 20) -> SidecarActionResult {
        guard isSupported, let manager else {
            return SidecarActionResult(ok: false, transport: .unknown, errorDescription: "当前系统不支持 SidecarCore")
        }
        let group = DispatchGroup()
        var succeeded = false
        var errorDesc: String?
        let completion: CompletionBlock = { error in
            if let error {
                errorDesc = "\(error.domain)(\(error.code)): \(error.localizedDescription)"
            }
            succeeded = error == nil
            group.leave()
        }

        if wired {
            let setTransportSel = Selector(("setTransport:"))
            let connectSel = Selector(("connectToDevice:withConfig:completion:"))
            guard let config = resolveConfig(for: device),
                  config.responds(to: setTransportSel),
                  manager.responds(to: connectSel) else {
                return SidecarActionResult(ok: false, transport: .wired, errorDescription: "Sidecar 有线配置接口不可用")
            }
            let setTransport = unsafeBitCast(
                config.method(for: setTransportSel),
                to: (@convention(c) (NSObject, Selector, Int64) -> Void).self
            )
            setTransport(config, setTransportSel, 2) // 2 = 有线 USB
            let connect = unsafeBitCast(
                manager.method(for: connectSel),
                to: (@convention(c) (NSObject, Selector, NSObject, NSObject, CompletionBlock) -> Void).self
            )
            group.enter()
            connect(manager, connectSel, device, config, completion)
        } else {
            let connectSel = Selector(("connectToDevice:completion:"))
            guard manager.responds(to: connectSel) else {
                return SidecarActionResult(ok: false, transport: .wireless, errorDescription: "Sidecar 无线连接接口不可用")
            }
            let connect = unsafeBitCast(
                manager.method(for: connectSel),
                to: (@convention(c) (NSObject, Selector, NSObject, CompletionBlock) -> Void).self
            )
            group.enter()
            connect(manager, connectSel, device, completion)
        }

        if group.wait(timeout: .now() + timeout) == .success {
            if let errorDesc { Log.write("随航连接返回错误（\(wired ? "有线" : "无线")）：\(errorDesc)") }
            let actualTransport: SidecarTransport = succeeded ? (wired ? (hasActiveWiredInterface() ? .wired : detectActiveTransport()) : detectActiveTransport()) : .unknown
            return SidecarActionResult(ok: succeeded, transport: actualTransport, errorDescription: errorDesc)
        }

        // 超时后系统可能仍在收尾：以 connectedDevices 为准，并短暂等待旧请求结束
        if connected().contains(where: { identifier($0) == identifier(device) }) {
            return SidecarActionResult(ok: true, transport: detectActiveTransport(), errorDescription: nil)
        }
        _ = group.wait(timeout: .now() + min(timeout, 5))
        let nowConnected = connected().contains(where: { identifier($0) == identifier(device) })
        let finalError = errorDesc ?? (nowConnected ? nil : "连接超时（\(Int(timeout)) 秒）")
        if let finalError { Log.write("随航连接超时/失败（\(wired ? "有线" : "无线")）：\(finalError)") }
        return SidecarActionResult(
            ok: nowConnected,
            transport: nowConnected ? detectActiveTransport() : .unknown,
            errorDescription: finalError
        )
    }

    static func disconnect(_ device: NSObject, timeout: TimeInterval = 10) -> SidecarActionResult {
        let sel = Selector(("disconnectFromDevice:completion:"))
        guard let manager, manager.responds(to: sel) else {
            return SidecarActionResult(ok: false, transport: .unknown, errorDescription: "Sidecar 断开接口不可用")
        }
        let group = DispatchGroup()
        var succeeded = false
        var errorDesc: String?
        let completion: CompletionBlock = { error in
            if let error {
                errorDesc = "\(error.domain)(\(error.code)): \(error.localizedDescription)"
            }
            succeeded = error == nil
            group.leave()
        }
        let disconnect = unsafeBitCast(
            manager.method(for: sel),
            to: (@convention(c) (NSObject, Selector, NSObject, CompletionBlock) -> Void).self
        )
        group.enter()
        disconnect(manager, sel, device, completion)
        guard group.wait(timeout: .now() + timeout) == .success else {
            return SidecarActionResult(ok: false, transport: .unknown, errorDescription: "断开随航超时")
        }
        if let errorDesc { Log.write("断开随航返回错误：\(errorDesc)") }
        return SidecarActionResult(ok: succeeded, transport: .unknown, errorDescription: errorDesc)
    }

    /// 优先获取设备已有的 SidecarDisplayConfig（保留侧边栏/触控栏/Apple Pencil 设置），取不到再新建
    private static func resolveConfig(for device: NSObject) -> NSObject? {
        if let manager {
            let configSel = Selector(("configForDevice:"))
            if manager.responds(to: configSel),
               let existing = manager.perform(configSel, with: device)?.takeUnretainedValue() as? NSObject {
                return existing
            }
        }
        guard let configClass = NSClassFromString("SidecarDisplayConfig") as? NSObject.Type else { return nil }
        return configClass.init()
    }

    private static func list(_ selectorName: String) -> [NSObject] {
        let sel = Selector((selectorName))
        guard let manager, manager.responds(to: sel) else { return [] }
        return manager.perform(sel)?.takeUnretainedValue() as? [NSObject] ?? []
    }

    private static func isRealityDevice(_ device: NSObject) -> Bool {
        let sel = Selector(("isRealityDevice"))
        guard device.responds(to: sel),
              let method = class_getInstanceMethod(type(of: device), sel) else {
            return false
        }
        let fn = unsafeBitCast(method_getImplementation(method), to: (@convention(c) (NSObject, Selector) -> ObjCBool).self)
        return fn(device, sel).boolValue
    }
}
