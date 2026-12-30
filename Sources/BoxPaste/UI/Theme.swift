import AppKit
import SwiftUI

// ============================================================
// 外观常量与应用图标取用
// ============================================================

enum Theme {
    static let panelCorner: CGFloat = 16
    static let cardCorner: CGFloat = 10
    static let cardCornerSmall: CGFloat = 8
    static let contentPadding: CGFloat = 12
    static let rowSpacing: CGFloat = 6
    static let cardPadding: CGFloat = 10
    static let gridMinCard: CGFloat = 118

    /// 各类型的强调色：只用在类型徽标与色块上，不铺大面积。
    /// 大面积上色会让"剪贴板"这种信息密度高的列表变得吵。
    static func accent(for kind: ClipKind) -> Color {
        switch kind {
        case .text:  return Color(nsColor: .systemGray)
        case .link:  return Color(nsColor: .systemBlue)
        case .color: return Color(nsColor: .systemOrange)
        case .image: return Color(nsColor: .systemTeal)
        case .file:  return Color(nsColor: .systemIndigo)
        }
    }

    static let selectionStroke = Color.accentColor
    static let cardBorder = Color.primary.opacity(0.07)
    static let hoverFill = Color.primary.opacity(0.05)
    static let selectionFill = Color.accentColor.opacity(0.10)

    /// 分类标签的激活态：实心强调色 + 白字。
    /// 为什么不用上面那个 10% 的 selectionFill：标签是横着排的一串，
    /// 要的是一眼看出"现在停在哪一格"，实心底才够醒目；
    /// 而列表选中行必须淡一些，否则整片背景压过正文。
    static let activeTagFill = Color.accentColor
    static let activeTagText = Color.white

    /// 置顶标记（行尾图钉 / 网格角 / 简洁列表右侧那个小图钉）的颜色。
    /// 原先是系统橙，用户 2026-12-30 指定改蓝：和激活标签用同一个强调色，
    /// 面板里所有"被标记/被激活"的东西落在同一色系，不额外引入第三种颜色。
    static let pinAccent = Color.accentColor
}

/// 应用图标（来源应用 / 文件）取用与缓存。
/// NSWorkspace 每次取图标都会去问 LaunchServices，列表滚动时反复调用会明显卡，
/// 所以按 bundle id / 路径缓存。
///
/// 🔴 缓存必须有上限：原来是两个 `[String: NSImage]` 字典，**永不淘汰**。
/// 来源应用还好（bundle id 就那么几十个），但文件路径是无上限的 ——
/// 常复制文件的人几千个路径进来，每个图标的 NSImage 都永久留着，
/// 属于"数据只有几 KB、内存却在涨"的那种隐性泄漏。
/// 现在换成 NSCache，按**解码后的位图字节**计费（口径与 ThumbnailCache 一致：
/// 按文件/压缩字节算会低估十倍，淘汰就永远不触发）。
enum AppIcons {
    // 非 private：自检要断言这两个上限还在，防止有人改回无上限字典。
    static let bundleCache: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 64          // 正常机器上的来源应用远不到这个数
        cache.totalCostLimit = 8 * 1024 * 1024
        return cache
    }()

    static let fileCache: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        // 一屏文件图标十几个，128 足够覆盖回看范围
        cache.countLimit = 128
        cache.totalCostLimit = 16 * 1024 * 1024
        return cache
    }()

    static func icon(forBundleID bundleID: String) -> NSImage? {
        if let hit = bundleCache.object(forKey: bundleID as NSString) { return hit }
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else { return nil }
        let image = NSWorkspace.shared.icon(forFile: url.path)
        bundleCache.setObject(image, forKey: bundleID as NSString,
                              cost: ThumbnailCache.bitmapBytes(of: image))
        return image
    }

    static func icon(forFile path: String) -> NSImage {
        if let hit = fileCache.object(forKey: path as NSString) { return hit }
        let image = NSWorkspace.shared.icon(forFile: path)
        fileCache.setObject(image, forKey: path as NSString,
                            cost: ThumbnailCache.bitmapBytes(of: image))
        return image
    }

    /// 通用应用的兜底图标
    static let genericApp: NSImage = NSWorkspace.shared.icon(for: .application)
}
