import Foundation
import os

/// 异步轮转文件日志器，可注入路径以便测试隔离
final class FileLogWriter: @unchecked Sendable {
    let url: URL
    private let maxBytes: Int
    private let queue = DispatchQueue(label: "sidelinker.log")
    private let formatter: DateFormatter

    init(url: URL, maxBytes: Int = 1_000_000) {
        self.url = url
        self.maxBytes = maxBytes
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        self.formatter = formatter
    }

    func writeAsync(_ text: String, now: Date = Date()) {
        queue.async { [self] in
            self.appendLine("\(self.formatter.string(from: now)) \(text)\n")
        }
    }

    func writeSync(_ text: String, now: Date = Date()) {
        queue.sync { [self] in
            self.appendLine("\(self.formatter.string(from: now)) \(text)\n")
        }
    }

    func flushSync() {
        queue.sync {}
    }

    private func appendLine(_ line: String) {
        let dir = url.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let size = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? Int ?? 0
        if size > maxBytes {
            let old = url.deletingPathExtension().appendingPathExtension("old.log")
            try? FileManager.default.removeItem(at: old)
            try? FileManager.default.moveItem(at: url, to: old)
        }
        guard let handle = try? FileHandle(forWritingTo: url) else {
            try? Data(line.utf8).write(to: url)
            return
        }
        handle.seekToEndOfFile()
        handle.write(Data(line.utf8))
        try? handle.close()
    }
}

/// 运行日志：同时输出到系统统一日志与 ~/Library/Logs/SideLinker.log（可在「控制台」App 中查看）
enum Log {
    static let url = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Logs/SideLinker.log")
    private static let logger = Logger(subsystem: "com.yx1100.sidelinker", category: "app")
    private static let writer = FileLogWriter(url: url)

    static func write(_ text: String) {
        logger.notice("\(text, privacy: .public)")
        writer.writeAsync(text)
    }

    /// 进程退出或主线程卡死强退前调用，确保最后一条日志落盘
    static func writeSync(_ text: String) {
        logger.error("\(text, privacy: .public)")
        writer.writeSync(text)
    }

    static func flushSync() {
        writer.flushSync()
    }
}
