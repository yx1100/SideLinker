import XCTest
@testable import SideLinker

final class SideLinkerTests: XCTestCase {
    func testScreenSizeLookupAndPresets() {
        XCTAssertEqual(ScreenSize.from(id: nil), ScreenSize.standard)
        XCTAssertEqual(ScreenSize.from(id: "unknown"), ScreenSize.standard)
        XCTAssertEqual(ScreenSize.from(id: "2420x1668").name, "iPad Pro 11 英寸")
        XCTAssertEqual(ScreenSize.from(id: "2316x1512").name, "iPad mini 8.5 英寸")
        XCTAssertEqual(ScreenSize.from(id: "2670x1878").name, "iPhone Duo（展开内屏）")

        let custom = ScreenSize(id: "custom-1", name: "便携屏", width: 2560, height: 1600, isCustom: true)
        XCTAssertEqual(ScreenSize.from(id: "custom-1", custom: [custom]), custom)
    }

    func testCustomScreenSizeValidation() {
        if case .failure(let err) = ScreenSize.validateCustom(name: "test", widthText: "abc", heightText: "1600") {
            XCTAssertEqual(err, .notInteger)
        } else {
            XCTFail("Expected notInteger")
        }

        if case .failure(let err) = ScreenSize.validateCustom(name: "test", widthText: "500", heightText: "1600") {
            XCTAssertEqual(err, .outOfRange)
        } else {
            XCTFail("Expected outOfRange")
        }

        if case .failure(let err) = ScreenSize.validateCustom(name: "test", widthText: "2561", heightText: "1600") {
            XCTAssertEqual(err, .oddDimension)
        } else {
            XCTFail("Expected oddDimension")
        }

        if case .success(let size) = ScreenSize.validateCustom(name: "   ", widthText: " 2560 ", heightText: " 1600 ") {
            XCTAssertEqual(size.name, "自定义")
            XCTAssertEqual(size.width, 2560)
            XCTAssertEqual(size.height, 1600)
            XCTAssertTrue(size.isCustom)
            XCTAssertTrue(size.id.hasPrefix("custom-"))
        } else {
            XCTFail("Expected success")
        }
    }

    func testConcurrentLogWrites() {
        let group = DispatchGroup()
        for i in 0..<20 {
            group.enter()
            DispatchQueue.global().async {
                Log.write("测试并发日志 \(i)")
                group.leave()
            }
        }
        XCTAssertEqual(group.wait(timeout: .now() + 5), .success)
    }

    func testDisplayModeMatchingAndFallbackSelection() {
        let p32kDefault = DisplayModeSnapshot(id: 53, width: 1920, height: 1080, pixelWidth: 3840, pixelHeight: 2160, refreshMilliHz: 144_000)
        let p32kScaled144 = DisplayModeSnapshot(id: 73, width: 2560, height: 1440, pixelWidth: 5120, pixelHeight: 2880, refreshMilliHz: 144_000)
        let p32kScaled144LoDPI = DisplayModeSnapshot(id: 74, width: 2560, height: 1440, pixelWidth: 2560, pixelHeight: 1440, refreshMilliHz: 144_000)
        let p32kScaled60 = DisplayModeSnapshot(id: 77, width: 2560, height: 1440, pixelWidth: 5120, pixelHeight: 2880, refreshMilliHz: 60_000)

        let savedRow = Displays.encodeRow(id: 1, origin: .zero, mode: p32kScaled144)
        XCTAssertTrue(Displays.modeMatches(current: p32kScaled144, row: savedRow))
        XCTAssertFalse(Displays.modeMatches(current: p32kDefault, row: savedRow))
        XCTAssertFalse(Displays.modeMatches(current: p32kScaled144LoDPI, row: savedRow))

        // 1. 正常命中 modeID=73
        let candidates1 = [(p32kDefault, true), (p32kScaled144LoDPI, true), (p32kScaled60, true), (p32kScaled144, true)]
        XCTAssertEqual(Displays.selectBestModeIndex(in: candidates1, for: savedRow), 3)

        // 2. 若重连后 modeID 编号发生变化（73 -> 99），仍能按 2560x1440 HiDPI @ 144Hz 精准匹配而非退回 LoDPI 或 60Hz
        let renumbered = DisplayModeSnapshot(id: 99, width: 2560, height: 1440, pixelWidth: 5120, pixelHeight: 2880, refreshMilliHz: 144_000)
        let candidates2 = [(p32kDefault, true), (p32kScaled144LoDPI, true), (p32kScaled60, true), (renumbered, true)]
        XCTAssertEqual(Displays.selectBestModeIndex(in: candidates2, for: savedRow), 3)
        XCTAssertTrue(Displays.modeMatches(current: renumbered, row: savedRow))

        // 3. 兼容旧版 4 元素格式 [id, x, y, modeID]
        let legacyRow = [1, 0, 0, 73]
        XCTAssertEqual(Displays.selectBestModeIndex(in: candidates1, for: legacyRow), 3)
        XCTAssertTrue(Displays.modeMatches(current: p32kScaled144, row: legacyRow))
        XCTAssertFalse(Displays.modeMatches(current: p32kDefault, row: legacyRow))
    }

    func testReenableAfterDeferredRestoreReappliesSingleScreen() {
        XCTAssertTrue(VirtualSingleScreenPolicy.shouldEnter(enabled: true, hasScreen: true, needsReapply: true))
        XCTAssertTrue(VirtualSingleScreenPolicy.shouldEnter(enabled: true, hasScreen: false, needsReapply: false))
        XCTAssertFalse(VirtualSingleScreenPolicy.shouldEnter(enabled: true, hasScreen: true, needsReapply: false))
        XCTAssertFalse(VirtualSingleScreenPolicy.shouldEnter(enabled: false, hasScreen: true, needsReapply: true))
    }

    func testLockedRestoreWaitsForEverySavedDisplay() {
        XCTAssertTrue(Displays.shouldDeferRestore(savedIDs: [1, 2], onlineIDs: [1], isLocked: true))
        XCTAssertTrue(Displays.shouldDeferRestore(savedIDs: [1, 2], onlineIDs: [], isLocked: true))
        XCTAssertFalse(Displays.shouldDeferRestore(savedIDs: [1, 2], onlineIDs: [1, 2], isLocked: true))
        XCTAssertFalse(Displays.shouldDeferRestore(savedIDs: [1, 2], onlineIDs: [1], isLocked: false))
        XCTAssertFalse(Displays.shouldDeferRestore(savedIDs: [], onlineIDs: [], isLocked: true))
    }

    func testPostRestoreGuardReappliesOnceAndExpires() {
        let t = Date()
        let mode1440 = DisplayModeSnapshot(id: 73, width: 2560, height: 1440, pixelWidth: 5120, pixelHeight: 2880, refreshMilliHz: 144_000)
        let row = Displays.encodeRow(id: 1, origin: .zero, mode: mode1440)
        var guardState = PostRestoreGuard(rows: [row], now: t)

        XCTAssertEqual(guardState.evaluate(locked: true, hasMismatch: false, now: t), .wait)
        XCTAssertEqual(guardState.evaluate(locked: false, hasMismatch: true, now: t + 1), .reapply)
        XCTAssertEqual(guardState.evaluate(locked: false, hasMismatch: true, now: t + 2), .wait)
        XCTAssertEqual(guardState.evaluate(locked: false, hasMismatch: false, now: t + 4), .wait)
        XCTAssertEqual(guardState.evaluate(locked: false, hasMismatch: false, now: t + 7), .clear)

        var emptyGuard = PostRestoreGuard(rows: [], now: t)
        XCTAssertEqual(emptyGuard.evaluate(locked: false, hasMismatch: false, now: t), .clear)
    }
}
