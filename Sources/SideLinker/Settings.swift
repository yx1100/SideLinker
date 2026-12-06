import SwiftUI

/// 虚拟单屏可用的屏幕尺寸（内置常见设备预设 + 用户自定义），由用户按目标设备选择
struct ScreenSize: Codable, Hashable, Identifiable {
    let id: String
    let name: String
    let width: Int
    let height: Int
    var isCustom: Bool = false

    init(id: String? = nil, name: String, width: Int, height: Int, isCustom: Bool = false) {
        self.id = id ?? "\(width)x\(height)"
        self.name = name
        self.width = width
        self.height = height
        self.isCustom = isCustom
    }

    var text: String { "\(width) × \(height)" }
    var summary: String { "\(name) · \(text)" } // 备注名和分辨率

    static let minDimension = 640
    static let maxDimension = 7680

    static let all = [
        ScreenSize(name: "iPad Pro 13 英寸", width: 2752, height: 2064),
        ScreenSize(name: "iPad Pro 12.9 英寸 / iPad Air 13 英寸", width: 2732, height: 2048),
        ScreenSize(name: "iPhone Duo（展开内屏）", width: 2670, height: 1878),
        ScreenSize(name: "iPad Pro 11 英寸", width: 2420, height: 1668),
        ScreenSize(name: "iPad Pro 11 英寸", width: 2388, height: 1668),
        ScreenSize(name: "iPad Air 11 英寸 / iPad 10.9 英寸", width: 2360, height: 1640),
        ScreenSize(name: "iPad mini 8.5 英寸", width: 2316, height: 1512),
        ScreenSize(name: "iPad mini 8.3 英寸", width: 2266, height: 1488),
    ]
    static let standard = all[0]

    static func from(id: String?, custom: [ScreenSize] = []) -> ScreenSize {
        (all + custom).first { $0.id == id } ?? standard
    }

    enum ValidationError: LocalizedError, Equatable {
        case notInteger, outOfRange, oddDimension
        var errorDescription: String? {
            switch self {
            case .notInteger: "请输入有效的整数像素宽高"
            case .outOfRange: "宽度和高度需在 \(minDimension)–\(maxDimension) 像素之间"
            case .oddDimension: "宽度和高度需为偶数，以支持 HiDPI 缩放"
            }
        }
    }

    /// 校验手动输入的分辨率：需为 640–7680 之间的偶数，以保证 HiDPI (2x) 虚拟屏正常创建
    static func validateCustom(name: String, widthText: String, heightText: String) -> Result<ScreenSize, ValidationError> {
        let trimmedW = widthText.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedH = heightText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let width = Int(trimmedW), let height = Int(trimmedH) else {
            return .failure(.notInteger)
        }
        guard (minDimension...maxDimension).contains(width), (minDimension...maxDimension).contains(height) else {
            return .failure(.outOfRange)
        }
        guard width.isMultiple(of: 2), height.isMultiple(of: 2) else {
            return .failure(.oddDimension)
        }
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalName = trimmedName.isEmpty ? "自定义" : trimmedName
        return .success(ScreenSize(id: "custom-\(UUID().uuidString)", name: finalName, width: width, height: height, isCustom: true))
    }
}

/// 设置窗口显示的状态快照和操作。逻辑在 AppDelegate，状态变化时由它写入
final class SettingsModel: ObservableObject {
    struct Device: Identifiable, Equatable {
        let id: String
        let name: String
        let connected: Bool
    }

    @Published var sidecarDevices: [Device] = []
    @Published var autoConnect = true
    struct Attempt: Equatable {
        let date: Date
        let ok: Bool
        let failures: Int // 连续失败次数
    }

    @Published var sidecarAttempt: Attempt?
    @Published var sidecarBusy = false // 正在连接或断开，或单屏显示中：随航按钮不可用
    @Published var remoteActive = false
    @Published var crossDeskAutoRestore = true
    @Published var activeSize: ScreenSize? // 开启虚拟单屏显示时虚拟屏的尺寸
    @Published var busy = false
    @Published var screenSize = ScreenSize.standard
    @Published var customScreenSizes: [ScreenSize] = []
    @Published var launchAtLogin = false
    @Published var restoreShortcutAvailable = true

    var setAutoConnect: (Bool) -> Void = { _ in }
    var toggleRemote: () -> Void = {}
    var toggleSidecar: (String) -> Void = { _ in }
    var setScreenSize: (ScreenSize) -> Void = { _ in }
    var addCustomScreenSize: (ScreenSize) -> Void = { _ in }
    var removeCustomScreenSize: (String) -> Void = { _ in }
    var setLaunchAtLogin: (Bool) -> Void = { _ in }
    var showTour: () -> Void = {}
    var setCrossDeskAutoRestore: (Bool) -> Void = { _ in }
}

private enum Pane: String, CaseIterable, Identifiable {
    case sidecar = "随航", remote = "虚拟单屏", general = "通用"
    var id: Self { self }
    var symbol: String {
        switch self {
        case .sidecar: "ipad.landscape"
        case .remote: "display"
        case .general: "gearshape.fill"
        }
    }
    /// 系统设置风格的彩色图标底色
    var tint: Color {
        switch self {
        case .sidecar: .blue
        case .remote: .indigo
        case .general: .gray
        }
    }
}

struct SettingsView: View {
    @ObservedObject var model: SettingsModel
    // 上次打开的页签存在 UserDefaults，窗口关闭重开后还原
    @State private var pane: Pane? = {
        UserDefaults.standard.string(forKey: "settingsPane").flatMap(Pane.init(rawValue:))
    }() ?? .sidecar
    @State private var showWirelessTips = false // 两组使用须知默认折叠
    @State private var showBootTips = false
    @State private var showCustomSizeSheet = false

    var body: some View {
        // 不用 NavigationSplitView：放在 AppKit 窗口里时，侧栏和标题栏的分隔线会错位
        HStack(spacing: 0) {
            List(selection: $pane) {
                appHeader
                Section {
                    ForEach([Pane.sidecar, Pane.remote]) { sidebarRow($0) }
                }
                Section {
                    sidebarRow(.general)
                }
            }
            .onChange(of: pane) { UserDefaults.standard.set(pane?.rawValue, forKey: "settingsPane") }
            .listStyle(.sidebar)
            .safeAreaPadding(.top, 40) // 让出红绿灯按钮
            .frame(width: 210)
            Divider()
            VStack(alignment: .leading, spacing: 0) {
                Form { // 页名在页首里，不再单独占一行标题
                    switch pane ?? .sidecar {
                    case .sidecar: sidecar
                    case .remote: remote
                    case .general: general
                    }
                }
                .formStyle(.grouped)
                .safeAreaPadding(.top, 28) // 让出标题栏
            }
        }
        .ignoresSafeArea()
        .frame(minWidth: 640, minHeight: 440)
        .sheet(isPresented: $showCustomSizeSheet) {
            CustomSizeSheet { size in
                model.addCustomScreenSize(size)
            }
        }
    }

    // MARK: 随航

    @ViewBuilder private var sidecar: some View {
        Section {
            paneHeader(.sidecar, "Mac 接有显示器时照常使用系统随航；没有显示器时，登录后自动连接 iPad 作为唯一显示器") {
                let connected = model.sidecarDevices.contains(where: \.connected)
                status(connected, on: "已连接", off: "未连接")
            }
        }
        Section("附近的 iPad") {
            if model.sidecarDevices.isEmpty {
                Text("未发现 iPad").foregroundStyle(.secondary)
            }
            ForEach(model.sidecarDevices) { device in
                LabeledContent {
                    HStack(spacing: 12) {
                        status(device.connected, on: "已连接", off: "未连接")
                        Button(device.connected ? "断开" : "连接") { model.toggleSidecar(device.id) }
                            .disabled(model.sidecarBusy)
                    }
                } label: {
                    Label(device.name, systemImage: "ipad.landscape")
                }
            }
            if let attempt = model.sidecarAttempt {
                LabeledContent("上次连接尝试") {
                    Text("\(attempt.date.formatted(date: .omitted, time: .standard)) · " + (attempt.ok ? "成功" : "已连续失败 \(attempt.failures) 次"))
                        .foregroundStyle(attempt.ok ? Color.secondary : Color.orange)
                }
            }
        }
        Section {
            Toggle(isOn: binding(\.autoConnect, model.setAutoConnect)) {
                Text("无显示器时自动连接")
                Text("开机时若未连接显示器，将自动连接最近使用的 iPad 作为唯一显示器")
            }
        }
        Section(isExpanded: $showWirelessTips) {
            tip("person.crop.circle", "登录同一 Apple 账户", "Mac 与 iPad 需登录同一 Apple 账户，并启用双重认证")
            tip("wifi", "打开 Wi-Fi、蓝牙和接力", "无需接入无线网络，两台设备保持在 10 米范围内即可")
            tip("personalhotspot", "关闭 iPad 个人热点", "个人热点开启时无法使用无线随航")
            tip("cable.connector", "建议携带 USB-C 线缆", "有线连接不受无线条件限制；首次连接时需在 iPad 上信任此电脑")
        } header: {
            expandableHeader("无线随航条件", $showWirelessTips)
        }
        Section(isExpanded: $showBootTips) {
            HStack {
                tip("lock.shield", "关闭文件保险箱并启用自动登录", "文件保险箱开启时，Mac 开机后将停留在登录界面，无法自动连接")
                Spacer()
                Button("前往设置") {
                    NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?FileVault")!)
                }
            }
            tip("power", "启用登录时启动", "位于「通用」设置，确保开机后 SideLinker 自动运行")
            tip("clock.arrow.circlepath", "出行前完成一次连接", "SideLinker 将优先连接最近使用的 iPad")
            tip("ipad.landscape", "保持 iPad 解锁并靠近 Mac", "iPad 端无需其他操作，连接后即作为 Mac 的显示器")
        } header: {
            expandableHeader("无显示器开机准备", $showBootTips)
        }
    }

    // MARK: 虚拟单屏

    @ViewBuilder private var remote: some View {
        Section {
            paneHeader(.remote, "随时创建匹配目标设备尺寸的虚拟显示器并设为主屏，关闭后恢复原显示布局") {
                status(model.remoteActive, on: "已开启", off: "已关闭")
            }
        }
        // 先选屏幕尺寸，再开启；开启期间尺寸不可修改
        Section {
            LabeledContent("屏幕尺寸") {
                HStack(spacing: 6) {
                    Picker("屏幕尺寸", selection: Binding(get: { model.screenSize }, set: model.setScreenSize)) {
                        ForEach(ScreenSize.all) { size in
                            Text("\(size.name)　\(size.text)").tag(size)
                        }
                        if !model.customScreenSizes.isEmpty {
                            Divider()
                            ForEach(model.customScreenSizes) { size in
                                Text("\(size.name)　\(size.text)").tag(size)
                            }
                        }
                    }
                    .labelsHidden()
                    .disabled(model.remoteActive || model.busy)

                    Button {
                        showCustomSizeSheet = true
                    } label: {
                        Image(systemName: "plus")
                    }
                    .help("添加自定义分辨率")
                    .disabled(model.remoteActive || model.busy)

                    if model.screenSize.isCustom {
                        Button(role: .destructive) {
                            model.removeCustomScreenSize(model.screenSize.id)
                        } label: {
                            Image(systemName: "trash")
                        }
                        .help("删除当前自定义分辨率")
                        .disabled(model.remoteActive || model.busy)
                    }
                }
            }
            Toggle(isOn: Binding(get: { model.remoteActive }, set: { _ in model.toggleRemote() })) {
                Text("虚拟单屏显示")
                Text(model.activeSize.map { "已开启：\($0.summary)" }
                     ?? "停用物理显示器，仅保留一块 \(model.screenSize.text) 的虚拟显示器")
            }
        } footer: {
            let shortcutHint = model.restoreShortcutAvailable
                ? "开启期间在 Mac 前按 \(AppDelegate.restoreShortcut) 可立即恢复物理显示器。"
                : "紧急恢复快捷键 \(AppDelegate.restoreShortcut) 已被其他应用占用，开启期间请从菜单或设置关闭。"
            Text("无需连接特定远程控制工具，可随时开启或关闭。\(shortcutHint)")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        Section {
            Toggle(isOn: binding(\.crossDeskAutoRestore, model.setCrossDeskAutoRestore)) {
                Text("断开后自动恢复物理显示器")
                Text("最后一个控制端断开 10 秒后执行；重新连接会取消恢复")
            }
        } header: {
            Text("CrossDesk")
        } footer: {
            Text("请关闭 CrossDesk 的「连接断开后锁屏」，确保先恢复物理显示器。SideLinker 不会再次锁屏。")
        }
    }

    // MARK: 通用

    @ViewBuilder private var general: some View {
        Section {
            paneHeader(.general, "启动方式、功能介绍和运行日志") { EmptyView() }
        }
        Section {
            Toggle(isOn: binding(\.launchAtLogin, model.setLaunchAtLogin)) {
                Text("登录时启动")
                Text("开机后自动运行；App 意外退出或无响应时由系统重新启动，并恢复显示器")
            }
        }
        Section("帮助") {
            LabeledContent("功能介绍") {
                Button("查看", action: model.showTour)
            }
            LabeledContent("运行日志") {
                Button("在「控制台」中打开") { NSWorkspace.shared.open(Log.url) }
            }
        }
    }

    // MARK: 组件

    /// 可折叠分组的标题：整行都可点击展开或收起，不只是箭头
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

    /// 系统设置风格的页首：大号彩色图标、页名、一句说明，右侧放当前状态
    private func paneHeader(_ pane: Pane, _ detail: String, @ViewBuilder trailing: () -> some View) -> some View {
        HStack(spacing: 14) {
            icon(pane, size: 44)
            VStack(alignment: .leading, spacing: 3) {
                Text(pane.rawValue).font(.title3.weight(.semibold))
                Text(detail).font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 12)
            trailing()
        }
        .padding(.vertical, 6)
    }

    /// 彩色圆角方块里放白色图标；圆角和字号按方块大小等比缩放
    private func icon(_ pane: Pane, size: CGFloat) -> some View {
        Image(systemName: pane.symbol)
            .font(.system(size: size * 0.55, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: size, height: size)
            .background(pane.tint.gradient, in: RoundedRectangle(cornerRadius: size * 0.27, style: .continuous))
    }

    /// 侧栏顶部：App 图标、名称和版本
    private var appHeader: some View {
        HStack(spacing: 10) {
            Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 36, height: 36)
            VStack(alignment: .leading, spacing: 1) {
                Text("SideLinker").font(.headline)
                Text("版本 \(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "-")")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 6)
        .selectionDisabled()
    }

    /// 系统设置风格的侧栏行：彩色圆角方块里放白色图标，图标与文字垂直居中
    private func sidebarRow(_ pane: Pane) -> some View {
        HStack(spacing: 10) {
            icon(pane, size: 22)
            Text(pane.rawValue)
        }
        .padding(.vertical, 2)
        .tag(pane)
    }

    /// 系统设置风格的状态：圆点加文字
    private func status(_ on: Bool, on onText: String, off offText: String) -> some View {
        HStack(spacing: 6) {
            Circle().fill(on ? Color.green : Color.secondary.opacity(0.5)).frame(width: 8, height: 8)
            Text(on ? onText : offText).foregroundStyle(.secondary)
        }
        .animation(.smooth(duration: 0.3), value: on)
    }

    private func tip(_ symbol: String, _ title: String, _ detail: String) -> some View {
        Label {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                Text(detail).font(.caption).foregroundStyle(.secondary)
            }
        } icon: {
            Image(systemName: symbol).foregroundStyle(.secondary).frame(width: 20) // 图标宽度不一，固定列宽让文字对齐
        }
    }

    private func binding(_ key: KeyPath<SettingsModel, Bool>, _ set: @escaping (Bool) -> Void) -> Binding<Bool> {
        Binding(get: { model[keyPath: key] }, set: set)
    }
}

private struct CustomSizeSheet: View {
    @Environment(\.dismiss) private var dismiss
    let onAdd: (ScreenSize) -> Void

    @State private var name = ""
    @State private var widthText = ""
    @State private var heightText = ""
    @State private var errorMessage: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("添加自定义分辨率")
                .font(.headline)

            Grid(alignment: .trailing, horizontalSpacing: 12, verticalSpacing: 10) {
                GridRow {
                    Text("备注名")
                        .foregroundStyle(.secondary)
                    TextField("", text: $name, prompt: Text("选填，如：便携屏、公司显示器"))
                        .textFieldStyle(.roundedBorder)
                }
                GridRow {
                    Text("宽度")
                        .foregroundStyle(.secondary)
                    TextField("", text: $widthText, prompt: Text("像素，如：2560"))
                        .textFieldStyle(.roundedBorder)
                }
                GridRow {
                    Text("高度")
                        .foregroundStyle(.secondary)
                    TextField("", text: $heightText, prompt: Text("像素，如：1600"))
                        .textFieldStyle(.roundedBorder)
                }
            }

            Text(errorMessage ?? "请输入 \(ScreenSize.minDimension)–\(ScreenSize.maxDimension) 之间的偶数像素宽高，以支持 HiDPI 缩放。")
                .font(.footnote)
                .foregroundStyle(errorMessage == nil ? Color.secondary : Color.red)
                .padding(.horizontal, 4)

            HStack {
                Spacer()
                Button("取消") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("添加并使用") { submit() }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 380)
    }

    private func submit() {
        switch ScreenSize.validateCustom(name: name, widthText: widthText, heightText: heightText) {
        case .success(let size):
            onAdd(size)
            dismiss()
        case .failure(let error):
            errorMessage = error.errorDescription
        }
    }
}
