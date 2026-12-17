import Darwin
import Foundation

/// 常用漏網簡體字轉繁體字（顯示層專用，單字對單字替換、無跨 chunk 狀態）。
/// 來源為 toolchain/qwenlocal/qwenlocal 的高頻字表，已移除所有簡繁相同字，以及一簡對多繁或本身亦為常用繁體字者
/// （如：后、发、历、据、术，以及 干/里/面/松/只/台/余/复/几/系/准/制/范/冲/谷/丑/斗/钟/云/苏/尽/卷/须/征/致/团/才/表/借/价/汇/获/症 等）。
enum S2T {
    static let table: [Character: Character] = [
        "断": "斷", "电": "電", "办": "辦", "柜": "櫃", "这": "這", "个": "個", "们": "們", "为": "為", "说": "說", "对": "對",
        "时": "時", "会": "會", "来": "來", "过": "過", "还": "還", "开": "開", "关": "關", "门": "門",
        "问": "問", "题": "題", "种": "種", "样": "樣", "点": "點", "现": "現", "实": "實", "际": "際", "资": "資",
        "处": "處", "务": "務", "单": "單", "钮": "鈕", "设": "設", "计": "計", "软": "軟", "视": "視",
        "频": "頻", "质": "質", "标": "標", "击": "擊", "档": "檔", "储": "儲",
        "络": "絡", "网": "網", "页": "頁", "码": "碼", "运": "運", "错": "錯",
        "误": "誤", "让": "讓", "认": "認", "识": "識", "写": "寫", "读": "讀", "书": "書", "经": "經", "长": "長",
        "间": "間", "动": "動", "应": "應", "该": "該", "与": "與", "图": "圖", "层": "層", "块": "塊", "检": "檢",
        "测": "測", "试": "試", "验": "驗", "证": "證", "确": "確", "选": "選", "择": "擇", "输": "輸",
        "语": "語", "简": "簡", "体": "體", "转": "轉", "换": "換", "环": "環", "线": "線",
        // 12/12 補（總指揮決定；逐字確認一簡只對一繁）：数 递 归 调 学 习 类 变 义 号 显（「制」一簡對多繁，不加）
        "数": "數", "递": "遞", "归": "歸", "调": "調", "学": "學", "习": "習", "类": "類", "变": "變", "义": "義", "号": "號", "显": "顯",
    ]

    /// 逐字轉換（無狀態，任意切分 chunk 轉換後拼接結果相同）。
    static func convert(_ text: String) -> String {
        guard !text.isEmpty, text.contains(where: { table[$0] != nil }) else { return text }
        return String(text.map { table[$0] ?? $0 })
    }

    // MARK: - OpenCC 整句簡轉繁（顯示層專用，附段落快取與字表退回）

    private static let overrideLock = NSLock()
    private static var _testOpenCCExecutableOverride: String?
    /// 測試掛鉤：`--opencc-bin <路徑>`（僅 --state-dir 實例）或單元測試注入的假 opencc 執行檔；正式實例為 nil。
    static var testOpenCCExecutableOverride: String? {
        get {
            overrideLock.lock()
            defer { overrideLock.unlock() }
            return _testOpenCCExecutableOverride
        }
        set {
            overrideLock.lock()
            _testOpenCCExecutableOverride = newValue
            overrideLock.unlock()
        }
    }

    static let defaultOpenCCTimeout: TimeInterval = 1.5
    static let defaultOpenCCCacheLimit = 2000

    /// 共用的 OpenCC 顯示層轉換器（執行緒安全、帶段落快取）。
    static let openCC = OpenCCConverter()

    /// 尋找 opencc 執行檔：依序檢查 `/opt/homebrew/bin/opencc`、`/usr/local/bin/opencc`，最後查 `Workspace.environment()` 的 `PATH`。
    /// 若設定了 `override`，則只檢查該路徑（不退回系統路徑），方便測試無 opencc 或假腳本情境。
    static func findOpenCCExecutable(
        override: String? = testOpenCCExecutableOverride,
        environmentProvider: () -> [String: String] = { ExternalServerLauncher.environmentDictionary() },
        isExecutable: (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) }
    ) -> String? {
        if let override {
            let trimmed = override.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, isExecutable(trimmed) else { return nil }
            return trimmed
        }
        for candidate in ["/opt/homebrew/bin/opencc", "/usr/local/bin/opencc"] {
            if isExecutable(candidate) { return candidate }
        }
        let env = environmentProvider()
        guard let pathValue = env["PATH"], !pathValue.isEmpty else { return nil }
        for rawDir in pathValue.split(separator: ":") {
            let dir = String(rawDir)
            guard !dir.isEmpty else { continue }
            let candidate = (dir as NSString).appendingPathComponent("opencc")
            if isExecutable(candidate) { return candidate }
        }
        return nil
    }

    /// 整句轉換（同步）：優先用 OpenCC（`-c s2twp` + `臺`→`台`），已快取段落直接復用，未命中段落單次批次呼叫；
    /// 找不到執行檔、執行失敗、逾時（1.5 秒）、輸出空或行數對不上時，一律靜默退回 `S2T.convert`。
    static func convertWithOpenCC(_ text: String) -> String {
        openCC.convert(text)
    }

    /// 非阻塞轉換（主執行緒安全）：命中段落快取直接回傳，未命中先以字表 `S2T.convert` 顯示並排程背景預熱，絕不同步開程序。
    static func convertCachedOrTable(_ text: String) -> String {
        openCC.convertCachedOrTable(text)
    }

    /// 背景預熱段落快取（不阻塞呼叫端）。
    static func prewarmOpenCC(paragraphs: [String]) {
        openCC.prewarm(paragraphs: paragraphs)
    }

    /// 清除共用段落快取（供測試隔離用）。
    static func clearOpenCCCache() {
        openCC.clearCache()
    }

    /// 帶段落快取與批次呼叫的 OpenCC 轉換器（執行緒安全）。
    final class OpenCCConverter {
        private let executableProvider: () -> String?
        private let timeoutSeconds: TimeInterval
        private let maxCacheEntries: Int
        private let prewarmQueue: DispatchQueue

        private let cacheLock = NSLock()
        private var cache: [String: String] = [:]
        private var cacheOrder: [String] = []
        private var cacheHead = 0
        /// 斷路器：opencc 失敗／逾時後 60 秒內不再開程序（避免壞掉時每個 block 都等滿逾時、預熱佇列堆積），期間退字表。
        private var breakerUntil = Date.distantPast
        static let breakerCooldown: TimeInterval = 60

        init(
            executableProvider: @escaping () -> String? = { S2T.findOpenCCExecutable() },
            timeoutSeconds: TimeInterval = S2T.defaultOpenCCTimeout,
            maxCacheEntries: Int = S2T.defaultOpenCCCacheLimit,
            prewarmQueue: DispatchQueue = DispatchQueue(label: "codenv.s2t.opencc.prewarm", qos: .utility)
        ) {
            self.executableProvider = executableProvider
            self.timeoutSeconds = max(0.05, timeoutSeconds)
            self.maxCacheEntries = max(1, maxCacheEntries)
            self.prewarmQueue = prewarmQueue
        }

        func clearCache() {
            cacheLock.lock()
            breakerUntil = .distantPast
            cache.removeAll()
            cacheOrder.removeAll()
            cacheHead = 0
            cacheLock.unlock()
        }

        /// 等待背景預熱佇列排空（供單元測試同步驗證預熱結果）。
        func drainPrewarmForTest() {
            prewarmQueue.sync {}
        }

        /// 同步轉換：以換行切段，命中快取直接沿用，所有未命中段落合併成單一 opencc 程序批次處理；失敗或行數不符退回字表。
        func convert(_ text: String) -> String {
            guard !text.isEmpty else { return text }
            let segments = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
            var resolved = [String?](repeating: nil, count: segments.count)
            var missingOrder: [String] = []
            var missingSet: Set<String> = []

            cacheLock.lock()
            for (idx, seg) in segments.enumerated() {
                if seg.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    resolved[idx] = seg
                } else if let hit = cache[seg] {
                    resolved[idx] = hit
                } else if missingSet.insert(seg).inserted {
                    missingOrder.append(seg)
                }
            }
            cacheLock.unlock()

            if missingOrder.isEmpty {
                return resolved.enumerated().map { $0.element ?? segments[$0.offset] }.joined(separator: "\n")
            }

            if let batchConverted = runBatch(missingOrder) {
                cacheLock.lock()
                for (raw, conv) in batchConverted {
                    storeLocked(raw: raw, converted: conv)
                }
                cacheLock.unlock()
                return segments.enumerated().map { idx, seg in
                    if let hit = resolved[idx] { return hit }
                    return batchConverted[seg] ?? S2T.convert(seg)
                }.joined(separator: "\n")
            }

            return segments.enumerated().map { idx, seg in
                if let hit = resolved[idx] { return hit }
                return S2T.convert(seg)
            }.joined(separator: "\n")
        }

        /// 非阻塞轉換（主執行緒安全）：只查快取，未命中先退回字表並排程背景預熱，不開同步程序。
        func convertCachedOrTable(_ text: String) -> String {
            guard !text.isEmpty else { return text }
            let segments = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
            var out: [String] = []
            out.reserveCapacity(segments.count)
            var missingOrder: [String] = []
            var missingSet: Set<String> = []

            cacheLock.lock()
            for seg in segments {
                if seg.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    out.append(seg)
                } else if let hit = cache[seg] {
                    out.append(hit)
                } else {
                    out.append(S2T.convert(seg))
                    if missingSet.insert(seg).inserted {
                        missingOrder.append(seg)
                    }
                }
            }
            cacheLock.unlock()

            if !missingOrder.isEmpty {
                prewarm(paragraphs: missingOrder)
            }
            return out.joined(separator: "\n")
        }

        /// 背景預熱段落快取（不阻塞呼叫執行緒）。
        func prewarm(paragraphs: [String]) {
            let normalized = paragraphs
                .flatMap { $0.split(separator: "\n", omittingEmptySubsequences: false).map(String.init) }
                .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            guard !normalized.isEmpty else { return }
            prewarmQueue.async { [weak self] in
                guard let self else { return }
                var missingOrder: [String] = []
                var missingSet: Set<String> = []
                self.cacheLock.lock()
                for seg in normalized where self.cache[seg] == nil {
                    if missingSet.insert(seg).inserted {
                        missingOrder.append(seg)
                    }
                }
                self.cacheLock.unlock()
                guard !missingOrder.isEmpty, let batchConverted = self.runBatch(missingOrder) else { return }
                self.cacheLock.lock()
                for (raw, conv) in batchConverted {
                    self.storeLocked(raw: raw, converted: conv)
                }
                self.cacheLock.unlock()
            }
        }

        private func storeLocked(raw: String, converted: String) {
            if cache[raw] == nil {
                while cache.count >= maxCacheEntries, cacheHead < cacheOrder.count {
                    let oldest = cacheOrder[cacheHead]
                    cacheHead += 1
                    cache.removeValue(forKey: oldest)
                }
                if cacheHead > 512 && cacheHead * 2 >= cacheOrder.count {
                    cacheOrder.removeFirst(cacheHead)
                    cacheHead = 0
                }
                cacheOrder.append(raw)
            }
            cache[raw] = converted
        }

        private func runBatch(_ paragraphs: [String]) -> [String: String]? {
            guard !paragraphs.isEmpty,
                  let execPath = executableProvider(),
                  !execPath.isEmpty else {
                return nil
            }
            cacheLock.lock()
            let tripped = Date() < breakerUntil
            cacheLock.unlock()
            if tripped { return nil }
            let result = runBatchUnguarded(paragraphs, execPath: execPath)
            if result == nil {
                cacheLock.lock()
                breakerUntil = Date().addingTimeInterval(Self.breakerCooldown)
                cacheLock.unlock()
            }
            return result
        }

        private func runBatchUnguarded(_ paragraphs: [String], execPath: String) -> [String: String]? {
            let input = paragraphs.joined(separator: "\n") + "\n"
            guard let rawOutput = Self.runOpenCCProcess(executablePath: execPath, input: input, timeout: timeoutSeconds),
                  !rawOutput.isEmpty else {
                return nil
            }
            // 移除至多一個尾端換行（對應輸入尾端加上的 "\n"）；多出空行會造成行數不符而整批退回字表。
            let trimmed = rawOutput.hasSuffix("\n") ? String(rawOutput.dropLast()) : rawOutput
            let lines = trimmed.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
            guard lines.count == paragraphs.count else { return nil }
            var map: [String: String] = [:]
            map.reserveCapacity(paragraphs.count)
            for i in paragraphs.indices {
                map[paragraphs[i]] = lines[i]
            }
            return map
        }

        /// 啟動單一 opencc 程序（`-c s2twp`）：先背景讀 stdout、再背景寫 stdin 並關閉，避免管道死鎖；
        /// 逾時強制 terminate（必要時 SIGKILL）並回 nil。成功時順帶將「臺」換成「台」。
        static func runOpenCCProcess(executablePath: String, input: String, timeout: TimeInterval) -> String? {
            let process = Process()
            let stdinPipe = Pipe()
            let stdoutPipe = Pipe()
            process.executableURL = URL(fileURLWithPath: executablePath)
            process.arguments = ["-c", "s2twp"]
            process.standardInput = stdinPipe
            process.standardOutput = stdoutPipe
            process.standardError = FileHandle.nullDevice

            let exitDone = DispatchSemaphore(value: 0)
            process.terminationHandler = { _ in
                exitDone.signal()
            }

            do {
                try process.run()
            } catch {
                process.terminationHandler = nil
                try? stdinPipe.fileHandleForWriting.close()
                try? stdoutPipe.fileHandleForReading.close()
                return nil
            }

            let outHandle = stdoutPipe.fileHandleForReading
            let inHandle = stdinPipe.fileHandleForWriting
            let outLock = NSLock()
            var stdoutData = Data()
            let readDone = DispatchSemaphore(value: 0)

            // 先背景讀 stdout，再寫 stdin 並關管，避免輸出緩衝填滿造成雙向管道死鎖。
            DispatchQueue.global(qos: .userInitiated).async {
                let data = (try? outHandle.readToEnd()) ?? Data()
                outLock.lock()
                stdoutData = data
                outLock.unlock()
                try? outHandle.close()
                readDone.signal()
            }

            let inputData = Data(input.utf8)
            DispatchQueue.global(qos: .userInitiated).async {
                // 防止子程序提早結束時寫入 broken pipe 觸發 SIGPIPE。
                _ = fcntl(inHandle.fileDescriptor, F_SETNOSIGPIPE, 1)
                if !inputData.isEmpty {
                    _ = try? inHandle.write(contentsOf: inputData)
                }
                try? inHandle.close()
            }

            let waitResult = exitDone.wait(timeout: .now() + timeout)
            if waitResult == .timedOut {
                if process.isRunning {
                    process.terminate()
                    if exitDone.wait(timeout: .now() + 0.2) == .timedOut, process.isRunning {
                        kill(process.processIdentifier, SIGKILL)
                        _ = exitDone.wait(timeout: .now() + 0.2)
                    }
                }
                return nil
            }

            guard process.terminationReason == .exit, process.terminationStatus == 0 else {
                _ = readDone.wait(timeout: .now() + 0.2)
                return nil
            }

            guard readDone.wait(timeout: .now() + 0.5) == .success else {
                return nil
            }

            outLock.lock()
            let captured = stdoutData
            outLock.unlock()

            guard !captured.isEmpty,
                  let text = String(data: captured, encoding: .utf8),
                  !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return nil
            }
            return text.replacingOccurrences(of: "臺", with: "台")
        }
    }
}
