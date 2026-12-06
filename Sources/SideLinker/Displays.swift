import CoreGraphics
import Foundation
import CGPrivate

/// 本 App 创建的虚拟屏：对象存活期间显示器存在，释放即消失
final class VirtualScreen {
    private static let callbackQueue = DispatchQueue(label: "sidelinker.virtual-display")
    private let display: CGVirtualDisplay
    var id: CGDirectDisplayID { display.displayID }

    init?(name: String, width: UInt32, height: UInt32, ppi: Double, productID: UInt32) {
        let descriptor = CGVirtualDisplayDescriptor()
        descriptor.setDispatchQueue(Self.callbackQueue)
        descriptor.name = name
        descriptor.maxPixelsWide = width
        descriptor.maxPixelsHigh = height
        descriptor.sizeInMillimeters = CGSize(width: Double(width) / ppi * 25.4, height: Double(height) / ppi * 25.4)
        descriptor.vendorID = 0x5344
        descriptor.productID = productID
        // 随机序列号：两个实例（如安装版和开发版同时跑）的虚拟屏不会被系统当成同一块
        descriptor.serialNum = UInt32.random(in: 1...UInt32.max)
        guard let display = CGVirtualDisplay(descriptor: descriptor) else { return nil }
        let settings = CGVirtualDisplaySettings()
        settings.hiDPI = 1
        // 同时给出原始像素和一半尺寸，系统才会提供「像素不变、界面放大一倍」的 HiDPI 模式
        settings.modes = [CGVirtualDisplayMode(width: width, height: height, refreshRate: 60),
                          CGVirtualDisplayMode(width: width / 2, height: height / 2, refreshRate: 60)]
        guard display.apply(settings) else { return nil }
        self.display = display
    }
}

enum Session {
    /// 锁屏时 macOS 拒绝修改显示器配置（CGCompleteDisplayConfiguration 返回 1014）
    static var isLocked: Bool {
        (CGSessionCopyCurrentDictionary() as? [String: Any])?["CGSSessionScreenIsLocked"] as? Bool ?? false
    }
}

/// 显示模式快照：同时记录 modeID 与几何/像素/刷新率参数，避免重新启用显示器后 modeID 变化导致无法匹配
struct DisplayModeSnapshot: Equatable {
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

/// 显示器配置。enterSingleScreen、restore、mirror 会轮询等待配置生效，只能在后台队列调用
enum Displays {
    // 每行格式：[displayID, x, y, modeID] 或 [displayID, x, y, modeID, width, height, pixelWidth, pixelHeight, refreshMilliHz]
    private static let savedKey = "savedLayout" // 非空表示有显示器被本 App 关闭
    private static let pendingKey = "pendingLayout" // 恢复时没有接回来的显示器的记录，接回后再按它还原
    private static let pendingDateKey = "pendingLayoutDate"
    private static let pendingLifetime: TimeInterval = 24 * 3600 // 超过一天不再套用：期间用户可能在系统设置里改过排列

    static var hasSavedLayout: Bool { UserDefaults.standard.array(forKey: savedKey) != nil }
    static func online() -> [CGDirectDisplayID] { list(CGGetOnlineDisplayList) }
    static func active() -> [CGDirectDisplayID] { list(CGGetActiveDisplayList) }

    /// 各显示器当前的分辨率模式快照
    static func modeSnapshots(of ids: [CGDirectDisplayID]) -> [CGDirectDisplayID: DisplayModeSnapshot] {
        var result: [CGDirectDisplayID: DisplayModeSnapshot] = [:]
        for id in ids { result[id] = DisplayModeSnapshot(mode: CGDisplayCopyDisplayMode(id)) }
        return result
    }

    /// 远程单屏：虚拟屏切到 HiDPI 模式并设为主屏，关闭其余所有显示器；关不掉的改为镜像虚拟屏。返回是否全部关闭。
    /// modes 是开启单屏时的物理显示器分辨率，关闭单屏后按它恢复
    static func enterSingleScreen(_ screen: VirtualScreen, modes: [CGDirectDisplayID: DisplayModeSnapshot]) -> Bool {
        wait(5) { active().contains(screen.id) }
        let others = online().filter { $0 != screen.id }
        // App 崩溃后重新进入时，物理屏还关着，保留原来记录的布局
        if !hasSavedLayout {
            let layout = others.map { id -> [Int] in
                let origin = CGDisplayBounds(id).origin
                let snap = modes[id] ?? DisplayModeSnapshot(mode: CGDisplayCopyDisplayMode(id))
                return encodeRow(id: id, origin: origin, mode: snap)
            }
            UserDefaults.standard.set(layout, forKey: savedKey)
            UserDefaults.standard.removeObject(forKey: pendingKey) // 新一轮单屏的记录取代旧的
            let desc = layout.map { row -> String in
                let modeText = row.count >= 8 ? "\(row[4])x\(row[5])(px \(row[6])x\(row[7]), mode \(row[3]))" : "mode \(row.count > 3 ? row[3] : -1)"
                return "\(row[0]): \(modeText) @(\(row[1]),\(row[2]))"
            }.joined(separator: ", ")
            Log.write("已记录原显示布局：\(desc)")
        }

        _ = configure { config in
            if let mode = largestHiDPIMode(of: screen.id) { CGConfigureDisplayWithDisplayMode(config, screen.id, mode, nil) }
            CGConfigureDisplayOrigin(config, screen.id, 0, 0) // 坐标 (0,0) 的显示器即主屏
        }
        // 每块单独一个事务：一块失败会让整个事务作废。关闭的显示器会从 online 列表消失，外接屏要几秒
        others.forEach { id in _ = configure { _ = CGSConfigureDisplayEnabled($0, id, false) } }
        wait(15) { online() == [screen.id] }

        let remaining = online().filter { $0 != screen.id }
        guard !remaining.isEmpty else { return true }
        _ = configure { config in remaining.forEach { CGConfigureDisplayMirrorOfDisplay(config, $0, screen.id) } }
        return false
    }

    /// 锁屏时只要有已保存显示器未上线，就必须保留虚拟屏和布局记录，解锁后完整重试
    static func shouldDeferRestore(savedIDs: [CGDirectDisplayID], onlineIDs: [CGDirectDisplayID], isLocked: Bool) -> Bool {
        isLocked && !Set(savedIDs).isSubset(of: onlineIDs)
    }

    /// 打开被关闭的显示器、取消镜像、恢复原排列，再释放虚拟屏。
    /// 返回 restored=false 表示锁屏挡住了恢复：此时保留虚拟屏和记录的布局，解锁后再调用；expected 为已尝试恢复的布局行
    static func restore(releasing screen: inout VirtualScreen?) -> (restored: Bool, expected: [[Int]]) {
        let saved = UserDefaults.standard.array(forKey: savedKey) as? [[Int]] ?? []
        let ids = saved.map { CGDirectDisplayID($0[0]) }
        if !ids.isEmpty {
            // 只打开当前不在线的：对已打开的显示器再打开会让事务失败
            ids.filter { !online().contains($0) }.forEach { id in _ = configure { _ = CGSConfigureDisplayEnabled($0, id, true) } }
            // 外接屏重新点亮可能要 10 秒以上；亮起后再释放虚拟屏，避免出现一块显示器都没有的瞬间
            wait(20) { Set(ids).isSubset(of: online()) }
            // 锁屏时部分显示器可能尚未重新启用，任一缺失都不能释放虚拟屏或清除布局记录
            if shouldDeferRestore(savedIDs: ids, onlineIDs: online(), isLocked: Session.isLocked) { return (false, []) }
            let mirrored = ids.filter { CGDisplayMirrorsDisplay($0) != kCGNullDirectDisplay }
            if !mirrored.isEmpty {
                _ = configure { config in mirrored.forEach { CGConfigureDisplayMirrorOfDisplay(config, $0, kCGNullDirectDisplay) } }
            }
        }
        if let id = screen?.id {
            screen = nil
            wait(5) { !online().contains(id) }
        }
        guard !saved.isEmpty else { return (true, []) }
        let present = saved.filter { online().contains(CGDirectDisplayID($0[0])) }
        let presentIDs = present.map { CGDirectDisplayID($0[0]) }
        wait(3) { presentIDs.allSatisfy { CGDisplayIsActive($0) != 0 } }
        applyLayout(present)
        let missing = saved.filter { !present.contains($0) }
        if missing.isEmpty {
            UserDefaults.standard.removeObject(forKey: pendingKey)
        } else {
            // 显示器在远程期间被拔掉：保留它的记录，接回来时再还原位置和分辨率
            UserDefaults.standard.set(missing, forKey: pendingKey)
            UserDefaults.standard.set(Date(), forKey: pendingDateKey)
            Log.write("有显示器未接回，保留布局记录：\(missing.map { $0[0] })")
        }
        UserDefaults.standard.removeObject(forKey: savedKey)
        return (true, present)
    }

    /// 记录里有显示器已经重新接入，可以还原了。过期的记录在这里清掉
    static func pendingReady() -> Bool {
        guard let rows = UserDefaults.standard.array(forKey: pendingKey) as? [[Int]] else { return false }
        if Date().timeIntervalSince(UserDefaults.standard.object(forKey: pendingDateKey) as? Date ?? .distantPast) > pendingLifetime {
            UserDefaults.standard.removeObject(forKey: pendingKey)
            return false
        }
        return rows.contains { online().contains(CGDirectDisplayID($0[0])) }
    }

    /// 把重新接入的显示器还原到记录的位置和分辨率，其余的继续保留。只能在后台队列调用
    static func restorePending() {
        let rows = UserDefaults.standard.array(forKey: pendingKey) as? [[Int]] ?? []
        let back = rows.filter { online().contains(CGDirectDisplayID($0[0])) }
        guard !back.isEmpty else { return }
        applyLayout(back)
        let rest = rows.filter { !back.contains($0) }
        if rest.isEmpty { UserDefaults.standard.removeObject(forKey: pendingKey) } else { UserDefaults.standard.set(rest, forKey: pendingKey) }
        Log.write("已按记录还原重新接入的显示器：\(back.map { $0[0] })")
    }

    /// 返回当前分辨率与预期布局不一致的在线显示器记录
    static func mismatchedRows(in rows: [[Int]]) -> [[Int]] {
        let onlineSet = Set(online())
        return rows.filter { row in
            guard row.count > 3, row[3] >= 0 else { return false }
            let id = CGDirectDisplayID(row[0])
            guard onlineSet.contains(id) else { return false }
            let current = DisplayModeSnapshot(mode: CGDisplayCopyDisplayMode(id))
            return !modeMatches(current: current, row: row)
        }
    }

    /// 分辨率和位置一起设，避免系统异步重新枚举时套用其他模式。设完核对，不对再设
    static func applyLayout(_ rows: [[Int]]) {
        guard !rows.isEmpty else { return }
        var remainingMismatch = rows
        for attempt in 0..<3 {
            let batchError = configure { config in
                for row in rows {
                    configureRow(row, on: config)
                }
            }
            // 一块配置出错会让整批事务作废，失败时降级为逐块设置，避免拖累其他显示器
            if batchError != .success {
                for row in rows {
                    _ = configure { config in configureRow(row, on: config) }
                }
            }
            Thread.sleep(forTimeInterval: attempt == 0 ? 2.5 : 3.0)
            remainingMismatch = mismatchedRows(in: rows)
            if remainingMismatch.isEmpty { break }
            let summary = remainingMismatch.map { row -> String in
                let id = CGDirectDisplayID(row[0])
                let actual = DisplayModeSnapshot(mode: CGDisplayCopyDisplayMode(id))?.summary ?? "nil"
                return "\(id) 期望 mode \(row[3]) 实际 \(actual)"
            }.joined(separator: "; ")
            Log.write("第 \(attempt + 1) 次核对分辨率未对齐：\(summary)")
        }
        if !remainingMismatch.isEmpty {
            Log.write("有显示器的分辨率未能还原：\(remainingMismatch.map { $0[0] })")
        }
    }

    private static func configureRow(_ row: [Int], on config: CGDisplayConfigRef) {
        let id = CGDirectDisplayID(row[0])
        if let mode = resolveMode(of: id, for: row) {
            CGConfigureDisplayWithDisplayMode(config, id, mode, nil)
        } else if row.count > 3, row[3] >= 0 {
            Log.write("未找到显示器 \(id) 的目标分辨率模式：mode \(row[3])")
        }
        CGConfigureDisplayOrigin(config, id, Int32(row[1]), Int32(row[2]))
    }

    /// 把 display 设为 master 的镜像；master 传 kCGNullDirectDisplay 取消镜像
    static func mirror(_ display: CGDirectDisplayID, of master: CGDirectDisplayID) {
        _ = configure { CGConfigureDisplayMirrorOfDisplay($0, display, master) }
    }

    static func encodeRow(id: CGDirectDisplayID, origin: CGPoint, mode: DisplayModeSnapshot?) -> [Int] {
        guard let mode else { return [Int(id), Int(origin.x), Int(origin.y), -1] }
        return [
            Int(id),
            Int(origin.x),
            Int(origin.y),
            Int(mode.id),
            mode.width,
            mode.height,
            mode.pixelWidth,
            mode.pixelHeight,
            mode.refreshMilliHz,
        ]
    }

    static func modeMatches(current: DisplayModeSnapshot?, row: [Int]) -> Bool {
        guard row.count > 3, row[3] >= 0 else { return true }
        guard let current else { return false }
        let targetID = Int32(row[3])
        if row.count >= 8 {
            let w = row[4], h = row[5], pw = row[6], ph = row[7]
            guard current.width == w, current.height == h, current.pixelWidth == pw, current.pixelHeight == ph else {
                return false
            }
            if row.count >= 9, row[8] > 0, current.id != targetID {
                return abs(current.refreshMilliHz - row[8]) <= 100
            }
            return true
        }
        return current.id == targetID
    }

    static func selectBestModeIndex(in candidates: [(snapshot: DisplayModeSnapshot, usable: Bool)], for row: [Int]) -> Int? {
        guard row.count > 3, row[3] >= 0 else { return nil }
        let targetID = Int32(row[3])

        func best(matching predicate: (DisplayModeSnapshot) -> Bool) -> Int? {
            let indices = candidates.indices.filter { predicate(candidates[$0].snapshot) }
            return indices.first { candidates[$0].usable } ?? indices.first
        }

        if row.count >= 8 {
            let w = row[4], h = row[5], pw = row[6], ph = row[7]
            let targetRefresh = row.count >= 9 ? row[8] : 0
            // 1. 优先匹配 modeID 且尺寸/像素一致（防止 modeID 复用指向其他分辨率）
            if let idx = best(matching: { $0.id == targetID && $0.width == w && $0.height == h && $0.pixelWidth == pw && $0.pixelHeight == ph }) {
                return idx
            }
            // 2. modeID 在重新点亮后可能变化，按逻辑尺寸 + 像素尺寸 + 刷新率匹配
            if targetRefresh > 0,
               let idx = best(matching: {
                   $0.width == w && $0.height == h && $0.pixelWidth == pw && $0.pixelHeight == ph && abs($0.refreshMilliHz - targetRefresh) <= 100
               }) {
                return idx
            }
            // 3. 退回同逻辑尺寸 + 同像素尺寸（HiDPI / LoDPI 保持一致），选刷新率最接近的
            let sameGeometry = candidates.indices.filter {
                let s = candidates[$0].snapshot
                return s.width == w && s.height == h && s.pixelWidth == pw && s.pixelHeight == ph
            }
            if !sameGeometry.isEmpty {
                let pool = sameGeometry.filter { candidates[$0].usable }
                let list = pool.isEmpty ? sameGeometry : pool
                return list.min {
                    abs(candidates[$0].snapshot.refreshMilliHz - targetRefresh) < abs(candidates[$1].snapshot.refreshMilliHz - targetRefresh)
                }
            }
            // 4. 再退回同逻辑尺寸 + HiDPI 属性一致
            let wantHiDPI = pw > w || ph > h
            if let idx = best(matching: { $0.width == w && $0.height == h && $0.isHiDPI == wantHiDPI }) {
                return idx
            }
        }
        return best(matching: { $0.id == targetID })
    }

    private static func resolveMode(of id: CGDirectDisplayID, for row: [Int]) -> CGDisplayMode? {
        let items: [(mode: CGDisplayMode, snapshot: DisplayModeSnapshot, usable: Bool)] = allModes(of: id).compactMap { mode in
            guard let snap = DisplayModeSnapshot(mode: mode) else { return nil }
            return (mode, snap, mode.isUsableForDesktopGUI())
        }
        guard let index = selectBestModeIndex(in: items.map { ($0.snapshot, $0.usable) }, for: row) else { return nil }
        return items[index].mode
    }

    private static func largestHiDPIMode(of id: CGDirectDisplayID) -> CGDisplayMode? {
        allModes(of: id).filter { $0.pixelWidth == $0.width * 2 }.max { $0.pixelWidth < $1.pixelWidth }
    }

    private static func allModes(of id: CGDirectDisplayID) -> [CGDisplayMode] {
        let options = [kCGDisplayShowDuplicateLowResolutionModes: kCFBooleanTrue] as CFDictionary
        return CGDisplayCopyAllDisplayModes(id, options) as? [CGDisplayMode] ?? []
    }

    @discardableResult
    private static func configure(_ body: (CGDisplayConfigRef) -> Void) -> CGError {
        var config: CGDisplayConfigRef?
        let beginError = CGBeginDisplayConfiguration(&config)
        guard beginError == .success, let config else { return beginError }
        body(config)
        let error = CGCompleteDisplayConfiguration(config, .forSession) // 只在本次登录有效，注销或重启即还原
        if error != .success { Log.write("显示配置失败：\(error.rawValue)") }
        return error
    }

    private static func list(_ get: (UInt32, UnsafeMutablePointer<CGDirectDisplayID>?, UnsafeMutablePointer<UInt32>?) -> CGError) -> [CGDirectDisplayID] {
        var ids = [CGDirectDisplayID](repeating: 0, count: 16)
        var count: UInt32 = 0
        _ = get(16, &ids, &count)
        return Array(ids.prefix(Int(count)))
    }

    /// 显示配置是异步生效的，轮询等待
    private static func wait(_ seconds: TimeInterval, until done: () -> Bool) {
        let deadline = Date() + seconds
        while !done() && Date() < deadline { Thread.sleep(forTimeInterval: 0.2) }
    }
}

/// 退出单屏后的短时保护：防止系统异步重新枚举时把分辨率顶回默认模式
struct PostRestoreGuard {
    let rows: [[Int]]
    private let startedAt: Date
    private var reapplyCount = 0

    static let duration: TimeInterval = 6

    enum Decision: Equatable {
        case wait
        case reapply
        case clear
    }

    init(rows: [[Int]], now: Date) {
        self.rows = rows
        self.startedAt = now
    }

    mutating func evaluate(locked: Bool, hasMismatch: Bool, now: Date) -> Decision {
        guard !rows.isEmpty else { return .clear }
        if locked { return .wait }
        if hasMismatch && reapplyCount == 0 {
            reapplyCount = 1
            return .reapply
        }
        return now.timeIntervalSince(startedAt) >= Self.duration ? .clear : .wait
    }
}
