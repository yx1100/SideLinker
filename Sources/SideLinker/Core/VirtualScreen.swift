import CoreGraphics
import Foundation
import CGPrivate

/// 占位屏显示规格：支持默认初始规格，以及按已连接的 iPad 实时分辨率自适应匹配
struct DummyDisplaySpec: Equatable, Sendable {
    let pixelWidth: Int
    let pixelHeight: Int
    let hiDPI: Bool
    let refreshRate: Int
    let sizeInMillimeters: CGSize

    /// 盲开机初始占位屏规格（4:3，先激活系统图形管线）
    static let initial = DummyDisplaySpec(
        pixelWidth: 2048,
        pixelHeight: 1536,
        hiDPI: false,
        refreshRate: 60,
        sizeInMillimeters: CGSize(width: 2048.0 / 132.0 * 25.4, height: 1536.0 / 132.0 * 25.4)
    )

    var descriptionText: String {
        "\(pixelWidth)×\(pixelHeight) (\(hiDPI ? "HiDPI" : "1x") · \(refreshRate)Hz)"
    }

    func matchesResolution(_ other: DummyDisplaySpec) -> Bool {
        pixelWidth == other.pixelWidth
            && pixelHeight == other.pixelHeight
            && hiDPI == other.hiDPI
            && refreshRate == other.refreshRate
    }

    func asPreset() -> DisplayPreset {
        DisplayPreset(
            id: "dummy-\(pixelWidth)x\(pixelHeight)-\(hiDPI ? "2x" : "1x")-\(refreshRate)",
            name: "SideLinker 占位屏",
            width: pixelWidth,
            height: pixelHeight,
            hiDPI: hiDPI,
            refreshRate: refreshRate,
            ppi: 264,
            category: .custom
        )
    }

    /// 根据已连接 iPad 显示器的真实模式和物理尺寸，生成像素 1:1 对齐的占位屏规格
    static func matching(mode: DisplayModeSnapshot, physicalSizeMM: CGSize) -> DummyDisplaySpec? {
        guard mode.pixelWidth >= DisplayPreset.minDimension,
              mode.pixelHeight >= DisplayPreset.minDimension else {
            return nil
        }
        // 向下取偶数保证 CGVirtualDisplay 与 HiDPI 2x 正常创建
        let evenWidth = mode.pixelWidth & ~1
        let evenHeight = mode.pixelHeight & ~1
        let rate = mode.refreshMilliHz >= 100_000 ? 120 : 60
        let validPhysicalSize = physicalSizeMM.width > 10 && physicalSizeMM.height > 10
        let sizeMM = validPhysicalSize
            ? physicalSizeMM
            : CGSize(width: Double(evenWidth) / 264.0 * 25.4, height: Double(evenHeight) / 264.0 * 25.4)
        return DummyDisplaySpec(
            pixelWidth: evenWidth,
            pixelHeight: evenHeight,
            hiDPI: mode.isHiDPI,
            refreshRate: rate,
            sizeInMillimeters: sizeMM
        )
    }
}

/// 本 App 创建的虚拟屏：对象存活期间显示器存在，释放即消失
final class VirtualScreen: @unchecked Sendable {
    enum Role: UInt32 {
        case remote = 1
        case dummy = 2
    }

    private static let callbackQueue = DispatchQueue(label: "sidelinker.virtual-display")
    private let display: CGVirtualDisplay
    let serialNum: UInt32
    var id: CGDirectDisplayID { display.displayID }

    /// 按用途与参数生成稳定的 32 位非零序列号；热切换时传入 avoidingSerial 避免同参数虚拟屏撞号
    static func stableSerialNumber(
        role: Role,
        width: UInt32,
        height: UInt32,
        hiDPI: Bool,
        refreshRate: Int,
        avoidingSerial: UInt32? = nil
    ) -> UInt32 {
        let seed = "role=\(role.rawValue);w=\(width);h=\(height);hiDPI=\(hiDPI ? 1 : 0);hz=\(refreshRate)"
        var hash: UInt32 = 2_166_136_261
        for byte in seed.utf8 {
            hash ^= UInt32(byte)
            hash &*= 16_777_619
        }
        let candidate: UInt32 = hash == 0 ? 1 : hash
        if let avoidingSerial, candidate == avoidingSerial {
            let adjusted = candidate ^ 1
            return adjusted == 0 ? 2 : adjusted
        }
        return candidate
    }

    convenience init?(
        preset: DisplayPreset,
        name: String = "SideLinker 虚拟显示器",
        role: Role = .remote,
        avoidingSerial: UInt32? = nil
    ) {
        self.init(
            name: name,
            width: UInt32(preset.width),
            height: UInt32(preset.height),
            sizeInMillimeters: CGSize(
                width: Double(preset.width) / preset.ppi * 25.4,
                height: Double(preset.height) / preset.ppi * 25.4
            ),
            hiDPI: preset.hiDPI,
            refreshRate: preset.refreshRate,
            role: role,
            avoidingSerial: avoidingSerial
        )
    }

    convenience init?(name: String, spec: DummyDisplaySpec, role: Role = .dummy) {
        self.init(
            name: name,
            width: UInt32(spec.pixelWidth),
            height: UInt32(spec.pixelHeight),
            sizeInMillimeters: spec.sizeInMillimeters,
            hiDPI: spec.hiDPI,
            refreshRate: spec.refreshRate,
            role: role
        )
    }

    convenience init?(
        name: String,
        width: UInt32,
        height: UInt32,
        ppi: Double,
        hiDPI: Bool = true,
        refreshRate: Int = 60,
        role: Role = .remote
    ) {
        self.init(
            name: name,
            width: width,
            height: height,
            sizeInMillimeters: CGSize(width: Double(width) / ppi * 25.4, height: Double(height) / ppi * 25.4),
            hiDPI: hiDPI,
            refreshRate: refreshRate,
            role: role
        )
    }

    init?(
        name: String,
        width: UInt32,
        height: UInt32,
        sizeInMillimeters: CGSize,
        hiDPI: Bool = true,
        refreshRate: Int = 60,
        role: Role = .remote,
        avoidingSerial: UInt32? = nil
    ) {
        let resolvedSerial = Self.stableSerialNumber(
            role: role,
            width: width,
            height: height,
            hiDPI: hiDPI,
            refreshRate: refreshRate,
            avoidingSerial: avoidingSerial
        )
        let descriptor = CGVirtualDisplayDescriptor()
        descriptor.setDispatchQueue(Self.callbackQueue)
        descriptor.name = name
        descriptor.maxPixelsWide = width
        descriptor.maxPixelsHigh = height
        descriptor.sizeInMillimeters = sizeInMillimeters
        descriptor.vendorID = 0x5344
        descriptor.productID = role.rawValue
        descriptor.serialNum = resolvedSerial
        guard let display = CGVirtualDisplay(descriptor: descriptor) else { return nil }

        let primarySettings = Self.makeSettings(width: width, height: height, hiDPI: hiDPI, refreshRate: refreshRate)
        if !display.apply(primarySettings) {
            // 若高刷模式被系统拒绝，回退为标准 60Hz 再应用一次
            guard refreshRate != 60 else { return nil }
            Log.write("虚拟显示器不支持 \(refreshRate)Hz，回退到 60Hz")
            let fallbackSettings = Self.makeSettings(width: width, height: height, hiDPI: hiDPI, refreshRate: 60)
            guard display.apply(fallbackSettings) else { return nil }
        }
        self.serialNum = resolvedSerial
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
