import AppKit
import CoreGraphics
import Foundation

// ============================================================
// dmg 安装引导背景图生成器
//
//   swift Tools/dmg-background.swift <输出png> <应用显示名> [宽 高]
//
// 产出 dmg 窗口的底图：标题「将 XXX 拖到“应用程序”文件夹」+ 虚线箭头 +
// 底部那句「首次打开若被系统拦截…」。图标位置不画在图里——那由 Finder
// 的 .DS_Store 决定（Tools/make-dmg.sh），图里只画箭头指向它们该在的地方。
//
// 🔴 几何是**硬约定**：图中的 ICON_LEFT / ICON_RIGHT / ICON_CENTER_Y
// 必须与 make-dmg.sh 里传给 Finder 的 position 一致，改一边就得改另一边，
// 否则箭头会指到空白处。所以这三个数用大写常量写在最前面，两边对得上。
//
// 出 2x 图：dmg 窗口在 Retina 上按点绘制，1x 图会被拉模糊。
// ============================================================

/// 窗口内容区尺寸（点）。必须与 make-dmg.sh 的 WINDOW_W / WINDOW_H 一致。
let windowWidth: CGFloat = 640
let windowHeight: CGFloat = 400

/// 左侧 app 图标的中心点（内容区坐标，原点左上，y 向下）。
let iconLeft: CGPoint = CGPoint(x: 168, y: 214)
/// 右侧「应用程序」文件夹图标的中心点。
let iconRight: CGPoint = CGPoint(x: 472, y: 214)
/// 图标边长（点）。必须与 make-dmg.sh 的 ICON_SIZE 一致——箭头端点是按
/// 这个值算出来的，两边不一致箭头就会压在图标上或离得太远。
let iconSide: CGFloat = 100

let arguments = CommandLine.arguments
guard arguments.count >= 3 else {
    FileHandle.standardError.write(Data("用法：swift dmg-background.swift <输出png> <应用显示名>\n".utf8))
    exit(2)
}
let outputPath = arguments[1]
/// 标题里用的名字。给「BoxMusic」这种英文名时用拉丁字形，给中文名时用苹方，
/// 两种都走同一套排版，不按语言分支。
let displayName = arguments[2]

let scale: CGFloat = 2
let pixelWidth = Int(windowWidth * scale)
let pixelHeight = Int(windowHeight * scale)

guard let context = CGContext(data: nil,
                              width: pixelWidth,
                              height: pixelHeight,
                              bitsPerComponent: 8,
                              bytesPerRow: 0,
                              space: CGColorSpace(name: CGColorSpace.sRGB)!,
                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
    FileHandle.standardError.write(Data("建不出绘图上下文\n".utf8))
    exit(1)
}

// 用「左上角为原点、y 向下」的坐标系，和 Finder 的 position 口径对齐。
// 不翻的话每画一个元素都要自己算 windowHeight - y，错一次就整体偏。
context.translateBy(x: 0, y: CGFloat(pixelHeight))
context.scaleBy(x: scale, y: -scale)

let nsContext = NSGraphicsContext(cgContext: context, flipped: true)
NSGraphicsContext.current = nsContext

// ── 背景 ────────────────────────────────────────────────────
// 纯白。1.0.42 之前是上白下浅灰蓝的渐变，用户要求「底色改为白色」——
// 渐变在浅色模式下发灰，跟访达窗口本身的白底不搭；纯白反而让
// 图标和虚线箭头成为唯一的视觉重心。
// 保留了整幅填充：不填的话画布透明，某些系统版本会透出访达的灰底。
NSColor.white.setFill()
NSRect(x: 0, y: 0, width: windowWidth, height: windowHeight).fill()

// ── 标题 ────────────────────────────────────────────────────
let titleColor = NSColor(srgbRed: 0.106, green: 0.110, blue: 0.122, alpha: 1)
let titleFont = NSFont(name: "PingFangSC-Semibold", size: 21)
    ?? NSFont.systemFont(ofSize: 21, weight: .semibold)
let title = "将 \(displayName) 拖到“应用程序”文件夹"
let titleAttrs: [NSAttributedString.Key: Any] = [
    .font: titleFont,
    .foregroundColor: titleColor,
    // 中文字距略放开一点，密排的大字看着发闷
    .kern: 0.3,
]
let titleSize = title.size(withAttributes: titleAttrs)
title.draw(at: NSPoint(x: (windowWidth - titleSize.width) / 2, y: 74 - titleSize.height / 2),
           withAttributes: titleAttrs)

// ── 虚线弧箭头 ──────────────────────────────────────────────
// 从 app 图标右侧起、指向文件夹图标左侧，向上拱。用二次贝塞尔而不是直线：
// 直线会被两个图标的文字标签夹住，看着像连字符。
// 两端按 iconSide 算，不写死像素值 —— 改图标大小箭头要跟着挪。
let arrowColor = NSColor(srgbRed: 0.086, green: 0.706, blue: 0.643, alpha: 1)
let start = CGPoint(x: iconLeft.x + iconSide / 2 + 8, y: iconLeft.y - 6)
let end = CGPoint(x: iconRight.x - iconSide / 2 - 12, y: iconRight.y - 6)
let control = CGPoint(x: (start.x + end.x) / 2, y: min(start.y, end.y) - 42)

context.saveGState()
let dashes: [CGFloat] = [0.1, 9]
context.setLineDash(phase: 0, lengths: dashes)
context.setStrokeColor(arrowColor.cgColor)
context.setLineWidth(3.2)
context.setLineCap(.round)
context.move(to: start)
context.addQuadCurve(to: end, control: control)
context.strokePath()
context.restoreGState()

// 箭头尖：沿终点切线方向算，两条短边各偏 34°。跟着曲线走比画三角形耐看，
// 也不会有填充边缘的锯齿。
let tangent = CGPoint(x: end.x - control.x, y: end.y - control.y)
let tangentLength = max(0.001, sqrt(tangent.x * tangent.x + tangent.y * tangent.y))
let angle = atan2(tangent.y / tangentLength, tangent.x / tangentLength)
let headLength: CGFloat = 13
let spread: CGFloat = .pi * 34 / 180
context.setLineDash(phase: 0, lengths: [])
context.setStrokeColor(arrowColor.cgColor)
context.setLineWidth(3.2)
context.setLineCap(.round)
for sign in [CGFloat(-1), CGFloat(1)] {
    let a = angle + .pi + sign * spread
    context.move(to: end)
    context.addLine(to: CGPoint(x: end.x + headLength * cos(a), y: end.y + headLength * sin(a)))
}
context.strokePath()

// ── 底部提示 ────────────────────────────────────────────────
// 第一句是大家真正会卡住的地方（Gatekeeper 拦下、双击打不开），
// 把它写在窗口里，比塞进 README 有效得多。
// 位置先在 366 试过，离下边缘只剩 20 点、看着要掉出去，提到 352；
// 用户又要求「再上移 10」，落到 342（图里是 20 像素，因为是 2x）。
let hintColor = NSColor(srgbRed: 0.380, green: 0.388, blue: 0.412, alpha: 1)
let hintFont = NSFont(name: "PingFangSC-Regular", size: 11.5)
    ?? NSFont.systemFont(ofSize: 11.5)
let hint = "首次打开若被系统拦截：系统设置 → 隐私与安全性 → 仍要打开"
let hintAttrs: [NSAttributedString.Key: Any] = [.font: hintFont, .foregroundColor: hintColor]
let hintSize = hint.size(withAttributes: hintAttrs)
hint.draw(at: NSPoint(x: (windowWidth - hintSize.width) / 2, y: windowHeight - 58),
          withAttributes: hintAttrs)

NSGraphicsContext.current = nil

guard let image = context.makeImage() else {
    FileHandle.standardError.write(Data("出不了图\n".utf8))
    exit(1)
}

// 🔴 必须把「点尺寸」标成窗口大小，不能直接把 1280×800 的位图存出去。
// 访达铺背景图是按**点**画的：PNG 里没有 DPI 时它按 72dpi 理解，
// 1280×800 的图就被当成 1280×800 点，塞进 640×428 的窗口里只剩左上角
// 一块（标题被右边缘切掉、箭头整个看不见）。
// 把 rep.size 设成 640×400，存出来的 PNG 就带 144dpi，这正是 2x 该有的
// 样子：按点铺满窗口，按像素保持清晰。
let bitmap = NSBitmapImageRep(cgImage: image)
bitmap.size = NSSize(width: windowWidth, height: windowHeight)
guard let data = bitmap.representation(using: .png, properties: [:]) else {
    FileHandle.standardError.write(Data("PNG 编码失败\n".utf8))
    exit(1)
}
do {
    try data.write(to: URL(fileURLWithPath: outputPath))
} catch {
    FileHandle.standardError.write(Data("写不进 \(outputPath)：\(error)\n".utf8))
    exit(1)
}
print("背景图：\(outputPath)（\(pixelWidth)×\(pixelHeight) 像素 / \(Int(windowWidth))×\(Int(windowHeight)) 点）")
// 顺手把屏幕逻辑高度带出去：.DS_Store 的窗口 y 是**左下角为原点**的，
// 要把"距顶 160 点"换算成它，就得知道屏幕多高。调用方（make-dmg.sh）
// 解析这一行，拿不到就用 1107 兜底。
print("SCREEN_H=\(Int(NSScreen.main?.frame.height ?? 1107))")
