import XCTest
@testable import Workbench

/// 沙盒聊天室寫看板時，備份或看板本身是捷徑：不讀、不抄、不動捷徑指到的檔
final class ScopedBoardLinkTests: XCTestCase {
    private var dir: URL!
    private var file: URL { dir.appendingPathComponent("collab.json") }
    private var outside: URL { dir.appendingPathComponent("外面/other.json") }

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("scoped-link-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: outside.deletingLastPathComponent(), withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: dir) }

    private func board(_ n: Int, _ text: String) -> [String: Any] {
        ["items": (0..<n).map { ["id": "i\($0)", "col": "locked", "text": text] }, "goals": [[String: Any]](), "findings": [[String: Any]]()]
    }
    private func put(_ o: [String: Any], _ url: URL) throws { try JSONSerialization.data(withJSONObject: o, options: .sortedKeys).write(to: url) }
    private func texts(_ url: URL) -> [String]? {
        guard let d = try? Data(contentsOf: url), let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return nil }
        return (o["items"] as? [[String: Any]])?.compactMap { $0["text"] as? String }
    }
    private func write(_ o: [String: Any]) -> [String: Any] {
        ScopedBoard.write(data: o, rev: ScopedBoard.read(file: file)["rev"] as? String ?? "", file: file)
    }
    private func bak(_ n: Int) -> URL { URL(fileURLWithPath: file.path + ".bak" + (n == 0 ? "" : ".\(n)")) }
    private func isLink(_ url: URL) -> Bool { UnattendedPathGuard.isSymlinkPath(url) }

    /// 外面那份比較大（會擋住備份）、比較小（會被往後搬進 .bak.1）都要試
    func testLinkedBackupIsReplacedByARealOneAndItsTargetIsUntouched() throws {
        for count in [20, 1] {
            for n in 0..<5 { try? FileManager.default.removeItem(at: bak(n)) }
            try put(board(3, "舊的"), file)
            try put(board(count, "外部內容"), outside)
            let before = try Data(contentsOf: outside)
            try FileManager.default.createSymbolicLink(at: bak(0), withDestinationURL: outside)
            XCTAssertEqual(write(board(3, "新的"))["ok"] as? Bool, true, "\(count)")
            XCTAssertFalse(isLink(bak(0)), "\(count)")
            XCTAssertEqual(texts(bak(0)), ["舊的", "舊的", "舊的"], "備份要是真的上一版：\(count)")
            XCTAssertFalse(FileManager.default.fileExists(atPath: bak(1).path), "外面的內容不能搬進來：\(count)")
            XCTAssertEqual(try Data(contentsOf: outside), before, "\(count)")
            XCTAssertEqual(texts(file), ["新的", "新的", "新的"], "\(count)")
        }
    }

    /// 比較舊的那幾格是捷徑：一樣不讀，後面的真備份照常往後搬
    func testLinkedOlderBackupIsNotCopiedFurther() throws {
        try put(board(3, "現在"), file)
        try put(board(3, "上一版"), bak(0))
        try put(board(3, "外部內容"), outside)
        try FileManager.default.createSymbolicLink(at: bak(1), withDestinationURL: outside)
        XCTAssertEqual(write(board(3, "新的"))["ok"] as? Bool, true)
        XCTAssertEqual([0, 1].map { texts(bak($0))?.first }, ["現在", "上一版"])
        XCTAssertFalse(isLink(bak(1)))
        XCTAssertFalse(FileManager.default.fileExists(atPath: bak(2).path))
        XCTAssertEqual(texts(outside)?.first, "外部內容")
    }

    /// 看板本身是捷徑：跟 App 自己改看板一樣，不寫；捷徑留著、外面的內容不抄進備份
    func testLinkedBoardIsRefused() throws {
        try put(board(3, "外部內容"), outside)
        try FileManager.default.createSymbolicLink(at: file, withDestinationURL: outside)
        let r = write(board(3, "新的"))
        XCTAssertEqual(r["ok"] as? Bool, false)
        XCTAssertTrue((r["error"] as? String)?.contains("捷徑") == true, "\(r)")
        XCTAssertTrue(isLink(file))
        XCTAssertEqual(texts(outside)?.first, "外部內容")
        XCTAssertFalse(FileManager.default.fileExists(atPath: bak(0).path))
    }

    /// 捷徑（指到的檔讀得到也一樣）、別人的檔：不把內容交給沙盒聊天室，也不寫
    func testReadingALinkOrSomeoneElsesFileIsRefused() throws {
        try put(board(1, "外部內容"), outside)
        try FileManager.default.createSymbolicLink(at: file, withDestinationURL: outside)
        var r = ScopedBoard.read(file: file)
        XCTAssertEqual(r["ok"] as? Bool, false)
        XCTAssertNil(r["data"])
        XCTAssertTrue((r["error"] as? String)?.contains("捷徑") == true, "\(r)")
        try FileManager.default.removeItem(at: file)
        try put(board(1, "別人的"), file)
        let given = try XCTUnwrap(ScopedBoard.read(file: file)["rev"] as? String), before = try Data(contentsOf: file)
        r = ScopedBoard.read(file: file, owner: geteuid() + 1)
        XCTAssertEqual(r["ok"] as? Bool, false)
        XCTAssertNil(r["data"])
        XCTAssertTrue((r["error"] as? String)?.contains("別人") == true, "\(r)")
        XCTAssertEqual(ScopedBoard.write(data: board(1, "改"), rev: given, file: file, owner: geteuid() + 1)["ok"] as? Bool, false)
        XCTAssertEqual(try Data(contentsOf: file), before)
    }

    /// 看板是管道（直接是、或捷徑指到）：馬上報錯，不能拿著鎖一直等
    func testReadingAPipeDoesNotHang() throws {
        let pipe = dir.appendingPathComponent("管道")
        XCTAssertEqual(mkfifo(pipe.path, 0o600), 0)
        for link in [false, true] {
            if link { try FileManager.default.createSymbolicLink(at: file, withDestinationURL: pipe) } else { XCTAssertEqual(mkfifo(file.path, 0o600), 0) }
            let url = file, finished = expectation(description: "\(link)")
            var r: [String: Any] = [:]
            DispatchQueue.global().async { r = ScopedBoard.read(file: url); finished.fulfill() }
            let done = XCTWaiter.wait(for: [finished], timeout: 3)
            if done != .completed {     // 卡住了：從另一頭打開再關掉，讓它放開
                let fd = Darwin.open(link ? pipe.path : file.path, O_WRONLY | O_NONBLOCK)
                if fd >= 0 { close(fd) }
                _ = XCTWaiter.wait(for: [finished], timeout: 3)
            }
            XCTAssertEqual(done, .completed, "\(link)")
            XCTAssertEqual(r["ok"] as? Bool, false, "\(link)")
            try FileManager.default.removeItem(at: file)
        }
    }

    /// 鎖檔不是一般檔：讀寫都回錯誤，不動看板
    func testOddLockFileIsRefused() throws {
        try put(board(1, "原本"), file)
        XCTAssertEqual(mkfifo(file.path + ".lock", 0o600), 0)
        XCTAssertEqual(ScopedBoard.read(file: file)["ok"] as? Bool, false)
        XCTAssertEqual(ScopedBoard.write(data: board(1, "改"), rev: "", file: file)["ok"] as? Bool, false)
        XCTAssertEqual(texts(file), ["原本"])
    }

    /// 指到的檔不在：要說出來，不能回一份空看板
    func testReadingADanglingBoardIsAnError() throws {
        try FileManager.default.createSymbolicLink(at: file, withDestinationURL: outside)
        XCTAssertEqual(ScopedBoard.read(file: file)["ok"] as? Bool, false)
        try FileManager.default.removeItem(at: file)
        XCTAssertEqual(ScopedBoard.read(file: file)["ok"] as? Bool, true, "還沒有看板是正常的")
    }

    /// 等鎖的時候看板被換成捷徑（外面那份內容一樣，版號對得上）：拿到鎖後要再看一次
    func testBoardSwappedForALinkWhileWaitingForTheLock() throws {
        try put(board(3, "舊的"), file)
        let given = try XCTUnwrap(ScopedBoard.read(file: file)["rev"] as? String)
        let fd = Darwin.open(file.path + ".lock", O_CREAT | O_RDWR, 0o600)
        XCTAssertEqual(flock(fd, LOCK_EX), 0)
        let new = board(3, "新的"), url = file, finished = expectation(description: "寫完")
        var r: [String: Any] = [:]
        DispatchQueue.global().async { r = ScopedBoard.write(data: new, rev: given, file: url); finished.fulfill() }
        usleep(200_000)
        try FileManager.default.moveItem(at: file, to: outside)
        try FileManager.default.createSymbolicLink(at: file, withDestinationURL: outside)
        close(fd)
        wait(for: [finished], timeout: 10)
        XCTAssertEqual(r["ok"] as? Bool, false, "\(r)")
        XCTAssertTrue(isLink(file))
        XCTAssertEqual(texts(outside)?.first, "舊的")
        XCTAssertFalse(FileManager.default.fileExists(atPath: bak(0).path))
    }

    /// 看板資料夾裡被放了同名的鎖或暫存檔捷徑：不能跟著寫出去
    func testPlantedLinksAreNeverFollowed() throws {
        try put(board(3, "舊的"), file)
        try put(board(1, "別動我"), outside)
        try FileManager.default.createSymbolicLink(at: dir.appendingPathComponent(".collab.\(getpid()).scoped.tmp"), withDestinationURL: outside)
        XCTAssertEqual(write(board(3, "新的"))["ok"] as? Bool, true)
        XCTAssertEqual(texts(outside), ["別動我"])
        let lock = URL(fileURLWithPath: file.path + ".lock"), elsewhere = dir.appendingPathComponent("不存在的鎖")
        try FileManager.default.removeItem(at: lock)
        try FileManager.default.createSymbolicLink(at: lock, withDestinationURL: elsewhere)
        XCTAssertEqual(ScopedBoard.write(data: board(3, "再改"), rev: "", file: file)["ok"] as? Bool, false)
        XCTAssertFalse(FileManager.default.fileExists(atPath: elsewhere.path))
        XCTAssertEqual(texts(file)?.first, "新的")
    }

    /// 安全讀取沒有大小上限：比沙盒看板上限（6 MB）大的備份也讀得到，防縮水的比較才算得進去
    func testBackupLargerThanTheBoardLimitStillCounts() throws {
        try put(board(3, "現在"), file)
        try put(board(4, String(repeating: "字", count: 800_000)), bak(0))
        let before = try Data(contentsOf: bak(0))
        XCTAssertGreaterThan(before.count, 6_000_000)
        XCTAssertEqual(write(board(3, "新的"))["ok"] as? Bool, true)
        XCTAssertEqual(try Data(contentsOf: bak(0)), before, "備份比較完整，不能換掉")
    }

    /// 沒有捷徑時照舊：保留五份、由新到舊
    func testNormalRotationIsUnchanged() throws {
        try put(board(3, "0"), file)
        for n in 1...6 { XCTAssertEqual(write(board(3, "\(n)"))["ok"] as? Bool, true) }
        XCTAssertEqual((0..<5).map { texts(bak($0))?.first }, ["5", "4", "3", "2", "1"])
    }
}
