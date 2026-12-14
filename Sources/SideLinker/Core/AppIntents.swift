import AppIntents
import AppKit

@MainActor
private func dispatchAutomationCommand(_ command: AutomationCommand) {
    NSWorkspace.shared.open(command.toURL())
}

struct EnableVirtualSingleScreenIntent: AppIntent {
    static var title: LocalizedStringResource = "开启虚拟单屏"
    static var description = IntentDescription("停用物理显示器，创建匹配目标尺寸的虚拟单屏。")

    @Parameter(title: "预设 ID（可选）")
    var presetID: String?

    @Parameter(title: "竖屏显示", default: false)
    var portrait: Bool

    func perform() async throws -> some IntentResult {
        await dispatchAutomationCommand(.remoteOn(presetID: presetID, portrait: portrait))
        return .result()
    }
}

struct DisableVirtualSingleScreenIntent: AppIntent {
    static var title: LocalizedStringResource = "关闭虚拟单屏"
    static var description = IntentDescription("释放虚拟显示器并恢复原有物理显示器排列。")

    func perform() async throws -> some IntentResult {
        await dispatchAutomationCommand(.remoteOff)
        return .result()
    }
}

struct ToggleVirtualSingleScreenIntent: AppIntent {
    static var title: LocalizedStringResource = "切换虚拟单屏显示"
    static var description = IntentDescription("在开启和关闭虚拟单屏显示之间切换。")

    func perform() async throws -> some IntentResult {
        await dispatchAutomationCommand(.remoteToggle)
        return .result()
    }
}

struct RotateVirtualScreenIntent: AppIntent {
    static var title: LocalizedStringResource = "切换虚拟屏横竖屏"
    static var description = IntentDescription("切换虚拟单屏的横屏与竖屏方向。")

    func perform() async throws -> some IntentResult {
        await dispatchAutomationCommand(.remoteRotate)
        return .result()
    }
}

struct ConnectWiredSidecarIntent: AppIntent {
    static var title: LocalizedStringResource = "连接有线随航"
    static var description = IntentDescription("强制通过 USB 有线随航连接 iPad，保留 iPhone 无线麦克风。")

    func perform() async throws -> some IntentResult {
        await dispatchAutomationCommand(.sidecarConnect(policy: .wiredOnly))
        return .result()
    }
}

struct SideLinkerShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: ToggleVirtualSingleScreenIntent(),
            phrases: [
                "用 \(.applicationName) 切换虚拟单屏",
                "在 \(.applicationName) 中切换虚拟屏幕",
            ],
            shortTitle: "切换虚拟单屏",
            systemImageName: "display"
        )
        AppShortcut(
            intent: RotateVirtualScreenIntent(),
            phrases: [
                "用 \(.applicationName) 切换虚拟屏方向",
            ],
            shortTitle: "切换横竖屏",
            systemImageName: "rectangle.portrait.rotate"
        )
        AppShortcut(
            intent: ConnectWiredSidecarIntent(),
            phrases: [
                "用 \(.applicationName) 连接有线随航",
            ],
            shortTitle: "连接有线随航",
            systemImageName: "cable.connector"
        )
    }
}
