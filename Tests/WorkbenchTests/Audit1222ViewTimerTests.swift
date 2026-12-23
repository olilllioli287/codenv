import AppKit
import Combine
import SwiftUI
import XCTest
@testable import Workbench

/// 12/22 審查第 2 條：父 View 重畫得比計時器勤，計時器就永遠數不到。用真的 ActivityBlock＋真的 git repo 重現。
final class Audit1222ViewTimerTests: XCTestCase {
    private final class Ticker: ObservableObject { @Published var n = 0 }

    /// 跟 RPWindowsTab 一樣：觀察一個一直在變的東西，每次重畫都重新建立 ActivityBlock
    private struct Parent: View {
        @ObservedObject var ticker: Ticker
        let store: Store
        let activity: SessionActivity
        var body: some View {
            VStack { Text("\(ticker.n)"); ActivityBlock(store: store, activity: activity) }
        }
    }

    @MainActor
    func testGitBranchRefreshesWhileParentKeepsRedrawing() throws {
        NSApplication.shared.setActivationPolicy(.prohibited)
        let tmp = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("audit1222-tick-\(UUID().uuidString.prefix(8))", isDirectory: true)
        let repo = tmp.appendingPathComponent("repo", isDirectory: true)
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        func git(_ args: String...) {
            let r = RPShell.run("/usr/bin/git", ["-c", "user.name=t", "-c", "user.email=t@example.test", "-c", "commit.gpgsign=false",
                                                 "-c", "init.defaultBranch=main", "-c", "core.hooksPath=/dev/null"] + args, cwd: repo.path)
            XCTAssertEqual(r.status, 0, args.joined(separator: " "))
        }
        git("init", "-q")
        git("commit", "-q", "--allow-empty", "-m", "init")

        let store = Store(directory: tmp.appendingPathComponent("state", isDirectory: true))
        let conv = store.createConversation(in: store.addProject(path: repo.path).id)
        store.show(conv.id)
        let activity = SessionActivity()

        let oldInterval = ActivityBlock.gitRefreshInterval, oldActive = ActivityBlock.isAppActive
        ActivityBlock.gitRefreshInterval = 1
        ActivityBlock.isAppActive = { true }
        defer { ActivityBlock.gitRefreshInterval = oldInterval; ActivityBlock.isAppActive = oldActive }

        let ticker = Ticker()
        let host = NSHostingView(rootView: Parent(ticker: ticker, store: store, activity: activity).frame(width: 300))
        let win = NSWindow(contentRect: NSRect(x: -20000, y: -20000, width: 300, height: 200), styleMask: [.borderless], backing: .buffered, defer: false)
        win.isReleasedWhenClosed = false
        win.contentView = host
        win.orderBack(nil)
        let redraw = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { _ in ticker.n += 1 }
        defer { redraw.invalidate(); win.contentView = nil; win.close() }

        func spin(_ seconds: TimeInterval, until done: () -> Bool) {
            let end = Date().addingTimeInterval(seconds)
            while !done(), Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
        }
        func branch() -> String? { (activity.git[repo.path] ?? nil)?.branch }
        spin(5) { branch() == "main" }
        XCTAssertEqual(branch(), "main", "前提：剛出現時就查過一次")

        // 先確定父 View 已經連續重畫超過兩個計時週期，再切分支：不是靠重畫前那一次剛好觸發
        let start = ticker.n
        spin(10) { ticker.n >= start + 10 }
        XCTAssertGreaterThanOrEqual(ticker.n, start + 10, "前提：父 View 一直在重畫")
        XCTAssertEqual(branch(), "main")

        git("switch", "-q", "-c", "other")
        spin(8) { branch() == "other" }
        XCTAssertEqual(branch(), "other", "在外面切了分支，計時器應該在幾秒內更新（週期 1 秒、父 View 每 0.25 秒重畫）")
    }
}
