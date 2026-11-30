---
title: FastBudo 架构
status: active
last_updated: 2026-11-24
---

# FastBudo 架构

本文描述当前主分支实现。开发约束见 [AGENTS.md](AGENTS.md)，使用与构建见 [README](README.md)，发布变化见 [变更日志](CHANGELOG.md)。设计、计划与验证统一从 [文档索引](docs/README.md) 进入；历史设计不代表现有行为。

## 系统边界

FastBudo 是本地 SwiftUI / AppKit macOS 应用，由主应用、Finder Sync 扩展和随包分发的压缩引擎组成。没有 Web 壳、后台服务或云同步。当前工程与验证基线为 Apple Silicon / macOS 27。

```mermaid
flowchart LR
  Finder[Finder 右键扩展] -->|专用粘贴板 + URL scheme| App[主应用]
  Services[系统服务 / 打开文件] --> App
  App --> Queue[归档任务队列]
  Queue --> Engine[7zz / ArchiveBridge + 7z.so]
  Engine --> Output[暂存目录 → 排他提交输出]
  Pasteboard[系统剪贴板] --> Controller[ClipboardController]
  Controller --> Store[本地 SQLite]
  Controller --> Panel[剪贴板浮窗]
```

## 模块地图

| 模块 | 责任与主要入口 |
|---|---|
| 应用生命周期 | [FastBudoApp.swift](App/FastBudoApp.swift)、[AppDelegate.swift](App/AppDelegate.swift)：菜单栏、设置、任务窗口及外部请求分发 |
| 版本更新 | [UpdateChecker.swift](App/UpdateChecker.swift)、[UpdateInstaller.swift](App/UpdateInstaller.swift)：正式版检查、发布包校验、同卷替换与重启 |
| 登录项 | [LoginItem.swift](App/LoginItem.swift)：通过 `SMAppService.mainApp` 管理，状态以系统为准 |
| Finder 入口 | [FinderSync.swift](FinderExtension/FinderSync.swift)、[FinderRequest.swift](Shared/FinderRequest.swift)：菜单快照、请求传递与校验 |
| 新建 | [NewItem.swift](App/NewItem.swift)、[AppDelegate.swift](App/AppDelegate.swift)、[NewItemTypes.swift](Shared/NewItemTypes.swift)：创建前命名、排他创建与常用后缀 |
| 归档调度 | [ArchiveModel.swift](App/ArchiveModel.swift)：串行任务、进度、取消、重试与展开确认 |
| 归档执行 | [ArchiveEngine.swift](App/ArchiveEngine.swift)、[ArchiveFiles.swift](App/ArchiveFiles.swift)：快照、子进程、文件复制及输出提交 |
| 原生桥接 | [ArchiveBridge.cpp](Native/ArchiveBridge.cpp)：结构化枚举、安全条目校验与解压 |
| 剪贴板协调 | [ClipboardController.swift](App/Clipboard/ClipboardController.swift)、[ClipboardCapture.swift](App/Clipboard/ClipboardCapture.swift)：采集、查询、复制与刷新 |
| 剪贴板数据 | [ClipboardStore.swift](App/Clipboard/ClipboardStore.swift)、[ClipboardItem.swift](App/Clipboard/ClipboardItem.swift)：SQLite、内容编码、备份及缩略图 |
| 剪贴板界面 | [ClipboardPanel.swift](App/Clipboard/ClipboardPanel.swift)、[ClipboardHotKey.swift](App/Clipboard/ClipboardHotKey.swift)：列表、详情与全局快捷键 |

## 生命周期与 Finder 请求

普通启动或再次点击应用图标打开设置；服务或文件触发时避免抢占设置窗口。关闭最后一个主窗口后切换为 accessory，移出 Dock，但菜单栏和剪贴板入口继续运行。

Finder 扩展处于独立沙箱进程，只构造菜单和请求，不执行压缩。菜单 tag 映射到扩展内部的请求快照。文件 URL 放入专用 `NSPasteboard`，`fastbudo://compress|create` 仅传递粘贴板名称与动作参数。主应用验证 scheme、host、参数唯一性及本地文件 URL；新建请求必须只有一个目标目录。系统“服务”经 [ServicesProvider.swift](App/ServicesProvider.swift) 和 [ServiceInput.swift](App/ServiceInput.swift) 进入归档流程。

常用新建后缀通过本机分布式通知同步，扩展独立缓存配置；不是共享数据库。选择项必须有共同父目录，跨目录搜索结果不猜测新建位置。创建任务在后台使用排他文件操作，遇重名自动编号，不覆盖已有内容。命名使用非激活浮窗，窗口单独接收键盘输入，确认或取消时关闭。

## 归档数据流与安全边界

1. `ArchiveModel` 在主线程管理串行队列；`ArchiveEngine` 后台执行，锁保护子进程与取消状态。
2. 创建专属 `.fastbudo-UUID` 工作目录，归并输入路径并复制快照。复制按 1 MiB 分块，并逐块释放临时对象；当前仍是普通复制，没有 clone 或硬链接快照。
3. 创建归档调用随包 `7zz`；条目枚举和解压使用 `ArchiveBridge` 与 `7z.so`。tar.gz 使用中间 tar。分卷准备复用匹配计算，但仍需扫描并排序相邻目录内容。
4. 桥接验证条目类型、路径与资源预算，再写入暂存目录。人类可读的 `7zz` 列表不能充当路径安全边界；list 返回结构化条目，extract 成功仅返回 `{"ok":true}`。
5. 完成元数据与 quarantine 处理后，通过排他重命名提交输出；不覆盖输入或已有输出。失败、取消清理本任务工作目录，遗留路径记录到偏好设置供后续处理。

密码只经标准输入管道传递。引擎初始化时忽略 `SIGPIPE`；子进程在读 stdin 前退出导致写入失败时继续读取其结构化错误，按任务失败处理，不终止主应用。子进程输出上限为 64 MiB，取消会终止子进程。展开大小、数量与压缩比超过阈值时要求确认，但确认不能绕过路径校验。结果 URL 历史最多保留 20 项，不影响磁盘文件。具体限制见 [README](README.md)。

## 剪贴板数据流与并发

`ClipboardController` 是主线程协调者。记录默认关闭；开启后每 0.5 秒检查 changeCount，timer 容差 0.1 秒。暂停时销毁 timer，恢复时跳过暂停期间的旧内容，快捷键保持独立。AppKit 粘贴板操作留在主线程，纯文本转换和数据库工作在后台执行。

采集过滤不支持的类型与敏感标记，并识别应用自身写入。允许文本、RTF、HTML、PNG、TIFF 和文件 URL，单条负载上限 20 MiB。负载校验、编码与 SHA-256 哈希在锁外完成，事务只处理数据库读写。去重键是内容身份的 SHA-256：文件取排序后的 URL 集合，图片取首选 PNG/TIFF 字节，其余取纯文本，没有可用身份时退回完整编码；HTML、RTF 表示随来源应用和复制时的鼠标悬停状态变化，不参与判定。命中已有记录只更新使用时间与来源，不重写内容列。最近使用时间、置顶与保护状态提升为数据库列，历史排序和清理聚合下推 SQL，不再逐行解码元数据；手动顺序独立保存。

数据库首次访问由共享后台任务完成（旧库迁移含逐行解码，不阻塞主线程），所有调用者等待同一任务，成功复用连接、失败清除在途状态可重试；等待者取消不中断迁移。查询最多保留一个进行中的 reload 任务，并合并最新请求；generation 丢弃过期结果，不依赖 SQLite interrupt。搜索请求仅在快照有效时跳过全表解码、只重新匹配（`searchOnly`），任何写入使快照失效并累积完整刷新要求，完整刷新期间的新搜索不降级为只读匹配；结果同时核对查询 generation 与数据版本。面板隐藏时采集只持久化，显示时再加载。列表缓存筛选结果，批量快照只重建一次；紧凑行使用 Equatable 降低刷新，时间标签按分钟更新，详情按需读取，图片预览降采样。

复制流程为“后台取内容及转换 → 主线程写粘贴板 → 后台更新使用时间 → 局部调整顺序”。复制使旧快照失效，必要时重新查询，避免旧结果覆盖最近使用排序；本地重排与数据库排序共用 `ClipboardItem.precedes` 单一规则。剪贴板使用带 nonactivatingPanel + floating 样式的 NSPanel；后台先用 orderFrontRegardless 显示面板，再取得键盘焦点，不调用 NSApp.activate 带出设置或任务窗口。实际窗口顺序验证见[后台唤起验证](docs/validation/2026-10-22-clipboard-background.md)。默认 Control+Shift+V 唤起；操作是复制，不自动向其他应用粘贴。

## 持久化与备份

截图与贴图由 [ScreenshotController](App/Screenshot/ScreenshotController.swift) 管理，按需请求屏幕录制权限。区域截图由 [ScreenshotRegionSelector](App/Screenshot/ScreenshotRegionSelector.swift) 提供箭头指针与透明选区层，使用鼠标事件坐标支持快速拖动；遮罩弹出时用 `CGWindowListCopyWindowInfo` 一次性取各屏应用窗口框（窗口层 0–8，排除本应用、完全透明窗口及后台/覆盖层进程的非普通应用窗口，主屏左上原点翻成 AppKit 左下原点；命中时优先取最上层的普通应用窗口，避免全屏覆盖层抢走识别），以 80 ms 低频轮询光标、仅在光标移动或拖动状态变化时重扫，命中窗口以蓝框高亮；未拖动单击整窗成片，拖动或按住 Control 仍按用户框选；完成后隐藏并返回 `RegionSelection`（抓取矩形、屏幕矩形与是否直接复制），面板经 `takeTransferredPanel()` 显式转交，屏幕与截图坐标的三处换算统一由 `CaptureGeometry` 实现。区域与全屏截图在触发瞬间先并发请求各显示器的冻结帧，等待本次抓取全部结束后再显示选区遮罩（`SCScreenshotManager`/`SCShareableContent`，ScreenCaptureKit 读取窗口服务器、一次性抓帧不激活应用、不收起正在显示的右键菜单/浮窗），各屏冻结帧同时作为选区背景与出图来源，选区确认后从所在显示器冻结帧按其缩放裁剪；冻结帧不可用（选区跨屏、所在屏无帧或无录制权限）时回退系统 `screencapture -R`/`-D` 抓取。抓取完成后将同一面板所有权转交给编辑器，在原选区位置显示，面板保留整个桌面范围，外围继续灰显且不显示窗口阴影；拖图只移动画布与工具，不移动桌面面板。取消或失败由控制器清理未转交面板，已转交但未用于编辑的面板在清理阶段关闭。图片点矩形与原始像素、透明工具占位区分别处理，工具条位于图片下方外侧并右对齐，目标屏空间不足时回退上方或图片内；提示/导出横幅与工具条同在一个 VStack，工具条外框高度按需预留横幅，横幅出现时改为底对齐以免被裁切。窗口截图仍由系统选取。选区与抓取各自最多等待 120 秒，退出时取消并释放选区续体。任务独占临时目录，完成后读取并清理。图片读取在后台进行，先检查大小与像素，拒绝超过 20 MiB 或四千万像素的内容。取消不写剪贴板，区域选择松开鼠标时按住 Control 将传入 `-c` 直接复制；系统窗口选择的 Control 点击保持原有语义。

[ImageEditor](App/Screenshot/ImageEditor.swift) 在原图坐标中保存标注并生成带标注的图片；同一 revision 的全分辨率结果只渲染一次，复制/保存/贴图共用缓存，revision 变化立即释放旧缓存；无标注且源图为 8bpc 时直接复用源图不重绘画布（16bpc 等位深保留重绘转换），画布另存显示分辨率副本并在标注或显示尺寸变化超过四分之一时重建。[PinnedImage](App/Screenshot/PinnedImage.swift) 使用非激活浮窗，自身作为面板 delegate，关闭时断开视图和模型持有环并通知持有者，标题栏、ESC 与批量关闭语义一致；图片区域的 AppKit 命中层按鼠标屏幕坐标增量移动所属面板，不修改图片模型。工具动作共用同一执行入口，纯宽度布局策略将动作切分为直显按钮与溢出菜单，只有放不下的动作进入“更多”。最多 10 张、合计四千万原图像素，不自动持久化。菜单栏提供显示和取消穿透的恢复入口。历史贴图读取完整 payload，不改写剪贴板或最近使用排序。五个全局入口（剪贴板、普通截图、贴图、快速复制、快速下载）共享现有 Carbon 注册实现，按事件 ID 区分剪贴板、截图与贴图。编辑器使用无标题图片浮窗，工具覆盖层不参与图片导出；六个标注工具各为独立按钮，点选即进入该工具、再点退出，「标注参数」按钮打开颜色/笔宽/文字边框弹层；工具条位于图片下方外侧并右对齐，文字画在透明背景的可选边框盒子里（原图像素两点定义盒子矩形，盒内自动换行、高度自适应），可整体移动与缩放，画布只在标注变化时重绘。[ShortcutRecorder](App/Screenshot/ShortcutRecorder.swift) 仅在窗口内接收录入事件；录入时暂停全部五个入口，释放按键或修饰键后恢复，失焦/关闭取消。注册先成功再替换旧绑定，冲突不保存偏好。权限状态在设置出现、应用激活和截图前查询系统，不轮询或持久化。

| 数据 | 存储及约束 |
|---|---|
| 应用偏好 | UserDefaults；登录项启用状态直接查询系统 |
| 剪贴板历史 | `~/Library/Application Support/FastBudo/Clipboard/clipboard.sqlite`，NSLock 串行保护一个 SQLite FULLMUTEX 连接 |
| SQLite schema 4 | `clips(id, meta, payload, hash, search, bytes, used, pinned, protected, kind)` 与 `groups(name)`；元数据和负载仍在同一表，排序列建索引；schema 2 及更旧库在事务内补列并逐条回填，schema 3 及更旧库按内容身份重算 `hash` 并合并重复，只更新哈希列不重写内容，失败回滚 |
| 搜索 | `instr(lower(search), lower(?))` 子串匹配，保留中文及 `%`、`_` 的字面语义；未使用 FTS |
| 删除 | 开启 SQLite `secure_delete`；单条删除不执行 VACUUM，空间整理留到手动清理。此设置不等于底层磁盘或系统备份的取证擦除 |
| 备份 | 保留 v1 JSON，流式读写；总大小 2 GiB、单值 64 MiB、最多 10,000 条记录和 1,000 个分类；日期限定 1970–9999 |

导入在一个事务中完成，失败回滚；导出使用权限 0600 的临时文件并原子替换。历史及备份没有应用层加密，不应将本地存储理解为加密保险箱。不读取 iCopy 私有数据库，不上传剪贴板。

## 版本更新

检查、官网回退和下载共享 `ReleaseSource`，目标为公开仓库 `llliony/fastbudo`（Gitee）。客户端不附带仓库凭据，匿名只读。API 或官网返回 404 时显示更新源不可访问或暂无正式版本，不会误报已是最新。

检查由设置页手动触发，或开启“自动下载更新”后由 AppDelegate 在启动 30 秒后静默触发一次。`UpdateChecker` 访问 Gitee Releases API 的发行列表并筛选最新正式版（跳过草稿与预发布，不依赖 /latest 接口）；403/429 时读取官网 latest 跳转，只接受发行仓库 HTTPS 正式版标签。按三段数字比较版本，当前安装为预发布或不可解析版本时不参与应用内更新；检查完成后才展示结果弹框；从 API 的可选 `body` 字段读取发布说明，以可选择的纯文本展示。正文为空时保留发布页入口。关闭自动下载时下载与安装由用户再次确认；开启后手动与自动检查均跳过确认直接安装，自动检查在归档任务进行中跳过，检查或安装失败静默，留待下次启动重试。

`UpdateInstaller` 在后台下载按当前编译架构命名的 ZIP 和同一发布的 SHA-256 清单，复用 `ArchiveEngine` 的安全解压及 Mac 属性恢复；随后验证应用标识、版本、架构、最低系统版本与签名完整性。校验和依赖 Gitee HTTPS 发布渠道（含 `gitee.com` 附件托管域 `foruda.gitee.com`），签名完整性检查不等同于开发者身份认证或公证。

下载使用 URLSession 落盘并观察任务实际接收字节数，避开 completion-handler 下载不转发的 delegate 回调，每 0.1 秒至多刷新一次进度（完成回调除外），超出上限提前取消；界面统一使用横向进度条，下载显示数字字节数与百分比，零字节为 0 B；其他阶段显示数字步骤，不虚构总进度。

暂存目录位于应用旁，权限 0700；手动更新任务由设置页持有，避免关闭弹窗取消安装，自动更新任务由 AppDelegate 持有且不展示进度。主线程确认没有归档任务、更新弹窗已解除附着后，才以同卷目录交换保留旧应用，再由主循环请求退出并通过辅助进程重启；退出请求返回不等于失败，等待 5 秒后进程仍未结束才回滚。进入目录交换阶段后不接受界面取消，以免提前回滚正在退出的应用。取消和准备失败只清理本次暂存目录。恢复能力与备份位置见 [README](README.md)；更新不修改剪贴板数据库和用户归档输出。

## 工程与验证边界

[project.yml](project.yml) 是工程配置源，包含主应用、Finder 扩展及 App 测试 target。引擎由 [build-engine.sh](scripts/build-engine.sh) 校验仓库内固定源码包后构建，资源随应用分发，不依赖运行时 Homebrew。修改配置后生成并提交 Xcode 工程，保持脚本沙箱启用。

验证命令见 [AGENTS.md](AGENTS.md)。Bridge 测试覆盖原生桥接与归档边界，App 测试覆盖 Swift 业务逻辑，Performance 测试提供独立进程内存回归检查；真实 Finder 权限、视图交互和安装包仍需人工验证。

两批优化结果见 [性能验证记录](docs/validation/2026-10-21-performance.md)。APFS clone、SQLite 拆表及 AX 后台迁移仍是条件方案，未接入生产流程；合成探针不能证明常驻内存、长期无泄漏或实际滚动帧率。网络卷与 Intel / macOS 26 不在本轮实测范围内。


截图输出目标由 `CaptureAction` 随本次任务闭包传入完成回调，不存成可被后续任务覆盖的目标字段。快速复制/另存为复用 `ImageEditorModel` 的后台PNG编码和无覆盖保存；另存为确认前可取消，失败回退原图编辑器。已确认导出事务保持不可取消，停止时取消路径选择并压制后续窗口。编辑器的ESC监听仅限自身与工具子窗口，附着模态面板放行；监听随视图拆除，不占用全局ESC，也不拦截快捷键录入。两个新快捷键初始未配置、可单独清除，保持旧偏好键兼容。
