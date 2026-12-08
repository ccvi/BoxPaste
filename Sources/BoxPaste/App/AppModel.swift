import AppKit
import Combine
import Foundation

// ============================================================
// 全局状态中枢
//
// 界面（面板、预览、设置）都只跟它说话；它再去指挥仓库、监听器、热键。
// 需要反向操作窗口的地方（关面板、开设置、切 Dock 策略）走回调而不是
// 直接持有控制器，免得 AppModel ↔ 窗口控制器 互相强引用成环。
// ============================================================

@MainActor
final class AppModel: ObservableObject {

    // ── 数据 ─────────────────────────────────────────────────

    @Published private(set) var items: [ClipItem] = []
    @Published var query: String = "" {
        didSet { if query != oldValue { ensureValidSelection() } }
    }
    @Published var selectedCategoryID: UUID? = nil {
        didSet { if selectedCategoryID != oldValue { ensureValidSelection() } }
    }
    @Published var viewMode: ViewMode = .rich
    @Published var selectedID: UUID? {
        didSet { if selectedID != oldValue { isPreviewing = false } }
    }
    @Published var isPreviewing = false {
        // 预览是独立窗口（800×500 居中），显隐由 PanelController 接这个回调去开合。
        // 放在 didSet 里而不是让视图监听，是为了保证"任何路径改的 isPreviewing
        // 都同步到窗口"——空格、Esc、×、删除条目，路径有好几条。
        didSet {
            if oldValue != isPreviewing {
                onPreviewVisibilityChanged?(isPreviewing)
                touchActivity()
            }
        }
    }
    @Published var searchFocused = false
    @Published var showsShortcutHelp = false
    /// 面板顶部的一行提示（授权提醒、删除撤销等），几秒后自动消失
    @Published var hint: String?
    @Published var statusMessage: String?
    /// 菜单栏图标是否真的被系统摆上了菜单栏（nil = 还没核对）。
    /// macOS 26 上"创建成功"和"看得见"是两件事，所以这个状态得单独拿出来给设置页显示。
    @Published var menuBarItemPlaced: Bool?
    /// 辅助功能授权状态（实时）。设置页用它渲染状态行：
    /// 不用这个中间值的话，行内容只在窗口重开时重算，用户勾完授权回来
    /// 看到的还是"未授权"，会以为授权没生效（实测踩过）。
    @Published private(set) var accessibilityGranted = Paster.isAccessibilityTrusted
    /// 隐私模式：暂停记录剪贴板。会话级状态，重启默认恢复记录。
    @Published private(set) var isPaused = false
    /// 多选批量操作：⌘单击逐个勾选，工具条上做批量删除/收藏。
    @Published var multiSelection: Set<UUID> = []
    /// 批量粘贴队列。面板这时已经收起，驱动方只能是模型自己 ——
    /// 放在视图里等着随面板一起销毁就等于半路断掉。
    private var batchPasteQueue: [ClipItem] = []
    private var batchPasteTotal = 0
    private var batchPasteDone = 0
    private var batchPasteRunning = false

    let store: ClipStore
    let prefs: PreferencesStore
    let watcher: ClipboardWatcher

    // ── 反向操作回调（由 AppDelegate 装配）─────────────────────

    var onRequestHidePanel: (() -> Void)?
    var onRequestShowPanel: (() -> Void)?
    var onRequestShowSettings: (() -> Void)?
    /// 状态栏图标翻转
    var onCopyFeedback: (() -> Void)?
    /// 状态栏图标状态变化（暂停/恢复记录）后重绘
    var onIconStateChanged: (() -> Void)?
    /// 预览开关（true = 开）。由 PanelController 接管独立预览窗的显隐。
    var onPreviewVisibilityChanged: ((Bool) -> Void)?
    /// 粘贴前把焦点还给"上一个外部应用"
    var onReactivatePreviousApp: (() -> Void)?
    /// 粘贴目标（上一个外部应用）。AppDelegate 把 panel.pasteTarget 接过来，
    /// 发 ⌘V 前用来确认焦点真的切回目标了。
    var pasteTargetProvider: (() -> NSRunningApplication?)?

    private var hintTask: DispatchWorkItem?
    private var undoStack: [[ClipItem]] = []
    /// 保留期清扫定时器（30 分钟一次）。常驻应用可能几周不重启，
    /// 只在启动时清的话用户永远看不到"到期就消失"。
    private var expiryTimer: Timer?
    private var accessibilityObserver: NSObjectProtocol?
    /// 触发角轮询器。`.off` 时它的定时器是停的（没有空转开销）。
    private var hotCornerWatcher: HotCornerWatcher?
    /// 诊断用：让 `--hot-corner-probe` 能读到 tick 频率与当前生效的角
    var hotCornerDiagnostics: HotCornerWatcher? { hotCornerWatcher }
    /// 历史是否已从磁盘装载完成。没装载完之前**不许** save()——
    /// 否则空仓库会把磁盘上的真实历史整个覆盖掉。
    private var historyLoaded = false
    /// 面板是否可见。收起时 refresh 只记脏、不发布 items：
    /// 隐藏窗口里的 SwiftUI 收到 @Published 变化照样会重算整棵列表，
    /// 复制频繁时就是纯烧 CPU（见 refresh / panelDidShow）。
    /// 读开放给 AppDelegate：自动重启要靠它判断"用户是不是正在看"
    private(set) var isPanelVisible = false
    private var itemsDirty = false
    /// 条目版本号：派生结果（过滤/分区/平铺）缓存的失效依据
    private var itemsVersion = 0

    /// 搜索索引：hash → 已小写化的 haystack。条目变化时增量维护，
    /// 搜索时只做 contains，不再每次重建字符串。
    private var searchIndex: [String: String] = [:]
    /// 索引里记录的来源应用名：复制同一内容换了应用时要刷新那一条的索引
    private var indexAppName: [String: String] = [:]

    /// 派生结果的缓存键：查询词 + 分类 + 条目版本
    private struct FilterKey: Equatable {
        var query: String
        var category: UUID?
        var version: Int
    }
    private var cachedFilterKey: FilterKey?
    private var cachedFiltered: [ClipItem] = []
    private var cachedSectionsKey: FilterKey?
    private var cachedSections: [DisplaySection] = []
    private var cachedFlatKey: FilterKey?
    private var cachedFlat: [ClipItem] = []
    /// 分类角标计数：每次 refresh 算一次，而不是每个标签重绘都扫一遍全表
    private var categoryCounts: [UUID: Int] = [:]

    var appVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0.0"
    }

    // ── 预览 ─────────────────────────────────────────────────

    /// 主动关闭预览（× / 删除条目 / Esc 都走这里，别直接写 `isPreviewing = false`）。
    ///
    /// 🔴 `didSet` 只在**值真的变了**时才跑。一旦模型这侧已经是 false
    /// （选中项变化时被顺手清掉、或某条路径先清了模型却没把窗口收掉），
    /// 再赋一次 false 就是空操作 —— 窗口还在台上、× 点了毫无反应，
    /// 用户看到的就是"有时候翻译完，右上角关不掉"。
    /// 所以值没变时也要补一次通知，让窗口控制器无论如何收一次。
    func closePreview() {
        if isPreviewing {
            isPreviewing = false          // didSet 会通知窗口收起
        } else {
            DiagLog.append("关闭预览：模型已是 false，补一次收起通知（窗口与模型脱节）")
            onPreviewVisibilityChanged?(false)
        }
    }

    // ── 生命周期 ─────────────────────────────────────────────

    /// prefs 用 optional 而不是 `= PreferencesStore()`：默认参数表达式在**调用方**
    /// 的隔离上下文里求值，而 PreferencesStore 是 @MainActor 的，编译期就不让过。
    /// 传 nil 时在 init 体里（主 isolate 上）再建，语义一样。
    init(store: ClipStore = ClipStore(), prefs: PreferencesStore? = nil) {
        self.store = store
        self.prefs = prefs ?? PreferencesStore()
        self.watcher = ClipboardWatcher(store: store)
    }

    func bootstrap() {
        // ① 先把不依赖历史的装配做完：热键、授权监听、设置回调。
        //    面板在历史装载完成前也能打开（列表短暂为空，装载完自动补上）。
        viewMode = prefs.value.defaultView

        watcher.onCapture = { [weak self] item in
            self?.handleCapture(item)
        }

        prefs.didChange = { [weak self] old, new in
            self?.applyPreferences(from: old, to: new)
        }

        // 触发角：读光标位置判定，不需要辅助功能授权（理由见 HotCorner.swift）。
        // 放在 didChange 之后建，改设置时才有地方接得住。
        let corner = HotCornerWatcher(
            isPanelVisible: { [weak self] in self?.isPanelVisible ?? false },
            trigger: { [weak self] in
                // 再判一次可见：toggle 的语义是"开关"，而触发角只该负责"开"，
                // 万一将来有别的路径改了可见性，这里也不会把面板关掉。
                guard let self, !self.isPanelVisible else { return }
                self.onRequestShowPanel?()
            }
        )
        corner.update(corner: prefs.value.hotCorner)
        hotCornerWatcher = corner

        // TCC 在辅助功能清单变化时会发这个分布式通知。
        // 靠它把授权状态行实时点亮：用户切到系统设置勾完授权回来，
        // 不重开设置窗口也能立刻看到"已授权"。
        accessibilityObserver = DistributedNotificationCenter.default.addObserver(
            forName: Paster.accessibilityChangedNotice, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.refreshAccessibilityStatus(announce: true)
            }
        }
        // 通知不是百分之百可靠（个别系统版本不发），设个 3 秒的兜底轮询。
        // 状态没变化时写 @Published 会因 Equatable 拦截而不触发重绘，成本可以忽略。
        let poll = Timer(timeInterval: 3, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.refreshAccessibilityStatus(announce: false)
            }
        }
        RunLoop.main.add(poll, forMode: .common)

        // 保留期清扫：到期是「天」级的事，30 分钟一次足够；
        // 间隔短了只是白扫一遍 items，间隔长了用户会觉得"到期了怎么还在"。
        let expiry = Timer(timeInterval: 1800, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.purgeExpired(announce: false) }
        }
        RunLoop.main.add(expiry, forMode: .common)
        expiryTimer = expiry

        // ② 历史装载放后台：条数多时解码有几十毫秒级开销，不该挡在启动路径上。
        //    读盘是纯函数（ClipStore.readItems），后台跑完回主线程赋值。
        // ③ 监听器等装载完成再启动：启动时"补收当前剪贴板"要落在真实历史上，
        //    不能先收进空仓库、再被装载结果整个覆盖。
        let root = store.root
        Task.detached(priority: .userInitiated) { [weak self] in
            let loaded = ClipStore.readItems(root: root)
            await MainActor.run { self?.historyDidLoad(loaded) }
        }
    }

    /// 后台装载完成：装数、收敛上限、补装监听器。见 bootstrap 的顺序注释。
    private func historyDidLoad(_ loaded: [ClipItem]) {
        store.applyLoaded(loaded)
        // 万一装载完成前就往空仓库塞了东西（呼出即拖入这种毫秒级窗口），
        // 按 hash 去重拼回去，别让用户拖的那条凭空消失。
        for pending in store.items where loaded.contains(where: { $0.hash == pending.hash }) == false {
            store.insert(pending, maxItems: prefs.value.maxItems)
        }
        historyLoaded = true
        store.enforceLimit(prefs.value.maxItems)

        // 启动时对账一次磁盘：老版本漏删 / 进程被杀在半路留下的孤儿 blob，
        // 没有任何条目引用它们，只能这样反推出来。条目为空时不做（见函数注释）。
        if !store.items.isEmpty {
            let swept = store.collectOrphanBlobs()
            if swept.count > 0 {
                DiagLog.append("启动对账：清理孤儿 blob \(swept.count) 个 · \(Support.humanByteCount(swept.bytes))")
            }
        }
        refresh()
        // 启动时按保留期清一次：应用可能几周没重启，光等定时器会漏
        purgeExpired(announce: false)

        watcher.captureRichText = prefs.value.captureRichText
        watcher.paused = isPaused
        watcher.start(interval: prefs.value.pollInterval,
                      ignoreConcealed: prefs.value.ignoreConcealed)
    }

    /// 重新读一次授权状态；变了就更新（驱动设置页重绘）并给一句确认提示。
    func refreshAccessibilityStatus(announce: Bool) {
        let now = Paster.isAccessibilityTrusted
        guard now != accessibilityGranted else { return }
        accessibilityGranted = now
        if announce {
            showHint(now ? "辅助功能授权成功，回车 / 双击即可自动粘贴"
                         : "辅助功能授权已撤销，自动粘贴降级为手动 ⌘V",
                     seconds: 5)
        }
    }

    func shutdown() {
        if let accessibilityObserver {
            DistributedNotificationCenter.default.removeObserver(accessibilityObserver)
        }
        expiryTimer?.invalidate()
        expiryTimer = nil
        watcher.stop()
        // 历史还没装载完就退出（启动即杀）时绝不能 save：
        // 空仓库写下去等于把磁盘上的真实历史清空。
        if historyLoaded { store.save() }
    }

    private func applyPreferences(from old: Preferences, to new: Preferences) {
        if old.pollInterval != new.pollInterval || old.ignoreConcealed != new.ignoreConcealed {
            watcher.updateInterval(new.pollInterval, ignoreConcealed: new.ignoreConcealed)
        }
        if old.hotCorner != new.hotCorner {
            hotCornerWatcher?.update(corner: new.hotCorner)
        }
        if old.captureRichText != new.captureRichText {
            // 菜单栏开关走的也是这条路：改偏好 → didChange → 这里同步给监听器
            watcher.captureRichText = new.captureRichText
        }
        if old.shortcuts != new.shortcuts {
            registerGlobalHotKeys()
        }
        if old.hideDockIcon != new.hideDockIcon {
            DiagLog.append("Dock 策略：hideDockIcon=\(new.hideDockIcon)")
            NSApp.setActivationPolicy(new.hideDockIcon ? .accessory : .regular)
        }
        if old.launchAtLogin != new.launchAtLogin {
            DiagLog.append("launchAtLogin \(old.launchAtLogin)→\(new.launchAtLogin)")
            do {
                try LoginItem.setEnabled(new.launchAtLogin)
                DiagLog.append("LaunchAgent 写入 ✓ exists=\(LoginItem.isEnabled)")
            } catch {
                // 失败要留痕：开关弹回这类问题没日志只能瞎猜（用户实测踩过）
                DiagLog.append("LaunchAgent 写入 ✗：\(error)")
                statusMessage = error.localizedDescription
                // 写失败就把开关拨回去，别让界面显示一个没生效的状态
                prefs.value.launchAtLogin = LoginItem.isEnabled
            }
        }
        if old.maxItems != new.maxItems {
            store.enforceLimit(new.maxItems)
            store.save()
            refresh()
        }
        if old.maxAgeDays != new.maxAgeDays {
            // 用户刚把保留期改短：立刻清一次，别等他下次启动才看到效果
            purgeExpired(announce: true)
        }
        if old.categories != new.categories {
            // 分类规则变了 → 过滤/分区结果与角标计数都失效
            itemsVersion &+= 1
            invalidateFilterCache()
            categoryCounts = [:]
            objectWillChange.send()
        }
    }

    func registerGlobalHotKeys() {
        // 每次全量替换：改一个键位也要把旧的注销掉，否则 RegisterEventHotKey
        // 会因为"键位已被占用"失败。整批传进去，避免两次调用互相清空。
        let entries: [(spec: KeySpec, action: @MainActor () -> Void)] = [
            (prefs.value.spec(for: .recallPanel), { [weak self] in self?.onRequestShowPanel?() }),
            (prefs.value.spec(for: .openSettings), { [weak self] in self?.onRequestShowSettings?() }),
        ]
        let failed = HotKeyCenter.shared.replaceAll(with: entries)
        if let first = failed.first {
            statusMessage = "全局热键 \(first.display) 注册失败（可能被别的应用占用或与另一个动作重复），请在设置里换一个"
        } else {
            statusMessage = nil
        }
    }

    // ── 采集 ─────────────────────────────────────────────────

    private func handleCapture(_ item: ClipItem) {
        // 装载完成之前不收：此时 store 还是空仓库，insert + save 会把磁盘上的
        // 真实历史覆盖成一条。监听器本来就在装载后才启动（historyDidLoad），
        // 这里是给"面板抢先呼出触发 pollNow"兜底。
        guard historyLoaded else { return }
        // 有新内容进来 = 用户正在用，自动重启要重新等 30 秒
        touchActivity()
        let outcome = store.insert(item, maxItems: prefs.value.maxItems)
        store.save()
        refresh()

        // 去重命中的也反馈：用户刚按了 ⌘C，本来就该有"收到了"的回应
        SoundFeedback.playCopyFeedback(enabled: prefs.value.playSound,
                                             soundName: prefs.value.feedbackSound)
        if prefs.value.animateStatusIcon { onCopyFeedback?() }
        _ = outcome

        // 面板开着的时候自动跳到最新那条吗？不跳。
        // 用户正在翻历史、挑一条要粘贴，这时候选择被抢走是最烦人的交互。
    }

    // ── 过滤 / 分区 ──────────────────────────────────────────

    /// 「收藏」分类的 id。它 1.0.14 起是内置分类，id 跨版本稳定
    /// （见 Category.favoritesID），直接用常量——按名字找会在用户
    /// 给内置分类改名后失效。只用于"清空数据时保留收藏条目"；
    /// 面板默认落在「全部」（用户指定）。
    var defaultCategoryID: UUID? {
        guard prefs.value.categories.contains(where: { $0.id == Category.favoritesID }) else { return nil }
        return Category.favoritesID
    }

    var filteredItems: [ClipItem] {
        let key = filterKey()
        if key == cachedFilterKey { return cachedFiltered }

        let category = prefs.value.category(id: selectedCategoryID)
        let tokens = query
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .split(separator: " ")
            .map(String.init)

        let result = items.filter { item in
            if let category {
                let hit = ContentClassifier.categoryIDs(for: item, in: [category]).contains(category.id)
                if !hit { return false }
            }
            guard !tokens.isEmpty else { return true }
            // 多个词是 AND：剪贴板搜索经常是"我记得里面有 A 和 B"
            // haystack 预先小写化并缓存（见 searchIndex）：每敲一个字符
            // 都重新拼接 + lowercased 全部条目，是打字卡顿的真正来源。
            let haystack = searchIndex[item.hash] ?? Self.haystack(item)
            return tokens.allSatisfy { haystack.contains($0) }
        }
        cachedFilterKey = key
        cachedFiltered = result
        return result
    }

    /// 列表分区：只有**搜索**时才给不分区的平铺列表（用户要的是搜索结果）；
    /// 只选了分类（比如默认落在「收藏」）时保持"已置顶 + 按天归档"——
    /// 收藏是常驻视图，没有日期分组就没法定位"那条是哪天存的"。
    var sections: [DisplaySection] {
        let key = filterKey()
        if key == cachedSectionsKey { return cachedSections }

        let visible = filteredItems
        let hasSearch = !query.trimmingCharacters(in: .whitespaces).isEmpty
        var result: [DisplaySection] = []
        if hasSearch {
            result = [DisplaySection(title: "", items: visible)]
        } else {
            let pinned = visible.filter(\.pinned)
            if !pinned.isEmpty {
                result.append(DisplaySection(title: "已置顶", items: pinned))
            }
            let unpinned = visible.filter { !$0.pinned }
            var buckets: [String: [ClipItem]] = [:]
            var order: [String] = []
            for item in unpinned {
                let title = Support.dayTitle(item.createdAt)
                if buckets[title] == nil { order.append(title) }
                buckets[title, default: []].append(item)
            }
            for title in order {
                result.append(DisplaySection(title: title, items: buckets[title] ?? []))
            }
        }
        cachedSectionsKey = key
        cachedSections = result
        return result
    }

    var flatVisibleItems: [ClipItem] {
        let key = filterKey()
        if key == cachedFlatKey { return cachedFlat }
        let flat = sections.flatMap(\.items)
        cachedFlatKey = key
        cachedFlat = flat
        return flat
    }

    var selectedItem: ClipItem? {
        guard let selectedID else { return nil }
        return items.first { $0.id == selectedID }
    }

    var selectedIndex: Int? {
        guard let selectedID else { return nil }
        return flatVisibleItems.firstIndex { $0.id == selectedID }
    }

    var countSummary: String {
        let visible = flatVisibleItems.count
        if query.isEmpty && selectedCategoryID == nil {
            return "共 \(visible) 项"
        }
        return "\(visible) / \(items.count) 项"
    }

    func ensureValidSelection() {
        let visible = flatVisibleItems
        if let selectedID, visible.contains(where: { $0.id == selectedID }) { return }
        selectedID = visible.first?.id
        isPreviewing = false
    }

    func refresh() {
        // 面板收着时只记脏：列表没人看，发布 items 只会让隐藏窗口里的
        // SwiftUI 白算一遍（复制频繁时这条省的是实打实的后台 CPU）。
        guard isPanelVisible else {
            itemsDirty = true
            return
        }
        applyItems()
    }

    /// 真正把仓库内容装进 @Published 并刷新派生缓存。
    private func applyItems() {
        items = store.items
        itemsVersion &+= 1
        updateSearchIndex()
        rebuildCategoryCounts()
        invalidateFilterCache()
        itemsDirty = false
        if selectedID == nil || !items.contains(where: { $0.id == selectedID }) {
            ensureValidSelection()
        }
    }

    /// 面板打开/收起时由 PanelController 通知。
    func panelDidShow() {
        isPanelVisible = true
        touchActivity()
        // 面板被重新叫出来 = 用户不想继续批量粘了（见 cancelBatchPaste）
        cancelBatchPaste()
        // 慢速轮询期间复制的内容不能等到下一拍：立刻补扫一次。
        // 但装载完成前不能扫（空仓库会被当成真历史落盘），等 historyDidLoad 补。
        watcher.setActive(true)
        if historyLoaded { watcher.pollNow() }
        if itemsDirty || items.isEmpty {
            applyItems()
        } else {
            ensureValidSelection()
        }
        // 用户可能是隔了几天才重新打开面板：这时候比定时器更需要立刻清一次
        purgeExpired(announce: false)
    }

    func panelDidHide() {
        isPanelVisible = false
        touchActivity()
        watcher.setActive(false)
    }

    // ── 空闲判定（自动重启用）────────────────────────────────
    //
    // 「空闲」= 用户没在跟这个应用互动：面板收起、没开预览、也没新内容进来。
    // 自动重启只在真正静下来的时候动手，否则会把用户正在翻的列表抽走。

    /// 最近一次用户活动的时间戳
    private(set) var lastActivityAt = Date()

    /// 上一次捕获到的内容时间（handleCapture 里刷新）
    func touchActivity() {
        lastActivityAt = Date()
    }

    private func invalidateFilterCache() {
        cachedFilterKey = nil
        cachedSectionsKey = nil
        cachedFlatKey = nil
    }

    private func filterKey() -> FilterKey {
        FilterKey(query: query, category: selectedCategoryID, version: itemsVersion)
    }

    /// 参与搜索的正文（小写化）。文件条目把文件名也纳入，搜文件名能命中。
    static func haystack(_ item: ClipItem) -> String {
        (item.searchableText + "\n" + (item.sourceAppName ?? "") + "\n" + item.kind.title).lowercased()
    }

    private func updateSearchIndex() {
        let hashes = Set(items.map(\.hash))
        // 集合变了（新增/删除/上限淘汰）：整表重建，顺带清掉过期条目
        if searchIndex.count != hashes.count || !hashes.isSubset(of: Set(searchIndex.keys)) {
            var index: [String: String] = [:]
            var apps: [String: String] = [:]
            index.reserveCapacity(items.count)
            apps.reserveCapacity(items.count)
            for item in items {
                index[item.hash] = Self.haystack(item)
                apps[item.hash] = item.sourceAppName ?? ""
            }
            searchIndex = index
            indexAppName = apps
            return
        }
        // 集合没变：只补「来源应用换过」的那几条（同一内容在别的应用里又复制了一次）
        for item in items where indexAppName[item.hash] != (item.sourceAppName ?? "") {
            searchIndex[item.hash] = Self.haystack(item)
            indexAppName[item.hash] = item.sourceAppName ?? ""
        }
    }

    private func rebuildCategoryCounts() {
        var counts: [UUID: Int] = [:]
        for category in prefs.value.categories {
            counts[category.id] = items.reduce(0) { partial, item in
                partial + (ContentClassifier.categoryIDs(for: item, in: [category]).contains(category.id) ? 1 : 0)
            }
        }
        categoryCounts = counts
    }

    // ── 选择移动 ─────────────────────────────────────────────

    /// 键盘导航把选中项挪出可视区时，列表要滚一下跟过去；但鼠标点选
    /// 不需要——点中的那行本来就在光标底下，再 scrollTo(.center) 会把
    /// 列表抽走一截，紧跟着的第二下就点歪了（用户实测）。
    /// moveSelection 置位、视图的 onChange 消费并复位。
    var pendingScrollReveal = false

    func moveSelection(by offset: Int) {
        let visible = flatVisibleItems
        guard !visible.isEmpty else { selectedID = nil; return }
        guard let current = selectedIndex else { selectedID = visible[0].id; return }
        let next = min(max(current + offset, 0), visible.count - 1)
        pendingScrollReveal = true
        selectedID = visible[next].id
    }

    func selectFirst() {
        pendingScrollReveal = true
        selectedID = flatVisibleItems.first?.id
    }
    func selectLast() { selectedID = flatVisibleItems.last?.id }

    /// 网格视图里左右移动要按列跳；列数由视图算好后传进来。
    func moveSelectionHorizontally(by offset: Int, columns: Int) {
        moveSelection(by: offset * max(columns, 1))
    }

    // ── 隐私模式 ─────────────────────────────────────────────

    /// 暂停/恢复记录。只切监听器标志 + 通知图标重绘，不落盘：
    /// 重启默认恢复记录是刻意的（见 ClipboardWatcher.paused 的注释）。
    func togglePaused() {
        isPaused.toggle()
        watcher.paused = isPaused
        onIconStateChanged?()
        showHint(isPaused ? "已暂停记录：这期间的复制不进历史"
                          : "已恢复记录")
    }

    // ── 多选批量操作 ─────────────────────────────────────────

    func toggleMultiSelect(_ id: UUID) {
        if multiSelection.contains(id) {
            multiSelection.remove(id)
        } else {
            multiSelection.insert(id)
        }
    }

    func clearMultiSelection() {
        guard !multiSelection.isEmpty else { return }
        multiSelection = []
    }

    func selectAllForMultiSelection() {
        multiSelection = Set(flatVisibleItems.map(\.id))
    }

    /// 批量删除：整体进撤销栈，⌘Z 一次全回来。
    func deleteMultiSelection() {
        guard !multiSelection.isEmpty else { return }
        let ids = Array(multiSelection)
        let removed = store.remove(ids: ids)
        store.save()
        undoStack.append(removed)
        if undoStack.count > 20 { undoStack.removeFirst() }
        multiSelection = []
        refresh()
        ensureValidSelection()
        showHint("已删除 \(removed.count) 项（⌘Z 撤销）")
    }

    /// 批量加入收藏（已收藏的自动跳过，不报错）。
    func addMultiSelectionToFavorites() {
        guard !multiSelection.isEmpty, let fav = defaultCategoryID else { return }
        var added = 0
        for id in multiSelection {
            // 面板可能刚被收起（批量操作后），@Published 的 items 未必是最新的，
            // 这里的正确性要认仓库本体
            guard let item = store.items.first(where: { $0.id == id }) else { continue }
            var ids = item.manualCategoryIDs
            guard !ids.contains(fav) else { continue }
            ids.append(fav)
            store.setManualCategories(ids, for: id)
            added += 1
        }
        store.save()
        refresh()
        showHint(added > 0 ? "已把 \(added) 项加入收藏" : "所选内容都已在收藏里")
    }

    // ── 批量粘贴 ─────────────────────────────────────────────

    /// 逐条之间的间隔。0.25s 是"目标应用来得及处理完上一次粘贴"的经验下界：
    /// 压到 0.1s 时 Word / 浏览器会丢条目 —— 上一次的 ⌘V 还在键盘队列里，
    /// 剪贴板就已经被下一条 clearContents 覆盖了，粘出来是重复的上一条。
    private static let batchPasteInterval: TimeInterval = 0.25

    /// 批量粘贴的取件顺序：按**当前显示顺序**（置顶在前，其余按时间/搜索命中），
    /// 不是 Set 的遍历顺序。用户勾选时看到的就是屏幕上的次序，
    /// 粘出来的顺序跟眼睛对不上，会让人以为漏了或者粘重了。
    /// 纯函数，挂 nonisolated 才好被自检（非主线程）直接调
    nonisolated static func orderedSelection(_ selection: Set<UUID>, from visible: [ClipItem]) -> [ClipItem] {
        guard !selection.isEmpty else { return [] }
        return visible.filter { selection.contains($0.id) }
    }

    /// 逐条粘贴选中的条目。
    /// 剪贴板只有一格，所以"批量"只能是一条条来：写一条 → 替用户按 ⌘V →
    /// 等目标应用吃下去 → 写下一條。中途用户重新呼出面板就等于取消。
    func pasteMultiSelection() {
        // 队列还在跑的时候重复点，直接忽略：叠加会变成两条链同时改剪贴板，
        // 粘出来必然是乱的。
        guard !batchPasteRunning else { return }
        let targets = Self.orderedSelection(multiSelection, from: flatVisibleItems)
        guard !targets.isEmpty else { return }

        var trace = ["—— \(Date()) 批量粘贴 \(targets.count) 项 ——"]

        // 没有自动粘贴（或没授权）就不该假装能批量粘：那只会让用户点完
        // 看着面板消失、目标应用里只多了一条，以为功能坏了。
        // 退化成本次"只复制第一条"+说明原因，面板留着，用户能立刻去授权。
        if !prefs.value.autoPaste {
            trace.append("✗ 自动粘贴未开启，退化为只复制第一条")
            Self.appendTrace(trace.joined(separator: "\n") + "\n")
            if let first = targets.first { _ = Paster.write(first, store: store, watcher: watcher) }
            showHint("批量粘贴要开「自动粘贴」（设置 → 通用）：它替你一条条按 ⌘V")
            return
        }
        if !Paster.isAccessibilityTrusted {
            trace.append("✗ 未授权，退化为只复制第一条")
            Self.appendTrace(trace.joined(separator: "\n") + "\n")
            if let first = targets.first { _ = Paster.write(first, store: store, watcher: watcher) }
            showHint("批量粘贴需要辅助功能授权（设置 → 通用 → 自动粘贴）")
            return
        }
        trace.append("顺序：" + targets.map { $0.kind.rawValue }.joined(separator: " → "))
        Self.appendTrace(trace.joined(separator: "\n") + "\n")

        batchPasteQueue = targets
        batchPasteTotal = targets.count
        batchPasteDone = 0
        batchPasteRunning = true
        multiSelection = []
        onRequestHidePanel?()
        onReactivatePreviousApp?()
        // 第一条必须等焦点真的回到目标应用：没回到位就发 ⌘V，
        // 键会打在自己（已经收起但仍在前台）身上，第一条静默丢失。
        waitUntilPasteTargetFrontmost { [weak self] _ in
            self?.runBatchPasteStep()
        }
    }

    private func runBatchPasteStep() {
        guard batchPasteRunning else { return }
        guard !batchPasteQueue.isEmpty else {
            finishBatchPaste()
            return
        }
        let item = batchPasteQueue.removeFirst()
        // 图片/文件可能已经被外部删掉：跳过这一条继续，不要整批停在这儿
        guard Paster.write(item, store: store, watcher: watcher) else {
            Self.appendTrace("批量粘贴：第 \(batchPasteDone + 1) 条内容已不在，跳过\n")
            scheduleBatchPasteStep()
            return
        }
        store.bump(item.id)
        let sent = Paster.sendPasteKeystroke()
        batchPasteDone += 1
        Self.appendTrace("批量粘贴：\(batchPasteDone)/\(batchPasteTotal) \(sent ? "✓" : "✗ 发送失败")\n")
        scheduleBatchPasteStep()
    }

    private func scheduleBatchPasteStep() {
        guard batchPasteRunning else { return }
        guard !batchPasteQueue.isEmpty else {
            finishBatchPaste()
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.batchPasteInterval) { [weak self] in
            self?.runBatchPasteStep()
        }
    }

    private func finishBatchPaste() {
        guard batchPasteRunning else { return }
        batchPasteRunning = false
        batchPasteQueue = []
        batchPasteTotal = 0
        // 一串 bump 之后统一落盘一次：这是"最近使用"排序，粘完顺序已经定了，
        // 每条都 save 等于 5KB×N 次写盘，白费
        store.save()
        refresh()
        Self.appendTrace("批量粘贴：结束，共 \(batchPasteDone) 条\n")
    }

    /// 用户又把面板叫出来了 = 不想再粘了。
    /// 不停的话下一拍写剪贴板 + 发 ⌘V 会把内容粘进我们自己的搜索框。
    private func cancelBatchPaste() {
        guard batchPasteRunning else { return }
        batchPasteRunning = false
        batchPasteQueue = []
        batchPasteTotal = 0
        store.save()
        refresh()
        Self.appendTrace("批量粘贴：面板重新呼出，中止（已粘 \(batchPasteDone) 条）\n")
    }

    // ── 快捷位置粘贴 ─────────────────────────────────────────

    /// ⌘1-9 直接粘贴列表第 N 条。N 按**当前显示顺序**算，但**置顶的不算**
    /// （用户指定）：置顶区是常驻的"固定块"，快捷位置粘贴服务的是
    /// "刚复制的那几条"，让置顶行占掉 ⌘1-3 等于把编号推下去还不固定。
    /// 搜索结果里置顶条目同样跳过编号（但仍可点选、回车粘贴）。
    func quickPaste(at position: Int) {
        let visible = flatVisibleItems.filter { !$0.pinned }
        guard position >= 1, position <= visible.count else { return }
        selectedID = visible[position - 1].id
        pasteSelected()
    }

    /// 只把纯文本写回剪贴板（右键「复制为纯文本」）。
    /// 富文本条目粘贴时默认带格式，这个入口给"就要素文本"的时刻。
    func copyAsPlainText(_ item: ClipItem) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(item.text, forType: .string)
        // 我们自己的写回，监听器要忽略（不然纯文本会作为新条目混进历史）
        watcher.ignore(changeCount: pasteboard.changeCount)
        store.bump(item.id)
        store.save()
        refresh()
        SoundFeedback.playCopyFeedback(enabled: prefs.value.playSound,
                                             soundName: prefs.value.feedbackSound)
        showHint("已复制纯文本")
    }

    // ── 条目操作 ─────────────────────────────────────────────

    func pasteSelected() {
        // 粘贴链路的诊断留痕：双击/回车不生效时，先看这条日志走到哪一步断的。
        // 写 /tmp 而不是 os_log：排查时一条 cat 就能看完，不用翻控制台。
        var trace: [String] = ["—— \(Date()) 双击/回车粘贴 ——"]
        defer { Self.appendTrace(trace.joined(separator: "\n") + "\n") }
        guard let item = selectedItem else {
            trace.append("✗ 没有选中条目")
            return
        }
        trace.append("条目：\(item.kind.rawValue) · \(String(item.text.prefix(20)))")
        let writeOK = Paster.write(item, store: store, watcher: watcher)
        trace.append("写回剪贴板：\(writeOK ? "✓" : "✗ 失败")")
        guard writeOK else {
            showHint("这条内容已经不在了（图片或文件可能被删掉）")
            return
        }
        store.bump(item.id)
        store.save()
        refresh()

        let wantedAutoPaste = prefs.value.autoPaste
        if wantedAutoPaste && !Paster.isAccessibilityTrusted {
            // 说清"已经复制好了、只差一步"，而不是关掉面板让用户对着屏幕发呆
            trace.append("✗ 未授权，降级为手动 ⌘V")
            showHint("已复制到剪贴板，按 ⌘V 粘贴（自动粘贴未授权，去设置里开）")
            return
        }
        onRequestHidePanel?()
        // 无论自不自动粘贴，都要把焦点还给上一个应用：
        // 不还的话用户接着按 ⌘V 会打在一个已经没有窗口的进程上，什么都没发生。
        onReactivatePreviousApp?()
        trace.append("面板已收起，焦点已还原")
        guard wantedAutoPaste else { return }
        sendPasteWhenFrontmost()
    }

    /// 往 /tmp 的诊断文件追加一行。文件不存在就建。
    private static func appendTrace(_ text: String) {
        let path = "/tmp/boxpaste-paste-debug.txt"
        if let handle = FileHandle(forWritingAtPath: path) {
            defer { try? handle.close() }
            try? handle.seekToEnd()
            try? handle.write(contentsOf: Data(text.utf8))
        } else {
            try? text.write(toFile: path, atomically: true, encoding: .utf8)
        }
    }

    /// 等"上一个应用"真的回到最前面再发 ⌘V。
    /// 固定延迟是在赌焦点切换能在窗口期内完成——1.0.10 的日志显示
    /// ⌘V 每次都"已发出"但用户那边什么都没粘上，大概率打在了
    /// 还没切走焦点的自己（或半路插进来的 Finder）身上。
    /// 轮询比对 pid：不对就再催一次 activate，最多等 ~1.2s；
    /// 发键时把目标/实际最前台都记进日志，再失败日志直接给出真凶。
    /// 批量粘贴复用同一套等待（第一条尤其要紧），所以抽成参数化版本。
    private func waitUntilPasteTargetFrontmost(attempt: Int = 0,
                                               then action: @escaping (Int) -> Void) {
        let front = NSWorkspace.shared.frontmostApplication
        let target = pasteTargetProvider?()
        // 没记到目标（比如面板从我们自己的设置窗口呼出）就退化为"不是自己"
        let reached: Bool
        if let target {
            reached = front?.processIdentifier == target.processIdentifier
        } else {
            reached = front?.bundleIdentifier != Bundle.main.bundleIdentifier
        }
        if reached || attempt >= 24 {
            action(attempt)
            return
        }
        // 焦点还没到位：activate 是异步的，每 4 轮（0.2s）重新催一次，
        // 防止上一次激活请求丢了。
        if attempt % 4 == 3 { onReactivatePreviousApp?() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            self?.waitUntilPasteTargetFrontmost(attempt: attempt + 1, then: action)
        }
    }

    private func sendPasteWhenFrontmost() {
        waitUntilPasteTargetFrontmost { attempt in
            let front = NSWorkspace.shared.frontmostApplication
            let target = self.pasteTargetProvider?()
            let sent = Paster.sendPasteKeystroke()
            Self.appendTrace("模拟 ⌘V：\(sent ? "✓ 已发出" : "✗ 发送失败")"
                + " · 目标=\(target?.localizedName ?? "未记录")"
                + " · 实际最前面=\(front?.localizedName ?? "nil")"
                + " · 等了 \(attempt) 轮\n")
        }
    }

    /// 图片 OCR → 剪贴板（右键菜单，仅图片条目）。
    /// 全程后台：全分辨率解码 + Vision 识别都是秒级操作，主线程碰不得。
    func ocrToClipboard(_ item: ClipItem) {
        guard item.kind == .image, let url = store.imageURL(for: item) else { return }
        showHint("正在识别文字…", seconds: 10)
        Task.detached(priority: .userInitiated) { [weak self] in
            guard let cgImage = ImageTools.fullCGImage(at: url) else {
                await MainActor.run { self?.showHint("图片文件已不存在") }
                return
            }
            let text = (try? await OCRService.recognizeText(in: cgImage)) ?? ""
            await MainActor.run {
                guard let self else { return }
                if text.isEmpty {
                    self.showHint("没识别出文字")
                    return
                }
                let pasteboard = NSPasteboard.general
                pasteboard.clearContents()
                pasteboard.setString(text, forType: .string)
                // 故意不 ignore 这次剪贴板变化：OCR 出来的文字就该像普通复制一样
                // 作为一条文本进历史列表（用户反馈过"应用里怎么没有这段文字"），
                // 监听器下一轮轮询会自然把它收进来。
                self.showHint("已识别 \(text.count) 字，进了剪贴板和列表")
            }
        }
    }

    func copySelectedToList() {
        guard let item = selectedItem else { return }
        guard Paster.write(item, store: store, watcher: watcher) else {
            showHint("这条内容已经不在了")
            return
        }
        store.bump(item.id)
        store.save()
        refresh()
        SoundFeedback.playCopyFeedback(enabled: prefs.value.playSound,
                                             soundName: prefs.value.feedbackSound)
        showHint("已复制到剪贴板")
    }

    func togglePinSelected() {
        guard let item = selectedItem else { return }
        let pinned = store.togglePin(item.id)
        store.save()
        refresh()
        showHint(pinned ? "已置顶" : "已取消置顶")
    }

    func deleteSelected() {
        guard let item = selectedItem else { return }
        let removed = store.remove(ids: [item.id])
        store.save()
        undoStack.append(removed)
        if undoStack.count > 20 { undoStack.removeFirst() }
        refresh()
        ensureValidSelection()
        showHint("已删除（⌘Z 撤销）")
    }

    func undoLastDelete() {
        guard let last = undoStack.popLast(), !last.isEmpty else { return }
        store.restore(last)
        store.save()
        refresh()
        showHint("已恢复 \(last.count) 项")
    }

    /// 「收藏」里的条目 id。清空历史与过期清理都豁免它们——
    /// 用户手动挑出来的东西，不该被任何自动清扫带走。
    func favoriteItemIDs() -> Set<UUID> {
        guard let fav = defaultCategoryID else { return [] }
        var ids = Set<UUID>()
        for item in store.items where
            ContentClassifier.categoryIDs(for: item, in: prefs.value.categories).contains(fav) {
            ids.insert(item.id)
        }
        return ids
    }

    /// 清掉超过「最长保存时间」的条目（收藏豁免）。
    /// announce=true 时给一条提示，用于用户刚改完设置的那一刻。
    func purgeExpired(announce: Bool) {
        guard historyLoaded else { return }
        let days = prefs.value.maxAgeDays
        guard days > 0 else { return }
        let removed = store.purgeExpired(maxAgeDays: days, keeping: favoriteItemIDs())
        guard !removed.isEmpty else { return }
        store.save()
        refresh()
        ensureValidSelection()
        DiagLog.append("过期清理：删除 \(removed.count) 条（保留 \(days) 天，收藏豁免）")
        if announce {
            showHint("已清除 \(removed.count) 条超过 \(days) 天的记录（收藏已保留）")
        }
    }

    func clearHistory(keepPinned: Bool) {
        // 「收藏」里的条目是用户手动挑出来的心血，清空时永远保留——
        // 两个清空按钮都保留（用户指定）。置顶是否保留由 keepPinned 决定。
        // 走 store.items：这个动作在设置页也能触发，那时面板可能收着，
        // @Published 的 items 是旧快照，拿它算 keep 集合会漏。
        var keep = favoriteItemIDs()
        if keepPinned {
            keep.formUnion(store.items.filter(\.pinned).map(\.id))
        }
        store.clearAll(keeping: keep)
        store.save()
        // 清空是一次性大动作：顺手把磁盘上没人引用的 blob 对账掉
        let swept = store.collectOrphanBlobs()
        if swept.count > 0 {
            DiagLog.append("清空后清理孤儿 blob：\(swept.count) 个 · \(Support.humanByteCount(swept.bytes))")
        }
        refresh()
        ensureValidSelection()
        showHint(keepPinned ? "已清空（置顶与收藏保留）" : "已清空（收藏保留）")
    }

    // ── 视图 / 分类 ──────────────────────────────────────────

    func setViewMode(_ mode: ViewMode) {
        viewMode = mode
        prefs.value.defaultView = mode
    }

    func cycleCategory(forward: Bool) {
        var options: [UUID?] = [nil]
        options.append(contentsOf: prefs.value.categories.map { Optional($0.id) })
        guard let current = options.firstIndex(where: { $0 == selectedCategoryID }) else { return }
        let next = (current + (forward ? 1 : options.count - 1)) % options.count
        selectedCategoryID = options[next]
    }

    func categoryCount(_ category: Category) -> Int {
        // 角标计数在 applyItems 里一次算好；没算到的（刚新建的分类、
        // 面板还没重开的场景）现算一次兜底。
        if let cached = categoryCounts[category.id] { return cached }
        return store.items.reduce(0) { partial, item in
            partial + (ContentClassifier.categoryIDs(for: item, in: [category]).contains(category.id) ? 1 : 0)
        }
    }

    /// 分类排序：面板顶部的分类标签、Tab 轮换、右键「移到分类」都读同一个数组，
    /// 所以顺序只维护这一处就够了。真正的挪动逻辑是 Category.moving（纯函数，有自检）。
    func moveCategory(id: UUID, by offset: Int) {
        guard let moved = Category.moving(prefs.value.categories, id: id, by: offset) else { return }
        prefs.value.categories = moved
    }

    func canMoveCategory(id: UUID, by offset: Int) -> Bool {
        Category.moving(prefs.value.categories, id: id, by: offset) != nil
    }

    /// 面板置顶：开着的时候失焦也不收起（见 PanelController.windowDidResignKey）。
    func toggleAlwaysOnTop() {
        prefs.value.alwaysOnTop.toggle()
        showHint(prefs.value.alwaysOnTop ? "面板已置顶：点别处不会自动收起" : "已取消置顶")
    }

    // ── 导入导出 ─────────────────────────────────────────────

    func exportHistory() {
        let panel = NSSavePanel()
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd-HHmm"
        panel.nameFieldStringValue = "BoxPaste-\(formatter.string(from: Date())).json"
        panel.allowedContentTypes = [.json]
        panel.title = "导出剪贴板历史"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let data = try store.exportData(appVersion: appVersion)
            try data.write(to: url, options: .atomic)
            statusMessage = "已导出 \(store.items.count) 项到 \(url.lastPathComponent)"
        } catch {
            statusMessage = "导出失败：\(error.localizedDescription)"
        }
    }

    func importHistory() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.allowsMultipleSelection = false
        panel.title = "导入剪贴板历史"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let data = try Data(contentsOf: url)
            let added = try store.importData(data)
            store.enforceLimit(prefs.value.maxItems)
            store.save()
            refresh()
            statusMessage = added > 0 ? "已导入 \(added) 项（重复内容已跳过）" : "没有新内容可导入"
        } catch {
            statusMessage = "导入失败：\(error.localizedDescription)"
        }
    }

    // ── 拖入收集 ─────────────────────────────────────────────

    /// 拖进面板的内容也进历史。走的是和剪贴板监听同一套 hash 与构造逻辑，
    /// 所以"拖进来的"和"复制进来的"同一条内容会被正确合并成一条。
    func collect(text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let item = ClipboardWatcher.textItem(text)
        store.insert(item, maxItems: prefs.value.maxItems)
        store.save()
        refresh()
        showHint("已加入历史")
    }

    func collect(files: [URL]) {
        guard !files.isEmpty else { return }
        let item = ClipboardWatcher.fileItem(files)
        store.insert(item, maxItems: prefs.value.maxItems)
        store.save()
        refresh()
        showHint("已加入 \(files.count) 个文件")
    }

    func collect(imageData: Data) {
        // 拖进来的图可能是 TIFF/HEIC，统一转成 PNG 再存：
        // 后面预览、导出、写回剪贴板都按"blob 是 PNG"这个前提写，别处就不用再判格式。
        let png: Data?
        if let rep = NSBitmapImageRep(data: imageData) {
            png = rep.representation(using: .png, properties: [:])
        } else {
            png = nil
        }
        guard let png, let item = ClipboardWatcher.imageItem(png: png, store: store) else {
            showHint("这张图片无法识别")
            return
        }
        store.insert(item, maxItems: prefs.value.maxItems)
        store.save()
        refresh()
        showHint("已加入历史")
    }

    // ── 网格列数（供键盘左右移动用）───────────────────────────

    @Published var gridColumns: Int = 3

    func updateGridColumns(_ count: Int) {
        let clamped = max(1, count)
        if clamped != gridColumns { gridColumns = clamped }
    }

    // ── 提示 ─────────────────────────────────────────────────

    func showHint(_ text: String, seconds: Double = 2.6) {
        hint = text
        hintTask?.cancel()
        let task = DispatchWorkItem { [weak self] in
            guard let self else { return }
            if self.hint == text { self.hint = nil }
        }
        hintTask = task
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: task)
    }
}
