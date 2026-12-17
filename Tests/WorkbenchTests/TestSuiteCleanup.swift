import Foundation

/// 測試用 suite 名稱：給絕對路徑，設定檔寫在系統暫存資料夾，不進 ~/Library/Preferences。
/// （寫在 Preferences 的話，刪掉檔案後 cfprefsd 仍會把空殼寫回來，曾累積上千個。）
func temporaryTestSuiteName(_ tag: String) -> String {
    NSTemporaryDirectory() + "codenv-test-\(tag)-\(UUID().uuidString)"
}

/// 測試用 suite 收尾：removePersistentDomain 之後 plist 空檔仍會留下，這裡一併刪掉（只刪自己建立的 suite）。
func removeTestSuiteFile(_ suite: String) {
    UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
    let url = suite.hasPrefix("/")
        ? URL(fileURLWithPath: suite + ".plist")
        : FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Preferences/\(suite).plist")
    try? FileManager.default.removeItem(at: url)
}
