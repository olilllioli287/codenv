import Foundation

/// 手機網頁的介面語言：跟 App 同一個設定、同一份 en.json。/locale.js 只放網頁真的用到的那幾條，登入前就要能載入
enum RemoteLocale {
    static let scripts = ["boot.js", "app.js", "md.js"]

    static func script(staticDir: URL?) -> Data {
        var table: [String: String] = [:]
        if I18n.isEnglish, let staticDir {
            for name in scripts {
                guard let js = try? String(contentsOf: staticDir.appendingPathComponent(name), encoding: .utf8) else { continue }
                for key in keys(in: js) { if let t = I18n.table[key], !t.isEmpty { table[key] = t } }
            }
        }
        let body = (try? JSONSerialization.data(withJSONObject: ["lang": I18n.lang, "table": table], options: [.sortedKeys])) ?? Data("{}".utf8)
        return Data("window.cdvLocale = ".utf8) + body + Data(";\n".utf8)
    }

    /// 網頁裡的 L("…") 和 L`…${x}…`（插值換成 %@），跟 scripts/i18n-report.py 的認法一樣
    static func keys(in js: String) -> Set<String> {
        var out = Set<String>()
        let full = NSRange(js.startIndex..., in: js)
        func each(_ pattern: String, _ body: (String) -> Void) {
            guard let re = try? NSRegularExpression(pattern: pattern) else { return }
            for m in re.matches(in: js, range: full) { if let r = Range(m.range(at: 1), in: js) { body(String(js[r])) } }
        }
        func unescape(_ s: String) -> String { s.replacingOccurrences(of: "\\n", with: "\n").replacingOccurrences(of: "\\\"", with: "\"") }
        each(#"(?<![A-Za-z0-9_$.])L\(\s*"((?:[^"\\\n]|\\.)*)"\s*\)"#) { out.insert(unescape($0)) }
        each(#"(?<![A-Za-z0-9_$.])L`((?:[^`\\]|\\.)*)`"#) {
            out.insert(unescape($0.replacingOccurrences(of: #"\$\{(?:[^{}]|\{[^{}]*\})*\}"#, with: "%@", options: .regularExpression)))
        }
        return out
    }
}
