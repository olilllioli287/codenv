import XCTest
@testable import Workbench

final class ProcessScanOwnershipTests: XCTestCase {
    private let home = "/Users/tester"
    private let claudePID: Int32 = 500
    private let t0 = Date(timeIntervalSince1970: 1_700_000_000)

    private func entry(_ pid: Int32, ppid: Int32, comm: String, offset: TimeInterval = 0) -> ProcessScan.Entry {
        ProcessScan.Entry(pid: pid, ppid: ppid, comm: comm, started: t0.addingTimeInterval(offset))
    }

    private func claudeEnv(_ pid: Int32) -> [String] {
        ["PATH=/usr/bin", "CLAUDE_PID=\(pid)"]
    }

    func testTerminalAppWithLoginBlockedEvenWithoutExecutablePath() {
        let terminal = entry(10, ppid: 1, comm: "Terminal")
        let login = entry(20, ppid: 10, comm: "login")
        let zsh = entry(30, ppid: 20, comm: "zsh")
        let agy = entry(40, ppid: 30, comm: "agy")
        let hit = ProcessScan.Hit(entry: agy, command: "agy -p hi", env: claudeEnv(claudePID))

        let result = ProcessScan.resolveOwnership(
            processes: [terminal, login, zsh, agy],
            hits: [hit],
            claudePIDs: [claudePID],
            homeDirectory: home,
            executablePath: { _ in nil }
        )

        XCTAssertTrue(result.isEmpty)
    }

    func testInstalledAppsWithoutLoginAreBlocked() {
        // iTerm (/Applications)
        let iterm = entry(10, ppid: 1, comm: "iTerm2")
        let zsh1 = entry(11, ppid: 10, comm: "zsh")
        let agy1 = entry(12, ppid: 11, comm: "agy")

        // VS Code (/Applications) via helper
        let vscode = entry(20, ppid: 1, comm: "Electron")
        let helper = entry(21, ppid: 20, comm: "Code Helper (Plugin)")
        let zsh2 = entry(22, ppid: 21, comm: "zsh")
        let agy2 = entry(23, ppid: 22, comm: "agy")

        // System Terminal (/System/Applications) without login
        let sysTerm = entry(30, ppid: 1, comm: "Terminal")
        let zsh3 = entry(31, ppid: 30, comm: "zsh")
        let agy3 = entry(32, ppid: 31, comm: "agy")

        // User Applications (~/Applications) without login
        let ghostty = entry(40, ppid: 1, comm: "ghostty")
        let zsh4 = entry(41, ppid: 40, comm: "zsh")
        let agy4 = entry(42, ppid: 41, comm: "agy")

        let paths: [Int32: String] = [
            10: "/Applications/iTerm.app/Contents/MacOS/iTerm2",
            20: "/Applications/Visual Studio Code.app/Contents/MacOS/Electron",
            21: "/Applications/Visual Studio Code.app/Contents/Frameworks/Code Helper (Plugin).app/Contents/MacOS/Code Helper (Plugin)",
            30: "/System/Applications/Utilities/Terminal.app/Contents/MacOS/Terminal",
            40: "\(home)/Applications/Ghostty.app/Contents/MacOS/ghostty"
        ]

        let hits = [
            ProcessScan.Hit(entry: agy1, command: "agy 1", env: claudeEnv(claudePID)),
            ProcessScan.Hit(entry: agy2, command: "agy 2", env: claudeEnv(claudePID)),
            ProcessScan.Hit(entry: agy3, command: "agy 3", env: claudeEnv(claudePID)),
            ProcessScan.Hit(entry: agy4, command: "agy 4", env: claudeEnv(claudePID))
        ]

        let result = ProcessScan.resolveOwnership(
            processes: [iterm, zsh1, agy1, vscode, helper, zsh2, agy2, sysTerm, zsh3, agy3, ghostty, zsh4, agy4],
            hits: hits,
            claudePIDs: [claudePID],
            homeDirectory: home,
            executablePath: { paths[$0] }
        )

        XCTAssertTrue(result.isEmpty)
    }

    func testSessionMultiplexersAndSshAreBlocked() {
        let entries = [
            entry(10, ppid: 1, comm: "tmux: server"),
            entry(11, ppid: 10, comm: "zsh"),
            entry(12, ppid: 11, comm: "agy"),

            entry(20, ppid: 1, comm: "tmux"),
            entry(21, ppid: 20, comm: "agy"),

            entry(30, ppid: 1, comm: "sshd"),
            entry(31, ppid: 30, comm: "sshd-session"),
            entry(32, ppid: 31, comm: "zsh"),
            entry(33, ppid: 32, comm: "agy"),

            entry(40, ppid: 1, comm: "screen"),
            entry(41, ppid: 40, comm: "agy")
        ]
        let hits = [12, 21, 33, 41].map { pid in
            ProcessScan.Hit(entry: entries.first { $0.pid == pid }!, command: "agy", env: claudeEnv(claudePID))
        }

        let result = ProcessScan.resolveOwnership(
            processes: entries,
            hits: hits,
            claudePIDs: [claudePID],
            homeDirectory: home,
            executablePath: { _ in nil }
        )

        XCTAssertTrue(result.isEmpty)
    }

    func testOrphanAgyWithClaudePIDIsAttached() {
        let agy = entry(60, ppid: 1, comm: "agy", offset: 1)
        let hit = ProcessScan.Hit(entry: agy, command: "agy -p task", env: claudeEnv(claudePID))

        let result = ProcessScan.resolveOwnership(
            processes: [agy],
            hits: [hit],
            claudePIDs: [claudePID],
            homeDirectory: home,
            executablePath: { _ in nil }
        )

        XCTAssertEqual(result[claudePID], [ScannedProcess(pid: 60, command: "agy -p task", started: agy.started)])
    }

    func testOrphanWrapperChainReportsOuterHitOnce() {
        let bash = entry(70, ppid: 1, comm: "bash", offset: 1)
        let agyp = entry(71, ppid: 70, comm: "agyp", offset: 2)
        let agy = entry(72, ppid: 71, comm: "agy", offset: 3)

        let hits = [
            ProcessScan.Hit(entry: agyp, command: "agyp -p work", env: claudeEnv(claudePID)),
            ProcessScan.Hit(entry: agy, command: "agy -p work", env: claudeEnv(claudePID))
        ]

        let result = ProcessScan.resolveOwnership(
            processes: [bash, agyp, agy],
            hits: hits,
            claudePIDs: [claudePID],
            homeDirectory: home,
            executablePath: { _ in nil }
        )

        XCTAssertEqual(result[claudePID], [ScannedProcess(pid: 71, command: "agyp -p work", started: agyp.started)])
    }

    func testHomebrewPythonAppAndXcodeToolsDoNotBlockOrphanChain() {
        let brewPython = entry(80, ppid: 1, comm: "Python")
        let agy1 = entry(81, ppid: 80, comm: "agy", offset: 1)

        let xcodeTool = entry(90, ppid: 1, comm: "python3")
        let agy2 = entry(91, ppid: 90, comm: "agy", offset: 2)

        let xcodeFrameworkPython = entry(92, ppid: 1, comm: "Python")
        let agy3 = entry(93, ppid: 92, comm: "agy", offset: 3)

        let paths: [Int32: String] = [
            80: "/opt/homebrew/Cellar/python@3.12/3.12.7/Frameworks/Python.framework/Versions/3.12/Resources/Python.app/Contents/MacOS/Python",
            90: "/Applications/Xcode.app/Contents/Developer/usr/bin/python3",
            92: "/Applications/Xcode.app/Contents/Developer/Library/Frameworks/Python3.framework/Versions/3.9/Resources/Python.app/Contents/MacOS/Python"
        ]
        let hits = [
            ProcessScan.Hit(entry: agy1, command: "agy brew", env: claudeEnv(claudePID)),
            ProcessScan.Hit(entry: agy2, command: "agy xcode1", env: claudeEnv(claudePID)),
            ProcessScan.Hit(entry: agy3, command: "agy xcode2", env: claudeEnv(claudePID))
        ]

        let result = ProcessScan.resolveOwnership(
            processes: [brewPython, agy1, xcodeTool, agy2, xcodeFrameworkPython, agy3],
            hits: hits,
            claudePIDs: [claudePID],
            homeDirectory: home,
            executablePath: { paths[$0] }
        )

        XCTAssertEqual(result[claudePID], [
            ScannedProcess(pid: 81, command: "agy brew", started: agy1.started),
            ScannedProcess(pid: 91, command: "agy xcode1", started: agy2.started),
            ScannedProcess(pid: 93, command: "agy xcode2", started: agy3.started)
        ])
    }

    func testTrueDescendantUnderCodenvAppAttachesWithoutQueryingExecutablePath() {
        let workbench = entry(100, ppid: 1, comm: "Workbench")
        let claude = entry(claudePID, ppid: 100, comm: "claude")
        let bash = entry(501, ppid: claudePID, comm: "bash")
        let agy = entry(502, ppid: 501, comm: "agy", offset: 1)

        var pathLookups = 0
        let result = ProcessScan.resolveOwnership(
            processes: [workbench, claude, bash, agy],
            hits: [ProcessScan.Hit(entry: agy, command: "agy child", env: [])],
            claudePIDs: [claudePID],
            homeDirectory: home,
            executablePath: { pid in
                pathLookups += 1
                return pid == 100 ? "/Applications/codenv.app/Contents/MacOS/Workbench" : nil
            }
        )

        XCTAssertEqual(pathLookups, 0)
        XCTAssertEqual(result[claudePID], [ScannedProcess(pid: 502, command: "agy child", started: agy.started)])
    }

    func testUnknownClaudePIDDoesNotAttachAndSkipsExecutablePathLookup() {
        let agy = entry(600, ppid: 1, comm: "agy")
        var pathLookups = 0

        let result = ProcessScan.resolveOwnership(
            processes: [agy],
            hits: [ProcessScan.Hit(entry: agy, command: "agy stray", env: claudeEnv(9999))],
            claudePIDs: [claudePID],
            homeDirectory: home,
            executablePath: { _ in
                pathLookups += 1
                return nil
            }
        )

        XCTAssertEqual(pathLookups, 0)
        XCTAssertTrue(result.isEmpty)
    }
}
