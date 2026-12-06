import AppKit

// 带命令时作为命令行工具运行（调试、排查用），否则启动菜单栏 App
let arguments = Array(CommandLine.arguments.dropFirst())
switch arguments.first {
case "devices":
    let connectedIDs = Set(Sidecar.connected().map { Sidecar.identifier($0) })
    let devices = Sidecar.devices()
    print("发现 \(devices.count) 个设备")
    devices.forEach { print(" - \(Sidecar.name($0))\(connectedIDs.contains(Sidecar.identifier($0)) ? "（已连接）" : "")") }
    exit(0)
case "connect":
    let name = arguments.dropFirst().first?.lowercased()
    let targets = Sidecar.devices().filter { name == nil || Sidecar.name($0).lowercased() == name }
    guard !targets.isEmpty else { print("未找到设备"); exit(1) }
    if let device = Sidecar.connectFirst(of: targets, log: { print($0) }) {
        print("✅ 已连接 \(Sidecar.name(device))")
        exit(0)
    }
    print("❌ 连接失败")
    exit(1)
case "disconnect":
    let name = arguments.dropFirst().first?.lowercased()
    let targets = Sidecar.connected().filter { name == nil || Sidecar.name($0).lowercased() == name }
    guard !targets.isEmpty else { print("没有已连接的设备"); exit(1) }
    let ok = targets.allSatisfy { Sidecar.disconnect($0) }
    print(ok ? "✅ 已断开" : "⚠️ 断开超时")
    exit(ok ? 0 : 1)
case "selftest":
    exit(selftest())
default:
    let delegate = AppDelegate()
    NSApplication.shared.delegate = delegate
    NSApplication.shared.setActivationPolicy(.accessory)
    NSApplication.shared.run()
}

/// 虚拟单屏恢复判定的自检
func selftest() -> Int32 {
    var failures = 0
    func check(_ ok: Bool, _ what: String) {
        if !ok { failures += 1; print("✗ \(what)") }
    }

    check(VirtualSingleScreenPolicy.shouldEnter(enabled: true, hasScreen: true, needsReapply: true), "恢复途中重新开启且被锁屏打断，解锁后重新应用单屏")
    check(!VirtualSingleScreenPolicy.shouldEnter(enabled: true, hasScreen: true, needsReapply: false), "已对齐的单屏不重复创建")
    check(Displays.shouldDeferRestore(savedIDs: [1, 2], onlineIDs: [1], isLocked: true), "锁屏时部分显示器未上线，延迟完整恢复")
    check(!Displays.shouldDeferRestore(savedIDs: [1, 2], onlineIDs: [1, 2], isLocked: true), "全部显示器上线后可以恢复")
    check(!Displays.shouldDeferRestore(savedIDs: [1, 2], onlineIDs: [1], isLocked: false), "未锁屏时允许处理已拔掉的显示器")

    var crossDeskParser = CrossDeskLogParser()
    let crossDeskEvents = crossDeskParser.append(Data("\(CrossDeskLogParser.connectedMarker)\n\(CrossDeskLogParser.disconnectedMarker)\n".utf8))
    check(crossDeskEvents == [.connected, .disconnected], "CrossDesk 明确连接和最后控制端断连事件")

    let t = Date()
    var remoteSchedule = RemoteRestoreSchedule(grace: 10)
    remoteSchedule.disconnected(remoteEnabled: true, now: t)
    check(!remoteSchedule.due(now: t + 9), "CrossDesk 断连宽限期内不恢复")
    remoteSchedule.connected()
    check(!remoteSchedule.due(now: t + 10), "CrossDesk 重连取消自动恢复")
    remoteSchedule.disconnected(remoteEnabled: true, now: t + 11)
    check(remoteSchedule.due(now: t + 21), "CrossDesk 未重连时到期自动恢复")

    let row = [1, 0, 0, 73]
    var guardState = PostRestoreGuard(rows: [row], now: t)
    check(guardState.evaluate(locked: true, hasMismatch: false, now: t) == .wait, "锁屏时等待恢复核对")
    check(guardState.evaluate(locked: false, hasMismatch: true, now: t + 1) == .reapply, "分辨率偏移时重新还原")
    check(guardState.evaluate(locked: false, hasMismatch: true, now: t + 2) == .wait, "单次保护不重复还原")
    check(guardState.evaluate(locked: false, hasMismatch: false, now: t + 4) == .wait, "保护窗口内继续观察")
    check(guardState.evaluate(locked: false, hasMismatch: false, now: t + 7) == .clear, "保护窗口结束后清理")

    var emptyGuard = PostRestoreGuard(rows: [], now: t)
    check(emptyGuard.evaluate(locked: false, hasMismatch: false, now: t) == .clear, "没有布局记录时直接清理")

    print(failures == 0 ? "selftest 全部通过" : "selftest 失败 \(failures) 项")
    return failures == 0 ? 0 : 1
}
