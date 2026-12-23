import Foundation

// 切行一律用這裡的函式，不要寫 split(separator: "\n")：
// Swift 把 Windows 換行「\r\n」當成一個字元，跟 "\n" 不相等，那樣寫整份 CRLF 文字會變成一行。

extension Character {
    /// 換行：\n 或 \r\n。單獨的 \r（進度列）和 U+2028 之類不算，行號才會跟編輯器、編譯器一致
    var isLineBreak: Bool { self == "\n" || self == "\r\n" }
}

extension StringProtocol {
    /// 切成一行一行，行尾不留 \r（顯示、比對、讀第一行用）
    func textLines(omittingEmpty: Bool = false) -> [SubSequence] {
        split(omittingEmptySubsequences: omittingEmpty, whereSeparator: \.isLineBreak)
    }
}

extension String {
    /// 切成一行一行，CRLF 的行尾保留 \r：之後會用 "\n" 接回去、不能改到換行格式的地方用（只改換行的差異才看得出來）
    func textLinesKeepingCR() -> [Substring] {
        unicodeScalars.split(separator: "\n", omittingEmptySubsequences: false).map { Substring($0) }
    }
}
