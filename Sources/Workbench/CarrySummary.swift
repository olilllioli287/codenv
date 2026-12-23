import Foundation

extension ModelCarry {
    static func redact(_ text: String) -> String {
        let patterns = [
            #"(?i)\bAuthorization\s*:\s*(?:Bearer|Basic)\s+\S+"#,
            #"(?i)(?:\b\w*(?:PASSWORD|TOKEN|SECRET|API_KEY)\s*=\s*|--(?:password|token)(?:=|\s+))(?:"[^"]*"|'[^']*'|[^\s;&|]+)"#,
            #"[^\s/:@]+:[^\s/@]+@"#,
            #"\beyJ[\w-]*\.[\w-]+\.[\w-]+"#
        ]
        let safe = patterns.reduce(text) {
            $0.replacingOccurrences(of: $1, with: "〔已遮蔽〕", options: .regularExpression)
        }
        return KeyScan.redact(safe, strongOnly: true)
    }

    struct Summary {
        private struct Call {
            var path: String?
            var edited: Bool
            var command: String?
        }
        private var pending: [String: Call] = [:]
        private var paths: [String] = []
        private var edited = Set<String>()
        private var changed: [String] = []
        // agy 有時先回「完成」，到整輪 result 才補報 denied_actions。
        private var edits: [(id: String, path: String)] = []
        private var incomplete = false
        private var awaitingText = false
        private var test: String?
        private var build: String?
        private var commands: [String] = []
        private var errors: [String] = []

        var unfinished: Bool { incomplete || awaitingText || !pending.isEmpty }

        func files(max: Int) -> [(path: String, edited: Bool)] {
            paths.suffix(max).map { ($0, edited.contains($0)) }
        }

        func header(forced: Bool, jobs: [String]) -> String {
            func bullets(_ items: [String], limit: Int) -> [String] {
                var rows = items.prefix(limit).map { "- " + $0 }
                if items.count > limit { rows.append("另有 \(items.count - limit) 個") }
                return rows
            }
            var lines: [String] = []
            if forced || unfinished {
                lines.append("上一輪沒做完、沒交件，改過的檔可能是半成品")
                lines += bullets(changed, limit: 30)
            }
            if !jobs.isEmpty {
                lines.append("切換時可能被中斷的背景工作")
                lines += bullets(jobs, limit: 15)
            }
            var details: [String] = []
            if let test { details.append("測試：" + test) }
            if let build { details.append("編譯：" + build) }
            details += commands.suffix(10)
            details += errors.suffix(5).map { "錯誤：" + $0 }
            if !details.isEmpty {
                lines.append("重要工具結果摘要")
                lines += details.map { "- " + $0 }
            }
            guard !lines.isEmpty else { return "" }
            // 先遮蔽再截短，避免長路徑擠掉後面的工作與摘要。
            let safe = lines.map { ModelCarry.redact($0) }
            let budget = 6000 - (safe.count - 1) - 2 // 行間換行與結尾兩個換行
            let width = budget / safe.count
            let bounded = safe.reduce(0, { $0 + $1.count }) <= budget ? safe : safe.map {
                $0.count > width ? String($0.prefix(width - 1)) + "…" : $0
            }
            return bounded.joined(separator: "\n") + "\n\n"
        }

        init(_ data: String) {
            for line in data.split(separator: "\n") {
                guard line.contains("\"message\"") || line.contains("\"result\"") || line.contains("\"permission_denied\"")
                        || line.contains("\"partial\"") || line.contains("\"is_error\"") || line.contains("\"isApiErrorMessage\""),
                      let o = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                      let type = o["type"] as? String, o["isReplay"] as? Bool != true,
                      o[CodexBridge.cancelledKey] as? Bool != true,
                      o["isCompactSummary"] as? Bool != true else { continue }
                if o["subtype"] as? String == "permission_denied", let id = o["tool_use_id"] as? String {
                    edits.removeAll { $0.id == id }
                    pending[id] = nil
                }
                let msg = o["message"] as? [String: Any] ?? [:]
                let blocks = msg["content"] as? [[String: Any]] ?? []
                let text = Self.text(msg["content"]).trimmingCharacters(in: .whitespacesAndNewlines)
                let interrupted = text.contains("[Request interrupted by user") || text.contains("[Request failed]")
                if type == "user", o["isMeta"] as? Bool != true, !interrupted, !text.hasPrefix("<task-notification"),
                   !text.hasPrefix("<local-command"), !text.hasPrefix("<command-"),
                   !blocks.contains(where: { $0["type"] as? String == "tool_result" }),
                   !text.isEmpty || blocks.contains(where: { $0["type"] as? String == "image" }) {
                    finishEdits()
                    pending.removeAll()
                    changed.removeAll()
                    incomplete = false
                    awaitingText = true
                }
                if type == "assistant", !text.isEmpty { awaitingText = false }
                if interrupted || o["partial"] as? Bool == true || msg["partial"] as? Bool == true ||
                    o["isApiErrorMessage"] as? Bool == true ||
                    (type == "result" && (o["stopped"] as? Bool == true || ["stopped", "interrupted"].contains(o["subtype"] as? String ?? "") || o["is_error"] as? Bool == true)) {
                    incomplete = true
                }
                if o["is_error"] as? Bool == true || o["isApiErrorMessage"] as? Bool == true {
                    addError(o["result"] as? String ?? text)
                }
                for b in blocks {
                    if b["type"] as? String == "tool_use" {
                        let name = (b["name"] as? String ?? "").lowercased()
                        let input = b["input"] as? [String: Any] ?? [:]
                        let edit = ["write", "edit", "multiedit", "notebookedit", "applypatch", "apply_patch",
                                    "write_file", "write_to_file", "edit_file", "replace_file_content", "multi_replace_file_content"].contains(name)
                        let keys = ["file_path", "notebook_path", "path", "Path", "TargetFile", "AbsolutePath"]
                        let path = keys.compactMap { input[$0] as? String }.first { !$0.isEmpty }
                        let command = (input["command"] ?? input["CommandLine"]) as? String
                        let call = Call(path: path, edited: edit, command: command)
                        if let id = b["id"] as? String { pending[id] = call }
                        else { incomplete = true }
                        if !edit && name.contains("read"), let path { remember(path) }
                    } else if b["type"] as? String == "tool_result" {
                        awaitingText = true
                        let output = Self.text(b["content"])
                        let failed = b["is_error"] as? Bool == true || o["is_error"] as? Bool == true ||
                            output.range(of: #"(?im)^\s*Exit code\s+-?[1-9]\d*\b"#, options: .regularExpression) != nil
                        if failed { addError(output) }
                        guard let id = b["tool_use_id"] as? String, let call = pending.removeValue(forKey: id) else { continue }
                        if call.edited, !failed, let path = call.path {
                            edits.append((id, path))
                        }
                        if let command = call.command { summarize(command, output, failed) }
                    }
                }
            }
            finishEdits()
        }

        private mutating func finishEdits() {
            for edit in edits {
                remember(edit.path)
                edited.insert(edit.path)
                if !changed.contains(edit.path) { changed.append(edit.path) }
            }
            edits.removeAll()
        }

        private static func text(_ value: Any?) -> String {
            if let s = value as? String { return s }
            return (value as? [[String: Any]] ?? []).compactMap { $0["text"] as? String }.joined(separator: "\n")
        }

        private mutating func remember(_ path: String) {
            paths.removeAll { $0 == path }
            paths.append(path)
        }

        private mutating func addError(_ text: String) {
            guard !text.isEmpty else { return }
            errors.append(String(ModelCarry.redact(text).prefix(300)))
            if errors.count > 5 { errors.removeFirst() }
        }

        private mutating func summarize(_ command: String, _ output: String, _ failed: Bool) {
            // 引號內的分隔符是參數的一部分，例如 grep 'x; rm y'。
            var quote: Character?
            var escaped = false
            let segments = command.split { c in
                if escaped { escaped = false; return false }
                if c == "\\", quote != "'" { escaped = true; return false }
                if let q = quote {
                    if c == q { quote = nil }
                    return false
                }
                if c == "'" || c == "\"" { quote = c }
                return ";&|\n".contains(c)
            }
            for segment in segments {
                let part = String(segment).trimmingCharacters(in: .whitespaces)
                let mutation = #"^(?:(?:sudo|env|[A-Za-z_]\w*=\S+)\s+)*(?:[\w./-]+/)?(?:git\s+(?:commit|push|config|reset|clean|add|restore|checkout|merge)|(?:brew|npm|pnpm|yarn|pip3?|apt|cargo|python3?\s+-m\s+pip)\s+(?:install|add|remove|uninstall|upgrade|update)|rm|rmdir|mv|cp|mkdir|chmod|chown|touch|install|defaults\s+(?:write|delete)|sed\s+-i)\b"#
                if part.range(of: mutation, options: .regularExpression) != nil {
                    commands.append((failed ? "失敗 " : "成功 ") + String(ModelCarry.redact(part).prefix(300)))
                    if commands.count > 10 { commands.removeFirst() }
                }
            }
            guard !output.isEmpty else { return }
            func result(_ pattern: String) -> String? {
                guard let regex = try? NSRegularExpression(pattern: pattern),
                      let line = output.split(separator: "\n").last(where: {
                          let s = String($0)
                          return regex.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) != nil
                      }) else { return nil }
                return String(ModelCarry.redact(String(line)).prefix(300))
            }
            if let line = result(#"(?i)executed \d+ tests?|test run .*passed|tests?:.*(?:passed|failed)|\d+ (?:passed|failed)|test suite .*failed|test case .*failed|test result:"#) { test = line }
            if let line = result(#"(?i)build (?:complete|succeeded|failed|successful)|compilation failed|finished .*profile"#) { build = line }
        }
    }
}
