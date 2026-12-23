import CryptoKit
import Foundation
import Darwin

// 定期掃 claude 底下有沒有 agy、codex、copilot 在跑（Activity.swift 的「正在跑」用）。
// 為什麼要掃：Bash 裡用 shell 的 `&` 丟到背景的，指令馬上回傳，Claude Code 不把它當背景工作，事件裡看不到。
// 做法：一次 sysctl(KERN_PROC_ALL) 拿全部程序（pid、父程序、名字、啟動時間），只對名字像的再讀 KERN_PROCARGS2（argv、環境變數）。不開 ps、不用 pgrep；僅在走 CLAUDE_PID 退路時才以 proc_pidpath 查祖先執行檔路徑。
// 怎麼算「在這個 claude 底下」：
//  1. 往上爬父程序，碰到那個 claude 的 pid 就算；
//  2. 父程序已經死掉、被 launchd（1）收養的（`cmd &` 之後 shell 就結束了，最常見），才看環境變數 CLAUDE_PID：
//     Claude Code 給它的 Bash 設了 CLAUDE_PID=<claude 的 pid>，程序被收養之後環境變數還在；
//     但往上到 launchd 的祖先鏈不得經過「獨立工作階段的入口」（login／sshd／tmux／screen 開頭的程序名，
//     或位於 /Applications、/System/Applications、~/Applications 底下 App 的主執行檔，即第一個 .app/ 後緊接 Contents/MacOS/），
//     避免從 Claude 打開的 Terminal.app／iTerm／VS Code／tmux 等終端機繼承 CLAUDE_PID 後誤掛。
// 兩種都對不上（例如自己 setsid／清掉環境變數）就抓不到。

struct ScannedProcess: Equatable {
    let pid: Int32
    let command: String      // argv 接起來（給 externalModel 看是哪個模型）
    let started: Date
    /// 它在哪一次 Bash 裡跑。被 launchd 收養的（`&` 丟出去的）找不到，是 nil
    var shell: Shell? = nil
    /// 派工工具寫明的工作種類（codenv-agy review → 審查）
    var job: String? = nil

    /// key：整段指令的指紋（ProcessScan.key），只拿來比對是哪一次；不留指令內容
    struct Shell: Equatable { let pid: Int32, started: Date, key: String }
}

enum ProcessScan {
    static let names: Set<String> = ["agy", "agyp", "codex", "copilot", "dspublic", "dsfree", "dsh-safe", "qwenapi", "groqfree", "gemfree", "gdock"]
    /// 這些是直譯器：名字是 node／python 之類時，改看 argv[1]（腳本名）
    private static let interpreters: Set<String> = ["node", "bun", "deno", "python", "python3"]

    /// 判斷程序名或執行檔名是否為 Python 直譯器（涵蓋 macOS 常見的 Python、python3、python3.12 等；排除 python-config 等非直譯器）
    static func isPythonInterpreter(_ name: String) -> Bool {
        let lower = name.lowercased()
        if lower == "python" || lower == "python3" { return true }
        guard lower.hasPrefix("python") else { return false }
        let suffix = lower.dropFirst("python".count)
        return suffix.first?.isNumber == true && suffix.allSatisfy { $0.isASCII && ($0.isNumber || $0 == ".") }
    }

    static func isInterpreter(_ name: String) -> Bool {
        interpreters.contains(name.lowercased()) || isPythonInterpreter(name)
    }

    /// 第一關快篩：名字可能是目標工具或直譯器才進一步讀 KERN_PROCARGS2
    static func mayMatch(comm: String) -> Bool {
        names.contains(comm) || isInterpreter(comm)
    }

    /// 純函式版的單程序比對（供 scan() 與測試共用，不讀系統）：
    /// 符合名單時回傳正規化後的指令字串（直譯器啟動時從腳本名開始），否則回 nil。
    static func matchedCommand(comm: String, argv: [String]) -> String? {
        guard mayMatch(comm: comm), let first = argv.first else { return nil }
        var head = (first as NSString).lastPathComponent
        var rest = Array(argv.dropFirst())
        if isInterpreter(head), let i = rest.firstIndex(where: { !$0.hasPrefix("-") }) {
            let script = (rest[i] as NSString).lastPathComponent
            // -c／-m 之後的參數不是腳本：只對 gdock 這個新增的名字生效（python -m gdock 只是提到名字）；其他名字維持 main 的行為（python3 -m agy 仍命中）
            if script == "gdock", isPythonInterpreter(head), i > 0, ["-c", "-m"].contains(rest[i - 1]) { return nil }
            head = script
            rest = Array(rest.dropFirst(i + 1))        // 直譯器本人和它的旗標不算，指令從腳本名開始
        }
        guard names.contains(head) else { return nil }
        return ([head] + rest).joined(separator: " ")
    }

    /// 整段指令的指紋，nil＝空的。同一段指令在事件裡和在 shell 的參數裡，引號與跳脫的寫法不同，都拿掉再算；
    /// Claude Code 還會自己補一個 < /dev/null，也拿掉。指令可能有幾十 KB，每次 Bash 只算一次、存起來比
    static func key(_ command: String) -> String? {
        let skip = Set("'\"\\ \t\r\n".utf8)
        let text = String(decoding: command.utf8.filter { !skip.contains($0) }, as: UTF8.self).replacingOccurrences(of: "</dev/null", with: "")
        return text.isEmpty ? nil : SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// Claude Code 跑 Bash：zsh -c 'source … && eval '<指令>' && pwd -P >| …'。回中間那段指令的指紋，寫法不是這樣就回 nil
    static func shellKey(_ argv: [String]) -> String? {
        guard argv.count == 3, argv[1] == "-c", let a = argv[2].range(of: "eval "), let b = argv[2].range(of: " && pwd -P >| ", options: .backwards), a.upperBound <= b.lowerBound else { return nil }
        return key(String(argv[2][a.upperBound..<b.lowerBound]))
    }

    struct Entry { let pid: Int32; let ppid: Int32; let comm: String; let started: Date }
    struct Hit { let entry: Entry; let command: String; let env: [String] }
    private static let sessionEntryPrefixes = ["login", "sshd", "tmux", "screen"]

    private static func allProcesses() -> [Entry] {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_ALL]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 0 else { return [] }
        size += size / 8     // 掃描的空檔可能多出幾個程序
        let count = size / MemoryLayout<kinfo_proc>.stride
        var buf = [kinfo_proc](repeating: kinfo_proc(), count: count)
        guard sysctl(&mib, 3, &buf, &size, nil, 0) == 0 else { return [] }
        return buf.prefix(size / MemoryLayout<kinfo_proc>.stride).compactMap { k in
            let pid = k.kp_proc.p_pid
            guard pid > 0 else { return nil }
            var comm = k.kp_proc.p_comm
            let name = withUnsafeBytes(of: &comm) { String(cString: $0.bindMemory(to: CChar.self).baseAddress!) }
            let t = k.kp_proc.p_starttime
            return Entry(pid: pid, ppid: k.kp_eproc.e_ppid, comm: name, started: Date(timeIntervalSince1970: TimeInterval(t.tv_sec) + TimeInterval(t.tv_usec) / 1_000_000))
        }
    }

    /// 讀一個程序的 argv 和環境變數（別人的程序只有同一個使用者讀得到；讀不到回 nil）
    private static func args(of pid: Int32) -> (argv: [String], env: [String])? {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 4 else { return nil }
        var buf = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buf, &size, nil, 0) == 0, size > 4 else { return nil }
        let argc = Int(buf.withUnsafeBytes { $0.loadUnaligned(as: Int32.self) })
        var i = 4
        while i < size, buf[i] != 0 { i += 1 }          // 執行檔路徑
        while i < size, buf[i] == 0 { i += 1 }          // 補的 0
        var strings: [String] = []
        var start = i
        while i < size {
            if buf[i] == 0 {
                if i > start { strings.append(String(decoding: buf[start..<i], as: UTF8.self)) } else if strings.count < argc { strings.append("") }
                start = i + 1
            }
            i += 1
        }
        guard argc >= 0, strings.count >= argc else { return nil }
        return (Array(strings.prefix(argc)), Array(strings.dropFirst(argc)))
    }

    /// 這個 pid 現在的啟動時間（沒有這個程序回 nil）。停止前比對用：pid 會被重用，啟動時間對不上就不是原本那個程序
    static func startTime(of pid: Int32) -> Date? {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        var k = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        guard sysctl(&mib, 4, &k, &size, nil, 0) == 0, size > 0, k.kp_proc.p_pid == pid else { return nil }
        let t = k.kp_proc.p_starttime
        return Date(timeIntervalSince1970: TimeInterval(t.tv_sec) + TimeInterval(t.tv_usec) / 1_000_000)
    }

    /// 停掉掃到的外部程序：先確定 pid 還是同一個程序（啟動時間對得上）才送 SIGTERM，3 秒後還是同一個、還活著才送 SIGKILL。
    /// 不用 pkill、不比對指令字串。回傳 false＝程序已經不在、或 pid 已經是別的程序（沒有送任何訊號）
    @discardableResult
    static func stop(pid: Int32, started: Date, grace: TimeInterval = 3, log: ((String) -> Void)? = nil) -> Bool {
        func same() -> Bool { startTime(of: pid).map { abs($0.timeIntervalSince(started)) < 0.01 } ?? false }
        guard pid > 1, same() else {
            log?("不是同一個程序，沒有送訊號")
            EventLog.log("停止程序", "略過 pid \(pid)：程序已結束或並非原本的程序")
            return false
        }
        let r = kill(pid, SIGTERM)
        log?("SIGTERM")
        EventLog.log("停止程序", "送出 SIGTERM 給 pid \(pid)（結果 \(r == 0 ? "ok" : "errno \(errno)")）")
        DispatchQueue.global().asyncAfter(deadline: .now() + grace) {
            guard same() else { return }
            let kr = kill(pid, SIGKILL)
            log?("SIGKILL")
            EventLog.log("停止程序", "送出 SIGKILL 給 pid \(pid)（結果 \(kr == 0 ? "ok" : "errno \(errno)")）")
        }
        return true
    }

    private static func executablePath(of pid: Int32) -> String? {
        var buf = [UInt8](repeating: 0, count: 4 * Int(MAXPATHLEN))
        let len = proc_pidpath(pid, &buf, UInt32(buf.count))
        guard len > 0 else { return nil }
        return String(decoding: buf.prefix(Int(len)), as: UTF8.self)
    }

    static func isSessionEntryName(_ comm: String) -> Bool {
        let lower = comm.lowercased()
        return sessionEntryPrefixes.contains { lower.hasPrefix($0) }
    }

    static func isInstalledAppMainExecutable(_ path: String, homeDirectory: String = NSHomeDirectory()) -> Bool {
        let trimmedHome = homeDirectory.hasSuffix("/") ? String(homeDirectory.dropLast()) : homeDirectory
        let roots = ["/Applications/", "/System/Applications/", "\(trimmedHome)/Applications/"]
        guard let root = roots.first(where: { path.hasPrefix($0) }) else { return false }
        let rest = path.dropFirst(root.count)
        guard let appRange = rest.range(of: ".app/"),
              appRange.lowerBound > rest.startIndex,
              rest[rest.index(before: appRange.lowerBound)] != "/" else { return false }
        let afterApp = rest[appRange.upperBound...]
        return afterApp.hasPrefix("Contents/MacOS/") && afterApp.count > "Contents/MacOS/".count
    }

    /// 純函式版的歸屬判斷（不讀系統，供 scan() 與測試共用）
    static func resolveOwnership(
        processes: [Entry],
        hits: [Hit],
        claudePIDs: Set<Int32>,
        homeDirectory: String = NSHomeDirectory(),
        about: (Entry) -> About = { _ in About() },
        executablePath: (Int32) -> String?
    ) -> [Int32: [ScannedProcess]] {
        guard !claudePIDs.isEmpty, !hits.isEmpty else { return [:] }
        let byPid = Dictionary(processes.map { ($0.pid, $0) }, uniquingKeysWith: { a, _ in a })
        // 外層的先算：agy 自己再開的同名子程序不重複列
        let hitPIDs = Set(hits.map(\.entry.pid))
        var pathCache: [Int32: String?] = [:]
        func cachedPath(of pid: Int32) -> String? {
            if let cached = pathCache[pid] { return cached }
            let p = executablePath(pid)
            pathCache.updateValue(p, forKey: pid)
            return p
        }
        var out: [Int32: [ScannedProcess]] = [:]
        for hit in hits {
            let p = hit.entry
            var owner: Int32?
            var cur = p.ppid, hops = 0, nestedInHit = false
            var chain: [Entry] = [p]
            while cur > 1, hops < 64, let e = byPid[cur] {
                if claudePIDs.contains(cur) { owner = cur; break }
                if hitPIDs.contains(cur) { nestedInHit = true }
                chain.append(e)
                cur = e.ppid; hops += 1
            }
            if nestedInHit { continue }
            if owner == nil,
               let v = hit.env.first(where: { $0.hasPrefix("CLAUDE_PID=") }),
               let pid = Int32(v.dropFirst("CLAUDE_PID=".count)),
               claudePIDs.contains(pid) {
                let blocked = chain.contains { ancestor in
                    isSessionEntryName(ancestor.comm)
                        || cachedPath(of: ancestor.pid).map { isInstalledAppMainExecutable($0, homeDirectory: homeDirectory) } == true
                }
                if !blocked { owner = pid }
            }
            guard let owner else { continue }
            var found = ScannedProcess(pid: p.pid, command: hit.command, started: p.started)
            // 直接接在 claude 底下的那個就是跑這次 Bash 的 shell
            if let top = chain.last, top.pid != p.pid, top.ppid == owner, let key = about(top).shell { found.shell = .init(pid: top.pid, started: top.started, key: key) }
            for e in chain.dropFirst() where found.job == nil && isInterpreter(e.comm) { found.job = about(e).job }
            out[owner, default: []].append(found)
        }
        return out.mapValues { $0.sorted { $0.started < $1.started } }
    }

    /// 中間那幾層程序的參數裡看得出來的事。參數不會變，同一個程序（pid＋啟動時間）只讀一次
    struct About { var shell: String? = nil, job: String? = nil }
    private static var known: [Int32: (started: Date, about: About)] = [:]
    private static let knownLock = NSLock()
    private static func about(_ e: Entry) -> About {
        knownLock.lock(); defer { knownLock.unlock() }
        if let k = known[e.pid], k.started == e.started { return k.about }
        if known.count > 500 { known.removeAll() }
        let argv = args(of: e.pid)?.argv ?? []
        let a = About(shell: shellKey(argv), job: AgentJob.name(argv: argv))
        known[e.pid] = (e.started, a)
        return a
    }

    /// 每個 claude pid 底下的 agy／codex／copilot（同一個程序只算給一個 claude）
    static func scan(claudePIDs: Set<Int32>) -> [Int32: [ScannedProcess]] {
        guard !claudePIDs.isEmpty else { return [:] }
        let procs = allProcesses()
        var hits: [Hit] = []
        for p in procs where p.pid > 1 {
            // 先用名字篩，名字不像的不讀 argv（幾百個程序每幾秒都讀太浪費）
            guard mayMatch(comm: p.comm), let a = args(of: p.pid),
                  let command = matchedCommand(comm: p.comm, argv: a.argv) else { continue }
            hits.append(Hit(entry: p, command: command, env: a.env))
        }
        return resolveOwnership(processes: procs, hits: hits, claudePIDs: claudePIDs, about: Self.about, executablePath: Self.executablePath(of:))
    }
}

/// 派工工具（toolchain/workflow 的 codenv-agy、codenv-codex）在做什麼：只看它的第一個位置參數（模式），其他一律不猜
enum AgentJob {
    static let tools: Set<String> = ["codenv-agy", "codenv-codex"]
    static func isTool(_ word: String) -> Bool { tools.contains((unquoted(word) as NSString).lastPathComponent) }
    private static func unquoted(_ s: String) -> String { s.trimmingCharacters(in: CharacterSet(charactersIn: "'\"")) }

    /// 一段指令拆成詞：引號裡的空白、\\ 跳脫的不拆（路徑可能有空白）。只看前段
    static func words(_ part: Substring) -> [String] {
        var out: [String] = [], word: String?, quote: Character?, escaped = false
        for ch in part.prefix(4000) {
            if escaped { word = (word ?? "") + String(ch); escaped = false }
            else if ch == "\\", quote != "'" { escaped = true }
            else if let q = quote { if ch == q { quote = nil } else { word = (word ?? "") + String(ch) } }
            else if ch == "'" || ch == "\"" { quote = ch; word = word ?? "" }
            else if ch == " " || ch == "\t" { if let w = word { out.append(w); word = nil } }
            else { word = (word ?? "") + String(ch) }
        }
        if let w = word { out.append(w) }
        return out
    }

    /// python3 …/codenv-agy review …：回從工具名開始的那一段，不是就回 nil
    static func scriptTool(_ words: [String]) -> [String]? {
        guard let first = words.first, ProcessScan.isPythonInterpreter((first as NSString).lastPathComponent) else { return nil }
        let rest = words.dropFirst().drop { $0.hasPrefix("-") }
        return rest.first.map(isTool) == true ? Array(rest) : nil
    }

    /// 工具名後面的參數。--model、--effort 後面跟著值；其他旗標（--help）就不知道後面是什麼
    private static func name(_ args: ArraySlice<String>) -> String? {
        var rest = args.map(unquoted)[...]
        while let w = rest.first, w.hasPrefix("-") {
            guard ["--model", "--effort"].contains(w.prefix { $0 != "=" }) else { return nil }
            rest = rest.dropFirst(w.contains("=") ? 1 : 2)
        }
        switch rest.first {
        case "review": return L("審查")
        case "inspect": return L("整理")
        case "ui", "work", "deep", "autonomous": return L("寫程式")
        default: return nil
        }
    }

    /// 程序的參數：python3 …/codenv-agy review …
    static func name(argv: [String]) -> String? {
        let words = argv.count > 1 && isTool(argv[1]) ? Array(argv.dropFirst()) : scriptTool(argv)      // python3 -u 這種帶旗標的
        return words.flatMap { name($0.dropFirst()) }
    }

    /// 指令裡用派工工具開頭的那一段
    static func name(command: String) -> String? {
        // << 之後可能是派工內容，不看
        let head = command.range(of: "<<").map { command[..<$0.lowerBound] } ?? command[...]
        for part in head.split(whereSeparator: { ";|\n&".contains($0) }) {
            var words = words(part)[...]
            while let w = words.first, w.contains("="), !w.hasPrefix("/"), !w.hasPrefix("-") { words.removeFirst() }
            if let tool = scriptTool(Array(words)) { words = tool[...] }
            if let w = words.first, isTool(w) { return name(words.dropFirst()) }
        }
        return nil
    }
}
