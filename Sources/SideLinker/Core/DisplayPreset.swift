import Foundation

enum DisplayCategory: String, Codable, Hashable, CaseIterable, Sendable {
    case ipad = "iPad"
    case mac = "Mac / 电脑"
    case iphone = "iPhone"
    case custom = "自定义"
}

/// 虚拟单屏可用的显示预设（Mac / 电脑、iPad、iPhone 及自定义）
struct DisplayPreset: Codable, Hashable, Identifiable, Sendable {
    let id: String
    let name: String
    let width: Int
    let height: Int
    let hiDPI: Bool
    let refreshRate: Int
    let ppi: Double
    let category: DisplayCategory

    var isCustom: Bool { category == .custom }
    var logicalWidth: Int { hiDPI ? width / 2 : width }
    var logicalHeight: Int { hiDPI ? height / 2 : height }
    var resolutionText: String { "\(width) × \(height)" }
    var badgeText: String { "\(hiDPI ? "HiDPI" : "1x") · \(refreshRate)Hz" }
    var orientationText: String { height > width ? "竖屏" : "横屏" }
    var summary: String {
        let dirSuffix = height > width ? " · 竖屏" : ""
        return "\(name) · \(resolutionText) (\(badgeText)\(dirSuffix))"
    }

    /// 按指定横竖屏方向返回对应尺寸的预设；保持 id 不变便于状态对比，仅交换宽高
    func oriented(portrait: Bool) -> DisplayPreset {
        let isCurrentlyPortrait = height > width
        guard isCurrentlyPortrait != portrait else { return self }
        return DisplayPreset(
            id: id,
            name: name,
            width: height,
            height: width,
            hiDPI: hiDPI,
            refreshRate: refreshRate,
            ppi: ppi,
            category: category
        )
    }

    init(
        id: String,
        name: String,
        width: Int,
        height: Int,
        hiDPI: Bool = true,
        refreshRate: Int = 60,
        ppi: Double = 220,
        category: DisplayCategory = .custom
    ) {
        self.id = id
        self.name = name
        self.width = width
        self.height = height
        self.hiDPI = hiDPI
        self.refreshRate = refreshRate
        self.ppi = ppi
        self.category = category
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, width, height, hiDPI, refreshRate, ppi, category, isCustom
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        width = try container.decode(Int.self, forKey: .width)
        height = try container.decode(Int.self, forKey: .height)
        hiDPI = try container.decodeIfPresent(Bool.self, forKey: .hiDPI) ?? true
        refreshRate = try container.decodeIfPresent(Int.self, forKey: .refreshRate) ?? 60
        ppi = try container.decodeIfPresent(Double.self, forKey: .ppi) ?? 220
        if let decodedCategory = try container.decodeIfPresent(DisplayCategory.self, forKey: .category) {
            category = decodedCategory
        } else {
            let legacyCustom = try container.decodeIfPresent(Bool.self, forKey: .isCustom) ?? false
            category = legacyCustom ? .custom : .ipad
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(name, forKey: .name)
        try container.encode(width, forKey: .width)
        try container.encode(height, forKey: .height)
        try container.encode(hiDPI, forKey: .hiDPI)
        try container.encode(refreshRate, forKey: .refreshRate)
        try container.encode(ppi, forKey: .ppi)
        try container.encode(category, forKey: .category)
    }

    static let minDimension = 640
    static let maxDimension = 7680
    static let supportedRefreshRates = [60, 120]

    static let ipadPresets: [DisplayPreset] = [
        DisplayPreset(id: "2752x2064", name: "iPad Pro 13 英寸 (M4)", width: 2752, height: 2064, hiDPI: true, refreshRate: 120, ppi: 264, category: .ipad),
        DisplayPreset(id: "2732x2048", name: "iPad Pro 12.9 英寸 / Air 13 英寸", width: 2732, height: 2048, hiDPI: true, refreshRate: 60, ppi: 264, category: .ipad),
        DisplayPreset(id: "2420x1668", name: "iPad Pro 11 英寸 (M4)", width: 2420, height: 1668, hiDPI: true, refreshRate: 120, ppi: 264, category: .ipad),
        DisplayPreset(id: "2388x1668", name: "iPad Pro 11 英寸 (2018–2022)", width: 2388, height: 1668, hiDPI: true, refreshRate: 120, ppi: 264, category: .ipad),
        DisplayPreset(id: "2360x1640", name: "iPad Air 11 英寸 / iPad 10.9 英寸", width: 2360, height: 1640, hiDPI: true, refreshRate: 60, ppi: 264, category: .ipad),
        DisplayPreset(id: "2316x1512", name: "iPad mini 8.5 英寸", width: 2316, height: 1512, hiDPI: true, refreshRate: 60, ppi: 326, category: .ipad),
        DisplayPreset(id: "2266x1488", name: "iPad mini 8.3 英寸", width: 2266, height: 1488, hiDPI: true, refreshRate: 60, ppi: 326, category: .ipad),
    ]

    static let macPresets: [DisplayPreset] = [
        DisplayPreset(id: "macbook-pro-16", name: "MacBook Pro 16 英寸", width: 3456, height: 2234, hiDPI: true, refreshRate: 120, ppi: 254, category: .mac),
        DisplayPreset(id: "macbook-pro-14", name: "MacBook Pro 14 英寸", width: 3024, height: 1964, hiDPI: true, refreshRate: 120, ppi: 254, category: .mac),
        DisplayPreset(id: "macbook-air-13", name: "MacBook Air 13 英寸", width: 2560, height: 1664, hiDPI: true, refreshRate: 60, ppi: 224, category: .mac),
        DisplayPreset(id: "desktop-4k-hidpi", name: "4K 显示器（HiDPI）", width: 3840, height: 2160, hiDPI: true, refreshRate: 60, ppi: 163, category: .mac),
        DisplayPreset(id: "desktop-2k-1x", name: "2K 显示器（原生 1x）", width: 2560, height: 1440, hiDPI: false, refreshRate: 60, ppi: 109, category: .mac),
        DisplayPreset(id: "laptop-1080p-1x", name: "1080p 笔记本/便携屏（原生 1x）", width: 1920, height: 1080, hiDPI: false, refreshRate: 60, ppi: 141, category: .mac),
    ]

    static let iphonePresets: [DisplayPreset] = [
        DisplayPreset(id: "2670x1878", name: "iPhone Duo（展开内屏）", width: 2670, height: 1878, hiDPI: true, refreshRate: 120, ppi: 326, category: .iphone),
        DisplayPreset(id: "2622x1206", name: "iPhone 17 / Pro 横屏", width: 2622, height: 1206, hiDPI: true, refreshRate: 120, ppi: 460, category: .iphone),
        DisplayPreset(id: "2868x1320", name: "iPhone Pro Max 横屏", width: 2868, height: 1320, hiDPI: true, refreshRate: 120, ppi: 460, category: .iphone),
    ]

    static let allBuiltIn: [DisplayPreset] = ipadPresets + macPresets + iphonePresets
    static let standard = ipadPresets[0]

    static func builtIn(for category: DisplayCategory) -> [DisplayPreset] {
        switch category {
        case .ipad: ipadPresets
        case .mac: macPresets
        case .iphone: iphonePresets
        case .custom: []
        }
    }

    static func from(id: String?, custom: [DisplayPreset] = []) -> DisplayPreset {
        guard let id else { return standard }
        return (allBuiltIn + custom).first { $0.id == id } ?? standard
    }

    enum ValidationError: LocalizedError, Equatable {
        case notInteger, outOfRange, oddDimension
        var errorDescription: String? {
            switch self {
            case .notInteger: "请输入有效的整数像素宽高"
            case .outOfRange: "宽度和高度需在 \(minDimension)–\(maxDimension) 像素之间"
            case .oddDimension: "宽度和高度需为偶数，以确保虚拟显示器与 HiDPI 正常生效"
            }
        }
    }

    /// 校验手动输入的分辨率：需为 640–7680 之间的偶数
    static func validateCustom(
        name: String,
        widthText: String,
        heightText: String,
        hiDPI: Bool = true,
        refreshRate: Int = 60
    ) -> Result<DisplayPreset, ValidationError> {
        let trimmedW = widthText.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedH = heightText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let width = Int(trimmedW), let height = Int(trimmedH) else {
            return .failure(.notInteger)
        }
        guard (minDimension...maxDimension).contains(width), (minDimension...maxDimension).contains(height) else {
            return .failure(.outOfRange)
        }
        guard width.isMultiple(of: 2), height.isMultiple(of: 2) else {
            return .failure(.oddDimension)
        }
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalName = trimmedName.isEmpty ? "自定义" : trimmedName
        let validRate = supportedRefreshRates.contains(refreshRate) ? refreshRate : 60
        return .success(
            DisplayPreset(
                id: "custom-\(UUID().uuidString)",
                name: finalName,
                width: width,
                height: height,
                hiDPI: hiDPI,
                refreshRate: validRate,
                ppi: hiDPI ? 220 : 120,
                category: .custom
            )
        )
    }
}
