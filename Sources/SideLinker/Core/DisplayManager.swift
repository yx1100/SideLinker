import AppKit
import ColorSync
import CoreGraphics
import Foundation
import CGPrivate

enum Session {
    /// 锁屏时 macOS 拒绝修改显示器配置（CGCompleteDisplayConfiguration 返回 1014）
    static var isLocked: Bool {
        (CGSessionCopyCurrentDictionary() as? [String: Any])?["CGSSessionScreenIsLocked"] as? Bool ?? false
    }
}

/// 显示模式快照：同时记录 modeID 与几何/像素/刷新率参数，避免重新启用显示器后 modeID 变化导致无法匹配
struct DisplayModeSnapshot: Codable, Equatable, Sendable {
    let id: Int32
    let width: Int
    let height: Int
    let pixelWidth: Int
    let pixelHeight: Int
    let refreshMilliHz: Int

    init(id: Int32, width: Int, height: Int, pixelWidth: Int, pixelHeight: Int, refreshMilliHz: Int) {
        self.id = id
        self.width = width
        self.height = height
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.refreshMilliHz = refreshMilliHz
    }

    init?(mode: CGDisplayMode?) {
        guard let mode else { return nil }
        self.init(
            id: mode.ioDisplayModeID,
            width: mode.width,
            height: mode.height,
            pixelWidth: mode.pixelWidth,
            pixelHeight: mode.pixelHeight,
            refreshMilliHz: Int((mode.refreshRate * 1000).rounded())
        )
    }

    var isHiDPI: Bool { pixelWidth > width || pixelHeight > height }

    var summary: String {
        let hz = refreshMilliHz > 0 ? String(format: "@%.0fHz", Double(refreshMilliHz) / 1000.0) : ""
        return "\(width)x\(height)(px \(pixelWidth)x\(pixelHeight)\(hz), mode \(id))"
    }
}

/// 强类型持久化记录，附带 Display UUID 以抵御跨重启/换口后的 CGDirectDisplayID 变化
struct SavedDisplayRecord: Codable, Equatable, Sendable {
    let displayID: UInt32
    let uuid: String?
    let originX: Int
    let originY: Int
    let mode: DisplayModeSnapshot?

    init(displayID: UInt32, uuid: String?, originX: Int, originY: Int, mode: DisplayModeSnapshot?) {
        self.displayID = displayID
        self.uuid = uuid
        self.originX = originX
        self.originY = originY
        self.mode = mode
    }

    func withDisplayID(_ newID: UInt32) -> SavedDisplayRecord {
        SavedDisplayRecord(displayID: newID, uuid: uuid, originX: originX, originY: originY, mode: mode)
    }

    /// 兼容迁移旧版 [[Int]] 格式：[displayID, x, y, modeID] 或 [displayID, x, y, modeID, w, h, pw, ph, refreshMilliHz]
    init?(legacyRow row: [Int]) {
        guard row.count >= 3, row[0] > 0 else { return nil }
        let id = UInt32(row[0])
        let ox = row[1]
        let oy = row[2]
        let mode: DisplayModeSnapshot?
        if row.count >= 8, row[3] >= 0 {
            let hz = row.count >= 9 ? row[8] : 0
            mode = DisplayModeSnapshot(
                id: Int32(row[3]),
                width: row[4],
                height: row[5],
                pixelWidth: row[6],
                pixelHeight: row[7],
                refreshMilliHz: hz
            )
        } else if row.count > 3, row[3] >= 0 {
            mode = DisplayModeSnapshot(id: Int32(row[3]), width: 0, height: 0, pixelWidth: 0, pixelHeight: 0, refreshMilliHz: 0)
        } else {
            mode = nil
        }
        self.init(displayID: id, uuid: nil, originX: ox, originY: oy, mode: mode)
    }
}

struct SavedLayoutState: Codable, Equatable, Sendable {
    let records: [SavedDisplayRecord]
    let activeSession: Bool
}

/// 持久化布局存储，可注入 UserDefaults 以便单元测试隔离
final class SavedLayoutStore: @unchecked Sendable {
    static let savedKey = "savedLayoutV3"
    static let legacySavedKey = "savedLayout"
    static let pendingKey = "pendingLayoutV3"
    static let legacyPendingKey = "pendingLayout"
    static let pendingDateKey = "pendingLayoutDate"
    static let pendingLifetime: TimeInterval = 24 * 3600

    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    var hasSavedLayout: Bool {
        defaults.data(forKey: Self.savedKey) != nil || defaults.array(forKey: Self.legacySavedKey) != nil
    }

    func saveActiveLayout(_ records: [SavedDisplayRecord]) {
        let state = SavedLayoutState(records: records, activeSession: true)
        if let data = try? JSONEncoder().encode(state) {
            defaults.set(data, forKey: Self.savedKey)
        }
        defaults.removeObject(forKey: Self.legacySavedKey)
        clearPendingLayout()
    }

    func loadSavedRecords() -> [SavedDisplayRecord]? {
        if let data = defaults.data(forKey: Self.savedKey),
           let state = try? JSONDecoder().decode(SavedLayoutState.self, from: data) {
            return state.records
        }
        if let rows = defaults.array(forKey: Self.legacySavedKey) as? [[Int]] {
            return rows.compactMap(SavedDisplayRecord.init(legacyRow:))
        }
        return nil
    }

    func clearSavedLayout() {
        defaults.removeObject(forKey: Self.savedKey)
        defaults.removeObject(forKey: Self.legacySavedKey)
    }

    func savePendingLayout(_ records: [SavedDisplayRecord], now: Date = Date()) {
        if let data = try? JSONEncoder().encode(records) {
            defaults.set(data, forKey: Self.pendingKey)
        }
        defaults.removeObject(forKey: Self.legacyPendingKey)
        defaults.set(now, forKey: Self.pendingDateKey)
    }

    func loadPendingLayout(now: Date = Date()) -> [SavedDisplayRecord]? {
        let savedDate = defaults.object(forKey: Self.pendingDateKey) as? Date ?? .distantPast
        if now.timeIntervalSince(savedDate) > Self.pendingLifetime {
            clearPendingLayout()
            return nil
        }
        if let data = defaults.data(forKey: Self.pendingKey),
           let records = try? JSONDecoder().decode([SavedDisplayRecord].self, from: data) {
            return records
        }
        if let rows = defaults.array(forKey: Self.legacyPendingKey) as? [[Int]] {
            return rows.compactMap(SavedDisplayRecord.init(legacyRow:))
        }
        return nil
    }

    func clearPendingLayout() {
        defaults.removeObject(forKey: Self.pendingKey)
        defaults.removeObject(forKey: Self.legacyPendingKey)
        defaults.removeObject(forKey: Self.pendingDateKey)
    }
}

enum DisplayKind: Equatable, Sendable {
    case physical
    case systemHeadlessFallback
    case sidecar
    case ownedVirtual
    case otherVirtual
}

struct DisplayClassificationInput: Equatable, Sendable {
    let id: CGDirectDisplayID
    let vendor: UInt32
    let model: UInt32
    let serial: UInt32
    let isVirtualDevice: Bool?
    let localizedName: String?
}

struct DisplayTopologySnapshot: Equatable, Sendable {
    let physical: Set<CGDirectDisplayID>
    let systemFallback: Set<CGDirectDisplayID>
    let sidecar: Set<CGDirectDisplayID>
    let ownedVirtual: Set<CGDirectDisplayID>
    let otherVirtual: Set<CGDirectDisplayID>

    var isHeadless: Bool { physical.isEmpty }
    var hasSystemFallback: Bool { !systemFallback.isEmpty }
}

/// 显示器配置。enterSingleScreen、switchVirtualScreen、restore、mirror 会在后台队列轮询等待配置生效
enum DisplayManager {
    static let sharedStore = SavedLayoutStore()

    /// macOS WindowServer 无物理屏时自动生成的兜底虚拟屏标识（ASCII 'unkn' / 'virt'）
    static let systemFallbackVendor: UInt32 = 0x756e_6b6e
    static let systemFallbackModel: UInt32 = 0x7669_7274
    /// Apple Sidecar iPad 虚拟屏标识（ASCII 'aapl' / 'iPad'）
    static let appleVendor: UInt32 = 0x6161_706c
    static let sidecarIPadModel: UInt32 = 0x6950_6164

    private typealias DisplayInfoFn = @convention(c) (CGDirectDisplayID) -> Unmanaged<CFDictionary>?
    private static let displayInfoFn: DisplayInfoFn? = {
        guard let handle = dlopen("/System/Library/Frameworks/CoreDisplay.framework/CoreDisplay", RTLD_LAZY),
              let sym = dlsym(handle, "CoreDisplay_DisplayCreateInfoDictionary") else {
            return nil
        }
        return unsafeBitCast(sym, to: DisplayInfoFn.self)
    }()

    static var hasSavedLayout: Bool { sharedStore.hasSavedLayout }
    static func online() -> [CGDirectDisplayID] { list(CGGetOnlineDisplayList) }
    static func active() -> [CGDirectDisplayID] { list(CGGetActiveDisplayList) }

    static func displayInfoDictionary(of id: CGDirectDisplayID) -> [String: Any]? {
        displayInfoFn?(id)?.takeRetainedValue() as? [String: Any]
    }

    static func classify(
        _ input: DisplayClassificationInput,
        ownedVirtualIDs: Set<CGDirectDisplayID> = []
    ) -> DisplayKind {
        if ownedVirtualIDs.contains(input.id) {
            return .ownedVirtual
        }
        if input.vendor == systemFallbackVendor && input.model == systemFallbackModel && input.serial == 0 {
            return .systemHeadlessFallback
        }
        if (input.vendor == appleVendor && input.model == sidecarIPadModel)
            || (input.localizedName?.localizedCaseInsensitiveContains("Sidecar") == true) {
            return .sidecar
        }
        if input.isVirtualDevice == true {
            return .otherVirtual
        }
        return .physical
    }

    static func topology(
        from inputs: [DisplayClassificationInput],
        ownedVirtualIDs: Set<CGDirectDisplayID> = []
    ) -> DisplayTopologySnapshot {
        var physical: Set<CGDirectDisplayID> = []
        var systemFallback: Set<CGDirectDisplayID> = []
        var sidecar: Set<CGDirectDisplayID> = []
        var ownedVirtual: Set<CGDirectDisplayID> = []
        var otherVirtual: Set<CGDirectDisplayID> = []

        for input in inputs {
            switch classify(input, ownedVirtualIDs: ownedVirtualIDs) {
            case .physical: physical.insert(input.id)
            case .systemHeadlessFallback: systemFallback.insert(input.id)
            case .sidecar: sidecar.insert(input.id)
            case .ownedVirtual: ownedVirtual.insert(input.id)
            case .otherVirtual: otherVirtual.insert(input.id)
            }
        }
        return DisplayTopologySnapshot(
            physical: physical,
            systemFallback: systemFallback,
            sidecar: sidecar,
            ownedVirtual: ownedVirtual,
            otherVirtual: otherVirtual
        )
    }

    static func topology(ownedVirtualIDs: Set<CGDirectDisplayID> = []) -> DisplayTopologySnapshot {
        let inputs = online().map { id -> DisplayClassificationInput in
            let info = displayInfoDictionary(of: id)
            let isVirtual = (info?["kCGDisplayIsVirtualDevice"] as? NSNumber)?.boolValue
            let productNames = info?["DisplayProductName"] as? [String: String]
            let productName = productNames?["en_US"] ?? productNames?.values.first { !$0.isEmpty }
            return DisplayClassificationInput(
                id: id,
                vendor: CGDisplayVendorNumber(id),
                model: CGDisplayModelNumber(id),
                serial: CGDisplaySerialNumber(id),
                isVirtualDevice: isVirtual,
                localizedName: productName
            )
        }
        return topology(from: inputs, ownedVirtualIDs: ownedVirtualIDs)
    }

    @MainActor
    static func sidecarDisplayIDs() -> Set<CGDirectDisplayID> {
        var result = topology().sidecar
        for screen in NSScreen.screens {
            if screen.localizedName.localizedCaseInsensitiveContains("Sidecar"),
               let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber {
                result.insert(CGDirectDisplayID(number.uint32Value))
            }
        }
        return result
    }

    static func displayUUID(of id: CGDirectDisplayID) -> String? {
        guard let uuidRef = CGDisplayCreateUUIDFromDisplayID(id)?.takeRetainedValue() else { return nil }
        return CFUUIDCreateString(nil, uuidRef) as String?
    }

    /// 采集当前物理显示器的位置与模式快照，必须在创建虚拟屏前调用并排除已知虚拟屏
    static func captureRecords(of ids: [CGDirectDisplayID]) -> [SavedDisplayRecord] {
        ids.map { id in
            let origin = CGDisplayBounds(id).origin
            let mode = DisplayModeSnapshot(mode: CGDisplayCopyDisplayMode(id))
            return SavedDisplayRecord(
                displayID: id,
                uuid: displayUUID(of: id),
                originX: Int(origin.x.rounded()),
                originY: Int(origin.y.rounded()),
                mode: mode
            )
        }
    }

    /// 远程单屏：虚拟屏切到目标模式并设为主屏，关闭其余物理显示器；关不掉的改为镜像虚拟屏。返回是否全部关闭。
    static func enterSingleScreen(
        _ screen: VirtualScreen,
        preset: DisplayPreset,
        preCapturedRecords: [SavedDisplayRecord],
        excludingIDs: Set<CGDirectDisplayID> = [],
        store: SavedLayoutStore = sharedStore
    ) -> Bool {
        if !excludingIDs.isEmpty {
            wait(3) { excludingIDs.isDisjoint(with: online()) }
        }
        wait(5) { active().contains(screen.id) }

        // App 崩溃后重新进入时，物理屏可能还关着，保留首次记录的完整布局
        if !store.hasSavedLayout {
            store.saveActiveLayout(preCapturedRecords)
            let desc = preCapturedRecords.map { record in
                let modeText = record.mode?.summary ?? "none"
                return "\(record.displayID): \(modeText) @(\(record.originX),\(record.originY))"
            }.joined(separator: ", ")
            Log.write("已记录原显示布局：\(desc.isEmpty ? "无物理显示器" : desc)")
        }

        configure(label: "设置虚拟屏主屏") { config in
            var status: CGError = .success
            if let mode = preferredMode(of: screen.id, preset: preset) {
                let err = CGConfigureDisplayWithDisplayMode(config, screen.id, mode, nil)
                if err != .success { status = err }
            }
            let originErr = CGConfigureDisplayOrigin(config, screen.id, 0, 0)
            if originErr != .success { status = originErr }
            return status
        }

        let others = online().filter { $0 != screen.id && !excludingIDs.contains($0) }
        for id in others {
            configure(label: "停用显示器 \(id)") { config in
                CGSConfigureDisplayEnabled(config, id, false)
            }
        }
        wait(15) {
            online().filter { !excludingIDs.contains($0) } == [screen.id]
        }

        let remaining = online().filter { $0 != screen.id && !excludingIDs.contains($0) }
        guard !remaining.isEmpty else { return true }
        configure(label: "镜像未停用显示器") { config in
            var status: CGError = .success
            for id in remaining {
                let err = CGConfigureDisplayMirrorOfDisplay(config, id, screen.id)
                if err != .success { status = err }
            }
            return status
        }
        return false
    }

    /// 单屏开启期间热切换虚拟屏尺寸：建新释旧，全程不唤醒物理显示器，也不修改 savedLayout
    static func switchVirtualScreen(
        from oldScreen: inout VirtualScreen?,
        to newScreen: VirtualScreen,
        preset: DisplayPreset
    ) {
        let oldID = oldScreen?.id
        wait(5) { active().contains(newScreen.id) }
        configure(label: "热切虚拟屏参数") { config in
            var status: CGError = .success
            if let mode = preferredMode(of: newScreen.id, preset: preset) {
                let err = CGConfigureDisplayWithDisplayMode(config, newScreen.id, mode, nil)
                if err != .success { status = err }
            }
            let originErr = CGConfigureDisplayOrigin(config, newScreen.id, 0, 0)
            if originErr != .success { status = originErr }
            if let oldID {
                for id in online() where id != newScreen.id && id != oldID && CGDisplayMirrorsDisplay(id) == oldID {
                    let err = CGConfigureDisplayMirrorOfDisplay(config, id, newScreen.id)
                    if err != .success { status = err }
                }
            }
            return status
        }
        if let oldID {
            oldScreen = nil
            wait(5) { !online().contains(oldID) }
        }
    }

    /// 读取已连接 iPad 随航显示器的真实像素模式与物理尺寸，用于占位屏自适应对齐
    static func readDummySpec(for displayID: CGDirectDisplayID) -> DummyDisplaySpec? {
        guard let mode = DisplayModeSnapshot(mode: CGDisplayCopyDisplayMode(displayID)) else { return nil }
        let sizeMM = CGDisplayScreenSize(displayID)
        return DummyDisplaySpec.matching(mode: mode, physicalSizeMM: sizeMM)
    }

    /// 激活自适应占位屏、配置到与 iPad 一致的模式并设为 iPad 镜像，随后释放旧占位屏
    static func activateAndMirrorDummy(
        _ newDummy: VirtualScreen,
        spec: DummyDisplaySpec,
        of masterID: CGDirectDisplayID,
        releasing oldDummy: inout VirtualScreen?
    ) {
        let oldID = oldDummy?.id
        wait(5) { active().contains(newDummy.id) }
        let preset = spec.asPreset()
        // SkyLight 拒绝在同一事务内对同一块副屏同时设置独立分辨率模式与镜像关系（返回 1010），必须分两步提交
        if let mode = preferredMode(of: newDummy.id, preset: preset) {
            let currentMode = CGDisplayCopyDisplayMode(newDummy.id)
            if currentMode?.ioDisplayModeID != mode.ioDisplayModeID {
                configure(label: "设置自适应占位屏模式") { config in
                    CGConfigureDisplayWithDisplayMode(config, newDummy.id, mode, nil)
                }
            }
        }
        configure(label: "镜像自适应占位屏") { config in
            CGConfigureDisplayMirrorOfDisplay(config, newDummy.id, masterID)
        }
        if let oldID {
            oldDummy = nil
            wait(5) { !online().contains(oldID) }
        }
    }

    static func shouldDeferRestore(savedIDs: [CGDirectDisplayID], onlineIDs: [CGDirectDisplayID], isLocked: Bool) -> Bool {
        isLocked && !Set(savedIDs).isSubset(of: onlineIDs)
    }

    /// 锁屏时只要有已保存物理屏未上线，就必须保留虚拟屏和布局记录，解锁后完整重试
    static func shouldDeferRestore(
        savedRecords: [SavedDisplayRecord],
        onlineIDs: [CGDirectDisplayID],
        isLocked: Bool,
        uuidMap: [CGDirectDisplayID: String]? = nil
    ) -> Bool {
        guard isLocked, !savedRecords.isEmpty else { return false }
        let onlineSet = Set(onlineIDs)
        let resolvedAll = savedRecords.allSatisfy { record in
            if let uuid = record.uuid {
                if let map = uuidMap {
                    if let matchedID = map.first(where: { $0.value == uuid })?.key {
                        return onlineSet.contains(matchedID)
                    }
                } else if resolveOnlineID(for: record, onlineIDs: onlineIDs) != nil {
                    return true
                }
            }
            return onlineSet.contains(CGDirectDisplayID(record.displayID))
        }
        return !resolvedAll
    }

    /// 打开被关闭的显示器、取消镜像、恢复原排列，再释放虚拟屏；无论是否存在物理屏都会清除 savedLayout，防止死循环
    static func restore(
        releasing screen: inout VirtualScreen?,
        store: SavedLayoutStore = sharedStore
    ) -> (restored: Bool, expected: [SavedDisplayRecord]) {
        let saved = store.loadSavedRecords() ?? []
        if !saved.isEmpty {
            let currentOnline = Set(online())
            for record in saved where resolveOnlineID(for: record, onlineIDs: Array(currentOnline)) == nil {
                let id = CGDirectDisplayID(record.displayID)
                configure(label: "启用显示器 \(id)") { config in
                    CGSConfigureDisplayEnabled(config, id, true)
                }
            }
            wait(20) {
                let onlineNow = online()
                return saved.allSatisfy { resolveOnlineID(for: $0, onlineIDs: onlineNow) != nil }
            }
            if shouldDeferRestore(savedRecords: saved, onlineIDs: online(), isLocked: Session.isLocked) {
                return (false, [])
            }
            let onlineNow = online()
            let presentIDs = saved.compactMap { resolveOnlineID(for: $0, onlineIDs: onlineNow) }
            let mirrored = presentIDs.filter { CGDisplayMirrorsDisplay($0) != kCGNullDirectDisplay }
            if !mirrored.isEmpty {
                configure(label: "取消镜像") { config in
                    var status: CGError = .success
                    for id in mirrored {
                        let err = CGConfigureDisplayMirrorOfDisplay(config, id, kCGNullDirectDisplay)
                        if err != .success { status = err }
                    }
                    return status
                }
            }
        }

        if let id = screen?.id {
            screen = nil
            wait(5) { !online().contains(id) }
        }

        // 修复 P0-1：无物理屏时释放虚拟屏后必须清理 savedLayout，否则永久进入退出死循环
        guard !saved.isEmpty else {
            store.clearSavedLayout()
            return (true, [])
        }

        let onlineAfterRelease = online()
        var present: [SavedDisplayRecord] = []
        var missing: [SavedDisplayRecord] = []
        for record in saved {
            if let resolvedID = resolveOnlineID(for: record, onlineIDs: onlineAfterRelease) {
                present.append(record.withDisplayID(UInt32(resolvedID)))
            } else {
                missing.append(record)
            }
        }

        let presentIDs = present.map { CGDirectDisplayID($0.displayID) }
        wait(3) { presentIDs.allSatisfy { CGDisplayIsActive($0) != 0 } }
        applyLayout(present)

        if missing.isEmpty {
            store.clearPendingLayout()
        } else {
            store.savePendingLayout(missing)
            Log.write("有显示器未接回，保留布局记录：\(missing.map(\.displayID))")
        }
        store.clearSavedLayout()
        return (true, present)
    }

    static func pendingReady(store: SavedLayoutStore = sharedStore) -> Bool {
        guard let records = store.loadPendingLayout() else { return false }
        let onlineIDs = online()
        return records.contains { resolveOnlineID(for: $0, onlineIDs: onlineIDs) != nil }
    }

    static func restorePending(store: SavedLayoutStore = sharedStore) {
        guard let records = store.loadPendingLayout() else { return }
        let onlineIDs = online()
        var back: [SavedDisplayRecord] = []
        var rest: [SavedDisplayRecord] = []
        for record in records {
            if let resolvedID = resolveOnlineID(for: record, onlineIDs: onlineIDs) {
                back.append(record.withDisplayID(UInt32(resolvedID)))
            } else {
                rest.append(record)
            }
        }
        guard !back.isEmpty else { return }
        applyLayout(back)
        if rest.isEmpty {
            store.clearPendingLayout()
        } else {
            store.savePendingLayout(rest)
        }
        Log.write("已按记录还原重新接入的显示器：\(back.map(\.displayID))")
    }

    static func resolveOnlineID(for record: SavedDisplayRecord, onlineIDs: [CGDirectDisplayID]) -> CGDirectDisplayID? {
        if let targetUUID = record.uuid,
           let matched = onlineIDs.first(where: { displayUUID(of: $0) == targetUUID }) {
            return matched
        }
        let legacyID = CGDirectDisplayID(record.displayID)
        return onlineIDs.contains(legacyID) ? legacyID : nil
    }

    /// 同时核对分辨率模式与窗口排列坐标，防止系统异步恢复时只改对分辨率却打乱主副屏位置
    static func mismatchedRecords(in records: [SavedDisplayRecord]) -> [SavedDisplayRecord] {
        let onlineIDs = online()
        return records.filter { record in
            guard let id = resolveOnlineID(for: record, onlineIDs: onlineIDs) else { return false }
            let currentMode = DisplayModeSnapshot(mode: CGDisplayCopyDisplayMode(id))
            let bounds = CGDisplayBounds(id)
            return recordMismatch(
                record: record,
                currentMode: currentMode,
                currentOriginX: Int(bounds.origin.x.rounded()),
                currentOriginY: Int(bounds.origin.y.rounded())
            )
        }
    }

    static func recordMismatch(
        record: SavedDisplayRecord,
        currentMode: DisplayModeSnapshot?,
        currentOriginX: Int,
        currentOriginY: Int
    ) -> Bool {
        if currentOriginX != record.originX || currentOriginY != record.originY {
            return true
        }
        return !modeMatches(current: currentMode, expected: record.mode)
    }

    static func applyLayout(_ records: [SavedDisplayRecord]) {
        guard !records.isEmpty else { return }
        var remainingMismatch = records
        for attempt in 0..<3 {
            let batchError = configure(label: "批量恢复显示布局") { config in
                var status: CGError = .success
                for record in records {
                    let err = configureRecord(record, on: config)
                    if err != .success { status = err }
                }
                return status
            }
            if batchError != .success {
                for record in records {
                    _ = configure(label: "单屏恢复显示布局 \(record.displayID)") { config in
                        configureRecord(record, on: config)
                    }
                }
            }
            Thread.sleep(forTimeInterval: attempt == 0 ? 2.5 : 3.0)
            remainingMismatch = mismatchedRecords(in: records)
            if remainingMismatch.isEmpty { break }
            let summary = remainingMismatch.map { record -> String in
                let id = CGDirectDisplayID(record.displayID)
                let actual = DisplayModeSnapshot(mode: CGDisplayCopyDisplayMode(id))?.summary ?? "nil"
                let origin = CGDisplayBounds(id).origin
                return "\(id) 期望 \(record.mode?.summary ?? "any")@(\(record.originX),\(record.originY)) 实际 \(actual)@(\(Int(origin.x)),\(Int(origin.y)))"
            }.joined(separator: "; ")
            Log.write("第 \(attempt + 1) 次核对显示布局未对齐：\(summary)")
        }
        if !remainingMismatch.isEmpty {
            Log.write("有显示器的布局未能还原：\(remainingMismatch.map(\.displayID))")
        }
    }

    private static func configureRecord(_ record: SavedDisplayRecord, on config: CGDisplayConfigRef) -> CGError {
        let id = CGDirectDisplayID(record.displayID)
        var status: CGError = .success
        if let expectedMode = record.mode {
            if let mode = resolveMode(of: id, for: expectedMode) {
                let err = CGConfigureDisplayWithDisplayMode(config, id, mode, nil)
                if err != .success { status = err }
            } else {
                Log.write("未找到显示器 \(id) 的目标分辨率模式：\(expectedMode.summary)")
            }
        }
        let originErr = CGConfigureDisplayOrigin(config, id, Int32(record.originX), Int32(record.originY))
        if originErr != .success { status = originErr }
        return status
    }

    static func mirror(_ display: CGDirectDisplayID, of master: CGDirectDisplayID) {
        configure(label: "镜像显示器 \(display)") { config in
            CGConfigureDisplayMirrorOfDisplay(config, display, master)
        }
    }

    static func modeMatches(current: DisplayModeSnapshot?, expected: DisplayModeSnapshot?) -> Bool {
        guard let expected else { return true }
        guard let current else { return false }
        if expected.width > 0, expected.height > 0, expected.pixelWidth > 0, expected.pixelHeight > 0 {
            guard current.width == expected.width,
                  current.height == expected.height,
                  current.pixelWidth == expected.pixelWidth,
                  current.pixelHeight == expected.pixelHeight else {
                return false
            }
            if expected.refreshMilliHz > 0, current.id != expected.id {
                return abs(current.refreshMilliHz - expected.refreshMilliHz) <= 100
            }
            return true
        }
        return current.id == expected.id
    }

    static func selectBestModeIndex(
        in candidates: [(snapshot: DisplayModeSnapshot, usable: Bool)],
        for expected: DisplayModeSnapshot
    ) -> Int? {
        func best(matching predicate: (DisplayModeSnapshot) -> Bool) -> Int? {
            let indices = candidates.indices.filter { predicate(candidates[$0].snapshot) }
            return indices.first { candidates[$0].usable } ?? indices.first
        }

        if expected.width > 0, expected.height > 0, expected.pixelWidth > 0, expected.pixelHeight > 0 {
            // 1. 优先匹配 modeID 且尺寸/像素一致（防止 modeID 复用指向其他分辨率）
            if let idx = best(matching: {
                $0.id == expected.id && $0.width == expected.width && $0.height == expected.height &&
                $0.pixelWidth == expected.pixelWidth && $0.pixelHeight == expected.pixelHeight
            }) {
                return idx
            }
            // 2. modeID 在重新点亮后可能变化，按逻辑尺寸 + 像素尺寸 + 刷新率匹配
            if expected.refreshMilliHz > 0,
               let idx = best(matching: {
                   $0.width == expected.width && $0.height == expected.height &&
                   $0.pixelWidth == expected.pixelWidth && $0.pixelHeight == expected.pixelHeight &&
                   abs($0.refreshMilliHz - expected.refreshMilliHz) <= 100
               }) {
                return idx
            }
            // 3. 退回同逻辑尺寸 + 同像素尺寸，选刷新率最接近的
            let sameGeometry = candidates.indices.filter {
                let s = candidates[$0].snapshot
                return s.width == expected.width && s.height == expected.height &&
                       s.pixelWidth == expected.pixelWidth && s.pixelHeight == expected.pixelHeight
            }
            if !sameGeometry.isEmpty {
                let pool = sameGeometry.filter { candidates[$0].usable }
                let list = pool.isEmpty ? sameGeometry : pool
                return list.min {
                    abs(candidates[$0].snapshot.refreshMilliHz - expected.refreshMilliHz) <
                    abs(candidates[$1].snapshot.refreshMilliHz - expected.refreshMilliHz)
                }
            }
            // 4. 再退回同逻辑尺寸 + HiDPI 属性一致
            if let idx = best(matching: {
                $0.width == expected.width && $0.height == expected.height && $0.isHiDPI == expected.isHiDPI
            }) {
                return idx
            }
        }
        return best(matching: { $0.id == expected.id })
    }

    private static func resolveMode(of id: CGDirectDisplayID, for expected: DisplayModeSnapshot) -> CGDisplayMode? {
        let items: [(mode: CGDisplayMode, snapshot: DisplayModeSnapshot, usable: Bool)] = allModes(of: id).compactMap { mode in
            guard let snap = DisplayModeSnapshot(mode: mode) else { return nil }
            return (mode, snap, mode.isUsableForDesktopGUI())
        }
        guard let index = selectBestModeIndex(in: items.map { ($0.snapshot, $0.usable) }, for: expected) else { return nil }
        return items[index].mode
    }

    static func preferredMode(of id: CGDirectDisplayID, preset: DisplayPreset) -> CGDisplayMode? {
        let modes = allModes(of: id)
        let targetRate = Double(preset.refreshRate)
        if preset.hiDPI {
            let hiDPIModes = modes.filter { $0.pixelWidth == $0.width * 2 && $0.pixelWidth == preset.width && $0.pixelHeight == preset.height }
            if let exact = hiDPIModes.min(by: { abs($0.refreshRate - targetRate) < abs($1.refreshRate - targetRate) }) {
                return exact
            }
            return modes.filter { $0.pixelWidth == $0.width * 2 }.max { $0.pixelWidth < $1.pixelWidth }
        } else {
            let nativeModes = modes.filter { $0.width == preset.width && $0.height == preset.height && $0.pixelWidth == preset.width }
            if let exact = nativeModes.min(by: { abs($0.refreshRate - targetRate) < abs($1.refreshRate - targetRate) }) {
                return exact
            }
            return modes.filter { $0.pixelWidth == $0.width }.max { $0.pixelWidth < $1.pixelWidth }
        }
    }

    private static func allModes(of id: CGDirectDisplayID) -> [CGDisplayMode] {
        let options = [kCGDisplayShowDuplicateLowResolutionModes: kCFBooleanTrue] as CFDictionary
        return CGDisplayCopyAllDisplayModes(id, options) as? [CGDisplayMode] ?? []
    }

    @discardableResult
    private static func configure(label: String, _ body: (CGDisplayConfigRef) -> CGError) -> CGError {
        var config: CGDisplayConfigRef?
        let beginError = CGBeginDisplayConfiguration(&config)
        guard beginError == .success, let config else {
            Log.write("\(label) 开始配置失败：\(beginError.rawValue)")
            return beginError
        }
        let bodyError = body(config)
        if bodyError != .success {
            Log.write("\(label) 配置项返回错误：\(bodyError.rawValue)")
        }
        let error = CGCompleteDisplayConfiguration(config, .forSession) // 只在本次登录有效，注销或重启即还原
        if error != .success {
            Log.write("\(label) 提交显示配置失败：\(error.rawValue)")
            return error
        }
        return bodyError
    }

    private static func list(_ get: (UInt32, UnsafeMutablePointer<CGDirectDisplayID>?, UnsafeMutablePointer<UInt32>?) -> CGError) -> [CGDirectDisplayID] {
        var ids = [CGDirectDisplayID](repeating: 0, count: 16)
        var count: UInt32 = 0
        _ = get(16, &ids, &count)
        return Array(ids.prefix(Int(count)))
    }

    private static func wait(_ seconds: TimeInterval, until done: () -> Bool) {
        let deadline = Date() + seconds
        while !done() && Date() < deadline { Thread.sleep(forTimeInterval: 0.2) }
    }
}

/// 退出单屏后的短时保护：防止系统异步重新枚举时把分辨率或排列位置顶回默认模式
struct PostRestoreGuard {
    let records: [SavedDisplayRecord]
    private let startedAt: Date
    private var reapplyCount = 0

    static let duration: TimeInterval = 6

    enum Decision: Equatable {
        case wait
        case reapply
        case clear
    }

    init(records: [SavedDisplayRecord], now: Date) {
        self.records = records
        self.startedAt = now
    }

    mutating func evaluate(locked: Bool, hasMismatch: Bool, now: Date) -> Decision {
        guard !records.isEmpty else { return .clear }
        if locked { return .wait }
        if hasMismatch && reapplyCount == 0 {
            reapplyCount = 1
            return .reapply
        }
        return now.timeIntervalSince(startedAt) >= Self.duration ? .clear : .wait
    }
}
