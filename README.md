# SideLinker

**English** | [简体中文](./README.zh-CN.md)

A macOS menu bar app that uses an iPad as the Mac's display in three situations.

| Situation | Condition | Behavior |
|---|---|---|
| Desk Sidecar | The Mac has a display attached | Does nothing; use the system's Sidecar as usual |
| Portable Sidecar | No display is attached | Connects Sidecar to the iPad after login, making it the only display |
| Virtual single screen | Whenever only one virtual display is needed | Turning on "虚拟单屏显示" disables the physical displays and keeps one virtual display matching the selected size; turning it off restores the original display layout. With CrossDesk, the last controller disconnect also triggers restoration after 10 seconds unless a reconnect cancels it |

Built on macOS private frameworks (SidecarCore, CGVirtualDisplay), with no third-party dependencies.

## Install

Requires macOS 14 or later on a Mac with Apple silicon.

**Download**

1. Download `SideLinker-<version>.zip` from [Releases](https://github.com/yx1100/SideLinker/releases), unzip it and move `SideLinker.app` to Applications.
2. The app is not notarized by Apple, so macOS blocks it on first launch. Run this in Terminal, then open the app:

   ```bash
   xattr -dr com.apple.quarantine /Applications/SideLinker.app
   ```

   Alternatively, open it once, then click "Open Anyway" at the bottom of System Settings → Privacy & Security.

**Build from source**

Requires Xcode or the Command Line Tools.

```bash
./build.sh install
```

The app is installed to `/Applications/SideLinker.app` and started. `./build.sh release` also packages it as a zip.

**First run**

A short introduction appears on first launch; its last page can turn on "登录时启动" (Launch at Login). launchd then starts the app and relaunches it after a crash or when its main thread stops responding for 60 seconds, which restores the displays. The introduction can be opened again under 通用 (General) in the settings window.

## Usage

**Menu bar**

- The top section lists the connections currently established
- The Sidecar section lists nearby iPads; click one to connect or disconnect
- The "虚拟单屏显示" switch is always available under the virtual display section
- "设置…" opens the settings window

**Settings window**

- Sidecar: nearby iPads with their status and connect/disconnect buttons, the result of the last connection attempt (a notification appears after 3 consecutive failures), the "connect automatically when no display is attached" switch, and notes on wireless Sidecar and headless startup
- Virtual single screen: choose or customize the virtual display size and turn "虚拟单屏显示" on or off at any time. The CrossDesk section controls automatic restoration 10 seconds after the last controller disconnects; reconnecting or manually toggling the display cancels it
- General: Launch at Login, the introduction, and a button that opens the log in Console

## Before you start

- Sidecar requires the Mac and iPad to use the same Apple Account. Wireless Sidecar needs Wi-Fi, Bluetooth and Handoff turned on but no internet, and the iPad's Personal Hotspot must be off; a USB-C cable works for a wired connection
- Portable Sidecar requires the Mac to log in automatically, which is unavailable while FileVault is on
- For CrossDesk automatic restoration, turn off CrossDesk's "lock after disconnect" option under Settings → General so the physical displays are restored first; SideLinker does not lock the Mac again after restoration

## Emergency restore and log

- While single-screen mode is on, press ⌃⌥⌘R at the Mac to restore the physical displays without looking at the screen
- If a display is unplugged during single-screen mode, its position and resolution are kept for 24 hours and applied when it is plugged back in
- The log at `~/Library/Logs/SideLinker.log` records CrossDesk session events, automatic restoration, single-screen changes and display configuration errors; open it in Console

## Command line

```bash
/Applications/SideLinker.app/Contents/MacOS/SideLinker devices
```

`connect [name]`, `disconnect [name]` and `selftest` are also available.

## Credits

The Sidecar connection method comes from [Ocasio-J/SidecarLauncher](https://github.com/Ocasio-J/SidecarLauncher) and [wberry9813/SideLinker](https://github.com/wberry9813/SideLinker); the virtual display declarations follow [Stengo/DeskPad](https://github.com/Stengo/DeskPad).
