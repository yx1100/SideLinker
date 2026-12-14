# SideLinker

**English** | [简体中文](./README.zh-CN.md)

A native Liquid Glass menu bar utility built for **macOS 27** and Apple silicon Macs, covering headless portable Sidecar and multi-device remote virtual single-screen workflows.

| Scenario | Condition | Behavior |
|---|---|---|
| Portable Wired Sidecar | No physical display is attached | Enables IOKit USB iPad monitoring only when headless (zero USB monitoring when physical displays are connected), connects within ~1s on new iPad plug-in, and adapts the placeholder virtual display to the connected iPad's exact resolution (defaults to **Wired Only** to preserve iPhone wireless Continuity Camera mic) |
| Desk Sidecar | Physical displays are attached | Stays out of the way; connect or disconnect nearby iPads anytime from menu or settings |
| Virtual Single Screen | Remote desktop from Mac / iPad / iPhone | Disables all physical displays and creates a virtual screen matching the controller device (supports HiDPI / 1x, 60/120Hz, portrait/landscape rotation, and live menu bar switching); restores original layout & positions on turn-off or 10s after CrossDesk / macOS Screen Sharing / RustDesk disconnects |

Built on macOS native frameworks (`SidecarCore`, `CGVirtualDisplay`, `NavigationSplitView` Liquid Glass) with zero third-party dependencies.

## Install

Requires **macOS 27** or later on an Apple silicon Mac.

**Download**

1. Download `SideLinker-<version>.zip` from [Releases](https://github.com/yx1100/SideLinker/releases), unzip it, and move `SideLinker.app` to Applications.
2. Since the app is not notarized by Apple, clear the quarantine attribute before first launch:

   ```bash
   xattr -dr com.apple.quarantine /Applications/SideLinker.app
   ```

   Alternatively, open it once and click "Open Anyway" in System Settings → Privacy & Security.

**Build from source**

Requires Xcode or Command Line Tools.

```bash
./build.sh install
```

This builds `SideLinker.app`, installs it into `/Applications/SideLinker.app`, and starts it. `./build.sh release` also creates a release zip.

## Usage

- **Menu bar**: Shows live transport state (`Wired USB` vs `Wireless Wi-Fi`), lists nearby iPads with USB readiness, and provides a touch-friendly switch, quick `屏幕尺寸` submenu, and portrait/landscape rotation for Virtual Single Screen.
- **Settings → Sidecar**: Choose between `Wired Only (Recommended)` and `Prefer Wired (Fallback to Wireless)`, toggle headless auto-connect, inspect last attempt errors, and review Apple's Sidecar prerequisites.
- **Settings → Virtual Single Screen**: Choose grouped presets for Mac, iPad, and iPhone or create custom HiDPI/1x & 60/120Hz presets, switch orientation, and toggle automatic restore for CrossDesk, macOS Screen Sharing, and RustDesk.
- **Settings → General**: Launch at Login, display sleep prevention during active sessions (plus instant unlock/wake recovery), tour, and log inspection.
- **Emergency Restore**: Press `⌃⌥⌘R` at the Mac anytime while single-screen mode is active to immediately restore physical displays.

## Command line & Automation

```bash
/Applications/SideLinker.app/Contents/MacOS/SideLinker devices
```

- Sidecar CLI: `connect [name] [--wireless]`, `disconnect [name]`
- Virtual display CLI: `remote presets`, `remote status`, `remote on [preset-id] [--portrait|--landscape]`, `remote off`, `remote toggle`, `remote preset <id>`, `remote rotate`
- URL Scheme & Shortcuts: `sidelinker://remote/on`, `sidelinker://remote/off`, `sidelinker://remote/toggle`, `sidelinker://remote/rotate`, `sidelinker://sidecar/connect`, and built-in macOS Shortcuts AppIntents

## Credits

Sidecar integration draws from [Ocasio-J/SidecarLauncher](https://github.com/Ocasio-J/SidecarLauncher) and [wberry9813/SideLinker](https://github.com/wberry9813/SideLinker); virtual display declarations follow [Stengo/DeskPad](https://github.com/Stengo/DeskPad).
