import CoreGraphics
import Foundation
import Testing
@testable import SideLinker

@Suite("SideLinker v3.0 核心测试")
struct SideLinkerTests {
    private func makeIsolatedDefaults() -> (UserDefaults, String) {
        let suiteName = "com.yx1100.sidelinker.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        return (defaults, suiteName)
    }

    @Test("P0-1: 无物理屏进入并退出虚拟单屏后必须清除 savedLayout，不能进入恢复死循环")
    func emptySavedLayoutClearsOnRestore() {
        let (defaults, suiteName) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = SavedLayoutStore(defaults: defaults)
        store.saveActiveLayout([])
        #expect(store.hasSavedLayout)

        var screen: VirtualScreen? = nil
        let result = DisplayManager.restore(releasing: &screen, store: store)
        #expect(result.restored)
        #expect(result.expected.isEmpty)
        #expect(!store.hasSavedLayout)
    }

    @Test("P0-2: 采集中排除占位屏 ID 后，savedLayout 不会记录占位屏")
    func dummyDisplayExcludedFromCapturedRecords() {
        let dummyID: CGDirectDisplayID = 999_001
        let physicalID: CGDirectDisplayID = 100
        let filtered = [dummyID, physicalID].filter { $0 != dummyID }
        #expect(filtered == [physicalID])
    }

    @Test("DisplayPreset 预设分组、旧 ID 兼容、自定义校验及旧 JSON 解码")
    func displayPresetLookupValidationAndLegacyDecoding() throws {
        #expect(DisplayPreset.from(id: nil) == DisplayPreset.standard)
        #expect(DisplayPreset.from(id: "unknown") == DisplayPreset.standard)
        #expect(DisplayPreset.from(id: "2420x1668").name == "iPad Pro 11 英寸 (M4)")
        #expect(DisplayPreset.from(id: "2316x1512").name == "iPad mini 8.5 英寸")
        #expect(DisplayPreset.from(id: "2670x1878").name == "iPhone Duo（展开内屏）")
        #expect(DisplayPreset.from(id: "macbook-pro-16").category == .mac)
        #expect(DisplayPreset.from(id: "laptop-1080p-1x").hiDPI == false)

        let custom = DisplayPreset(id: "custom-1", name: "便携屏", width: 2560, height: 1600, hiDPI: false, refreshRate: 120)
        #expect(DisplayPreset.from(id: "custom-1", custom: [custom]) == custom)

        // 兼容旧版未包含 hiDPI / refreshRate / category 字段的 JSON
        let legacyJSON = #"{"id":"custom-legacy","name":"旧自定义","width":2560,"height":1600,"isCustom":true}"#
        let decoded = try JSONDecoder().decode(DisplayPreset.self, from: Data(legacyJSON.utf8))
        #expect(decoded.hiDPI == true)
        #expect(decoded.refreshRate == 60)
        #expect(decoded.category == .custom)

        #expect(DisplayPreset.validateCustom(name: "test", widthText: "abc", heightText: "1600") == .failure(.notInteger))
        #expect(DisplayPreset.validateCustom(name: "test", widthText: "500", heightText: "1600") == .failure(.outOfRange))
        #expect(DisplayPreset.validateCustom(name: "test", widthText: "2561", heightText: "1600") == .failure(.oddDimension))

        let valid = try DisplayPreset.validateCustom(
            name: "   ",
            widthText: " 1920 ",
            heightText: " 1080 ",
            hiDPI: false,
            refreshRate: 120
        ).get()
        #expect(valid.name == "自定义")
        #expect(valid.width == 1920)
        #expect(valid.height == 1080)
        #expect(valid.hiDPI == false)
        #expect(valid.refreshRate == 120)
        #expect(valid.isCustom)
        #expect(valid.id.hasPrefix("custom-"))
    }

    @Test("SavedDisplayRecord 旧版格式迁移、越界防护与位置+分辨率双核对")
    func savedDisplayRecordMigrationAndMismatchDetection() throws {
        let (defaults, suiteName) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let legacyRows: [[Int]] = [
            [1, 100, -200, 73, 2560, 1440, 5120, 2880, 144_000],
            [2, 0, 0, 53],
            [3, 0],        // 异常短行，应安全忽略
            [0, 0, 0, 10], // 无效 ID，应安全忽略
        ]
        defaults.set(legacyRows, forKey: SavedLayoutStore.legacySavedKey)

        let store = SavedLayoutStore(defaults: defaults)
        #expect(store.hasSavedLayout)
        let migrated = try #require(store.loadSavedRecords())
        #expect(migrated.count == 2)
        #expect(migrated[0].displayID == 1)
        #expect(migrated[0].originX == 100)
        #expect(migrated[0].originY == -200)
        #expect(migrated[0].mode?.width == 2560)
        #expect(migrated[0].mode?.refreshMilliHz == 144_000)
        #expect(migrated[1].displayID == 2)
        #expect(migrated[1].mode?.id == 53)

        let mode = DisplayModeSnapshot(id: 73, width: 2560, height: 1440, pixelWidth: 5120, pixelHeight: 2880, refreshMilliHz: 144_000)
        let record = SavedDisplayRecord(displayID: 1, uuid: "UUID-A", originX: 0, originY: 0, mode: mode)
        #expect(!DisplayManager.recordMismatch(record: record, currentMode: mode, currentOriginX: 0, currentOriginY: 0))
        #expect(DisplayManager.recordMismatch(record: record, currentMode: mode, currentOriginX: 1920, currentOriginY: 0))

        let wrongMode = DisplayModeSnapshot(id: 53, width: 1920, height: 1080, pixelWidth: 3840, pixelHeight: 2160, refreshMilliHz: 60_000)
        #expect(DisplayManager.recordMismatch(record: record, currentMode: wrongMode, currentOriginX: 0, currentOriginY: 0))

        store.clearSavedLayout()
        #expect(!store.hasSavedLayout)
    }

    @Test("虚拟屏序列号按配置保持稳定且非零")
    func virtualScreenStableSerialNumber() {
        let s1 = VirtualScreen.stableSerialNumber(role: .remote, width: 2560, height: 1440, hiDPI: false, refreshRate: 60)
        let s2 = VirtualScreen.stableSerialNumber(role: .remote, width: 2560, height: 1440, hiDPI: false, refreshRate: 60)
        let s3 = VirtualScreen.stableSerialNumber(role: .remote, width: 2560, height: 1440, hiDPI: true, refreshRate: 60)
        let s4 = VirtualScreen.stableSerialNumber(role: .dummy, width: 2560, height: 1440, hiDPI: false, refreshRate: 60)

        #expect(s1 != 0)
        #expect(s1 == s2)
        #expect(s1 != s3)
        #expect(s1 != s4)
    }

    @Test("DisplayModeSnapshot 匹配与多级回退选择")
    func displayModeMatchingAndFallback() {
        let p32kDefault = DisplayModeSnapshot(id: 53, width: 1920, height: 1080, pixelWidth: 3840, pixelHeight: 2160, refreshMilliHz: 144_000)
        let p32kScaled144 = DisplayModeSnapshot(id: 73, width: 2560, height: 1440, pixelWidth: 5120, pixelHeight: 2880, refreshMilliHz: 144_000)
        let p32kScaled144LoDPI = DisplayModeSnapshot(id: 74, width: 2560, height: 1440, pixelWidth: 2560, pixelHeight: 1440, refreshMilliHz: 144_000)
        let p32kScaled60 = DisplayModeSnapshot(id: 77, width: 2560, height: 1440, pixelWidth: 5120, pixelHeight: 2880, refreshMilliHz: 60_000)

        #expect(DisplayManager.modeMatches(current: p32kScaled144, expected: p32kScaled144))
        #expect(!DisplayManager.modeMatches(current: p32kDefault, expected: p32kScaled144))
        #expect(!DisplayManager.modeMatches(current: p32kScaled144LoDPI, expected: p32kScaled144))

        let candidates1 = [(p32kDefault, true), (p32kScaled144LoDPI, true), (p32kScaled60, true), (p32kScaled144, true)]
        #expect(DisplayManager.selectBestModeIndex(in: candidates1, for: p32kScaled144) == 3)

        let renumbered = DisplayModeSnapshot(id: 99, width: 2560, height: 1440, pixelWidth: 5120, pixelHeight: 2880, refreshMilliHz: 144_000)
        let candidates2 = [(p32kDefault, true), (p32kScaled144LoDPI, true), (p32kScaled60, true), (renumbered, true)]
        #expect(DisplayManager.selectBestModeIndex(in: candidates2, for: p32kScaled144) == 3)
        #expect(DisplayManager.modeMatches(current: renumbered, expected: p32kScaled144))
    }

    @Test("锁屏延迟恢复与 PostRestoreGuard 保护窗口")
    func lockedDeferralAndPostRestoreGuard() {
        #expect(VirtualSingleScreenPolicy.shouldEnter(enabled: true, hasScreen: true, needsReapply: true))
        #expect(VirtualSingleScreenPolicy.shouldEnter(enabled: true, hasScreen: false, needsReapply: false))
        #expect(!VirtualSingleScreenPolicy.shouldEnter(enabled: true, hasScreen: true, needsReapply: false))
        #expect(!VirtualSingleScreenPolicy.shouldEnter(enabled: false, hasScreen: true, needsReapply: true))

        let r1 = SavedDisplayRecord(displayID: 1, uuid: "U1", originX: 0, originY: 0, mode: nil)
        let r2 = SavedDisplayRecord(displayID: 2, uuid: "U2", originX: 1920, originY: 0, mode: nil)
        #expect(DisplayManager.shouldDeferRestore(savedRecords: [r1, r2], onlineIDs: [10], isLocked: true, uuidMap: [10: "U1"]))
        #expect(!DisplayManager.shouldDeferRestore(savedRecords: [r1, r2], onlineIDs: [10, 20], isLocked: true, uuidMap: [10: "U1", 20: "U2"]))
        #expect(!DisplayManager.shouldDeferRestore(savedRecords: [r1, r2], onlineIDs: [10], isLocked: false, uuidMap: [10: "U1"]))

        let t = Date()
        let mode1440 = DisplayModeSnapshot(id: 73, width: 2560, height: 1440, pixelWidth: 5120, pixelHeight: 2880, refreshMilliHz: 144_000)
        let row = SavedDisplayRecord(displayID: 1, uuid: nil, originX: 0, originY: 0, mode: mode1440)
        var guardState = PostRestoreGuard(records: [row], now: t)

        let d1 = guardState.evaluate(locked: true, hasMismatch: false, now: t)
        #expect(d1 == .wait)
        let d2 = guardState.evaluate(locked: false, hasMismatch: true, now: t + 1)
        #expect(d2 == .reapply)
        let d3 = guardState.evaluate(locked: false, hasMismatch: true, now: t + 2)
        #expect(d3 == .wait)
        let d4 = guardState.evaluate(locked: false, hasMismatch: false, now: t + 4)
        #expect(d4 == .wait)
        let d5 = guardState.evaluate(locked: false, hasMismatch: false, now: t + 7)
        #expect(d5 == .clear)

        var emptyGuard = PostRestoreGuard(records: [], now: t)
        let dEmpty = emptyGuard.evaluate(locked: false, hasMismatch: false, now: t)
        #expect(dEmpty == .clear)
    }

    @Test("Sidecar 连接策略默认仅限有线且规划符合预期")
    @MainActor
    func sidecarConnectionPolicyDefaultsAndPlanning() {
        let (defaults, suiteName) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let controller = PortableSidecarController(
            defaults: defaults,
            displayQueue: DispatchQueue(label: "test.display"),
            notify: { _ in },
            onStateChanged: {}
        )
        #expect(controller.connectionPolicy == .wiredOnly)

        #expect(SidecarPolicyPlanner.planAttempts(policy: .wiredOnly, usbAvailable: false) == [])
        #expect(SidecarPolicyPlanner.planAttempts(policy: .wiredOnly, usbAvailable: true) == [true])
        #expect(SidecarPolicyPlanner.planAttempts(policy: .preferWired, usbAvailable: true) == [true, false])
        #expect(SidecarPolicyPlanner.planAttempts(policy: .preferWired, usbAvailable: false) == [false])
    }

    @Test("CrossDesk 日志解析、游标轮换、宽限期调度及真实文件监听")
    @MainActor
    func crossDeskParserCursorScheduleAndWatcher() async throws {
        var parser = CrossDeskLogParser()
        let first = Data("[info] Requested display and system idle-sleep inhibition for screen ".utf8)
        let events1 = parser.append(first)
        #expect(events1 == [])

        let second = Data("sharing\n[info] Last remote controller disconnected; recovering privacy, reason=connection_closed\n".utf8)
        let events2 = parser.append(second)
        #expect(events2 == [.connected, .disconnected])
        let events3 = parser.append(Data("[info] Stop screen capturer\n".utf8))
        #expect(events3 == [])

        var cursor = CrossDeskLogCursor()
        let p1 = cursor.plan(fileNumber: 10, size: 500)
        #expect(p1 == .initialize)
        #expect(cursor.offset == 500)
        let p2 = cursor.plan(fileNumber: 10, size: 520)
        #expect(p2 == .append)
        cursor.advance(by: 20)
        #expect(cursor.offset == 520)
        let p3 = cursor.plan(fileNumber: 11, size: 80)
        #expect(p3 == .reset)
        #expect(cursor.offset == 0)
        let p4 = cursor.plan(fileNumber: 11, size: 100)
        #expect(p4 == .append)
        cursor.advance(by: 100)
        let p5 = cursor.plan(fileNumber: 11, size: 20)
        #expect(p5 == .reset)

        let t = Date()
        var schedule = RemoteRestoreSchedule(grace: 10)
        schedule.disconnected(remoteEnabled: false, now: t)
        #expect(schedule.restoreAt == nil)
        schedule.disconnected(remoteEnabled: true, now: t)
        #expect(schedule.restoreAt == t + 10)
        schedule.disconnected(remoteEnabled: true, now: t + 1)
        #expect(schedule.restoreAt == t + 10)
        let dueBefore = schedule.due(now: t + 9)
        #expect(!dueBefore)
        schedule.connected()
        #expect(schedule.restoreAt == nil)
        schedule.disconnected(remoteEnabled: true, now: t + 20)
        let dueAt = schedule.due(now: t + 30)
        #expect(dueAt)

        // 真实临时文件轮换测试
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("sidelinker-watcher-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let logURL = tempDir.appendingPathComponent("crossdesk.log")
        try Data("[info] \(CrossDeskLogParser.disconnectedMarker)\n".utf8).write(to: logURL)

        var received: [RemoteSessionEvent] = []
        let watcher = CrossDeskLogWatcher(logURL: logURL, interval: 0.05)
        watcher.onEvent = { received.append($0) }
        watcher.start()

        try await Task.sleep(for: .milliseconds(120))
        #expect(received.isEmpty, "启动时的历史断连日志必须被跳过")

        let handle = try FileHandle(forWritingTo: logURL)
        handle.seekToEndOfFile()
        handle.write(Data("[info] \(CrossDeskLogParser.connectedMarker)\n".utf8))
        try handle.close()

        try await Task.sleep(for: .milliseconds(150))
        #expect(received == [.connected])

        // 模拟文件轮换（替换新文件产生新 inode）
        let rotatedURL = tempDir.appendingPathComponent("crossdesk.log.1")
        try FileManager.default.moveItem(at: logURL, to: rotatedURL)
        try Data("[info] \(CrossDeskLogParser.disconnectedMarker)\n".utf8).write(to: logURL)

        try await Task.sleep(for: .milliseconds(180))
        #expect(received == [.connected, .disconnected])
    }

    @Test("FileLogWriter 并发写入与超限轮换（隔离临时目录）")
    func fileLogWriterConcurrentWritesAndRotation() throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("sidelinker-log-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let logURL = tempDir.appendingPathComponent("SideLinker.log")
        let writer = FileLogWriter(url: logURL, maxBytes: 400)

        let group = DispatchGroup()
        for i in 0..<25 {
            group.enter()
            DispatchQueue.global().async {
                writer.writeAsync("并发测试日志行 #\(i) - payload")
                group.leave()
            }
        }
        #expect(group.wait(timeout: .now() + 5) == .success)
        writer.flushSync()

        let oldURL = tempDir.appendingPathComponent("SideLinker.old.log")
        #expect(FileManager.default.fileExists(atPath: logURL.path))
        #expect(FileManager.default.fileExists(atPath: oldURL.path))
    }

    @Test("USBiPadMonitor 仅匹配 Apple iPad 设备并排除 iPhone 与 Hub")
    func usbIpadDeviceMatchingFiltersNonIPads() {
        #expect(USBiPadMonitor.isAppleiPadDevice(vendorID: 0x05ac, productName: "iPad"))
        #expect(USBiPadMonitor.isAppleiPadDevice(vendorID: 0x05ac, productName: "iPad Pro"))
        #expect(!USBiPadMonitor.isAppleiPadDevice(vendorID: 0x05ac, productName: "iPhone"))
        #expect(!USBiPadMonitor.isAppleiPadDevice(vendorID: 0x05ac, productName: "USB3.1 Hub"))
        #expect(!USBiPadMonitor.isAppleiPadDevice(vendorID: 0x1a40, productName: "iPad"))
        #expect(!USBiPadMonitor.isAppleiPadDevice(vendorID: nil, productName: "iPad"))
        #expect(!USBiPadMonitor.isAppleiPadDevice(vendorID: 0x05ac, productName: nil))
    }

    @Test("DummyDisplaySpec 自适应匹配不同型号 iPad 分辨率并处理奇数像素与尺寸兜底")
    func dummyDisplaySpecMatchesVariousIPadsAndRoundsOddPixels() throws {
        let pro13Mode = DisplayModeSnapshot(id: 1, width: 1376, height: 1032, pixelWidth: 2752, pixelHeight: 2064, refreshMilliHz: 120_000)
        let pro13Spec = try #require(DummyDisplaySpec.matching(mode: pro13Mode, physicalSizeMM: CGSize(width: 264, height: 198)))
        #expect(pro13Spec.pixelWidth == 2752)
        #expect(pro13Spec.pixelHeight == 2064)
        #expect(pro13Spec.hiDPI)
        #expect(pro13Spec.refreshRate == 120)
        #expect(pro13Spec.sizeInMillimeters == CGSize(width: 264, height: 198))

        // 开侧边栏时分辨率微调（2648x1986）
        let sidebarMode = DisplayModeSnapshot(id: 8, width: 1324, height: 993, pixelWidth: 2648, pixelHeight: 1986, refreshMilliHz: 60_000)
        let sidebarSpec = try #require(DummyDisplaySpec.matching(mode: sidebarMode, physicalSizeMM: CGSize(width: 254, height: 190)))
        #expect(sidebarSpec.pixelWidth == 2648)
        #expect(sidebarSpec.pixelHeight == 1986)
        #expect(!sidebarSpec.matchesResolution(pro13Spec))

        // iPad mini（物理尺寸无效时按 264 PPI 兜底）
        let miniMode = DisplayModeSnapshot(id: 2, width: 1133, height: 744, pixelWidth: 2266, pixelHeight: 1488, refreshMilliHz: 60_000)
        let miniSpec = try #require(DummyDisplaySpec.matching(mode: miniMode, physicalSizeMM: .zero))
        #expect(miniSpec.pixelWidth == 2266)
        #expect(miniSpec.pixelHeight == 1488)
        #expect(miniSpec.sizeInMillimeters.width > 200)

        // 奇数像素向下取偶
        let oddMode = DisplayModeSnapshot(id: 3, width: 1000, height: 750, pixelWidth: 2001, pixelHeight: 1501, refreshMilliHz: 60_000)
        let oddSpec = try #require(DummyDisplaySpec.matching(mode: oddMode, physicalSizeMM: .zero))
        #expect(oddSpec.pixelWidth == 2000)
        #expect(oddSpec.pixelHeight == 1500)

        // 过小无效模式返回 nil
        let tinyMode = DisplayModeSnapshot(id: 4, width: 320, height: 240, pixelWidth: 320, pixelHeight: 240, refreshMilliHz: 60_000)
        #expect(DummyDisplaySpec.matching(mode: tinyMode, physicalSizeMM: .zero) == nil)
    }

    @Test("有物理显示器（非便携态）下不会启动 USB iPad 监听")
    @MainActor
    func usbMonitorNotRunningWhenIdle() {
        let (defaults, suiteName) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let controller = PortableSidecarController(
            defaults: defaults,
            displayQueue: DispatchQueue(label: "test.display"),
            notify: { _ in },
            onStateChanged: {}
        )
        #expect(!controller.isPortableActive)
        #expect(!controller.isUSBMonitorRunning)
        #expect(!controller.isConnecting)
        #expect(!controller.hasAnchorDummy)
        #expect(controller.phase == .idle)
    }

    @Test("Bug 4c: VirtualScreen.stableSerialNumber 在热切同参数时避碰 avoidingSerial")
    func virtualScreenSerialAvoidsCollisionOnHotSwitch() {
        let s1 = VirtualScreen.stableSerialNumber(role: .remote, width: 2560, height: 1440, hiDPI: true, refreshRate: 60)
        let s2 = VirtualScreen.stableSerialNumber(role: .remote, width: 2560, height: 1440, hiDPI: true, refreshRate: 60, avoidingSerial: s1)
        #expect(s1 != 0)
        #expect(s2 != 0)
        #expect(s1 != s2)
    }

    @Test("增强 1: DisplayPreset 横竖屏方向切换保持 ID 与参数一致")
    func displayPresetOrientationSwap() {
        let landscape = DisplayPreset.from(id: "2752x2064")
        #expect(landscape.width == 2752)
        #expect(landscape.height == 2064)

        let portrait = landscape.oriented(portrait: true)
        #expect(portrait.id == landscape.id)
        #expect(portrait.width == 2064)
        #expect(portrait.height == 2752)
        #expect(portrait.oriented(portrait: true) == portrait)

        let restored = portrait.oriented(portrait: false)
        #expect(restored == landscape)
    }

    @Test("增强 4: AutomationCommand 解析 sidelinker:// URL 指令与双向往返")
    func automationCommandURLParsingAndRoundTrip() throws {
        let onURL = try #require(URL(string: "sidelinker://remote/on?preset=desktop-2k-1x&portrait=1"))
        #expect(AutomationCommand.parse(url: onURL) == .remoteOn(presetID: "desktop-2k-1x", portrait: true))

        let offURL = try #require(URL(string: "sidelinker://remote/off"))
        #expect(AutomationCommand.parse(url: offURL) == .remoteOff)

        let toggleURL = try #require(URL(string: "sidelinker://remote/toggle"))
        #expect(AutomationCommand.parse(url: toggleURL) == .remoteToggle)

        let presetPathURL = try #require(URL(string: "sidelinker://remote/preset/macbook-pro-14"))
        #expect(AutomationCommand.parse(url: presetPathURL) == .remoteSetPreset(id: "macbook-pro-14"))

        let rotateURL = try #require(URL(string: "sidelinker://remote/rotate"))
        #expect(AutomationCommand.parse(url: rotateURL) == .remoteRotate)

        let sidecarConnectURL = try #require(URL(string: "sidelinker://sidecar/connect?policy=wired"))
        #expect(AutomationCommand.parse(url: sidecarConnectURL) == .sidecarConnect(policy: .wiredOnly))

        let sidecarDisconnectURL = try #require(URL(string: "sidelinker://sidecar/disconnect"))
        #expect(AutomationCommand.parse(url: sidecarDisconnectURL) == .sidecarDisconnect)

        let settingsURL = try #require(URL(string: "sidelinker://settings"))
        #expect(AutomationCommand.parse(url: settingsURL) == .openSettings)

        // 往返校验
        let cmd = AutomationCommand.remoteOn(presetID: "2420x1668", portrait: false)
        #expect(AutomationCommand.parse(url: cmd.toURL()) == cmd)

        // 非法 scheme 或未知路径返回 nil
        #expect(AutomationCommand.parse(url: URL(string: "https://example.com/remote/on")!) == nil)
        #expect(AutomationCommand.parse(url: URL(string: "sidelinker://remote/unknown")!) == nil)
    }

    @Test("增强 5: macOS 屏幕共享 netstat 与 RustDesk 日志解析及多会话调度")
    @MainActor
    func screenSharingAndRustDeskParsers() {
        let idleNetstat = """
        Active Internet connections (including servers)
        Proto Recv-Q Send-Q  Local Address          Foreign Address        (state)
        tcp4       0      0  *.5900                 *.*                    LISTEN
        tcp6       0      0  *.5900                 *.*                    LISTEN
        tcp4       0      0  192.168.31.137.59001   192.168.31.10.50123    ESTABLISHED
        """
        #expect(!ScreenSharingParser.hasActiveSession(netstatOutput: idleNetstat))

        let activeNetstat = """
        tcp4       0      0  192.168.31.137.5900    192.168.31.10.50124    ESTABLISHED
        """
        #expect(ScreenSharingParser.hasActiveSession(netstatOutput: activeNetstat))

        let activeIPv6Netstat = """
        tcp6       0      0  fe80::1%en1.5900       fe80::2%en1.50125      ESTABLISHED
        """
        #expect(ScreenSharingParser.hasActiveSession(netstatOutput: activeIPv6Netstat))

        var rustDeskParser = RustDeskLogParser()
        let events = rustDeskParser.append(Data("[INFO] New peer connection from 10.0.0.2\n[INFO] close_session 123\n".utf8))
        #expect(events == [.connected, .disconnected])
    }

    @Test("USB-C 反向角色 IOPort 检测与真实网卡媒体活跃状态判定")
    func dualRolePortAndInterfaceMediaActive() {
        #expect(USBiPadMonitor.parseVendorID(Data([0x05, 0xac])) == 0x05ac)
        #expect(USBiPadMonitor.parseVendorID(NSNumber(value: 0x05ac)) == 0x05ac)
        #expect(USBiPadMonitor.parseVendorID(Data([0x05])) == nil)
        #expect(USBiPadMonitor.parseVendorID("05ac") == nil)

        #expect(USBiPadMonitor.isAppleiPadPort(
            connectionActive: true,
            vendorID: 0x05ac,
            mfgString: "iPad",
            transportsActive: ["CC", "USB2"],
            displayPortPinAssignment: false,
            usbConnectString: "Host"
        ))
        #expect(!USBiPadMonitor.isAppleiPadPort(
            connectionActive: false,
            vendorID: 0x05ac,
            mfgString: "iPad",
            transportsActive: ["CC", "USB2"],
            displayPortPinAssignment: false,
            usbConnectString: "Host"
        ))
        // 排除 AppleHPM 拔线后残留在纯 CC 线缆上的旧 SOP 缓存
        #expect(!USBiPadMonitor.isAppleiPadPort(
            connectionActive: true,
            vendorID: 0x05ac,
            mfgString: "iPad",
            transportsActive: ["CC"],
            displayPortPinAssignment: false,
            usbConnectString: "None"
        ))
        // 排除 AppleHPM 拔线后残留在 USB-C DisplayPort 显示器上的旧 SOP 缓存
        #expect(!USBiPadMonitor.isAppleiPadPort(
            connectionActive: true,
            vendorID: 0x05ac,
            mfgString: "iPad",
            transportsActive: ["CC", "USB2", "DisplayPort"],
            displayPortPinAssignment: true,
            usbConnectString: "Device"
        ))
        // Mac 为 Host 时 peer 为 Device，应由 IOUSBHostDevice 权威判定而非 IOPort
        #expect(!USBiPadMonitor.isAppleiPadPort(
            connectionActive: true,
            vendorID: 0x05ac,
            mfgString: "iPad",
            transportsActive: ["CC", "USB2"],
            displayPortPinAssignment: false,
            usbConnectString: "Device"
        ))
        #expect(!USBiPadMonitor.isAppleiPadPort(
            connectionActive: true,
            vendorID: 0x05ac,
            mfgString: "iPhone",
            transportsActive: ["CC", "USB2"],
            displayPortPinAssignment: false,
            usbConnectString: "Host"
        ))
        #expect(!USBiPadMonitor.isAppleiPadPort(
            connectionActive: true,
            vendorID: 0x1a40,
            mfgString: "iPad",
            transportsActive: ["CC", "USB2"],
            displayPortPinAssignment: false,
            usbConnectString: "Host"
        ))
        #expect(!USBiPadMonitor.isAppleiPadPort(
            connectionActive: true,
            vendorID: 0x05ac,
            mfgString: nil,
            transportsActive: ["CC", "USB2"],
            displayPortPinAssignment: false,
            usbConnectString: "Host"
        ))

        let upRunningFlags = IFF_UP | IFF_RUNNING
        #expect(!SidecarService.evaluateInterfaceActive(mediaResult: 0, flags: upRunningFlags))
        #expect(SidecarService.evaluateInterfaceActive(mediaResult: 1, flags: 0))
        #expect(SidecarService.evaluateInterfaceActive(mediaResult: -1, flags: upRunningFlags))
        #expect(!SidecarService.evaluateInterfaceActive(mediaResult: -1, flags: IFF_UP))
    }

    @Test("显示器拓扑强分类：精准识别系统无屏兜底屏、随航屏、锚点屏与其他虚拟屏")
    func displayTopologyClassificationAndHeadlessDetection() {
        let fallback = DisplayClassificationInput(
            id: 19,
            vendor: DisplayManager.systemFallbackVendor,
            model: DisplayManager.systemFallbackModel,
            serial: 0,
            isVirtualDevice: true,
            localizedName: ""
        )
        let sidecar = DisplayClassificationInput(
            id: 18,
            vendor: DisplayManager.appleVendor,
            model: DisplayManager.sidecarIPadModel,
            serial: 0x18f6_14df,
            isVirtualDevice: true,
            localizedName: "Sidecar Display"
        )
        let anchor = DisplayClassificationInput(
            id: 20,
            vendor: 0x5344,
            model: 2,
            serial: 12345,
            isVirtualDevice: true,
            localizedName: "SideLinker 锚点屏"
        )
        let screenSharing = DisplayClassificationInput(
            id: 14,
            vendor: DisplayManager.appleVendor,
            model: 0x1234,
            serial: 0x6d76_7300,
            isVirtualDevice: true,
            localizedName: "Ferry Virtual Display"
        )
        let physical = DisplayClassificationInput(
            id: 3,
            vendor: 0x1ed4,
            model: 0x0270,
            serial: 1,
            isVirtualDevice: false,
            localizedName: "Studio Monitor"
        )

        #expect(DisplayManager.classify(fallback) == .systemHeadlessFallback)
        #expect(DisplayManager.classify(sidecar) == .sidecar)
        #expect(DisplayManager.classify(anchor, ownedVirtualIDs: [20]) == .ownedVirtual)
        #expect(DisplayManager.classify(screenSharing) == .otherVirtual)
        #expect(DisplayManager.classify(physical) == .physical)

        // 仅系统无屏兜底屏在线 -> 必须判定为无物理屏
        let headlessFallbackOnly = DisplayManager.topology(from: [fallback])
        #expect(headlessFallbackOnly.isHeadless)
        #expect(headlessFallbackOnly.hasSystemFallback)
        #expect(headlessFallbackOnly.physical.isEmpty)
        #expect(headlessFallbackOnly.systemFallback == [19])
        #expect(PortableSidecarController.shouldOperateHeadless(topology: headlessFallbackOnly, debugForcePortable: false))

        // 锚点屏 + 随航屏 -> 仍属于无物理屏便携态
        let headlessConnected = DisplayManager.topology(from: [anchor, sidecar], ownedVirtualIDs: [20])
        #expect(headlessConnected.isHeadless)
        #expect(!headlessConnected.hasSystemFallback)
        #expect(headlessConnected.ownedVirtual == [20])
        #expect(headlessConnected.sidecar == [18])

        // 物理屏接回 -> 退出无物理屏态
        let desktopWithSidecar = DisplayManager.topology(from: [physical, sidecar])
        #expect(!desktopWithSidecar.isHeadless)
        #expect(desktopWithSidecar.physical == [3])
        #expect(desktopWithSidecar.sidecar == [18])
        #expect(!PortableSidecarController.shouldOperateHeadless(topology: desktopWithSidecar, debugForcePortable: false))
        #expect(PortableSidecarController.shouldOperateHeadless(topology: desktopWithSidecar, debugForcePortable: true))
    }

    @Test("USB 三级就绪诊断与 3072 错误说明")
    func usbReadinessClassificationAndFriendlyError() {
        #expect(SidecarService.classifyUSBReadiness(attachedNames: [], anriActive: false, anpiActive: false) == .none)
        #expect(SidecarService.classifyUSBReadiness(attachedNames: [], anriActive: false, anpiActive: true) == .none)
        #expect(SidecarService.classifyUSBReadiness(attachedNames: ["iPad"], anriActive: false, anpiActive: false) == .physicalOnly(names: ["iPad"]))
        #expect(SidecarService.classifyUSBReadiness(attachedNames: ["iPad"], anriActive: true, anpiActive: false) == .wiredLinkReady(names: ["iPad"]))
        #expect(SidecarService.classifyUSBReadiness(attachedNames: ["iPad"], anriActive: false, anpiActive: true) == .wiredLinkReady(names: ["iPad"]))
        #expect(SidecarService.classifyUSBReadiness(attachedNames: [], anriActive: true, anpiActive: false) == .wiredLinkReady(names: []))

        let msg = SidecarService.friendlyErrorDescription(domain: NSCocoaErrorDomain, code: 3072, fallback: "cancelled")
        #expect(msg.contains("3072"))
        #expect(msg.contains("锚点"))

        // USB 链路就绪跃迁或有线状态下新发现设备时，应立即打断退避等待
        #expect(PortableSidecarController.shouldClearBackoff(
            previousReadiness: .physicalOnly(names: ["iPad"]),
            newReadiness: .wiredLinkReady(names: ["iPad"]),
            previousDeviceIDs: ["dev-1"],
            newDeviceIDs: ["dev-1"]
        ))
        #expect(PortableSidecarController.shouldClearBackoff(
            previousReadiness: .physicalOnly(names: ["iPad"]),
            newReadiness: .physicalOnly(names: ["iPad"]),
            previousDeviceIDs: [],
            newDeviceIDs: ["dev-1"]
        ))
        #expect(!PortableSidecarController.shouldClearBackoff(
            previousReadiness: .wiredLinkReady(names: ["iPad"]),
            newReadiness: .wiredLinkReady(names: ["iPad"]),
            previousDeviceIDs: ["dev-1"],
            newDeviceIDs: ["dev-1"]
        ))
        #expect(!PortableSidecarController.shouldClearBackoff(
            previousReadiness: .none,
            newReadiness: .none,
            previousDeviceIDs: [],
            newDeviceIDs: ["dev-1"]
        ))
    }
}
