import AppKit
import Foundation

// ============================================================
// 触发角：鼠标移进屏幕某个角落就呼出面板
//
// 为什么用轮询 `NSEvent.mouseLocation` 而不是全局鼠标事件监听
// （`addGlobalMonitorForEvents` / CGEventTap）：
//   ① 那两条路都要「辅助功能」授权，而这个应用里授权只服务于"自动粘贴"，
//      用户完全可能不授权（不影响他复制粘贴，只是不替他按 ⌘V）。
//      触发角不该因为一个无关的权限就不工作。
//   ② `NSEvent.mouseLocation` 读的是光标位置，零权限、零事件流开销。
//
// 代价是定时器常驻。所以「关」是真关：`update(corner:)` 会 invalidate，
// 不是让定时器空转然后每次判一次 off。
// ============================================================

/// 四个角 + 关。
///
/// 顺序按用户给的候选清单：关 / 左上 / 右上 / 左下 / 右下。
enum HotCorner: String, Codable, CaseIterable, Identifiable {
    case off
    case topLeft
    case topRight
    case bottomLeft
    case bottomRight

    var id: String { rawValue }

    var title: String {
        switch self {
        case .off:         return "关"
        case .topLeft:     return "左上角"
        case .topRight:    return "右上角"
        case .bottomLeft:  return "左下角"
        case .bottomRight: return "右下角"
        }
    }

    /// 热区边长（pt）。系统触发角几乎贴边，但要求精确到 1pt 会让人"总是擦不到"，
    /// 4pt 是一边能随手命中、一边又不会被"路过屏幕边缘"误触的量。
    static let edge: CGFloat = 4

    /// 点是否落在这个角的触发热区里。
    ///
    /// 坐标系是 `NSScreen.frame` 那套：原点在左下、y 轴朝上，
    /// 所以**顶部是 maxY**。用 `frame` 而不是 `visibleFrame`：
    /// 触发角是"甩到屏幕最边上"，那位置本来就在菜单栏/Dock 的地盘里。
    ///
    /// 先要求点在这块屏附近（放宽 1pt）：只比相对位置的话，把别的屏上的点
    /// 喂进来也会命中 —— 多屏拼接时主屏右上角和副屏左上角本来就挨着，
    /// 不先分清"这块屏"就会在两块屏上都触发。（自检里的"副屏只有 600 高"那条
    /// 就是用来钉住这个前提的。）
    /// 放宽 1pt 而不是用严格 `frame.contains`：屏幕右/上边缘的坐标
    /// 不满足严格的半开区间（`x < maxX`），而"甩到最右上"恰恰落在那里。
    func contains(_ point: NSPoint, in frame: NSRect, edge: CGFloat = HotCorner.edge) -> Bool {
        guard self != .off else { return false }
        guard frame.insetBy(dx: -1, dy: -1).contains(point) else { return false }
        switch self {
        case .off:
            return false
        case .topLeft:
            return point.x <= frame.minX + edge && point.y >= frame.maxY - edge
        case .topRight:
            return point.x >= frame.maxX - edge && point.y >= frame.maxY - edge
        case .bottomLeft:
            return point.x <= frame.minX + edge && point.y <= frame.minY + edge
        case .bottomRight:
            return point.x >= frame.maxX - edge && point.y <= frame.minY + edge
        }
    }

    /// 是否命中了**任意一块**屏幕的这个角。
    /// 多显示器时按屏幕各判各的 —— 副屏的左上角也是"屏幕的左上角"，
    /// 用户设了左上角就该在每块屏上都能用。
    func isHit(by point: NSPoint, screens: [NSScreen]) -> Bool {
        screens.contains { contains(point, in: $0.frame) }
    }
}

@MainActor
final class HotCornerWatcher {

    /// 轮询间隔。0.15 秒 ≈ 一次光标移动的采样率下限：
    /// 人把鼠标甩到角落再停住，停留远超过这个时间；再慢（0.3s+）就会觉得"要等一下"。
    static let tickInterval: TimeInterval = 0.15

    private var timer: Timer?
    private var corner: HotCorner = .off
    /// 已经在这个角落里触发过了。鼠标不离开角落就不再触发 ——
    /// 否则光标留在角落不动会按 tick 频率反复呼出。
    private var armed = true

    private let isPanelVisible: () -> Bool
    private let trigger: () -> Void

    init(isPanelVisible: @escaping () -> Bool, trigger: @escaping () -> Void) {
        self.isPanelVisible = isPanelVisible
        self.trigger = trigger
    }

    /// 当前生效的角（诊断用：确认设置真的同步过来了）。
    var activeCorner: HotCorner { corner }

    /// 设置里改了触发角就走这里。传 `.off` 会真的把定时器停掉。
    func update(corner newCorner: HotCorner) {
        guard newCorner != corner else { return }
        corner = newCorner
        armed = true
        if newCorner == .off {
            timer?.invalidate()
            timer = nil
        } else if timer == nil {
            start()
        }
    }

    private func start() {
        let timer = Timer(timeInterval: Self.tickInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        // .common：拖窗口、开菜单时默认模式会暂停定时器，那段时间触发角等于失灵
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    /// 只给诊断用：定时器真的在按 tickInterval 跑吗（App Nap 会把它降频）。
    var isRunning: Bool { timer != nil }
    /// 诊断用：累计 tick 次数。
    private(set) var tickCount = 0
    /// 诊断用：每次 tick 的实际间隔（秒）。App Nap 降频时这里会明显大于 tickInterval。
    var onTickInterval: ((TimeInterval) -> Void)?
    private var lastTickAt: CFAbsoluteTime = 0

    private func tick() {
        let now = CFAbsoluteTimeGetCurrent()
        if lastTickAt > 0 { onTickInterval?(now - lastTickAt) }
        lastTickAt = now
        tickCount += 1

        let point = NSEvent.mouseLocation
        guard corner.isHit(by: point, screens: NSScreen.screens) else {
            // 不在任何角落：重新武装，等下一次进入
            armed = true
            return
        }
        guard armed else { return }
        armed = false
        // 拖着东西经过角落不算"想呼出"：拖拽时用户的手是在半空中找落点，
        // 这时弹面板只会把正在拖的内容丢掉。
        guard NSEvent.pressedMouseButtons == 0 else { return }
        // 面板已经在台上就别再"呼出"一次：show() 会重置分类/搜索和选中项，
        // 用户填了一半的搜索框会被清空。
        guard !isPanelVisible() else { return }
        trigger()
    }
}
