import AppKit
import Foundation

// ============================================================
// 性能诊断用的合成数据
//
// 只在启动参数带 `--seed-heavy` 时写进 `--store-root` 指定的临时目录，
// **绝不碰用户的真实历史**。用途：复现"预览长文/大图之后内存涨上去"的场景，
// 手头的历史往往是些短文本，量不出问题来。
// ============================================================

enum PerfFixtures {

    /// 历史条数上限。真实用户的历史动辄几百条，而"面板视图树有多大"完全取决
    /// 于这个数字 —— 探针里只塞 3 条大内容时，拆树回收差值是 0.8MB，
    /// 结论会被严重低估。所以这里按真实规模造：短文本 + 小图共 500 条。
    private static let itemLimit = 800
    private static let textCount = 400
    private static let imageCount = 100

    static func seed(into root: URL) {
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let store = ClipStore(root: root)

        // ── 1. 大文本：2 万行、约 1 MB ──
        var lines: [String] = []
        lines.reserveCapacity(20_000)
        for index in 1...10_000 {
            lines.append("第 \(index) 行 · 一些用来撑长度的正文内容 abcdefghijklmnop")
        }
        let bigText = lines.joined(separator: "\n")
        _ = store.insert(ClipboardWatcher.textItem(bigText), maxItems: itemLimit)

        // ── 2. 富文本：带粗体/颜色的 2000 段 ──
        let richText = String(repeating: "富文本段落，带粗体与颜色。\n", count: 1_000)
        var richItem = ClipboardWatcher.textItem(richText)
        let attributed = NSMutableAttributedString(string: richText)
        let full = NSRange(location: 0, length: attributed.length)
        attributed.addAttribute(.font, value: NSFont.boldSystemFont(ofSize: 13), range: full)
        attributed.addAttribute(.foregroundColor, value: NSColor.systemBlue, range: full)
        if let rtf = try? attributed.data(from: full,
                                          documentAttributes: [.documentType: NSAttributedString.DocumentType.rtf]) {
            let name = "\(richItem.hash).rtf"
            try? store.writeBlob(data: rtf, name: name)
            richItem.rtfBlobName = name
        }
        _ = store.insert(richItem, maxItems: itemLimit)

        // ── 3. 大图：3000×2000 ──
        if let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 2400, pixelsHigh: 1600,
                                      bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                      isPlanar: false, colorSpaceName: .deviceRGB,
                                      bytesPerRow: 0, bitsPerPixel: 0) {
            NSGraphicsContext.saveGraphicsState()
            if let context = NSGraphicsContext(bitmapImageRep: rep) {
                NSGraphicsContext.current = context
                NSColor.systemIndigo.setFill()
                NSRect(x: 0, y: 0, width: 2400, height: 1600).fill()
                // 加点噪声让 PNG 不至于压缩成几十 KB：更接近真实截图
                NSColor.white.withAlphaComponent(0.6).setFill()
                for index in stride(from: 0, to: 2400, by: 7) {
                    NSRect(x: index, y: 0, width: 2, height: 1600).fill()
                }
            }
            NSGraphicsContext.restoreGraphicsState()
            if let png = rep.representation(using: .png, properties: [:]) {
                if let item = ClipboardWatcher.imageItem(png: png, store: store) {
                    _ = store.insert(item, maxItems: itemLimit)
                }
            }
        }

        // ── 4. 400 条短文本：模拟真实历史规模 ──
        // 真实历史里绝大多数是这种一两行的短文本，每行一条 —— 它们决定了
        // 面板列表要建多少个视图。来源应用名随机轮转，让列表里图标/文案有变化
        // （全一样的行会被 SwiftUI 复用得很彻底，量出来的内存反而偏小）。
        let apps = ["Safari", "Finder", "Xcode", "Terminal", "微信", "Notes"]
        for index in 1...textCount {
            var item = ClipboardWatcher.textItem("第 \(index) 条样本文本，用来把历史撑到真实规模。")
            item.sourceAppName = apps[index % apps.count]
            item.sourceBundleID = "com.diag.sample\(index % apps.count)"
            item.createdAt = Date().addingTimeInterval(TimeInterval(-index * 60))
            _ = store.insert(item, maxItems: itemLimit)
        }

        // ── 5. 100 张 240×160 小图：列表缩略图的内存大头 ──
        // 缩略图是列表里唯一会解码成位图的元素，几百条历史里如果有几十张图，
        // 光缩略图就能占几十 MB —— 拆树时要看的正是这部分能不能一起还回去。
        for index in 1...imageCount {
            let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 240, pixelsHigh: 160,
                                       bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                       isPlanar: false, colorSpaceName: .deviceRGB,
                                       bytesPerRow: 0, bitsPerPixel: 0)
            guard let rep else { break }
            NSGraphicsContext.saveGraphicsState()
            if let context = NSGraphicsContext(bitmapImageRep: rep) {
                NSGraphicsContext.current = context
                // 色相按 index 铺满一圈：第一版用 index % 12，结果 100 张里同色同条纹的
                // 被 ClipStore 的 hash 去重掉 88 张，只剩 12 张 —— 测缓存上限时数据量根本不够。
                NSColor(hue: CGFloat(index) / CGFloat(imageCount),
                        saturation: 0.55, brightness: 0.9, alpha: 1).setFill()
                NSRect(x: 0, y: 0, width: 240, height: 160).fill()
                NSColor.white.withAlphaComponent(0.5).setFill()
                // 条纹起点按 index 递进，保证每张的像素内容都不同
                for step in stride(from: index % 24, to: 240, by: 12 + index % 7) {
                    NSRect(x: step, y: 0, width: 3, height: 160).fill()
                }
            }
            NSGraphicsContext.restoreGraphicsState()
            guard let png = rep.representation(using: .png, properties: [:]) else { break }
            if var item = ClipboardWatcher.imageItem(png: png, store: store) {
                item.sourceAppName = "截图"
                item.createdAt = Date().addingTimeInterval(TimeInterval(-index * 90))
                _ = store.insert(item, maxItems: itemLimit)
            }
        }

        store.save()
        FileHandle.standardError.write(Data("已生成诊断数据：\(store.items.count) 条 @ \(root.path)\n".utf8))
    }
}
