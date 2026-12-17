import Foundation

struct ClaudeAccount: Codable, Identifiable, Equatable {
    struct Node: Codable, Equatable {
        let device: UInt64
        let inode: UInt64
    }
    struct Link: Codable, Equatable {
        let device: UInt64
        let inode: UInt64
        let target: String
    }
    struct RootIdentity: Codable, Equatable {
        let parent, root, projects: Node
        var links: [String: Link]
    }
    let id: UUID
    var name: String
    let configDirectory: String
    var rootIdentity: RootIdentity?
    var disabled = false
}

extension ClaudeAccount {
    // 單筆登記損壞時保留 UUID 與綁定，讓管理器停用，避免整份 state 被舊備份取代。
    init(from decoder: Decoder) throws {
        let box = try decoder.container(keyedBy: CodingKeys.self)
        id = try box.decode(UUID.self, forKey: .id)
        name = (try? box.decode(String.self, forKey: .name)) ?? "未命名"
        configDirectory = (try? box.decode(String.self, forKey: .configDirectory)) ?? ""
        rootIdentity = try? box.decode(RootIdentity.self, forKey: .rootIdentity)
        disabled = (try? box.decode(Bool.self, forKey: .disabled)) ?? true
    }
}

struct ClaudeBlock: LocalizedError {
    let errorDescription: String?
    let disable: Bool
    let pendingProbe: Bool
    /// 只拒絕這次送出，不結束進行中的工作。
    let keepRunning: Bool
    init(_ message: String, disable: Bool = false, pendingProbe: Bool = false, keepRunning: Bool = false) {
        errorDescription = message
        self.disable = disable
        self.pendingProbe = pendingProbe
        self.keepRunning = keepRunning
    }
}
