import Foundation

// 只替換與 GUI、正式資料與其他引擎相接的邊界。帳號管理器、目錄檢查與探測用實作檔。
enum ClaudeSessions {
    static let home = URL(fileURLWithPath: ClaudeEnvironment.flag("--claude-home")!)
}
enum UsageMonitor { static var claudePath: String? { fatalError() } }
final class Workspace {
    let theme = 0
    var panes: [UUID: Pane] = [:]
    var woken = Set<UUID>()
    static func environment() -> [String] { ["PATH=/usr/bin:/bin", "HOME=" + NSHomeDirectory(), "ANTHROPIC_API_KEY=fixture", "AWS_PROFILE=fixture"] }
}
class Pane { func terminate() {} }
final class TerminalPane: Pane {
    var onExit: ((Int32?) -> Void)?
    init(theme: Int) {}
    func startClaude(_ env: ClaudeEnvironment, arguments: [String]) throws {
        precondition(arguments == ["auth", "login"])
        precondition(env.variables["CLAUDE_CONFIG_DIR"] == env.root && env.variables["HOME"] == NSHomeDirectory())
    }
}
enum StubStatus { case idle }
final class ChatPane: Pane {
    var inputBar: ChatPane { self }
    var session: ChatPane { self }
    var ctxStrip: ChatPane { self }
    var usage: ChatPane { self }
    var codeLab: ChatPane? { nil }
    var accountID: UUID?, claudeAccountID: UUID?, forkFrom: UUID?
    let status = StubStatus.idle
    let busy = false, isBangRunning = false, isProgramRunning = false, isRunning = false
    let hasPendingPermission = false, hasUnacknowledgedInput = false, hasPendingHeldPeerMessage = false
}
struct SessionActivity {
    static let shared = Self()
    func running(_ id: UUID) -> [Int] { [] }
}
struct Prefs {
    static let shared = Self()
    var permissionMode: String?
}
enum ChatSession { static let extraArgs: [String] = [] }
struct OutboxPersistence {
    let directory: URL, conversationID: UUID
    func read() throws -> [Int] { [] }
}
enum AgyBridge {
    static func transcript(for id: UUID) -> URL { ClaudeTestRoots.state!.appendingPathComponent(id.uuidString) }
}
typealias CodexBridge = AgyBridge
typealias LocalBridge = AgyBridge
typealias AppleBridge = AgyBridge
typealias CopilotBridge = AgyBridge
struct Conversation: Codable {
    var id = UUID(), claudeSession = UUID()
    var claudeFallbackID: UUID?
    var claudeAccountID: UUID?, claudeHistoryExpected: Bool?, sandbox: Bool?, terminal: Bool?
    var modelCategory = "claude"
    var permissionMode: String?, interruptedAt: Date?
    struct Dispatch: Codable { let assignerID: UUID }
    var commanderDispatches: [Dispatch]?
}
final class Store {
    var claudeAccounts: [ClaudeAccount] = []
    var conversations = [Conversation()]
    var status: [UUID: StubStatus] = [:]
    var backgroundModel: [UUID: String] = [:]
    let directory = ClaudeTestRoots.state!
    lazy var claudeAccountManager = ClaudeAccountManager(store: self)
    var writable = true
    func saveNow() -> Bool {
        guard writable else { return false }
        do {
            try JSONEncoder().encode(["claudeAccounts": claudeAccounts]).write(to: directory.appendingPathComponent("state.json"), options: .atomic)
            return true
        } catch { return false }
    }
    func conversation(_ id: UUID) -> Conversation? { conversations.first { $0.id == id } }
    func workingDirectory(for c: Conversation) -> String { directory.deletingLastPathComponent().path + "/project" }
    static func claudeTranscript(_ id: UUID, path: String) -> URL { ClaudeSessions.home.appendingPathComponent(id.uuidString) }
    static func claudeHasSession(_ id: UUID, path: String) -> Bool { FileManager.default.fileExists(atPath: claudeTranscript(id, path: path).path) }
}

enum EventLog {
    static func log(_ category: String, _ message: String) {}
}

enum UsageLog {
    struct Observation {
        let pool: String
        let kind: String
        let remaining: Int
        let total: Int?
        let resetAt: Date?
    }
    static var pools = Set<String>()
    static func record(_ rows: [Observation], at: Date) {
        pools.formUnion(rows.map(\.pool))
    }
}
