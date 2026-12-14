import Foundation
import ServiceManagement

/// 登录时启动：使用 ~/Library/LaunchAgents 下的 LaunchAgent 配置文件，异常退出后由 launchd 拉起并恢复显示器。
/// 不用 SMAppService：ad-hoc 签名每次重编译会变化，重装后容易触发系统签名校验拦截。
enum LoginItem {
    static let label = "com.yx1100.sidelinker"
    private static let plist = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/LaunchAgents/\(label).plist")

    static var isEnabled: Bool { FileManager.default.fileExists(atPath: plist.path) }

    private static var isRunningUnderLaunchd: Bool {
        ProcessInfo.processInfo.environment["XPC_SERVICE_NAME"] == label
    }

    static func enable() throws {
        guard let program = Bundle.main.executablePath else { return }
        let job = makeJob(program: program)
        try FileManager.default.createDirectory(at: plist.deletingLastPathComponent(), withIntermediateDirectories: true)
        try PropertyListSerialization.data(fromPropertyList: job, format: .xml, options: 0).write(to: plist, options: .atomic)
        let status = launchctl(["bootstrap", "gui/\(getuid())", plist.path])
        if status != 0 {
            Log.write("launchctl bootstrap 返回非零状态：\(status)")
        }
    }

    /// 删除 LaunchAgent 配置。非 launchd 拉起的实例同步 bootout，避免同会话关闭后立即重开时 bootstrap 失败；
    /// launchd 托管中的实例不执行 bootout，以免直接杀掉当前正在运行的进程。
    static func disable() throws {
        if FileManager.default.fileExists(atPath: plist.path) {
            try FileManager.default.removeItem(at: plist)
        }
        if !isRunningUnderLaunchd {
            let status = launchctl(["bootout", "gui/\(getuid())/\(label)"])
            if status != 0 {
                Log.write("launchctl bootout 返回：\(status)")
            }
        }
    }

    /// 若当前运行于 /Applications/SideLinker.app 且与 plist 内的旧路径不一致，自动同步为安装路径
    static func syncExecutablePathIfNeeded() {
        guard isEnabled,
              let program = Bundle.main.executablePath,
              program.hasPrefix("/Applications/SideLinker.app/"),
              let data = try? Data(contentsOf: plist),
              var job = (try? PropertyListSerialization.propertyList(from: data, options: [], format: nil)) as? [String: Any] else {
            return
        }
        let currentArgs = job["ProgramArguments"] as? [String] ?? []
        guard currentArgs.first != program else { return }
        job["ProgramArguments"] = [program]
        if let updated = try? PropertyListSerialization.data(fromPropertyList: job, format: .xml, options: 0) {
            try? updated.write(to: plist, options: .atomic)
            Log.write("登录项可执行路径已更新为：\(program)")
        }
    }

    /// 旧版曾通过 SMAppService 注册登录项：注销后平滑迁移到 LaunchAgent
    static func migrate() {
        let old = SMAppService.agent(plistName: "\(label).plist")
        guard old.status == .enabled || old.status == .requiresApproval else { return }
        try? old.unregister()
        try? enable()
        Log.write("登录项已改为 LaunchAgent")
    }

    private static func makeJob(program: String) -> [String: Any] {
        [
            "Label": label,
            "ProgramArguments": [program],
            "RunAtLoad": true,
            "KeepAlive": ["SuccessfulExit": false], // 从菜单正常退出时不重启
            "LimitLoadToSessionType": "Aqua",
            "ProcessType": "Interactive",
        ]
    }

    @discardableResult
    private static func launchctl(_ arguments: [String]) -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        process.arguments = arguments
        do {
            try process.run()
            process.waitUntilExit()
            return process.terminationStatus
        } catch {
            Log.write("执行 launchctl 失败：\(error.localizedDescription)")
            return -1
        }
    }
}
