import Foundation
import IOKit

/// 仅在无物理显示器（便携模式）期间启用的 USB iPad 接入监听，避免有物理屏时常驻后台监测
final class USBiPadMonitor {
    private let queue = DispatchQueue(label: "sidelinker.usb-ipad-monitor")
    private let onNewiPadAttached: @MainActor (String) -> Void
    private var notifyPort: IONotificationPortRef?
    private var addedIterator: io_iterator_t = 0
    private var portNotifications: [io_object_t] = []
    private var activePortIDs: Set<UInt64> = []
    private(set) var isRunning = false

    init(onNewiPadAttached: @escaping @MainActor (String) -> Void) {
        self.onNewiPadAttached = onNewiPadAttached
    }

    deinit {
        stop()
    }

    /// 仅匹配 Apple 官方设备（Vendor 0x05ac）且产品名包含 iPad，过滤 iPhone / Hub / 其他外设
    static func isAppleiPadDevice(vendorID: Int?, productName: String?) -> Bool {
        guard vendorID == 0x05ac, let productName else { return false }
        return productName.localizedCaseInsensitiveContains("iPad")
    }

    /// 解析 IORegistry 中的 Vendor ID：兼容 NSNumber 与 IOPort 两字节大端 Data（如 <05ac>）
    static func parseVendorID(_ raw: Any?) -> Int? {
        if let number = raw as? NSNumber {
            return number.intValue
        }
        if let data = raw as? Data, data.count == 2 {
            return (Int(data[0]) << 8) | Int(data[1])
        }
        return nil
    }

    /// 判断 USB-C 端口（IOPort）当前是否处于「iPad 为 Host、Mac 为 Device」的反向角色连接；
    /// 排除 AppleHPM 在拔掉 iPad 后残留在 DisplayPort 显示器或纯 CC 线缆上的旧 SOPVID/SOPMfgString 缓存
    static func isAppleiPadPort(
        connectionActive: Bool?,
        vendorID: Int?,
        mfgString: String?,
        transportsActive: [String]?,
        displayPortPinAssignment: Bool?,
        usbConnectString: String?
    ) -> Bool {
        guard connectionActive == true else { return false }
        guard isAppleiPadDevice(vendorID: vendorID, productName: mfgString) else { return false }
        if displayPortPinAssignment == true { return false }
        guard let transports = transportsActive,
              !transports.contains(where: { $0.localizedCaseInsensitiveContains("DisplayPort") }),
              transports.contains(where: { $0 == "USB2" || $0 == "USB3" }) else {
            return false
        }
        guard usbConnectString?.caseInsensitiveCompare("Host") == .orderedSame else {
            return false
        }
        return true
    }

    private static func property(_ key: String, from service: io_registry_entry_t) -> Any? {
        IORegistryEntryCreateCFProperty(service, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
    }

    static func readAppleiPadProductName(from service: io_service_t) -> String? {
        let vendor = (property("idVendor", from: service) as? NSNumber)?.intValue
        let product = (property("USB Product Name", from: service) as? String)
            ?? (property("kUSBProductString", from: service) as? String)
        return isAppleiPadDevice(vendorID: vendor, productName: product) ? product : nil
    }

    static func readAppleiPadFromIOPort(_ service: io_service_t) -> String? {
        let active = (property("ConnectionActive", from: service) as? NSNumber)?.boolValue
        let vendor = parseVendorID(property("SOPVID", from: service))
        let mfg = property("SOPMfgString", from: service) as? String
        let transports = property("TransportsActive", from: service) as? [String]
        let displayPort = (property("DisplayPortPinAssignment", from: service) as? NSNumber)?.boolValue
        let usbConnect = property("IOAccessoryUSBConnectString", from: service) as? String
        let matched = isAppleiPadPort(
            connectionActive: active,
            vendorID: vendor,
            mfgString: mfg,
            transportsActive: transports,
            displayPortPinAssignment: displayPort,
            usbConnectString: usbConnect
        )
        return matched ? mfg : nil
    }

    private static func collectMatchingNames(className: String, reader: (io_service_t) -> String?) -> [String] {
        guard let matching = IOServiceMatching(className) else { return [] }
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iterator) == KERN_SUCCESS else {
            return []
        }
        defer { IOObjectRelease(iterator) }
        var names: [String] = []
        while case let service = IOIteratorNext(iterator), service != 0 {
            defer { IOObjectRelease(service) }
            if let name = reader(service) {
                names.append(name)
            }
        }
        return names
    }

    /// 扫描当前所有通过 USB 接入的 Apple iPad（同时兼容 Mac 为 Host 的 IOUSBHostDevice 与 Mac 为 Device 的 IOPort）
    static func attachediPadNames() -> [String] {
        let hostNames = collectMatchingNames(className: "IOUSBHostDevice", reader: readAppleiPadProductName(from:))
        let portNames = collectMatchingNames(className: "IOPort", reader: readAppleiPadFromIOPort(_:))
        var result: [String] = []
        var seen: Set<String> = []
        for name in hostNames + portNames where seen.insert(name).inserted {
            result.append(name)
        }
        return result
    }

    func start() {
        guard !isRunning else { return }
        guard let matching = IOServiceMatching("IOUSBHostDevice"),
              let port = IONotificationPortCreate(kIOMainPortDefault) else {
            Log.write("创建 USB iPad 监听端口失败")
            return
        }
        IONotificationPortSetDispatchQueue(port, queue)
        var iterator: io_iterator_t = 0
        let status = IOServiceAddMatchingNotification(
            port,
            kIOFirstMatchNotification,
            matching,
            usbIPadAddedCallback,
            Unmanaged.passUnretained(self).toOpaque(),
            &iterator
        )
        guard status == KERN_SUCCESS else {
            IONotificationPortDestroy(port)
            Log.write("注册 USB iPad 接入通知失败：\(status)")
            return
        }

        // 排空当前已连接列表以激活通知，后续仅响应新接入的 iPad 设备
        while case let service = IOIteratorNext(iterator), service != 0 {
            IOObjectRelease(service)
        }
        notifyPort = port
        addedIterator = iterator
        isRunning = true

        // 同步监听 IOPort 兴趣事件：覆盖 USB-C DRD 协商出 Mac 为 Device（仅 IOPort/anpi 活跃）的新接 iPad
        queue.sync {
            registerIOPortInterests(on: port)
        }
        Log.write("已启动无屏 USB iPad 接入监听")
    }

    private func registerIOPortInterests(on port: IONotificationPortRef) {
        guard let matching = IOServiceMatching("IOPort") else { return }
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iterator) == KERN_SUCCESS else {
            return
        }
        defer { IOObjectRelease(iterator) }
        while case let service = IOIteratorNext(iterator), service != 0 {
            defer { IOObjectRelease(service) }
            var entryID: UInt64 = 0
            if IORegistryEntryGetRegistryEntryID(service, &entryID) == KERN_SUCCESS,
               Self.readAppleiPadFromIOPort(service) != nil {
                activePortIDs.insert(entryID)
            }
            var notification: io_object_t = 0
            let kr = IOServiceAddInterestNotification(
                port,
                service,
                kIOGeneralInterest,
                usbPortInterestCallback,
                Unmanaged.passUnretained(self).toOpaque(),
                &notification
            )
            if kr == KERN_SUCCESS, notification != 0 {
                portNotifications.append(notification)
            }
        }
    }

    func stop() {
        guard isRunning || notifyPort != nil || addedIterator != 0 || !portNotifications.isEmpty else { return }
        isRunning = false
        if let port = notifyPort {
            IONotificationPortDestroy(port)
            notifyPort = nil
        }
        if addedIterator != 0 {
            IOObjectRelease(addedIterator)
            addedIterator = 0
        }
        for notification in portNotifications where notification != 0 {
            IOObjectRelease(notification)
        }
        portNotifications.removeAll()
        // 排空队列上已投递的回调，确保释放安全
        queue.sync {
            activePortIDs.removeAll()
        }
        Log.write("已停止 USB iPad 接入监听")
    }

    fileprivate func handleAddedServices(_ iterator: io_iterator_t) {
        var matchedNames: [String] = []
        while case let service = IOIteratorNext(iterator), service != 0 {
            defer { IOObjectRelease(service) }
            if let name = Self.readAppleiPadProductName(from: service) {
                matchedNames.append(name)
            }
        }
        guard isRunning, let firstName = matchedNames.first else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, self.isRunning else { return }
            self.onNewiPadAttached(firstName)
        }
    }

    fileprivate func handlePortInterest(_ service: io_service_t) {
        var entryID: UInt64 = 0
        guard IORegistryEntryGetRegistryEntryID(service, &entryID) == KERN_SUCCESS else { return }
        if let name = Self.readAppleiPadFromIOPort(service) {
            guard activePortIDs.insert(entryID).inserted, isRunning else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.isRunning else { return }
                self.onNewiPadAttached(name)
            }
        } else {
            activePortIDs.remove(entryID)
        }
    }
}

private func usbIPadAddedCallback(refcon: UnsafeMutableRawPointer?, iterator: io_iterator_t) {
    guard let refcon else { return }
    let monitor = Unmanaged<USBiPadMonitor>.fromOpaque(refcon).takeUnretainedValue()
    monitor.handleAddedServices(iterator)
}

private func usbPortInterestCallback(
    refcon: UnsafeMutableRawPointer?,
    service: io_service_t,
    messageType: natural_t,
    messageArgument: UnsafeMutableRawPointer?
) {
    guard let refcon else { return }
    let monitor = Unmanaged<USBiPadMonitor>.fromOpaque(refcon).takeUnretainedValue()
    monitor.handlePortInterest(service)
}
