import AppKit

private func loadCustomPresets() -> [DisplayPreset] {
    guard let data = UserDefaults.standard.data(forKey: "customScreenSizes"),
          let decoded = try? JSONDecoder().decode([DisplayPreset].self, from: data) else {
        return []
    }
    return decoded
}

private func openAutomationURL(_ command: AutomationCommand) -> Int32 {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
    process.arguments = [command.toURL().absoluteString]
    do {
        try process.run()
        process.waitUntilExit()
        return process.terminationStatus
    } catch {
        print("调度指令失败：\(error.localizedDescription)")
        return 1
    }
}

// 带命令时作为命令行工具运行（调试、远程脚本与自动化用），否则启动菜单栏 App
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
case "remote":
    let subArgs = Array(arguments.dropFirst())
    let subcommand = subArgs.first?.lowercased()
    let custom = loadCustomPresets()
    switch subcommand {
    case "presets":
        for category in [DisplayCategory.ipad, .mac, .iphone] {
            print("[\(category.rawValue)]")
            for preset in DisplayPreset.builtIn(for: category) {
                print("  \(preset.id)\t\(preset.name)\t\(preset.resolutionText) (\(preset.badgeText))")
            }
        }
        if !custom.isEmpty {
            print("[自定义]")
            for preset in custom {
                print("  \(preset.id)\t\(preset.name)\t\(preset.resolutionText) (\(preset.badgeText))")
            }
        }
        exit(0)
    case "status":
        let active = DisplayManager.hasSavedLayout
        let selected = DisplayPreset.from(id: UserDefaults.standard.string(forKey: "screenSize"), custom: custom)
        let portrait = UserDefaults.standard.bool(forKey: "virtualScreenPortrait")
        let effective = selected.oriented(portrait: portrait)
        print("虚拟单屏：\(active ? "已开启" : "已关闭")")
        print("已选预设：\(effective.summary) [\(effective.id)]")
        print("方向：\(portrait ? "竖屏" : "横屏")")
        exit(0)
    case "on":
        let flags = Set(subArgs.dropFirst())
        let portrait: Bool? = flags.contains("--portrait") ? true : (flags.contains("--landscape") ? false : nil)
        let presetID = subArgs.dropFirst().first(where: { !$0.hasPrefix("--") })
        exit(openAutomationURL(.remoteOn(presetID: presetID, portrait: portrait)))
    case "off":
        exit(openAutomationURL(.remoteOff))
    case "toggle":
        exit(openAutomationURL(.remoteToggle))
    case "preset":
        guard let presetID = subArgs.dropFirst().first, !presetID.isEmpty else {
            print("用法：SideLinker remote preset <preset-id>")
            exit(1)
        }
        exit(openAutomationURL(.remoteSetPreset(id: presetID)))
    case "rotate":
        exit(openAutomationURL(.remoteRotate))
    default:
        print("用法：SideLinker remote [presets|status|on [id] [--portrait|--landscape]|off|toggle|preset <id>|rotate]")
        exit(1)
    }
default:
    MainActor.assumeIsolated {
        let delegate = AppDelegate()
        NSApplication.shared.delegate = delegate
        NSApplication.shared.setActivationPolicy(.accessory)
        NSApplication.shared.run()
    }
}
