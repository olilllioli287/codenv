import Foundation

/// 把從管線一塊一塊讀到的輸出切成行。記住已經找過換行的位置，新的一塊只掃新的部分：
/// 很長的單行（例如夾圖片 base64，一行好幾 MB）分成幾十塊進來時，不會每塊都從頭重掃（那會隨行長平方成長、卡主執行緒）。
/// 只看位元組 0x0a 切，UTF-8 多位元組字元被切在兩塊之間也沒關係，湊滿一行才交出去。
struct LineBuffer {
    private var data = Data()
    private var scanned = 0      // data 開頭這麼多位元組已確定沒有換行

    mutating func append(_ chunk: Data) { data.append(chunk) }

    /// 下一個完整的行（不含換行）；還沒收完整就回 nil，剩下的留著等下一塊
    mutating func next() -> Data? {
        guard let nl = data[data.index(data.startIndex, offsetBy: scanned)...].firstIndex(of: 0x0a) else {
            scanned = data.count
            return nil
        }
        let line = data.subdata(in: data.startIndex..<nl)
        data.removeSubrange(data.startIndex...nl)
        scanned = 0
        return line
    }

    /// 對方關了：把還沒等到換行的那段拿出來並清空。可能是完整的最後一行，也可能是半截，由呼叫端判斷
    mutating func finish() -> Data {
        defer { self = LineBuffer() }
        return data
    }
}
