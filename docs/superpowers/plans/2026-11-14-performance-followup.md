---
id: PLAN-20261114-performance-followup
title: 性能与内存增量优化实施计划
status: active
updated: 2026-11-14
related_spec: ../specs/2026-11-14-performance-followup-design.md
---

# 性能与内存增量优化实施计划

> 执行者：实施时加载 `superpowers:executing-plans`，按复选项逐步完成；当前仅产出计划，未启动实施。

**目标：** 在现有行为不变的前提下减少截图重复绘制、失效缓存持有和首次数据库操作阻塞，并根据测量决定是否优化搜索。

**架构：** 复用 ImageEditorModel、ClipboardController 和 ClipboardStore；图像结果 interface 保持，数据库获取在内部异步化，搜索沿用单在途查询机制。不增加通用抽象。

**技术栈：** Swift 6、SwiftUI/AppKit、CoreGraphics、SQLite、Swift Testing。

**规格：** [增量优化规格](../specs/2026-11-14-performance-followup-design.md)，其中 A/B/C 编号为验收依据。

[返回文档索引](../../README.md)

## 全局约束

- 当前兼容基线为 Apple Silicon / macOS 27；其他版本必须实测后再声明。
- AppKit 粘贴板与 UI 操作留在主线程；数据库、文件复制和纯文本转换避免阻塞主线程。
- 用户文件不能作为破坏性测试样本；失败、取消、空间不足测试只使用专用临时数据。
- 不降低图像质量、历史容量或采集频率；不修改 schema、备份格式、第三方引擎和 project.yml。
- 不推送、发布、安装或重启用户应用。后续若授权本地提交，提交信息用中文，执行署名与私有路径门禁。
- 规格所有约束适用于每项任务；历史验证结果不能替代本轮运行。

## 文件地图与顺序

| 文件 | 用途 | 步骤 |
|---|---|---|
| `App/Screenshot/ImageEditor.swift` | 原图复用与缓存失效 | 2、3 |
| `AppTests/ImageEditorTests.swift` | 图像一致性、缓存寿命与出口回归 | 1–3 |
| `AppTests/ScreenshotTests.swift` | 贴图、关闭与窗口现有回归 | 2、3、6 |
| `App/Clipboard/ClipboardController.swift` | 异步获取数据库及搜索快照协调 | 4、5 |
| `App/Clipboard/ClipboardPanel.swift` | 搜索任务选择纯搜索刷新 | 5（条件） |
| `AppTests/ClipboardTests.swift` | 迁移、并发、搜索与失败回滚 | 1、4、5 |
| `docs/validation/2026-11-14-performance-followup.md` | 实施时新建，记录基线、结果和未测范围 | 1、6 |
| `docs/validation/data/2026-11-14-performance-followup.json` | 实施时新建，存合成样本原始测量 | 1、6 |
| `ARCHITECTURE.md`、`CHANGELOG.md`、`docs/README.md` | 实施后同步实际行为与验证入口 | 6 |

顺序：1 → 2 → 3 → 4 → 5（测量决定）→ 6。各修复独立验收；一个任务失败不扩大修改到其他模块。

## 任务 1：冻结功能与性能基线

**输入：** 当前提交和现有测试；**产出：** 临时合成样本、基线记录及性能证据，不修改生产行为。

- [ ] 检查 `git status --short`、`git rev-parse HEAD`；基准审查为 `47b2527`，如有漂移重新核对相关调用点，保护已有改动。
- [ ] 依次运行引擎构建和原有测试，记录任何既存失败，不把 build-for-testing 成功写成测试通过。

```bash
bash scripts/build-engine.sh
xcodebuild test -scheme FastBudo -destination 'platform=macOS,arch=arm64' -derivedDataPath .build/xcode
xcodebuild -scheme FastBudo -configuration Release -destination 'platform=macOS,arch=arm64' -derivedDataPath .build/xcode build
```

- [ ] 复用 ImageEditorTests.fixture()/textFixture()，扩展专用合成透明、非对称、sRGB/P3/灰度图；记录无标注/有标注/撤销后的像素输出，不以压缩文件字节一致作为判据。
- [ ] 使用 ClipboardTests 现有临时目录和 NSPasteboard.withUniqueName() 模式生成 1千/1万条数据；从已有 schemaTwoDatabaseMigratesColumnsWithoutLosingData 和 legacyFlavorDuplicatesMergeWithoutRewritingPayload 构造旧库，不使用用户数据库。
- [ ] 按规格测量规则记录截图贴图/关闭、旧库首次唤起、连续搜索的原始数据；Time Profiler/Allocations 和主线程采样用于归因，真实应用仅处理本轮合成内容。
- [ ] 实施时创建验证记录并登记索引；证据字段至少包括 commit、系统/硬件、Release、样本、冷热状态、次数、工具、计时值、峰值、关闭后曲线、错误。无法测得的字段明确标记“未测”及原因，不填估算收益。

## 任务 2：及时释放失效的全尺寸结果

**修改：** ImageEditor.swift、ImageEditorTests.swift。**interface：** 保留模型现有方法和 revision 只读访问；**验收：** A1/A3/A4。

- [ ] 在 ImageEditorTests 内加入生命周期回归，先确认旧代码失败；复用现有 fixture，不读取外部图片：

```swift
@Test func annotationChangeReleasesCachedResult() throws {
    let model = ImageEditorModel(image: try fixture())
    weak var previous: NSImage?
    try autoreleasepool {
        previous = try model.rendered()
    }
    #expect(previous != nil)
    model.append(ImageAnnotation(tool: .rectangle,
        points: [CGPoint(x: 10, y: 10), CGPoint(x: 20, y: 20)]))
    #expect(previous == nil)
}
```

- [ ] 检查所有 revision 写入点后，以单一失效点覆盖新增、撤销、重做、移动、文字缩放；最小实现为属性观察：

```swift
private(set) var revision = 0 {
    didSet { renderCache = nil }
}
```

- [ ] 参数化或逐项测试 undo/redo/translate/setTextSize；每次先构建缓存，变更后确认旧对象不再被模型持有。引用留在导出任务期间不要求其提前释放。
- [ ] 保留 renderResultIsReusedUntilAnnotationsChange、显示缓存尺寸容差及 PNG/保存现有测试；追加“取得导出图像后修改标注”的测试，确认导出快照有效且下一次导出使用新 revision。
- [ ] 跑 ImageEditorTests、ScreenshotTests，重复任务 1 的缓存寿命场景；通过后作为独立变更点保留。失败仅撤回该任务改动。

## 任务 3：无标注贴图复用源图

**修改：** ImageEditor.swift、ImageEditorTests.swift。**interface：** rendered() / renderedPixels() 不改签名；贴图调用方无需新增参数。**验收：** A1/A2/A4。

- [ ] 在 ImageEditorTests 中先加原图共享与尺寸测试，旧实现应在图像身份断言失败：

```swift
@Test func unannotatedRenderReusesSourcePixels() throws {
    let model = ImageEditorModel(image: try fixture())
    let result = try model.rendered()
    var rect = CGRect(origin: .zero, size: result.size)
    let pixels = try #require(result.cgImage(forProposedRect: &rect,
                                            context: nil, hints: nil))
    #expect(pixels === model.source)
    #expect(result.size == model.size)
    #expect(try model.rendered() === result)
}
```

- [ ] 将以下快路径放在 rendered() 命中缓存之后、创建 CGContext 之前；只在任务 1 的颜色/位深基线确认等价的输入范围采用：

```swift
if annotations.isEmpty, let source {
    let image = NSImage(cgImage: source, size: size)
    renderCache = (revision, image)
    return image
}
```

- [ ] 如果直接复用改变某类输入的显示颜色或位深语义，不普遍启用；先保留该类原路径并写明判定依据。若无法形成可靠且简单的输入判定，跳过本快路径，任务 2 可独立交付。
- [ ] 复用 copyWritesPNGThenClosesEditor 的实际按钮驱动模式覆盖“贴图”，核对收到的 NSImage 尺寸、方向与透明像素；保留 renderedPixels() 已有 PNG 快路径，不增加一次无用转换。
- [ ] 补撤销至空白后再次贴图、重做后贴图、P3/灰度/透明图及 Retina 回归，运行 ImageEditorTests、ScreenshotTests。
- [ ] 重复大图贴图基线，确认消除重复全尺寸画布；记录实际内存曲线而非使用宽×高×4 作为实测节省量。

## 任务 4：后台初始化数据库并合并首次请求

**修改：** ClipboardController.swift、ClipboardTests.swift。**消耗：** 现有 ClipboardStore.init(directory:)；**产出：** 私有 database() async throws，其他公开动作签名保持。**验收：** B1–B4。

- [ ] 先增加首次访问失败后可重试的功能测试；该用例可能基线已通过，用于防止异步改造引入回归：

```swift
@Test func databaseOpeningCanRetryAfterFailure() async throws {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent(UUID().uuidString)
    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally(); try? FileManager.default.removeItem(at: root) }
    try Data([0]).write(to: root)
    let controller = ClipboardController(board: board, directory: root)
    await controller.reload()
    #expect(controller.items.isEmpty)
    try FileManager.default.removeItem(at: root)
    let db = try ClipboardStore(directory: root)
    let id = try db.capture(.text("初始化重试"), source: "Tests", policy: .standard)
    await controller.reload()
    #expect(controller.items.map(\.id) == [id])
}
```

- [ ] 在 ClipboardInteractionTests 增加主线程响应回归：临时 SQLite 第二连接持有排他锁，后台 500 ms 后释放；主线程定时心跳每 20 ms 记录一次，同时触发首次 reload。旧实现表现为初始化期间主线程停止响应，新实现初始化期间心跳继续。不要把精确毫秒阈值作为跨机器 CI 硬门槛；该测试以事件先后为断言，超时只作失败保护。
- [ ] 使用下述任务所有权结构；清理由共享任务执行一次，不能由每个等待者各自 defer 清空，避免失败重试时旧等待者清掉新任务：

```swift
private var databaseTask: Task<ClipboardStore, Error>?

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
```

- [ ] 检索全部 database() 调用点：poll、reload、loadDetail、pin、work、copy，逐个改为 await。poll 在创建任务前设置 captureInFlight；work 在等待前设置 loading；copy 保持已有 copying，defer 复位。policy/source/payload 等输入在等待前快照，AppKit 读取保持主线程。
- [ ] reload 在初始化等待后先核对取消/generation，再提交查询；详情沿用 detailGeneration；stop/hide 不取消共享迁移，但抑制过期 UI 发布。不能将正在执行的迁移提前关闭或变为半完成状态。
- [ ] 增加 20 个并发首次 reload 与读取详情的场景，确认最终状态一致、无锁错误；用调试断点/初始化调用轨迹验证仅一次创建，记录到验证文档，不为计数新增生产公开属性。
- [ ] 运行 ClipboardStoreTests、ClipboardInteractionTests，保留旧库迁移、去重、暂停采集、排序和事务回滚测试；重复旧库首次唤起测量。迁移自身耗时可以不变，但主线程响应必须改善。

## 任务 5：搜索快照复用，先做收益门槛

**修改：** 仅收益成立时改 ClipboardController.swift、ClipboardPanel.swift 和 ClipboardTests.swift。**验收：** C1–C4。

- [ ] 比较 1千/1万条连续搜索中 list/meta 解码与 matchingIDs 的耗时。若瓶颈在子串扫描或基线差异落在噪声内，将本任务标记为“测量后跳过”，附证据，直接进入任务 6。
- [ ] 收益成立时先扩展 rapidSearchAndReloadKeepLatestResults：通过现有 work/采集入口在搜索期间插入、删除、改分类、复制、导入；最后结果与独立完整刷新对照。保留 cancelledReloadDoesNotReplaceVisibleItems。
- [ ] 给现有 reload 增加保守默认值，公开现有调用仍完整刷新；仅面板的 query task 传 true：

现有方法签名改为 `func reload(searchOnly: Bool = false) async`，保留方法体并在原循环内实现下表；ClipboardPanel 的 query task 最后一句改为：

```swift
await controller.reload(searchOnly: true)
```

不新增第二条查询管线，继续保持 await 到请求完成的语义：

| 事件 | 快照/请求变化 | 返回结果的处理 |
|---|---|---|
| query 改变、快照有效 | 请求纯匹配；增加查询 generation | 同 generation 且数据版本相同才发布 |
| 普通 reload 或快照无效 | 累积完整刷新要求 | 读取 items/groups/matched，一次发布 |
| 数据写入成功 | 数据版本增加、快照失效 | 在途旧版本结果丢弃；可见时完整刷新 |
| 完整刷新期间新搜索 | 完整刷新要求保持 | 最新 query 再匹配，不能降级为只读 ID |
| hide/stop | 沿用现有查询失效 | 不发布过期列表；show 完整刷新 |
| 查询失败 | 不把快照标成有效 | 保留错误处理，下次完整刷新重试 |

- [ ] 内部仅增加数据版本、快照有效性和累积完整刷新要求；继续复用 reloadGeneration/reloadTask/reloadRequested。写入点逐项核对 poll、work、copy；work 保守失效（含导出）以减少操作分类，不增加写入类型枚举。
- [ ] copy 保留局部排序路径，但让在途快照失效；分类、队列和回复管理都经 work 触发刷新。发布完整快照时一并设置版本，禁止“各查询跨写入但仍标为新版本”的结果。
- [ ] 用调试轨迹验证纯搜索不调用 list/groups；跑完整剪贴板测试，重复性能基线。实际收益未超过波动或一致性测试失败时撤回本任务，不影响 A/B。

## 任务 6：整体验收、文档与交付

- [ ] 完整运行任务 1 的 App 测试与 arm64 Release；归档代码未改不要求重复全套 Bridge；如实施范围扩大到归档须按 AGENTS.md 增加对应验证。
- [ ] 实机用合成内容验证复制/保存/贴图、撤销重做、关闭释放、多屏混合缩放，以及旧库首次唤起、搜索中采集/复制排序/隐藏重开。工具测试不能替代这些结果。
- [ ] 填写验证记录：A1–A4、B1–B4、C1–C4 逐项为“通过 / 失败 / 未测 / 测量后跳过”，附命令、原始数据和环境。无测量不写百分比；无目标硬件不写兼容已验证。
- [ ] 仅实际实施后更新 ARCHITECTURE 与 CHANGELOG 未发布条目，新验证记录登记 docs/README。计划状态与规格状态按真实进度维护。
- [ ] 执行文档门禁、相关相对链接检查与 diff 检查：

```bash
python3 "$HOME/.codex/skills/ai-project-standards/scripts/validate-project-standards.py" --root .
git diff --check
```

- [ ] 最后检查差异只包含本计划范围。当前无提交授权，保留本地改动；如后续授权提交，先按 enforce-conventions 读取实际 Agent 署名映射，再运行 `python3 scripts/check-private-paths.py --staged`，不得推送或发布。

## 执行记录

2026-11-14：计划与配对规格已编写；代码仍未修改，功能测试和性能基线尚未执行。实施开始前确认授权范围，并将规格从 draft 调整为实际生效状态；测试或实机条件不足时如实记录，不以历史通过结果代替。

2026-11-14（实施）：六个任务全部执行完毕。任务 1 建立基线（174 项既有测试通过，测量数据入 `docs/validation/data/2026-11-14-performance-followup.json`）；任务 2 以 `revision didSet` 释放失效缓存；任务 3 无标注 8bpc 复用源图（8K 冷渲染 11.3→0.0 ms，无标注画布分配消除）；任务 4 数据库初始化移后台（万条迁移期间主线程心跳继续，并发单次初始化）；任务 5 门槛判定通过后实施搜索快照复用（纯搜索跳过全表解码，写入自动失效）。新增测量工具 `AppTests/PerformanceBaselineTests.swift`（默认跳过，`TEST_RUNNER_FASTBUDO_PERF_BASELINE=1` 启用）。全量 191 项 App 测试、19 项 Bridge、Release 构建通过。逐项验收见[验证记录](../../validation/2026-11-14-performance-followup.md)；A4 关闭/多屏、独立启动内存等实机项未测，已在未测范围列明。本轮无提交授权，改动保留在本地工作区。
