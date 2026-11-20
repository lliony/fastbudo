import AppKit
import Testing
@testable import FastBudo

struct NewItemTests {
    @Test func createsFilesAndFoldersWithoutOverwriting() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let original = try NewItem.create(in: root, name: "未命名.txt", folder: false)
        try Data("keep".utf8).write(to: original)
        let second = try NewItem.create(in: root, name: "未命名.txt", folder: false)
        #expect(second.lastPathComponent == "未命名 2.txt")
        #expect(try String(contentsOf: original, encoding: .utf8) == "keep")
        let folder = try NewItem.create(in: root, name: "新建文件夹", folder: true)
        #expect(try folder.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true)
        #expect(try NewItem.create(in: root, name: "新建文件夹", folder: true).lastPathComponent == "新建文件夹 2")
        for name in ["", ".", "..", "../escape", "a/b", "a:b", "a\u{0}b"] {
            #expect(throws: (any Error).self) { try NewItem.create(in: root, name: name, folder: false) }
        }
    }
    @Test func doesNotFollowExistingLinkOrCreateMissingParent() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let target = root.appendingPathComponent("original")
        try Data("keep".utf8).write(to: target)
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("file.txt"), withDestinationURL: target)
        #expect(try NewItem.create(in: root, name: "file.txt", folder: false).lastPathComponent == "file 2.txt")
        #expect(try String(contentsOf: target, encoding: .utf8) == "keep")
        #expect(throws: (any Error).self) {
            try NewItem.create(in: root.appendingPathComponent("missing"), name: "a", folder: false)
        }
    }

    @Test func validatesCommonTypes() {
        #expect(NewItemTypes.parse("txt, md, json, txt") == ["txt", "md", "json"])
        #expect(NewItemTypes.parse("../bad, a/b, , .txt") == ["txt"])
    }
}

struct FinderNewItemDestinationTests {
    @Test func selectedItemsCreateBesideSelection() {
        let root = URL(fileURLWithPath: "/tmp/menu-test", isDirectory: true)
        let folder = root.appendingPathComponent("folder", isDirectory: true)
        let file = root.appendingPathComponent("file.txt")
        #expect(FinderRequest.creationDirectory(for: [folder]) == root)
        #expect(FinderRequest.creationDirectory(for: [folder, file]) == root)
        #expect(FinderRequest.creationDirectory(for: []) == nil)
        #expect(FinderRequest.creationDirectory(for: [file, URL(fileURLWithPath: "/other/file")]) == nil)
        #expect(FinderRequest.creationDirectory(for: [URL(string: "https://example.com/file")!]) == nil)
    }
}


@MainActor struct NewItemFinderTests {
    @Test func modelessPromptCreatesWithItsDefaultButton() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let delegate = AppDelegate()
        let request = Task { await delegate.createItem(in: root, type: "folder") }
        let deadline = ContinuousClock.now + .seconds(2)
        var panel: NSPanel?
        repeat {
            panel = NSApp.windows.compactMap { $0 as? NSPanel }
                .first { $0.title == "新建文件夹" && $0.isVisible }
            if panel == nil { try await Task.sleep(for: .milliseconds(10)) }
        } while panel == nil && ContinuousClock.now < deadline

        let prompt = try #require(panel)
        #expect(NSApp.modalWindow == nil)
        #expect(prompt.styleMask.contains(.nonactivatingPanel))
        #expect(prompt.level == .floating)
        let button = try #require(prompt.defaultButtonCell?.controlView as? NSButton)
        button.performClick(nil)
        await request.value
        #expect(!prompt.isVisible)
        #expect(FileManager.default.fileExists(atPath: root.appendingPathComponent("新建文件夹").path))
    }

    @Test func promptsBeforeCreatingAndHonorsCancellation() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let manager = FileManager.default
        try manager.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: root) }
        let board = NSPasteboard.withUniqueName()
        let suite = "FastBudoTests.NewItem.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let clipboard = ClipboardController(defaults: defaults, board: board)
        defer { clipboard.stop(); board.releaseGlobally(); defaults.removePersistentDomain(forName: suite) }
        var enteredName: String?
        var offeredName: String?
        let delegate = AppDelegate(clipboard: clipboard, promptNewItemName: { defaultName, _ in
            offeredName = defaultName
            return enteredName
        })
        await delegate.createItem(in: root, type: "folder")
        #expect(offeredName == "新建文件夹")
        #expect(try manager.contentsOfDirectory(atPath: root.path).isEmpty)

        enteredName = "自定义目录"
        await delegate.createItem(in: root, type: "folder")
        let folder = root.appendingPathComponent("自定义目录")
        #expect(try folder.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true)

        enteredName = "笔记"
        await delegate.createItem(in: root, type: "md")
        #expect(offeredName == "未命名.md")
        #expect(manager.fileExists(atPath: root.appendingPathComponent("笔记.md").path))

        enteredName = "清单.json"
        await delegate.createItem(in: root, type: "custom")
        #expect(offeredName == "未命名.txt")
        #expect(manager.fileExists(atPath: root.appendingPathComponent("清单.json").path))
    }
}
