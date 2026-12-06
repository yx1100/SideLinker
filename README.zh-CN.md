# SideLinker

[English](./README.md) | **简体中文**

macOS 菜单栏工具，让 iPad 在三种场景下作为 Mac 的显示器。

| 场景 | 条件 | 行为 |
|---|---|---|
| 桌面随航 | Mac 已连接显示器 | 不做处理，照常使用系统随航 |
| 便携随航 | Mac 未连接任何显示器 | 登录后自动连接 iPad，iPad 作为唯一显示器 |
| 虚拟单屏 | 需要只保留一块虚拟显示器时 | 随时开启「虚拟单屏显示」后停用物理显示器，只保留一块匹配目标尺寸的虚拟显示器；手动关闭或 CrossDesk 最后控制端断开 10 秒后恢复原显示布局，重连会取消自动恢复 |

基于 macOS 私有框架（SidecarCore、CGVirtualDisplay）实现，不依赖第三方软件。

## 安装

需要 macOS 14 及以上，仅支持 Apple 芯片的 Mac。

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

App 安装到 `/Applications/SideLinker.app` 并自动启动。`./build.sh release` 会额外打包成 zip。

**首次运行**

第一次打开时显示功能介绍，可在最后一页开启「登录时启动」，之后由系统负责启动；App 崩溃或主线程无响应超过 60 秒时会被自动拉起并恢复显示器。功能介绍可在设置窗口「通用」中再次查看。

## 使用

**菜单栏**

- 顶部显示当前已建立的连接
- 「随航」一组列出附近的 iPad，点击即可连接或断开
- 「虚拟显示」一组提供始终可用的「虚拟单屏显示」滑动开关
- 「设置…」打开设置窗口

**设置窗口**

- 随航：附近的 iPad、连接状态和连接/断开按钮、上次连接尝试的结果（连续失败 3 次时发出通知），「无显示器时自动连接」开关，无线随航条件和无显示器开机准备的说明
- 虚拟单屏：选择或自定义虚拟显示器的屏幕尺寸，随时开启或关闭「虚拟单屏显示」；CrossDesk 分组可开关断连自动恢复，最后控制端断开 10 秒后执行，重连或手动操作会取消
- 通用：登录时启动、功能介绍、在「控制台」中打开运行日志

## 使用前准备

- 随航要求 Mac 和 iPad 登录同一 Apple 账户。无线连接需开启 Wi-Fi、蓝牙和接力，不需要联网，iPad 不能开启个人热点；有线连接使用 USB-C 线
- 便携随航要求 Mac 开机后自动登录，开启 FileVault 时无法自动登录
- 使用 CrossDesk 断连自动恢复时，关闭 CrossDesk「设置 → 常规 → 连接断开后锁屏」，确保先恢复物理显示器；SideLinker 不会在恢复后再次锁屏

## 紧急恢复与日志

- 单屏开启时，在 Mac 前按 ⌃⌥⌘R 立即恢复物理显示器，不需要看屏幕
- 单屏期间拔掉的显示器，其位置和分辨率会保留 24 小时，重新接入后自动还原
- 运行日志在 `~/Library/Logs/SideLinker.log`，记录 CrossDesk 会话事件、自动恢复、单屏开启和恢复、显示配置失败等信息，可用「控制台」App 查看

## 命令行

```bash
/Applications/SideLinker.app/Contents/MacOS/SideLinker devices
```

另有 `connect [设备名]`、`disconnect [设备名]` 和 `selftest`。

## 致谢

随航连接方式来自 [Ocasio-J/SidecarLauncher](https://github.com/Ocasio-J/SidecarLauncher) 和 [wberry9813/SideLinker](https://github.com/wberry9813/SideLinker)；虚拟显示器接口的声明参照了 [Stengo/DeskPad](https://github.com/Stengo/DeskPad)。
