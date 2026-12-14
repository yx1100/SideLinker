import SwiftUI

/// 首次启动的功能介绍：说明便携有线随航、多设备虚拟单屏与恢复保护，采用 macOS 27 Liquid Glass 视觉
struct TourView: View {
    @Bindable var state: AppState
    let onFinish: () -> Void
    @State private var page = 0

    private struct Page {
        let symbol: String
        let tint: Color
        let title: String
        let text: String
    }

    private let pages = [
        Page(
            symbol: "macmini.and.ipad",
            tint: .blue,
            title: "欢迎使用 SideLinker",
            text: "专为 Mac mini 无屏便携与远程桌面设计：外出插上 iPad 即变唯一显示器，外地远程连接则自动切换适配的虚拟单屏。"
        ),
        Page(
            symbol: "cable.connector",
            tint: .teal,
            title: "有线随航 · 保留 iPhone 无线麦",
            text: "Mac 未接物理显示器时自动启动便携模式。默认「仅限有线」策略，通过 USB-C 线让 iPad 成为唯一屏幕，同时不占用无线点对点通道，iPhone 无线连续互通相机麦克风可同时正常收音。"
        ),
        Page(
            symbol: "display",
            tint: .indigo,
            title: "多设备虚拟单屏",
            text: "通过电脑、iPad 或 iPhone 远程连接 Mac 时，开启「虚拟单屏显示」将切断所有物理显示器并创建匹配目标设备（支持 HiDPI / 1x 与 60/120Hz）的虚拟屏，开启期间可随时热切尺寸。"
        ),
        Page(
            symbol: "arrow.uturn.backward.circle",
            tint: .orange,
            title: "随时无损恢复物理显示器",
            text: "关闭单屏或 CrossDesk 控制端断开 10 秒后自动恢复原有物理屏排列与分辨率；坐在 Mac 前看不到画面时，盲按 \(HotKeyManager.shortcutDisplay) 立即还原。"
        ),
        Page(
            symbol: "power",
            tint: .green,
            title: "开始使用",
            text: "建议开启「登录时启动」：无屏盲开机登录后自动待命连接；App 意外退出或卡死时系统会自动重新拉起并恢复物理显示器。"
        ),
    ]

    var body: some View {
        let current = pages[page]
        VStack(spacing: 0) {
            ZStack {
                LinearGradient(
                    colors: [current.tint.opacity(0.85), current.tint],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
                .backgroundExtensionEffect()

                GlassEffectContainer {
                    Image(systemName: current.symbol)
                        .font(.system(size: 56, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 112, height: 112)
                        .glassEffect(.regular.tint(current.tint.opacity(0.25)).interactive(), in: .rect(cornerRadius: 28))
                }
            }
            .frame(height: 210)

            VStack(spacing: 12) {
                Text(current.title)
                    .font(.title2.bold())
                Text(current.text)
                    .multilineTextAlignment(.center)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if page == pages.count - 1 {
                    Toggle("登录时启动", isOn: Binding(get: { state.launchAtLogin }, set: { state.setLaunchAtLogin($0) }))
                        .toggleStyle(.switch)
                        .padding(.top, 6)
                }
            }
            .padding(.horizontal, 40)
            .padding(.top, 24)

            Spacer(minLength: 0)

            HStack {
                Button("上一步") { page -= 1 }
                    .buttonStyle(.glass)
                    .opacity(page == 0 ? 0 : 1)
                    .disabled(page == 0)
                Spacer()
                Button(page == pages.count - 1 ? "开始使用" : "继续") {
                    if page == pages.count - 1 { onFinish() } else { page += 1 }
                }
                .buttonStyle(.glassProminent)
                .keyboardShortcut(.defaultAction)
            }
            .overlay {
                HStack(spacing: 6) {
                    ForEach(pages.indices, id: \.self) { index in
                        Circle()
                            .fill(index == page ? Color.primary : Color.secondary.opacity(0.4))
                            .frame(width: 6, height: 6)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .glassEffect(.regular, in: .capsule)
            }
            .padding(20)
        }
        .ignoresSafeArea()
        .frame(width: 540, height: 450)
        .animation(.smooth(duration: 0.25), value: page)
    }
}
