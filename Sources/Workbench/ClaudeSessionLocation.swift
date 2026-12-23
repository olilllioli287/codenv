import Foundation

extension ClaudeEnvironment {
    static func projectSlug(_ path: String) -> String {
        // 官方 CLI（JS）以 UTF-16 單元逐一替換：非 ASCII 英數一律換成 "-"，所以 emoji 等兩單元字元會變成 "--"（12/16 真 CLI 實測）。
        let units = path.utf16.map { u -> UInt8 in
            (u < 128 && (UInt8(u) >= 48 && UInt8(u) <= 57 || UInt8(u) >= 65 && UInt8(u) <= 90 || UInt8(u) >= 97 && UInt8(u) <= 122)) ? UInt8(u) : 45
        }
        guard units.count > 200 else { return String(decoding: units, as: UTF8.self) }
        // CLI 以原始路徑的 UTF-16 單元做 JS 32 位元有號雜湊。
        let hash = path.utf16.reduce(Int32.zero) { ($0 &* 31) &+ Int32($1) }
        return String(decoding: units.prefix(200), as: UTF8.self) + "-" + String(hash.magnitude, radix: 36)
    }

    func transcript(_ session: UUID) -> URL {
        Self.transcript(session, root: root, cwd: cwd)
    }

    static func transcript(_ session: UUID, root: String, cwd: String) -> URL {
        let slug = projectSlug(cwd)
        return URL(fileURLWithPath: root).appendingPathComponent("projects/\(slug)/\(session.uuidString.lowercased()).jsonl")
    }

    func hasHistory(_ session: UUID) throws -> Bool {
        let expected = transcript(session)
        let fm = FileManager.default
        let dirs: [URL]
        do {
            dirs = try fm.contentsOfDirectory(at: URL(fileURLWithPath: root + "/projects"), includingPropertiesForKeys: [.isDirectoryKey])
        } catch CocoaError.fileReadNoSuchFile { return false }
        let matches = try dirs.filter { dir in
            guard try dir.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true else { return false }
            return fm.fileExists(atPath: dir.appendingPathComponent(expected.lastPathComponent).path)
        }
        if matches.isEmpty { return false }
        guard matches.count == 1, matches[0].path == expected.deletingLastPathComponent().path,
              try expected.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
            throw ClaudeBlock("歷史位置不唯一或工作目錄不符")
        }
        return true
    }
}

extension Store {
    @discardableResult func markClaudeHistory(_ id: UUID, account: UUID, session: UUID) -> Bool {
        guard let i = conversations.firstIndex(where: { $0.id == id }),
              conversations[i].claudeAccountID == account, conversations[i].claudeSession == session else { return false }
        if conversations[i].claudeHistoryExpected == true { return true }
        guard let url = try? accountTranscript(conversations[i]),
              let info = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              info.isRegularFile == true, (info.fileSize ?? 0) > 0 else { return false }
        conversations[i].claudeHistoryExpected = true
        guard saveNow() else {
            conversations[i].claudeHistoryExpected = nil
            return false
        }
        return true
    }

    func accountTranscript(_ c: Conversation, leaving: Bool = false) throws -> URL {
        let cwd = workingDirectory(for: c)
        guard let id = c.claudeAccountID else { return Self.claudeTranscript(c.claudeSession, path: cwd) }
        let matches = claudeAccounts.filter { $0.id == id }
        guard matches.count == 1 else { throw ClaudeBlock("帳號未登記或重複") }
        return try ClaudeEnvironment.historyURL(matches[0], cwd: cwd, session: c.claudeSession, allowDisabled: leaving)
    }
}
