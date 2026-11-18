import AppKit
import SwiftUI
import Carbon

@MainActor @Observable final class ClipboardController: NSObject, NSWindowDelegate {
    var items: [ClipboardItem] = [] { didSet { rebuildVisible() } }
    var groups: [String] = []
    var query = "" { didSet { rebuildVisible() } }
    var section = "全部" { didSet { rebuildVisible() } }
    var group = "" { didSet { rebuildVisible() } }
    var kind = "" { didSet { rebuildVisible() } }
    var selected: UUID?
    var detail: ClipPayload?
    var detailImage: CGImage?
    var showDetail = false
    private var detailGeneration = 0
    var message = "开启记录后，只收集新复制的内容。"
    var hotKeyMessage = ""
    var pinImage: (Data) -> Void = { _ in }
    var mode = ClipMode.original
    var loading = false
    private var matched = Set<UUID>() { didSet { rebuildVisible() } }
    private var reloadGeneration = 0
    private var applyingSnapshot = false
    private var reloadTask: Task<Void, Never>?
    private var reloadRequested = false
    /// 搜索快照复用：纯搜索只在快照有效时跳过全表解码；任何写入使快照失效并累积完整刷新要求。
    private var dataVersion = 0
    private var searchSnapshotValid = false
    private var fullReloadPending = false
    private var searchGeneration = 0
    private func markDataChanged() {
        dataVersion += 1
        searchSnapshotValid = false
    }
    private var db: ClipboardStore?
    /// 共享的首次初始化任务：所有等待者等同一任务，清理由该任务自己执行一次，
    /// 避免失败重试时旧等待者的 defer 清掉新任务。
    private var databaseTask: Task<ClipboardStore, Error>?
    private let directory: URL
    let defaults: UserDefaults
    private let board: NSPasteboard
    private let sourceInfo: () -> (bundle: String, name: String)
    private var lastChange: Int
    private var timer: Timer?
    private var started = false
    private var captureInFlight = false
    private(set) var copying = false
    private var panel: NSPanel?
    private let hotKey = ClipboardHotKey()

    init(defaults: UserDefaults = .standard, board: NSPasteboard = .general, directory: URL? = nil,
         sourceInfo: @escaping () -> (bundle: String, name: String) = {
             let app = NSWorkspace.shared.frontmostApplication
             return (app?.bundleIdentifier ?? "", app?.localizedName ?? "未知应用")
         }) {
        self.defaults = defaults; self.board = board; self.sourceInfo = sourceInfo; lastChange = board.changeCount
        self.directory = directory ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("FastBudo/Clipboard", isDirectory: true)
        super.init()
    }
    var isPanelVisible: Bool { panel?.isVisible == true }
    var copyOnClick: Bool { defaults.object(forKey: "clipCopyOnClick") as? Bool ?? true }
    var closeAfterAction: Bool { defaults.object(forKey: "clipCloseAfterAction") as? Bool ?? true }
    /// 仅提交范围内的整数，编辑中的空值或无效字符不能改变清理策略。
    static func validatedLimit(_ text: String, range: ClosedRange<Int>) -> Int? {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, value.allSatisfy({ $0.isASCII && $0.isNumber }),
              let number = Int(value), range.contains(number) else { return nil }
        return number
    }
    var enabled: Bool { defaults.bool(forKey: "clipEnabled") }
    var policy: ClipPolicy {
        ClipPolicy(count: min(10000, max(1, defaults.object(forKey: "clipCount") as? Int ?? 1000)),
                   days: min(3650, max(1, defaults.object(forKey: "clipDays") as? Int ?? 30)),
                   bytes: min(1024, max(1, defaults.object(forKey: "clipMiB") as? Int ?? 200)) * 1024 * 1024)
    }
    var queue: [ClipboardItem] { items.filter(\.queued).sorted { $0.queueOrder < $1.queueOrder } }
    private(set) var visible: [ClipboardItem] = []
    // 仅数据或筛选条件改变时计算；滚动、选中和状态文字刷新复用结果。
    private func rebuildVisible() {
        guard !applyingSnapshot else { return }
        let base = section == "堆栈" ? queue : section == "快捷回复" ? items.filter(\.reply).sorted { $0.order < $1.order } : items
        let query = query, group = group, kind = kind, section = section, matched = matched
        visible = base.filter {
            (query.isEmpty || matched.contains($0.id)) && (group.isEmpty || $0.group == group) && (kind.isEmpty || $0.kind.rawValue == kind) &&
            (section != "收藏" || $0.favorite) && (section != "历史" || !$0.reply)
        }
    }
    /// 首次访问在后台初始化（旧库迁移含逐行解码，不阻塞主线程）；成功后复用连接，
    /// 失败清除在途状态允许重试。等待者取消不影响迁移本身。
    private func database() async throws -> ClipboardStore {
        if let db { return db }
        if let databaseTask { return try await databaseTask.value }
        let directory = directory
        let task = Task { @MainActor in
            defer { databaseTask = nil }
            let store = try await Task.detached {
                try ClipboardStore(directory: directory)
            }.value
            db = store
            return store
        }
        databaseTask = task
        return try await task.value
    }
    func start() {
        guard !started else { return }
        started = true
        configurePolling()
        configureShortcut()
    }
    private func configurePolling() {
        timer?.invalidate(); timer = nil
        lastChange = board.changeCount
        guard started, enabled else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.poll() }
        }
        timer?.tolerance = 0.1
    }
    func stop() {
        started = false
        timer?.invalidate(); timer = nil; hotKey.stop()
        invalidateReload()
    }
    private var shortcutRecordingPaused = false
    func setShortcutRecordingPaused(_ active: Bool) {
        shortcutRecordingPaused = active
        if active { hotKey.stop() } else if started { configureShortcut() }
    }
    func configureShortcut() {
        guard !shortcutRecordingPaused else { return }
        guard defaults.object(forKey: "clipHotKeyEnabled") as? Bool ?? true else { hotKey.stop(); hotKeyMessage = "快捷键已关闭"; return }
        let key = UInt32(clamping: defaults.object(forKey: "clipHotKeyCode") as? Int ?? 9)
        let modifiers = UInt32(clamping: defaults.object(forKey: "clipHotKeyModifiers") as? Int ?? Int(controlKey | shiftKey))
        hotKey.action = { [weak self] in
            guard let self else { return }
            let app = NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? ""
            guard !self.excluded(app, key: "clipHotKeyExcluded") else { return }
            self.toggle()
        }
        hotKeyMessage = hotKey.register(key: key, modifiers: modifiers) ? "快捷键已注册" : "快捷键不可用或已被占用，请更换。"
    }
    func setEnabled(_ value: Bool) {
        defaults.set(value, forKey: "clipEnabled")
        configurePolling()
        message = value ? "正在记录新复制的内容" : "已暂停记录"
    }
    private func excluded(_ bundle: String, key: String) -> Bool {
        let fallback = key == "clipExcluded" ? "com.1password.1password, com.agilebits.onepassword7, com.apple.keychainaccess" : ""
        let list = defaults.string(forKey: key) ?? fallback
        return list.split(whereSeparator: { $0 == "," || $0 == "，" || $0.isWhitespace }).contains { $0 == bundle }
    }
    func poll() {
        guard enabled, board.changeCount != lastChange, !captureInFlight else { return }
        lastChange = board.changeCount
        let source = sourceInfo()
        guard !excluded(source.bundle, key: "clipExcluded") else { return }
        do {
            guard let payload = try ClipboardCapture.read(board) else { return }
            // AppKit 读取在主线程完成，policy/来源在等待数据库前快照。
            let policy = policy, name = source.name
            captureInFlight = true
            Task {
                defer { captureInFlight = false }
                do {
                    let db = try await database()
                    _ = try await Task.detached { try db.capture(payload, source: name, policy: policy) }.value
                    markDataChanged()
                    if isPanelVisible { await reload() }
                    message = "已记录 · \(name)"
                } catch { message = error.localizedDescription }
            }
        } catch { message = error.localizedDescription }
    }
    /// 同时只允许一个读取任务；排队请求合并为最新查询，避免占满数据库锁。
    /// `searchOnly` 仅在快照有效时跳过全表解码，只重新匹配；普通 reload、快照失效
    /// 或完整刷新要求存在时始终完整刷新，不把在途完整刷新降级为只读 ID。
    func reload(searchOnly: Bool = false) async {
        guard !Task.isCancelled else { return }
        reloadGeneration += 1
        reloadRequested = true
        if searchOnly, searchSnapshotValid {
            searchGeneration += 1
        } else {
            fullReloadPending = true
            searchSnapshotValid = false
        }
        if let reloadTask { await reloadTask.value; return }
        let task = Task { @MainActor in
            defer { reloadTask = nil }
            while reloadRequested {
                reloadRequested = false
                if fullReloadPending {
                    fullReloadPending = false
                    let generation = reloadGeneration, search = query, version = dataVersion
                    do {
                        let db = try await database()
                        // 初始化等待可能跨越多次 stop/show：失效后不再提交这次查询。
                        guard generation == reloadGeneration, !Task.isCancelled else { continue }
                        let result = try await Task.detached {
                            (try db.list(), try db.groups(), search.isEmpty ? Set<UUID>() : try db.matchingIDs(search))
                        }.value
                        // 写入使版本变化：旧版本结果丢弃，循环消费新请求再刷新。
                        guard generation == reloadGeneration, query == search, version == dataVersion else { continue }
                        applyingSnapshot = true
                        items = result.0; groups = result.1; matched = result.2
                        applyingSnapshot = false
                        searchSnapshotValid = true
                        rebuildVisible()
                        if selected == nil || !visible.contains(where: { $0.id == selected }) { selected = visible.first?.id }
                    } catch {
                        searchSnapshotValid = false
                        if generation == reloadGeneration { message = error.localizedDescription }
                    }
                } else {
                    let generation = reloadGeneration, search = query, searchGen = searchGeneration
                    do {
                        let db = try await database()
                        guard generation == reloadGeneration, !Task.isCancelled else { continue }
                        let matchedIDs = try await Task.detached {
                            search.isEmpty ? Set<UUID>() : try db.matchingIDs(search)
                        }.value
                        // 快照在等待期间被写入失效或被新搜索取代时不发布。
                        guard searchGen == searchGeneration, generation == reloadGeneration,
                              query == search, searchSnapshotValid else { continue }
                        applyingSnapshot = true
                        matched = matchedIDs
                        applyingSnapshot = false
                        rebuildVisible()
                        if selected == nil || !visible.contains(where: { $0.id == selected }) { selected = visible.first?.id }
                    } catch {
                        if generation == reloadGeneration { message = error.localizedDescription }
                    }
                }
            }
        }
        reloadTask = task
        await task.value
    }
    private func invalidateReload() {
        reloadGeneration += 1
        reloadRequested = false
    }
    func clearDetail() {
        detailGeneration += 1; detail = nil; detailImage = nil
    }
    func loadDetail() async {
        clearDetail()
        let generation = detailGeneration
        guard let id = selected else { return }
        do {
            let db = try await database()
            guard generation == detailGeneration, !Task.isCancelled, selected == id else { return }
            let result = try await Task.detached {
                let payload = try db.payload(id)
                let image = try payload.thumbnail()
                return (image == nil ? payload : nil, image)
            }.value
            guard !Task.isCancelled, generation == detailGeneration, selected == id else { return }
            detail = result.0; detailImage = result.1
        } catch { message = error.localizedDescription }
    }
    /// 贴图读取原图，不通过复制动作改写剪贴板或最近使用顺序。
    func pin(_ id: UUID) {
        Task {
            do {
                let db = try await database()
                let payload = try await Task.detached { try db.payload(id) }.value
                try payload.validate()
                guard payload.kind == .image,
                      let data = payload.items.lazy.compactMap({ $0["public.png"] ?? $0["public.tiff"] }).first else { throw ClipError.invalid }
                pinImage(data)
            } catch { message = error.localizedDescription }
        }
    }
    func work(_ operation: @escaping @Sendable (ClipboardStore) throws -> Void, onSuccess: @escaping () -> Void = {}) {
        guard !loading else { return }
        // 等待数据库初始化前就占用 loading，defer 覆盖初始化失败路径。
        loading = true
        Task {
            defer { loading = false }
            do {
                let db = try await database()
                try await Task.detached { try operation(db) }.value
                markDataChanged()
                await reload(); message = "操作已完成"; onSuccess()
            } catch { message = error.localizedDescription }
        }
    }
    func delete(_ ids: Set<UUID>) {
        guard !ids.isEmpty else { return }
        let alert = NSAlert()
        alert.messageText = "删除 \(ids.count) 条剪贴板记录？"
        alert.informativeText = "此操作不会删除原始文件，记录删除后无法撤销。"
        alert.addButton(withTitle: "删除"); alert.addButton(withTitle: "取消")
        if alert.runModal() == .alertFirstButtonReturn { work { try $0.delete(ids) } }
    }
    func enqueue(_ item: ClipboardItem) { work { try $0.update(item.id, queued: !item.queued, queueOrder: Date().timeIntervalSince1970) } }
    func reverseQueue() {
        let reversed = Array(queue.reversed())
        work { store in for (index, item) in reversed.enumerated() { try store.update(item.id, queueOrder: Double(index)) } }
    }
    func moveReply(_ item: ClipboardItem, by delta: Int) {
        let replies = items.filter(\.reply).sorted { $0.order < $1.order }
        guard let index = replies.firstIndex(where: { $0.id == item.id }), replies.indices.contains(index + delta) else { return }
        var first = item, second = replies[index + delta]
        swap(&first.order, &second.order)
        let a = first, b = second
        work { try $0.update(a.id, order: a.order); try $0.update(b.id, order: b.order) }
    }
    func toggle() { if panel?.isVisible == true { hide() } else { show() } }
    func show() {
        if panel == nil {
            let window = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 620, height: 560),
                                 styleMask: [.titled, .closable, .resizable, .nonactivatingPanel], backing: .buffered, defer: false)
            window.title = "FastBudo 剪贴板"
            window.delegate = self
            window.isReleasedWhenClosed = false
            window.hidesOnDeactivate = false
            // 非激活面板使用浮窗层级，否则后台时可能被其他应用的普通窗口遮住。
            window.level = .floating
            window.minSize = NSSize(width: 480, height: 400)
            window.contentViewController = NSHostingController(rootView: ClipboardPanel(controller: self))
            window.center(); window.setFrameAutosaveName("FastBudoClipboardCompact")
            panel = window
        }
        // accessory 后台状态下普通前置可能被延后；先显示面板再取焦点，不主动激活其他窗口。
        panel?.orderFrontRegardless()
        panel?.makeKeyAndOrderFront(nil)
        Task { await reload() }
    }
    func hide() { invalidateReload(); showDetail = false; clearDetail(); panel?.orderOut(nil) }
    func windowWillClose(_ notification: Notification) { invalidateReload(); showDetail = false; clearDetail() }
    /// 所有拷贝入口共用完成逻辑；失败时不关闭面板，也不再发送粘贴按键。
    func copy(_ id: UUID) {
        guard !copying else { return }
        copying = true
        let mode = mode
        Task {
            defer { copying = false }
            do {
                let db = try await database()
                let payload = try await Task.detached { try db.payload(id).transformed(mode: mode) }.value
                try ClipboardCapture.write(payload, to: board)
                lastChange = board.changeCount
                let updated = try await Task.detached { try db.markUsed(id) }.value
                markDataChanged()
                let needsReload = reloadTask != nil || !items.contains(where: { $0.id == id })
                // 打开面板时的旧快照不能覆盖刚提交的最近使用顺序。
                invalidateReload()
                if let index = items.firstIndex(where: { $0.id == id }) {
                    items.remove(at: index)
                    let destination = items.firstIndex { ClipboardItem.precedes(updated, $0) } ?? items.endIndex
                    items.insert(updated, at: destination)
                }
                if needsReload { await reload() }
                message = "已拷贝"
                if closeAfterAction { hide() }
            } catch { message = error.localizedDescription }
        }
    }
    func exportBackup() {
        let save = NSSavePanel(); save.nameFieldStringValue = "FastBudo-剪贴板.json"; save.allowedContentTypes = [.json]
        guard save.runModal() == .OK, let url = save.url else { return }
        work { db in
            try db.exportBackup(to: url)
        }
    }
    func importBackup() {
        let open = NSOpenPanel(); open.allowedContentTypes = [.json]
        guard open.runModal() == .OK, let url = open.url else { return }
        let policy = policy
        work { db in
            try db.importBackup(from: url, policy: policy)
        }
    }
}
