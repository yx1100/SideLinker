import Foundation
import IOKit

/// 仅在无物理显示器（便携模式）期间启用的 USB iPad 接入监听，避免有物理屏时常驻后台监测
final class USBiPadMonitor {
    private let queue = DispatchQueue(label: "sidelinker.usb-ipad-monitor")
    private let onNewiPadAttached: @MainActor (String) -> Void
    private var notifyPort: IONotificationPortRef?
    private var addedIterator: io_iterator_t = 0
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

    static func readAppleiPadProductName(from service: io_service_t) -> String? {
        let vendor = (IORegistryEntryCreateCFProperty(service, "idVendor" as CFString, kCFAllocatorDefault, 0)?
            .takeRetainedValue() as? NSNumber)?.intValue
        let product = (IORegistryEntryCreateCFProperty(service, "USB Product Name" as CFString, kCFAllocatorDefault, 0)?
            .takeRetainedValue() as? String)
            ?? (IORegistryEntryCreateCFProperty(service, "kUSBProductString" as CFString, kCFAllocatorDefault, 0)?
                .takeRetainedValue() as? String)
        return isAppleiPadDevice(vendorID: vendor, productName: product) ? product : nil
    }

    static func attachediPadNames() -> [String] {
        guard let matching = IOServiceMatching("IOUSBHostDevice") else { return [] }
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iterator) == KERN_SUCCESS else {
            return []
        }
        defer { IOObjectRelease(iterator) }
        var names: [String] = []
        while case let service = IOIteratorNext(iterator), service != 0 {
            defer { IOObjectRelease(service) }
            if let name = readAppleiPadProductName(from: service) {
                names.append(name)
            }
        }
        return names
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
        Log.write("已启动无屏 USB iPad 接入监听")
    }

    func stop() {
        guard isRunning || notifyPort != nil || addedIterator != 0 else { return }
        isRunning = false
        if let port = notifyPort {
            IONotificationPortDestroy(port)
            notifyPort = nil
        }
        if addedIterator != 0 {
            IOObjectRelease(addedIterator)
            addedIterator = 0
        }
        // 排空队列上已投递的回调，确保释放安全
        queue.sync {}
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
}

private func usbIPadAddedCallback(refcon: UnsafeMutableRawPointer?, iterator: io_iterator_t) {
    guard let refcon else { return }
    let monitor = Unmanaged<USBiPadMonitor>.fromOpaque(refcon).takeUnretainedValue()
    monitor.handleAddedServices(iterator)
}
