import Foundation

/// 手機送來的文字檢查（純函式）
enum RemoteText {
    /// 略過開頭的隱形字元（控制字元、零寬、BOM、組合記號、各種空白）後，第一個字是不是 ! ！ / ／。
    /// 這幾個字在電腦版會變成 shell 指令或斜線指令，從手機不能觸發；不略過隱形字元的話 U+FEFF 加 / 就繞過了
    static func startsWithCommandChar(_ text: String) -> Bool {
        let head = text.unicodeScalars.drop { sc in
            let c = sc.properties.generalCategory
            return c == .control || c == .format || c == .nonspacingMark || c == .spaceSeparator || c == .lineSeparator || c == .paragraphSeparator
        }.first
        guard let h = head else { return false }
        return ["!", "！", "/", "／"].contains(Character(h))
    }

    /// 送出前的文字檢查；nil＝可以送。金鑰用跟桌面輸入框同一套 KeyScan，手機沒有「仍要送出」
    static func refusal(_ text: String, hasImages: Bool) -> String? {
        if startsWithCommandChar(text) { return L("手機版不能送以 ! 或 / 開頭的訊息（前面加個字就行）。") }
        guard !text.isEmpty || hasImages else { return L("沒有內容。") }
        KeyGuard.wire()
        if let hit = KeyScan.scan(text).first {
            return L("這則看起來有 API 金鑰（\(KeyGuard.shortHint(hit))），沒有送出。請把它拿掉；真的要送請在電腦上送。")
        }
        return nil
    }
}
