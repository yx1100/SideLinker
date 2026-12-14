import Foundation
import IOKit.pwr_mgt

/// 原生 IOKit 电源断言保护：在便携随航或虚拟单屏开启期间防止系统自动息屏导致断连或黑屏卡死
final class SleepGuard {
    private var assertionID: IOPMAssertionID = 0
    private(set) var isHolding = false

    deinit {
        release()
    }

    func update(shouldHold: Bool, reason: String) {
        if shouldHold {
            acquireIfNeeded(reason: reason)
        } else {
            release()
        }
    }

    private func acquireIfNeeded(reason: String) {
        guard !isHolding else { return }
        var id: IOPMAssertionID = 0
        let status = IOPMAssertionCreateWithName(
            kIOPMAssertPreventUserIdleDisplaySleep as CFString,
            IOPMAssertionLevel(kIOPMAssertionLevelOn),
            reason as CFString,
            &id
        )
        if status == kIOReturnSuccess {
            assertionID = id
            isHolding = true
            Log.write("已开启防息屏保护（\(reason)）")
        } else {
            Log.write("创建防息屏断言失败：\(status)")
        }
    }

    func release() {
        guard isHolding else { return }
        let status = IOPMAssertionRelease(assertionID)
        if status != kIOReturnSuccess {
            Log.write("释放防息屏断言返回错误：\(status)")
        } else {
            Log.write("已释放防息屏保护")
        }
        assertionID = 0
        isHolding = false
    }
}
