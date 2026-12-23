import CryptoKit
import Darwin
import Foundation
import XCTest
@testable import Workbench

final class DataFolderMigrationTests: XCTestCase {
    private var tempRoots: [URL] = []

    override func tearDownWithError() throws {
        for root in tempRoots {
            try? FileManager.default.removeItem(at: root)
        }
        tempRoots.removeAll()
        try super.tearDownWithError()
    }

    private func makeTempRoot(prefix: String = "migration-test") throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let resolved = dir.resolvingSymlinksInPath()
        tempRoots.append(resolved)
        return resolved
    }

    private func sha256Hex(of url: URL) throws -> String {
        let data = try Data(contentsOf: url)
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private func recursiveFileHashes(in root: URL) throws -> [String: String] {
        let fm = FileManager.default
        let base = UsageSnapshotWriter.canonicalDirectoryPath(root)
        let prefix = base.hasSuffix("/") ? base : base + "/"
        var result: [String: String] = [:]
        guard let enumerator = fm.enumerator(
            at: URL(fileURLWithPath: base, isDirectory: true),
            includingPropertiesForKeys: [.isRegularFileKey, .isDirectoryKey],
            options: []
        ) else {
            return result
        }
        for case let itemURL as URL in enumerator {
            let values = try itemURL.resourceValues(forKeys: [.isRegularFileKey])
            if values.isRegularFile == true {
                let canonicalItem = UsageSnapshotWriter.canonicalDirectoryPath(itemURL)
                XCTAssertTrue(canonicalItem.hasPrefix(prefix), "列舉路徑應位於根目錄內：\(canonicalItem)")
                let rel = String(canonicalItem.dropFirst(prefix.count))
                result[rel] = try sha256Hex(of: itemURL)
            }
        }
        return result
    }

    private func readSymlinkRawDestination(_ url: URL) -> String? {
        var buf = [CChar](repeating: 0, count: Int(PATH_MAX) + 1)
        let len = Darwin.readlink(url.path, &buf, Int(PATH_MAX))
        guard len >= 0 else { return nil }
        buf[len] = 0
        return String(cString: buf)
    }

    private func populateSampleLegacyTree(at legacyDir: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: legacyDir, withIntermediateDirectories: true)
        let files: [(String, Data)] = [
            ("state.json", Data(#"{"sessions":[{"title":"Demo"}],"version":1}"#.utf8)),
            ("collab.json", Data(#"{"goals":[],"items":[]}"#.utf8)),
            ("browser/token", Data("tok-sample-123456".utf8)),
            ("transcripts/測試紀錄.md", Data("# 紀錄\n第一行\n第二行\n".utf8)),
            ("carry/nested/blob.bin", Data([0x00, 0xFF, 0x10, 0x42, 0x7F, 0x80])),
        ]
        for (rel, data) in files {
            let fileURL = legacyDir.appendingPathComponent(rel)
            try fm.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: fileURL)
        }
        try fm.createDirectory(at: legacyDir.appendingPathComponent("empty-subdir", isDirectory: true), withIntermediateDirectories: true)
    }

    // MARK: - 1. 正常遷移：整棵檔案樹逐檔 SHA-256 一致、舊名為相對符號連結、再次執行冪等

    func testNormalMigrationPreservesTreeSHA256CreatesRelativeSymlinkAndIsIdempotent() throws {
        let appSupport = try makeTempRoot(prefix: "app-support-normal")
        let legacyDir = appSupport.appendingPathComponent("AI 工作台", isDirectory: true)
        let newDir = appSupport.appendingPathComponent("NewFolderForTest", isDirectory: true)
        try populateSampleLegacyTree(at: legacyDir)

        let hashesBefore = try recursiveFileHashes(in: legacyDir)
        XCTAssertEqual(hashesBefore.count, 5)

        let first = DataFolderMigration.migrate(
            appSupportRoot: appSupport,
            configuredFolderName: "NewFolderForTest",
            isPublic: false,
            isUnitTest: false,
            hasStateDir: false
        )
        XCTAssertEqual(first.status, .migrated)
        XCTAssertEqual(first.effectiveFolderName, "NewFolderForTest")
        XCTAssertFalse(first.needsUserWarning)

        // 新目錄是真目錄，整棵檔案樹逐檔 sha256 與遷移前完全一致（含空子目錄）
        XCTAssertEqual(DataFolderMigration.FileSystemOps.live.entryKind(newDir), .directory)
        let hashesAfter = try recursiveFileHashes(in: newDir)
        XCTAssertEqual(hashesAfter, hashesBefore)
        var isEmptySubDir: ObjCBool = false
        XCTAssertTrue(FileManager.default.fileExists(atPath: newDir.appendingPathComponent("empty-subdir").path, isDirectory: &isEmptySubDir))
        XCTAssertTrue(isEmptySubDir.boolValue)

        // 舊名變成相對符號連結（目標僅寫資料夾名，不含斜線）
        XCTAssertEqual(readSymlinkRawDestination(legacyDir), "NewFolderForTest")
        XCTAssertEqual(try recursiveFileHashes(in: legacyDir), hashesBefore)

        // 再跑一次遷移：冪等、無任何變動
        let second = DataFolderMigration.migrate(
            appSupportRoot: appSupport,
            configuredFolderName: "NewFolderForTest",
            isPublic: false,
            isUnitTest: false,
            hasStateDir: false
        )
        XCTAssertEqual(second.status, .alreadyMigrated)
        XCTAssertEqual(second.effectiveFolderName, "NewFolderForTest")
        XCTAssertFalse(second.needsUserWarning)
        XCTAssertEqual(readSymlinkRawDestination(legacyDir), "NewFolderForTest")
        XCTAssertEqual(try recursiveFileHashes(in: newDir), hashesBefore)
    }

    // MARK: - 2. 已遷移情境（相對與絕對符號連結）

    func testAlreadyMigratedRecognizesBothRelativeAndAbsoluteSymlink() throws {
        // 相對符號連結
        let rootRel = try makeTempRoot(prefix: "already-rel")
        let newRel = rootRel.appendingPathComponent("NewFolderForTest", isDirectory: true)
        let oldRel = rootRel.appendingPathComponent("AI 工作台", isDirectory: true)
        try populateSampleLegacyTree(at: newRel)
        try FileManager.default.createSymbolicLink(atPath: oldRel.path, withDestinationPath: "NewFolderForTest")

        let resRel = DataFolderMigration.migrate(
            appSupportRoot: rootRel,
            configuredFolderName: "NewFolderForTest",
            isPublic: false,
            isUnitTest: false,
            hasStateDir: false
        )
        XCTAssertEqual(resRel.status, .alreadyMigrated)
        XCTAssertEqual(resRel.effectiveFolderName, "NewFolderForTest")
        XCTAssertFalse(resRel.needsUserWarning)
        XCTAssertEqual(readSymlinkRawDestination(oldRel), "NewFolderForTest")

        // 絕對符號連結
        let rootAbs = try makeTempRoot(prefix: "already-abs")
        let newAbs = rootAbs.appendingPathComponent("NewFolderForTest", isDirectory: true)
        let oldAbs = rootAbs.appendingPathComponent("AI 工作台", isDirectory: true)
        try populateSampleLegacyTree(at: newAbs)
        try FileManager.default.createSymbolicLink(at: oldAbs, withDestinationURL: newAbs)

        let resAbs = DataFolderMigration.migrate(
            appSupportRoot: rootAbs,
            configuredFolderName: "NewFolderForTest",
            isPublic: false,
            isUnitTest: false,
            hasStateDir: false
        )
        XCTAssertEqual(resAbs.status, .alreadyMigrated)
        XCTAssertEqual(resAbs.effectiveFolderName, "NewFolderForTest")
        XCTAssertFalse(resAbs.needsUserWarning)
        XCTAssertEqual(readSymlinkRawDestination(oldAbs), newAbs.path)
    }

    // MARK: - 3. 兩邊都是真目錄（資料分裂）

    func testSplitBrainNeverMergesOrModifiesFilesAndChoosesCorrectEffectiveFolder() throws {
        // 情境 A：兩邊都有同大小的 state.json → 沿用舊名並警告（含選用結果與原因）
        let rootBoth = try makeTempRoot(prefix: "split-both")
        let oldBoth = rootBoth.appendingPathComponent("AI 工作台", isDirectory: true)
        let newBoth = rootBoth.appendingPathComponent("NewFolderForTest", isDirectory: true)
        try FileManager.default.createDirectory(at: oldBoth, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: newBoth, withIntermediateDirectories: true)
        try Data("old-state".utf8).write(to: oldBoth.appendingPathComponent("state.json"))
        try Data("new-state".utf8).write(to: newBoth.appendingPathComponent("state.json"))
        let oldBothBefore = try recursiveFileHashes(in: oldBoth)
        let newBothBefore = try recursiveFileHashes(in: newBoth)

        let resBoth = DataFolderMigration.migrate(
            appSupportRoot: rootBoth,
            configuredFolderName: "NewFolderForTest",
            isPublic: false,
            isUnitTest: false,
            hasStateDir: false
        )
        XCTAssertEqual(resBoth.status, .splitBrain)
        XCTAssertEqual(resBoth.effectiveFolderName, "AI 工作台")
        XCTAssertTrue(resBoth.needsUserWarning)
        XCTAssertTrue(resBoth.userWarningMessage?.contains("AI 工作台") == true)
        XCTAssertTrue(resBoth.userWarningMessage?.contains("相同") == true)
        XCTAssertEqual(try recursiveFileHashes(in: oldBoth), oldBothBefore)
        XCTAssertEqual(try recursiveFileHashes(in: newBoth), newBothBefore)

        // 情境 B：兩邊都沒有 state.json → 沿用舊名並警告
        let rootNeither = try makeTempRoot(prefix: "split-neither")
        let oldNeither = rootNeither.appendingPathComponent("AI 工作台", isDirectory: true)
        let newNeither = rootNeither.appendingPathComponent("NewFolderForTest", isDirectory: true)
        try FileManager.default.createDirectory(at: oldNeither, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: newNeither, withIntermediateDirectories: true)
        try Data("old-note".utf8).write(to: oldNeither.appendingPathComponent("note.txt"))

        let resNeither = DataFolderMigration.migrate(
            appSupportRoot: rootNeither,
            configuredFolderName: "NewFolderForTest",
            isPublic: false,
            isUnitTest: false,
            hasStateDir: false
        )
        XCTAssertEqual(resNeither.status, .splitBrain)
        XCTAssertEqual(resNeither.effectiveFolderName, "AI 工作台")
        XCTAssertTrue(resNeither.needsUserWarning)
        XCTAssertTrue(resNeither.userWarningMessage?.contains("AI 工作台") == true)
        XCTAssertTrue(resNeither.userWarningMessage?.contains("皆無 state.json") == true)

        // 情境 C：只有新資料夾有 state.json → 沿用新資料夾並警告，不動舊資料夾
        let rootNewOnly = try makeTempRoot(prefix: "split-new-only")
        let oldNewOnly = rootNewOnly.appendingPathComponent("AI 工作台", isDirectory: true)
        let newNewOnly = rootNewOnly.appendingPathComponent("NewFolderForTest", isDirectory: true)
        try FileManager.default.createDirectory(at: oldNewOnly, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: newNewOnly, withIntermediateDirectories: true)
        try Data("legacy-leftover".utf8).write(to: oldNewOnly.appendingPathComponent("leftover.txt"))
        try Data("new-state".utf8).write(to: newNewOnly.appendingPathComponent("state.json"))

        let resNewOnly = DataFolderMigration.migrate(
            appSupportRoot: rootNewOnly,
            configuredFolderName: "NewFolderForTest",
            isPublic: false,
            isUnitTest: false,
            hasStateDir: false
        )
        XCTAssertEqual(resNewOnly.status, .splitBrain)
        XCTAssertEqual(resNewOnly.effectiveFolderName, "NewFolderForTest")
        XCTAssertTrue(resNewOnly.needsUserWarning)
        XCTAssertTrue(resNewOnly.userWarningMessage?.contains("NewFolderForTest") == true)
        XCTAssertTrue(FileManager.default.fileExists(atPath: oldNewOnly.appendingPathComponent("leftover.txt").path))
        XCTAssertEqual(DataFolderMigration.FileSystemOps.live.entryKind(oldNewOnly), .directory)
    }

    func testSplitBrainAfterSymlinkFailureAndLegacyRecreatedWithSmallStateChoosesLargerNewFolder() throws {
        let appSupport = try makeTempRoot(prefix: "split-after-symlink-fail")
        let legacyDir = appSupport.appendingPathComponent("AI 工作台", isDirectory: true)
        let newDir = appSupport.appendingPathComponent("NewFolderForTest", isDirectory: true)
        try populateSampleLegacyTree(at: legacyDir)
        // 放一份較大的完整 state.json 在舊目錄中
        let fullState = Data((#"{"sessions":[{"title":"FullHistory","payload":""# + String(repeating: "A", count: 4096) + #""}]}"#).utf8)
        try fullState.write(to: legacyDir.appendingPathComponent("state.json"))
        let fullHashes = try recursiveFileHashes(in: legacyDir)

        // 第一次啟動：rename 成功但建符號連結失敗（模擬舊版或腳本搶先擋住或 EEXIST）
        var failLinkFS = DataFolderMigration.FileSystemOps.live
        failLinkFS.createRelativeSymlink = { _, _ in throw POSIXError(.EEXIST) }
        let first = DataFolderMigration.migrate(
            appSupportRoot: appSupport,
            configuredFolderName: "NewFolderForTest",
            isPublic: false,
            isUnitTest: false,
            hasStateDir: false,
            fs: failLinkFS
        )
        XCTAssertEqual(first.status, .symlinkFailed)
        XCTAssertEqual(first.effectiveFolderName, "NewFolderForTest")
        XCTAssertEqual(try recursiveFileHashes(in: newDir), fullHashes)

        // 舊版或腳本重建了舊名真目錄，並寫入一份極小的空白 state.json
        try FileManager.default.createDirectory(at: legacyDir, withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: legacyDir.appendingPathComponent("state.json"))
        let smallLegacyHashes = try recursiveFileHashes(in: legacyDir)

        // 下次啟動：兩邊都有 state.json，應選位元組較大的完整新名稱資料夾，不動任何檔並警告
        let second = DataFolderMigration.migrate(
            appSupportRoot: appSupport,
            configuredFolderName: "NewFolderForTest",
            isPublic: false,
            isUnitTest: false,
            hasStateDir: false
        )
        XCTAssertEqual(second.status, .splitBrain)
        XCTAssertEqual(second.effectiveFolderName, "NewFolderForTest")
        XCTAssertTrue(second.needsUserWarning)
        XCTAssertTrue(second.userWarningMessage?.contains("NewFolderForTest") == true)
        XCTAssertTrue(second.userWarningMessage?.contains("較大") == true)
        XCTAssertEqual(try recursiveFileHashes(in: newDir), fullHashes)
        XCTAssertEqual(try recursiveFileHashes(in: legacyDir), smallLegacyHashes)
    }

    func testSplitBrainEqualStateSizeChoosesLegacyAndWarnsWithReason() throws {
        let appSupport = try makeTempRoot(prefix: "split-equal-size")
        let oldDir = appSupport.appendingPathComponent("AI 工作台", isDirectory: true)
        let newDir = appSupport.appendingPathComponent("NewFolderForTest", isDirectory: true)
        try FileManager.default.createDirectory(at: oldDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: newDir, withIntermediateDirectories: true)
        let oldData = Data(#"{"v":1,"tag":"old"}"#.utf8)
        let newData = Data(#"{"v":1,"tag":"new"}"#.utf8)
        XCTAssertEqual(oldData.count, newData.count)
        try oldData.write(to: oldDir.appendingPathComponent("state.json"))
        try newData.write(to: newDir.appendingPathComponent("state.json"))
        let oldHashes = try recursiveFileHashes(in: oldDir)
        let newHashes = try recursiveFileHashes(in: newDir)

        let res = DataFolderMigration.migrate(
            appSupportRoot: appSupport,
            configuredFolderName: "NewFolderForTest",
            isPublic: false,
            isUnitTest: false,
            hasStateDir: false
        )
        XCTAssertEqual(res.status, .splitBrain)
        XCTAssertEqual(res.effectiveFolderName, "AI 工作台")
        XCTAssertTrue(res.needsUserWarning)
        XCTAssertTrue(res.userWarningMessage?.contains("AI 工作台") == true)
        XCTAssertTrue(res.userWarningMessage?.contains("相同") == true)
        XCTAssertEqual(try recursiveFileHashes(in: oldDir), oldHashes)
        XCTAssertEqual(try recursiveFileHashes(in: newDir), newHashes)
    }

    func testSplitBrainUnreadableStateSizeFallsBackToLegacy() throws {
        let appSupport = try makeTempRoot(prefix: "split-unreadable-size")
        let oldDir = appSupport.appendingPathComponent("AI 工作台", isDirectory: true)
        let newDir = appSupport.appendingPathComponent("NewFolderForTest", isDirectory: true)
        try FileManager.default.createDirectory(at: oldDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: newDir, withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: oldDir.appendingPathComponent("state.json"))
        try Data(String(repeating: "X", count: 2048).utf8).write(to: newDir.appendingPathComponent("state.json"))
        let oldHashes = try recursiveFileHashes(in: oldDir)
        let newHashes = try recursiveFileHashes(in: newDir)

        var fs = DataFolderMigration.FileSystemOps.live
        fs.fileSize = { _ in nil }

        let res = DataFolderMigration.migrate(
            appSupportRoot: appSupport,
            configuredFolderName: "NewFolderForTest",
            isPublic: false,
            isUnitTest: false,
            hasStateDir: false,
            fs: fs
        )
        XCTAssertEqual(res.status, .splitBrain)
        XCTAssertEqual(res.effectiveFolderName, "AI 工作台")
        XCTAssertTrue(res.needsUserWarning)
        XCTAssertTrue(res.userWarningMessage?.contains("AI 工作台") == true)
        XCTAssertTrue(res.userWarningMessage?.contains("無法讀取") == true)
        XCTAssertEqual(try recursiveFileHashes(in: oldDir), oldHashes)
        XCTAssertEqual(try recursiveFileHashes(in: newDir), newHashes)
    }

    // MARK: - 4. rename 失敗（失敗注入）與重檢確認已被他行程遷好

    func testRenameFailureFallsBackToLegacyAndWarns() throws {
        let appSupport = try makeTempRoot(prefix: "rename-fail")
        let legacyDir = appSupport.appendingPathComponent("AI 工作台", isDirectory: true)
        let newDir = appSupport.appendingPathComponent("NewFolderForTest", isDirectory: true)
        try populateSampleLegacyTree(at: legacyDir)
        let hashesBefore = try recursiveFileHashes(in: legacyDir)

        var fs = DataFolderMigration.FileSystemOps.live
        var symlinkAttempted = false
        fs.renameItem = { _, _ in
            throw POSIXError(.EACCES)
        }
        fs.createRelativeSymlink = { _, _ in
            symlinkAttempted = true
        }

        let res = DataFolderMigration.migrate(
            appSupportRoot: appSupport,
            configuredFolderName: "NewFolderForTest",
            isPublic: false,
            isUnitTest: false,
            hasStateDir: false,
            fs: fs
        )
        XCTAssertEqual(res.status, .renameFailed)
        XCTAssertEqual(res.effectiveFolderName, "AI 工作台")
        XCTAssertTrue(res.needsUserWarning)
        XCTAssertFalse(symlinkAttempted)
        XCTAssertEqual(DataFolderMigration.FileSystemOps.live.entryKind(newDir), .missing)
        XCTAssertEqual(try recursiveFileHashes(in: legacyDir), hashesBefore)
    }

    func testRenameFailureRechecksAndReportsAlreadyMigratedWhenPeerWonRace() throws {
        let appSupport = try makeTempRoot(prefix: "rename-race-peer")
        let legacyDir = appSupport.appendingPathComponent("AI 工作台", isDirectory: true)
        try populateSampleLegacyTree(at: legacyDir)

        let live = DataFolderMigration.FileSystemOps.live
        var fs = live
        fs.renameItem = { src, dst in
            // 模擬別的行程搶先完成 rename + symlink 後，本次 rename 拋出 ENOENT
            try live.renameItem(src, dst)
            try live.createRelativeSymlink(src, dst.lastPathComponent)
            throw POSIXError(.ENOENT)
        }

        let res = DataFolderMigration.migrate(
            appSupportRoot: appSupport,
            configuredFolderName: "NewFolderForTest",
            isPublic: false,
            isUnitTest: false,
            hasStateDir: false,
            fs: fs
        )
        XCTAssertEqual(res.status, .alreadyMigrated)
        XCTAssertEqual(res.effectiveFolderName, "NewFolderForTest")
        XCTAssertFalse(res.needsUserWarning)
    }

    // MARK: - 5. 新資料夾已在且舊名不存在（補建相對符號連結）

    func testNewFolderExistsWithoutLegacyRepairsRelativeSymlink() throws {
        let appSupport = try makeTempRoot(prefix: "repair-symlink")
        let legacyDir = appSupport.appendingPathComponent("AI 工作台", isDirectory: true)
        let newDir = appSupport.appendingPathComponent("NewFolderForTest", isDirectory: true)
        try populateSampleLegacyTree(at: newDir)
        let hashesBefore = try recursiveFileHashes(in: newDir)

        let res = DataFolderMigration.migrate(
            appSupportRoot: appSupport,
            configuredFolderName: "NewFolderForTest",
            isPublic: false,
            isUnitTest: false,
            hasStateDir: false
        )
        XCTAssertEqual(res.status, .repairedSymlink)
        XCTAssertEqual(res.effectiveFolderName, "NewFolderForTest")
        XCTAssertFalse(res.needsUserWarning)
        XCTAssertEqual(readSymlinkRawDestination(legacyDir), "NewFolderForTest")
        XCTAssertEqual(try recursiveFileHashes(in: newDir), hashesBefore)
    }

    // MARK: - 6. rename 成功但建連結失敗（回報錯誤、使用新資料夾、不留空真目錄）

    func testRenameSucceedsButSymlinkFailsUsesNewFolderAndLeavesNoEmptyDir() throws {
        let appSupport = try makeTempRoot(prefix: "symlink-fail")
        let legacyDir = appSupport.appendingPathComponent("AI 工作台", isDirectory: true)
        let newDir = appSupport.appendingPathComponent("NewFolderForTest", isDirectory: true)
        try populateSampleLegacyTree(at: legacyDir)
        let hashesBefore = try recursiveFileHashes(in: legacyDir)

        var fs = DataFolderMigration.FileSystemOps.live
        fs.createRelativeSymlink = { _, _ in
            throw POSIXError(.EPERM)
        }

        let res = DataFolderMigration.migrate(
            appSupportRoot: appSupport,
            configuredFolderName: "NewFolderForTest",
            isPublic: false,
            isUnitTest: false,
            hasStateDir: false,
            fs: fs
        )
        XCTAssertEqual(res.status, .symlinkFailed)
        XCTAssertEqual(res.effectiveFolderName, "NewFolderForTest")
        XCTAssertTrue(res.needsUserWarning)
        // 資料完整在新位置
        XCTAssertEqual(try recursiveFileHashes(in: newDir), hashesBefore)
        // 舊名處不得留下空的真目錄或殘留檔案
        XCTAssertEqual(DataFolderMigration.FileSystemOps.live.entryKind(legacyDir), .missing)
    }

    // MARK: - 7. 全新安裝與異常狀態

    /// 12/22 刻意改變（資料保存審查第 6 條）：原本的預期是「全新安裝什麼都不建」。但 codenv-todo、codenv-browser 寫死舊名，
    /// 第一次執行期間用它們寫看板會建出另一個真的舊名資料夾，之後每次啟動都是資料分裂。改成一開始就建好新資料夾與舊名連結。
    func testFreshInstallCreatesNewFolderAndLegacySymlink() throws {
        let appSupport = try makeTempRoot(prefix: "fresh-install")
        let legacyDir = appSupport.appendingPathComponent("AI 工作台", isDirectory: true)
        let newDir = appSupport.appendingPathComponent("NewFolderForTest", isDirectory: true)

        let res = DataFolderMigration.migrate(
            appSupportRoot: appSupport,
            configuredFolderName: "NewFolderForTest",
            isPublic: false,
            isUnitTest: false,
            hasStateDir: false
        )
        XCTAssertEqual(res.status, .freshInstall)
        XCTAssertEqual(res.effectiveFolderName, "NewFolderForTest")
        XCTAssertFalse(res.needsUserWarning)
        XCTAssertEqual(DataFolderMigration.FileSystemOps.live.entryKind(newDir), .directory)
        XCTAssertEqual(DataFolderMigration.FileSystemOps.live.entryKind(legacyDir), .symlink(destination: "NewFolderForTest"))

        // 連結建不起來：仍用新資料夾、不建假的舊名資料夾，並提醒使用者
        let failRoot = try makeTempRoot(prefix: "fresh-install-link-fail")
        var fs = DataFolderMigration.FileSystemOps.live
        fs.createRelativeSymlink = { _, _ in throw POSIXError(.EPERM) }
        let failed = DataFolderMigration.migrate(
            appSupportRoot: failRoot,
            configuredFolderName: "NewFolderForTest",
            isPublic: false,
            isUnitTest: false,
            hasStateDir: false,
            fs: fs
        )
        XCTAssertEqual(failed.status, .symlinkFailed)
        XCTAssertEqual(failed.effectiveFolderName, "NewFolderForTest")
        XCTAssertTrue(failed.needsUserWarning)
        XCTAssertEqual(DataFolderMigration.FileSystemOps.live.entryKind(failRoot.appendingPathComponent("AI 工作台")), .missing)

        // 連 Application Support 根目錄都不存在時，也不建立它
        let missingRoot = appSupport.appendingPathComponent("missing-parent", isDirectory: true)
        let resMissing = DataFolderMigration.migrate(
            appSupportRoot: missingRoot,
            configuredFolderName: "NewFolderForTest",
            isPublic: false,
            isUnitTest: false,
            hasStateDir: false
        )
        XCTAssertEqual(resMissing.status, .freshInstall)
        XCTAssertFalse(FileManager.default.fileExists(atPath: missingRoot.path))
    }

    func testUnexpectedStatesDoNotModifyDiskAndWarn() throws {
        // 舊名是一般檔案
        let rootFile = try makeTempRoot(prefix: "unexpected-file")
        let legacyFile = rootFile.appendingPathComponent("AI 工作台")
        try Data("not-a-dir".utf8).write(to: legacyFile)
        let resFile = DataFolderMigration.migrate(
            appSupportRoot: rootFile,
            configuredFolderName: "NewFolderForTest",
            isPublic: false,
            isUnitTest: false,
            hasStateDir: false
        )
        XCTAssertEqual(resFile.status, .unexpectedState)
        XCTAssertTrue(resFile.needsUserWarning)
        XCTAssertEqual(try Data(contentsOf: legacyFile), Data("not-a-dir".utf8))

        // 舊名是指向別處的符號連結、新名是真目錄
        let rootElsewhere = try makeTempRoot(prefix: "unexpected-symlink")
        let externalTarget = rootElsewhere.appendingPathComponent("ExternalTarget", isDirectory: true)
        let newDir = rootElsewhere.appendingPathComponent("NewFolderForTest", isDirectory: true)
        let oldLink = rootElsewhere.appendingPathComponent("AI 工作台")
        try FileManager.default.createDirectory(at: externalTarget, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: newDir, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: oldLink, withDestinationURL: externalTarget)

        let resElsewhere = DataFolderMigration.migrate(
            appSupportRoot: rootElsewhere,
            configuredFolderName: "NewFolderForTest",
            isPublic: false,
            isUnitTest: false,
            hasStateDir: false
        )
        XCTAssertEqual(resElsewhere.status, .unexpectedState)
        XCTAssertEqual(resElsewhere.effectiveFolderName, "AI 工作台")
        XCTAssertTrue(resElsewhere.needsUserWarning)
        XCTAssertEqual(readSymlinkRawDestination(oldLink), externalTarget.path)
    }

    func testUnexpectedSymlinkVariantsDoNotModifyDiskAndWarn() throws {
        // 1. 舊名是懸空符號連結（新名不存在）
        let rootDanglingOnly = try makeTempRoot(prefix: "dangling-only")
        let danglingOldOnly = rootDanglingOnly.appendingPathComponent("AI 工作台")
        let missingNew = rootDanglingOnly.appendingPathComponent("NewFolderForTest", isDirectory: true)
        let missingTarget = rootDanglingOnly.appendingPathComponent("does-not-exist-target").path
        try FileManager.default.createSymbolicLink(atPath: danglingOldOnly.path, withDestinationPath: missingTarget)

        let resDanglingOnly = DataFolderMigration.migrate(
            appSupportRoot: rootDanglingOnly,
            configuredFolderName: "NewFolderForTest",
            isPublic: false,
            isUnitTest: false,
            hasStateDir: false
        )
        XCTAssertEqual(resDanglingOnly.status, .unexpectedState)
        XCTAssertEqual(resDanglingOnly.effectiveFolderName, "NewFolderForTest")
        XCTAssertTrue(resDanglingOnly.needsUserWarning)
        XCTAssertEqual(readSymlinkRawDestination(danglingOldOnly), missingTarget)
        XCTAssertEqual(DataFolderMigration.FileSystemOps.live.entryKind(missingNew), .missing)

        // 2. 舊名是懸空符號連結（新名真目錄存在）
        let rootDanglingWithNew = try makeTempRoot(prefix: "dangling-with-new")
        let danglingOld = rootDanglingWithNew.appendingPathComponent("AI 工作台")
        let existingNew = rootDanglingWithNew.appendingPathComponent("NewFolderForTest", isDirectory: true)
        try populateSampleLegacyTree(at: existingNew)
        let existingNewHashes = try recursiveFileHashes(in: existingNew)
        try FileManager.default.createSymbolicLink(atPath: danglingOld.path, withDestinationPath: missingTarget)

        let resDanglingWithNew = DataFolderMigration.migrate(
            appSupportRoot: rootDanglingWithNew,
            configuredFolderName: "NewFolderForTest",
            isPublic: false,
            isUnitTest: false,
            hasStateDir: false
        )
        XCTAssertEqual(resDanglingWithNew.status, .unexpectedState)
        XCTAssertEqual(resDanglingWithNew.effectiveFolderName, "NewFolderForTest")
        XCTAssertTrue(resDanglingWithNew.needsUserWarning)
        XCTAssertEqual(readSymlinkRawDestination(danglingOld), missingTarget)
        XCTAssertEqual(try recursiveFileHashes(in: existingNew), existingNewHashes)

        // 3. 新名稱是符號連結（舊名是真目錄）
        let rootNewSymlink = try makeTempRoot(prefix: "new-is-symlink")
        let oldRealDir = rootNewSymlink.appendingPathComponent("AI 工作台", isDirectory: true)
        let newSymlink = rootNewSymlink.appendingPathComponent("NewFolderForTest")
        let externalForNew = rootNewSymlink.appendingPathComponent("ExternalNewTarget", isDirectory: true)
        try populateSampleLegacyTree(at: oldRealDir)
        try FileManager.default.createDirectory(at: externalForNew, withIntermediateDirectories: true)
        try Data("ext-note".utf8).write(to: externalForNew.appendingPathComponent("note.txt"))
        try FileManager.default.createSymbolicLink(at: newSymlink, withDestinationURL: externalForNew)
        let oldRealHashes = try recursiveFileHashes(in: oldRealDir)
        let extNewHashes = try recursiveFileHashes(in: externalForNew)

        let resNewSymlink = DataFolderMigration.migrate(
            appSupportRoot: rootNewSymlink,
            configuredFolderName: "NewFolderForTest",
            isPublic: false,
            isUnitTest: false,
            hasStateDir: false
        )
        XCTAssertEqual(resNewSymlink.status, .unexpectedState)
        XCTAssertEqual(resNewSymlink.effectiveFolderName, "AI 工作台")
        XCTAssertTrue(resNewSymlink.needsUserWarning)
        XCTAssertEqual(DataFolderMigration.FileSystemOps.live.entryKind(oldRealDir), .directory)
        XCTAssertEqual(readSymlinkRawDestination(newSymlink), externalForNew.path)
        XCTAssertEqual(try recursiveFileHashes(in: oldRealDir), oldRealHashes)
        XCTAssertEqual(try recursiveFileHashes(in: externalForNew), extNewHashes)

        // 4. 新名稱是符號連結（舊名不存在）
        let rootNewSymlinkOnly = try makeTempRoot(prefix: "new-symlink-only")
        let oldMissing = rootNewSymlinkOnly.appendingPathComponent("AI 工作台")
        let newSymlinkOnly = rootNewSymlinkOnly.appendingPathComponent("NewFolderForTest")
        let extOnly = rootNewSymlinkOnly.appendingPathComponent("ExternalOnly", isDirectory: true)
        try FileManager.default.createDirectory(at: extOnly, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: newSymlinkOnly, withDestinationURL: extOnly)

        let resNewSymlinkOnly = DataFolderMigration.migrate(
            appSupportRoot: rootNewSymlinkOnly,
            configuredFolderName: "NewFolderForTest",
            isPublic: false,
            isUnitTest: false,
            hasStateDir: false
        )
        XCTAssertEqual(resNewSymlinkOnly.status, .unexpectedState)
        XCTAssertEqual(resNewSymlinkOnly.effectiveFolderName, "NewFolderForTest")
        XCTAssertTrue(resNewSymlinkOnly.needsUserWarning)
        XCTAssertEqual(DataFolderMigration.FileSystemOps.live.entryKind(oldMissing), .missing)
        XCTAssertEqual(readSymlinkRawDestination(newSymlinkOnly), extOnly.path)

        // 5. 舊名是使用者自己指向其他磁碟路徑的符號連結，且新名稱真目錄存在
        let rootCustomDisk = try makeTempRoot(prefix: "custom-disk-appsupport")
        let separateExternalRoot = try makeTempRoot(prefix: "simulated-external-volume")
        let userCustomTarget = separateExternalRoot.appendingPathComponent("MyCustomWorkbenchData", isDirectory: true)
        let oldCustomLink = rootCustomDisk.appendingPathComponent("AI 工作台")
        let newRealDir = rootCustomDisk.appendingPathComponent("NewFolderForTest", isDirectory: true)
        try populateSampleLegacyTree(at: userCustomTarget)
        try FileManager.default.createDirectory(at: newRealDir, withIntermediateDirectories: true)
        try Data(#"{"other":true}"#.utf8).write(to: newRealDir.appendingPathComponent("state.json"))
        try FileManager.default.createSymbolicLink(at: oldCustomLink, withDestinationURL: userCustomTarget)
        let customTargetHashes = try recursiveFileHashes(in: userCustomTarget)
        let newRealHashes = try recursiveFileHashes(in: newRealDir)

        let resCustomDisk = DataFolderMigration.migrate(
            appSupportRoot: rootCustomDisk,
            configuredFolderName: "NewFolderForTest",
            isPublic: false,
            isUnitTest: false,
            hasStateDir: false
        )
        XCTAssertEqual(resCustomDisk.status, .unexpectedState)
        XCTAssertEqual(resCustomDisk.effectiveFolderName, "AI 工作台")
        XCTAssertTrue(resCustomDisk.needsUserWarning)
        XCTAssertEqual(readSymlinkRawDestination(oldCustomLink), userCustomTarget.path)
        XCTAssertEqual(try recursiveFileHashes(in: userCustomTarget), customTargetHashes)
        XCTAssertEqual(try recursiveFileHashes(in: newRealDir), newRealHashes)
    }

    // MARK: - 7b. 鎖定失敗（fail-closed）不做任何檔案操作

    func testLockFailureIsFailClosedWithoutFileOps() throws {
        // 情境 A：舊名真目錄存在 → 回 .lockFailed、沿用舊名、不執行任何 rename／symlink、檔案原封不動
        let rootLegacyDir = try makeTempRoot(prefix: "lock-fail-legacy-dir")
        let legacyDir = rootLegacyDir.appendingPathComponent("AI 工作台", isDirectory: true)
        let newDir = rootLegacyDir.appendingPathComponent("NewFolderForTest", isDirectory: true)
        try populateSampleLegacyTree(at: legacyDir)
        let hashesBefore = try recursiveFileHashes(in: legacyDir)

        var renameCalls = 0
        var symlinkCalls = 0
        var fs = DataFolderMigration.FileSystemOps.live
        fs.withLock = { _, _ in nil }
        fs.renameItem = { _, _ in renameCalls += 1 }
        fs.createRelativeSymlink = { _, _ in symlinkCalls += 1 }

        let resDir = DataFolderMigration.migrate(
            appSupportRoot: rootLegacyDir,
            configuredFolderName: "NewFolderForTest",
            isPublic: false,
            isUnitTest: false,
            hasStateDir: false,
            fs: fs
        )
        XCTAssertEqual(resDir.status, .lockFailed)
        XCTAssertEqual(resDir.effectiveFolderName, "AI 工作台")
        XCTAssertTrue(resDir.needsUserWarning)
        XCTAssertEqual(renameCalls, 0)
        XCTAssertEqual(symlinkCalls, 0)
        XCTAssertEqual(DataFolderMigration.FileSystemOps.live.entryKind(newDir), .missing)
        XCTAssertEqual(try recursiveFileHashes(in: legacyDir), hashesBefore)

        // 情境 B：舊名是有效符號連結 → 沿用舊名、不做任何檔案操作
        let rootLegacyLink = try makeTempRoot(prefix: "lock-fail-legacy-link")
        let targetDir = rootLegacyLink.appendingPathComponent("NewFolderForTest", isDirectory: true)
        let legacyLink = rootLegacyLink.appendingPathComponent("AI 工作台")
        try FileManager.default.createDirectory(at: targetDir, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: legacyLink.path, withDestinationPath: "NewFolderForTest")

        let resLink = DataFolderMigration.migrate(
            appSupportRoot: rootLegacyLink,
            configuredFolderName: "NewFolderForTest",
            isPublic: false,
            isUnitTest: false,
            hasStateDir: false,
            fs: fs
        )
        XCTAssertEqual(resLink.status, .lockFailed)
        XCTAssertEqual(resLink.effectiveFolderName, "AI 工作台")
        XCTAssertTrue(resLink.needsUserWarning)
        XCTAssertEqual(renameCalls, 0)
        XCTAssertEqual(symlinkCalls, 0)

        // 情境 C：舊名不存在（或為懸空符號連結）→ 退回新名稱、不做任何檔案操作
        let rootNoLegacy = try makeTempRoot(prefix: "lock-fail-no-legacy")
        let resNoLegacy = DataFolderMigration.migrate(
            appSupportRoot: rootNoLegacy,
            configuredFolderName: "NewFolderForTest",
            isPublic: false,
            isUnitTest: false,
            hasStateDir: false,
            fs: fs
        )
        XCTAssertEqual(resNoLegacy.status, .lockFailed)
        XCTAssertEqual(resNoLegacy.effectiveFolderName, "NewFolderForTest")
        XCTAssertTrue(resNoLegacy.needsUserWarning)
        XCTAssertEqual(renameCalls, 0)
        XCTAssertEqual(symlinkCalls, 0)

        let rootDanglingLegacy = try makeTempRoot(prefix: "lock-fail-dangling-legacy")
        let danglingLegacy = rootDanglingLegacy.appendingPathComponent("AI 工作台")
        try FileManager.default.createSymbolicLink(atPath: danglingLegacy.path, withDestinationPath: "/nonexistent/dangling")
        let resDangling = DataFolderMigration.migrate(
            appSupportRoot: rootDanglingLegacy,
            configuredFolderName: "NewFolderForTest",
            isPublic: false,
            isUnitTest: false,
            hasStateDir: false,
            fs: fs
        )
        XCTAssertEqual(resDangling.status, .lockFailed)
        XCTAssertEqual(resDangling.effectiveFolderName, "NewFolderForTest")
        XCTAssertTrue(resDangling.needsUserWarning)
        XCTAssertEqual(renameCalls, 0)
        XCTAssertEqual(symlinkCalls, 0)
    }

    func testLockFailureSplitDirectoriesAppliesSameStateJsonSizeRule() throws {
        var renameCalls = 0
        var symlinkCalls = 0
        var fs = DataFolderMigration.FileSystemOps.live
        fs.withLock = { _, _ in nil }
        fs.renameItem = { _, _ in renameCalls += 1 }
        fs.createRelativeSymlink = { _, _ in symlinkCalls += 1 }

        // 情境 1：鎖失敗＋兩邊真目錄＋新名 state.json 較大 → 選新名，不做任何寫入
        let rootNewLarger = try makeTempRoot(prefix: "lock-fail-split-new-larger")
        let oldSmallDir = rootNewLarger.appendingPathComponent("AI 工作台", isDirectory: true)
        let newLargeDir = rootNewLarger.appendingPathComponent("NewFolderForTest", isDirectory: true)
        try FileManager.default.createDirectory(at: oldSmallDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: newLargeDir, withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: oldSmallDir.appendingPathComponent("state.json"))
        try Data(#"{"chats":[{"id":"c1","title":"完整歷史紀錄"}],"tabs":["main"]}"#.utf8)
            .write(to: newLargeDir.appendingPathComponent("state.json"))
        let oldSmallHashes = try recursiveFileHashes(in: oldSmallDir)
        let newLargeHashes = try recursiveFileHashes(in: newLargeDir)

        let resNewLarger = DataFolderMigration.migrate(
            appSupportRoot: rootNewLarger,
            configuredFolderName: "NewFolderForTest",
            isPublic: false,
            isUnitTest: false,
            hasStateDir: false,
            fs: fs
        )
        XCTAssertEqual(resNewLarger.status, .lockFailed)
        XCTAssertEqual(resNewLarger.effectiveFolderName, "NewFolderForTest")
        XCTAssertTrue(resNewLarger.needsUserWarning)
        XCTAssertEqual(renameCalls, 0)
        XCTAssertEqual(symlinkCalls, 0)
        XCTAssertEqual(try recursiveFileHashes(in: oldSmallDir), oldSmallHashes)
        XCTAssertEqual(try recursiveFileHashes(in: newLargeDir), newLargeHashes)

        // 情境 2：鎖失敗＋兩邊真目錄＋兩邊 state.json 同大 → 保守沿用舊名，不做任何寫入
        let rootEqualSize = try makeTempRoot(prefix: "lock-fail-split-equal")
        let oldEqDir = rootEqualSize.appendingPathComponent("AI 工作台", isDirectory: true)
        let newEqDir = rootEqualSize.appendingPathComponent("NewFolderForTest", isDirectory: true)
        try FileManager.default.createDirectory(at: oldEqDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: newEqDir, withIntermediateDirectories: true)
        try Data(#"{"ver":1}"#.utf8).write(to: oldEqDir.appendingPathComponent("state.json"))
        try Data(#"{"ver":2}"#.utf8).write(to: newEqDir.appendingPathComponent("state.json"))
        let oldEqHashes = try recursiveFileHashes(in: oldEqDir)
        let newEqHashes = try recursiveFileHashes(in: newEqDir)

        let resEqual = DataFolderMigration.migrate(
            appSupportRoot: rootEqualSize,
            configuredFolderName: "NewFolderForTest",
            isPublic: false,
            isUnitTest: false,
            hasStateDir: false,
            fs: fs
        )
        XCTAssertEqual(resEqual.status, .lockFailed)
        XCTAssertEqual(resEqual.effectiveFolderName, "AI 工作台")
        XCTAssertTrue(resEqual.needsUserWarning)
        XCTAssertEqual(renameCalls, 0)
        XCTAssertEqual(symlinkCalls, 0)
        XCTAssertEqual(try recursiveFileHashes(in: oldEqDir), oldEqHashes)
        XCTAssertEqual(try recursiveFileHashes(in: newEqDir), newEqHashes)

        // 情境 3：鎖失敗＋兩邊真目錄＋僅新名有 state.json → 選新名，不做任何寫入
        let rootOnlyNewState = try makeTempRoot(prefix: "lock-fail-split-only-new")
        let oldNoStateDir = rootOnlyNewState.appendingPathComponent("AI 工作台", isDirectory: true)
        let newHasStateDir = rootOnlyNewState.appendingPathComponent("NewFolderForTest", isDirectory: true)
        try FileManager.default.createDirectory(at: oldNoStateDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: newHasStateDir, withIntermediateDirectories: true)
        try Data(#"{"chats":[]}"#.utf8).write(to: newHasStateDir.appendingPathComponent("state.json"))

        let resOnlyNew = DataFolderMigration.migrate(
            appSupportRoot: rootOnlyNewState,
            configuredFolderName: "NewFolderForTest",
            isPublic: false,
            isUnitTest: false,
            hasStateDir: false,
            fs: fs
        )
        XCTAssertEqual(resOnlyNew.status, .lockFailed)
        XCTAssertEqual(resOnlyNew.effectiveFolderName, "NewFolderForTest")
        XCTAssertEqual(renameCalls, 0)
        XCTAssertEqual(symlinkCalls, 0)

        // 情境 4：鎖失敗＋舊名單獨存在（新名不存在）→ 沿用舊名，不做任何寫入
        let rootOnlyLegacy = try makeTempRoot(prefix: "lock-fail-only-legacy")
        let onlyLegacyDir = rootOnlyLegacy.appendingPathComponent("AI 工作台", isDirectory: true)
        try populateSampleLegacyTree(at: onlyLegacyDir)
        let onlyLegacyHashes = try recursiveFileHashes(in: onlyLegacyDir)

        let resOnlyLegacy = DataFolderMigration.migrate(
            appSupportRoot: rootOnlyLegacy,
            configuredFolderName: "NewFolderForTest",
            isPublic: false,
            isUnitTest: false,
            hasStateDir: false,
            fs: fs
        )
        XCTAssertEqual(resOnlyLegacy.status, .lockFailed)
        XCTAssertEqual(resOnlyLegacy.effectiveFolderName, "AI 工作台")
        XCTAssertTrue(resOnlyLegacy.needsUserWarning)
        XCTAssertEqual(renameCalls, 0)
        XCTAssertEqual(symlinkCalls, 0)
        XCTAssertEqual(try recursiveFileHashes(in: onlyLegacyDir), onlyLegacyHashes)
    }

    // MARK: - 8. 測試根（unitRoot／--state-dir）與公版完全不執行遷移

    func testUnitTestStateDirAndPublicEditionNeverRunMigration() throws {
        let appSupport = try makeTempRoot(prefix: "skip-guards")
        let legacyDir = appSupport.appendingPathComponent("AI 工作台", isDirectory: true)
        let newDir = appSupport.appendingPathComponent("NewFolderForTest", isDirectory: true)
        try populateSampleLegacyTree(at: legacyDir)

        var fsCalled = false
        var fs = DataFolderMigration.FileSystemOps.live
        fs.withLock = { _, _ in
            fsCalled = true
            XCTFail("不應進入鎖定或遷移流程")
            return DataFolderMigration.Outcome(status: .skipped, effectiveFolderName: "AI 工作台", message: "", userWarningTitle: nil, userWarningMessage: nil)
        }
        fs.renameItem = { _, _ in
            fsCalled = true
            XCTFail("不應呼叫 rename")
        }
        fs.createRelativeSymlink = { _, _ in
            fsCalled = true
            XCTFail("不應呼叫 symlink")
        }

        let cases: [(Bool, Bool, Bool, String?)] = [
            (true, false, false, "NewFolderForTest"),   // 公版
            (false, true, false, "NewFolderForTest"),   // 單元測試 unitRoot
            (false, false, true, "NewFolderForTest"),   // --state-dir
            (false, false, false, "AI 工作台"),          // 新舊同名
            (false, false, false, ""),                  // 空名稱
            (false, false, false, nil),                 // 未設定
        ]
        for (isPublic, isUnit, hasState, cfg) in cases {
            let outcome = DataFolderMigration.migrate(
                appSupportRoot: appSupport,
                configuredFolderName: cfg,
                isPublic: isPublic,
                isUnitTest: isUnit,
                hasStateDir: hasState,
                fs: fs
            )
            XCTAssertEqual(outcome.status, .skipped)
            XCTAssertFalse(outcome.needsUserWarning)
        }
        XCTAssertFalse(fsCalled)
        XCTAssertEqual(DataFolderMigration.FileSystemOps.live.entryKind(legacyDir), .directory)
        XCTAssertEqual(DataFolderMigration.FileSystemOps.live.entryKind(newDir), .missing)

        // 確認啟動單一入口在單元測試下亦直接略過，絕不碰真實 Application Support
        // 必須先確認 unitRoot 存在，避免非隔離環境誤觸 .live 遷移
        _ = try XCTUnwrap(ClaudeTestRoots.unitRoot, "單元測試必須在 unitRoot 隔離下執行，避免呼叫 runStartupMigrationIfNeeded 觸發真實遷移")
        let startupRes = DataFolderMigration.runStartupMigrationIfNeeded(arguments: ["Workbench"])
        XCTAssertEqual(startupRes.status, .skipped)

        // 注入假 Application Support 根目錄（內含舊名真目錄），驗證 Edition.formalSupportDir getter 呼叫前後目錄清單完全不變（不建新目錄、不遷移、不留鎖檔）
        let fakeAppSupport = try makeTempRoot(prefix: "getter-no-side-effect")
        let fakeLegacy = fakeAppSupport.appendingPathComponent("AI 工作台", isDirectory: true)
        try populateSampleLegacyTree(at: fakeLegacy)
        let entriesBefore = try FileManager.default.contentsOfDirectory(atPath: fakeAppSupport.path).sorted()
        let uniqueName = "NeverCreated-\(UUID().uuidString)"
        Edition.setEffectiveDataFolderName(uniqueName)
        defer { Edition.setEffectiveDataFolderName(nil) }

        let formal = Edition.withAppSupportRootForTest(fakeAppSupport) {
            Edition.formalSupportDir
        }
        let entriesAfter = try FileManager.default.contentsOfDirectory(atPath: fakeAppSupport.path).sorted()
        XCTAssertEqual(formal.standardizedFileURL, fakeAppSupport.appendingPathComponent(uniqueName, isDirectory: true).standardizedFileURL)
        XCTAssertEqual(entriesAfter, entriesBefore, "Edition.formalSupportDir getter 呼叫前後，Application Support 根目錄內容不得有任何變化")
        XCTAssertEqual(DataFolderMigration.FileSystemOps.live.entryKind(fakeLegacy), .directory)
        XCTAssertFalse(FileManager.default.fileExists(atPath: formal.path))
    }

    // MARK: - 9. 兩個遷移呼叫透過 flock 序列化執行互不破壞

    func testTwoConcurrentMigrationsSerializeViaFlockWithoutCorruption() throws {
        let appSupport = try makeTempRoot(prefix: "flock-serial")
        let legacyDir = appSupport.appendingPathComponent("AI 工作台", isDirectory: true)
        let newDir = appSupport.appendingPathComponent("NewFolderForTest", isDirectory: true)
        try populateSampleLegacyTree(at: legacyDir)
        let hashesBefore = try recursiveFileHashes(in: legacyDir)

        let stateLock = NSLock()
        var activeInsideLock = 0
        var maxConcurrentInsideLock = 0
        var renameCalls = 0
        let live = DataFolderMigration.FileSystemOps.live

        var fs = live
        fs.withLock = { lockURL, body in
            live.withLock(lockURL) {
                stateLock.lock()
                activeInsideLock += 1
                if activeInsideLock > maxConcurrentInsideLock {
                    maxConcurrentInsideLock = activeInsideLock
                }
                stateLock.unlock()

                defer {
                    stateLock.lock()
                    activeInsideLock -= 1
                    stateLock.unlock()
                }
                return body()
            }
        }
        fs.renameItem = { src, dst in
            stateLock.lock()
            renameCalls += 1
            stateLock.unlock()
            usleep(60_000)
            try live.renameItem(src, dst)
        }

        let group = DispatchGroup()
        var outcomes: [DataFolderMigration.Outcome] = []
        let outLock = NSLock()

        for _ in 0..<2 {
            group.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                let res = DataFolderMigration.migrate(
                    appSupportRoot: appSupport,
                    configuredFolderName: "NewFolderForTest",
                    isPublic: false,
                    isUnitTest: false,
                    hasStateDir: false,
                    fs: fs
                )
                outLock.lock()
                outcomes.append(res)
                outLock.unlock()
                group.leave()
            }
        }

        let waitResult = group.wait(timeout: .now() + 10)
        XCTAssertEqual(waitResult, .success, "兩個並行遷移應在逾時前序列化完成")
        XCTAssertEqual(maxConcurrentInsideLock, 1, "flock 必須保證同一時間只有一個呼叫進入臨界區")
        XCTAssertEqual(renameCalls, 1, "rename 只應執行一次")
        XCTAssertEqual(Set(outcomes.map(\.status)), Set([.migrated, .alreadyMigrated]))
        XCTAssertTrue(outcomes.allSatisfy { $0.effectiveFolderName == "NewFolderForTest" && !$0.needsUserWarning })
        XCTAssertEqual(readSymlinkRawDestination(legacyDir), "NewFolderForTest")
        XCTAssertEqual(try recursiveFileHashes(in: newDir), hashesBefore)
    }

    // MARK: - 10. 測試實例守衛（新資料夾、舊名符號連結、舊名不存在、子目錄、相對連結、不存在子路徑）

    func testStateDirGuardRejectsNewFolderLegacySymlinkAndMissingLegacyVariants() throws {
        let root = try makeTempRoot(prefix: "guard-variants")
        let appSupport = root.appendingPathComponent("AppSupport", isDirectory: true)
        let newDir = appSupport.appendingPathComponent("NewFolderForTest", isDirectory: true)
        let newExistingSub = newDir.appendingPathComponent("browser", isDirectory: true)
        let legacyLink = appSupport.appendingPathComponent("AI 工作台", isDirectory: true)
        let publicDir = appSupport.appendingPathComponent("codenv", isDirectory: true)
        let unrelatedNew = appSupport.appendingPathComponent("NewFolderForTest-unrelated", isDirectory: true)
        let unrelatedLegacy = appSupport.appendingPathComponent("AI 工作台-unrelated", isDirectory: true)
        let unrelatedPublic = appSupport.appendingPathComponent("codenv-unrelated", isDirectory: true)
        let isolatedDir = root.appendingPathComponent("isolated-state", isDirectory: true)
        try FileManager.default.createDirectory(at: newExistingSub, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: publicDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: unrelatedNew, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: unrelatedLegacy, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: unrelatedPublic, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: isolatedDir, withIntermediateDirectories: true)

        // 外部相對符號連結指向新資料夾（../AppSupport/NewFolderForTest）
        let externalLinkDir = root.appendingPathComponent("links", isDirectory: true)
        try FileManager.default.createDirectory(at: externalLinkDir, withIntermediateDirectories: true)
        let relExternalLink = externalLinkDir.appendingPathComponent("rel-to-new")
        try FileManager.default.createSymbolicLink(atPath: relExternalLink.path, withDestinationPath: "../AppSupport/NewFolderForTest")

        /// 斷言被「正式支援資料夾清單」（isInsideAnyFormalSupportDir）拒絕，絕非被前置 isSymlink 短路。
        func assertRejectedAsFormalDir(
            _ path: String,
            primary: URL = newDir,
            explicitRoot: URL? = nil,
            file: StaticString = #filePath,
            line: UInt = #line
        ) {
            XCTAssertFalse(
                TestHarnessStateDirGuard.isSymlink(URL(fileURLWithPath: path)),
                "本斷言要求非符號連結路徑以免被 isSymlink 短路：\(path)",
                file: file,
                line: line
            )
            let res = TestHarnessStateDirGuard.validateLaunchArguments(
                ["codenv", "--state-dir", path, "--background"],
                formalSupportDir: primary,
                appSupportRoot: explicitRoot,
                rawConfiguredFolderName: "NewFolderForTest"
            )
            if case .rejected(let why) = res {
                XCTAssertTrue(
                    why.contains("不可指向正式支援資料夾"),
                    "預期因正式支援資料夾清單被拒，卻得到：\(why)（path=\(path)）",
                    file: file,
                    line: line
                )
            } else {
                XCTFail("應拒絕 --state-dir \(path)，卻得到：\(res)", file: file, line: line)
            }
        }

        func assertAllowed(
            _ dir: URL,
            primary: URL = newDir,
            explicitRoot: URL? = nil,
            file: StaticString = #filePath,
            line: UInt = #line
        ) {
            let res = TestHarnessStateDirGuard.validateLaunchArguments(
                ["codenv", "--state-dir", dir.path, "--background"],
                formalSupportDir: primary,
                appSupportRoot: explicitRoot,
                rawConfiguredFolderName: "NewFolderForTest"
            )
            if case .allowed(let got) = res {
                XCTAssertEqual(got?.standardizedFileURL, dir.standardizedFileURL, file: file, line: line)
            } else {
                XCTFail("不應誤擋無關或隔離目錄 \(dir.path)，卻得到：\(res)", file: file, line: line)
            }
        }

        // --- 狀態 A：舊名是相對符號連結（AI 工作台 -> NewFolderForTest） ---
        try FileManager.default.createSymbolicLink(atPath: legacyLink.path, withDestinationPath: "NewFolderForTest")

        // 非符號連結：全靠 isInsideAnyFormalSupportDir（未傳 appSupportRoot，直接從 primary 上一層推導）
        assertRejectedAsFormalDir(newDir.path)
        assertRejectedAsFormalDir(newExistingSub.path)
        assertRejectedAsFormalDir(newDir.appendingPathComponent("does/not/exist").path)
        assertRejectedAsFormalDir(legacyLink.appendingPathComponent("browser").path)
        assertRejectedAsFormalDir(legacyLink.appendingPathComponent("does/not/exist").path)
        assertRejectedAsFormalDir(relExternalLink.appendingPathComponent("does/not/exist").path)
        assertRejectedAsFormalDir(publicDir.path)
        assertRejectedAsFormalDir(publicDir.appendingPathComponent("missing-sub").path)

        // 符號連結本身仍應被前置 isSymlink 拒絕（獨立標註原因，不與 formal 清單混淆）
        for symURL in [legacyLink, relExternalLink] {
            let res = TestHarnessStateDirGuard.validateLaunchArguments(
                ["codenv", "--state-dir", symURL.path, "--background"],
                formalSupportDir: newDir,
                rawConfiguredFolderName: "NewFolderForTest"
            )
            if case .rejected(let why) = res {
                XCTAssertTrue(why.contains("不可為符號連結"), "符號連結本身應由 isSymlink 擋下：\(why)")
            } else {
                XCTFail("符號連結應被拒：\(symURL.path)")
            }
        }

        // UsageSnapshotWriter 未傳 appSupportRoot 時，由 primary 上一層自動納入同層舊名／公版名／原始設定名
        XCTAssertTrue(UsageSnapshotWriter.isInsideAnyFormalSupportDir(
            legacyLink.appendingPathComponent("does/not/exist"),
            primary: newDir,
            rawConfiguredFolderName: "NewFolderForTest"
        ))
        XCTAssertTrue(UsageSnapshotWriter.isInsideAnyFormalSupportDir(
            relExternalLink.appendingPathComponent("does/not/exist"),
            primary: newDir,
            rawConfiguredFolderName: "NewFolderForTest"
        ))
        XCTAssertTrue(UsageSnapshotWriter.isInsideAnyFormalSupportDir(
            publicDir,
            primary: newDir,
            rawConfiguredFolderName: "NewFolderForTest"
        ))

        // 對照組：同前綴但無關的真目錄與合法隔離目錄不得誤擋
        assertAllowed(isolatedDir)
        assertAllowed(unrelatedNew)
        assertAllowed(unrelatedLegacy)
        assertAllowed(unrelatedPublic)
        XCTAssertFalse(UsageSnapshotWriter.isInsideAnyFormalSupportDir(unrelatedNew, primary: newDir, rawConfiguredFolderName: "NewFolderForTest"))
        XCTAssertFalse(UsageSnapshotWriter.isInsideAnyFormalSupportDir(unrelatedLegacy, primary: newDir, rawConfiguredFolderName: "NewFolderForTest"))
        XCTAssertFalse(UsageSnapshotWriter.isInsideAnyFormalSupportDir(unrelatedPublic, primary: newDir, rawConfiguredFolderName: "NewFolderForTest"))

        // --- 狀態 B：舊名不存在（例如全新安裝或尚未補建符號連結） ---
        try FileManager.default.removeItem(at: legacyLink)
        XCTAssertEqual(DataFolderMigration.FileSystemOps.live.entryKind(legacyLink), .missing)

        assertRejectedAsFormalDir(newDir.path)
        assertRejectedAsFormalDir(newDir.appendingPathComponent("missing/child").path)
        assertRejectedAsFormalDir(legacyLink.path)
        assertRejectedAsFormalDir(legacyLink.appendingPathComponent("missing/child").path)
        assertRejectedAsFormalDir(publicDir.path)
        assertRejectedAsFormalDir(publicDir.appendingPathComponent("missing/child").path)

        // 即使 primary 被 --edition-plist 覆寫成公版 codenv，原始設定的 rawConfiguredFolderName 仍受保護
        assertRejectedAsFormalDir(newDir.path, primary: publicDir)
        assertRejectedAsFormalDir(newDir.appendingPathComponent("missing/child").path, primary: publicDir)

        // 對照組：合法隔離與同前綴無關目錄仍放行
        assertAllowed(isolatedDir, primary: publicDir)
        assertAllowed(unrelatedNew, primary: publicDir)
        assertAllowed(unrelatedLegacy, primary: publicDir)
        assertAllowed(unrelatedPublic, primary: publicDir)

        // --- 狀態 C：分裂並存（舊名是與新名同層的真目錄、非符號連結，只靠名稱清單認出） ---
        let legacyRealDir = appSupport.appendingPathComponent("AI 工作台", isDirectory: true)
        let legacyRealSub = legacyRealDir.appendingPathComponent("nested", isDirectory: true)
        try FileManager.default.createDirectory(at: legacyRealSub, withIntermediateDirectories: true)
        assertRejectedAsFormalDir(legacyRealDir.path, primary: newDir)
        assertRejectedAsFormalDir(legacyRealSub.path, primary: newDir)
        assertAllowed(unrelatedLegacy, primary: newDir)
    }

    // MARK: - 11. 其他守衛（KeyGuard、NonoSandbox、BugReport、Unattended、CommanderEngine）覆蓋新舊資料夾

    func testKeyGuardLearningURLAndOtherGuardsCoverNewAndLegacyFolders() throws {
        // KeyGuard.learningURL 在單元測試下應落於 unitRoot（吃 Edition.supportDir），絕不指向真實家目錄
        let unitRoot = try XCTUnwrap(ClaudeTestRoots.unitRoot)
        XCTAssertEqual(
            KeyGuard.learningURL(arguments: ["Workbench"]),
            unitRoot.appendingPathComponent("keyguard-false-positives.jsonl")
        )

        let fakeRoot = try makeTempRoot(prefix: "other-guards")
        let fakeHome = fakeRoot.appendingPathComponent("home", isDirectory: true)
        let appSupport = fakeHome.appendingPathComponent("Library/Application Support", isDirectory: true)
        let newDir = appSupport.appendingPathComponent("NewFolderForTest", isDirectory: true)
        let newBrowser = newDir.appendingPathComponent("browser", isDirectory: true)
        let legacyLink = appSupport.appendingPathComponent("AI 工作台", isDirectory: true)
        let publicDir = appSupport.appendingPathComponent("codenv", isDirectory: true)
        let unrelatedNew = appSupport.appendingPathComponent("NewFolderForTest-unrelated", isDirectory: true)
        let unrelatedLegacy = appSupport.appendingPathComponent("AI 工作台-unrelated", isDirectory: true)
        let unrelatedPublic = appSupport.appendingPathComponent("codenv-unrelated", isDirectory: true)
        let isolated = fakeRoot.appendingPathComponent("isolated", isDirectory: true)
        try FileManager.default.createDirectory(at: newBrowser, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: publicDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: unrelatedNew, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: unrelatedLegacy, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: unrelatedPublic, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: isolated, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: legacyLink.path, withDestinationPath: "NewFolderForTest")

        // 另一組獨立模擬目錄樹：AI 工作台與 NewFolderForTest 皆為真目錄（無符號連結），驗證只靠名稱清單即可攔截
        let splitAppSupport = fakeRoot.appendingPathComponent("SplitAppSupport", isDirectory: true)
        let splitNewDir = splitAppSupport.appendingPathComponent("NewFolderForTest", isDirectory: true)
        let splitLegacyReal = splitAppSupport.appendingPathComponent("AI 工作台", isDirectory: true)
        let splitLegacySub = splitLegacyReal.appendingPathComponent("sub", isDirectory: true)
        let splitUnrelatedLegacy = splitAppSupport.appendingPathComponent("AI 工作台-unrelated", isDirectory: true)
        try FileManager.default.createDirectory(at: splitNewDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: splitLegacySub, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: splitUnrelatedLegacy, withIntermediateDirectories: true)

        let legacyNonexistentSub = legacyLink.appendingPathComponent("does/not/exist", isDirectory: true)
        XCTAssertFalse(BugReportStore.isSymlinkPath(newBrowser))
        XCTAssertFalse(BugReportStore.isSymlinkPath(legacyNonexistentSub))
        XCTAssertFalse(BugReportStore.isSymlinkPath(publicDir))
        XCTAssertFalse(BugReportStore.isSymlinkPath(splitLegacyReal))
        XCTAssertFalse(BugReportStore.isSymlinkPath(splitLegacySub))

        // KeyGuard.learningURL 帶 --state-dir 與注入 supportDir
        XCTAssertEqual(
            KeyGuard.learningURL(arguments: ["Workbench", "--state-dir", isolated.path], supportDir: newDir),
            isolated.appendingPathComponent("keyguard-false-positives.jsonl")
        )
        XCTAssertEqual(
            KeyGuard.learningURL(arguments: ["Workbench"], supportDir: newDir),
            newDir.appendingPathComponent("keyguard-false-positives.jsonl")
        )

        // NonoSandbox：涵蓋有效資料夾、其子目錄、舊名相對符號連結及其不存在子路徑，且不誤擋同前綴無關目錄
        XCTAssertNotNil(NonoSandbox.validateDirectory(
            newDir.path,
            home: fakeHome.path,
            effectiveFolderName: "NewFolderForTest",
            rawConfiguredFolderName: "NewFolderForTest"
        ))
        XCTAssertNotNil(NonoSandbox.validateDirectory(
            newBrowser.path,
            home: fakeHome.path,
            effectiveFolderName: "NewFolderForTest",
            rawConfiguredFolderName: "NewFolderForTest"
        ))
        XCTAssertNotNil(NonoSandbox.validateDirectory(
            legacyLink.path,
            home: fakeHome.path,
            effectiveFolderName: "NewFolderForTest",
            rawConfiguredFolderName: "NewFolderForTest"
        ))
        XCTAssertNotNil(NonoSandbox.validateDirectory(
            legacyNonexistentSub.path,
            home: fakeHome.path,
            effectiveFolderName: "NewFolderForTest",
            rawConfiguredFolderName: "NewFolderForTest"
        ))
        XCTAssertNil(NonoSandbox.validateDirectory(
            unrelatedNew.path,
            home: fakeHome.path,
            effectiveFolderName: "NewFolderForTest",
            rawConfiguredFolderName: "NewFolderForTest"
        ))

        // AutoWatchPolicy.isIsolatedTestState：非短路案例（真子目錄、符號連結下不存在子路徑、只靠名稱清單的同層真目錄）＋同前綴對照
        XCTAssertFalse(AutoWatchPolicy.isIsolatedTestState(
            arguments: ["Workbench", "--state-dir", newBrowser.path],
            productionSupportDir: newDir
        ))
        XCTAssertFalse(AutoWatchPolicy.isIsolatedTestState(
            arguments: ["Workbench", "--state-dir", legacyNonexistentSub.path],
            productionSupportDir: newDir
        ))
        XCTAssertFalse(AutoWatchPolicy.isIsolatedTestState(
            arguments: ["Workbench", "--state-dir", publicDir.path],
            productionSupportDir: newDir
        ))
        XCTAssertFalse(AutoWatchPolicy.isIsolatedTestState(
            arguments: ["Workbench", "--state-dir", splitLegacyReal.path],
            productionSupportDir: splitNewDir
        ))
        XCTAssertFalse(AutoWatchPolicy.isIsolatedTestState(
            arguments: ["Workbench", "--state-dir", splitLegacySub.path],
            productionSupportDir: splitNewDir
        ))
        XCTAssertTrue(AutoWatchPolicy.isIsolatedTestState(
            arguments: ["Workbench", "--state-dir", unrelatedNew.path],
            productionSupportDir: newDir
        ))
        XCTAssertTrue(AutoWatchPolicy.isIsolatedTestState(
            arguments: ["Workbench", "--state-dir", unrelatedLegacy.path],
            productionSupportDir: newDir
        ))
        XCTAssertTrue(AutoWatchPolicy.isIsolatedTestState(
            arguments: ["Workbench", "--state-dir", unrelatedPublic.path],
            productionSupportDir: newDir
        ))
        XCTAssertTrue(AutoWatchPolicy.isIsolatedTestState(
            arguments: ["Workbench", "--state-dir", splitUnrelatedLegacy.path],
            productionSupportDir: splitNewDir
        ))
        XCTAssertTrue(AutoWatchPolicy.isIsolatedTestState(
            arguments: ["Workbench", "--state-dir", isolated.path],
            productionSupportDir: newDir
        ))

        // BugReportStore.validateIsolatedTarget：--state-dir 全用非符號連結，確保由 isInsideAnyFormalSupportDir 攔截＋同前綴無關對照
        for (stateDir, formal, label) in [
            (newBrowser, newDir, "新資料夾真子目錄"),
            (legacyNonexistentSub, newDir, "舊名符號連結下不存在子路徑"),
            (publicDir, newDir, "同層公版真目錄（名稱清單）"),
            (splitLegacyReal, splitNewDir, "同層舊名真目錄（名稱清單）"),
            (splitLegacySub, splitNewDir, "同層舊名真目錄子路徑（名稱清單）"),
        ] {
            if case .success = BugReportStore.validateIsolatedTarget(
                stateDir.appendingPathComponent("collab.json"),
                arguments: ["Workbench", "--state-dir", stateDir.path],
                formalSupportDir: formal
            ) {
                XCTFail("BugReportStore 應以正式資料夾清單拒絕：\(label)（\(stateDir.path)）")
            }
        }
        for (allowedDir, formal, label) in [
            (unrelatedNew, newDir, "新名同前綴無關目錄"),
            (unrelatedLegacy, newDir, "舊名同前綴無關目錄"),
            (unrelatedPublic, newDir, "公版同前綴無關目錄"),
            (splitUnrelatedLegacy, splitNewDir, "分裂樹舊名同前綴無關目錄"),
            (isolated, newDir, "隔離暫存目錄"),
        ] {
            if case .failure(let err) = BugReportStore.validateIsolatedTarget(
                allowedDir.appendingPathComponent("collab.json"),
                arguments: ["Workbench", "--state-dir", allowedDir.path],
                formalSupportDir: formal
            ) {
                XCTFail("BugReportStore 不應誤擋 \(label)：\(err)")
            }
        }

        // UnattendedPathGuard.validateIsolatedTarget：--state-dir 全用非符號連結，確保由 isInsideAnyFormalSupportDir 攔截＋同前綴無關對照
        for (stateDir, formal, label) in [
            (newBrowser, newDir, "新資料夾真子目錄"),
            (legacyNonexistentSub, newDir, "舊名符號連結下不存在子路徑"),
            (publicDir, newDir, "同層公版真目錄（名稱清單）"),
            (splitLegacyReal, splitNewDir, "同層舊名真目錄（名稱清單）"),
            (splitLegacySub, splitNewDir, "同層舊名真目錄子路徑（名稱清單）"),
        ] {
            if case .success = UnattendedPathGuard.validateIsolatedTarget(
                stateDir.appendingPathComponent("unattended.json"),
                arguments: ["Workbench", "--state-dir", stateDir.path],
                environment: [:],
                formalSupportDir: formal
            ) {
                XCTFail("UnattendedPathGuard 應以正式資料夾清單拒絕：\(label)（\(stateDir.path)）")
            }
        }
        for (allowedDir, formal, label) in [
            (unrelatedNew, newDir, "新名同前綴無關目錄"),
            (unrelatedLegacy, newDir, "舊名同前綴無關目錄"),
            (unrelatedPublic, newDir, "公版同前綴無關目錄"),
            (splitUnrelatedLegacy, splitNewDir, "分裂樹舊名同前綴無關目錄"),
            (isolated, newDir, "隔離暫存目錄"),
        ] {
            if case .failure(let err) = UnattendedPathGuard.validateIsolatedTarget(
                allowedDir.appendingPathComponent("unattended.json"),
                arguments: ["Workbench", "--state-dir", allowedDir.path],
                environment: [:],
                formalSupportDir: formal
            ) {
                XCTFail("UnattendedPathGuard 不應誤擋 \(label)：\(err)")
            }
        }

        // UsageSnapshotWriter.defaultFileURL：傳模擬 formalSupportDir 時同層名稱清單自動生效＋同前綴對照
        XCTAssertNil(UsageSnapshotWriter.defaultFileURL(
            arguments: ["Workbench", "--state-dir", newBrowser.path],
            environment: [:],
            formalSupportDir: newDir,
            isXCTest: false
        ))
        XCTAssertNil(UsageSnapshotWriter.defaultFileURL(
            arguments: ["Workbench", "--state-dir", legacyNonexistentSub.path],
            environment: [:],
            formalSupportDir: newDir,
            isXCTest: false
        ))
        XCTAssertNil(UsageSnapshotWriter.defaultFileURL(
            arguments: ["Workbench", "--state-dir", publicDir.path],
            environment: [:],
            formalSupportDir: newDir,
            isXCTest: false
        ))
        XCTAssertNil(UsageSnapshotWriter.defaultFileURL(
            arguments: ["Workbench", "--state-dir", splitLegacyReal.path],
            environment: [:],
            formalSupportDir: splitNewDir,
            isXCTest: false
        ))
        XCTAssertNotNil(UsageSnapshotWriter.defaultFileURL(
            arguments: ["Workbench", "--state-dir", unrelatedNew.path],
            environment: [:],
            formalSupportDir: newDir,
            isXCTest: false
        ))
        XCTAssertNotNil(UsageSnapshotWriter.defaultFileURL(
            arguments: ["Workbench", "--state-dir", unrelatedPublic.path],
            environment: [:],
            formalSupportDir: newDir,
            isXCTest: false
        ))
        XCTAssertNotNil(UsageSnapshotWriter.defaultFileURL(
            arguments: ["Workbench", "--state-dir", splitUnrelatedLegacy.path],
            environment: [:],
            formalSupportDir: splitNewDir,
            isXCTest: false
        ))
    }

    // MARK: - 12. NonoSandbox.sensitiveRoots 以原始大小寫路徑解析符號連結

    func testNonoSandboxSensitiveRootsPreservesOriginalCaseForSymlinkResolution() throws {
        let root = try makeTempRoot(prefix: "nono-case-roots")
        let mixedHome = root.appendingPathComponent("MixedCaseHome", isDirectory: true)
        let appSupport = mixedHome.appendingPathComponent("Library/Application Support", isDirectory: true)
        let externalVault = root.appendingPathComponent("ExternalVaultDir", isDirectory: true)
        let externalVaultSub = externalVault.appendingPathComponent("workspace", isDirectory: true)
        let unrelatedSibling = root.appendingPathComponent("ExternalVaultDir-unrelated", isDirectory: true)
        try FileManager.default.createDirectory(at: appSupport, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: externalVaultSub, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: unrelatedSibling, withIntermediateDirectories: true)

        let legacyLink = appSupport.appendingPathComponent("AI 工作台")
        try FileManager.default.createSymbolicLink(atPath: legacyLink.path, withDestinationPath: externalVault.path)

        let canonicalHome = UsageSnapshotWriter.canonicalDirectoryPath(mixedHome)
        let canonicalVaultLower = UsageSnapshotWriter.canonicalDirectoryPath(externalVault)
            .precomposedStringWithCanonicalMapping
            .lowercased()
        let homeLower = canonicalHome.precomposedStringWithCanonicalMapping.lowercased()

        // 傳原始大小寫家目錄：解析符號連結應命中外部實體路徑，且所有回傳值皆轉小寫供比對
        let roots = NonoSandbox.sensitiveRoots(
            home: canonicalHome,
            effectiveFolderName: "NewFolderForTest",
            rawConfiguredFolderName: "NewFolderForTest"
        )
        XCTAssertTrue(roots.allSatisfy { $0 == $0.precomposedStringWithCanonicalMapping.lowercased() })
        XCTAssertTrue(roots.contains(homeLower + "/library/application support/ai 工作台"))
        XCTAssertTrue(roots.contains(homeLower + "/library/application support/newfolderfortest"))
        XCTAssertTrue(roots.contains(canonicalVaultLower), "原始大小寫家目錄應能解開符號連結並將外部實體目錄納入敏感清單：\(roots)")

        // validateDirectory 應拒絕符號連結指向的外部目錄與其子目錄，且不誤擋同前綴無關目錄
        XCTAssertNotNil(NonoSandbox.validateDirectory(
            externalVault.path,
            home: mixedHome.path,
            effectiveFolderName: "NewFolderForTest",
            rawConfiguredFolderName: "NewFolderForTest"
        ))
        XCTAssertNotNil(NonoSandbox.validateDirectory(
            externalVaultSub.path,
            home: mixedHome.path,
            effectiveFolderName: "NewFolderForTest",
            rawConfiguredFolderName: "NewFolderForTest"
        ))
        XCTAssertNil(NonoSandbox.validateDirectory(
            unrelatedSibling.path,
            home: mixedHome.path,
            effectiveFolderName: "NewFolderForTest",
            rawConfiguredFolderName: "NewFolderForTest"
        ))
    }
}
