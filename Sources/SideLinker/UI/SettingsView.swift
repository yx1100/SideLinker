import SwiftUI

private enum SettingsPane: String, CaseIterable, Identifiable {
    case sidecar = "随航"
    case remote = "虚拟单屏"
    case general = "通用"

    var id: Self { self }

    var symbol: String {
        switch self {
        case .sidecar: "ipad.landscape"
        case .remote: "display"
        case .general: "gearshape.fill"
        }
    }

    var tint: Color {
        switch self {
        case .sidecar: .blue
        case .remote: .indigo
        case .general: .gray
        }
    }
}

struct SettingsView: View {
    @Bindable var state: AppState
    @State private var pane: SettingsPane? = {
        UserDefaults.standard.string(forKey: "settingsPane").flatMap(SettingsPane.init(rawValue:))
    }() ?? .sidecar
    @State private var showWirelessTips = false
    @State private var showBootTips = false
    @State private var showCustomSizeSheet = false

    var body: some View {
        NavigationSplitView {
            List(selection: $pane) {
                appHeader
                Section("功能") {
                    sidebarRow(.sidecar)
                    sidebarRow(.remote)
                }
                Section {
                    sidebarRow(.general)
                }
            }
            .listStyle(.sidebar)
            .navigationSplitViewColumnWidth(min: 200, ideal: 215, max: 245)
        } detail: {
            Form {
                switch pane ?? .sidecar {
                case .sidecar: sidecarPane
                case .remote: remotePane
                case .general: generalPane
                }
            }
            .formStyle(.grouped)
            .scrollContentBackground(.hidden)
            .navigationTitle((pane ?? .sidecar).rawValue)
        }
        .onChange(of: pane) {
            UserDefaults.standard.set(pane?.rawValue, forKey: "settingsPane")
        }
        .frame(minWidth: 700, minHeight: 500)
        .sheet(isPresented: $showCustomSizeSheet) {
            CustomSizeSheet { preset in
                state.addCustomPreset(preset)
            }
        }
    }

    // MARK: 随航

    @ViewBuilder private var sidecarPane: some View {
        let connectedDevice = state.sidecarDevices.first(where: \.connected)
        Section {
            heroCard(
                pane: .sidecar,
                description: "Mac 无物理显示器时，待命零占位屏；检测到 iPad 有线接入后按需建立锚点屏并 1:1 镜像随航，保留 iPhone 无线连续互通相机麦克风"
            ) {
                if let connectedDevice {
                    statusBadge(
                        connectedDevice.transport.label + "已连接",
                        color: connectedDevice.transport == .wired ? .green : .orange
                    )
                } else if state.isHeadless {
                    statusBadge("无物理屏待命", color: .blue)
                } else {
                    statusBadge("未连接", color: .secondary)
                }
            }
            if state.isHeadless && connectedDevice == nil {
                let topologyText = state.hasSystemFallback
                    ? "当前未连接物理显示器（系统无屏兜底屏运行中），插入支持数据的 USB-C 线后将自动拉起有线随航。"
                    : "当前未连接物理显示器，插入支持数据的 USB-C 线后将自动拉起有线随航。"
                Label(topologyText, systemImage: "display.trianglebadge.exclamationmark")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            if case .physicalOnly = state.usbReadiness, connectedDevice == nil {
                Label("已检测到 iPad USB 接入，但数据通道尚未就绪：请解锁 iPad 并点击「信任此电脑」，或确认使用支持数据传输的 USB-C 线。", systemImage: "cable.connector")
                    .font(.callout)
                    .foregroundStyle(.orange)
            }
            if connectedDevice?.transport == .wireless {
                Label("当前正在使用无线随航，系统限制其与 iPhone 无线连续互通相机互斥；改插数据线并选择「仅限有线」即可同时使用。", systemImage: "exclamationmark.triangle.fill")
                    .font(.callout)
                    .foregroundStyle(.orange)
            }
        }

        Section("连接策略") {
            Picker("传输通道", selection: Binding(
                get: { state.sidecarConnectionPolicy },
                set: { state.setSidecarConnectionPolicy($0) }
            )) {
                ForEach(SidecarConnectionPolicy.allCases) { policy in
                    Text(policy.title).tag(policy)
                }
            }
            Text(state.sidecarConnectionPolicy.subtitle)
                .font(.footnote)
                .foregroundStyle(.secondary)

            Toggle(isOn: Binding(get: { state.autoConnect }, set: { state.setAutoConnect($0) })) {
                Text("无显示器时自动连接")
                Text("Mac 开机登录后若未接物理显示器，自动按上述策略连接最近使用的 iPad")
            }
        }

        Section("附近的 iPad") {
            if !state.sidecarSupported {
                Text("当前系统不支持 SidecarCore").foregroundStyle(.secondary)
            } else if state.sidecarDevices.isEmpty {
                Text("未发现已登录同一 Apple 账户的 iPad").foregroundStyle(.secondary)
            }
            ForEach(state.sidecarDevices) { device in
                LabeledContent {
                    HStack(spacing: 10) {
                        if device.connected {
                            statusBadge(device.transport.label, color: device.transport == .wired ? .green : .orange)
                        } else {
                            statusBadge(device.usbAvailable ? "USB 就绪" : "仅无线可见", color: device.usbAvailable ? .teal : .secondary)
                        }
                        Button(device.connected ? "断开" : "连接") {
                            state.toggleSidecar(device.id)
                        }
                        .buttonStyle(.glass)
                        .disabled(state.sidecarBusy)
                    }
                } label: {
                    Label(device.name, systemImage: "ipad.landscape")
                }
            }
            if let attempt = state.sidecarAttempt {
                LabeledContent("上次连接尝试") {
                    VStack(alignment: .trailing, spacing: 2) {
                        let timeText = attempt.date.formatted(date: .omitted, time: .standard)
                        let resultText = attempt.ok ? "成功（\(attempt.transport.label)）" : "已连续失败 \(attempt.failures) 次"
                        Text("\(timeText) · \(resultText)")
                            .foregroundStyle(attempt.ok ? Color.secondary : Color.orange)
                        if let error = attempt.errorMessage, !attempt.ok {
                            Text(error)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.trailing)
                        }
                    }
                }
            }
        }

        Section(isExpanded: $showWirelessTips) {
            tip("cable.connector", "使用支持数据传输的 USB-C 线缆", "纯充电线无法建立有线随航；首次插线需解锁 iPad 并点击「信任此电脑」")
            tip("person.crop.circle", "登录同一 Apple 账户", "Mac 与 iPad 需登录同一 Apple 账户，并启用双重认证")
            tip("wifi", "打开 Wi-Fi、蓝牙和接力", "无线随航和连续互通相机需开启 Wi-Fi、蓝牙和接力，保持在 10 米内")
            tip("personalhotspot", "关闭 iPad 个人热点与 Mac 互联网共享", "系统规定双方均不能处于共享网络状态，否则无法建立随航")
            tip("network.badge.shield.half.filled", "VPN 允许本地网络通信", "若开启了 VPN 或代理工具，请允许局域网/本地网络流量绕过")
        } header: {
            expandableHeader("随航与连续互通条件（Apple 官方要求）", $showWirelessTips)
        }

        Section(isExpanded: $showBootTips) {
            HStack {
                tip("lock.shield", "关闭文件保险箱并启用自动登录", "文件保险箱开启时，Mac 开机后将停留在登录界面，无法自动运行 SideLinker")
                Spacer()
                Button("前往设置") {
                    NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?FileVault")!)
                }
                .buttonStyle(.glass)
            }
            tip("power", "启用登录时启动", "位于「通用」设置，确保开机后 SideLinker 自动运行")
            tip("clock.arrow.circlepath", "出行前完成一次连接", "SideLinker 将优先连接最近使用的 iPad")
            tip("ipad.landscape", "保持 iPad 解锁并插好数据线", "有线随航直连可在保留 iPhone 无线麦克风的同时稳定出图")
        } header: {
            expandableHeader("无显示器盲开机准备", $showBootTips)
        }
    }

    // MARK: 虚拟单屏

    @ViewBuilder private var remotePane: some View {
        Section {
            heroCard(
                pane: .remote,
                description: "停用物理显示器，仅保留一块匹配主控设备（电脑 / iPad / iPhone）的虚拟显示器；开启期间支持直接热切分辨率"
            ) {
                statusBadge(state.remoteActive ? "已开启" : "已关闭", color: state.remoteActive ? .green : .secondary)
            }
        }

        Section {
            LabeledContent("目标屏幕尺寸") {
                HStack(spacing: 8) {
                    Picker("屏幕尺寸", selection: Binding(
                        get: { state.selectedPreset },
                        set: { state.setSelectedPreset($0) }
                    )) {
                        ForEach([DisplayCategory.ipad, .mac, .iphone], id: \.self) { category in
                            Section(category.rawValue) {
                                ForEach(DisplayPreset.builtIn(for: category)) { preset in
                                    Text("\(preset.name)  \(preset.resolutionText) (\(preset.badgeText))").tag(preset)
                                }
                            }
                        }
                        if !state.customPresets.isEmpty {
                            Section("自定义") {
                                ForEach(state.customPresets) { preset in
                                    Text("\(preset.name)  \(preset.resolutionText) (\(preset.badgeText))").tag(preset)
                                }
                            }
                        }
                    }
                    .labelsHidden()
                    .disabled(state.remoteBusy)

                    Button {
                        showCustomSizeSheet = true
                    } label: {
                        Image(systemName: "plus")
                    }
                    .buttonStyle(.glass)
                    .help("添加自定义分辨率")
                    .disabled(state.remoteBusy)

                    if state.selectedPreset.isCustom {
                        Button(role: .destructive) {
                            state.removeCustomPreset(state.selectedPreset.id)
                        } label: {
                            Image(systemName: "trash")
                        }
                        .buttonStyle(.glass)
                        .help("删除当前自定义分辨率")
                        .disabled(state.remoteBusy)
                    }
                }
            }

            LabeledContent("屏幕方向") {
                Picker("屏幕方向", selection: Binding(
                    get: { state.isPortrait },
                    set: { state.setPortrait($0) }
                )) {
                    Text("横屏").tag(false)
                    Text("竖屏").tag(true)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 150)
                .disabled(state.remoteBusy)
            }

            Toggle(isOn: Binding(get: { state.remoteActive }, set: { _ in state.toggleRemote() })) {
                Text("虚拟单屏显示")
                Text(state.activePreset.map { "正在使用：\($0.summary)（切换上方尺寸或方向可即时热切）" }
                     ?? "停用物理显示器，仅保留一块 \(state.selectedPreset.oriented(portrait: state.isPortrait).resolutionText)（\(state.selectedPreset.badgeText)）的虚拟显示器")
            }
        } footer: {
            let shortcutHint = state.restoreShortcutAvailable
                ? "开启期间在 Mac 前按 \(HotKeyManager.shortcutDisplay) 可立即恢复物理显示器。"
                : "紧急恢复快捷键 \(HotKeyManager.shortcutDisplay) 已被其他应用占用，开启期间请从菜单或设置关闭。"
            Text("适用于任意远程桌面工具，开启后切尺寸或横竖屏不会点亮物理屏。\(shortcutHint)")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
        }

        Section {
            Toggle(isOn: Binding(get: { state.remoteAutoRestore }, set: { state.setRemoteAutoRestore($0) })) {
                Text("远程断开后自动恢复物理显示器")
                Text("支持 CrossDesk、macOS 屏幕共享与 RustDesk；最后一个控制端断开 10 秒后恢复，重连会取消恢复")
            }
        } header: {
            Text("远程会话联动")
        } footer: {
            Text("使用其他远程软件时可通过菜单、命令行或快捷指令随时开关；使用 CrossDesk 自动恢复时建议关闭其「连接断开后锁屏」。")
        }
    }

    // MARK: 通用

    @ViewBuilder private var generalPane: some View {
        Section {
            heroCard(pane: .general, description: "启动方式、防息屏保护、功能介绍和运行日志") { EmptyView() }
        }
        Section {
            Toggle(isOn: Binding(get: { state.launchAtLogin }, set: { state.setLaunchAtLogin($0) })) {
                Text("登录时启动")
                Text("开机后自动运行；App 意外退出或无响应时由系统重新拉起，并恢复物理显示器")
            }
            Toggle(isOn: Binding(get: { state.preventDisplaySleep }, set: { state.setPreventDisplaySleep($0) })) {
                Text("随航与虚拟单屏期间防止息屏")
                Text("避免无屏盲开机随航断连或远程桌面画面因系统息屏而卡住")
            }
        }
        Section("帮助与诊断") {
            LabeledContent("功能介绍") {
                Button("查看", action: state.showTour)
                    .buttonStyle(.glass)
            }
            LabeledContent("运行日志") {
                Button("在「控制台」中打开") {
                    NSWorkspace.shared.open(Log.url)
                }
                .buttonStyle(.glass)
            }
        }
    }

    // MARK: Liquid Glass 组件

    private func heroCard<Trailing: View>(
        pane: SettingsPane,
        description: String,
        @ViewBuilder trailing: () -> Trailing
    ) -> some View {
        GlassEffectContainer(spacing: 12) {
            HStack(spacing: 14) {
                paneIcon(pane, size: 46)
                VStack(alignment: .leading, spacing: 4) {
                    Text(pane.rawValue)
                        .font(.title3.weight(.semibold))
                    Text(description)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 12)
                trailing()
            }
            .padding(14)
            .glassEffect(.regular.tint(pane.tint.opacity(0.12)), in: .rect(cornerRadius: 16))
        }
        .listRowInsets(EdgeInsets(top: 6, leading: 6, bottom: 6, trailing: 6))
    }

    private func statusBadge(_ text: String, color: Color) -> some View {
        HStack(spacing: 6) {
            Circle()
                .fill(color)
                .frame(width: 8, height: 8)
            Text(text)
                .font(.subheadline.weight(.medium))
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .glassEffect(.regular.tint(color.opacity(0.16)), in: .capsule)
        .animation(.smooth(duration: 0.25), value: text)
    }

    private func expandableHeader(_ title: String, _ expanded: Binding<Bool>) -> some View {
        Button {
            withAnimation { expanded.wrappedValue.toggle() }
        } label: {
            HStack {
                Text(title)
                Spacer()
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func paneIcon(_ pane: SettingsPane, size: CGFloat) -> some View {
        Image(systemName: pane.symbol)
            .font(.system(size: size * 0.52, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: size, height: size)
            .background(pane.tint.gradient, in: RoundedRectangle(cornerRadius: size * 0.27, style: .continuous))
    }

    private var appHeader: some View {
        HStack(spacing: 10) {
            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .frame(width: 36, height: 36)
            VStack(alignment: .leading, spacing: 1) {
                Text("SideLinker").font(.headline)
                Text("版本 \(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "3.3.0")")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 6)
        .selectionDisabled()
    }

    private func sidebarRow(_ pane: SettingsPane) -> some View {
        HStack(spacing: 10) {
            paneIcon(pane, size: 22)
            Text(pane.rawValue)
        }
        .padding(.vertical, 2)
        .tag(pane)
    }

    private func tip(_ symbol: String, _ title: String, _ detail: String) -> some View {
        Label {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                Text(detail).font(.caption).foregroundStyle(.secondary)
            }
        } icon: {
            Image(systemName: symbol)
                .foregroundStyle(.secondary)
                .frame(width: 20)
        }
    }
}

private struct CustomSizeSheet: View {
    @Environment(\.dismiss) private var dismiss
    let onAdd: (DisplayPreset) -> Void

    @State private var name = ""
    @State private var widthText = ""
    @State private var heightText = ""
    @State private var hiDPI = true
    @State private var refreshRate = 60
    @State private var errorMessage: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("添加自定义虚拟显示器")
                .font(.headline)

            Grid(alignment: .trailing, horizontalSpacing: 12, verticalSpacing: 10) {
                GridRow {
                    Text("备注名").foregroundStyle(.secondary)
                    TextField("", text: $name, prompt: Text("选填，如：公司便携屏、Windows 笔记本"))
                        .textFieldStyle(.roundedBorder)
                }
                GridRow {
                    Text("像素宽度").foregroundStyle(.secondary)
                    TextField("", text: $widthText, prompt: Text("像素，如：2560"))
                        .textFieldStyle(.roundedBorder)
                }
                GridRow {
                    Text("像素高度").foregroundStyle(.secondary)
                    TextField("", text: $heightText, prompt: Text("像素，如：1600"))
                        .textFieldStyle(.roundedBorder)
                }
                GridRow {
                    Text("缩放模式").foregroundStyle(.secondary)
                    Toggle("启用 HiDPI (2x 视网膜缩放)", isOn: $hiDPI)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                GridRow {
                    Text("刷新率").foregroundStyle(.secondary)
                    Picker("刷新率", selection: $refreshRate) {
                        Text("60 Hz").tag(60)
                        Text("120 Hz").tag(120)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                }
            }

            Text(errorMessage ?? "请输入 \(DisplayPreset.minDimension)–\(DisplayPreset.maxDimension) 之间的偶数像素宽高；若主控端为普通 1080p/2K 电脑屏，建议关闭 HiDPI 使用 1x 原生模式。")
                .font(.footnote)
                .foregroundStyle(errorMessage == nil ? Color.secondary : Color.red)
                .fixedSize(horizontal: false, vertical: true)

            HStack {
                Spacer()
                Button("取消") { dismiss() }
                    .buttonStyle(.glass)
                    .keyboardShortcut(.cancelAction)
                Button("添加并使用") { submit() }
                    .buttonStyle(.glassProminent)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 420)
    }

    private func submit() {
        switch DisplayPreset.validateCustom(
            name: name,
            widthText: widthText,
            heightText: heightText,
            hiDPI: hiDPI,
            refreshRate: refreshRate
        ) {
        case .success(let preset):
            onAdd(preset)
            dismiss()
        case .failure(let error):
            errorMessage = error.errorDescription
        }
    }
}
