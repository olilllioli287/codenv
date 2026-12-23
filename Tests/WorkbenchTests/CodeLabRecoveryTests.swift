import XCTest
@testable import Workbench

/// 12/22 第二輪審查 6 區第 1 條：兩個練習聊天室開同一個檔，復原副本要各自一份，互相不刪、不蓋。
final class CodeLabRecoveryTests: XCTestCase {
    private var dir: URL!
    private let path = "/practice/hw1.cpp"
    private let max = 2_000_000

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("codelab-recovery-\(UUID().uuidString)", isDirectory: true)
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: dir) }

    private func box(_ owner: String) -> CodeLabRecovery { CodeLabRecovery(directory: dir, owner: owner) }
    private func copy(_ text: String, at t: TimeInterval = 1_000, path p: String? = nil) -> CodeLabRecovery.Copy {
        .init(path: p ?? path, text: text, savedAt: Date(timeIntervalSince1970: t), diskModificationDate: nil, diskSize: 3, baseline: "old")
    }

    func testTwoChatsKeepSeparateCopies() throws {
        let a = box("chat-a"), b = box("chat-b")
        try a.write(copy("甲的內容"))
        try b.write(copy("乙的內容", at: 2_000))
        // 乙存檔或丟掉自己的：甲的還在
        try b.removeOwn(for: path)
        XCTAssertEqual(a.candidates(for: path, maxBytes: max).map(\.copy.text), ["甲的內容"])
        // 乙沒有自己的副本時再刪一次，也不能碰到甲的
        try b.removeOwn(for: path)
        XCTAssertTrue(FileManager.default.fileExists(atPath: a.ownURL(for: path).path))
    }

    /// 兩格同時沒存就當掉：重開後兩份都找得到，自己的排前面
    func testBothUnsavedCopiesAreRecoverableAfterCrash() throws {
        try box("chat-a").write(copy("甲", at: 1_000))
        try box("chat-b").write(copy("乙", at: 2_000))
        let a = box("chat-a").candidates(for: path, maxBytes: max)
        XCTAssertEqual(a.map(\.copy.text), ["甲", "乙"])
        XCTAssertEqual(a.map(\.mine), [true, false])
        XCTAssertEqual(box("chat-b").candidates(for: path, maxBytes: max).map(\.copy.text), ["乙", "甲"])
        XCTAssertEqual(box("新聊天室").candidates(for: path, maxBytes: max).map(\.copy.text), ["乙", "甲"], "都不是自己的：新的在前")
    }

    func testCopyClaimedByOpenChatIsNotOffered() throws {
        let a = box("chat-a"), b = box("chat-b")
        try a.write(copy("甲正在打"))
        let claimed: Set<String> = [a.ownURL(for: path).lastPathComponent]
        XCTAssertTrue(b.candidates(for: path, claimed: claimed, maxBytes: max).isEmpty)
        XCTAssertEqual(a.candidates(for: path, claimed: claimed, maxBytes: max).count, 1, "自己的副本一定問得到（網頁當掉重載）")
    }

    /// 舊版的共用副本：讀得到；還原＝搬到自己名下，不會兩邊都沒有
    func testLegacySharedCopyIsOfferedAndAdopted() throws {
        let a = box("chat-a")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        // 舊版實際寫出的格式與檔名
        let legacy = dir.appendingPathComponent(a.legacyURL(for: path).lastPathComponent)
        XCTAssertEqual(legacy.lastPathComponent.count, 64 + 5)
        try Data(#"{"path":"\/practice\/hw1.cpp","savedAt":1797916169288.053,"diskModificationDate":1797916162067.3804,"diskSize":13,"text":"舊版沒存的","baseline":"int main(){}\n"}"#.utf8).write(to: legacy)
        // 自己存檔、刪自己的副本都不能帶走舊的
        try a.removeOwn(for: path)
        let found = try XCTUnwrap(a.candidates(for: path, maxBytes: max).first)
        XCTAssertEqual(found.copy.text, "舊版沒存的")
        XCTAssertFalse(found.mine)
        try a.adopt(found)
        XCTAssertFalse(FileManager.default.fileExists(atPath: legacy.path))
        let own = a.candidates(for: path, maxBytes: max)
        XCTAssertEqual(own.map(\.copy), [found.copy])
        XCTAssertEqual(own.first?.mine, true)
    }

    /// 還原別的聊天室留下的：這裡多一份，原本那份留給原聊天室
    func testRestoringForeignCopyLeavesTheOriginal() throws {
        try box("chat-b").write(copy("乙"))
        let a = box("chat-a")
        try a.adopt(XCTUnwrap(a.candidates(for: path, maxBytes: max).first))
        XCTAssertEqual(a.candidates(for: path, maxBytes: max).filter(\.mine).map(\.copy.text), ["乙"])
        XCTAssertEqual(box("chat-b").candidates(for: path, maxBytes: max).filter(\.mine).map(\.copy.text), ["乙"])
    }

    /// 收到自己名下時寫不進去：來源不能刪
    func testAdoptFailureKeepsSource() throws {
        try box("chat-b").write(copy("乙"))
        let a = box("chat-a")
        let found = try XCTUnwrap(a.candidates(for: path, maxBytes: max).first)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: dir.path)      // 寫不進去
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.path) }
        XCTAssertThrowsError(try a.adopt(found))
        XCTAssertTrue(FileManager.default.fileExists(atPath: found.url.path))
    }

    func testOtherFilesAndBrokenCopiesAreIgnored() throws {
        let a = box("chat-a")
        try a.write(copy("別的檔", path: "/practice/hw2.cpp"))
        try Data("壞掉".utf8).write(to: box("chat-b").ownURL(for: path))
        XCTAssertTrue(a.candidates(for: path, maxBytes: max).isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: box("chat-b").ownURL(for: path).path), "讀不懂的副本不刪")
    }

    /// 還原時舊的那份刪不掉：內容已經收到自己名下，舊的留著，並記進事件紀錄
    func testFailedRemovalKeepsTheCopyAndIsLogged() throws {
        let a = box("chat-a")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let legacy = a.legacyURL(for: path)
        let enc = JSONEncoder(); enc.dateEncodingStrategy = .millisecondsSince1970
        try enc.encode(copy("舊的")).write(to: legacy)
        let found = try XCTUnwrap(a.candidates(for: path, maxBytes: max).first)
        try FileManager.default.setAttributes([.immutable: true], ofItemAtPath: legacy.path)
        defer { try? FileManager.default.setAttributes([.immutable: false], ofItemAtPath: legacy.path) }
        var lines: [String] = []
        let previous = EventLog.testSink
        EventLog.testSink = { lines.append($1) }
        defer { EventLog.testSink = previous }
        XCTAssertNoThrow(try a.adopt(found))
        XCTAssertTrue(FileManager.default.fileExists(atPath: legacy.path))
        XCTAssertEqual(a.candidates(for: path, maxBytes: max).map(\.copy.text), ["舊的", "舊的"])
        XCTAssertEqual(lines.count, 1)
        XCTAssertFalse(lines.contains { $0.contains("hw1") || $0.contains("舊的\"") }, "不記檔名和內容")
    }

    // MARK: 第 3 輪審查：讀不出來的副本不能被新的備份蓋掉

    /// 資料夾列不出來：自己那份照檔名還是找得到；別人那份碰不到但會告訴使用者
    func testUnlistableFolderStillFindsOwnCopy() throws {
        try box("chat-a").write(copy("上次沒存的"))
        try FileManager.default.setAttributes([.posixPermissions: 0o300], ofItemAtPath: dir.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.path) }
        let a = box("chat-a")
        XCTAssertEqual(a.candidates(for: path, maxBytes: max).map(\.copy.text), ["上次沒存的"])
        XCTAssertTrue(a.hasUnreadable)
    }

    /// 自己的副本讀不懂（壞掉、沒權限、太大），或根本沒去找過：新的備份換檔名寫，原本那份一個位元組都不動
    func testUnreadableOwnCopyIsNeverOverwritten() throws {
        let fm = FileManager.default
        for (name, limit) in [("壞掉", max), ("沒權限", max), ("太大", 3), ("沒找過", max)] {
            let file = "/practice/\(name).cpp", first = box("chat-a")
            try first.write(copy("上次沒存的", path: file))
            let old = first.ownURL(for: file)
            if name == "壞掉" { try Data("{壞掉".utf8).write(to: old) }
            let before = try Data(contentsOf: old)
            if name == "沒權限" { try fm.setAttributes([.posixPermissions: 0], ofItemAtPath: old.path) }
            let a = box("chat-a")
            if name != "沒找過" {
                XCTAssertTrue(a.candidates(for: file, maxBytes: limit).isEmpty, name)
                XCTAssertTrue(a.hasUnreadable, name)
            }
            try a.write(copy("新打的 1", path: file))
            try a.write(copy("新打的 2", path: file))
            try fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: old.path)
            XCTAssertEqual(try Data(contentsOf: old), before, name)
            XCTAssertNotEqual(a.ownURL(for: file), old)
            // 重開以後新的那份還問得到；存檔只清自己這份
            XCTAssertTrue(box("chat-a").candidates(for: file, maxBytes: max).map(\.copy.text).contains("新打的 2"), name)
            try a.removeOwn(for: file)
            XCTAssertTrue(fm.fileExists(atPath: old.path), name)
        }
    }

    /// 打開後馬上存檔（還沒寫過新的備份）：清的是自己這次的，不能把讀不懂的那份刪掉
    func testSavingRightAwayKeepsTheUnreadableCopy() throws {
        try box("chat-a").write(copy("上次沒存的"))
        let old = box("chat-a").ownURL(for: path)
        try Data("{壞掉".utf8).write(to: old)
        let a = box("chat-a")
        XCTAssertTrue(a.candidates(for: path, maxBytes: max).isEmpty)
        try a.removeOwn(for: path)
        XCTAssertTrue(FileManager.default.fileExists(atPath: old.path))
    }

    func testReadableOwnCopyKeepsItsName() throws {
        try box("chat-a").write(copy("上次"))
        let a = box("chat-a")
        XCTAssertEqual(a.candidates(for: path, maxBytes: max).count, 1)
        XCTAssertFalse(a.hasUnreadable)
        try a.write(copy("還原後再改"))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir.path).count, 1, "問過的那份可以更新，不會越積越多")
    }
}
