import XCTest
@testable import Workbench

/// 12/22 第二輪審查 6 區第 9 條：唯讀檔不能被存檔蓋掉；符號連結要寫進原檔，連結留著。
final class CodeLabSaveTargetTests: XCTestCase {
    private var dir: URL!
    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("codelab-save-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: dir) }

    func testSymlinkIsKeptAndTargetUpdated() throws {
        let real = dir.appendingPathComponent("real.cpp"), link = dir.appendingPathComponent("link.cpp")
        try "a".write(to: real, atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)
        try CodeLabView.writeSource("b", to: CodeLabView.resolvedTarget(link.path))
        XCTAssertEqual(try String(contentsOf: real, encoding: .utf8), "b")
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: link.path)[.type] as? FileAttributeType, .typeSymbolicLink)
    }

    func testReadOnlyDetection() throws {
        let f = dir.appendingPathComponent("範本.cpp")
        XCTAssertFalse(CodeLabView.isReadOnlyFile(f.path), "還沒有的檔可以新建")
        try "a".write(to: f, atomically: true, encoding: .utf8)
        XCTAssertFalse(CodeLabView.isReadOnlyFile(f.path))
        try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: f.path)
        XCTAssertTrue(CodeLabView.isReadOnlyFile(f.path))
    }

    // MARK: 第 2 輪審查：另存不能互蓋、只改結尾換行也是修改

    private func room(_ name: String, open file: URL, key given: String? = nil) -> CodeLabView {
        let font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular), key = given ?? "save-\(name)-\(UUID().uuidString)"
        let theme = Theme(font: font, boldFont: font, lineSpacing: 1, light: Theme.defaultLight, dark: Theme.defaultDark)
        let lab = CodeLabView(directory: dir.path, key: key, theme: theme, recoveryDirectory: dir.appendingPathComponent("recovery"))
        addTeardownBlock { appDefaults.removeObject(forKey: "codelab.file." + key) }
        lab.answerForTest = "load"      // 詢問視窗：「我的修改另存一份」
        XCTAssertTrue(lab.open(file.path))
        lab.dirtyForTest = true
        return lab
    }
    private func copies() throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: dir.path).filter { $0.contains("我的修改") }.sorted()
            .map { try String(contentsOf: dir.appendingPathComponent($0), encoding: .utf8) }
    }
    private func freezeClock() {
        CodeLabView.backupNow = { Date(timeIntervalSince1970: 1_800_000_000) }
        addTeardownBlock { CodeLabView.backupNow = { Date() } }
    }

    /// 兩間同一秒把同一個唯讀檔的不同修改另存：兩份都要在
    func testTwoRoomsSavingReadOnlyCopiesInTheSameSecondKeepBoth() throws {
        freezeClock()
        let f = dir.appendingPathComponent("hw.cpp")
        try "原文\n".write(to: f, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: f.path)
        let a = room("甲", open: f), b = room("乙", open: f)
        XCTAssertFalse(a.save("甲的\n", from: f.path, to: f.path))
        XCTAssertFalse(b.save("乙的\n", from: f.path, to: f.path))
        XCTAssertEqual(Set(try copies()), ["甲的\n", "乙的\n"])
        XCTAssertEqual(try String(contentsOf: f, encoding: .utf8), "原文\n")
    }

    /// 外部修改衝突走同一個另存
    func testTwoRoomsSavingConflictCopiesInTheSameSecondKeepBoth() throws {
        freezeClock()
        let f = dir.appendingPathComponent("hw.cpp")
        try "原文\n".write(to: f, atomically: true, encoding: .utf8)
        let a = room("甲", open: f), b = room("乙", open: f)
        try "別人改的\n".write(to: f, atomically: true, encoding: .utf8)
        XCTAssertFalse(a.save("甲的\n", from: f.path, to: f.path))
        XCTAssertFalse(b.save("乙的\n", from: f.path, to: f.path))
        XCTAssertEqual(Set(try copies()), ["甲的\n", "乙的\n"])
        XCTAssertEqual(try String(contentsOf: f, encoding: .utf8), "別人改的\n")
    }

    /// 另存寫不進去：未存標記要留著，不能換成磁碟的內容
    func testFailedCopyKeepsTheEdit() throws {
        let f = dir.appendingPathComponent("hw.cpp")
        try "原文\n".write(to: f, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: f.path)
        let a = room("甲", open: f)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: dir.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.path) }
        XCTAssertFalse(a.save("甲的\n", from: f.path, to: f.path))
        XCTAssertTrue(a.dirtyForTest)
    }

    func testCopyNeverReplacesAnExistingFile() throws {
        freezeClock()
        let target = dir.appendingPathComponent("hw.cpp").path
        let first = try CodeLabView.writeMyVersion("一", beside: target)
        try FileManager.default.removeItem(atPath: first)
        try FileManager.default.createSymbolicLink(atPath: first, withDestinationPath: dir.appendingPathComponent("不存在").path)
        let second = try CodeLabView.writeMyVersion("二", beside: target)
        XCTAssertNotEqual(first, second)
        XCTAssertEqual((second as NSString).pathExtension, "cpp")
        XCTAssertEqual(try String(contentsOfFile: second, encoding: .utf8), "二")
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.appendingPathComponent("不存在").path), "不能順著連結寫出去")
    }

    /// 唯讀檔只多了一行空白行：也是修改，要另存；真的沒改（含編輯器自己統一換行、拿掉 BOM）才算沒東西要存
    func testReadOnlyTrailingNewlineIsAnEdit() throws {
        for (disk, edited, untouched) in [("a\n", "a\n\n", "a\n"), ("a\n", "a", "a\n"), ("a\r\nb\n", "a\nb\n\n", "a\nb\n"), ("\u{FEFF}a\n", "a\n\n", "a\n")] {
            let f = dir.appendingPathComponent("\(UUID().uuidString).cpp")
            try Data(disk.utf8).write(to: f)
            try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: f.path)
            let before = try copies().count
            let a = room("甲", open: f)
            for n in 1...2 { XCTAssertTrue(a.save(untouched, from: f.path, to: f.path), "沒改過照樣能檢查、執行，第 \(n) 次：\(disk.debugDescription)") }
            XCTAssertEqual(try copies().count, before)
            a.dirtyForTest = true
            a.answerForTest = "cancel"
            XCTAssertFalse(a.save(edited, from: f.path, to: f.path), edited.debugDescription)
            XCTAssertTrue(a.dirtyForTest, "沒存就要留著未存標記")
            a.answerForTest = "load"
            XCTAssertFalse(a.save(edited, from: f.path, to: f.path))
            XCTAssertEqual(try copies().count, before + 1)
            XCTAssertTrue(try copies().contains { CodeLabView.sameText($0, edited) })
        }
    }

    /// 別人改了檔、這裡只加了空白行：不能當成沒改過就載入新版
    func testExternalChangeDoesNotDropTrailingNewlineEdit() throws {
        let f = dir.appendingPathComponent("hw.cpp")
        try "a\n".write(to: f, atomically: true, encoding: .utf8)
        let a = room("甲", open: f)
        a.answerForTest = "cancel"
        try "別人改的\n".write(to: f, atomically: true, encoding: .utf8)
        XCTAssertFalse(a.save("a\n\n", from: f.path, to: f.path))
        XCTAssertTrue(a.dirtyForTest)
        XCTAssertFalse(a.save("a\n", from: f.path, to: f.path))
        XCTAssertFalse(a.dirtyForTest, "真的沒改才載入新版")
    }

    func testEditorFormMatchesTheEditor() {
        for (raw, shown) in [("a\nb", "a\nb"), ("a\r\nb\r\n", "a\r\nb\r\n"), ("a\r\nb\n", "a\nb\n"), ("a\r\nb\r\nc\n", "a\r\nb\r\nc\r\n"), ("a\rb\n", "a\nb\n"), ("\u{FEFF}a", "a")] {
            XCTAssertTrue(CodeLabView.sameText(CodeLabView.editorForm(raw), shown), raw.debugDescription)
        }
        XCTAssertFalse(CodeLabView.isUntouched("e\u{301}", original: "\u{E9}"), "看起來一樣、內容不同也是修改")
    }

    // MARK: 第 3 輪審查：開檔後連結改指到別的檔

    /// 連結改指到內容一樣的 B：不能寫進 B，未存標記要留著；另存以後才載入 B
    func testRepointedSymlinkIsNeverWrittenThrough() throws {
        let a = dir.appendingPathComponent("a.cpp"), b = dir.appendingPathComponent("b.cpp"), link = dir.appendingPathComponent("hw.cpp")
        for f in [a, b] { try "原文\n".write(to: f, atomically: true, encoding: .utf8) }
        let fm = FileManager.default
        try fm.createSymbolicLink(at: link, withDestinationURL: a)
        let lab = room("甲", open: link)
        try fm.removeItem(at: link)
        try fm.createSymbolicLink(at: link, withDestinationURL: b)
        for answer in ["cancel", "keep"] {
            lab.answerForTest = answer
            XCTAssertFalse(lab.save("我的\n", from: link.path, to: link.path), answer)
            XCTAssertTrue(lab.dirtyForTest, answer)
        }
        XCTAssertEqual(try copies(), [])
        lab.answerForTest = "load"
        XCTAssertFalse(lab.save("我的\n", from: link.path, to: link.path))
        XCTAssertEqual(try copies(), ["我的\n"])
        for f in [a, b] { XCTAssertEqual(try String(contentsOf: f, encoding: .utf8), "原文\n") }
        // 已經載入 B 了：之後照常存進 B，連結留著
        XCTAssertTrue(lab.save("改 B\n", from: link.path, to: link.path))
        XCTAssertEqual(try String(contentsOf: b, encoding: .utf8), "改 B\n")
        XCTAssertEqual(try String(contentsOf: a, encoding: .utf8), "原文\n")
        XCTAssertEqual(try fm.attributesOfItem(atPath: link.path)[.type] as? FileAttributeType, .typeSymbolicLink)
    }

    /// 連結沒換、檔案被刪掉：跟以前一樣寫回原處，不能當成換了檔
    func testDeletedTargetIsWrittenBack() throws {
        let a = dir.appendingPathComponent("a.cpp"), link = dir.appendingPathComponent("hw.cpp")
        try "原文\n".write(to: a, atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "a.cpp")
        for f in [link, a] {
            let lab = room("甲", open: f)
            try FileManager.default.removeItem(at: a)
            XCTAssertTrue(lab.save("我的\n", from: f.path, to: f.path))
            XCTAssertEqual(try String(contentsOf: a, encoding: .utf8), "我的\n")
        }
    }

    // MARK: 第 4 輪審查

    private func pointLink(_ link: URL, to f: URL) throws {
        if (try? FileManager.default.attributesOfItem(atPath: link.path)) != nil { try FileManager.default.removeItem(at: link) }
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: f)
    }
    private func read(_ f: URL) throws -> String { try String(contentsOf: f, encoding: .utf8) }

    /// 改 A 沒存就當掉，連結改指到內容一樣的 B，重開還原再存：不能寫進 B
    func testRestoredEditIsNotSavedIntoARepointedTarget() throws {
        let a = dir.appendingPathComponent("a.cpp"), b = dir.appendingPathComponent("b.cpp"), link = dir.appendingPathComponent("hw.cpp")
        for f in [a, b] { try "原文\n".write(to: f, atomically: true, encoding: .utf8) }
        for oldCopy in [false, true] {
            let key = "restart-\(UUID().uuidString)"
            try pointLink(link, to: a)
            if oldCopy {        // 舊版寫的副本：沒有 target 這一欄
                try CodeLabRecovery(directory: dir.appendingPathComponent("recovery"), owner: key)
                    .write(.init(path: link.path, text: "改 A\n", savedAt: Date(), diskModificationDate: nil, diskSize: nil, baseline: "原文\n"))
            } else {
                room("當掉前", open: link, key: key).writeRecovery("改 A\n", path: link.path)
            }
            try pointLink(link, to: b)
            let lab = room("重開", open: link, key: key)
            lab.chooseRecovery("restore")
            lab.answerForTest = "keep"
            XCTAssertFalse(lab.save("改 A\n", from: link.path, to: link.path), "\(oldCopy)")
            XCTAssertTrue(lab.dirtyForTest)
            for f in [a, b] { XCTAssertEqual(try read(f), "原文\n", "\(oldCopy)") }
            // 還原後又寫了一次備份、再當一次：還是記得原本的檔
            lab.writeRecovery("改 A 2\n", path: link.path)
            let again = room("再重開", open: link, key: key)
            again.chooseRecovery("restore")
            again.answerForTest = "keep"
            XCTAssertFalse(again.save("改 A 2\n", from: link.path, to: link.path), "\(oldCopy)")
            XCTAssertEqual(try read(b), "原文\n")
        }
    }

    /// 新副本記得當時的檔：連結和一般檔都沒換，還原後照常存回 A，不多問
    func testRestoredEditSavesNormallyWhenNothingMoved() throws {
        let a = dir.appendingPathComponent("a.cpp"), link = dir.appendingPathComponent("hw.cpp")
        try pointLink(link, to: a)
        for (file, text) in [(link, "改 1\n"), (a, "改 2\n")] {
            try "原文\n".write(to: a, atomically: true, encoding: .utf8)
            let key = "same-\(UUID().uuidString)"
            room("前", open: file, key: key).writeRecovery(text, path: file.path)
            let lab = room("後", open: file, key: key)
            lab.chooseRecovery("restore")
            lab.answerForTest = "cancel"
            XCTAssertTrue(lab.save(text, from: file.path, to: file.path))
            XCTAssertEqual(try read(a), text)
        }
    }

    /// 衝突視窗開著的時候，A 被換成指向 B 的連結，再按「用我的覆蓋」：要重新問，不能寫進 B，也不能把連結蓋掉
    func testTargetSwappedWhileAskingIsAskedAgain() throws {
        let a = dir.appendingPathComponent("hw.cpp"), b = dir.appendingPathComponent("b.cpp")
        try "原文\n".write(to: a, atomically: true, encoding: .utf8)
        try "B 的內容\n".write(to: b, atomically: true, encoding: .utf8)
        let lab = room("甲", open: a)
        try "別人改的\n".write(to: a, atomically: true, encoding: .utf8)
        lab.answerForTest = "keep"
        var asked = 0
        lab.whileAskingForTest = { [unowned self] in
            asked += 1
            if asked == 1 { try! self.pointLink(a, to: b) }
        }
        XCTAssertFalse(lab.save("我的\n", from: a.path, to: a.path))
        XCTAssertEqual(asked, 2)
        XCTAssertEqual(try read(b), "B 的內容\n")
        XCTAssertTrue(lab.dirtyForTest)
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: a.path), b.path)
    }

    /// 連結視窗開著時改指回原本的檔：照原本的檔再判斷一次，最後寫進 A
    func testTargetRestoredWhileAsking() throws {
        let a = dir.appendingPathComponent("a.cpp"), b = dir.appendingPathComponent("b.cpp"), link = dir.appendingPathComponent("hw.cpp")
        for f in [a, b] { try "原文\n".write(to: f, atomically: true, encoding: .utf8) }
        try pointLink(link, to: a)
        let lab = room("甲", open: link)
        lab.answerForTest = "cancel"
        try pointLink(link, to: b)
        lab.whileAskingForTest = { [unowned self] in try! self.pointLink(link, to: a) }
        XCTAssertFalse(lab.save("我的\n", from: link.path, to: link.path), "按了取消就是沒存")
        lab.whileAskingForTest = nil
        XCTAssertTrue(lab.save("我的\n", from: link.path, to: link.path))
        XCTAssertEqual([try read(a), try read(b)], ["我的\n", "原文\n"])
    }

    /// 舊版 App 讀新副本：多出來的欄位不影響
    func testOldAppCanReadTheNewCopy() throws {
        struct OldCopy: Codable { let path: String; let text: String; let savedAt: Date; let diskModificationDate: Date?; let diskSize: UInt64?; let baseline: String? }
        let r = CodeLabRecovery(directory: dir.appendingPathComponent("recovery"), owner: "k")
        try r.write(.init(path: "/x/hw.cpp", text: "字", savedAt: Date(), diskModificationDate: nil, diskSize: nil, baseline: nil, target: "/y/a.cpp"))
        let d = JSONDecoder(); d.dateDecodingStrategy = .millisecondsSince1970
        XCTAssertEqual(try d.decode(OldCopy.self, from: Data(contentsOf: r.ownURL(for: "/x/hw.cpp"))).text, "字")
    }

    // MARK: 舊格式副本（沒記當時的檔）、問的時候又被改

    /// 照舊版 App 的寫法：記路徑本身的修改時間與大小（連結就是連結自己的），沒有 target
    private func writeOldCopy(_ text: String, of file: URL, key: String) throws {
        let a = try FileManager.default.attributesOfItem(atPath: file.path)
        try CodeLabRecovery(directory: dir.appendingPathComponent("recovery"), owner: key)
            .write(.init(path: file.path, text: text, savedAt: Date(), diskModificationDate: a[.modificationDate] as? Date,
                         diskSize: (a[.size] as? NSNumber)?.uint64Value, baseline: "原文\n"))
    }
    private func restored(_ file: URL, key: String, answer: String) -> (lab: CodeLabView, asked: () -> Int) {
        let lab = room("重開", open: file, key: key)
        lab.chooseRecovery("restore")
        lab.answerForTest = answer
        var n = 0
        lab.whileAskingForTest = { n += 1 }
        return (lab, { n })
    }

    /// 舊版透過連結改 A 後當掉，連結被換成內容一樣的一般檔 B：不能不問就寫進 B
    func testOldCopyOfAReplacedLinkIsNotWrittenWithoutAsking() throws {
        let a = dir.appendingPathComponent("a.cpp"), file = dir.appendingPathComponent("hw.cpp"), key = "old-\(UUID().uuidString)"
        try "原文\n".write(to: a, atomically: true, encoding: .utf8)
        try pointLink(file, to: a)
        try writeOldCopy("改 A\n", of: file, key: key)
        try FileManager.default.removeItem(at: file)
        try "原文\n".write(to: file, atomically: true, encoding: .utf8)
        let (lab, asked) = restored(file, key: key, answer: "cancel")
        XCTAssertFalse(lab.save("改 A\n", from: file.path, to: file.path))
        XCTAssertEqual(asked(), 1)
        XCTAssertTrue(lab.dirtyForTest)
        XCTAssertEqual([try read(a), try read(file)], ["原文\n", "原文\n"])
        // 還原後又寫了備份、再當一次：現在的檔時間大小都對得上，還是要記得「當時就認不出來」
        lab.writeRecovery("改 A 2\n", path: file.path)
        let (again, askedAgain) = restored(file, key: key, answer: "load")
        XCTAssertFalse(again.save("改 A 2\n", from: file.path, to: file.path))
        XCTAssertEqual(askedAgain(), 1)
        XCTAssertEqual(try copies(), ["改 A 2\n"])
        XCTAssertEqual(try read(file), "原文\n")
        // 載入現在的版本之後就是這個檔了，照常存、不再問
        XCTAssertTrue(again.save("新的修改\n", from: file.path, to: file.path))
        XCTAssertEqual(askedAgain(), 1)
    }

    /// 舊副本一律先問一次，選「用我的覆蓋」才寫：時間大小跟當時一樣、不一樣、根本沒記，都一樣要問
    func testOldCopyCanStillBeSavedAfterAsking() throws {
        for kind in ["一樣", "時間不同", "沒記"] {
            let file = dir.appendingPathComponent("\(kind).cpp"), key = "old-\(UUID().uuidString)"
            try "原文\n".write(to: file, atomically: true, encoding: .utf8)
            if kind == "沒記" {
                try CodeLabRecovery(directory: dir.appendingPathComponent("recovery"), owner: key)
                    .write(.init(path: file.path, text: "我的\n", savedAt: Date(), diskModificationDate: nil, diskSize: nil, baseline: "原文\n"))
            } else { try writeOldCopy("我的\n", of: file, key: key) }
            if kind == "時間不同" { try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -60)], ofItemAtPath: file.path) }
            let (lab, asked) = restored(file, key: key, answer: "cancel")
            XCTAssertFalse(lab.save("我的\n", from: file.path, to: file.path), kind)
            XCTAssertEqual(try read(file), "原文\n", kind)
            lab.answerForTest = "keep"
            XCTAssertTrue(lab.save("我的\n", from: file.path, to: file.path), kind)
            XCTAssertEqual(asked(), 2, kind)
            XCTAssertEqual(try read(file), "我的\n", kind)
            XCTAssertTrue(lab.save("再改\n", from: file.path, to: file.path), kind)
            XCTAssertEqual(asked(), 2, "存好之後就認得了：\(kind)")
        }
    }

    /// 整個資料夾被換成另一份（不是連結），同名檔的內容、時間、大小都一樣：不能不問就寫進去
    func testOldCopyInAReplacedFolderIsAskedFirst() throws {
        let fm = FileManager.default, folder = dir.appendingPathComponent("作業"), file = folder.appendingPathComponent("hw.cpp")
        let stamp = Date(timeIntervalSince1970: 1_700_000_000), key = "old-\(UUID().uuidString)"
        func make() throws {
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            try "原文\n".write(to: file, atomically: true, encoding: .utf8)
            try fm.setAttributes([.modificationDate: stamp], ofItemAtPath: file.path)
        }
        try make()
        try writeOldCopy("改舊的\n", of: file, key: key)
        try fm.moveItem(at: folder, to: dir.appendingPathComponent("搬走"))
        try make()
        let (lab, asked) = restored(file, key: key, answer: "cancel")
        XCTAssertFalse(lab.save("改舊的\n", from: file.path, to: file.path))
        XCTAssertEqual(asked(), 1)
        XCTAssertEqual(try read(file), "原文\n")
        XCTAssertTrue(lab.dirtyForTest)
    }

    /// 資料夾是連結、改指到另一個資料夾，裡面同名檔的內容、時間、大小都一樣：還是要問，而且不能覆蓋
    func testOldCopyUnderARepointedFolder() throws {
        let fm = FileManager.default, one = dir.appendingPathComponent("一"), two = dir.appendingPathComponent("二"), folder = dir.appendingPathComponent("作業")
        let stamp = Date(timeIntervalSince1970: 1_700_000_000), key = "old-\(UUID().uuidString)", file = folder.appendingPathComponent("hw.cpp")
        for d in [one, two] {
            try fm.createDirectory(at: d, withIntermediateDirectories: true)
            try "原文\n".write(to: d.appendingPathComponent("hw.cpp"), atomically: true, encoding: .utf8)
            try fm.setAttributes([.modificationDate: stamp], ofItemAtPath: d.appendingPathComponent("hw.cpp").path)
        }
        try pointLink(folder, to: one)
        try writeOldCopy("改一\n", of: file, key: key)
        try pointLink(folder, to: two)
        let (lab, asked) = restored(file, key: key, answer: "keep")
        XCTAssertFalse(lab.save("改一\n", from: file.path, to: file.path))
        XCTAssertEqual(asked(), 1)
        for d in [one, two] { XCTAssertEqual(try read(d.appendingPathComponent("hw.cpp")), "原文\n") }
    }

    /// 衝突視窗開著時，同一個檔又被改成 C：按覆蓋或載入都不能照舊的 B 做，要用 C 再問一次
    func testSameFileChangedAgainWhileAsking() throws {
        for answer in ["keep", "load"] {
            let f = dir.appendingPathComponent("\(answer).cpp")
            try "原文\n".write(to: f, atomically: true, encoding: .utf8)
            let lab = room("甲", open: f)
            try "別人 B\n".write(to: f, atomically: true, encoding: .utf8)
            lab.answerForTest = answer
            var asked = 0
            lab.whileAskingForTest = { [unowned lab] in
                asked += 1
                if asked == 1 { try! "別人 C\n".write(to: f, atomically: true, encoding: .utf8) } else { lab.answerForTest = "cancel" }
            }
            XCTAssertFalse(lab.save("我的\n", from: f.path, to: f.path), answer)
            XCTAssertEqual(asked, 2, answer)
            XCTAssertEqual(try read(f), "別人 C\n", answer)
            XCTAssertTrue(lab.dirtyForTest, answer)
            XCTAssertEqual(try copies(), [], "重問之前不先另存，不然會多出一份：\(answer)")
            // 看過 C 之後再決定：照答案做
            lab.whileAskingForTest = nil
            lab.answerForTest = answer
            XCTAssertEqual(lab.save("我的\n", from: f.path, to: f.path), answer == "keep")
            XCTAssertEqual(try read(f), answer == "keep" ? "我的\n" : "別人 C\n")
        }
        XCTAssertEqual(try copies(), ["我的\n"])
    }

    // MARK: 覆寫批次第 1 輪審查

    /// 選了「我的修改另存一份」之後才發現檔案被刪掉、或又變回打開時的樣子（不用再問了）：還是要另存，不能寫回原檔
    func testChosenCopyIsMadeEvenIfNothingIsLeftToAsk() throws {
        let fm = FileManager.default
        for readOnly in [false, true] {
            for deleted in [true, false] where !(readOnly && !deleted) {
                let name = "\(readOnly)-\(deleted)", f = dir.appendingPathComponent("\(name).cpp"), key = "gone-\(UUID().uuidString)", mine = "我的 \(name)\n"
                try "原文\n".write(to: f, atomically: true, encoding: .utf8)
                if readOnly { try fm.setAttributes([.posixPermissions: 0o444], ofItemAtPath: f.path) }
                let lab = room("甲", open: f, key: key)
                lab.writeRecovery(mine, path: f.path)
                if !readOnly { try "別人改的\n".write(to: f, atomically: true, encoding: .utf8) }
                var asked = 0
                lab.whileAskingForTest = {
                    asked += 1
                    try! fm.removeItem(at: f)
                    if !deleted { try! "原文\n".write(to: f, atomically: true, encoding: .utf8) }
                }
                XCTAssertFalse(lab.save(mine, from: f.path, to: f.path), name)
                XCTAssertEqual(asked, 1, name)
                XCTAssertTrue(try copies().contains(mine), name)
                let backup = CodeLabRecovery(directory: dir.appendingPathComponent("recovery"), owner: key).ownURL(for: f.path)
                if deleted {
                    XCTAssertFalse(fm.fileExists(atPath: f.path), "不能自己把刪掉的檔重建回來：\(name)")
                    XCTAssertTrue(lab.dirtyForTest, name)
                    XCTAssertTrue(fm.fileExists(atPath: backup.path), "沒存進原檔，復原副本要留著：\(name)")
                } else {
                    XCTAssertEqual(try read(f), "原文\n", name)
                    XCTAssertFalse(lab.dirtyForTest, "已載入磁碟上的版本：\(name)")
                }
            }
        }
    }

    /// 別人改了內容、又設成只准寫不准讀：讀不到不等於沒改過
    func testUnreadableFileIsAskedBeforeOverwriting() throws {
        let f = dir.appendingPathComponent("hw.cpp"), fm = FileManager.default
        try "原文\n".write(to: f, atomically: true, encoding: .utf8)
        let lab = room("甲", open: f)
        try "別人改的\n".write(to: f, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o222], ofItemAtPath: f.path)
        defer { try? fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: f.path) }
        var asked = 0
        lab.whileAskingForTest = { asked += 1 }
        for answer in ["cancel", "load"] {
            lab.answerForTest = answer
            XCTAssertFalse(lab.save("我的\n", from: f.path, to: f.path), answer)
            XCTAssertTrue(lab.dirtyForTest, answer)
        }
        XCTAssertEqual(asked, 2)
        XCTAssertEqual(try copies(), ["我的\n"])
        try fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: f.path)
        XCTAssertEqual(try read(f), "別人改的\n")
        try fm.setAttributes([.posixPermissions: 0o222], ofItemAtPath: f.path)
        lab.answerForTest = "keep"
        XCTAssertTrue(lab.save("我的\n", from: f.path, to: f.path), "明確選了覆蓋才寫")
        try fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: f.path)
        XCTAssertEqual(try read(f), "我的\n")
    }

    /// 別人只加了結尾空白行、只換了換行格式：也是別人的修改，不能無聲蓋掉
    func testExternalTrailingBlankLineIsNotOverwritten() throws {
        for theirs in ["原文\n\n", "原文", "原文\r\n"] {
            let f = dir.appendingPathComponent("\(UUID().uuidString).cpp")
            try "原文\n".write(to: f, atomically: true, encoding: .utf8)
            let lab = room("甲", open: f)
            try Data(theirs.utf8).write(to: f)
            lab.answerForTest = "cancel"
            var asked = 0
            lab.whileAskingForTest = { asked += 1 }
            XCTAssertFalse(lab.save("我的\n", from: f.path, to: f.path), theirs.debugDescription)
            XCTAssertEqual(asked, 1, theirs.debugDescription)
            XCTAssertEqual(try Data(contentsOf: f), Data(theirs.utf8))
            XCTAssertTrue(lab.dirtyForTest)
        }
    }

    /// 每次問的時候檔案都又被改：最多重問 3 次就停，編輯內容和復原副本都留著
    func testFileThatKeepsChangingStopsAsking() throws {
        for answer in ["keep", "load"] {
            let f = dir.appendingPathComponent("\(answer).cpp"), key = "busy-\(UUID().uuidString)"
            try "原文\n".write(to: f, atomically: true, encoding: .utf8)
            let lab = room("甲", open: f, key: key)
            lab.writeRecovery("我的\n", path: f.path)
            try "別人 0\n".write(to: f, atomically: true, encoding: .utf8)
            lab.answerForTest = answer
            var asked = 0
            lab.whileAskingForTest = { [unowned lab] in
                asked += 1
                try! "別人 \(asked)\n".write(to: f, atomically: true, encoding: .utf8)
                if asked > 8 { lab.answerForTest = "cancel" }       // 沒有上限的話，測試自己要停得下來
            }
            XCTAssertFalse(lab.save("我的\n", from: f.path, to: f.path), answer)
            XCTAssertEqual(asked, 4, "第一次加重問 3 次：\(answer)")
            XCTAssertEqual(try read(f), "別人 4\n", answer)
            XCTAssertTrue(lab.dirtyForTest, answer)
            let backup = CodeLabRecovery(directory: dir.appendingPathComponent("recovery"), owner: key).ownURL(for: f.path)
            XCTAssertTrue(FileManager.default.fileExists(atPath: backup.path), answer)
            // 不再變了：下一次存檔重新算次數，照樣能存
            lab.whileAskingForTest = nil
            lab.answerForTest = "keep"
            XCTAssertTrue(lab.save("我的\n", from: f.path, to: f.path), answer)
            XCTAssertEqual(try read(f), "我的\n", answer)
        }
        XCTAssertEqual(try copies(), [])
    }

    /// 唯讀檔的詢問視窗開著時原檔換了內容：另存後載入的要是新的內容
    func testReadOnlyFileChangedWhileAsking() throws {
        let f = dir.appendingPathComponent("hw.cpp"), fm = FileManager.default
        try "原文\n".write(to: f, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o444], ofItemAtPath: f.path)
        let lab = room("甲", open: f)
        var asked = 0
        lab.whileAskingForTest = {
            asked += 1
            if asked == 1 {
                try! fm.removeItem(at: f)
                try! "老師更新\n".write(to: f, atomically: true, encoding: .utf8)
                try! fm.setAttributes([.posixPermissions: 0o444], ofItemAtPath: f.path)
            }
        }
        XCTAssertFalse(lab.save("我的\n", from: f.path, to: f.path))
        XCTAssertEqual(asked, 2)
        XCTAssertEqual(try copies(), ["我的\n"])
        XCTAssertEqual(try read(f), "老師更新\n")
        XCTAssertFalse(lab.dirtyForTest)
        XCTAssertTrue(lab.save("老師更新\n", from: f.path, to: f.path), "載入的是新的內容，沒改就算存好")
    }
}
