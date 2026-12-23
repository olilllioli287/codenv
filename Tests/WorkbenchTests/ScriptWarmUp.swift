import Foundation

/// 先跑一次剛寫好的腳本，讓 macOS 掃描完。第一次執行新檔案，程序已經啟動卻要等掃描（實測中位 0.26 秒、最長 0.98 秒）才跑到第一行；
/// 逾時設得短的測試會在腳本還沒做任何事之前就把它停掉，等於沒驗到，或偶爾失敗。
/// 腳本第一行要認得這組參數並馬上結束。能指定參數的地方不用這個，直接交給 /bin/sh 讀就好（不必掃描）
func warmUpScript(_ path: String, _ arguments: [String] = ["--warm"]) throws {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: path)
    p.arguments = arguments
    try p.run()
    p.waitUntilExit()
}
