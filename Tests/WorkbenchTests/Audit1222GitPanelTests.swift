import Foundation
import XCTest
@testable import Workbench

/// 12/22 審查第 3、4 條：Git 分頁刷新途中的選取、「相關的 repo」重查次數。都用暫存 repo 跑真的 git。
final class Audit1222GitPanelTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("audit1222-git-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDown() {
        RPShell.onGitForTest = nil
        try? FileManager.default.removeItem(at: root)
    }

    private func git(_ args: [String], in dir: URL) throws {
        let r = RPShell.run("/usr/bin/git", ["-c", "user.name=t", "-c", "user.email=t@example.test", "-c", "commit.gpgsign=false",
                                             "-c", "init.defaultBranch=main", "-c", "core.hooksPath=/dev/null"] + args, cwd: dir.path)
        XCTAssertEqual(r.status, 0, "git \(args.joined(separator: " "))")
    }

    private func write(_ text: String, _ name: String, in dir: URL) throws {
        try text.write(to: dir.appendingPathComponent(name), atomically: true, encoding: .utf8)
    }

    private func makeRepo(_ name: String, files: [String] = ["A.swift", "B.swift"]) throws -> URL {
        let dir = root.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try git(["init", "-q"], in: dir)
        for f in files { try write("1\n", f, in: dir) }
        try git(["add", "--"] + files, in: dir)
        try git(["commit", "-q", "-m", "init \(name)"], in: dir)
        return dir
    }

    @MainActor
    private func spin(_ what: String, timeout: TimeInterval = 15, _ done: () -> Bool) {
        let end = Date().addingTimeInterval(timeout)
        while !done(), Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        XCTAssertTrue(done(), "等不到：\(what)")
    }

    // MARK: 第 3 條

    /// 兩個改過的檔、選了 A、開始刷新（結果要回主執行緒才套用，所以下一行就是「刷新途中」）
    @MainActor
    private func panelRefreshingWithASelected() throws -> (GitPanelModel, a: GitPanelModel.Change, b: GitPanelModel.Change, dir: URL) {
        let dir = try makeRepo("sel")
        try write("2\n", "A.swift", in: dir)
        try write("2\n", "B.swift", in: dir)
        let m = GitPanelModel()
        m.setProject(dir.path)
        spin("第一次讀完") { m.loaded }
        let a = try XCTUnwrap(m.changes.first { $0.path == "A.swift" })
        let b = try XCTUnwrap(m.changes.first { $0.path == "B.swift" })
        m.select(a)
        return (m, a, b, dir)
    }

    @MainActor
    func testSelectingAnotherFileDuringRefreshIsKept() throws {
        let (m, _, b, _) = try panelRefreshingWithASelected()
        m.refresh()
        XCTAssertTrue(m.loading)
        m.select(b)
        spin("刷新完成") { m.loaded }
        XCTAssertEqual(m.selected?.path, "B.swift", "刷新途中點了 B，刷新完不能跳回 A")
        spin("差異是 B 的") { m.diff.contains("B.swift") }
        XCTAssertFalse(m.diff.contains("A.swift"))
    }

    @MainActor
    func testClosingDiffDuringRefreshStaysClosed() throws {
        let (m, _, _, _) = try panelRefreshingWithASelected()
        m.refresh()
        m.selected = nil                       // 差異標題列的 ✕
        spin("刷新完成") { m.loaded }
        XCTAssertNil(m.selected, "刷新途中按 ✕ 關掉的差異不能自己打開")
    }

    @MainActor
    func testNewSelectionSurvivesWhenOldFileDisappeared() throws {
        let (m, _, b, dir) = try panelRefreshingWithASelected()
        try write("1\n", "A.swift", in: dir)   // A 改回原樣：刷新後不在清單裡
        m.refresh()
        m.select(b)
        spin("刷新完成") { m.loaded }
        XCTAssertFalse(m.changes.contains { $0.path == "A.swift" })
        XCTAssertEqual(m.selected?.path, "B.swift", "舊檔不在了，不能把剛點的新檔一起清掉")
    }

    @MainActor
    func testSelectionClearsWhenSelectedFileIsGone() throws {
        let (m, _, _, dir) = try panelRefreshingWithASelected()
        spin("A 的差異") { !m.diff.isEmpty }
        try write("1\n", "A.swift", in: dir)
        m.refresh()
        spin("刷新完成") { m.loaded }
        XCTAssertNil(m.selected)
        XCTAssertEqual(m.diff, "")
    }

    // MARK: 第 4 條

    func testRelatedReposQueriesEachRepoOnce() throws {
        // 一個 repo＋5 個 worktree（都在總指揮資料夾底下），另一個獨立 repo，還有一個從外面加進來的 worktree
        let commander = root.appendingPathComponent("commander", isDirectory: true)
        try FileManager.default.createDirectory(at: commander, withIntermediateDirectories: true)
        let main = try makeRepo("commander/main")
        for i in 1...5 { try git(["worktree", "add", "-q", "-b", "w\(i)", "../w\(i)"], in: main) }
        try git(["worktree", "add", "-q", "-b", "outside", root.appendingPathComponent("outside").path], in: main)
        try write("2\n", "A.swift", in: commander.appendingPathComponent("w3"))
        try write("new\n", "C.swift", in: main)
        _ = try makeRepo("commander/other", files: ["O.txt"])

        let lock = NSLock()
        var statusByDir: [String: Int] = [:], total = 0
        RPShell.onGitForTest = { args, cwd in
            lock.lock(); defer { lock.unlock() }
            total += 1
            if args.contains("status") { statusByDir[cwd, default: 0] += 1 }
        }
        let outside = root.appendingPathComponent("outside").path
        let started = Date()
        let repos = GitPanelModel.discoverRelatedRepos(root: commander.path, extras: [outside])
        let seconds = Date().timeIntervalSince(started)
        RPShell.onGitForTest = nil
        print(String(format: "相關的 repo：git %d 次、%.2f 秒", total, seconds))

        // 內容照舊
        XCTAssertEqual(repos.map(\.name), ["main", "other"])
        let r = try XCTUnwrap(repos.first)
        XCTAssertEqual(r.branch, "main")
        XCTAssertEqual(r.worktrees.count, 7)
        XCTAssertEqual(r.uncommittedCount, 2)
        XCTAssertEqual(r.worktrees.first { $0.branch == "w3" }?.changeCount, 1)
        XCTAssertEqual(r.worktrees.filter(\.isCurrent).map(\.branch), ["main"])
        XCTAssertEqual(r.extraPaths, [outside])
        XCTAssertTrue(r.latestCommit.contains("init commander/main"))
        XCTAssertEqual(repos.last?.extraPaths, [])

        // 每個工作樹只查一次 status，不隨工作樹數平方成長
        XCTAssertEqual(statusByDir.values.max(), 1, "同一個工作樹被重複查：\(statusByDir)")
        XCTAssertEqual(statusByDir.count, 8)
        XCTAssertLessThanOrEqual(total, 8 * 2 + 2 * 2 + 8)      // 候選各 2 次定位＋每個 repo 清單與 log＋每個工作樹 1 次 status
    }
}
