import Foundation
import Darwin

enum RemoteSessionEvent: Equatable, Sendable {
    case connected
    case disconnected
}

/// 远程软件只负责报告会话事件，虚拟单屏的状态与显示配置仍由虚拟单屏控制器统一控制
protocol RemoteSessionWatcher: AnyObject {
    var providerName: String { get }
    var onEvent: ((RemoteSessionEvent) -> Void)? { get set }
    func start()
}

/// 按行解析 CrossDesk 的明确会话事件，保留跨读取边界的半行
struct CrossDeskLogParser {
    static let connectedMarker = "Requested display and system idle-sleep inhibition for screen sharing"
    static let disconnectedMarker = "Last remote controller disconnected; recovering privacy"

    private var partialLine = Data()

    static func event(forLine line: String) -> RemoteSessionEvent? {
        if line.contains(connectedMarker) { return .connected }
        if line.contains(disconnectedMarker) { return .disconnected }
        return nil
    }

    mutating func append(_ chunk: Data) -> [RemoteSessionEvent] {
        partialLine.append(chunk)
        var events: [RemoteSessionEvent] = []
        var lineStart = partialLine.startIndex
        while let newline = partialLine[lineStart...].firstIndex(of: 0x0A) {
            let line = String(decoding: partialLine[lineStart..<newline], as: UTF8.self)
            if let event = Self.event(forLine: line) { events.append(event) }
            lineStart = partialLine.index(after: newline)
        }
        if lineStart > partialLine.startIndex {
            partialLine.removeSubrange(partialLine.startIndex..<lineStart)
        }
        return events
    }
}

/// 只在首次成功打开文件后定位 EOF；文件身份变化或缩小时从新文件开头读取
struct CrossDeskLogCursor {
    enum Action: Equatable {
        case initialize
        case reset
        case append
    }

    private var initialized = false
    private var fileNumber: UInt64 = 0
    private(set) var offset: UInt64 = 0

    mutating func plan(fileNumber: UInt64, size: UInt64) -> Action {
        guard initialized else {
            initialized = true
            self.fileNumber = fileNumber
            offset = size
            return .initialize
        }
        if self.fileNumber != fileNumber || offset > size {
            self.fileNumber = fileNumber
            offset = 0
            return .reset
        }
        return .append
    }

    mutating func advance(by bytes: Int) {
        offset += UInt64(bytes)
    }
}

/// 断连后给快速重连留宽限期；重复断连事件不延长等待，重连或手动操作会取消
struct RemoteRestoreSchedule {
    let grace: TimeInterval
    private(set) var restoreAt: Date?

    mutating func disconnected(remoteEnabled: Bool, now: Date) {
        guard remoteEnabled, restoreAt == nil else { return }
        restoreAt = now + grace
    }

    mutating func connected() {
        restoreAt = nil
    }

    mutating func cancel() {
        restoreAt = nil
    }

    mutating func due(now: Date) -> Bool {
        guard let restoreAt, now >= restoreAt else { return false }
        self.restoreAt = nil
        return true
    }
}

/// 从文件末尾开始监听 CrossDesk 日志，避免启动时重放历史断连；文件轮换后从新文件开头继续
final class CrossDeskLogWatcher: RemoteSessionWatcher {
    static let defaultLogURL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Logs/CrossDesk/crossdesk.log")

    let providerName = "CrossDesk"
    var onEvent: ((RemoteSessionEvent) -> Void)?

    private let logURL: URL
    private let interval: TimeInterval
    private let queue = DispatchQueue(label: "sidelinker.crossdesk-log")
    private var timer: DispatchSourceTimer?
    private var parser = CrossDeskLogParser()
    private var cursor = CrossDeskLogCursor()
    private var started = false

    init(logURL: URL = CrossDeskLogWatcher.defaultLogURL, interval: TimeInterval = 1) {
        self.logURL = logURL
        self.interval = interval
    }

    func start() {
        queue.async { [self] in
            guard !self.started else { return }
            self.started = true
            self.poll()

            let timer = DispatchSource.makeTimerSource(queue: self.queue)
            timer.schedule(deadline: .now() + self.interval, repeating: self.interval)
            timer.setEventHandler { [weak self] in self?.poll() }
            self.timer = timer
            timer.resume()
        }
    }

    deinit {
        timer?.cancel()
    }

    private func attributes(of handle: FileHandle) throws -> (number: UInt64, size: UInt64) {
        var info = stat()
        guard fstat(handle.fileDescriptor, &info) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        return (UInt64(info.st_ino), UInt64(info.st_size))
    }

    private func poll() {
        do {
            // 先打开再读取句柄身份；路径即使在之后轮换，本次读取仍属于同一文件
            let handle = try FileHandle(forReadingFrom: logURL)
            defer { try? handle.close() }
            let attributes = try attributes(of: handle)
            switch cursor.plan(fileNumber: attributes.number, size: attributes.size) {
            case .initialize:
                return
            case .reset:
                parser = CrossDeskLogParser()
            case .append:
                break
            }
            guard attributes.size > cursor.offset else { return }

            try handle.seek(toOffset: cursor.offset)
            let chunk = try handle.read(upToCount: 1024 * 1024) ?? Data()
            cursor.advance(by: chunk.count)
            for event in parser.append(chunk) {
                DispatchQueue.main.async {
                    self.onEvent?(event)
                }
            }
        } catch {
            // 文件可能在轮换途中暂时不可读，保留游标并在下一次轮询重试
        }
    }
}
