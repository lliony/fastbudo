import AppKit
import Testing
import CryptoKit
import SQLite3
@testable import FastBudo

/// 基线测量开关：默认跳过，`TEST_RUNNER_FASTBUDO_PERF_BASELINE=1 xcodebuild test …` 时运行。
/// 输出 `PERF_BASELINE ` 前缀 JSON 行，供 docs/validation/data 采集原始数据；
/// 计时与内存值依赖运行环境，只用于同一台机器的前后对比，不作为跨机器门槛。
enum PerfGate {
    static let enabled = ProcessInfo.processInfo.environment["FASTBUDO_PERF_BASELINE"] == "1"
}

/// 纯代码合成样本，不读取外部图片；三段式底色加对角线保证像素确定、颜色可辨。
/// 颜色空间可指定，覆盖 sRGB / Display P3 / 灰度；`alpha` 在左上角叠加半透明补丁。
enum EditorFixtures {
    static func image(width: Int, height: Int,
                      space: CGColorSpace = CGColorSpace(name: CGColorSpace.sRGB)!,
                      alpha: Bool = false, pointScale: CGFloat = 1) throws -> NSImage {
        let alphaInfo: CGImageAlphaInfo = alpha ? .premultipliedLast
            : (space.model == .monochrome ? .none : .noneSkipLast)
        let context = try #require(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                             space: space, bitmapInfo: alphaInfo.rawValue))
        let pixelWidth = CGFloat(width), pixelHeight = CGFloat(height)
        let bands: [(CGFloat, (CGFloat, CGFloat, CGFloat))] =
            [(0, (1, 0.1, 0.1)), (0.34, (0.1, 0.9, 0.2)), (0.67, (0.15, 0.2, 1))]
        for (offset, rgb) in bands {
            context.setFillColor(CGColor(srgbRed: rgb.0, green: rgb.1, blue: rgb.2, alpha: 1))
            context.fill(CGRect(x: 0, y: pixelHeight * offset, width: pixelWidth, height: pixelHeight / 3))
        }
        if alpha {
            // 先抹出透明区再叠 50% 黑，保证该区域像素 alpha≈0.5（直接在不透明底上叠色结果仍不透明）。
            context.setBlendMode(.clear)
            context.clear(CGRect(x: 0, y: pixelHeight / 2, width: pixelWidth / 2, height: pixelHeight / 2))
            context.setBlendMode(.normal)
            context.setAlpha(0.5)
            context.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 1))
            context.fill(CGRect(x: 0, y: pixelHeight / 2, width: pixelWidth / 2, height: pixelHeight / 2))
        }
        context.setStrokeColor(CGColor(srgbRed: 0.9, green: 0.9, blue: 0.9, alpha: 1))
        context.setLineWidth(3)
        context.move(to: .zero)
        context.addLine(to: CGPoint(x: pixelWidth, y: pixelHeight))
        context.strokePath()
        let cg = try #require(context.makeImage())
        return NSImage(cgImage: cg, size: CGSize(width: pixelWidth / pointScale, height: pixelHeight / pointScale))
    }

    /// 统一转换到 sRGB RGBA8 后返回字节，用于跨色彩空间的像素等价比较；不比较压缩文件字节。
    static func sRGBBytes(_ image: CGImage) throws -> Data {
        let context = try #require(CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8,
                                             bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        let converted = try #require(context.makeImage())
        return try #require(converted.dataProvider?.data) as Data
    }
}

@Suite(.serialized) @MainActor struct PerformanceBaselineTests {
    private static let runs = 20

    private func footprint() -> Int64 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.stride / MemoryLayout<natural_t>.stride)
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPointer in
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), intPointer, &count)
            }
        }
        return result == KERN_SUCCESS ? Int64(info.phys_footprint) : -1
    }

    private func summary(_ samples: [Double]) -> [String: Any] {
        let sorted = samples.sorted()
        func percentile(_ p: Double) -> Double {
            sorted[max(0, min(sorted.count - 1, Int((p / 100) * Double(sorted.count))))]
        }
        return ["count": sorted.count,
                "minMs": sorted.first ?? -1,
                "p50Ms": percentile(50),
                "p95Ms": percentile(95),
                "maxMs": sorted.last ?? -1,
                "meanMs": sorted.reduce(0, +) / Double(max(1, sorted.count))]
    }

    private func emit(_ scene: String, _ payload: [String: Any]) {
        var record: [String: Any] = ["scene": scene, "data": payload]
        var size = 0
        sysctlbyname("machdep.cpu.brand_string", nil, &size, nil, 0)
        var buffer = [CChar](repeating: 0, count: size)
        sysctlbyname("machdep.cpu.brand_string", &buffer, &size, nil, 0)
        #if DEBUG
        let build = "debug"
        #else
        let build = "release"
        #endif
        record["meta"] = ["cpu": String(cString: buffer),
                          "os": ProcessInfo.processInfo.operatingSystemVersionString,
                          "build": build]
        if let data = try? JSONSerialization.data(withJSONObject: record),
           let text = String(data: data, encoding: .utf8) {
            print("PERF_BASELINE \(text)")
        }
    }

    /// 截图贴图/关闭基线：冷热 `rendered()` 计时、内存阶段与关闭后曲线。
    @Test(.enabled(if: PerfGate.enabled, "需要 TEST_RUNNER_FASTBUDO_PERF_BASELINE=1"))
    func imageRenderBaseline() async throws {
        var scenes: [[String: Any]] = []
        let specs: [(String, NSImage)] = try [
            ("4k-srgb", EditorFixtures.image(width: 3840, height: 2160)),
            ("8k-srgb", EditorFixtures.image(width: 7680, height: 4320)),
            ("1080p-alpha", EditorFixtures.image(width: 1920, height: 1080, alpha: true)),
            ("asymmetric-3000x1200", EditorFixtures.image(width: 3000, height: 1200)),
        ]
        for (name, image) in specs {
            var cold: [Double] = [], coldPeak: Int64 = 0
            for _ in 0..<Self.runs {
                try autoreleasepool {
                    let model = ImageEditorModel(image: image)
                    let start = Date()
                    _ = try model.rendered()
                    cold.append(Date().timeIntervalSince(start) * 1000)
                    coldPeak = max(coldPeak, footprint())
                }
            }
            var warm: [Double] = []
            let warmModel = ImageEditorModel(image: image)
            _ = try warmModel.rendered()
            for _ in 0..<Self.runs {
                let start = Date()
                _ = try warmModel.rendered()
                warm.append(Date().timeIntervalSince(start) * 1000)
            }
            var stages: [String: Any] = [:]
            do {
                let model = ImageEditorModel(image: image)
                stages["afterInit"] = footprint()
                try autoreleasepool { _ = try model.rendered() }
                stages["afterUnannotatedRender"] = footprint()
                model.append(ImageAnnotation(tool: .rectangle, points: [CGPoint(x: 10, y: 10), CGPoint(x: 200, y: 200)]))
                try autoreleasepool { _ = try model.rendered() }
                stages["afterAnnotatedRender"] = footprint()
                model.undo()
                stages["afterUndoCacheCleared"] = footprint()
                try autoreleasepool { _ = try model.rendered() }
                stages["afterUndoRender"] = footprint()
            }
            var curve: [[String: Any]] = [["tMs": 0.0, "footprint": footprint()]]
            let releasedAt = Date()
            for delay in [0.5, 1.0, 2.0] {
                let elapsed = Date().timeIntervalSince(releasedAt)
                if elapsed < delay { try await Task.sleep(for: .seconds(delay - elapsed)) }
                curve.append(["tMs": Date().timeIntervalSince(releasedAt) * 1000, "footprint": footprint()])
            }
            scenes.append(["name": name, "cold": summary(cold), "coldPeakFootprint": coldPeak,
                           "warm": summary(warm), "stages": stages, "closeCurve": curve])
        }
        emit("imageRender", ["scenes": scenes])
    }

    /// 缓存寿命循环：同一模型反复「渲染→标注/撤销」。旧实现在模型内累积多份全尺寸画布，
    /// 曲线持续上涨；及时释放实现应保持单份存活，曲线平稳。
    @Test(.enabled(if: PerfGate.enabled, "需要 TEST_RUNNER_FASTBUDO_PERF_BASELINE=1"))
    func renderCacheLifetimeCycle() throws {
        let image = try EditorFixtures.image(width: 3840, height: 2160)
        let model = ImageEditorModel(image: image)
        var curve: [[String: Any]] = []
        for round in 0..<12 {
            try autoreleasepool { _ = try model.rendered() }
            curve.append(["round": round, "phase": "render", "footprint": footprint()])
            model.append(ImageAnnotation(tool: .rectangle,
                points: [CGPoint(x: round * 20, y: 10), CGPoint(x: round * 20 + 60, y: 70)]))
        }
        for round in 0..<6 {
            model.undo()
            try autoreleasepool { _ = try model.rendered() }
            curve.append(["round": round, "phase": "undoRender", "footprint": footprint()])
        }
        // 撤销后不再渲染：旧实现继续持有上一版画布，及时释放实现应回落到接近初始水平。
        model.undo()
        curve.append(["round": -1, "phase": "undoIdle", "footprint": footprint()])
        emit("cacheLifetimeCycle", ["curve": curve])
    }

    /// 颜色/位深基线：记录源图与无标注输出的属性、sRGB 公共空间字节是否一致，
    /// 以及无标注/有标注/撤销后的输出指纹；判定由实施任务引用，不在测量内下结论。
    @Test(.enabled(if: PerfGate.enabled, "需要 TEST_RUNNER_FASTBUDO_PERF_BASELINE=1"))
    func colorEquivalenceBaseline() throws {
        let srgb = CGColorSpace(name: CGColorSpace.sRGB)!
        let p3 = CGColorSpace(name: CGColorSpace.displayP3)!
        let gray = CGColorSpace(name: CGColorSpace.genericGrayGamma2_2)!
        let specs: [(String, NSImage)] = try [
            ("srgb-1600x1000", EditorFixtures.image(width: 1600, height: 1000, space: srgb)),
            ("p3-1600x1000", EditorFixtures.image(width: 1600, height: 1000, space: p3)),
            ("gray-1600x1000", EditorFixtures.image(width: 1600, height: 1000, space: gray)),
            ("srgb-alpha-1600x1000", EditorFixtures.image(width: 1600, height: 1000, space: srgb, alpha: true)),
        ]
        func describe(_ cg: CGImage) -> [String: Any] {
            ["size": "\(cg.width)x\(cg.height)", "bitsPerComponent": cg.bitsPerComponent,
             "colorSpace": cg.colorSpace.map { ($0.name as? String) ?? "model:\($0.model.rawValue)" } ?? "none",
             "alphaInfo": cg.alphaInfo.rawValue]
        }
        func fingerprint(_ data: Data) -> String {
            SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined().prefix(16).description
        }
        var scenes: [[String: Any]] = []
        for (name, image) in specs {
            let model = ImageEditorModel(image: image)
            let output = try model.rendered()
            var rect = CGRect(origin: .zero, size: output.size)
            let outputCG = try #require(output.cgImage(forProposedRect: &rect, context: nil, hints: nil))
            let sourceCG = try #require(model.source)
            let sourceBytes = try EditorFixtures.sRGBBytes(sourceCG)
            let outputBytes = try EditorFixtures.sRGBBytes(outputCG)
            model.append(ImageAnnotation(tool: .rectangle, points: [CGPoint(x: 10, y: 10), CGPoint(x: 400, y: 300)]))
            let annotated = fingerprint(try EditorFixtures.sRGBBytes(try #require(try model.rendered().cgImage(
                forProposedRect: &rect, context: nil, hints: nil))))
            model.undo()
            let undone = fingerprint(try EditorFixtures.sRGBBytes(try #require(try model.rendered().cgImage(
                forProposedRect: &rect, context: nil, hints: nil))))
            scenes.append(["name": name,
                           "source": describe(sourceCG), "unannotatedOutput": describe(outputCG),
                           "sRGBBytesEqual": sourceBytes == outputBytes,
                           "unannotatedFingerprint": fingerprint(outputBytes),
                           "annotatedFingerprint": annotated, "undoneFingerprint": undone])
        }
        emit("colorEquivalence", ["scenes": scenes])
    }

    /// 构造临时合成数据库：先由真实 store 建表，再直连 sqlite 批量插入，最后按需降级为旧 schema。
    private func makeSyntheticDatabase(count: Int, schema: Int) throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("perf-db-\(UUID().uuidString)")
        var store: ClipboardStore? = try ClipboardStore(directory: root)
        _ = try store!.capture(.text("种子记录"), source: "Tests", policy: .standard)
        store = nil
        var raw: OpaquePointer?
        guard sqlite3_open(root.appendingPathComponent("clipboard.sqlite").path, &raw) == SQLITE_OK else {
            throw ClipError.storage
        }
        defer { sqlite3_close(raw) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        var insert: OpaquePointer?
        let insertSQL = "INSERT INTO clips (id, meta, payload, hash, search, bytes, used, pinned, protected, kind) VALUES(?,?,?,?,?,?,?,?,?,?)"
        guard sqlite3_prepare_v2(raw, insertSQL, -1, &insert, nil) == SQLITE_OK, let insert else {
            throw ClipError.storage
        }
        defer { sqlite3_finalize(insert) }
        sqlite3_exec(raw, "BEGIN", nil, nil, nil)
        let body = "合成记录正文" + String(repeating: "会议内容词", count: 20)
        for index in 0..<(count - 1) {
            var item = ClipboardItem(kind: .text, preview: "批量 \(index)", source: "Tests")
            item.used = Date(timeIntervalSinceNow: -Double(index))
            let meta = try JSONEncoder().encode(item)
            let payload = try JSONEncoder().encode(ClipPayload.text(body + " #\(index)"))
            let search = item.title + "\n" + body + " #\(index)"
            sqlite3_bind_text(insert, 1, item.id.uuidString, -1, transient)
            meta.withUnsafeBytes { sqlite3_bind_blob(insert, 2, $0.baseAddress, Int32(meta.count), transient) }
            payload.withUnsafeBytes { sqlite3_bind_blob(insert, 3, $0.baseAddress, Int32(payload.count), transient) }
            sqlite3_bind_text(insert, 4, "row-\(index)", -1, transient)
            sqlite3_bind_text(insert, 5, search, -1, transient)
            sqlite3_bind_int64(insert, 6, Int64(meta.count + payload.count + search.utf8.count))
            sqlite3_bind_double(insert, 7, item.used.timeIntervalSince1970)
            sqlite3_bind_int(insert, 8, 0); sqlite3_bind_int(insert, 9, 0)
            sqlite3_bind_text(insert, 10, "text", -1, transient)
            guard sqlite3_step(insert) == SQLITE_DONE else { throw ClipError.storage }
            sqlite3_reset(insert)
        }
        sqlite3_exec(raw, "COMMIT", nil, nil, nil)
        if schema == 2 {
            let downgrade = "DROP INDEX IF EXISTS clip_order; ALTER TABLE clips DROP COLUMN used; "
                + "ALTER TABLE clips DROP COLUMN pinned; ALTER TABLE clips DROP COLUMN protected; "
                + "ALTER TABLE clips DROP COLUMN kind; PRAGMA user_version=2;"
            guard sqlite3_exec(raw, downgrade, nil, nil, nil) == SQLITE_OK else { throw ClipError.storage }
        } else if schema == 3 {
            guard sqlite3_exec(raw, "UPDATE clips SET hash='legacy-'||rowid; PRAGMA user_version=3;", nil, nil, nil) == SQLITE_OK else {
                throw ClipError.storage
            }
        }
        return root
    }

    /// 旧库首次唤起：每次重建旧库计时初始化与迁移（schema 2/3 × 1千/1万条）。
    @Test(.enabled(if: PerfGate.enabled, "需要 TEST_RUNNER_FASTBUDO_PERF_BASELINE=1"))
    func databaseMigrationBaseline() throws {
        var scenes: [[String: Any]] = []
        for count in [1000, 10000] {
            for schema in [2, 3] {
                var samples: [Double] = []
                var roots: [URL] = []
                for _ in 0..<Self.runs {
                    let root = try makeSyntheticDatabase(count: count, schema: schema)
                    roots.append(root)
                    let start = Date()
                    let store = try ClipboardStore(directory: root)
                    samples.append(Date().timeIntervalSince(start) * 1000)
                    #expect(try store.list().count == count)
                }
                scenes.append(["count": count, "legacySchema": schema, "openMs": summary(samples)])
                for root in roots { try? FileManager.default.removeItem(at: root) }
            }
        }
        emit("databaseMigration", ["scenes": scenes])
    }

    /// 连续搜索基线：list/groups/matchingIDs 与 reload 组合的冷热耗时。
    @Test(.enabled(if: PerfGate.enabled, "需要 TEST_RUNNER_FASTBUDO_PERF_BASELINE=1"))
    func searchBaseline() async throws {
        var scenes: [[String: Any]] = []
        for count in [1000, 10000] {
            let root = try makeSyntheticDatabase(count: count, schema: 4)
            defer { try? FileManager.default.removeItem(at: root) }
            let store = try ClipboardStore(directory: root)
            func timed(_ body: () throws -> Void) rethrows -> Double {
                let start = Date(); try body(); return Date().timeIntervalSince(start) * 1000
            }
            var cold: [String: Double] = [:]
            cold["listMs"] = try timed { _ = try store.list() }
            cold["groupsMs"] = try timed { _ = try store.groups() }
            cold["matchingHitMs"] = try timed { _ = try store.matchingIDs("会议内容词") }
            cold["matchingMissMs"] = try timed { _ = try store.matchingIDs("绝不存在的查询词") }
            cold["compositeMs"] = try await Task.detached {
                let start = Date()
                _ = (try store.list(), try store.groups(), try store.matchingIDs("会议内容词"))
                return Date().timeIntervalSince(start) * 1000
            }.value
            var warm: [String: [Double]] = ["list": [], "groups": [], "matchingHit": [], "matchingMiss": [], "composite": []]
            for _ in 0..<Self.runs {
                warm["list"]!.append(try timed { _ = try store.list() })
                warm["groups"]!.append(try timed { _ = try store.groups() })
                warm["matchingHit"]!.append(try timed { _ = try store.matchingIDs("会议内容词") })
                warm["matchingMiss"]!.append(try timed { _ = try store.matchingIDs("绝不存在的查询词") })
                warm["composite"]!.append(try await Task.detached {
                    let start = Date()
                    _ = (try store.list(), try store.groups(), try store.matchingIDs("会议内容词"))
                    return Date().timeIntervalSince(start) * 1000
                }.value)
            }
            scenes.append(["count": count, "cold": cold,
                           "warm": warm.mapValues { summary($0) }])
        }
        emit("search", ["scenes": scenes])
    }

    /// 旧库首次唤起的主线程停摆基线：同步初始化期间主线程心跳停摆，间隔≈初始化耗时。
    @Test(.enabled(if: PerfGate.enabled, "需要 TEST_RUNNER_FASTBUDO_PERF_BASELINE=1"))
    func firstOpenMainThreadHeartbeatBaseline() async throws {
        let root = try makeSyntheticDatabase(count: 10000, schema: 2)
        defer { try? FileManager.default.removeItem(at: root) }
        let recorder = GapRecorder()
        let heartbeat = Task { @MainActor in
            var last = Date()
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(20))
                let now = Date()
                recorder.gaps.append(now.timeIntervalSince(last) * 1000)
                last = now
            }
        }
        try await Task.sleep(for: .milliseconds(80))
        let start = Date()
        let store = try ClipboardStore(directory: root)
        let blockedMs = Date().timeIntervalSince(start) * 1000
        #expect(try store.list().count == 10000)
        heartbeat.cancel()
        await heartbeat.value
        emit("firstOpenHeartbeat", ["blockedMs": blockedMs, "maxGapMs": recorder.gaps.max() ?? -1,
                                    "gaps": Array(recorder.gaps.suffix(10))])
    }
}

/// 心跳间隔记录器；读写都在主 actor 上，无需加锁。
@MainActor private final class GapRecorder {
    var gaps: [Double] = []
}
