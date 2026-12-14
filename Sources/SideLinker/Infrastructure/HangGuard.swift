import Foundation
import Darwin

/// 主线程卡住超过 limit 秒时记日志；若由 launchd 托管则结束进程等待拉起并恢复显示器。
/// 正常退出时 applicationWillTerminate 同步恢复物理屏最多约 35 秒，limit 须大于该阈值。
enum HangGuard {
    private static let queue = DispatchQueue(label: "sidelinker.hang-guard")
    private static var lastBeat = DispatchTime.now() // 仅在 queue 上读写；系统休眠时不递增，唤醒后不会误报
    private static var timer: DispatchSourceTimer?

    static func start(limit: Double = 60) {
        stop()
        let underLaunchd = ProcessInfo.processInfo.environment["XPC_SERVICE_NAME"] == LoginItem.label
        var reported = false
        lastBeat = .now() // 先于计时器赋值，确保与 handler 读取顺序一致
        let source = DispatchSource.makeTimerSource(queue: queue)
        source.schedule(deadline: .now(), repeating: 5)
        source.setEventHandler {
            let nowNs = DispatchTime.now().uptimeNanoseconds
            let beatNs = lastBeat.uptimeNanoseconds
            let stalled = nowNs > beatNs ? Double(nowNs - beatNs) / 1e9 : 0
            if stalled > limit && !reported {
                reported = true
                Log.writeSync("主线程无响应 \(Int(stalled)) 秒" + (underLaunchd ? "，结束进程等待重新启动" : "，未开启登录时启动，无法自动恢复"))
                if underLaunchd { _exit(1) }
            }
            DispatchQueue.main.async {
                queue.async {
                    lastBeat = .now()
                    reported = false
                }
            }
        }
        source.resume()
        timer = source
    }

    static func stop() {
        timer?.cancel()
        timer = nil
    }
}
