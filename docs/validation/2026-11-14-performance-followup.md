---
title: 性能与内存增量优化实施验证
status: active
last_updated: 2026-11-14
related_plan: ../superpowers/plans/2026-11-14-performance-followup.md
related_spec: ../superpowers/specs/2026-11-14-performance-followup-design.md
---

# 性能与内存增量优化实施验证

[返回索引](../README.md) · [计划](../superpowers/plans/2026-11-14-performance-followup.md) · [规格](../superpowers/specs/2026-11-14-performance-followup-design.md) · [基线原始数据](data/2026-11-14-performance-followup.json)

## 范围与环境

基准 `47b2527`；2026-11-14，arm64 / macOS 27.2.1（26B131），Apple M4 Pro（Mac16,8），24 GB。全部使用纯代码合成样本与临时目录，未读取用户文件、未运行用户数据库。测量构建为 Release 配置加 `ENABLE_TESTABILITY=YES` 命令行覆盖（`@testable` 依赖；交付 Release 构建仍为标准配置）。工具为 Swift Testing 内计时（`Date`，毫秒精度）与 `task_vm_info.phys_footprint` 内存读数，主线程响应用心跳间隔（计划周期 20 ms）采样；Time Profiler / Allocations 未运行（见未测范围）。计时每组 20 次，冷热分开；内存场景为单进程内独立模型实例加 autoreleasepool，非独立应用启动。原始值含 p50/p95/max，完整数据见 JSON，未移除慢样本。

## 基线测量结果（优化前）

### 截图贴图与关闭（`imageRender`）

| 样本 | 冷 rendered() p50/p95 | 暖 p50 | 内存阶段（init → 无标注 → 有标注 → 撤销后） | 关闭后 2 s |
|---|---|---|---|---|
| 4K sRGB | 2.5 / 12.3 ms | ≈0 ms | 183 → 214 → 246 → 278 MB | 151 MB |
| 8K sRGB | 11.3 / 55.0 ms | ≈0 ms | 404 → 531 → 658 → 784 MB | 278 MB |
| 1080p 透明 | 0.8 / 3.1 ms | ≈0 ms | 293 → 301 → 309 → 317 MB | 285 MB |
| 3000×1200 非对称 | 1.5 / 11.4 ms | ≈0 ms | 313 → 327 → 340 → 354 MB | 299 MB |

内存读数为测试进程整体 phys_footprint，包含测试自身常驻；组内增量才是画布成本。8K 场景撤销后比有标注时又增约 126 MB，与「revision 变化后旧 renderCache 仍被模型持有」的代码审查结论一致，是任务 2 的基线证据。每场景独立运行 5 次内存重复的要求以单进程 20 次冷迭代加 1 次内存阶段近似，未做独立应用启动重复（见未测范围）。

### 颜色与位深等价（`colorEquivalence`）

| 输入 | 源图属性 | 无标注输出属性 | 公共 sRGB 字节相等 | 指纹（无标注/有标注/撤销后） |
|---|---|---|---|---|
| sRGB 1600×1000 | sRGB / 8bpc / alphaInfo 5 | DeviceRGB / 8bpc / alphaInfo 1 | 是 | 92886074 / b069a7f5 / 92886074 |
| Display P3 1600×1000 | P3 / 8bpc / alphaInfo 5 | DeviceRGB / 8bpc / alphaInfo 1 | 是 | bdfad0ae / 306dfb8b / bdfad0ae |
| 灰度 1600×1000 | Gray Gamma2_2 / 8bpc / 无 alpha | DeviceRGB / 8bpc / alphaInfo 1 | 是 | eb8343bc / dffcc93d / eb8343bc |
| sRGB 透明 1600×1000 | sRGB / 8bpc / alphaInfo 1 | DeviceRGB / 8bpc / alphaInfo 1 | 是 | e4f8aa83 / cd56f5fd / e4f8aa83 |

四类输入在公共 sRGB 空间字节全部相等（比较方式为两侧分别绘制到同一 sRGB RGBA8 上下文后逐字节比较，非压缩文件字节）。当前路径会把 P3/灰度源重绘为 DeviceRGB 输出；无标注快路径若直接复用源图，输出的色彩空间标签与 alpha 标签将保持源图属性，公共空间像素仍等价。此表是任务 3 采用范围判定的依据；指纹可复核无标注/撤销后输出一致、有标注输出不同。

### 旧库首次唤起（`databaseMigration`，每次重建旧库）

| 记录数 | 旧 schema | 初始化+迁移 p50 / p95 | 主线程心跳 |
|---|---|---|---|
| 1 000 | 2 | 43.8 / 46.3 ms | — |
| 1 000 | 3 | 30.3 / 43.5 ms | — |
| 10 000 | 2 | 469.8 / 709.7 ms | blocked 455 ms，最大心跳间隔 514 ms |
| 10 000 | 3 | 311.2 / 355.2 ms | — |

主线程心跳场景独立测量：同步初始化 10 000 条 schema 2 旧库期间主线程停摆，20 ms 心跳的最大间隔 514 ms，与初始化耗时一致，是任务 4 的基线证据。迁移耗时构成以代码路径归因为逐行 meta/payload JSON 解码与重哈希（`ClipboardStore` 的 backfillColumns / rehashContentIdentity），非采样器实测。

### 连续搜索（`search`）

| 记录数 | 场景 | list() | groups() | matchingIDs 命中 | matchingIDs 未命中 | reload 组合 |
|---|---|---|---|---|---|---|
| 1 000 | 冷 | 4.6 ms | 0.04 ms | 0.8 ms | 0.3 ms | 4.9 ms |
| 1 000 | 暖 p50 | 4.2 ms | ≈0 ms | 0.7 ms | 0.4 ms | 5.2 ms（p95 13.1） |
| 10 000 | 冷 | 43.4 ms | 0.06 ms | 7.9 ms | 5.3 ms | 54.8 ms |
| 10 000 | 暖 p50 | 43.6 ms | ≈0 ms | 7.7 ms | 5.2 ms | 52.4 ms（p95 69.8） |

10 000 条时 reload 组合耗时的约 84% 来自 list() 全表 meta 解码，matchingIDs 子串扫描仅约 7.7 ms：瓶颈在解码而非扫描，构成任务 5 收益门槛的测量依据。收益是否「超过同机重复测量波动」由实施阶段按本表 p50/p95 与重复运行对照判断。

## 功能基线

- 引擎构建、19 项 Bridge 测试通过。
- 修改前 App 测试：174 tests / 21 suites 全部通过（15.0 s）。
- 加入测量工具后 Debug 全量：179 tests / 22 suites 全部通过（15.8 s）；测量测试默认跳过，`TEST_RUNNER_FASTBUDO_PERF_BASELINE=1` 时运行。
- Release 构建（标准配置）通过。

## 复现命令

```bash
bash scripts/build-engine.sh
xcodebuild test -scheme FastBudo -destination 'platform=macOS,arch=arm64' -derivedDataPath .build/xcode
xcodebuild -scheme FastBudo -configuration Release -destination 'platform=macOS,arch=arm64' -derivedDataPath .build/xcode build
TEST_RUNNER_FASTBUDO_PERF_BASELINE=1 xcodebuild test -scheme FastBudo -configuration Release ENABLE_TESTABILITY=YES \
  -destination 'platform=macOS,arch=arm64' -derivedDataPath .build/xcode -only-testing:FastBudoTests/PerformanceBaselineTests
```

测量工具位于 `AppTests/PerformanceBaselineTests.swift`，输出 `PERF_BASELINE` JSON 行；合成样本构造器 `EditorFixtures` 同时供功能回归复用。

## 任务 2 实施结果：及时释放失效的全尺寸结果

实现为 `ImageEditorModel.revision` 的 `didSet { renderCache = nil }`，单一失效点覆盖 append/undo/redo/translate/setTextSize 五个写入点。新增回归：`annotationChangeReleasesCachedResult`、`mutationReleasesPreviousRender`（5 个参数化用例，先在旧代码上确认失败）、`exportSnapshotSurvivesAnnotationChange`（已取得的导出快照在标注变更后内容不变，下一次导出反映新 revision）。ImageEditorTests、ScreenshotTests 全部通过。

测量补充结论（与基线认知的修正）：

- 旧实现 `renderCache` 是**替换语义**：每次 `rendered()` 覆盖旧缓存，同一时刻模型只持有一份全尺寸画布，不是逐次累积。任务 2 消除的是「标注变更后、下次导出前」模型驻留过时画布的窗口（撤销后不再导出的场景，差额为一份画布，8K 约 132 MB）。
- 模型层释放由 weak 引用断言直接验收（A3）；进程 `phys_footprint` 在单次撤销场景下不区分「释放后空闲」与「持有」（释放页被 allocator 保留/复用，且读数受运行历史影响：同场景两次运行分别为 147 MB 与 103 MB），因此不以进程读数宣称驻留收益，列入实机验证范围。
- 缓存寿命循环（12 轮渲染 + 6 轮撤销重渲染，4K）新旧实现曲线均平稳：循环内释放与分配复用同一批页。原始数据见 JSON 的 `cacheLifetimeCycle` 记录。

## 任务 3 实施结果：无标注贴图复用源图

`rendered()` 在缓存命中之后增加快路径：无标注且源图为 8bpc 时直接以 `NSImage(cgImage:size:)` 复用源图，不再重绘全尺寸画布。采用范围以任务 1 基线为依据：8bpc 的 sRGB/P3/灰度/透明四类输入在公共 sRGB 空间与重绘输出字节全部相等；16bpc 等未测位深保留原渲染路径，维持「转换为 8bit DeviceRGB 输出」的既有语义。新增回归：`unannotatedRenderReusesSourcePixels`（旧代码上先失败）、`unannotatedAfterUndoReusesSourceAgain`（撤销至空白恢复复用、重做回到有标注渲染）、`unannotatedRenderKeepsSourceIdentity`（sRGB/P3/灰度/透明/Retina 参数化：输出身份、尺寸、方向与透明通道）、`pinButtonDeliversSourceEquivalentImage`（真实按钮驱动的贴图出口核对）。ImageEditorTests、ScreenshotTests 全部通过。

贴图出口测量对比（`imageRender` 场景重跑）：

| 样本 | 冷 rendered() p50（基线 → 现在） | 无标注渲染内存（基线 → 现在） |
|---|---|---|
| 4K sRGB | 2.5 ms → 0.0 ms | 214 MB → 119 MB（不创建画布） |
| 8K sRGB | 11.3 ms → 0.0 ms | 531 MB → 137 MB（消除约 132 MB 画布分配，即宽×高×4 的实测节省） |
| 1080p 透明 | 0.8 ms → 0.0 ms | 301 MB → 264 MB |
| 3000×1200 非对称 | 1.5 ms → 0.0 ms | 327 MB → 272 MB |

色彩空间标签语义变化：快路径输出保持源图属性（sRGB/P3/灰度、alpha 标签），基线路径统一输出 DeviceRGB/带 alpha；公共 sRGB 空间像素字节全部相等（`equal=True`）。PNG 出口（`renderedPixels()` 无标注快路径）本轮之前已直接编码源图，不受影响。

## 任务 4 实施结果：后台初始化数据库并合并首次请求

`database()` 改为异步共享任务：首个调用者在后台（`Task.detached`）执行 `ClipboardStore(directory:)` 初始化与迁移，所有等待者等待同一任务；任务结束时自行清除在途状态，成功才缓存连接，失败可重试。六个调用点（poll/reload/loadDetail/pin/work/copy）全部改为 await：poll 的 `captureInFlight` 在创建任务前设置、payload/policy/来源在等待前于主线程快照；work 的 `loading` 提前到等待前、defer 覆盖初始化失败；copy 的 `copying` 保持等待前设置。reload 在初始化等待后先核对 generation 与取消再提交查询；loadDetail 同样核对。隐藏/停止不取消共享迁移。新增回归：`databaseOpeningCanRetryAfterFailure`（首次失败后可重试）、`firstReloadKeepsMainResponsiveDuringMigration`（1 万条 schema 2 旧库迁移期间主线程 20 ms 心跳继续，最大间隔断言 < 200 ms；旧同步实现的基线最大间隔为 514 ms，会命中失败）、`concurrentFirstReloadInitializesOnce`（20 个并发首次 reload 与详情读取后状态一致）。剪贴板全部 41 项测试通过。

迁移耗时复测与基线一致（迁移逻辑未改，仅移出主线程）：1 万条 schema 2 p50 469.8 → 473.8 ms，schema 3 311.2 → 322.8 ms，均在重复测量波动内；同步路径的心跳模拟（blocked 455 → 506 ms）同样稳定。「仅初始化一次」以共享任务结构与并发一致性测试验证，未在生产代码增加计数属性，也未逐点采样调用轨迹。

## 任务 5 实施结果：搜索快照复用（收益门槛通过后实施）

**收益门槛判定**：基线显示 10 000 条时 reload 组合 p50 52.4 ms，其中 list() 全表 meta 解码约 43.6 ms（84%），matchingIDs 子串扫描仅 7.7 ms——瓶颈在解码而非扫描，收益远超重复测量波动（1 000 条组合仅 5.2 ms，此规模无感）。满足规格 C4 的实施条件，实施。

实现：`reload(searchOnly:)` 保守默认值（现有调用仍完整刷新），仅面板 query task 传 `true`。内部新增数据版本、快照有效性与累积完整刷新要求，继续复用 reloadGeneration/reloadTask/reloadRequested：纯搜索只在快照有效时跳过 list/groups 仅重新匹配；任何写入（poll 采集、work 操作、copy 最近使用）使快照失效并要求完整刷新；在途结果按 generation、查询 generation 与数据版本核对后才发布，查询失败不把快照标成有效；完整刷新期间的新搜索不会降级为只读 ID；hide/stop 沿用现有失效机制。发布完整快照时一并置快照有效。copy 保留本地排序路径。

新增回归 `searchDuringWritesKeepsResultsFresh`：搜索期间串行执行删除、改分类、导入与复制（work 的 loading 门控拒绝并发操作，故逐项等待完成），最终状态与独立完整刷新对照一致；`rapidSearchAndReloadKeepLatestResults` 与 `cancelledReloadDoesNotReplaceVisibleItems` 保持通过。剪贴板全部 42 项测试与全量 191 项测试通过。

「纯搜索不调用 list/groups」以实现结构核验（纯搜索分支仅含 matchingIDs 调用），未加生产日志。controller 层预期收益由基线推算：10 000 条连续搜索每次跳过约 43.7 ms 的全表解码（52.4 → 约 7.7 ms），未单独复测 controller 端到端计时。

## 规格验收（A/B/C 逐项）

| 编号 | 结论 | 依据 |
|---|---|---|
| A1 相同 revision 复用、变更不复用 | 通过 | `renderResultIsReusedUntilAnnotationsChange`；`mutationReleasesPreviousRender`（append/undo/redo/translate/setTextSize 五写入点，旧代码先失败） |
| A2 无标注不重绘、输出等价 | 通过 | `unannotatedRenderReusesSourcePixels`、`unannotatedRenderKeepsSourceIdentity`（sRGB/P3/灰度/透明/Retina）、`colorEquivalence` 测量公共 sRGB 字节相等；16bpc 保留原路径并记录 |
| A3 变更后不持有旧全尺寸结果 | 通过 | `annotationChangeReleasesCachedResult`（weak 断言）、`exportSnapshotSurvivesAnnotationChange`（在途快照有效、下次导出新 revision）；进程 footprint 不作为证据（见任务 2 节说明） |
| A4 有标注/撤销/重做/贴图/关闭行为不变 | 单元通过，实机待验 | ImageEditorTests/ScreenshotTests 全绿；`pinButtonDeliversSourceEquivalentImage` 为单元级按钮驱动；真实窗口关闭释放与多屏混合缩放需实机 |
| B1 初始化不阻塞、不重复初始化 | 通过 | `firstReloadKeepsMainResponsiveDuringMigration`（迁移期间主线程心跳继续）；`concurrentFirstReloadInitializesOnce`（20 并发一致） |
| B2 失败可重试、旧库迁移保持 | 通过 | `databaseOpeningCanRetryAfterFailure`；schema 2/3 迁移、去重、回滚既有测试全绿 |
| B3 占用标记与快照输入 | 通过 | poll 的 `captureInFlight`、work 的 `loading`、copy 的 `copying` 均在等待前设置且 defer 复位；`optInSkipsExistingContentAndPauseStopsCapture`、`copyRespectsClosePreference` 保持 |
| B4 隐藏/停止/恢复语义 | 通过 | `hidingReleasesDetail`、`pausedTimerKeepsShortcutAndSkipsOldContent`、`cancelledReloadDoesNotReplaceVisibleItems` 保持；已开始事务不受取消影响（共享任务不因等待者取消中断） |
| C1 纯搜索不全表解码 | 通过（结构核验） | 纯搜索分支仅含 matchingIDs 调用；无生产日志，端到端计时未单独复测 |
| C2 写入不留旧结果、隐藏重开刷新 | 通过 | `searchDuringWritesKeepsResultsFresh`（删除/改分类/导入/复制交错，与独立完整刷新对照一致） |
| C3 中文/emoji/大小写/`%`/`_` 字面匹配 | 通过 | `rapidSearchAndReloadKeepLatestResults`、`metadataEditsPreservePayloadAndLiteralSearch` 等既有测试保持 |
| C4 基线热点才实施 | 通过（门槛判定） | 基线 list() 43.6 ms 占 reload 组合 84%，收益约 85% 超过测量波动；实施于任务 5 |

## 未测范围

- Time Profiler / Allocations 采样器归因未运行：headless 下附加测试宿主进程未实施；归因以分项计时（list/groups/matchingIDs 分离、迁移分 schema 计时）与主线程心跳间隔替代，已在各节注明结论来源。
- 独立应用启动的内存重复（每场景 ≥5 次冷启动）、真实应用常驻内存与长期泄漏：未测，需实机验证。
- 真实窗口交互（贴图后关闭窗口的释放曲线、多屏混合缩放、Retina 逐像素显示观感）、Finder 集成：未测，属实机验证范围；`pinButtonDeliversSourceEquivalentImage` 仅覆盖单元级按钮驱动。
- 实机验证清单（合成内容）：复制/保存/贴图、撤销重做、关闭释放、旧库首次唤起流畅度、搜索中采集/复制后排序、隐藏重开。
- Intel 与 macOS 27 以下系统未测；本轮基线不构成跨机器门槛。
- 1 千/1 万条样本仅覆盖文本记录；图片/文件类大负载记录未入样本。
- controller 层纯搜索端到端计时未单独复测，收益为基线推算值（见任务 5 节）。
