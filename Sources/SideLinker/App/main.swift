import AppKit

// 带命令时作为命令行工具运行（调试、排查用），否则启动菜单栏 App
let arguments = Array(CommandLine.arguments.dropFirst())
switch arguments.first {
case "devices":
    let snapshots = SidecarService.deviceSnapshots()
    print("发现 \(snapshots.count) 个设备（USB iPad: \(SidecarService.isUSBiPadAttached() ? "已接入" : "未接入")）")
    for device in snapshots {
        let status = device.connected ? "（已连接 · \(device.transport.label)）" : ""
        print(" - \(device.name)\(status) [\(device.id)]")
    }
    exit(0)
case "connect":
    let flags = Set(arguments.dropFirst())
    let allowWireless = flags.contains("--wireless")
    let nameArg = arguments.dropFirst().first(where: { !$0.hasPrefix("--") })?.lowercased()
    let targets = SidecarService.devices().filter { nameArg == nil || SidecarService.name($0).lowercased() == nameArg }
    guard !targets.isEmpty else {
        print("未找到目标 iPad 设备")
        exit(1)
    }
    let policy: SidecarConnectionPolicy = allowWireless ? .preferWired : .wiredOnly
    let outcome = SidecarService.connectFirst(of: targets, policy: policy, log: { print($0) })
    if let device = outcome.device {
        print("✅ 已连接 \(SidecarService.name(device))（\(outcome.result.transport.label)）")
        exit(0)
    }
    print("❌ 连接失败：\(outcome.result.errorDescription ?? "未知原因")")
    exit(1)
case "disconnect":
    let nameArg = arguments.dropFirst().first?.lowercased()
    let targets = SidecarService.connected().filter { nameArg == nil || SidecarService.name($0).lowercased() == nameArg }
    guard !targets.isEmpty else {
        print("没有已连接的设备")
        exit(1)
    }
    let results = targets.map { SidecarService.disconnect($0) }
    let ok = results.allSatisfy(\.ok)
    if ok {
        print("✅ 已断开")
        exit(0)
    }
    print("⚠️ 断开失败：\(results.compactMap(\.errorDescription).first ?? "超时")")
    exit(1)
default:
    MainActor.assumeIsolated {
        let delegate = AppDelegate()
        NSApplication.shared.delegate = delegate
        NSApplication.shared.setActivationPolicy(.accessory)
        NSApplication.shared.run()
    }
}
