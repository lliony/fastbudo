import AppKit
import SwiftUI

@MainActor final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    let model = ArchiveModel()
    let clipboard: ClipboardController
    let screenshot = ScreenshotController()
    private let requestTermination: @MainActor () -> Void
    private let promptNewItemName: @MainActor (String, Bool) async -> String?
    override convenience init() { self.init(clipboard: ClipboardController()) }
    init(clipboard: ClipboardController, promptNewItemName: @escaping @MainActor (String, Bool) async -> String? = AppDelegate.askNewItemName,
         requestTermination: @escaping @MainActor () -> Void = { NSApp.terminate(nil) }) {
        self.requestTermination = requestTermination
        self.clipboard = clipboard
        self.promptNewItemName = promptNewItemName
        super.init()
    }
    private(set) var settingsWindow: NSWindow?
    private let services = ServicesProvider()

    func applicationDidFinishLaunching(_ notification: Notification) {
        clipboard.start()
        clipboard.pinImage = { [weak self] in self?.screenshot.pinData($0) }
        screenshot.shortcutRecordingChanged = { [weak self] in self?.clipboard.setShortcutRecordingPaused($0) }
        screenshot.start()
        services.receive = { [weak self] files, format in
            self?.model.compress(files, as: format)
        }
        DistributedNotificationCenter.default().addObserver(self, selector: #selector(publishNewItemTypes),
            name: NewItemTypes.requested, object: nil)
        NewItemTypes.broadcast()
        NSApp.servicesProvider = services
        NSUpdateDynamicServices()
        // AppKit 区分正常启动与文件/服务唤起，避免右键压缩时抢出设置页。
        if notification.userInfo?[NSApplication.launchIsDefaultUserInfoKey] as? Bool == true {
            showSettings()
        }
        scheduleAutomaticUpdateCheck()
    }
    @objc private func publishNewItemTypes() { NewItemTypes.broadcast() }

    /// 开启自动下载后启动静默检查一次；关闭开关、任务忙、检查失败或已最新时都不打扰，下次启动重试。
    private func scheduleAutomaticUpdateCheck() {
        Task {
            // 避开启动高峰与剪贴板、截图初始化，再联网检查。
            try? await Task.sleep(for: .seconds(30))
            guard UserDefaults.standard.bool(forKey: UpdatePreferences.autoDownloadKey) else { return }
            await runAutomaticUpdate()
        }
    }

    private func runAutomaticUpdate() async {
        guard !model.busy else { return }
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
        // SE-0230 展平后可选：无更新、检查失败都得到 nil，统一静默跳过。
        guard let release = try? await UpdateChecker.check(current: version) else { return }
        do {
            let update = try await UpdateInstaller.prepare(release: release, destination: Bundle.main.bundleURL)
            try await installUpdate(update)
        } catch {
            // 自动流程不弹窗；installUpdate 与 prepare 已清理各自暂存目录。
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showSettings()
        return false
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func windowWillClose(_ notification: Notification) {
        guard let closing = notification.object as? NSWindow else { return }
        // 只计算主窗口，菜单栏和剪贴板浮窗不需要程序坞图标。
        let hasOpenWindow = settingsWindow != nil && settingsWindow !== closing
            && (settingsWindow?.isVisible == true || settingsWindow?.isMiniaturized == true)
        if !hasOpenWindow { NSApp.setActivationPolicy(.accessory) }
    }

    func showSettings() {
        NSApp.setActivationPolicy(.regular)
        if settingsWindow == nil {
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 560, height: 600),
                                  styleMask: [.titled, .closable, .miniaturizable], backing: .buffered, defer: false)
            window.title = "FastBudo 设置"
            window.isReleasedWhenClosed = false
            window.delegate = self
            window.contentViewController = NSHostingController(rootView: PreferencesView(clipboard: clipboard, screenshot: screenshot, installUpdate: installUpdate))
            window.center()
            settingsWindow = window
        }
        settingsWindow?.deminiaturize(nil)
        settingsWindow?.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }

    func installUpdate(_ update: UpdateInstaller.Prepared) async throws {
        var retainBackup = false
        defer {
            if !retainBackup { try? FileManager.default.removeItem(at: update.workspace) }
        }
        guard !model.busy else { throw ArchiveFailure("请等待当前压缩或解压任务完成后再更新。") }
        // 禁止交互关闭的 SwiftUI sheet 会阻止 AppKit 退出，请求退出前主动结束它。
        if let parent = settingsWindow, let sheet = parent.attachedSheet {
            parent.endSheet(sheet)
            sheet.orderOut(nil)
            // endSheet 的关闭动画异步结束；附着关系仍在时 AppKit 会忽略退出请求。
            for _ in 0..<100 where parent.attachedSheet != nil {
                try await Task.sleep(for: .milliseconds(20))
            }
            guard parent.attachedSheet == nil else { throw ArchiveFailure("更新对话框尚未关闭，请稍后重试。") }
        }
        try Task.checkCancellation()
        let helper = Process()
        helper.executableURL = URL(fileURLWithPath: "/bin/sh")
        helper.arguments = ["-c", UpdateInstaller.relaunchScript, "fastbudo-relaunch",
                            String(ProcessInfo.processInfo.processIdentifier), update.destination.path,
                            update.workspace.path, "/usr/bin/open", update.application.path]
        helper.standardInput = FileHandle.nullDevice
        helper.standardOutput = FileHandle.nullDevice
        helper.standardError = FileHandle.nullDevice
        try helper.run()
        do {
            try UpdateInstaller.swap(update.destination, update.application)
            retainBackup = true
        } catch {
            helper.terminate()
            throw error
        }
        // terminate 可在主循环稍后完成；返回不代表拒绝退出，先给 AppKit 留出退出时间。
        // 提交安装后不再响应界面任务的取消，避免提前回滚正在退出的应用。
        let gracePeriod = Task.detached { try await Task.sleep(for: .seconds(5)) }
        DispatchQueue.main.async { [requestTermination] in requestTermination() }
        try? await gracePeriod.value
        helper.terminate()
        do {
            try UpdateInstaller.swap(update.destination, update.application)
        } catch {
            throw ArchiveFailure("恢复原版本失败，旧应用仍保留在：\(update.application.path)")
        }
        retainBackup = false
        throw ArchiveFailure("应用未能退出，已恢复原版本，请稍后重试。")
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls where url.scheme == "fastbudo" {
            do {
                let request = try FinderRequest.read(url)
                if request.action == "create" {
                    Task { await createItem(in: request.files[0], type: request.format) }
                } else if let format = ArchiveFormat(rawValue: request.format) {
                    model.compress(request.files, as: format)
                }
                if let board = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "board" })?.value {
                    NSPasteboard(name: NSPasteboard.Name(board)).releaseGlobally()
                }
            } catch {
                model.message = "无法读取 Finder 选择，请重新打开右键菜单。"
            }
        }
        let archives = urls.filter(\.isFileURL)
        if !archives.isEmpty { model.open(archives) }
    }
    func createItem(in directory: URL, type: String) async {
        let folder = type == "folder"
        let suffix = type == "custom" ? "txt" : type
        let defaultName = folder ? "新建文件夹" : "未命名.\(suffix)"
        guard let input = await promptNewItemName(defaultName, folder) else { return }
        let enteredName = input.trimmingCharacters(in: .whitespacesAndNewlines)
        let name = !folder && type != "custom" && !enteredName.isEmpty && !enteredName.hasSuffix(".")
            && (enteredName as NSString).pathExtension.isEmpty ? "\(enteredName).\(suffix)" : enteredName
        do {
            try await Task.detached(priority: .userInitiated) {
                _ = try NewItem.create(in: directory, name: name, folder: folder)
            }.value
        } catch {
            let alert = NSAlert()
            alert.messageText = "无法创建"
            alert.informativeText = "请检查文件名及目标文件夹的写入权限。\n\(error.localizedDescription)"
            _ = Self.runNewItemModal(alert.window) { alert.runModal() }
        }
    }

    private static func askNewItemName(defaultName: String, folder: Bool) async -> String? {
        let panel = NewItemNamePanel(contentRect: NSRect(x: 0, y: 0, width: 320, height: 94),
                                     styleMask: [.titled, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.level = .floating
        panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        panel.title = folder ? "新建文件夹" : "新建文件"
        let field = NSTextField(string: defaultName)
        field.setAccessibilityLabel("名称")

        let cancel = NSButton(title: "取消", target: panel, action: #selector(NewItemNamePanel.cancel))
        cancel.keyEquivalent = "\u{1b}"
        let create = NSButton(title: "创建", target: panel, action: #selector(NewItemNamePanel.confirm))
        create.keyEquivalent = "\r"
        let buttons = NSStackView(views: [cancel, create])
        buttons.spacing = 8
        let stack = NSStackView(views: [field, buttons])
        stack.orientation = .vertical
        stack.alignment = .trailing
        stack.spacing = 12
        stack.translatesAutoresizingMaskIntoConstraints = false
        let content = NSView()
        panel.contentView = content
        content.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -16),
            stack.centerYAnchor.constraint(equalTo: content.centerYAnchor),
            field.widthAnchor.constraint(equalTo: stack.widthAnchor)
        ])
        panel.initialFirstResponder = field
        panel.defaultButtonCell = create.cell as? NSButtonCell
        let pointer = NSEvent.mouseLocation
        if let screen = NSScreen.screens.first(where: { $0.frame.contains(pointer) }) {
            let area = screen.visibleFrame
            panel.setFrameOrigin(NSPoint(x: area.midX - panel.frame.width / 2,
                                         y: area.midY - panel.frame.height / 2))
        } else {
            panel.center()
        }
        return await withCheckedContinuation { continuation in
            panel.onResponse = { confirmed in
                panel.makeFirstResponder(nil)
                let name = confirmed ? field.stringValue : nil
                panel.close()
                continuation.resume(returning: name)
            }
            panel.orderFrontRegardless()
            panel.makeKeyAndOrderFront(nil)
        }
    }

    private static func runNewItemModal(_ window: NSWindow, _ run: () -> NSApplication.ModalResponse) -> NSApplication.ModalResponse {
        let previousApp = NSWorkspace.shared.frontmostApplication
        NSApp.activate()
        defer {
            window.orderOut(nil)
            if NSApp.isActive, let previousApp, previousApp != .current {
                previousApp.activate(options: [])
            }
        }
        return run()
    }

    func applicationWillTerminate(_ notification: Notification) { clipboard.stop(); screenshot.stop() }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard model.busy else { return .terminateNow }
        let alert = NSAlert()
        alert.messageText = "任务仍在执行"
        alert.informativeText = "请先取消任务，等待临时文件清理完成后退出。"
        alert.runModal()
        return .terminateCancel
    }
}


private final class NewItemNamePanel: NSPanel {
    var onResponse: ((Bool) -> Void)?

    @objc func confirm() { finish(confirmed: true) }
    @objc func cancel() { finish(confirmed: false) }

    private func finish(confirmed: Bool) {
        let response = onResponse
        onResponse = nil
        response?(confirmed)
    }
}
