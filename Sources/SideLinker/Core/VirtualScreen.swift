import CoreGraphics
import Foundation
import CGPrivate

/// 本 App 创建的虚拟屏：对象存活期间显示器存在，释放即消失
final class VirtualScreen: @unchecked Sendable {
    enum Role: UInt32 {
        case remote = 1
        case dummy = 2
    }

    private static let callbackQueue = DispatchQueue(label: "sidelinker.virtual-display")
    private let display: CGVirtualDisplay
    var id: CGDirectDisplayID { display.displayID }

    /// 按用途与参数生成稳定的 32 位非零序列号，避免每次重建虚拟屏都被系统视为新显示器而堆积窗口/排列记录
    static func stableSerialNumber(
        role: Role,
        width: UInt32,
        height: UInt32,
        hiDPI: Bool,
        refreshRate: Int
    ) -> UInt32 {
        let seed = "role=\(role.rawValue);w=\(width);h=\(height);hiDPI=\(hiDPI ? 1 : 0);hz=\(refreshRate)"
        var hash: UInt32 = 2_166_136_261
        for byte in seed.utf8 {
            hash ^= UInt32(byte)
            hash &*= 16_777_619
        }
        return hash == 0 ? 1 : hash
    }

    convenience init?(preset: DisplayPreset, name: String = "SideLinker 虚拟显示器", role: Role = .remote) {
        self.init(
            name: name,
            width: UInt32(preset.width),
            height: UInt32(preset.height),
            ppi: preset.ppi,
            hiDPI: preset.hiDPI,
            refreshRate: preset.refreshRate,
            role: role
        )
    }

    init?(
        name: String,
        width: UInt32,
        height: UInt32,
        ppi: Double,
        hiDPI: Bool = true,
        refreshRate: Int = 60,
        role: Role = .remote
    ) {
        let descriptor = CGVirtualDisplayDescriptor()
        descriptor.setDispatchQueue(Self.callbackQueue)
        descriptor.name = name
        descriptor.maxPixelsWide = width
        descriptor.maxPixelsHigh = height
        descriptor.sizeInMillimeters = CGSize(width: Double(width) / ppi * 25.4, height: Double(height) / ppi * 25.4)
        descriptor.vendorID = 0x5344
        descriptor.productID = role.rawValue
        descriptor.serialNum = Self.stableSerialNumber(
            role: role,
            width: width,
            height: height,
            hiDPI: hiDPI,
            refreshRate: refreshRate
        )
        guard let display = CGVirtualDisplay(descriptor: descriptor) else { return nil }

        let primarySettings = Self.makeSettings(width: width, height: height, hiDPI: hiDPI, refreshRate: refreshRate)
        if !display.apply(primarySettings) {
            // 若高刷模式被系统拒绝，回退为标准 60Hz 再应用一次
            guard refreshRate != 60 else { return nil }
            Log.write("虚拟显示器不支持 \(refreshRate)Hz，回退到 60Hz")
            let fallbackSettings = Self.makeSettings(width: width, height: height, hiDPI: hiDPI, refreshRate: 60)
            guard display.apply(fallbackSettings) else { return nil }
        }
        self.display = display
    }

    private static func makeSettings(width: UInt32, height: UInt32, hiDPI: Bool, refreshRate: Int) -> CGVirtualDisplaySettings {
        let settings = CGVirtualDisplaySettings()
        settings.hiDPI = hiDPI ? 1 : 0
        var rates = [Double(refreshRate)]
        if refreshRate != 60 { rates.append(60) }

        var modes: [CGVirtualDisplayMode] = []
        for rate in rates {
            modes.append(CGVirtualDisplayMode(width: width, height: height, refreshRate: rate))
            if hiDPI {
                // 同时给出逻辑一半尺寸，系统才会提供「像素不变、界面放大一倍」的 HiDPI 模式
                modes.append(CGVirtualDisplayMode(width: width / 2, height: height / 2, refreshRate: rate))
            }
        }
        settings.modes = modes
        return settings
    }
}
