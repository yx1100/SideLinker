# SideLinker

[English](./README.md) | **简体中文**

专为 **macOS 27** 与 Apple 芯片 Mac mini 打造的原生 Liquid Glass 菜单栏工具，解决无屏便携与多设备远程控制两大场景。

| 场景 | 条件 | 行为 |
|---|---|---|
| 便携有线随航 | Mac 未连接任何物理显示器 | 仅在无物理屏时启用 IOKit USB iPad 接入监听（有物理屏时零监听），新 iPad 插线 1 秒内自动发起有线随航，占位屏自适应所连 iPad 真实分辨率（默认「仅限有线」保护 iPhone 无线连续互通相机麦克风） |
| 桌面随航 | Mac 已连接物理显示器 | 不做干扰，可随时从菜单或设置手动连接/断开 iPad |
| 多设备虚拟单屏 | 需要只保留一块虚拟显示器时 | 开启「虚拟单屏显示」停用所有物理显示器，创建匹配电脑 / iPad / iPhone 尺寸的虚拟屏（支持 HiDPI / 1x、60/120Hz、横竖屏与菜单栏热切尺寸）；手动关闭或 CrossDesk / macOS 屏幕共享 / RustDesk 断开 10 秒后无损恢复原布局 |

基于 macOS 原生能力（`SidecarCore`、`CGVirtualDisplay`、`NavigationSplitView` Liquid Glass）实现，无第三方依赖。

## 安装

需要 **macOS 27** 及以上，仅支持 Apple 芯片的 Mac。

**下载安装**

1. 从 [Releases](https://github.com/yx1100/SideLinker/releases) 下载 `SideLinker-版本号.zip`，解压后把 `SideLinker.app` 拖进「应用程序」文件夹。
2. App 没有经过 Apple 公证，第一次打开会被系统拦截。在终端执行下面的命令后再打开：

   ```bash
   xattr -dr com.apple.quarantine /Applications/SideLinker.app
   ```

   也可以先双击打开一次，再到「系统设置 → 隐私与安全性」底部点「仍要打开」。

**从源码构建**

需要 Xcode 或 Command Line Tools。

```bash
./build.sh install
```

App 会自动构建并安装到 `/Applications/SideLinker.app` 启动。`./build.sh release` 会额外打包成 zip。

**首次运行**

第一次打开时显示功能介绍，可在最后一页开启「登录时启动」，之后由 launchd 负责启动；App 崩溃或主线程无响应超过 60 秒时会被自动拉起并恢复显示器。功能介绍可在设置窗口「通用」中再次查看。

## 使用

**菜单栏**

- 顶部状态行实时展示当前通道（例如「随航 · 有线 USB 已连接」或「等待 USB 有线连接 iPad」）
- 「随航」一组列出附近的 iPad 与 USB 就绪状态，点击即可连接或断开
- 「虚拟显示」一组提供触控友好的「虚拟单屏显示」滑动开关，以及「屏幕尺寸 ▸」和「切换为竖屏/横屏显示」快捷热切项
- 「设置…」打开 Liquid Glass 设置窗口

**设置窗口**

- **随航**：支持切换「仅限有线（推荐）」与「优先有线，无有线时回退无线」策略；查看附近 iPad、USB 状态、上次连接尝试与详细报错；开启无屏自动连接，以及完整的 Apple 官方随航与盲开机条件说明
- **虚拟单屏**：按 Mac / 电脑、iPad、iPhone 分组选择或自定义虚拟显示器（支持 HiDPI 2x / 原生 1x 与 60/120Hz），支持切换横屏 / 竖屏，开启期间直接切换尺寸或方向不会唤醒物理显示器；可配置 CrossDesk、macOS 屏幕共享、RustDesk 断连 10 秒后自动恢复
- **通用**：登录时启动、随航与虚拟单屏防息屏保护（并监听屏幕解锁零延迟恢复/重连）、功能介绍、在「控制台」中打开运行日志

## 使用前准备

- **有线随航 + iPhone 无线麦克风**：使用支持数据传输的 USB-C 线直连 Mac 与 iPad（首次需解锁 iPad 并信任此电脑）；保持默认「仅限有线」策略即可同时开启 iPhone 无线连续互通相机作为麦克风
- **随航通用条件**：Mac 与 iPad 登录同一 Apple 账户（开启双重认证），无线模式下开启 Wi-Fi、蓝牙和接力，关闭 iPad 个人热点与 Mac 互联网共享，VPN 需允许本地网络通信
- **盲开机准备**：关闭 FileVault 并启用系统自动登录，同时开启 SideLinker 的「登录时启动」
- **远程联动**：使用 CrossDesk 断连自动恢复时，关闭 CrossDesk「设置 → 常规 → 连接断开后锁屏」，确保先恢复物理显示器

## 紧急恢复与日志

- 单屏开启时，在 Mac 前盲按 `⌃⌥⌘R` 立即恢复物理显示器，不需要看屏幕
- 单屏期间拔掉的显示器，其位置和分辨率会保留 24 小时，重新接入后自动还原
- 运行日志在 `~/Library/Logs/SideLinker.log`（同时接入系统统一日志），可用「控制台」App 查看

## 命令行

```bash
/Applications/SideLinker.app/Contents/MacOS/SideLinker devices
```

- 随航命令：`connect [设备名] [--wireless]`、`disconnect [设备名]`
- 虚拟单屏命令：`remote presets`、`remote status`、`remote on [preset-id] [--portrait|--landscape]`、`remote off`、`remote toggle`、`remote preset <id>`、`remote rotate`
- URL Scheme & 快捷指令：支持 `sidelinker://remote/on`、`sidelinker://remote/off`、`sidelinker://remote/toggle`、`sidelinker://remote/rotate`、`sidelinker://sidecar/connect` 及原生快捷指令动作

## 致谢

随航连接方式来自 [Ocasio-J/SidecarLauncher](https://github.com/Ocasio-J/SidecarLauncher) 和 [wberry9813/SideLinker](https://github.com/wberry9813/SideLinker)；虚拟显示器接口声明参照了 [Stengo/DeskPad](https://github.com/Stengo/DeskPad)。
