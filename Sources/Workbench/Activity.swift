import Foundation
import SwiftUI
import Darwin

// 右邊用量欄位「目前這段對話」底下：git 分支、這個分頁每一格正在跑的東西（主對話、前景的 Bash、背景的 shell 和子代理）。
// 指令從 claude 的事件追：tool_use 開始、tool_result 結束；背景的看 background_tasks_changed（每次給完整清單）。
// 分支自己跑 git status（切換對話、每輪做完、Claude 做了 commit／push、每 15 秒）。

struct RunningItem: Identifiable, Equatable {
    let id: String
    let text: String
    let since: Date
    let background: Bool
    let kind: String          // bash、agent、其他
    var pid: Int32? = nil     // 掃程序掃到的才有：停止時用 pid＋啟動時間（since）確認是同一個程序
    var tag: String? = nil    // 用的模型（子代理：有另外指定才有；指令：看得出叫了外部模型才有，例如 Gemini 4 Hydrogen、Codex gpt-6-luna、Copilot、本機）
    var progressFilePath: String? = nil // Claude Code 背景指令的輸出檔（只供本機右欄讀尾端）
    var command: String? = nil
    var title: String? = nil  // 前景指令的說明文字（背景的說明就是 text）
    var timeoutSeconds: TimeInterval? = nil // 背景 Bash 的上限秒數（從 tool_use input.timeout 毫秒換算；nil 時用預設 30 分）
    var timeoutIsDefault = false     // timeoutSeconds 是填的預設值，不是指令自己給的（不據此畫進度條）
    var doing: String? = nil         // 子代理：事件裡看到它正在做的那一步（背景的先看它自己的紀錄檔）
    var openSteps: [String: String] = [:]   // 子代理：還沒回來的工具 id → 說明（看是不是在等核准）
    var inner: [RunningItem] = []    // 確定是這一列開的外部模型程序（掃程序掃到的），不另外佔一列
    var maybe: [RunningItem] = []    // 背景指令：不確定是不是它開的程序。整件停的時候可能一起停，確認視窗要寫
    var job: String? = nil           // 派工工具寫明的工作種類：審查、寫程式、整理
    var shell: ScannedProcess.Shell? = nil      // 掃到的程序：在哪一次 Bash 裡
}

/// 背景 shell 時間進度條與光環顯示的純邏輯（可單測；不讀 pet-progress）。
enum BackgroundShellProgress {
    /// 沒給 timeout 或無法解析時的背景預設上限：30 分鐘（1,800,000 ms）
    static let defaultTimeoutMs: Double = 1_800_000
    static let defaultTimeoutSeconds: TimeInterval = 1_800
    /// 剩不到 10%（已跑 ≥ 90%）進度條變橘色
    static let warningThreshold: Double = 0.9
    /// 避免極端數字轉 Int 溢位（10 年）
    private static let maxDisplaySeconds: TimeInterval = 365 * 10 * 86_400

    struct Snapshot: Equatable {
        let elapsedSeconds: TimeInterval
        let timeoutSeconds: TimeInterval
        let ratio: Double
        let isWarning: Bool
        let elapsedMinutes: Int
        let timeoutMinutes: Int
        let label: String
    }

    /// 嘗試解析 Bash tool_use input 的 timeout（毫秒）→ 秒；沒給、布林、0、負數、非數字或非有限數回傳 nil。
    static func parseOptionalTimeoutSeconds(_ raw: Any?) -> TimeInterval? {
        guard let raw else { return nil }
        let ms: Double
        if let n = raw as? NSNumber {
            if CFGetTypeID(n) == CFBooleanGetTypeID() { return nil }
            ms = n.doubleValue
        } else if let d = raw as? Double {
            ms = d
        } else if let i = raw as? Int {
            ms = Double(i)
        } else {
            return nil
        }
        guard ms.isFinite, ms > 0 else { return nil }
        return ms / 1000.0
    }

    /// 解析 Bash tool_use input 的 timeout（毫秒）→ 秒；無效時退回背景預設 30 分鐘（1800 秒）。
    static func parseTimeoutSeconds(_ raw: Any?) -> TimeInterval {
        parseOptionalTimeoutSeconds(raw) ?? defaultTimeoutSeconds
    }

    /// 進度比例（0.0...1.0）：已跑秒數 ÷ timeout 秒數；小於 0 夾在 0，超過 100% 夾在 1.0。
    static func ratio(elapsed: TimeInterval, timeout: TimeInterval) -> Double {
        let effectiveTimeout = (timeout.isFinite && timeout > 0) ? timeout : defaultTimeoutSeconds
        guard elapsed.isFinite, elapsed > 0 else { return 0 }
        return min(1.0, max(0.0, elapsed / effectiveTimeout))
    }

    /// 剩不到 10%（已跑比例 ≥ 90%）變橘色；容忍 IEEE-754 末位誤差（如 0.63 / 0.7）。
    static func isWarning(ratio: Double) -> Bool {
        ratio.isFinite && (ratio + 1e-12) >= warningThreshold
    }

    static func isWarning(elapsed: TimeInterval, timeout: TimeInterval) -> Bool {
        isWarning(ratio: ratio(elapsed: elapsed, timeout: timeout))
    }

    static func elapsedMinutes(_ elapsed: TimeInterval) -> Int {
        guard elapsed.isFinite, elapsed > 0 else { return 0 }
        return Int(min(elapsed, maxDisplaySeconds) / 60.0)
    }

    static func timeoutMinutes(_ timeout: TimeInterval) -> Int {
        let effectiveTimeout = (timeout.isFinite && timeout > 0) ? timeout : defaultTimeoutSeconds
        return max(1, Int((min(effectiveTimeout, maxDisplaySeconds) / 60.0).rounded()))
    }

    static func label(elapsed: TimeInterval, timeout: TimeInterval) -> String {
        let em = elapsedMinutes(elapsed)
        let tm = timeoutMinutes(timeout)
        return L("已跑 \(em) 分／上限 \(tm) 分")
    }

    static func snapshot(elapsed: TimeInterval, timeout: TimeInterval?) -> Snapshot {
        let effectiveTimeout = (timeout.map { $0.isFinite && $0 > 0 } == true) ? timeout! : defaultTimeoutSeconds
        let clampedElapsed = (elapsed.isFinite && elapsed > 0) ? elapsed : 0
        let r = ratio(elapsed: clampedElapsed, timeout: effectiveTimeout)
        let warn = isWarning(ratio: r)
        let em = elapsedMinutes(clampedElapsed)
        let tm = timeoutMinutes(effectiveTimeout)
        return Snapshot(
            elapsedSeconds: clampedElapsed,
            timeoutSeconds: effectiveTimeout,
            ratio: r,
            isWarning: warn,
            elapsedMinutes: em,
            timeoutMinutes: tm,
            label: L("已跑 \(em) 分／上限 \(tm) 分")
        )
    }

    /// 是否為背景 shell（含外部 agy 等 background + bash 項目）。
    static func isBackgroundShell(_ item: RunningItem?) -> Bool {
        guard let item else { return false }
        return item.background && item.kind == "bash"
    }

    /// 這一列要不要畫時間進度條：常駐伺服器不畫；其他的要指令自己給了 timeout。不畫的只顯示「已跑 N 分」。
    static func showsBar(for item: RunningItem) -> Bool {
        guard isBackgroundShell(item) else { return false }
        // 每秒重畫都會來：先看有沒有限時，指令只看前段（後面可能是幾百 KB 的派工內容）
        guard item.timeoutSeconds != nil, !item.timeoutIsDefault else { return false }
        return !isServerCommand(String((item.command ?? item.text).prefix(4000)))
    }

    static func elapsedLabel(_ elapsed: TimeInterval) -> String {
        L("已跑 \(elapsedMinutes(elapsed)) 分")
    }

    /// 常駐伺服器類指令（不會自己結束）。只看每一段開頭執行的程式，只是提到名字不算。
    static func isServerCommand(_ command: String) -> Bool {
        let normalized = command.replacingOccurrences(of: "&&", with: ";").replacingOccurrences(of: "||", with: ";")
        return normalized.split(whereSeparator: { ";|&\n".contains($0) }).contains { segment in
            isServerSegment(segment.split(whereSeparator: { " \t()".contains($0) })
                .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "'\"")) })
        }
    }

    private static func isServerSegment(_ segment: [String]) -> Bool {
        var tokens = segment[...]
        func base(_ token: String) -> String { (token as NSString).lastPathComponent.lowercased() }
        // 去掉 VAR=值 和外層包裝
        while let first = tokens.first {
            let name = base(first), next = tokens.dropFirst().first
            if first.contains("="), !first.hasPrefix("-"), !first.hasPrefix("/") {
                tokens = tokens.dropFirst()
            } else if ["sudo", "time", "nohup", "exec", "env", "command", "nice", "caffeinate", "npx", "bunx", "uvx"].contains(name) {
                tokens = tokens.dropFirst().drop { $0.hasPrefix("-") || Int($0) != nil }
            } else if (["uv", "poetry"].contains(name) && next == "run")
                        || (["pnpm", "yarn", "bundle"].contains(name) && (next == "exec" || next == "dlx")) {
                tokens = tokens.dropFirst(2)
            } else {
                break
            }
        }
        guard let first = tokens.first else { return false }
        var name = base(first)
        var args = Array(tokens.dropFirst())
        if name.hasPrefix("python") || name == "node" {
            var i = 0
            while i < args.count, args[i].hasPrefix("-"), args[i] != "-m" {
                if args[i] == "-c" || args[i] == "-e" { return false }
                i += 1
            }
            if i < args.count, args[i] == "-m" { i += 1 }
            guard i < args.count else { return false }
            name = base(args[i])
            args = Array(args.dropFirst(i + 1))
        } else if ["npm", "pnpm", "yarn", "bun", "deno"].contains(name) {
            var rest = args.drop { $0.hasPrefix("-") }
            if let verb = rest.first, ["run", "run-script", "task"].contains(verb) { rest = rest.dropFirst().drop { $0.hasPrefix("-") } }
            guard let script = rest.first else { return false }
            if ["dev", "serve", "start", "preview", "watch"].contains(String(script.prefix { $0 != ":" })) { return true }
            name = base(script)
            args = Array(rest.dropFirst())
        }
        var stem = name
        if ["js", "mjs", "cjs", "ts", "py", "sh"].contains((name as NSString).pathExtension) {
            stem = (name as NSString).deletingPathExtension
        }
        if ["http-server", "live-server", "serve", "uvicorn", "gunicorn", "hypercorn", "nodemon", "nginx",
            "webpack-dev-server", "http.server"].contains(stem) { return true }
        if !stem.hasPrefix("test"), stem == "server" || ["-server", "_server", ".server"].contains(where: stem.hasSuffix) { return true }
        let verb = args.first ?? ""
        switch stem {
        case "tail": return args.contains { $0.hasPrefix("--follow") || ($0.hasPrefix("-") && !$0.hasPrefix("--") && $0.lowercased().contains("f")) }
        case "vite": return !args.contains("build")
        case "next", "nuxt", "astro": return ["dev", "start", "preview"].contains(verb)
        case "flask": return args.contains("run")
        case "manage", "django-admin": return verb == "runserver"
        case "ollama", "jekyll", "mkdocs", "webpack", "mlx_lm", "mlx_vlm": return verb == "serve" || verb == "server"
        case "hugo": return verb == "serve" || verb == "server"
        case "php": return args.contains("-S")
        case "caddy": return ["run", "file-server", "reverse-proxy"].contains(verb)
        case "cloudflared": return verb == "tunnel"
        case "wrangler": return verb == "dev" || verb == "tail"
        default: return false
        }
    }

    /// 是否應顯示執行中光環：僅背景 shell 且非停止中；main、前景 bash、子代理與閒置格標題不顯示。
    static func shouldShowHalo(item: RunningItem?, stopping: Set<String>) -> Bool {
        guard let item, isBackgroundShell(item) else { return false }
        return !stopping.contains(item.id)
    }
}

struct GitInfo: Equatable {
    var branch: String
    var ahead = 0
    var behind = 0
    var changed = 0
    var upstream = false
}

final class SessionActivity: ObservableObject {
    static let shared = SessionActivity()
    @Published private(set) var foreground: [UUID: [RunningItem]] = [:]
    @Published private(set) var background: [UUID: [RunningItem]] = [:]
    /// 資料夾 → git 狀態（nil：不是 git 資料夾）
    @Published private(set) var git: [String: GitInfo?] = [:]
    private var gitLoading: Set<String> = []
    /// 聊天室現在用的模型名字（ChatPane 換模型時更新；跟輸入框右下角的按鈕同一個名字）
    @Published private(set) var modelNames: [UUID: String] = [:]
    func setModel(_ id: UUID, _ name: String) { if modelNames[id] != name { modelNames[id] = name } }
    struct BackgroundTimeoutRecord: Equatable {
        let toolUseID: String
        let key: String
        let command: String
        let timeout: TimeInterval?   // nil＝指令沒給 timeout
        let isBackground: Bool
        var consumed: Bool = false
        var scannedConsumed: Bool = false
    }

    enum BackgroundCommandEntry: Equatable {
        case unique(String)
        /// 同一描述對應過多個不同指令，但所有候選指令皆以 `pet-progress watch` 開頭（例如反覆重啟的 watch）。
        /// 一旦混入任何非 watch 指令立刻降級為 `.ambiguous`，守住「寧可不隱藏也不誤藏一般工作」。
        case watchOnlyAmbiguous
        case ambiguous
    }

    private static let canonicalWatchCommand = "pet-progress watch"

    /// 丟到背景跑的 Bash：事件只給描述，指令本身只有 tool_use 看得到；先記下「描述 → 指令」，背景清單出現時拿來判斷有沒有叫外部模型與 watch 隱藏。
    /// 若同一描述對應過不同指令：全部都是 `pet-progress watch` 時維持 `.watchOnlyAmbiguous`（精確命中才可隱藏）；混入任何非 watch 指令則標為 `.ambiguous`（查表回 nil，寧可不隱藏也不誤藏）。
    private var backgroundCommands: [UUID: [String: BackgroundCommandEntry]] = [:]
    /// Bash tool_use 的 timeout（毫秒已換算為秒）：依提交順序保存，讓同描述的並行背景 Bash 依序配對不互蓋
    private var backgroundTimeouts: [UUID: [BackgroundTimeoutRecord]] = [:]
    /// 子代理：描述 → 它的模型標籤（子代理丟到背景之後，背景清單只剩描述，標籤靠這個找回來）
    private var agentTags: [UUID: [String: String]] = [:]
    /// 子代理自己開的工具，照開始的順序。歸哪一列在 running() 才決定：指令可能比背景清單早到
    struct AgentStep: Equatable {
        let id: String
        let parent: String          // 哪個子代理的（派它的那次 Agent 工具 id）
        let line: String
        var item: RunningItem? = nil     // 指令、子代理
        let since: Date                  // 同一個子代理的第一步什麼時候開始
        var ended: Date? = nil
        var done: Bool { ended != nil }
    }
    /// 找不到上層的子代理，兩步之間那一列留多久：每個讀檔、改檔都很短，做完就收會一直閃
    static let orphanLinger: TimeInterval = 30
    private var expiring: Set<UUID> = []

    /// 找不到上層的子代理停下來一陣子就收掉它那一列。有人還沒收就等會兒再看
    func expireOrphans(_ id: UUID, now: Date = Date()) {
        guard let steps = agentSteps[id] else { return }
        let rows = foreground[id, default: []] + background[id, default: []]
        func root(_ s: AgentStep) -> String { lineage(s.parent, in: id).last ?? s.parent }
        let orphans = steps.filter { agentRow($0.parent, rows: rows, in: id) == nil }
        guard !orphans.isEmpty else { return }
        let busy = Set(orphans.filter { $0.ended.map { now.timeIntervalSince($0) < Self.orphanLinger } ?? true }.map(root))
        let gone = Set(orphans.filter { !busy.contains(root($0)) }.map(\.id))
        if !gone.isEmpty { trimSteps(id) { gone.contains($0.id) } }
        guard !busy.isEmpty, expiring.insert(id).inserted else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.orphanLinger) { [weak self] in
            self?.expiring.remove(id)
            self?.expireOrphans(id)
        }
    }
    @Published private var agentSteps: [UUID: [AgentStep]] = [:]
    /// 子代理是誰派的：Agent 工具 id → 上一層子代理的 Agent 工具 id
    private var agentParents: [UUID: [String: String]] = [:]
    /// 背景清單的編號 → 派它的 Agent 工具 id
    private var agentTools: [UUID: [String: String]] = [:]

    /// 每次 Bash：tool_use id → 指令、它的指紋、在做什麼。開始時算一次，之後每秒重畫只拿來比
    struct BashRun: Equatable { let command: String, key: String?, at: Date, job: String?, detached: Bool }      // detached：一開始就丟背景的
    private var bashRuns: [UUID: [String: BashRun]] = [:]

    /// 背景清單只有說明；知道是哪次 Bash 開的就補上指令（說明重複、前景轉背景都靠這個）
    private func fillBackground(_ id: UUID) {
        guard var list = background[id], let runs = bashRuns[id], let links = agentTools[id] else { return }
        for i in list.indices where list[i].kind == "bash" {
            guard let run = links[list[i].id].flatMap({ runs[$0] }), !run.command.isEmpty, list[i].command != run.command else { continue }
            list[i].command = run.command; list[i].tag = Self.externalModel(in: run.command)
        }
        if list != background[id] { background[id] = list }
    }

    private func linkTask(_ task: Any?, _ tool: Any?, in id: UUID) {
        if let task = task as? String, let tool = tool as? String, !task.isEmpty, !tool.isEmpty { agentTools[id, default: [:]][task] = tool }
    }

    /// 這個子代理自己，再來是派它的、派它的那個的…
    private func lineage(_ tool: String, in id: UUID) -> [String] {
        var out = [tool]
        while out.count < 32, let up = agentParents[id]?[out[out.count - 1]] { out.append(up) }
        return out
    }

    /// 這個子代理算在哪一列：自己有列就是自己，沒有就往上一層找。對不到回 nil，不猜
    private func agentRow(_ tool: String, rows: [RunningItem], in id: UUID) -> Int? {
        for t in lineage(tool, in: id) {
            if let i = rows.firstIndex(where: { $0.kind == "agent" && ($0.id == t || ($0.background && agentTools[id]?[$0.id] == t)) }) { return i }
        }
        return nil
    }

    /// 拿掉不再需要的步驟：它的那一列已經不在（gone）的全拿掉；做完的每個子代理只留最後一步
    private func trimSteps(_ id: UUID, dropping gone: (AgentStep) -> Bool = { _ in false }) {
        guard let steps = agentSteps[id] else { return }
        var seen: Set<String> = []
        let kept = Array(steps.reversed().filter { !gone($0) && (!$0.done || seen.insert($0.parent).inserted) }.reversed())
        guard kept != steps else { return }
        // 子代理結束時還沒等到結果的 Bash 也沒了；留著的話，同一段指令再跑一次會分不出是哪次
        let ids = Set(kept.map(\.id))
        for s in steps where !s.done && !ids.contains(s.id) && bashRuns[id]?[s.id]?.detached == false { bashRuns[id]?[s.id] = nil }
        agentSteps[id] = kept.isEmpty ? nil : kept
    }

    /// 還在等使用者核准的工具：聊天室 → 請求編號 → tool_use_id
    @Published private var approvalTools: [UUID: [String: String]] = [:]
    func approvals(_ id: UUID) -> Set<String> { Set((approvalTools[id] ?? [:]).values) }
    func approvalAnswered(_ request: String) {
        for (id, m) in approvalTools where m[request] != nil { approvalTools[id]?[request] = nil }
    }

    static func recordBackgroundCommand(_ command: String, forKey key: String, in map: inout [String: BackgroundCommandEntry]) {
        guard !key.isEmpty, !command.isEmpty else { return }
        switch map[key] {
        case nil:
            map[key] = .unique(command)
        case .unique(let existing) where existing == command:
            break
        case .unique(let existing):
            if PetProgressStateMachine.isPetProgressWatchCommand(existing),
               PetProgressStateMachine.isPetProgressWatchCommand(command) {
                map[key] = .watchOnlyAmbiguous
            } else {
                map[key] = .ambiguous
            }
        case .watchOnlyAmbiguous:
            if !PetProgressStateMachine.isPetProgressWatchCommand(command) {
                map[key] = .ambiguous
            }
        case .ambiguous:
            break
        }
    }

    /// 背景清單的描述 → 當初的指令：先找同名描述；同名描述對應過不同指令時，僅在所有候選皆為 `pet-progress watch` 時回傳代表指令，其餘視為有歧義回傳 nil。
    /// 沒寫描述的指令，背景清單給的是指令開頭（可能截斷、只有第一行），比對前綴時若命中歧義描述鍵，一律回傳 nil。
    static func lookupCommand(_ desc: String, in m: [String: BackgroundCommandEntry]) -> String? {
        if let entry = m[desc] {
            switch entry {
            case .unique(let c): return c
            case .watchOnlyAmbiguous: return canonicalWatchCommand
            case .ambiguous: return nil
            }
        }
        // 換行、連續空白一律當一個空格比（背景清單可能把多行指令攤成一行）
        func flat(_ s: String) -> String { s.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ") }
        let head = flat(desc.trimmingCharacters(in: CharacterSet(charactersIn: "…").union(.whitespacesAndNewlines)))
        guard head.count >= 8 else { return nil }
        var matched: String?
        var multipleMatched = false
        var allMatchedAreWatch = true
        for (key, entry) in m {
            switch entry {
            case .unique(let c):
                let commandHit = flat(c).hasPrefix(head)
                guard commandHit || flat(key).hasPrefix(head) else { continue }
                let isWatch = PetProgressStateMachine.isPetProgressWatchCommand(c)
                // 只靠「描述鍵」命中的 watch 不能當隱藏依據：按 Ctrl+B 由前景轉背景的工作不會記進對照表，
                // 若它的描述剛好與先前某個 watch 的描述共用前綴，單靠描述鍵會把它誤判成 watch（寧可不隱藏）
                if isWatch && !commandHit { continue }
                if let prev = matched {
                    if prev != c {
                        multipleMatched = true
                        allMatchedAreWatch = allMatchedAreWatch && isWatch
                    }
                } else {
                    matched = c
                    allMatchedAreWatch = isWatch
                }
            case .watchOnlyAmbiguous:
                // 只剩描述鍵，無法排除共用前綴、由 Ctrl+B 轉背景的非 watch 工作。
                if flat(key).hasPrefix(head) { return nil }
            case .ambiguous:
                if flat(key).hasPrefix(head) { return nil }
            }
        }
        if multipleMatched {
            return allMatchedAreWatch ? canonicalWatchCommand : nil
        }
        return matched
    }

    private static func timeoutRecordMatches(_ rec: BackgroundTimeoutRecord, desc: String, command: String?, head: String) -> Bool {
        if rec.key == desc { return true }
        if let cmd = command, !cmd.isEmpty, (rec.key == cmd || rec.command == cmd) { return true }
        guard head.count >= 8 else { return false }
        func flat(_ s: String) -> String { s.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ") }
        if !rec.command.isEmpty, flat(rec.command).hasPrefix(head) { return true }
        return flat(rec.key).hasPrefix(head)
    }

    /// 供 background_tasks_changed 新出現任務消費對應 timeout（FIFO）：
    /// 1) 優先消費最早未消費且 run_in_background==true 的吻合記錄（並行同描述不互蓋）
    /// 2) 其次消費最新未消費的前景記錄（如 Ctrl+B 轉背景）
    /// 3) 最後回退到最新一筆已消費的吻合記錄；對不上回 nil（由呼叫端退回預設 30 分）
    static func consumeTimeout(_ desc: String, command: String? = nil, from records: inout [BackgroundTimeoutRecord]) -> TimeInterval? {
        func flat(_ s: String) -> String { s.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ") }
        let head = flat(desc.trimmingCharacters(in: CharacterSet(charactersIn: "…").union(.whitespacesAndNewlines)))
        if let idx = records.firstIndex(where: { $0.isBackground && !$0.consumed && timeoutRecordMatches($0, desc: desc, command: command, head: head) }) {
            records[idx].consumed = true
            return records[idx].timeout
        }
        if let idx = records.lastIndex(where: { !$0.isBackground && !$0.consumed && timeoutRecordMatches($0, desc: desc, command: command, head: head) }) {
            records[idx].consumed = true
            return records[idx].timeout
        }
        if let idx = records.lastIndex(where: { timeoutRecordMatches($0, desc: desc, command: command, head: head) }) {
            return records[idx].timeout
        }
        return nil
    }

    /// 供 ProcessScan 掃到的新外部背景程序按 FIFO 消費 timeout（獨立於 background_tasks_changed 的 consumed 旗標，不互干擾）：
    /// 兩個同指令程序依啟動先後各自取得對應 timeout；全數已消費時退回最後一筆吻合記錄，對不上回 nil（退回預設 30 分）。
    static func consumeScannedTimeout(_ desc: String, command: String? = nil, from records: inout [BackgroundTimeoutRecord]) -> TimeInterval? {
        func flat(_ s: String) -> String { s.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ") }
        let head = flat(desc.trimmingCharacters(in: CharacterSet(charactersIn: "…").union(.whitespacesAndNewlines)))
        if let idx = records.firstIndex(where: { !$0.scannedConsumed && timeoutRecordMatches($0, desc: desc, command: command, head: head) }) {
            records[idx].scannedConsumed = true
            return records[idx].timeout
        }
        return records.last(where: { timeoutRecordMatches($0, desc: desc, command: command, head: head) })?.timeout
    }

    /// 從指令文字看得出它叫了哪個外部模型（看不出來就 nil）
    static func externalModel(in command: String) -> String? {
        func value(after flags: [String], in text: String) -> String? {
            for f in flags {
                if let r = text.range(of: #"(?:^|\s)\#(NSRegularExpression.escapedPattern(for: f))(?:\s+|=)(\S+)"#, options: .regularExpression) {
                    let hit = String(text[r]).trimmingCharacters(in: .whitespaces)
                    let v = hit.dropFirst(f.count).drop { $0 == " " || $0 == "\t" || $0 == "=" }
                    return String(v).trimmingCharacters(in: CharacterSet(charactersIn: "'\""))
                }
            }
            return nil
        }
        // 一段一段看（; && || | 換行分開）：只認「這一段的第一個詞」真的是已知外部模型 CLI；grep agy、which codex 這種只是提到名字的不算
        let normalized = command.replacingOccurrences(of: "&&", with: ";").replacingOccurrences(of: "||", with: ";")
        // 單一個 & 也是分隔（`agy … & agy … &` 同時開好幾個）：事件那一列只取第一段，其他的交給程序掃描
        for seg in normalized.split(whereSeparator: { ";|\n&".contains($0) }) {
            let c = String(seg)
            var tokens = AgentJob.words(seg)
            // 跳過 VAR=值、sudo、time、nohup、exec、env 這些前綴
            while let t = tokens.first, (t.contains("=") && !t.hasPrefix("-") && !t.hasPrefix("/")) || ["sudo", "time", "nohup", "exec", "env", "command"].contains(t) { tokens.removeFirst() }
            if let tool = AgentJob.scriptTool(tokens) { tokens = tool }
            guard let head = tokens.first.map({ ($0.trimmingCharacters(in: CharacterSet(charactersIn: "'\"")) as NSString).lastPathComponent }) else { continue }
            switch head {
            case "codenv-agy":
                // 沒寫 --model 就是工具的預設，等掃到實際的程序才知道是哪個
                let families = ["neon": "gemini-4-neon", "helium": "gemini-helium", "hydrogen": "gemini-4-hydrogen", "carbon": "gemini-4-carbon"]      // 工具只收這幾個
                return value(after: ["--model"], in: c).flatMap { families[$0] }.map { "agy " + Self.prettyGeminiModel($0) } ?? "agy"
            case "codenv-codex": return "Codex"
            case "agy", "agyp":
                if let m = value(after: ["--model", "-m"], in: c) {
                    // 思考強度在名字尾巴（-low／-medium／-high／-xhigh）：加「・low」「・medium」「・high」「・xhigh」
                    let lvKey = AgyBridge.level(m) ?? (m.lowercased().hasSuffix("-xhigh") ? "xhigh" : nil)
                    let lv = lvKey.map { ["low": "・low", "medium": "・medium", "high": "・high", "xhigh": "・xhigh"][$0] ?? "" } ?? ""
                    let known = AgyBridge.name(m)
                    // 標籤前面寫工具（跟 Codex、Muse 一樣），圖示才分得出是 agy 還是真的 Gemini
                    if known != m { return "agy " + known + lv }
                    // 不在 AgyBridge.models 選單裡的新模型（如 gemini-4-neon-xhigh）：先去強度尾碼，再對齊顯示名稱
                    let stem = lvKey.flatMap { k in m.lowercased().hasSuffix("-" + k) ? String(m.dropLast(k.count + 1)) : nil } ?? m
                    let stemKnown = AgyBridge.name(stem)
                    return "agy " + (stemKnown != stem ? stemKnown : Self.prettyGeminiModel(stem)) + lv
                }
                return "agy"
            case "codex":
                if let m = value(after: ["--model", "-m"], in: c) { return "Codex " + m }
                return "Codex"
            case "copilot": return "Copilot"
            case "dspublic", "dsfree", "dsh-safe":
                if let m = value(after: ["--model", "-m"], in: c) { return "DeepSeek " + m }
                return "DeepSeek"
            case "qwenapi":
                if let m = value(after: ["--model", "-m"], in: c) { return "Qwen " + m }
                return "Qwen"
            case "groqfree":
                if let m = value(after: ["--model", "-m"], in: c) { return "Groq " + m }
                return "Groq"
            case "museapi", "muse2api":
                if let m = value(after: ["--model", "-m"], in: c) { return "Muse " + m }
                return "Muse"
            case "gemfree":
                if let m = value(after: ["--model", "-m"], in: c) {
                    let name = Self.prettyGeminiModel(m)
                    return name.lowercased().hasPrefix("gemini") ? name : "Gemini " + name
                }
                return L("Gemini API（免費）")
            case "gdock":
                return "Gemini 桌面版"
            case let h where h == "mlx_lm" || h == "mlx_vlm" || ProcessScan.isPythonInterpreter(h):
                if c.contains("mlx_vlm") || c.contains("mlx_lm") { return L("本機") }
                // 用 python 起的 muse2api 服務：命令列第一個程式檔就是它才算（grep muse2api 這種只是提到名字的不算）。維持原規則，不排除 -c／-m 之後的參數
                let pyArgs = Array(tokens.dropFirst())
                if let script = pyArgs.first(where: { !$0.hasPrefix("-") }),
                   ["muse2api", "muse2api.py"].contains((script as NSString).lastPathComponent) { return "Muse" }
                // gdock（Gemini 桌面版）：同樣看第一個程式檔，但 -c／-m 之後的參數不算腳本（python -m gdock、python -c gdock 只是提到名字）
                if let i = pyArgs.firstIndex(where: { !$0.hasPrefix("-") }),
                   !(i > 0 && ["-c", "-m"].contains(pyArgs[i - 1])) {
                    let scriptName = (pyArgs[i].trimmingCharacters(in: CharacterSet(charactersIn: "'\"")) as NSString).lastPathComponent
                    if scriptName == "gdock" { return "Gemini 桌面版" }
                }
                // 實際的啟動方式（museapi 的說明裡寫的）：.venv/bin/python -m uvicorn app:app --host 127.0.0.1 --port 18610；Muse 服務固定用 18610 埠
                if c.contains("uvicorn"), c.range(of: #"--port(?:\s+|=)18610(?:\s|$)"#, options: .regularExpression) != nil { return "Muse" }
            default: break
            }
        }
        return nil
    }

    /// 把不在 AgyBridge.models 清單裡的 gemini-* 代號整理成與 AgyBridge.name 一致的顯示名稱（例如 gemini-4-neon → Gemini 4 Neon）
    private static func prettyGeminiModel(_ raw: String) -> String {
        guard raw.lowercased().hasPrefix("gemini-") else { return raw }
        let parts = raw.split(separator: "-").map { tok -> String in
            let s = String(tok)
            return s.contains(where: \.isLetter) ? s.prefix(1).uppercased() + s.dropFirst() : s
        }
        return parts.isEmpty ? raw : parts.joined(separator: " ")
    }

    /// 子代理指定的模型（Agent 工具的 model：haiku／sonnet／opus 或完整名字）：用跟模型面板同一套名字；沒指定（跟著主對話）就是 nil
    static func subagentModel(_ raw: Any?) -> String? {
        guard let m = (raw as? String)?.trimmingCharacters(in: .whitespaces).lowercased(), !m.isEmpty, m != "inherit" else { return nil }
        if let hit = ModelChoice.known.first(where: { $0.value.lowercased() == m || $0.resolved.lowercased() == m }) { return hit.name }
        let alias = ["haiku": "Haiku 5.5", "sonnet": "Sonnet 5.5", "opus": "Opus 5.5"]
        return alias[m] ?? m
    }

    struct FakeBackgroundShellSpec: Equatable {
        var text: String
        var elapsedSeconds: TimeInterval
        var timeoutSeconds: TimeInterval?
        var tag: String? = nil
        var pid: Int32? = nil
    }

    /// 解析測試參數 `<elapsedSec>[/<timeoutMs>[/<kindOrLabel>]]`（多筆用逗號分開）。
    /// 例如：`900/1800000,1620/1800000/agy`；timeoutMs 填 `default`、空字串或省略表示使用預設 30 分鐘。
    static func parseFakeSpecs(_ raw: String) -> [FakeBackgroundShellSpec]? {
        let entries = raw.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        guard !entries.isEmpty else { return nil }
        var out: [FakeBackgroundShellSpec] = []
        for (idx, entry) in entries.enumerated() {
            let parts = entry.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
            guard let elapsed = Double(parts[0]), elapsed.isFinite, elapsed >= 0 else { return nil }
            let timeoutSec: TimeInterval?
            if parts.count >= 2, !parts[1].isEmpty, parts[1].lowercased() != "default" {
                if let ms = Double(parts[1]) {
                    timeoutSec = BackgroundShellProgress.parseTimeoutSeconds(ms)
                } else {
                    timeoutSec = BackgroundShellProgress.parseTimeoutSeconds(parts[1])
                }
            } else {
                timeoutSec = nil
            }
            let kindOrLabel = parts.count >= 3 ? parts[2] : ""
            if kindOrLabel.lowercased() == "agy" {
                out.append(FakeBackgroundShellSpec(
                    text: "agy -p Carbon fixes second round",
                    elapsedSeconds: elapsed,
                    timeoutSeconds: timeoutSec,
                    tag: "agy Gemini 4 Carbon・high",
                    pid: 1
                ))
            } else {
                let text = kindOrLabel.isEmpty ? "sleep 600 # \(idx)" : kindOrLabel
                out.append(FakeBackgroundShellSpec(
                    text: text,
                    elapsedSeconds: elapsed,
                    timeoutSeconds: timeoutSec,
                    tag: Self.externalModel(in: text),
                    pid: nil
                ))
            }
        }
        return out
    }

    /// 測試用（--state-dir 才會被呼叫）：塞假的背景項目，拍「正在跑」版面用。第 1 個背景 shell、第 2 個外部 agy，其餘是 shell。
    /// 可選傳 elapsedSeconds（已跑秒數）與 timeoutSeconds（上限秒數，nil 使用預設 30 分鐘）。
    func injectFakeForTest(_ id: UUID, count: Int, elapsedSeconds: TimeInterval? = nil, timeoutSeconds: TimeInterval? = nil) {
        var list: [RunningItem] = []
        for n in 0..<count {
            let elapsed = elapsedSeconds ?? (n == 1 ? 200 : Double(30 + n * 20))
            if n == 1 {
                list.append(RunningItem(id: "fake\(n)", text: "agy -p Carbon fixes second round", since: Date().addingTimeInterval(-elapsed), background: true, kind: "bash", pid: 1, tag: "agy Gemini 4 Carbon・high", timeoutSeconds: timeoutSeconds))
            } else {
                list.append(RunningItem(id: "fake\(n)", text: "sleep 600 # \(n)", since: Date().addingTimeInterval(-elapsed), background: true, kind: "bash", timeoutSeconds: timeoutSeconds))
            }
        }
        background[id] = list
    }

    /// 測試用（--state-dir 才會被呼叫）：依明確規格塞入多筆假背景 shell（各自指定已跑秒數與 timeout）。
    func injectFakeBackgroundShellsForTest(_ id: UUID, specs: [FakeBackgroundShellSpec]) {
        background[id] = specs.enumerated().map { n, spec in
            RunningItem(
                id: "fake-bg-\(n)",
                text: spec.text,
                since: Date().addingTimeInterval(-spec.elapsedSeconds),
                background: true,
                kind: "bash",
                pid: spec.pid,
                tag: spec.tag ?? Self.externalModel(in: spec.text),
                timeoutSeconds: spec.timeoutSeconds
            )
        }
    }

    /// 測試用（--state-dir + CODENV_FAKE_RUNNING=badges 才會被呼叫）：塞一組涵蓋各外部模型 CLI 徽章的假列，拍「正在跑」版面用。
    func injectFakeBadgesForTest(_ id: UUID) {
        let cmds = [
            "agyp --model gemini-4-neon-xhigh -p review",
            "dspublic --public -m deepseek-flash",
            "qwenapi --public -m qwen4-max",
            "dsh-safe \"x\"",
            "groqfree",
            "museapi --model muse-image \"x\"",
            "gemfree",
            "echo x | dspublic --public",
        ]
        background[id] = cmds.enumerated().map { n, cmd in
            RunningItem(
                id: "fake-badge-\(n)",
                text: cmd,
                since: Date().addingTimeInterval(-Double(30 + n * 25)),
                background: true,
                kind: "bash",
                pid: 1,
                tag: Self.externalModel(in: cmd)
            )
        }
    }

    func running(_ id: UUID) -> [RunningItem] {
        var fg = foreground[id] ?? []
        // 子代理還在前景跑的時候，背景清單可能也列了同一個：只列一次。知道是誰派的就看編號，不知道才看描述
        let fgAgents = fg.filter { $0.kind == "agent" }, links = agentTools[id] ?? [:]
        let bg = (background[id] ?? []).filter { b in !(b.kind == "agent" && fgAgents.contains { a in links[b.id].map { $0 == a.id } ?? (a.text == b.text) }) }
        let steps = agentSteps[id] ?? []

        // 對得上子代理的寫進它那一列。找不到上層的，一個子代理一列（不是一步一列：讀檔、改檔一下就結束，會閃）；它再開的子代理有名字，自己一列
        var owned: [(step: AgentStep, row: String)] = []
        for step in steps {
            let rows = fg + bg
            if let i = agentRow(step.parent, rows: rows, in: id) { owned.append((step, rows[i].id)); continue }
            if let item = step.item, item.kind == "agent" { if !step.done { fg.append(item) }; continue }
            let row = "agent-" + (lineage(step.parent, in: id).last ?? step.parent)
            if !fg.contains(where: { $0.id == row }) { fg.append(RunningItem(id: row, text: L("子代理"), since: step.since, background: false, kind: "agent")) }
            owned.append((step, row))
        }
        var rows = fg + bg
        for i in rows.indices where rows[i].kind == "agent" {
            let mine = owned.filter { $0.row == rows[i].id }.map(\.step), open = mine.filter { !$0.done }
            rows[i].doing = (open.last ?? mine.last)?.line
            rows[i].openSteps = Dictionary(open.map { ($0.id, $0.line) }, uniquingKeysWith: { $1 })
        }
        let runs = bashRuns[id] ?? [:], waiting = approvals(id)
        /// 一列（或子代理的一步）是哪次 Bash；nil＝不知道
        func run(_ it: RunningItem) -> BashRun? { runs[it.background ? links[it.id] ?? "" : it.id] }
        for i in rows.indices where rows[i].kind == "bash" { rows[i].job = run(rows[i])?.job }
        guard scanned[id]?.isEmpty == false else { return rows }
        // 還在等核准的沒有開始跑，不會有程序
        var jobs: [Job] = [], unknown = false
        for it in rows where it.kind == "bash" && !(waiting.contains(it.id) && !it.background) {
            if let r = run(it) { jobs.append(Job(row: it.id, key: r.key, at: r.at)) } else { unknown = true }
        }
        for o in owned where !o.step.done && !waiting.contains(o.step.id) && o.step.item?.kind == "bash" {
            if let r = runs[o.step.id] { jobs.append(Job(row: o.row, key: r.key, at: r.at)) }
        }
        // 同一段指令還有別次（剛停掉、背景清單還沒列出來的），也不能確定是哪一次
        let live = Dictionary(grouping: runs.filter { !waiting.contains($0.key) }.values, by: \.key).mapValues(\.count)
        let scan = matchScanned(id, jobs: unknown ? [] : jobs.filter { live[$0.key] == 1 })
        for i in rows.indices {
            if rows[i].background, rows[i].kind == "bash" {
                let mine = run(rows[i])
                // 沒對上的程序裡，只有確定在別段指令底下的才不寫
                rows[i].maybe = scan.rest.filter { p in p.shell.map { mine == nil || $0.key == mine?.key } ?? true }
            }
            guard let found = scan.owned[rows[i].id] else { continue }
            rows[i].inner = found
            guard rows[i].kind == "bash" else { continue }
            // 實際跑起來的程序最準：派工工具的預設模型只有它知道。同時跑好幾個不同的就不寫哪個
            rows[i].tag = found.allSatisfy { $0.tag == found[0].tag } ? found[0].tag : nil
            if rows[i].job == nil, let job = found[0].job, found.allSatisfy({ $0.job == job }) { rows[i].job = job }
        }
        return rows + scan.rest
    }

    /// 目前有任何執行項目（前景、背景、掃描到）的對話 id
    var activeIDs: Set<UUID> {
        var s = Set<UUID>()
        for (id, list) in foreground where !list.isEmpty { s.insert(id) }
        for (id, list) in background where !list.isEmpty { s.insert(id) }
        for (id, list) in scanned where !list.isEmpty { s.insert(id) }
        for (id, steps) in agentSteps where !steps.isEmpty { s.insert(id) }
        return s
    }

    /// 零配置快速檢查：目前是否有任何前景、背景或掃描到的執行項目（與 `!activeIDs.isEmpty` 等價）
    var hasAnyActive: Bool {
        foreground.values.contains { !$0.isEmpty }
            || background.values.contains { !$0.isEmpty }
            || scanned.values.contains { !$0.isEmpty }
            || agentSteps.values.contains { !$0.isEmpty }
    }

    // MARK: 掃程序（ProcessScan.swift）：Bash 用 `&` 丟出去的 agy／codex／copilot，事件追不到，靠掃 claude 底下的程序補上
    /// 掃到的項目（背景）
    @Published private(set) var scanned: [UUID: [RunningItem]] = [:]
    /// 每格 claude 的 pid（ChatPane 登記；沒有就不掃）
    private var pidProviders: [UUID: () -> Int32?] = [:]
    /// Claude 主程序結束後仍保留最後的 PID；背景子程序的 CLAUDE_PID 環境變數仍用它來辨認所屬聊天室。
    private(set) var lastClaudePIDs: [UUID: Int32] = [:]
    private var scanTimer: Timer?
    private let scanQueue = DispatchQueue(label: "scan-processes", qos: .utility)
    private var scanning = false

    /// 純查詢：依已登記的 `pidProviders` 現值與唯讀的 `lastClaudePIDs` 反查所屬聊天室 ID（不寫入狀態、不建立第二套對照表；對不到回 `nil`）。
    /// - 查找順序：先檢查所有已登記 `pidProviders` 的即時現值；找不到再唯讀檢查 `lastClaudePIDs`。
    /// - 同一 PID 同時出現在某聊天室即時現值與另一聊天室歷史值時，即時現值優先。
    /// - 若某聊天室目前已有不同的即時正值 PID，略過其尚未被 `scanNow` 覆寫的舊 `lastClaudePIDs`。
    func conversationID(forClaudePID pid: Int32) -> UUID? {
        guard pid > 0 else { return nil }
        let registeredIDs = pidProviders.keys.sorted { $0.uuidString < $1.uuidString }
        var livePIDByChat: [UUID: Int32] = [:]
        for id in registeredIDs {
            guard let current = pidProviders[id]?(), current > 0 else { continue }
            if current == pid { return id }
            livePIDByChat[id] = current
        }
        for id in lastClaudePIDs.keys.sorted(by: { $0.uuidString < $1.uuidString }) {
            guard livePIDByChat[id] == nil, lastClaudePIDs[id] == pid else { continue }
            return id
        }
        return nil
    }

    private var stopHandlers: [UUID: (String) -> Void] = [:]
    func register(_ id: UUID, pid: @escaping () -> Int32?, stopTask: ((String) -> Void)? = nil) {
        pidProviders[id] = pid
        stopHandlers[id] = stopTask
        if scanTimer == nil {
            let t = Timer(timeInterval: Self.scanInterval, repeats: true) { [weak self] _ in self?.scanNow() }
            RunLoop.main.add(t, forMode: .common)
            scanTimer = t
        }
    }
    func unregister(_ id: UUID) {
        pidProviders[id] = nil
        stopHandlers[id] = nil
        backgroundCommands[id] = nil
        backgroundTimeouts[id] = nil
        agentTags[id] = nil
        bashRuns[id] = nil
        if scanned[id] != nil { scanned[id] = nil }
        if pidProviders.isEmpty { scanTimer?.invalidate(); scanTimer = nil }
    }
    static let scanInterval: TimeInterval = 4

    /// 供 `scanNow` 與單元測試共用：依已登記的 `pidProviders` 更新 `lastClaudePIDs` 並組出本次掃描的 `pid -> 聊天室` 對照。
    func collectScanOwners() -> [Int32: UUID] {
        var owners: [Int32: UUID] = [:]
        for (id, f) in pidProviders {
            if let p = f() { lastClaudePIDs[id] = p }
            if let p = lastClaudePIDs[id] { owners[p] = id }
        }
        return owners
    }

    /// 供 `scanNow` 與單元測試共用：將單次程序掃描結果依既有項目與 timeout 記錄寫入 `scanned`
    /// only：只更新 owners 這幾格，其他格照舊
    func applyScanResults(_ found: [Int32: [ScannedProcess]], owners: [Int32: UUID], only: Bool = false) {
        var next = only ? scanned : [:]
        for (pid, id) in owners where self.pidProviders[id] != nil {   // 掃描途中被取消登記的不寫回
            let old = Dictionary((self.scanned[id] ?? []).map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
            var recs = self.backgroundTimeouts[id] ?? []
            let hadRecs = self.backgroundTimeouts[id] != nil
            let sortedFound = (found[pid] ?? []).sorted {
                $0.started != $1.started ? $0.started < $1.started : $0.pid < $1.pid
            }
            next[id] = sortedFound.map { p in
                let key = "proc-\(p.pid)-\(Int(p.started.timeIntervalSince1970 * 1_000_000))"
                if let existing = old[key] { return existing }
                return RunningItem(id: key, text: p.command, since: p.started, background: true, kind: "bash", pid: p.pid,
                                   tag: Self.externalModel(in: p.command) ?? (p.command.split(separator: " ").first.map { ($0 as NSString).lastPathComponent }),
                                   timeoutSeconds: Self.consumeScannedTimeout(p.command, command: p.command, from: &recs), job: p.job, shell: p.shell)
            }
            if hadRecs { self.backgroundTimeouts[id] = recs }
        }
        if next != self.scanned { self.scanned = next }
    }

    /// 掃一次：沒有任何 claude 在跑就不讀程序表
    func scanNow() {
        guard !ClaudeEnvironment.testing else { return }
        guard !scanning else { return }
        let owners = collectScanOwners()
        guard !owners.isEmpty else {
            if !scanned.isEmpty { scanned = [:] }
            return
        }
        scanning = true
        let pids = Set(owners.keys)
        scanQueue.async { [weak self] in
            let found = ProcessScan.scan(claudePIDs: pids)
            DispatchQueue.main.async {
                guard let self else { return }
                self.scanning = false
                self.applyScanResults(found, owners: owners)
            }
        }
    }

    // MARK: 停止一個項目（右欄「正在跑」每列右邊的 ✕）
    /// 正在停的項目（那一列變灰，過一下就移除）
    @Published private(set) var stopping: Set<String> = []

    /// 這一列能不能停：掃到的外部程序（有 pid）、事件追到的背景指令（stop_task）。主對話用 ⌃ C、子代理和前景指令不給
    func canStop(_ it: RunningItem) -> Bool {
        if it.pid != nil || !it.inner.isEmpty { return true }
        return it.background && it.kind == "bash"
    }
    static let stopGrace: TimeInterval = 4
    /// 這一列正在停：它自己、或它會停的每一個都在停
    func isStopping(_ it: RunningItem) -> Bool { stopping.contains(it.id) || (!it.inner.isEmpty && it.inner.allSatisfy { stopping.contains($0.id) }) }
    private func markStopping(_ key: String, for seconds: TimeInterval) {
        stopping.insert(key)
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { [weak self] in self?.stopping.remove(key) }
    }

    /// ✕ 的確認視窗。規則：按下去會停掉的全部寫出來，一個都不能少；只寫模型、在做什麼、pid，不寫指令內容
    static func stopNotice(_ it: RunningItem) -> (title: String, body: String) {
        func process(_ p: RunningItem) -> String { [programName(p), p.job, p.pid.map { "pid \($0)" }].compactMap { $0 }.joined(separator: " · ") }
        let inner = it.inner.map(process).joined(separator: "\n"), maybe = it.maybe.map(process).joined(separator: "\n")
        if it.pid != nil { return (L("停止 \(programName(it))？"), process(it)) }
        if it.background, it.kind == "bash" { return (L("停止「\(RunningRowText.name(it))」？"), [L("會停掉它現在底下的全部程序，包括還沒掃到的。"), inner.isEmpty ? nil : L("會一起停止：") + "\n" + inner, maybe.isEmpty ? nil : L("不確定是不是它開的，可能也會停止：") + "\n" + maybe].compactMap { $0 }.joined(separator: "\n\n")) }
        return (it.inner.count == 1 ? L("停止 \(programName(it.inner[0]))？") : L("停止這 \(it.inner.count) 個程序？"), inner + "\n" + L("「\(RunningRowText.name(it))」本身不會停"))
    }

    /// 停之前問一次。問之前、按下停止之後都重掃（平常 4 秒才掃一次，視窗也可能開很久），回要停的那一列；nil＝不停。
    /// 出現沒寫過的程序才重問，變少不用；最多重問一次，一直有新的也要停得掉。底下已經沒東西可停、或正在停的就不問
    func confirmStop(_ it: RunningItem, conversation id: UUID, rescan: (() -> Void)? = nil, ask: ((title: String, body: String)) -> Bool) -> RunningItem? {
        func current() -> RunningItem? {
            if let rescan { rescan() } else { scanSync(id) }
            return running(id).first { $0.id == it.id && canStop($0) && !isStopping($0) }
        }
        func targets(_ it: RunningItem) -> Set<String> { Set((it.inner + it.maybe).map(\.id)) }
        guard let first = current() else { return nil }
        guard ask(Self.stopNotice(first)), let second = current() else { return nil }
        if targets(second).isSubset(of: targets(first)) { return second }
        var notice = Self.stopNotice(second)
        // 背景工作的視窗本來就寫了會停掉底下全部；其他的要說清楚，因為這次之後不再重問
        if !(second.background && second.kind == "bash") { notice.body += "\n\n" + L("這段時間新開的也會一起停止。") }
        return ask(notice) ? current() : nil
    }
    private func scanSync(_ id: UUID) {
        guard !ClaudeEnvironment.testing, let pid = pidProviders[id]?() ?? lastClaudePIDs[id] else { return }
        applyScanResults(ProcessScan.scan(claudePIDs: [pid]), owners: [pid: id], only: true)
    }
    static func programName(_ p: RunningItem) -> String { p.tag.flatMap { $0.isEmpty ? nil : $0 } ?? "shell" }

    /// 停掉。掃到的：核對 pid＋啟動時間再送 SIGTERM（3 秒後還活著 SIGKILL）；事件追到的背景指令：叫 Claude Code 自己的 stop_task。log 是測試用
    func stop(_ it: RunningItem, conversation id: UUID, log: ((String) -> Void)? = nil) {
        guard canStop(it), !isStopping(it) else { return }
        if it.pid == nil, !(it.background && it.kind == "bash") {
            for p in it.inner { stop(p, conversation: id, log: log) }
            markStopping(it.id, for: 0.8)
            return
        }
        if let pid = it.pid {
            guard ProcessScan.stop(pid: pid, started: it.since, log: log) else {
                // 已經不在了（或 pid 被重用）：沒送任何訊號，直接把這一列拿掉
                EventLog.log("正在跑", "停止 pid \(pid)：程序已不在，直接移除項目")
                scanned[id] = (scanned[id] ?? []).filter { $0.id != it.id }
                return
            }
            EventLog.log("正在跑", "已要求停止外部程序（pid \(pid)）")
        } else if let h = stopHandlers[id] {
            h(it.id); log?("stop_task \(it.id)")
            EventLog.log("正在跑", "已送出 stop_task（項目 \(String(it.id.prefix(16)))）")
        } else {
            EventLog.log("正在跑", "無法停止項目 \(String(it.id.prefix(16)))：對話未連線")
            return
        }
        // 程序最多 3 秒後才強制結束，這段時間還會看到它（和它底下的）：一直變灰，不能再按。背景工作結束了清單會自己拿掉
        for key in [it.id] + it.inner.map(\.id) { markStopping(key, for: Self.stopGrace) }
        DispatchQueue.main.asyncAfter(deadline: .now() + (it.pid == nil ? Self.stopGrace : 0.8)) { [weak self] in
            guard let self else { return }
            if self.scanned[id]?.contains(where: { $0.id == it.id }) == true { self.scanned[id] = self.scanned[id]!.filter { $0.id != it.id } }
            if self.background[id]?.contains(where: { $0.id == it.id }) == true { self.background[id] = self.background[id]!.filter { $0.id != it.id } }
        }
    }

    /// 切換前重掃一次，避免沿用上次掃描後已結束的工作。每筆事件只抵掉一個程序。
    func switchJobs(_ id: UUID) -> [String] {
        let pid = pidProviders[id]?() ?? lastClaudePIDs[id]
        let fresh = pid.flatMap { ProcessScan.scan(claudePIDs: [$0])[$0] } ?? []
        return Self.switchJobs(events: background[id] ?? [], fresh: fresh)
    }

    static func switchJobs(events: [RunningItem], fresh: [ScannedProcess]) -> [String] {
        var jobs = events.map { $0.command ?? $0.text }
        var unmatched = events.filter { $0.kind == "bash" }
        for item in fresh {
            let tag = externalModel(in: item.command)
            // 同一次 Bash 裡的（codenv-agy 底下的 agy）就是那一件，不另外算
            if let shell = item.shell {
                let same = { (e: RunningItem) -> Bool in e.kind == "bash" && e.command.flatMap(ProcessScan.key) == shell.key }
                if let i = unmatched.firstIndex(where: same) { unmatched.remove(at: i); continue }
                if events.contains(where: same) { continue }
            }
            if let i = unmatched.firstIndex(where: { $0.pid == item.pid || ($0.command ?? $0.text) == item.command })
                ?? unmatched.firstIndex(where: { tag != nil && $0.tag == tag }) {
                unmatched.remove(at: i)
            } else {
                jobs.append(item.command)
            }
        }
        return jobs.map(ModelCarry.redact)
    }

    /// 正在跑的一次 Bash：算在哪一列、指令的指紋、什麼時候開始
    struct Job { let row: String, key: String?, at: Date }

    /// 掃到的程序是哪一列開的（owned，用列的 id）。
    /// 確定＝沿父程序往上到跑這次 Bash 的 shell，整段指令一字不差、比這次 Bash 晚開始，而且只有一次 Bash、只有一個 shell 是這段指令。
    /// 不確定的（包括用 & 丟出去、找不到 shell 的）各自一列（rest），✕ 只停它自己；不合成一組，也不拿來抵掉同模型的列：多一列比看不到好
    private func matchScanned(_ id: UUID, jobs: [Job]) -> (rest: [RunningItem], owned: [String: [RunningItem]]) {
        let all = (scanned[id] ?? []).sorted { $0.since < $1.since }
        let byKey = Dictionary(grouping: jobs.filter { $0.key != nil }, by: { $0.key! })
        var shells: [String: Set<Int32>] = [:]
        for p in all { if let s = p.shell { shells[s.key, default: []].insert(s.pid) } }
        var owned: [String: [RunningItem]] = [:], unsure: [RunningItem] = []
        for p in all {
            if let s = p.shell, shells[s.key]?.count == 1, let hits = byKey[s.key], hits.count == 1, s.started > hits[0].at.addingTimeInterval(-2) { owned[hits[0].row, default: []].append(p) } else { unsure.append(p) }
        }
        return (unsure, owned)
    }

    func observe(_ o: [String: Any], conversation id: UUID?, directory: String?) {
        guard let id else { return }
        switch o["type"] as? String {
        case "assistant":
            let blocks = ((o["message"] as? [String: Any])?["content"] as? [[String: Any]]) ?? []
            var list = foreground[id] ?? []
            // 子代理自己開的工具另外記，歸到它那一列（running()）：各列一次數量會多算
            let parent = o["parent_tool_use_id"] as? String
            var steps = agentSteps[id] ?? []
            for b in blocks where b["type"] as? String == "tool_use" {
                guard let tid = b["id"] as? String, !list.contains(where: { $0.id == tid }), !steps.contains(where: { $0.id == tid }) else { continue }
                let input = b["input"] as? [String: Any] ?? [:]
                let name = b["name"] as? String ?? ""
                if let parent {
                    steps.append(AgentStep(id: tid, parent: parent, line: RunningActivityProgress.stepLine(name, input), since: steps.last { $0.parent == parent }?.since ?? Date()))
                    if name == "Task" || name == "Agent" { agentParents[id, default: [:]][tid] = parent }
                }
                func add(_ item: RunningItem) { if parent != nil { steps[steps.count - 1].item = item } else { list.append(item) } }
                switch name {
                case "Bash":
                    let command = (input["command"] as? String) ?? ""
                    let rawDesc = input["description"] as? String
                    let key = (rawDesc?.isEmpty == false ? rawDesc! : command)
                    let isBg = input["run_in_background"] as? Bool == true
                    bashRuns[id, default: [:]][tid] = BashRun(command: command, key: ProcessScan.key(command), at: Date(), job: AgentJob.name(command: command), detached: isBg)
                    if !key.isEmpty {
                        var recs = backgroundTimeouts[id] ?? []
                        if !recs.contains(where: { $0.toolUseID == tid }) {
                            recs.append(BackgroundTimeoutRecord(
                                toolUseID: tid,
                                key: key,
                                command: command,
                                timeout: BackgroundShellProgress.parseOptionalTimeoutSeconds(input["timeout"]),
                                isBackground: isBg
                            ))
                            if recs.count > 100 { recs.removeFirst(recs.count - 100) }
                            backgroundTimeouts[id] = recs
                        }
                    }
                    // 丟到背景跑的會馬上有結果，之後改由背景清單顯示（背景清單只有描述，先記下指令）
                    if isBg {
                        if !command.isEmpty {
                            var m = backgroundCommands[id] ?? [:]
                            if m.count > 100 { m.removeAll() }
                            // 沒寫描述的：背景清單拿指令開頭當描述，先用整段指令當 key，查的時候比開頭（Self.lookupCommand）
                            let descKey = (rawDesc?.isEmpty == false ? rawDesc! : command)
                            Self.recordBackgroundCommand(command, forKey: descKey, in: &m)
                            backgroundCommands[id] = m
                        }
                        continue
                    }
                    add(RunningItem(id: tid, text: command.isEmpty ? L("指令") : command, since: Date(), background: false, kind: "bash", tag: Self.externalModel(in: command), title: rawDesc))
                case "Task", "Agent":
                    let desc = (input["description"] as? String) ?? L("子代理")
                    let tag = Self.subagentModel(input["model"])
                    var m = agentTags[id] ?? [:]
                    if m.count > 100 { m.removeAll() }
                    m[desc] = tag
                    agentTags[id] = m
                    add(RunningItem(id: tid, text: desc, since: Date(), background: false, kind: "agent", tag: tag))
                default: break
                }
            }
            if list != (foreground[id] ?? []) { foreground[id] = list }
            if steps != (agentSteps[id] ?? []) { agentSteps[id] = steps }
        case "user":
            let blocks = ((o["message"] as? [String: Any])?["content"] as? [[String: Any]]) ?? []
            let done = Set(blocks.compactMap { $0["type"] as? String == "tool_result" ? $0["tool_use_id"] as? String : nil })
            if let waiting = approvalTools[id], waiting.values.contains(where: done.contains) { approvalTools[id] = waiting.filter { !done.contains($0.value) } }
            guard !done.isEmpty else { break }
            // 轉到背景的子代理：結果裡有它在背景清單的編號
            let launched = o["tool_use_result"] as? [String: Any]
            var live = Set((background[id] ?? []).compactMap { agentTools[id]?[$0.id] })
            if done.count == 1, launched?["isAsync"] as? Bool == true { linkTask(launched?["agentId"], done.first, in: id); live.formUnion(done) }
            if done.count == 1, let task = launched?["backgroundTaskId"] as? String { linkTask(task, done.first, in: id); fillBackground(id) } else { for t in done where !live.contains(t) { bashRuns[id]?[t] = nil } }
            if var list = foreground[id] {
                list.removeAll { done.contains($0.id) }
                if list != foreground[id] { foreground[id] = list }
            }
            if var steps = agentSteps[id] {
                for i in steps.indices where done.contains(steps[i].id) { steps[i].ended = Date() }
                if steps != agentSteps[id] { agentSteps[id] = steps }
                // 結束的子代理，它底下的步驟也沒了；轉到背景的還在跑
                trimSteps(id) { step in
                    let ended = lineage(step.parent, in: id).first { done.contains($0) || live.contains($0) }
                    return ended.map { !live.contains($0) } ?? false
                }
                expireOrphans(id)
            }
        case "result":
            if foreground[id]?.isEmpty == false { foreground[id] = [] }
            // 被中斷、沒等到結果的 Bash 不留；還在背景的、子代理正在跑的、剛丟背景還沒進清單的留著
            let kept = Set((background[id] ?? []).compactMap { agentTools[id]?[$0.id] } + (agentSteps[id] ?? []).map(\.id))
            bashRuns[id] = bashRuns[id]?.filter { kept.contains($0.key) || $0.value.detached && $0.value.at.timeIntervalSinceNow > -60 }
            trimSteps(id) { agentRow($0.parent, rows: background[id] ?? [], in: id) == nil }      // 背景子代理還在跑，它的留著
            if let directory { refreshGit(directory) }
        case "control_request":
            if let r = o["request"] as? [String: Any], r["subtype"] as? String == "can_use_tool",
               let req = o["request_id"] as? String, let tool = r["tool_use_id"] as? String { approvalTools[id, default: [:]][req] = tool }
        case "control_cancel_request":
            if let req = o["request_id"] as? String { approvalAnswered(req) }
        case "system":
            switch o["subtype"] as? String {
            case "background_tasks_changed":
                let old = Dictionary((background[id] ?? []).map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
                let tasks = (o["tasks"] as? [[String: Any]]) ?? []
                for t in tasks { linkTask(t["task_id"], t["tool_use_id"], in: id) }
                let before = background[id] ?? []
                var timeoutRecords = backgroundTimeouts[id] ?? []
                let hadTimeoutRecords = backgroundTimeouts[id] != nil
                background[id] = tasks.compactMap { t in
                    guard let tid = t["task_id"] as? String, t["ambient"] as? Bool != true else { return nil }
                    let type = t["task_type"] as? String ?? ""
                    let desc = (t["description"] as? String) ?? type
                    // 背景指令：用事件給的指令（有的話），不然用先前記下的「描述 → 指令」；僅真正的指令寫入 RunningItem.command
                    let explicitCommand = (t["command"] as? String) ?? agentTools[id]?[tid].flatMap { bashRuns[id]?[$0]?.command } ?? old[tid]?.command ?? Self.lookupCommand(desc, in: backgroundCommands[id] ?? [:])
                    let command = explicitCommand ?? desc
                    let outputPath = ["output_file", "output_path", "outputFile", "outputPath"]
                        .compactMap { t[$0] as? String }
                        .first { Self.isLocalProgressPath($0, project: directory) }
                    let kind = type == "local_bash" ? "bash" : (type == "local_agent" ? "agent" : type)
                    var timeoutSeconds: TimeInterval? = nil
                    var timeoutIsDefault = false
                    if kind == "bash" {
                        if let given = BackgroundShellProgress.parseOptionalTimeoutSeconds(t["timeout"]) {
                            timeoutSeconds = given
                        } else if let previous = old[tid], let seconds = previous.timeoutSeconds {
                            timeoutSeconds = seconds
                            timeoutIsDefault = previous.timeoutIsDefault
                        } else if let recorded = Self.consumeTimeout(desc, command: command, from: &timeoutRecords) {
                            timeoutSeconds = recorded
                        } else {
                            timeoutSeconds = BackgroundShellProgress.defaultTimeoutSeconds
                            timeoutIsDefault = true
                        }
                    }
                    return RunningItem(id: tid, text: desc, since: old[tid]?.since ?? Date(), background: true,
                                       kind: kind,
                                       tag: type == "local_bash" ? Self.externalModel(in: command) : (type == "local_agent" ? old[tid]?.tag ?? agentTags[id]?[desc] : nil),
                                       progressFilePath: outputPath,
                                       command: kind == "bash" ? explicitCommand : nil,
                                       timeoutSeconds: timeoutSeconds,
                                       timeoutIsDefault: timeoutIsDefault)
                }
                if hadTimeoutRecords { backgroundTimeouts[id] = timeoutRecords }
                for b in before where background[id]?.contains(where: { $0.id == b.id }) != true { if let t = agentTools[id]?[b.id] { bashRuns[id]?[t] = nil } }
                // 從清單上消失的子代理已經結束：沒等到結果的步驟一起收掉
                let now = foreground[id, default: []] + background[id, default: []]
                trimSteps(id) { agentRow($0.parent, rows: before, in: id) != nil && agentRow($0.parent, rows: now, in: id) == nil }
            case "task_started", "task_progress":
                if let task = o["task_id"] as? String, agentTools[id]?[task] == nil { linkTask(task, o["tool_use_id"], in: id) }
            case "vcs_state_changed":
                if let directory { refreshGit(directory) }
            default: break
            }
        default: break
        }
    }

    /// 引事件提供的輸出路徑只接受本機 Claude 設定、專案或暫存目錄。
    private static func isLocalProgressPath(_ raw: String, project: String?) -> Bool {
        ProgressPathPolicy.canonicalAllowedURL(
            URL(fileURLWithPath: raw),
            roots: ProgressPathPolicy.roots(project: project.map { URL(fileURLWithPath: $0, isDirectory: true) })
        ) != nil
    }

    /// claude 結束了：它的指令也都沒了
    func clear(_ id: UUID) {
        if foreground[id]?.isEmpty == false { foreground[id] = [] }
        if background[id]?.isEmpty == false { background[id] = [] }
        if scanned[id]?.isEmpty == false { scanned[id] = [] }
        backgroundCommands[id] = nil
        backgroundTimeouts[id] = nil
        agentTags[id] = nil
        agentSteps[id] = nil; agentParents[id] = nil; agentTools[id] = nil; bashRuns[id] = nil
        if approvalTools[id] != nil { approvalTools[id] = nil }
    }

    /// git status 跑一次（背景），拿分支、跟遠端差幾個、改過幾個檔案
    func refreshGit(_ dir: String) {
        guard !gitLoading.contains(dir) else { return }
        gitLoading.insert(dir)
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let info = Self.readGit(dir)
            DispatchQueue.main.async {
                guard let self else { return }
                self.gitLoading.remove(dir)
                if self.git[dir] == nil || self.git[dir]! != info { self.git.updateValue(info, forKey: dir) }
            }
        }
    }

    static var gitTimeout: TimeInterval = 15
    static func readGit(_ dir: String) -> GitInfo? {
        // 不執行專案設定檔指定的指令（fsmonitor、filter、textconv）；逾時整群砍掉
        let p = GitProcess.makeProcess(["-C", dir] + GitProcess.safeOptions + ["--no-optional-locks", "status", "--porcelain=v2", "--branch"])
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return nil }
        // 卡住（iCloud 未下載的資料夾、斷線的網路磁碟）最多等 15 秒；不然 gitLoading 一直擋著、這個資料夾的分支永遠不更新
        var timedOut = false
        let watchdog = GitProcess.arm(p, after: gitTimeout) { timedOut = true }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        watchdog.cancel()
        if timedOut { return GitInfo(branch: L("git status 逾時")) }
        guard p.terminationStatus == 0, let s = String(data: data, encoding: .utf8), s.contains("# branch.") else { return nil }      // 沒有 branch 標頭＝git 根本沒跑起來
        var g = GitInfo(branch: "")
        for line in s.split(separator: "\n") {
            if line.hasPrefix("# branch.head ") { g.branch = String(line.dropFirst(14)) }
            else if line.hasPrefix("# branch.oid ") && g.branch.isEmpty { g.branch = String(line.dropFirst(13).prefix(7)) }
            else if line.hasPrefix("# branch.upstream ") { g.upstream = true }
            else if line.hasPrefix("# branch.ab ") {
                let parts = line.dropFirst(12).split(separator: " ")
                if parts.count == 2 { g.ahead = Int(parts[0].dropFirst()) ?? 0; g.behind = Int(parts[1].dropFirst()) ?? 0 }
            } else if !line.hasPrefix("#") { g.changed += 1 }
        }
        if g.branch == "(detached)" { g.branch = L("（沒有在分支上）") }
        return g
    }
}

/// 右欄「正在跑」用的單列摘要；不改 SessionActivity 原本各聊天室的清單。
struct RunningActivityEntry: Identifiable {
    let id: String
    let conversationID: UUID
    let chat: String
    let kind: String
    let label: String
    let progressSource: RunningActivityProgress.Source?
    var itemID: String? = nil      // 對應的 RunningItem；主對話那一筆沒有
}

enum RunningActivitySummary {
    static func visibleChatIDs(_ store: Store) -> [UUID] {
        var ids = (store.currentWindow?.root?.leaves ?? []).filter { store.conversation($0) != nil }
        // 分離視窗或重建中的格子可能不在目前的版面樹。只補有回合的額外帳號，不把常駐 CLI 當作忙碌。
        for (id, status) in store.status where status != .idle && !ids.contains(id) {
            if store.conversation(id)?.claudeAccountID != nil { ids.append(id) }
        }
        return ids
    }

    /// 目前右欄原本顯示的各格項目。
    static func ownEntries(store: Store) -> [RunningActivityEntry] {
        visibleChatIDs(store).compactMap { store.conversation($0) }.flatMap { entries(for: $0, store: store) }
    }

    /// 總指揮看所有底下聊天室；區長只看自己直屬區的其他聊天室。
    /// 已在目前視窗由原本的聊天室樹列出的格子不重複加入。
    static func aggregatedEntries(store: Store) -> [RunningActivityEntry] {
        guard store.status.values.contains(where: { $0 != .idle }) || SessionActivity.shared.hasAnyActive else { return [] }
        guard let selected = store.selected else { return [] }
        let members: [Conversation]
        if let session = store.commander(of: selected), session.chief == selected {
            members = store.commanderMembers(session).filter { $0.id != selected }
        } else if let lead = store.areaLeadContext(caller: selected.uuidString) {
            members = store.areaLeadMembers(lead).filter { $0.id != selected }
        } else {
            return []
        }
        let visible = Set(visibleChatIDs(store))
        return members
            .filter { Store.isChat($0) && !$0.isBrowser && !$0.isGadget && $0.draft != true && !store.isArchived($0) && !visible.contains($0.id) }
            .flatMap { entries(for: $0, store: store) }
    }

    static func activeChatCount(_ ids: [UUID], store: Store) -> Int {
        ids.filter { (store.status[$0] ?? .idle) != .idle || !SessionActivity.shared.running($0).isEmpty }.count
    }

    private static func entries(for conversation: Conversation, store: Store) -> [RunningActivityEntry] {
        var out: [RunningActivityEntry] = []
        let status = store.status[conversation.id] ?? .idle
        if status != .idle {
            out.append(RunningActivityEntry(id: "main-\(conversation.id)", conversationID: conversation.id, chat: conversation.title,
                                            kind: "main", label: status == .waiting ? L("等你回覆") : L("工作中"), progressSource: nil))
        }
        out += SessionActivity.shared.running(conversation.id).map { entry(for: $0, conversation: conversation, store: store) }
        return out
    }

    static func entry(for item: RunningItem, conversation: Conversation, store: Store) -> RunningActivityEntry {
        let label = [item.tag, item.text].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
        let projectRoot = URL(fileURLWithPath: store.workingDirectory(for: conversation), isDirectory: true)
        let allowedRoots = ProgressPathPolicy.roots(project: projectRoot)
        let source: RunningActivityProgress.Source?
        // 測試實例沒指定 --claude-home 就不讀紀錄檔，免得碰到正式的 ~/.claude
        if ClaudeEnvironment.testing && ClaudeEnvironment.flag("--claude-home") == nil || conversation.claudeAccountID != nil {
            source = nil
        } else if item.background, item.kind == "agent" {
            let transcript = Store.claudeTranscript(conversation.claudeSession, path: store.workingDirectory(for: conversation))
            let dir = transcript.deletingPathExtension().appendingPathComponent("subagents", isDirectory: true)
            source = .agent(directory: dir, taskID: item.id, description: item.text, since: item.since, allowedRoots: allowedRoots)
        } else if item.background, item.kind == "bash" {
            let safeID = item.id.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") } ? item.id : ""
            var candidates: [URL] = []
            if let path = item.progressFilePath { candidates.append(URL(fileURLWithPath: path)) }
            if !safeID.isEmpty {
                let transcript = Store.claudeTranscript(conversation.claudeSession, path: store.workingDirectory(for: conversation))
                let projectSlug = transcript.deletingLastPathComponent().lastPathComponent
                let tempTasks = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
                    .appendingPathComponent("claude-\(getuid())", isDirectory: true)
                    .appendingPathComponent(projectSlug, isDirectory: true)
                    .appendingPathComponent(conversation.claudeSession.uuidString.lowercased(), isDirectory: true)
                    .appendingPathComponent("tasks", isDirectory: true)
                candidates.append(tempTasks.appendingPathComponent(safeID + ".output"))
            }
            source = candidates.isEmpty ? nil : .outputs(candidates, allowedRoots: allowedRoots)
        } else {
            source = nil
        }
        return RunningActivityEntry(id: "\(conversation.id)-\(item.id)", conversationID: conversation.id, chat: conversation.title,
                                    kind: item.kind, label: label, progressSource: source, itemID: item.id)
    }
}

/// 「正在跑」每一列的字（純邏輯）
struct RunningRowText: Equatable {
    var name: String
    var state: String? = nil        // 看得出來才寫：等你核准、排隊等編譯、執行中
    var needsYou = false
    var detail: String? = nil       // 正在做什麼
    var detailHelp: String? = nil   // 滑鼠停留看全文

    static func isExternal(_ it: RunningItem) -> Bool { it.tag != nil || it.job != nil || !it.inner.isEmpty || it.pid != nil }

    /// 說明文字；沒寫就是 nil（背景清單的 text 是說明，沒寫說明時是指令開頭）
    private static func title(_ it: RunningItem) -> String? {
        if it.kind == "agent" { return it.text }
        if let t = it.title, !t.isEmpty { return t }
        guard let command = it.command else { return nil }
        // 每秒重畫都會來：只比到說明的長度，不整理整段指令
        func letters(_ t: String) -> some Sequence<Unicode.Scalar> { t.unicodeScalars.lazy.filter { !$0.properties.isWhitespace && $0 != "…" } }
        return letters(command).starts(with: letters(it.text)) ? nil : it.text
    }

    /// 這一列的名稱：遮掉金鑰、截短。交給外部模型又沒寫說明的，只寫工具（agy、Codex），不寫指令（裡面有派工內容）；模型寫在第二行的標籤
    static func name(_ it: RunningItem) -> String {
        if let t = title(it) { return RunningActivityProgress.brief(t) }
        guard isExternal(it) else { return RunningActivityProgress.brief(RunningActivityProgress.gist(it.command ?? it.text)) }
        // Gemini 開頭的整個寫：「Gemini 桌面版」不能只剩「Gemini」
        let tools = (it.tag != nil || it.inner.isEmpty ? [it] : it.inner).map(SessionActivity.programName).map { $0.hasPrefix("Gemini") ? $0 : String($0.prefix { $0 != " " }) }
        return Set(tools).sorted().joined(separator: "、")
    }

    static func make(_ it: RunningItem, progress: RunningActivityProgress.Snapshot?, approvals: Set<String>) -> RunningRowText {
        let line = progress.flatMap { $0.line.isEmpty ? nil : $0.line }
        var row: RunningRowText
        if it.kind == "agent" {
            let step = line ?? it.doing
            row = RunningRowText(name: name(it), detail: step)
            if let waiting = (progress?.openTools ?? [:]).merging(it.openSteps, uniquingKeysWith: { $1 }).first(where: { approvals.contains($0.key) }) { row.state = L("等你核准"); row.needsYou = true; row.detail = waiting.value }
            else if progress?.queuedForBuild == true { row.state = L("排隊等編譯") }
            else if step == nil { row.state = L("執行中") }
        } else {
            // 指令：有說明就用說明當名稱、指令放第二行；沒有說明就直接用指令當名稱
            let command = it.command ?? it.text, titled = title(it) != nil
            // 交給外部模型的：指令裡是一長串派工內容，只寫在做什麼；看不出來就只留模型
            let gist = isExternal(it) ? nil : RunningActivityProgress.brief(RunningActivityProgress.gist(command))
            row = RunningRowText(name: name(it), detail: isExternal(it) ? it.job ?? line : line ?? (titled ? gist : nil))
            if gist != nil, line == nil, titled { row.detailHelp = RunningActivityProgress.brief(command) }
            if !it.background, approvals.contains(it.id) { row.state = L("等你核准"); row.needsYou = true }
        }
        if let p = progress, p.stale {
            row.detail = [L("\(p.staleMinutes ?? 5) 分鐘沒新動靜"), row.detail].compactMap { $0 }.joined(separator: " · ")
        }
        return row
    }

    /// 模型跟這格主對話相同就不寫。工具也要相同：主對話是 Claude Code 的 Sonnet、agy 也跑 Sonnet，還是要看得到「A」
    static func modelTag(_ tag: String?, parent: String) -> String? {
        guard let tag, !tag.isEmpty else { return nil }
        let mine = ModelBadge.info(tag), main = ModelBadge.info(parent)
        // 聊天室的 Gemini 都是經 agy 跑的，名字裡沒寫（popoverMark 同樣的道理）；字面一樣但不是 agy 跑的（gemfree）照樣要寫
        let sameTool = mine.tab == main.tab?.popoverMark, sameText = mine.text.lowercased() == main.text.lowercased()
        return sameTool && sameText && (!mine.text.isEmpty || tag.lowercased() == parent.lowercased()) ? nil : tag
    }
}

/// 用量欄位裡，上下文下面那幾行
struct ActivityBlock: View {
    struct BackgroundShellLayoutMetric: Equatable {
        var id: String
        var name: String = ""
        var rowFrame: CGRect?
        var haloFrame: CGRect?
        var barTrackFrame: CGRect?
        var barFillFrame: CGRect?
        var ratio: Double?
        var isWarning: Bool?
        var label: String?
        var hasHalo: Bool?
        var elapsedSeconds: TimeInterval?
        var timeoutSeconds: TimeInterval?

        mutating func merge(_ other: BackgroundShellLayoutMetric) {
            if !other.name.isEmpty { name = other.name }
            if let v = other.rowFrame { rowFrame = v }
            if let v = other.haloFrame { haloFrame = v }
            if let v = other.barTrackFrame { barTrackFrame = v }
            if let v = other.barFillFrame { barFillFrame = v }
            if let v = other.ratio { ratio = v }
            if let v = other.isWarning { isWarning = v }
            if let v = other.label { label = v }
            if let v = other.hasHalo { hasHalo = v }
            if let v = other.elapsedSeconds { elapsedSeconds = v }
            if let v = other.timeoutSeconds { timeoutSeconds = v }
        }
    }

    struct ActivityProbePreferenceKey: PreferenceKey {
        static var defaultValue: [String: BackgroundShellLayoutMetric] = [:]
        static func reduce(value: inout [String: BackgroundShellLayoutMetric], nextValue: () -> [String: BackgroundShellLayoutMetric]) {
            for (k, v) in nextValue() {
                if var existing = value[k] {
                    existing.merge(v)
                    value[k] = existing
                } else {
                    value[k] = v
                }
            }
        }
    }

    /// 僅測試探針（--render-activity-pair 或單測）開啟，正式環境為 false、不掛額外 GeometryReader。
    static var probeEnabled = false
    static let probeCoordinateSpace = "activity-block-probe"

    @Environment(\.uiScale) private var s
    @ObservedObject var store: Store
    @ObservedObject var activity: SessionActivity
    @ObservedObject var progress: RunningActivityProgressModel
    @ObservedObject var petProgress: PetProgressMirror
    private let precomputedGroups: [ChatGroup]?
    private let precomputedPartition: PetProgressPartition?
    private let showsLongTasks: Bool
    /// 多久重查一次 git 分支、App 在前景才查（測試換成短週期、不看前景）
    static var gitRefreshInterval: TimeInterval = 15
    static var isAppActive: () -> Bool = { NSApp.isActive }
    // 要放 @State：父 View 每 5 秒重畫就重新建立這個 struct，一般屬性的計時器會跟著換新、從 0 重數，永遠數不到
    @State private var tick = Timer.publish(every: gitRefreshInterval, on: .main, in: .common).autoconnect()

    init(
        store: Store,
        activity: SessionActivity = .shared,
        progress: RunningActivityProgressModel = RunningActivityProgressModel(),
        groups: [ChatGroup]? = nil,
        petProgress: PetProgressMirror = .shared,
        partition: PetProgressPartition? = nil,
        showsLongTasks: Bool = false
    ) {
        self.store = store
        self.activity = activity
        self.progress = progress
        self.precomputedGroups = groups
        self.petProgress = petProgress
        self.precomputedPartition = partition
        self.showsLongTasks = showsLongTasks
    }

    /// 依 `showsLongTasks` 決定是否啟用 `pet-progress watch` 隱藏規則：
    /// 用量欄（`showsLongTasks == false`）無長任務區可替代，不隱藏 `pet-progress watch` 列；僅右欄（`showsLongTasks == true`）啟用隱藏。
    /// （註：`SessionActivity` 的背景指令歧義防呆屬共用查詢規則，用量欄與右欄皆適用。）
    static func displayRunningItems(_ items: [RunningItem], showsLongTasks: Bool) -> [RunningItem] {
        PetProgressStateMachine.visibleRunningItems(items, hideWatch: showsLongTasks)
    }

    static func displayAggregatedEntries(
        _ entries: [RunningActivityEntry],
        showsLongTasks: Bool,
        runningItemsForConversation: (UUID) -> [RunningItem]
    ) -> [RunningActivityEntry] {
        PetProgressStateMachine.visibleAggregatedEntries(
            entries,
            hideWatch: showsLongTasks,
            runningItemsForConversation: runningItemsForConversation
        )
    }

    /// 總指揮看底下的：同一個聊天室合成一格
    struct ChatGroup: Identifiable, Equatable { let id: UUID; var items: [String] = [] }

    /// 只走訪一次；聊天室照第一次出現的順序。右欄標題的數字和下面的列表共用同一份結果
    static func groupAggregated<S: Sequence>(_ entries: S) -> [ChatGroup] where S.Element == RunningActivityEntry {
        var groups: [ChatGroup] = [], at: [UUID: Int] = [:]
        for entry in entries {
            let i = at[entry.conversationID] ?? groups.count
            if i == groups.count { at[entry.conversationID] = i; groups.append(ChatGroup(id: entry.conversationID)) }
            if let item = entry.itemID { groups[i].items.append(item) }
        }
        return groups
    }

    /// 項目最多列 12 個，其餘只寫數量
    static func capped(_ groups: [ChatGroup], limit: Int = 12) -> (shown: [ChatGroup], hidden: Int) {
        var shown: [ChatGroup] = [], used = 0, hidden = 0
        for group in groups {
            let room = limit - used
            guard room > 0 else { hidden += max(1, group.items.count); continue }
            shown.append(ChatGroup(id: group.id, items: Array(group.items.prefix(room))))
            hidden += max(0, group.items.count - room)
            used += max(1, min(group.items.count, room))
        }
        return (shown, hidden)
    }

    static func liveChatIDs(
        visibleChatIDs: [UUID],
        showsLongTasks: Bool,
        isIdle: (UUID) -> Bool,
        runningItems: (UUID) -> [RunningItem],
        attachedLongTasks: (UUID) -> [PetProgressTask] = { _ in [] }
    ) -> [UUID] {
        visibleChatIDs.filter { id in
            !isIdle(id)
                || !displayRunningItems(runningItems(id), showsLongTasks: showsLongTasks).isEmpty
                || (showsLongTasks && !attachedLongTasks(id).isEmpty)
        }
    }

    private var resolvedPartition: PetProgressPartition {
        guard showsLongTasks else { return .empty }
        return precomputedPartition ?? PetProgressStateMachine.partition(
            tasks: petProgress.tasks,
            store: store,
            activity: activity
        )
    }

    @ViewBuilder var body: some View {
        if showsLongTasks {
            let partition = resolvedPartition
            VStack(alignment: .leading, spacing: 6) {
                selectedContent(partition: partition)
                // 長任務區僅在右欄顯示，獨立於是否已選聊天室與既有 git refresh 週期
                PetProgressSectionView(
                    mirror: petProgress,
                    sectionItems: partition.sectionItems,
                    topPadding: store.selected.flatMap(store.conversation) == nil ? 6 : 0
                )
            }
        } else {
            selectedContent(partition: .empty)
        }
    }

    @ViewBuilder private func selectedContent(partition: PetProgressPartition) -> some View {
        if let id = store.selected, let c = store.conversation(id) {
            let dir = store.workingDirectory(for: c)
            VStack(alignment: .leading, spacing: 6) {
                // 資料夾改放在每一格最下面的路徑列（PathBar），這裡不再列
                if let g = activity.git[dir] ?? nil {
                    row(L("分支")) {
                        HStack(spacing: 6) {
                            Text(g.branch).fontWeight(.semibold).lineLimit(1).truncationMode(.middle)
                            if g.ahead > 0 { Text("↑\(g.ahead)").foregroundStyle(.secondary).help(L("有 \(g.ahead) 個 commit 還沒推上去")) }
                            if g.behind > 0 { Text("↓\(g.behind)").foregroundStyle(.secondary).help(L("遠端多了 \(g.behind) 個 commit")) }
                        }
                    }
                    if g.changed > 0 {
                        Text(L("\(g.changed) 個檔案改過還沒 commit")).font(InterfaceFont.swiftUIFont(size: 11 * s)).foregroundStyle(.tertiary)
                    }
                }
                // 列這個分頁每一格在跑的，像終端機那樣用樹狀：main（主對話）、shell、agent
                let ids = RunningActivitySummary.visibleChatIDs(store)
                let live = Self.liveChatIDs(
                    visibleChatIDs: ids,
                    showsLongTasks: showsLongTasks,
                    isIdle: { (store.status[$0] ?? .idle) == .idle },
                    runningItems: { activity.running($0) },
                    attachedLongTasks: { partition.attachedTasks(for: $0) }
                )
                // 在 TimelineView 外面算：資料有更新才重算（進度約 5 秒一次），不跟著每秒的時鐘跑
                let others = Self.capped(precomputedGroups ?? Self.groupAggregated(
                    Self.displayAggregatedEntries(RunningActivitySummary.aggregatedEntries(store: store), showsLongTasks: showsLongTasks) { activity.running($0) }))
                if !live.isEmpty || !others.shown.isEmpty {
                    // 右欄上面已經有「正在跑（總數）」，不再寫一次；用量欄沒有那個標題
                    if !showsLongTasks { Text(L("正在跑")).font(InterfaceFont.swiftUIFont(size: 12 * s)).padding(.top, 4) }
                    TimelineView(.periodic(from: .now, by: 1)) { ctx in
                        let nowMono = petProgress.monotonicSeconds(forTimelineDate: ctx.date)
                        VStack(alignment: .leading, spacing: 6) {
                            ForEach(live, id: \.self) { chatID in
                                tree(
                                    chatID,
                                    now: ctx.date,
                                    attachedTasks: showsLongTasks ? partition.attachedTasks(for: chatID) : [],
                                    nowMono: nowMono
                                )
                            }
                            ForEach(others.shown) { g in
                                tree(g.id, now: ctx.date, nowMono: nowMono, only: Set(g.items))
                            }
                            if others.hidden > 0 { Text(L("還有 \(others.hidden) 項")).font(small).foregroundStyle(.tertiary) }
                        }
                        .font(InterfaceFont.swiftUIFont(size: 10.5 * s))   // 整塊縮 1 點
                    }
                }
            }
            .font(InterfaceFont.swiftUIFont(size: 12 * s))
            .padding(.top, 6)
            .onAppear { paneDirs.forEach(activity.refreshGit) }
            .onChange(of: id) { _, _ in activity.refreshGit(dir) }
            .onChange(of: paneDirs) { _, new in new.forEach(activity.refreshGit) }
            .onReceive(tick) { _ in if Self.isAppActive() { paneDirs.forEach(activity.refreshGit) } }
        }
    }

    /// 這個分頁每一格的資料夾（每格的分支都要查）
    private var paneDirs: [String] {
        let ids = store.currentWindow?.root?.leaves ?? []
        var seen = Set<String>()
        return ids.compactMap { store.conversation($0).map { store.workingDirectory(for: $0) } }.filter { seen.insert($0).inserted }
    }

    /// 一格：一列標題（名字靠左、模型靠右），底下每個工作最多兩行：
    /// 第一行名稱，時間靠右、不會被切；第二行淺色小字寫正在做什麼。模型跟這格相同就不寫。
    /// only：別的聊天室（總指揮看底下的）只列這幾項，不給停止鈕
    @ViewBuilder private func tree(_ id: UUID, now: Date, attachedTasks: [PetProgressTask] = [], nowMono: TimeInterval, only: Set<String>? = nil) -> some View {
        let c = store.conversation(id)
        let st = store.status[id] ?? .idle
        let approvals = activity.approvals(id)
        let model = activity.modelNames[id] ?? ""
        let items = Self.displayRunningItems(activity.running(id), showsLongTasks: showsLongTasks).filter { only?.contains($0.id) ?? true }
        let rowCount = items.count + attachedTasks.count
        // 哪一列在等核准看得出來就標在那一列，標題不重複寫
        let markedInRow = !approvals.isEmpty && items.contains { rowText($0, in: c, approvals: approvals).needsYou }
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6 * s) {
                Text(c?.title ?? "").fontWeight(.semibold).lineLimit(1).truncationMode(.tail)
                if !markedInRow, st == .waiting || !approvals.isEmpty {
                    Text(approvals.isEmpty ? L("等你回覆") : L("等你核准")).font(small).foregroundStyle(.orange).fixedSize()
                } else if st == .working {
                    Text([L("工作中"), store.busySince[id].map { Self.elapsed(now.timeIntervalSince($0)) }].compactMap { $0 }.joined(separator: " "))
                        .font(small).monospacedDigit().foregroundStyle(.secondary).fixedSize()
                }
                Spacer(minLength: 0)
                if let dir = c.map({ store.workingDirectory(for: $0) }), let g = activity.git[dir] ?? nil {
                    // 放得下才寫分支
                    ViewThatFits(in: .horizontal) {
                        Text("⎇ " + g.branch).font(small).foregroundStyle(.secondary).lineLimit(1).fixedSize()
                        Color.clear.frame(width: 0, height: 0)
                    }
                    .layoutPriority(-1)
                }
                if !model.isEmpty { Text(model).font(small).foregroundStyle(.secondary).lineLimit(1).fixedSize() }
            }
            .contentShape(Rectangle()).onTapGesture { store.show(id) }
            .padding(.bottom, 1)
            ForEach(Array(items.enumerated()), id: \.element.id) { i, item in
                itemRow(item, in: id, conversation: c, model: model, approvals: approvals, now: now, stoppable: only == nil)
                    .modifier(TreeBranch(last: i == rowCount - 1, lineHeight: lineHeight, scale: s))
            }
            ForEach(Array(attachedTasks.enumerated()), id: \.element.id) { idx, task in
                let snap = PetProgressStateMachine.displaySnapshot(for: task, nowMono: nowMono)
                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 4) {
                        if snap.isDone { Image(systemName: "checkmark.circle.fill").font(.system(size: 10 * s)).foregroundStyle(.green) }
                        Text(snap.label).foregroundStyle(nameColor).lineLimit(1).truncationMode(.tail).help(snap.label)
                        Spacer(minLength: 4)
                        Text(snap.statusText).font(small).monospacedDigit()
                            .foregroundStyle(snap.isOverdue ? AnyShapeStyle(Color.orange) : AnyShapeStyle(.secondary)).lineLimit(1).fixedSize()
                    }
                    .frame(height: lineHeight)
                    if let ratio = snap.ratio { PetProgressBarView(ratio: ratio, isOverdue: snap.isOverdue, scale: s) }
                }
                .modifier(TreeBranch(last: items.count + idx == rowCount - 1, lineHeight: lineHeight, scale: s))
                .contentShape(Rectangle())
                .onTapGesture { store.show(id) }
                .accessibilityIdentifier("petProgressAttachedRow-\(id.uuidString)-\(snap.id)")
            }
        }
    }

    private var small: Font { InterfaceFont.swiftUIFont(size: 9.5 * s) }
    private var nameColor: Color { Color.primary.opacity(0.85) }
    private var lineHeight: CGFloat { max(14, ceil(12.5 * s)) }

    /// 樹狀線：細線畫在左邊，接到第一行的中間；文字的第二行跟名稱對齊
    private struct TreeBranch: ViewModifier {
        let last: Bool, lineHeight: CGFloat, scale: CGFloat
        func body(content: Content) -> some View {
            content.padding(.leading, 13 * scale).padding(.bottom, 2)
                .background(alignment: .topLeading) {
                    GeometryReader { g in
                        Path { p in
                            let x = 3.5 * scale, mid = lineHeight / 2
                            p.move(to: CGPoint(x: x, y: 0)); p.addLine(to: CGPoint(x: x, y: last ? mid : g.size.height))
                            p.move(to: CGPoint(x: x, y: mid)); p.addLine(to: CGPoint(x: 10 * scale, y: mid))
                        }
                        .stroke(Color.primary.opacity(0.25), lineWidth: 0.75)
                    }
                    .allowsHitTesting(false)
                }
        }
    }

    private func rowText(_ it: RunningItem, in c: Conversation?, approvals: Set<String>) -> RunningRowText {
        RunningRowText.make(it, progress: c.flatMap { progress.snapshot(for: RunningActivitySummary.entry(for: it, conversation: $0, store: store)) }, approvals: approvals)
    }

    @ViewBuilder private func itemRow(_ it: RunningItem, in id: UUID, conversation c: Conversation?, model: String, approvals: Set<String>, now: Date, stoppable: Bool) -> some View {
        let elapsed = now.timeIntervalSince(it.since)
        let text = rowText(it, in: c, approvals: approvals)
        let bar = BackgroundShellProgress.showsBar(for: it) ? BackgroundShellProgress.snapshot(elapsed: elapsed, timeout: it.timeoutSeconds) : nil
        let showHalo = BackgroundShellProgress.shouldShowHalo(item: it, stopping: activity.stopping) && !activity.isStopping(it)
        let tag = RunningRowText.modelTag(it.tag, parent: model)
        HStack(alignment: .top, spacing: 4) {
            // 點一下＝跳到跑它的那一格。只套在文字區，✕ 不是它的子視圖，點 ✕ 不會同時跳格
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 4) {
                    Text(text.name).foregroundStyle(nameColor).lineLimit(1).truncationMode(.tail).help(text.name)
                    if showHalo {
                        PulseHalo(color: .green, size: 12 * s)
                            .accessibilityIdentifier("bgShellHalo-\(it.id)")
                            .background(probeFrame(id: it.id) { BackgroundShellLayoutMetric(id: it.id, haloFrame: $0) })
                    }
                    Spacer(minLength: 2)
                    if let bar {
                        BackgroundShellProgressBarView(ratio: bar.ratio, isWarning: bar.isWarning, label: "", scale: s, itemID: it.id, probeEnabled: Self.probeEnabled)
                            .frame(width: 36 * s).help(bar.label)
                    }
                    Text(Self.elapsed(elapsed)).font(small).monospacedDigit().lineLimit(1).fixedSize()
                        .foregroundStyle(bar?.isWarning == true ? AnyShapeStyle(Color.orange) : AnyShapeStyle(.secondary))
                        .help(bar?.label ?? "")
                }
                .frame(height: lineHeight)
                .background(probeFrame(id: it.id) { rect in
                    BackgroundShellLayoutMetric(id: it.id, name: text.name, rowFrame: rect, ratio: bar?.ratio, isWarning: bar?.isWarning, label: bar?.label,
                                                hasHalo: showHalo, elapsedSeconds: bar?.elapsedSeconds, timeoutSeconds: bar?.timeoutSeconds)
                })
                if text.state != nil || text.detail != nil || tag != nil {
                    HStack(spacing: 4) {
                        if let tag { ModelBadgeView(tag: tag, scale: s, colored: true).layoutPriority(1) }
                        if let state = text.state { Text(state).foregroundStyle(text.needsYou ? AnyShapeStyle(Color.orange) : AnyShapeStyle(nameColor)).lineLimit(1).fixedSize() }
                        if let d = text.detail { Text(d).lineLimit(1).truncationMode(.tail).help(text.detailHelp ?? d) }
                        Spacer(minLength: 0)
                    }
                    .font(small).foregroundStyle(.secondary)
                }
            }
            .contentShape(Rectangle()).onTapGesture { store.show(id) }
            if stoppable, activity.canStop(it), !activity.isStopping(it) {
                Button { confirmStop(it, conversation: id) } label: { Image(systemName: "xmark.circle").font(.system(size: 11 * s)) }
                    .buttonStyle(.plain).foregroundStyle(.tertiary).help(SessionActivity.stopNotice(it).title).frame(height: lineHeight)
            }
        }
        .opacity(activity.isStopping(it) ? 0.35 : 1)
    }

    /// 停之前先問；會停掉的全部寫出來（SessionActivity.stopNotice）
    private func confirmStop(_ it: RunningItem, conversation id: UUID) {
        let confirmed = activity.confirmStop(it, conversation: id) { notice in
            let a = NSAlert()
            a.messageText = notice.title
            a.informativeText = notice.body
            a.addButton(withTitle: L("停止"))
            a.addButton(withTitle: L("取消"))
            return a.runModal() == .alertFirstButtonReturn
        }
        if let confirmed { activity.stop(confirmed, conversation: id) }
    }

    private func row<V: View>(_ label: String, @ViewBuilder _ v: () -> V) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(label)
            Spacer(minLength: 8)
            v()
        }
    }

    /// 終端機的寫法：12s、1m 57s、1h 2m
    static func elapsed(_ t: TimeInterval) -> String {
        let s = max(0, Int(t))
        if s < 60 { return "\(s)s" }
        if s < 3600 { return "\(s / 60)m \(s % 60)s" }
        return "\(s / 3600)h \(s % 3600 / 60)m"
    }

    @ViewBuilder private func probeFrame(id: String, make: @escaping (CGRect) -> BackgroundShellLayoutMetric) -> some View {
        if Self.probeEnabled {
            GeometryReader { g in
                Color.clear.preference(
                    key: ActivityProbePreferenceKey.self,
                    value: [id: make(g.frame(in: .named(Self.probeCoordinateSpace)))]
                )
            }
        }
    }
}

/// 背景 shell 行內時間進度條（固定在既有 14pt 行高內，不撐高列高）：進度條＋「已跑 X 分／上限 Y 分」。
struct BackgroundShellProgressBarView: View {
    let ratio: Double
    let isWarning: Bool
    let label: String
    var scale: CGFloat = 1
    var itemID: String = ""
    var probeEnabled: Bool = false

    private var fillColor: Color { isWarning ? .orange : .green }
    private var trackColor: Color { Color.primary.opacity(0.16) }

    var body: some View {
        let clamped = min(1.0, max(0.0, ratio.isFinite ? ratio : 0))
        let barHeight = max(4, 4.5 * scale)
        let rowHeight = max(14, ceil(12 * scale))
        HStack(alignment: .center, spacing: 4 * scale) {
            GeometryReader { g in
                let w = max(0, g.size.width)
                let fillW = w * CGFloat(clamped)
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(trackColor)
                        .frame(width: w, height: barHeight)
                        .accessibilityIdentifier("bgShellProgressTrack-\(itemID)")
                        .background(probeBox(isFill: false))
                    Capsule()
                        .fill(fillColor)
                        .frame(width: fillW, height: barHeight)
                        .opacity(fillW > 0 ? 1 : 0)
                        .accessibilityIdentifier("bgShellProgressFill-\(itemID)")
                        .background(probeBox(isFill: true))
                }
                .frame(width: w, height: barHeight, alignment: .leading)
                .frame(maxHeight: .infinity, alignment: .center)
            }
            .frame(minWidth: 28 * scale, maxWidth: .infinity)
            .frame(height: rowHeight)
            if !label.isEmpty {
                Text(label)
                    .font(InterfaceFont.swiftUIFont(size: 9 * scale))
                    .monospacedDigit()
                    .foregroundStyle(isWarning ? AnyShapeStyle(Color.orange) : AnyShapeStyle(.tertiary))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .layoutPriority(1)
                    .accessibilityIdentifier("bgShellProgressLabel-\(itemID)")
            }
        }
        .frame(height: rowHeight)
    }

    @ViewBuilder private func probeBox(isFill: Bool) -> some View {
        if probeEnabled {
            GeometryReader { g in
                let rect = g.frame(in: .named(ActivityBlock.probeCoordinateSpace))
                Color.clear.preference(
                    key: ActivityBlock.ActivityProbePreferenceKey.self,
                    value: [itemID: isFill
                        ? ActivityBlock.BackgroundShellLayoutMetric(id: itemID, barFillFrame: rect)
                        : ActivityBlock.BackgroundShellLayoutMetric(id: itemID, barTrackFrame: rect)]
                )
            }
        }
    }
}


/// 「正在跑」的模型標籤：廠商圖示（跟上下文欄、用量欄同一套 ModelTab 圖示）＋簡稱，文字裡不寫廠商名字
/// Gemini 4 Carbon → Carbon、Gemini 4 Hydrogen・high → Hydrogen・high、Gemini 4 Neon・xhigh → Neon・xhigh、舊的 Gemini 3.8 Flash・high仍保留名稱、
/// Codex gpt-6-luna → Luna 6、Claude Opus 5.5 → Claude 圖示＋Opus 5.5、
/// 前面有 agy 的（agy Gemini 4 Neon・high、agy Claude Opus 5.5）→ agy 的「A」＋Neon・high、Opus 5.5：圖示代表工具，文字才寫模型、
/// DeepSeek deepseek-flash → Flash、Qwen qwen4-max → Qwen4 Max、
/// Copilot／DeepSeek／Qwen／Groq／Gemini（無型號）→ 只有圖示。認不出來的照原字串，沒有圖示
enum ModelBadge {
    static func info(_ tag: String) -> (tab: ModelTab?, text: String) {
        let t = tag.trimmingCharacters(in: .whitespaces)
        let lower = t.lowercased()
        func rest(_ p: String) -> String { String(t.dropFirst(p.count)).trimmingCharacters(in: .whitespaces) }
        if lower.hasPrefix("codex") { let r = rest("codex"); return (.chatgpt, r.isEmpty ? "" : gptShort(r)) }
        if lower.hasPrefix("copilot") { return (.copilot, rest("copilot")) }
        if t == L("本機") { return (.local, t) }
        if lower == "gemfree" { return (.gemini, "") }
        if lower.hasPrefix("gemini") {
            // 只有一個整數版本號又接著名字（4 Carbon）：版本號省略；3.8 Flash 這種小數版本保留
            let r = rest("gemini").trimmingCharacters(in: CharacterSet(charactersIn: "- "))
            return (.gemini, r.replacingOccurrences(of: #"^\d+[\s-]+(?=\D)"#, with: "", options: .regularExpression))
        }
        if lower.hasPrefix("claude") { return (.claude, rest("claude")) }
        if ["opus", "sonnet", "haiku", "fable"].contains(where: { lower.hasPrefix($0) }) { return (.claude, t) }
        if lower.hasPrefix("gpt") { return (.chatgpt, gptShort(t)) }
        if lower == "agy" || lower == "agyp" { return (.agy, "agy") }
        if lower.hasPrefix("agy ") {
            let model = rest("agy"), short = info(model).text
            return (.agy, short.isEmpty ? model : short)      // 只寫品牌的（agy --model gemini）就照原字
        }
        if ["dspublic", "dsfree", "dsh-safe"].contains(lower) { return (.deepseek, "") }
        if lower.hasPrefix("deepseek") {
            let r = rest("deepseek").trimmingCharacters(in: CharacterSet(charactersIn: "- "))
            return (.deepseek, r.isEmpty ? "" : deepseekShort(r))
        }
        if lower == "qwenapi" || lower == "qwen" { return (.qwen, "") }
        if lower.hasPrefix("qwen ") {
            let r = rest("qwen")
            return (.qwen, r.isEmpty ? "" : qwenShort(r))
        }
        if lower.hasPrefix("qwen") { return (.qwen, qwenShort(t)) }
        if ["museapi", "muse2api", "muse"].contains(lower) { return (.muse, "") }
        // Muse 的模型名（muse-spark／muse-image／muse-video）或帶模型的標籤（Muse muse-image）
        if lower.hasPrefix("muse-") || lower.hasPrefix("muse ") { return (.muse, museShort(t)) }
        if lower == "groqfree" || lower == "groq" { return (.groq, "") }
        if lower.hasPrefix("groq ") {
            let r = rest("groq")
            return (.groq, r.isEmpty ? "" : groqShort(r))
        }
        return (nil, t)
    }
    /// 畫面上的樣子：沒裝 Antigravity.app 時只有通用的符號，補上文字才知道是 agy
    static func shown(_ tag: String, hasAgyIcon: Bool) -> (tab: ModelTab?, text: String) {
        let i = info(tag)
        return i.tab == .agy && !hasAgyIcon && i.text != "agy" ? (i.tab, "agy " + i.text) : i
    }
    /// gpt-6-luna／GPT-6 Luna → Luna 6：名字在前、版本號在後
    private static func gptShort(_ raw: String) -> String {
        var t = raw.lowercased()
        if t.hasPrefix("gpt") { t = String(t.dropFirst(3)) }
        let tokens = t.split(whereSeparator: { "- ".contains($0) }).map(String.init)
        guard !tokens.isEmpty else { return raw }
        let words = tokens.filter { $0.contains { $0.isLetter } }.map { $0.prefix(1).uppercased() + $0.dropFirst() }
        let nums = tokens.filter { !$0.contains { $0.isLetter } }
        return (words + nums).joined(separator: " ")
    }
    /// deepseek-flash → Flash、deepseek-reasoner → Reasoner、deepseek-4-flash → Flash 4（風格同 gptShort）
    private static func deepseekShort(_ raw: String) -> String {
        var t = raw.lowercased()
        if t.hasPrefix("deepseek") { t = String(t.dropFirst("deepseek".count)) }
        let tokens = t.split(whereSeparator: { "- ".contains($0) }).map(String.init)
        guard !tokens.isEmpty else { return raw }
        let words = tokens.filter { $0.contains { $0.isLetter } }.map { $0.prefix(1).uppercased() + $0.dropFirst() }
        let nums = tokens.filter { !$0.contains { $0.isLetter } }
        return (words + nums).joined(separator: " ")
    }
    /// qwen4-max → Qwen4 Max、qwen3.5-plus → Qwen3.5 Plus、qwen-max → Max
    private static func qwenShort(_ raw: String) -> String {
        var s = raw
        if let slash = s.lastIndex(of: "/") { s = String(s[s.index(after: slash)...]) }
        let lower = s.lowercased()
        if lower.hasPrefix("qwen-") || lower.hasPrefix("qwen ") { s = String(s.dropFirst(5)) }
        let tokens = s.split(whereSeparator: { "- ".contains($0) }).map(String.init)
        guard !tokens.isEmpty else { return raw }
        return tokens.map { tok in
            tok.contains(where: \.isLetter) ? tok.prefix(1).uppercased() + tok.dropFirst() : tok
        }.joined(separator: " ")
    }
    /// muse-spark → Spark、Muse muse-image → Image、muse-video → Video
    static func museShort(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespaces)
        if s.lowercased().hasPrefix("muse ") { s = String(s.dropFirst(5)).trimmingCharacters(in: .whitespaces) }
        if s.lowercased().hasPrefix("muse-") { s = String(s.dropFirst(5)) }
        let tokens = s.split(whereSeparator: { "- ".contains($0) }).map(String.init)
        return tokens.map { $0.contains(where: \.isLetter) ? $0.prefix(1).uppercased() + $0.dropFirst().lowercased() : $0 }.joined(separator: " ")
    }

    /// llama-3.3-70b → Llama 3.3 70b、openai/gpt-oss-20b → Gpt Oss 20b
    private static func groqShort(_ raw: String) -> String {
        var s = raw
        if let slash = s.lastIndex(of: "/") { s = String(s[s.index(after: slash)...]) }
        let tokens = s.split(whereSeparator: { "- ".contains($0) }).map(String.init)
        guard !tokens.isEmpty else { return raw }
        return tokens.map { tok in
            tok.contains(where: \.isLetter) ? tok.prefix(1).uppercased() + tok.dropFirst() : tok
        }.joined(separator: " ")
    }
}

struct ModelBadgeView: View {
    let tag: String
    var scale: CGFloat = 1
    var colored = false       // 單色圖示（OpenAI、Copilot、本機、Groq）也上品牌色，不跟著文字變灰
    var body: some View {
        let i = ModelBadge.shown(tag, hasAgyIcon: AppIcons.agyGlyph() != nil)
        Group {
            if colored {
                // 放得下才顯示模型名，不留半個字；放不下只留圖示
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 3 * scale) { icon(i.tab); if !i.text.isEmpty { Text(i.text).lineLimit(1).fixedSize() } }
                    icon(i.tab)
                }
            } else {
                HStack(spacing: 3 * scale) {
                    icon(i.tab)
                    if !i.text.isEmpty { Text(i.text).lineLimit(1).truncationMode(.tail) }    // 欄位窄時文字可以縮（狀態與時間優先）
                }
            }
        }
        .help(tag)
    }
    @ViewBuilder private func icon(_ tab: ModelTab?) -> some View {
        if let tab, let img = tab.image {
            Image(nsImage: img).resizable().renderingMode(tab.monochrome ? .template : .original)
                .aspectRatio(contentMode: .fit).frame(width: 11 * scale, height: 11 * scale)
                .foregroundColor(colored ? Self.brand(tab) : nil)
        }
    }
    private static func brand(_ t: ModelTab) -> Color? {
        switch t {
        case .chatgpt: return Color(red: 0.06, green: 0.64, blue: 0.50)
        case .copilot: return Color(red: 0.51, green: 0.40, blue: 0.93)
        case .local: return .orange
        case .groq: return Color(red: 0.96, green: 0.31, blue: 0.21)
        default: return nil       // Claude、Gemini、DeepSeek、Qwen、Muse 的圖本來就有顏色
        }
    }
}
