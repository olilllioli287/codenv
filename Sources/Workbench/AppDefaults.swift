import CryptoKit
import Foundation

private final class TemporaryDefaults: UserDefaults {
    private let lock = NSLock()
    private var values: [String: Any] = [:]
    override func object(forKey key: String) -> Any? {
        lock.lock(); defer { lock.unlock() }
        return values[key]
    }
    override func set(_ value: Any?, forKey key: String) {
        lock.lock(); defer { lock.unlock() }
        values[key] = value
    }
    override func set(_ value: Bool, forKey key: String) { set(value as Any, forKey: key) }
    override func set(_ value: Int, forKey key: String) { set(value as Any, forKey: key) }
    override func set(_ value: Float, forKey key: String) { set(value as Any, forKey: key) }
    override func set(_ value: Double, forKey key: String) { set(value as Any, forKey: key) }
    override func set(_ value: URL?, forKey key: String) { set(value as Any?, forKey: key) }
    override func removeObject(forKey key: String) { set(nil as Any?, forKey: key) }
    override func bool(forKey key: String) -> Bool { (object(forKey: key) as? NSNumber)?.boolValue ?? false }
    override func integer(forKey key: String) -> Int { (object(forKey: key) as? NSNumber)?.intValue ?? 0 }
    override func double(forKey key: String) -> Double { (object(forKey: key) as? NSNumber)?.doubleValue ?? 0 }
    override func float(forKey key: String) -> Float { (object(forKey: key) as? NSNumber)?.floatValue ?? 0 }
    override func string(forKey key: String) -> String? { object(forKey: key) as? String }
    override func data(forKey key: String) -> Data? { object(forKey: key) as? Data }
    override func url(forKey key: String) -> URL? { object(forKey: key) as? URL }
    override func array(forKey key: String) -> [Any]? { object(forKey: key) as? [Any] }
    override func stringArray(forKey key: String) -> [String]? { object(forKey: key) as? [String] }
    override func dictionary(forKey key: String) -> [String: Any]? { object(forKey: key) as? [String: Any] }
    override func register(defaults: [String: Any]) {
        lock.lock(); defer { lock.unlock() }
        values.merge(defaults) { old, _ in old }
    }
    override func dictionaryRepresentation() -> [String: Any] {
        lock.lock(); defer { lock.unlock() }
        return values
    }
}

/// App 自己的設定（字型、模型清單、桌寵位置…）。
/// 測試 App 使用記憶體替身，不將偏好寫到正式網域。
let appDefaults: UserDefaults = ClaudeEnvironment.testing ? TemporaryDefaults() : .standard

/// E4B 每日檢討第一次啟用時的預設值；Prefs 可由使用者持久化覆寫。
enum AppDefaults {
    /// 同一個 --state-dir 重複啟動會使用同一 suite；不同目錄以雜湊隔離。
    static let testSuiteName: String? = {
        let arguments = CommandLine.arguments
        guard let index = arguments.firstIndex(of: "--state-dir") else { return nil }
        let rawPath = index + 1 < arguments.count && !arguments[index + 1].hasPrefix("--")
            ? arguments[index + 1]
            : "<missing-state-dir>"
        let path = URL(fileURLWithPath: rawPath, isDirectory: true)
            .standardizedFileURL
            .resolvingSymlinksInPath()
            .path
        let digest = SHA256.hash(data: Data(path.utf8)).map { String(format: "%02x", $0) }.joined()
        return Edition.bundleID + ".test." + String(digest.prefix(32))
    }()

    static let e4bDailyReviewEnabled = true
    static let rightPanelDividerDefaultHeight: CGFloat = 220
    static let rightPanelDividerMinimumHeight: CGFloat = 90
    static let rightPanelDividerMaximumHeight: CGFloat = 560
    static let chiefIdleMinutes = 45
}
