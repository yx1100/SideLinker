import AppKit
import Foundation

struct MenuBarSnapshot {
    let sidecarDevices: [SidecarDeviceSnapshot]
    let activeTransport: SidecarTransport
    let portablePhase: PortableSidecarController.Phase
    let isHeadless: Bool
    let usbReadiness: SidecarUSBReadiness
    let disconnecting: Bool
    let attemptFailures: Int
    let remoteDesired: Bool
    let remoteApplied: Bool
    let remoteBusy: Bool
    let remoteLocked: Bool
    let displayPreset: DisplayPreset
    let selectedPreset: DisplayPreset
    let customPresets: [DisplayPreset]
    let isPortrait: Bool
}

/// 菜单栏状态项与弹出菜单控制器，支持快捷切尺寸、横竖屏切换及随航手指触控热区
@MainActor
final class MenuBarController: NSObject, NSMenuDelegate {
    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let snapshotProvider: () -> MenuBarSnapshot
    private let onToggleSidecar: (String) -> Void
    private let onToggleRemote: () -> Void
    private let onSelectPreset: (DisplayPreset) -> Void
    private let onToggleOrientation: () -> Void
    private let onOpenSettings: () -> Void
    private let onWillOpenMenu: () -> Void
    private let isSettingsWindowKey: () -> Bool

    private var previousApp: NSRunningApplication?

    init(
        snapshotProvider: @escaping () -> MenuBarSnapshot,
        onToggleSidecar: @escaping (String) -> Void,
        onToggleRemote: @escaping () -> Void,
        onSelectPreset: @escaping (DisplayPreset) -> Void,
        onToggleOrientation: @escaping () -> Void,
        onOpenSettings: @escaping () -> Void,
        onWillOpenMenu: @escaping () -> Void,
        isSettingsWindowKey: @escaping () -> Bool
    ) {
        self.snapshotProvider = snapshotProvider
        self.onToggleSidecar = onToggleSidecar
        self.onToggleRemote = onToggleRemote
        self.onSelectPreset = onSelectPreset
        self.onToggleOrientation = onToggleOrientation
        self.onOpenSettings = onOpenSettings
        self.onWillOpenMenu = onWillOpenMenu
        self.isSettingsWindowKey = isSettingsWindowKey
        super.init()

        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu
        refresh()
    }

    func refresh() {
        let snapshot = snapshotProvider()
        refreshIcon(snapshot: snapshot)
        syncOpenMenu(snapshot: snapshot)
    }

    private func refreshIcon(snapshot: MenuBarSnapshot) {
        let symbolName: String
        if snapshot.remoteDesired || snapshot.remoteApplied {
            symbolName = "rectangle.inset.filled"
        } else if snapshot.sidecarDevices.contains(where: \.connected) {
            symbolName = "ipad.landscape.badge.play"
        } else if snapshot.portablePhase != .idle {
            symbolName = "ipad.and.arrow.forward"
        } else {
            symbolName = "ipad.landscape"
        }

        guard let image = NSImage(systemSymbolName: symbolName, accessibilityDescription: "SideLinker")?
            .withSymbolConfiguration(.init(pointSize: 17, weight: .medium)) else { return }
        image.isTemplate = true
        statusItem.button?.image = image
    }

    private func statusSummary(from snapshot: MenuBarSnapshot) -> (title: String, detail: String, symbol: String?) {
        if snapshot.remoteApplied {
            return (
                snapshot.remoteDesired ? "正在使用虚拟单屏显示" : "正在恢复物理显示器",
                snapshot.remoteLocked ? "将在解锁后继续" : snapshot.displayPreset.summary,
                "rectangle.inset.filled"
            )
        }
        if snapshot.remoteDesired {
            return ("正在开启虚拟单屏显示", snapshot.displayPreset.summary, "rectangle.inset.filled")
        }
        if let connected = snapshot.sidecarDevices.first(where: \.connected) {
            let detail = connected.transport == .wireless
                ? "\(connected.name) · 注意：无线模式与 iPhone 无线麦互斥"
                : connected.name
            return ("随航 · \(connected.transport.label)已连接", detail, "ipad.landscape.badge.play")
        }
        switch snapshot.portablePhase {
        case .waitingForUSB:
            if case .physicalOnly = snapshot.usbReadiness {
                return ("已检测到 iPad USB，等待数据通道就绪", "请解锁 iPad 并信任此电脑，或检查数据线", "cable.connector")
            }
            return ("无物理屏待命 · 等待 USB 连接 iPad", "已开启「仅限有线」保护 iPhone 无线麦", "cable.connector")
        case .preparingAnchor:
            return ("正在准备有线随航锚点屏", "即将自动连接 iPad", "ipad.and.arrow.forward")
        case .waitingForRetry:
            let detail = snapshot.attemptFailures > 0 ? "已连续失败 \(snapshot.attemptFailures) 次，将自动重试" : "正在建立有线随航"
            return ("正在等待 iPad", detail, "ipad.and.arrow.forward")
        case .idle:
            return (snapshot.isHeadless ? "无物理屏 · 已暂停自动连接" : "未建立连接", "", nil)
        case .connected:
            return ("随航已连接", "", "ipad.landscape.badge.play")
        }
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let snapshot = snapshotProvider()
        refreshIcon(snapshot: snapshot)

        let summary = statusSummary(from: snapshot)
        let statusRow = infoItem(summary.title, detail: summary.detail, symbol: summary.symbol)
        statusRow.tag = 1
        menu.addItem(statusRow)

        menu.addItem(.separator())
        let connectedDevice = snapshot.sidecarDevices.first(where: \.connected)
        let sectionTitle: String
        if let connectedDevice {
            sectionTitle = "随航 · \(connectedDevice.transport.label)"
        } else if snapshot.portablePhase != .idle {
            sectionTitle = "随航 · 便携待命"
        } else {
            sectionTitle = "随航 · 未连接"
        }
        menu.addItem(.sectionHeader(title: sectionTitle))

        if snapshot.sidecarDevices.isEmpty {
            menu.addItem(infoItem("未发现附近的 iPad"))
        } else {
            let sidecarLocked = snapshot.remoteApplied || snapshot.remoteDesired
            for device in snapshot.sidecarDevices {
                let item = NSMenuItem(
                    title: "",
                    action: #selector(sidecarItemClicked(_:)),
                    keyEquivalent: ""
                )
                item.target = self
                item.representedObject = device.id
                applyDevice(device, to: item, locked: sidecarLocked)
                menu.addItem(item)
            }
        }

        menu.addItem(.separator())
        menu.addItem(.sectionHeader(title: "虚拟显示"))
        let toggle = NSMenuItem()
        toggle.tag = 2
        toggle.view = SwitchRow(
            title: "虚拟单屏显示",
            detail: snapshot.displayPreset.summary,
            symbol: "rectangle.inset.filled",
            on: snapshot.remoteDesired,
            enabled: true,
            target: self,
            action: #selector(remoteSwitchClicked)
        )
        menu.addItem(toggle)

        let sizeMenuItem = NSMenuItem(title: "屏幕尺寸", action: nil, keyEquivalent: "")
        sizeMenuItem.tag = 4
        sizeMenuItem.image = NSImage(systemSymbolName: "aspectratio", accessibilityDescription: nil)
        sizeMenuItem.subtitle = snapshot.selectedPreset.name
        sizeMenuItem.isEnabled = !snapshot.remoteBusy
        sizeMenuItem.submenu = buildPresetsSubmenu(snapshot: snapshot)
        menu.addItem(sizeMenuItem)

        let rotateItem = NSMenuItem(
            title: snapshot.isPortrait ? "切换为横屏显示" : "切换为竖屏显示",
            action: #selector(rotateClicked),
            keyEquivalent: ""
        )
        rotateItem.tag = 3
        rotateItem.target = self
        rotateItem.isEnabled = !snapshot.remoteBusy
        rotateItem.image = NSImage(
            systemSymbolName: snapshot.isPortrait ? "rectangle.landscape.rotate" : "rectangle.portrait.rotate",
            accessibilityDescription: nil
        )
        menu.addItem(rotateItem)

        menu.addItem(.separator())
        let settings = NSMenuItem(title: "设置…", action: #selector(settingsClicked), keyEquivalent: ",")
        settings.target = self
        menu.addItem(settings)
        menu.addItem(NSMenuItem(title: "退出 SideLinker", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
    }

    private func buildPresetsSubmenu(snapshot: MenuBarSnapshot) -> NSMenu {
        let submenu = NSMenu()
        for category in [DisplayCategory.ipad, .mac, .iphone] {
            submenu.addItem(.sectionHeader(title: category.rawValue))
            for preset in DisplayPreset.builtIn(for: category) {
                submenu.addItem(makePresetMenuItem(preset, selectedID: snapshot.selectedPreset.id))
            }
        }
        if !snapshot.customPresets.isEmpty {
            submenu.addItem(.sectionHeader(title: DisplayCategory.custom.rawValue))
            for preset in snapshot.customPresets {
                submenu.addItem(makePresetMenuItem(preset, selectedID: snapshot.selectedPreset.id))
            }
        }
        return submenu
    }

    private func makePresetMenuItem(_ preset: DisplayPreset, selectedID: String) -> NSMenuItem {
        let item = NSMenuItem(
            title: "\(preset.name)  \(preset.resolutionText)",
            action: #selector(presetItemClicked(_:)),
            keyEquivalent: ""
        )
        item.target = self
        item.representedObject = preset.id
        item.subtitle = preset.badgeText
        item.state = preset.id == selectedID ? .on : .off
        return item
    }

    func menuWillOpen(_ menu: NSMenu) {
        onWillOpenMenu()
        let front = NSWorkspace.shared.frontmostApplication
        previousApp = front == .current ? nil : front
        NSApp.activate()
    }

    func menuDidClose(_ menu: NSMenu) {
        let app = previousApp
        previousApp = nil
        DispatchQueue.main.async { [weak self] in
            if self?.isSettingsWindowKey() != true {
                app?.activate()
            }
        }
    }

    private func syncOpenMenu(snapshot: MenuBarSnapshot) {
        guard let menu = statusItem.menu else { return }
        if let statusRow = menu.item(withTag: 1) {
            let summary = statusSummary(from: snapshot)
            statusRow.title = summary.title
            statusRow.subtitle = summary.detail
            if let symbol = summary.symbol {
                statusRow.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
            }
        }
        if let row = menu.item(withTag: 2)?.view as? SwitchRow {
            row.update(on: snapshot.remoteDesired, enabled: true, detail: snapshot.displayPreset.summary)
        }
        if let rotateItem = menu.item(withTag: 3) {
            rotateItem.title = snapshot.isPortrait ? "切换为横屏显示" : "切换为竖屏显示"
            rotateItem.isEnabled = !snapshot.remoteBusy
            rotateItem.image = NSImage(
                systemSymbolName: snapshot.isPortrait ? "rectangle.landscape.rotate" : "rectangle.portrait.rotate",
                accessibilityDescription: nil
            )
        }
        if let sizeMenuItem = menu.item(withTag: 4) {
            sizeMenuItem.subtitle = snapshot.selectedPreset.name
            sizeMenuItem.isEnabled = !snapshot.remoteBusy
        }
        let sidecarLocked = snapshot.remoteApplied || snapshot.remoteDesired
        let devicesByID = Dictionary(uniqueKeysWithValues: snapshot.sidecarDevices.map { ($0.id, $0) })
        for item in menu.items {
            guard let id = item.representedObject as? String else { continue }
            if let device = devicesByID[id] {
                applyDevice(device, to: item, locked: sidecarLocked)
            } else {
                item.isEnabled = !sidecarLocked
            }
        }
    }

    private func applyDevice(_ device: SidecarDeviceSnapshot, to item: NSMenuItem, locked: Bool) {
        item.title = (device.connected ? "断开 " : "连接 ") + device.name
        item.isEnabled = !locked
        item.subtitle = device.connected
            ? device.transport.label
            : (device.usbAvailable ? "USB 有线就绪" : "未检测到 USB")
        item.image = NSImage(
            systemSymbolName: device.connected ? "ipad.landscape.badge.play" : "ipad.landscape",
            accessibilityDescription: nil
        )
    }

    private func infoItem(_ title: String, detail: String = "", symbol: String? = nil) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        if let symbol {
            item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        }
        if !detail.isEmpty {
            item.subtitle = detail
        }
        return item
    }

    @objc private func sidecarItemClicked(_ item: NSMenuItem) {
        if let id = item.representedObject as? String {
            onToggleSidecar(id)
        }
    }

    @objc private func remoteSwitchClicked() {
        onToggleRemote()
    }

    @objc private func presetItemClicked(_ item: NSMenuItem) {
        guard let id = item.representedObject as? String else { return }
        let snapshot = snapshotProvider()
        let preset = DisplayPreset.from(id: id, custom: snapshot.customPresets)
        onSelectPreset(preset)
    }

    @objc private func rotateClicked() {
        onToggleOrientation()
    }

    @objc private func settingsClicked() {
        onOpenSettings()
    }
}

/// 菜单里的开关行：增大触控热区与开关尺寸，便于在 iPad 随航手指触控时点击
private final class SwitchRow: NSView {
    private let icon: NSImageView
    private let name: NSTextField
    private let sub: NSTextField?
    private let toggle = NSSwitch()

    init(title: String, detail: String?, symbol: String, on: Bool, enabled: Bool, target: AnyObject, action: Selector) {
        icon = NSImageView(image: NSImage(systemSymbolName: symbol, accessibilityDescription: nil) ?? NSImage())
        name = NSTextField(labelWithString: title)
        sub = detail.map { NSTextField(labelWithString: $0) }
        super.init(frame: NSRect(x: 0, y: 0, width: 320, height: detail == nil ? 36 : 48))
        autoresizingMask = .width

        icon.contentTintColor = enabled ? .labelColor : .disabledControlTextColor
        name.font = .menuFont(ofSize: 0)
        name.textColor = enabled ? .labelColor : .disabledControlTextColor

        let texts = NSStackView(views: [name])
        texts.orientation = .vertical
        texts.alignment = .leading
        texts.spacing = 2
        if let sub {
            sub.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
            sub.textColor = .secondaryLabelColor
            texts.addArrangedSubview(sub)
        }

        toggle.controlSize = .small
        toggle.state = on ? .on : .off
        toggle.isEnabled = enabled
        toggle.target = target
        toggle.action = action

        let row = NSStackView(views: [icon, texts, NSView(), toggle])
        row.spacing = 8
        row.edgeInsets = NSEdgeInsets(top: 4, left: 14, bottom: 4, right: 14)
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: leadingAnchor),
            row.trailingAnchor.constraint(equalTo: trailingAnchor),
            row.topAnchor.constraint(equalTo: topAnchor),
            row.bottomAnchor.constraint(equalTo: bottomAnchor),
            icon.widthAnchor.constraint(equalToConstant: 18),
        ])
        frame.size.width = max(frame.width, fittingSize.width)
    }

    func update(on: Bool, enabled: Bool, detail: String) {
        toggle.state = on ? .on : .off
        toggle.isEnabled = enabled
        sub?.stringValue = detail
        icon.contentTintColor = enabled ? .labelColor : .disabledControlTextColor
        name.textColor = enabled ? .labelColor : .disabledControlTextColor
    }

    required init?(coder: NSCoder) { fatalError() }
}
