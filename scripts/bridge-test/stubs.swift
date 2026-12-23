import Foundation
let appDefaults = UserDefaults(suiteName: "codenv-bridge-unit")!
func L(_ s: String) -> String { s }
// The bridge harness does not link KeyVault.swift; key detection and redaction are covered by K01.
enum KeyScan { static func redact(_ text: String, strongOnly: Bool = false) -> String { text } }
enum Transcripts {
    static func stamp() -> String { ISO8601DateFormatter().string(from: Date()) }
    static func redactedJSON(_ object: [String: Any]) -> Data? {
        try? JSONSerialization.data(withJSONObject: object)
    }
}
enum Edition { static func support(_ s: String) -> URL { URL(fileURLWithPath: NSTemporaryDirectory()) } }
enum Effort { static let order = ["low", "medium", "high"] }
extension Transcripts { static func append(_ line: Data, to url: URL) {
    if let h = try? FileHandle(forWritingTo: url) { h.seekToEndOfFile(); h.write(line); try? h.close() } else { try? line.write(to: url) } } }
enum EventLog { static func log(_ kind: String, _ text: String) {} }
// Copilot「接受修改」的路徑判斷由 App 的單元測試（SecurityAudit1222Tests）驗，這裡不測：替身一律當成不在資料夾裡、要問
enum LocalBridge {
    static func kernelResolvedPath(_ p: String) -> String { p }
    static func isInsideResolved(_ resolvedTarget: String, root: String) -> Bool { false }
}
enum LocalToolGate {
    static func lexicalStandardizedPath(_ raw: String) -> String { raw }
    static func isProtectedFromAutoWrite(_ path: String) -> Bool { true }
}
// 模型目錄與測試根目錄的最小替身：Bridge 只用到這幾個欄位（正式版在 ModelCatalog.swift、ClaudeEnvironment.swift）
struct ModelCatalogStub {
    enum Engine { case codex, agy }
    struct Model { let id: String; let name: String }
    var codexModels: [Model] { [] }
    var agyModels: [Model] { [] }
    var agyAllowedIDs: [String] { [] }
    func codexLevels(for model: String) -> [String] { Effort.order }
    func codexDefaultLevel(for model: String) -> String { "low" }
    func codexName(for model: String) -> String { model }
    func agyLevels(for model: String) -> [String] { Effort.order }
    func agyName(for model: String) -> String { model }
    func isDeprecated(engine: Engine, modelID: String) -> Bool { false }
}
enum ModelCatalog { static let shared = ModelCatalogStub(); static let agyLevelOrder = ["low", "medium", "high", "xhigh"] }
enum ClaudeTestRoots {
    static let state: URL? = nil
    static let unitRoot: URL? = URL(fileURLWithPath: NSTemporaryDirectory())
    static let home: String? = nil
}
