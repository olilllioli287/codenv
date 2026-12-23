import XCTest
@testable import Workbench

final class VocabCoreTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent("vocab-tests").appendingPathComponent(UUID().uuidString)
    private let fm = FileManager.default

    func testSRS() {
        let date = Date(timeIntervalSince1970: 0)
        let cal = Calendar(identifier: .gregorian)
        for (reps, interval, expected) in [(0, 0, [0,1,1,4]), (1,1,[0,1,6,6]),
                                           (1,4,[0,5,6,13]), (2,6,[0,7,15,20])] {
            let old = VocabSRS(intervalDays: interval, due: date, reps: reps)
            let states = VocabRating.allCases.map { old.rated($0, at: date, calendar: cal) }
            XCTAssertEqual(states.map(\.intervalDays), expected)
            XCTAssertEqual(states.map(\.ease), [2.3,2.35,2.5,2.65])
            XCTAssertEqual(states.map(\.reps), [0,reps+1,reps+1,reps+1])
            XCTAssertEqual(states[0].due, date.addingTimeInterval(600))
            XCTAssertEqual(states[0].lapses, 1)
            XCTAssertEqual(states[0].rated(.easy, at: date, calendar: cal).intervalDays, 4)
        }
        for reps in 0...5 {
            for days in 0...50 {
                let old = VocabSRS(ease: 1.3, intervalDays: days, due: date, reps: reps)
                let states = VocabRating.allCases.map { old.rated($0, at: date, calendar: cal) }
                XCTAssertTrue(states.allSatisfy { $0.ease >= 1.3 })
                XCTAssertEqual(states.map(\.intervalDays), states.map(\.intervalDays).sorted())
            }
        }
    }

    @MainActor func testQueue() async throws {
        XCTAssertNotNil(ClaudeTestRoots.unitRoot)
        XCTAssertEqual(Edition.support("vocab"), ClaudeTestRoots.unitRoot?.appendingPathComponent("vocab"))
        var date = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-01-01T15:40:00Z"))
        let zone = try XCTUnwrap(TimeZone(secondsFromGMT: 28800))
        let store = try VocabStore(root: root, now: { date }, timeZone: zone)
        XCTAssertEqual(store.dailyLimit, 20)
        XCTAssertEqual(store.queue().count, 5)
        store.dailyLimit = 2
        let keys = store.queue().map(\.id)
        XCTAssertEqual(keys.count, 2)
        try store.setNote("測試", for: keys[0])
        XCTAssertEqual(store.queue().count, 2)
        try store.rate(keys[1], .again)
        date.addTimeInterval(60)
        try store.rate(keys[0], .again)
        XCTAssertTrue(store.queue().isEmpty)
        date.addTimeInterval(600)
        XCTAssertEqual(store.queue().map(\.id), keys.reversed())
        try store.rate(keys[1], .again)
        date.addTimeInterval(540)
        let reopened = try VocabStore(root: root, now: { date }, timeZone: zone, dailyLimit: 2)
        XCTAssertEqual(reopened.queue().count, 3)
        XCTAssertEqual(reopened.queue().first?.id, keys[0])
        date.addTimeInterval(60)
        try reopened.rate(keys[1], .again)
        XCTAssertEqual(reopened.queue().count, 3)
        XCTAssertEqual(reopened.progress[keys[0]]?.note, "測試")
        XCTAssertEqual(try reopened.reviews().count, 4)
    }

    @MainActor func testCorruption() async throws {
        let initial = try VocabStore(root: root)
        let key = try XCTUnwrap(initial.queue().first?.id)
        let files = ["decks.json", "progress.json"]
        let broken = Data("{".utf8)
        for file in files { try broken.write(to: root.appendingPathComponent(file)) }
        let store = try VocabStore(root: root)
        XCTAssertTrue(store.decks.isEmpty)
        for file in files {
            XCTAssertTrue(store.loadErrors.contains(.corrupt(file)))
            let backup = try XCTUnwrap(fm.contentsOfDirectory(atPath: root.path).first {
                $0.hasPrefix(file + ".corrupt-")
            })
            XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent(backup)), broken)
            XCTAssertFalse(fm.fileExists(atPath: root.appendingPathComponent(file).path))
        }
        XCTAssertThrowsError(try store.setNote("測試", for: key))
        XCTAssertThrowsError(try store.rate(key, .good))
        XCTAssertTrue(try VocabStore(root: root).progressLocked)
        try store.restartProgress()
        XCTAssertThrowsError(try store.rate(key, .hard)) { XCTAssertEqual($0 as? VocabError, .cardNotFound) }
        try JSONEncoder().encode(initial.decks).write(to: root.appendingPathComponent("decks.json"))
        let restored = try VocabStore(root: root)
        try restored.rate(key, .hard)
        let log = root.appendingPathComponent("reviews.jsonl")
        let prefix = try Data(contentsOf: log) + Data("bad\n{".utf8)
        try prefix.write(to: log)
        try restored.rate(key, .easy)
        XCTAssertTrue(try Data(contentsOf: log).starts(with: prefix))
        XCTAssertEqual(try restored.reviews().map(\.rating), [.hard,.easy])
        XCTAssertFalse(try VocabStore(root: root).progressLocked)
    }

    private func install(_ body: String, name: String = "fake") throws {
        let dir = root.appendingPathComponent("adapters/" + name)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("run")
        try ("#!/bin/sh\n[ \"$1\" = sync ] && [ \"$2\" = --cache ] && [ -d \"$3\" ] || exit 3\n" + body)
            .write(to: file, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path)
        try warmUpScript(file.path, [])      // 沒給 sync 就在第一行結束，不會執行 body
    }

    private func payload(_ name: String = "fake", audio: String = "ok.mp3") -> String {
        #"echo '{"version":1,"decks":[{"id":"coding","name":"test","source":"\#(name)","cards":[{"id":"loop","word":"loop","meaning":"迴圈","examples":[],"audioPath":"\#(audio)"}]}]}'"#
    }

    @MainActor func testSync() async throws {
        let store = try VocabStore(root: root)
        for name in ["other", "fake"] {
            try install(payload(name), name: name)
            try await store.sync(name: name)
        }
        let key = try XCTUnwrap(store.queue().last?.id)
        try store.setNote("保留", for: key)
        try store.rate(key, .good)
        try install(#"echo '{"version":1,"decks":[]}'"#)
        try await store.sync(name: "fake")
        XCTAssertEqual(store.decks.map(\.source), ["mock","other"])
        let restored = try VocabStore(root: root)
        XCTAssertEqual(restored.progress[key]?.note, "保留")
        XCTAssertEqual(restored.progress[key]?.state?.reps, 1)
        try install(payload())
        try await restored.sync(name: "fake")
        XCTAssertFalse(restored.queue().contains { $0.id == key })
    }

    @MainActor func testOutputLimitAndPlayback() async throws {
        let store = try VocabStore(root: root, adapterTimeout: 20)
        try install(payload())
        try await store.sync(name: "fake")
        let item = try XCTUnwrap(store.queue().last)
        let file = root.appendingPathComponent("cache/fake/ok.mp3")
        try Data([1]).write(to: file)
        XCTAssertNotNil(store.audioURL(for: item))
        try fm.moveItem(at: file, to: root.appendingPathComponent("original"))
        try fm.createSymbolicLink(at: file, withDestinationURL: root.appendingPathComponent("original"))
        XCTAssertNil(store.audioURL(for: item))
        let url = root.appendingPathComponent("decks.json")
        let original = try Data(contentsOf: url)
        try install("exec /bin/dd if=/dev/zero bs=1000000 count=51")
        do { try await store.sync(name: "fake"); XCTFail() }
        catch { XCTAssertEqual(error as? VocabError, .tooLarge) }
        XCTAssertEqual(try Data(contentsOf: url), original)
    }

    @MainActor func testDailyLimitAfterReload() async throws {
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        let decks = (0..<3).map {
            VocabDeck(id: String($0), name: "測試", source: "fake", cards: VocabMock.deck.cards)
        }
        try JSONEncoder().encode(decks).write(to: root.appendingPathComponent("decks.json"))
        let date = Date(timeIntervalSince1970: 0)
        let store = try VocabStore(root: root, now: { date }, dailyLimit: 10)
        XCTAssertEqual(store.queue().count, 10)
        for item in store.queue() { try store.rate(item.id, .again) }
        let reopened = try VocabStore(root: root, now: { date }, dailyLimit: 10)
        XCTAssertTrue(reopened.queue().isEmpty)
        reopened.dailyLimit = 12
        XCTAssertEqual(reopened.queue().count, 2)
    }

    @MainActor func testFailures() async throws {
        // 只有逾時那題用 0.5 秒；其他題驗的是結果，逾時太短會在機器忙時先逾時（新腳本第一次執行要先掃描）
        let store = try VocabStore(root: root, adapterTimeout: 20)
        let quick = try VocabStore(root: root, adapterTimeout: 0.5)
        let url = root.appendingPathComponent("decks.json")
        let original = try Data(contentsOf: url)
        let cache = root.appendingPathComponent("cache/fake")
        try fm.createDirectory(at: cache, withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: cache.appendingPathComponent("link"), withDestinationURL: root)
        let cases: [(String,VocabError)] = [
            ("echo private >&2; echo private; exit 77", .credentials),
            ("exec /bin/sleep 5", .timeout), ("echo private", .invalid),
            (payload("other"), .invalid), (payload(audio: "/outside"), .invalid),
            (payload(audio: "../outside"), .invalid), (payload(audio: "link/missing"), .invalid)
        ]
        for (body, expected) in cases {
            try install(body)
            do { try await (expected == .timeout ? quick : store).sync(name: "fake"); XCTFail() }
            catch {
                XCTAssertEqual(error as? VocabError, expected)
                XCTAssertFalse(error.localizedDescription.contains("private"))
            }
            XCTAssertEqual(try Data(contentsOf: url), original)
            XCTAssertEqual(store.decks, [VocabMock.deck])
            XCTAssertEqual(quick.decks, [VocabMock.deck])
        }
        for name in ["", "../fake", "a.b", "mock", "fake\n"] {
            do { try await store.sync(name: name); XCTFail() }
            catch { XCTAssertEqual(error as? VocabError, .invalid) }
        }
    }

    func testInheritedOutput() async throws {
        // 孫行程睡得比逾時久：若誤等它放開輸出，一定會變成逾時而失敗，不靠短逾時分辨
        let adapter = ExternalVocabAdapter(name: "fake", root: root, timeout: 20)
        // 寫端先關閉時，仍須等主行程退出才能判定結果。
        try install("exec 1>&-\nexec /bin/sh -c 'exit 77'")
        do { _ = try await adapter.sync(); XCTFail() }
        catch { XCTAssertEqual(error as? VocabError, .credentials) }

        for code in [0, 77] {
            try? fm.removeItem(at: childFile("fake"))     // 不讀到上一輪的
            try install("/bin/sleep 60 &\n" + recordChild + payload() + "\nexit \(code)")
            do {
                let decks = try await adapter.sync()
                XCTAssertEqual(code, 0)
                XCTAssertEqual(decks.count, 1)
            } catch {
                XCTAssertEqual(code, 77)
                XCTAssertEqual(error as? VocabError, .credentials)
            }
            try await checkChildGone()
        }
    }

    /// 腳本生出孫行程後記下「行程組 PID」；先寫暫存檔再改名，不會讀到寫一半的。
    private let recordChild = "echo \"$$ $!\" > \"$3/pid.tmp\"\n/bin/mv \"$3/pid.tmp\" \"$3/pid\"\n"
    private func childFile(_ name: String) -> URL { root.appendingPathComponent("cache/\(name)/pid") }

    private func child(_ name: String) -> (group: pid_t, pid: pid_t)? {
        guard let text = try? String(contentsOf: childFile(name), encoding: .utf8), text.hasSuffix("\n") else { return nil }
        let ids = text.split(whereSeparator: \.isWhitespace).compactMap { pid_t($0) }
        return ids.count == 2 && ids.allSatisfy { $0 > 1 } ? (ids[0], ids[1]) : nil
    }

    /// 收掉漏殺的孫行程。只有它還在我們那支腳本的行程組裡才送訊號；編號被別人重用、或確認不了就不送。
    @discardableResult private func killLeftover(_ child: (group: pid_t, pid: pid_t)) -> Bool {
        guard child.pid > 1, child.group > 1, child.group != getpgrp(), getpgid(child.pid) == child.group else { return false }
        return kill(child.pid, SIGKILL) == 0
    }

    func testLeftoverCleanupOnlyTouchesOwnGroup() throws {
        let other = Process()
        other.executableURL = URL(fileURLWithPath: "/bin/sleep")
        other.arguments = ["30"]
        try other.run()
        defer { if other.isRunning { other.terminate() } }
        let pid = other.processIdentifier, group = getpgid(pid)
        XCTAssertFalse(killLeftover((group + 1, pid)), "不是那個行程組就不送")
        XCTAssertFalse(killLeftover((getpgrp(), getpid())), "不碰測試自己")
        XCTAssertTrue(other.isRunning)
        XCTAssertTrue(killLeftover((group, pid)))
        other.waitUntilExit()
        XCTAssertEqual(other.terminationStatus, SIGKILL)
        XCTAssertFalse(killLeftover((group, pid)), "已經結束就不送")
    }

    /// 確認孫行程已結束就不再送訊號；等不到才收掉並算失敗。
    private func checkChildGone(_ name: String = "fake") async throws {
        let child = try XCTUnwrap(self.child(name))
        var gone = false
        defer { if !gone { killLeftover(child) } }
        for _ in 0..<50 {
            if kill(child.pid, 0) == -1 && errno == ESRCH { gone = true; return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("孫行程仍在執行")
    }

    func testAbortGroup() async throws {
        for mode in ["timeout", "cancel", "limit"] {
            try install("/bin/sleep 30 &\n" + recordChild +
                (mode == "limit" ? "/bin/dd if=/dev/zero bs=1000000 count=51\n" : "") + "wait", name: mode)
            var checked = false
            // 逾時前孫行程要先生出來才驗得到「整組殺掉」；機器忙到來不及，就放寬後重跑一次
            for limit in mode == "timeout" ? [0.5, 2, 8] : [20] {
                try? fm.removeItem(at: childFile(mode))
                let adapter = ExternalVocabAdapter(name: mode, root: root, timeout: limit)
                let task = Task { try await adapter.sync() }
                if mode == "cancel" {
                    for _ in 0..<1000 where child(mode) == nil { try await Task.sleep(for: .milliseconds(10)) }
                    task.cancel()
                }
                do { _ = try await task.value; XCTFail() }
                catch {
                    if mode == "cancel" { XCTAssertTrue(error is CancellationError) }
                    else { XCTAssertEqual(error as? VocabError, mode == "timeout" ? .timeout : .tooLarge) }
                }
                if child(mode) != nil {
                    try await checkChildGone(mode)
                    checked = true
                    break
                }
            }
            XCTAssertTrue(checked, "\(mode)：孫行程沒有生出來，等於沒驗到")
        }
    }

    func testCacheLink() async throws {
        try install(payload())
        let outside = root.appendingPathComponent("outside")
        try fm.createDirectory(at: outside, withIntermediateDirectories: false)
        try fm.createSymbolicLink(at: root.appendingPathComponent("cache"), withDestinationURL: outside)
        do { _ = try await ExternalVocabAdapter(name: "fake", root: root).sync(); XCTFail() }
        catch { XCTAssertEqual(error as? VocabError, .invalid) }
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: outside.path), [])
    }

    @MainActor func testDeckLock() async throws {
        try install(payload())
        let url = root.appendingPathComponent("decks.json")
        try Data("{".utf8).write(to: url)
        let first = try VocabStore(root: root)
        let second = try VocabStore(root: root)
        for store in [second, first] {
            XCTAssertTrue(store.loadErrors.contains(.corrupt("decks.json")))
            do { try await store.sync(name: "fake"); XCTFail() }
            catch { XCTAssertEqual(error as? VocabError, .corrupt("decks.json")) }
            XCTAssertFalse(fm.fileExists(atPath: url.path))
        }
        try JSONEncoder().encode([VocabMock.deck]).write(to: url)
        let repaired = try VocabStore(root: root)
        try await repaired.sync(name: "fake")
        XCTAssertEqual(repaired.decks.map(\.source), ["mock", "fake"])
    }

    @MainActor func testAvailableAdaptersFiltering() throws {
        let store = try VocabStore(root: root)
        XCTAssertEqual(store.availableAdapters(), [])

        let adaptersDir = store.adaptersDirectory
        try fm.createDirectory(at: adaptersDir, withIntermediateDirectories: true)

        // 合法且可執行
        try install(payload("alpha_1"), name: "alpha_1")
        try install(payload("Beta-2"), name: "Beta-2")

        // 名稱保留（mock）或含非法字元：忽略
        try install(payload("mock"), name: "mock")
        for bad in ["bad.name", "bad name", "中文"] {
            let dir = adaptersDir.appendingPathComponent(bad)
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            let run = dir.appendingPathComponent("run")
            try "#!/bin/sh\nexit 0\n".write(to: run, atomically: true, encoding: .utf8)
            try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: run.path)
        }

        // run 不可執行：忽略
        let nonExecDir = adaptersDir.appendingPathComponent("non_exec")
        try fm.createDirectory(at: nonExecDir, withIntermediateDirectories: true)
        let nonExecRun = nonExecDir.appendingPathComponent("run")
        try "#!/bin/sh\nexit 0\n".write(to: nonExecRun, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: nonExecRun.path)

        // 沒有 run 檔：忽略
        try fm.createDirectory(at: adaptersDir.appendingPathComponent("missing_run"), withIntermediateDirectories: true)

        // run 是資料夾（即使帶 +x 權限）：忽略
        let runIsDir = adaptersDir.appendingPathComponent("dir_run/run")
        try fm.createDirectory(at: runIsDir, withIntermediateDirectories: true)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: runIsDir.path)

        // 一般檔案而非資料夾：忽略
        let plainFile = adaptersDir.appendingPathComponent("plain_file")
        try "x".write(to: plainFile, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: plainFile.path)

        XCTAssertEqual(store.availableAdapters(), ["Beta-2", "alpha_1"])
    }

    @MainActor func testMockDeckHiddenWhenRealDeckExistsAndRestoredWithProgress() async throws {
        var date = Date(timeIntervalSince1970: 1_700_000_000)
        let zone = try XCTUnwrap(TimeZone(secondsFromGMT: 28800))
        let store = try VocabStore(root: root, now: { date }, timeZone: zone)

        let mockQueue = store.queue()
        XCTAssertEqual(mockQueue.count, 5)
        XCTAssertTrue(mockQueue.allSatisfy { $0.id.source == "mock" })

        let goodKey = mockQueue[0].id
        let againKey = mockQueue[1].id
        try store.setNote("範例筆記", for: goodKey)
        try store.rate(goodKey, .good)
        try store.rate(againKey, .again)

        date.addTimeInterval(900) // 讓 .again 到期（+15 分鐘）
        XCTAssertEqual(store.queue().first?.id, againKey)

        // 同步真實來源後：今日佇列隱藏 mock，但不刪 mock 字庫與進度
        try install(#"echo '{"version":1,"decks":[{"id":"d1","name":"真實字庫","source":"real","cards":[{"id":"c1","word":"alpha","meaning":"甲","examples":[]},{"id":"c2","word":"beta","meaning":"乙","examples":[]}]}]}'"#, name: "real")
        let summary = try await store.sync(name: "real")
        XCTAssertEqual(summary.cardCount, 2)
        XCTAssertEqual(summary.deckCount, 1)
        XCTAssertTrue(store.hasRealDecks)

        let realQueue = store.queue()
        XCTAssertEqual(realQueue.map(\.id.source), ["real", "real"])
        XCTAssertFalse(realQueue.contains { $0.id.source == "mock" })
        XCTAssertTrue(store.decks.contains { $0.source == "mock" })
        let savedDecks = try JSONDecoder().decode([VocabDeck].self, from: Data(contentsOf: root.appendingPathComponent("decks.json")))
        XCTAssertTrue(savedDecks.contains { $0.source == "mock" })
        XCTAssertEqual(store.progress[goodKey]?.note, "範例筆記")
        XCTAssertEqual(store.progress[goodKey]?.state?.reps, 1)

        // 之後沒有任何真實字庫時，mock 回到今日佇列且保留原進度
        try install(#"echo '{"version":1,"decks":[]}'"#, name: "real")
        _ = try await store.sync(name: "real")
        XCTAssertFalse(store.hasRealDecks)

        let restoredQueue = store.queue()
        XCTAssertTrue(restoredQueue.allSatisfy { $0.id.source == "mock" })
        XCTAssertEqual(restoredQueue.first?.id, againKey)
        XCTAssertFalse(restoredQueue.contains { $0.id == goodKey })
        XCTAssertEqual(store.progress[goodKey]?.note, "範例筆記")
        XCTAssertEqual(store.progress[goodKey]?.state?.reps, 1)
    }

    @MainActor func testMockDeckStaysVisibleWhenRealDecksAreAllEmpty() async throws {
        var date = Date(timeIntervalSince1970: 1_700_000_000)
        let zone = try XCTUnwrap(TimeZone(secondsFromGMT: 28800))
        let store = try VocabStore(root: root, now: { date }, timeZone: zone)

        let mockQueue = store.queue()
        XCTAssertEqual(mockQueue.count, 5)
        let goodKey = mockQueue[0].id
        let againKey = mockQueue[1].id
        try store.setNote("空字庫測試筆記", for: goodKey)
        try store.rate(goodKey, .good)
        try store.rate(againKey, .again)
        date.addTimeInterval(900)

        // 同步真實來源但回傳的所有字庫都是空的：範例字庫應照常顯示
        try install(#"echo '{"version":1,"decks":[{"id":"e1","name":"空字庫一","source":"real","cards":[]},{"id":"e2","name":"空字庫二","source":"real","cards":[]}]}'"#, name: "real")
        let emptySummary = try await store.sync(name: "real")
        XCTAssertEqual(emptySummary.deckCount, 2)
        XCTAssertEqual(emptySummary.cardCount, 0)
        XCTAssertTrue(store.decks.contains { $0.source == "real" })
        XCTAssertFalse(store.hasRealDecks)

        XCTAssertEqual(store.visibleDecks, [VocabMock.deck])
        let stillMockQueue = store.queue()
        XCTAssertEqual(stillMockQueue.count, 4)
        XCTAssertTrue(stillMockQueue.allSatisfy { $0.id.source == "mock" })
        XCTAssertEqual(stillMockQueue.first?.id, againKey)
        XCTAssertFalse(stillMockQueue.contains { $0.id == goodKey })

        // 只要任一非 mock 字庫有至少一張卡，就隱藏範例字庫
        try install(#"echo '{"version":1,"decks":[{"id":"e3","name":"空字庫三","source":"other","cards":[]},{"id":"nonempty","name":"有效字庫","source":"other","cards":[{"id":"c1","word":"resilient","meaning":"有韌性的","examples":[]}]}]}'"#, name: "other")
        _ = try await store.sync(name: "other")
        XCTAssertTrue(store.hasRealDecks)
        let realQueue = store.queue()
        XCTAssertEqual(realQueue.map(\.id.source), ["other"])
        XCTAssertEqual(realQueue.map(\.card.id), ["c1"])

        // 該來源再次同步成空字庫（字庫仍在但 0 張卡）時，範例字庫應恢復顯示並保留進度
        try install(#"echo '{"version":1,"decks":[{"id":"nonempty","name":"變空字庫","source":"other","cards":[]}]}'"#, name: "other")
        _ = try await store.sync(name: "other")
        XCTAssertTrue(store.decks.contains { $0.source == "other" })
        XCTAssertFalse(store.hasRealDecks)

        let restoredQueue = store.queue()
        XCTAssertEqual(restoredQueue.count, 4)
        XCTAssertTrue(restoredQueue.allSatisfy { $0.id.source == "mock" })
        XCTAssertEqual(restoredQueue.first?.id, againKey)
        XCTAssertFalse(restoredQueue.contains { $0.id == goodKey })
        XCTAssertEqual(store.progress[goodKey]?.note, "空字庫測試筆記")
    }

    @MainActor func testLargeDeck10000CardsPerformance() throws {
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let zone = try XCTUnwrap(TimeZone(secondsFromGMT: 28800))

        let cards = (0..<10_000).map { i in
            VocabCard(
                id: "card-\(i)",
                word: "word\(i)",
                phonetic: "/wɜːrd/",
                partOfSpeech: "n.",
                meaning: "單字 \(i)",
                examples: [VocabExample(en: "Example sentence \(i).", zh: "例句 \(i)。")]
            )
        }
        let deck = VocabDeck(id: "big", name: "萬字庫", source: "large", cards: cards)
        try JSONEncoder().encode([VocabMock.deck, deck]).write(to: root.appendingPathComponent("decks.json"))

        // 預先放入 2,000 筆既有進度（含 50 張到期卡），模擬真實長期使用
        var seedProgress: [VocabKey: VocabProgress] = [:]
        seedProgress.reserveCapacity(2_000)
        for i in 0..<2_000 {
            let key = VocabKey(source: "large", deckID: "big", cardID: "card-\(i)")
            let due = i < 50 ? date.addingTimeInterval(Double(-60 * (50 - i))) : date.addingTimeInterval(86400 * 5)
            seedProgress[key] = VocabProgress(
                state: VocabSRS(ease: 2.5, intervalDays: 5, due: due, reps: 2, lapses: 0),
                firstReviewed: date.addingTimeInterval(-86400 * 10),
                note: ""
            )
        }
        try JSONEncoder().encode(seedProgress).write(to: root.appendingPathComponent("progress.json"))

        let clock = ContinuousClock()

        var loadedStore: VocabStore?
        let reloadDuration = try clock.measure {
            loadedStore = try VocabStore(root: root, now: { date }, timeZone: zone, dailyLimit: 20)
        }
        let store = try XCTUnwrap(loadedStore)
        XCTAssertEqual(store.decks.last?.cards.count, 10_000)
        XCTAssertLessThan(reloadDuration, .seconds(1), "10,000 張卡重新載入超過 1 秒：\(reloadDuration)")

        var items: [VocabItem] = []
        let queueDuration = clock.measure {
            items = store.queue()
        }
        XCTAssertEqual(items.count, 70, "應含 50 張到期卡 + 20 張今日新卡，且隱藏 mock")
        XCTAssertFalse(items.contains { $0.id.source == "mock" })
        XCTAssertLessThan(queueDuration, .seconds(1), "10,000 張卡佇列建立超過 1 秒：\(queueDuration)")

        let first = try XCTUnwrap(items.first)
        let rateDuration = try clock.measure {
            try store.rate(first.id, .good)
        }
        XCTAssertLessThan(rateDuration, .seconds(1), "10,000 張卡評分超過 1 秒：\(rateDuration)")
    }
}

extension VocabCoreTests {
    private func installV2(_ decks: [VocabDeck], before: String = "") throws {
        let data = try JSONEncoder().encode(decks)
        try install("""
        \(before)
        cat <<'DATA'
        {"version":2,"decks":\(String(decoding: data, as: UTF8.self))}
        DATA
        """)
    }

    @MainActor func testRichDeckCompatibilityAndPaths() async throws {
        struct Legacy: Decodable {
            struct Card: Decodable {
                struct Example: Decodable { let en: String, zh: String? }
                let id, word, meaning: String
                let examples: [Example]
                let audioPath: String?
            }
            let id, name, source: String
            let cards: [Card]
        }
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        let legacy = #"[{"id":"d","name":"舊","source":"fake","cards":[{"id":"old","word":"old","meaning":"舊","examples":[],"audioPath":"us"}]}]"#
        try Data(legacy.utf8).write(to: root.appendingPathComponent("decks.json"))
        let store = try VocabStore(root: root, now: { Date(timeIntervalSince1970: 0) })
        XCTAssertEqual(store.queue().first?.card.audio?.us, "us")
        XCTAssertNil(store.queue().first?.card.senses)
        func rich(_ cover: String, _ word: String, _ example: String) -> VocabDeck {
            let card = VocabCard(id: "c", word: "test", meaning: "測試",
                examples: [.init(en: "Test.", zh: "測試。", audio: .init(us: example, uk: "ex.uk"))],
                senses: [.init(pos: "n.", meanings: ["測試"])],
                morphemes: [.init(part: "test", meaning: "試")], mnemonic: "提示",
                audio: .init(us: "us", uk: word), seedScore: 79)
            return .init(id: "d", name: "測試", source: "fake", cards: [card], cover: cover)
        }
        let deck = rich("cover", "uk", "ex")
        try installV2([deck], before: #"touch "$3/us"; ln -s ../.. "$3/link""#)
        try await store.sync(name: "fake")
        let bytes = try Data(contentsOf: root.appendingPathComponent("decks.json"))
        XCTAssertEqual(try JSONDecoder().decode([VocabDeck].self, from: bytes).last, deck)
        let old = try XCTUnwrap(JSONDecoder().decode([Legacy].self, from: bytes).last?.cards.first)
        XCTAssertEqual(old.audioPath, "us")
        XCTAssertEqual(old.examples.first?.zh, "測試。")
        XCTAssertEqual(old.meaning, "測試")
        XCTAssertNotNil(store.audioURL(for: try XCTUnwrap(store.queue().first)))
        for path in ["/abs", "../out", "link/out"] {
            for bad in [rich(path,"uk","ex"), rich("cover",path,"ex"), rich("cover","uk",path)] {
                try installV2([bad])
                do { try await store.sync(name: "fake"); XCTFail() }
                catch { XCTAssertEqual(error as? VocabError, .invalid) }
            }
        }
    }

    @MainActor private func assertRejected(_ store: VocabStore, _ expected: VocabError,
                                            action: () throws -> Void) throws {
        let progress = store.progress
        let files = ["progress.json", "reviews.jsonl"].map { root.appendingPathComponent($0) }
        let bytes = try files.map { try Data(contentsOf: $0) }
        XCTAssertThrowsError(try action()) { XCTAssertEqual($0 as? VocabError, expected) }
        XCTAssertEqual(store.progress, progress)
        XCTAssertEqual(try files.map { try Data(contentsOf: $0) }, bytes)
    }

    @MainActor func testRemovedCardRejectsRateAndNote() async throws {
        let store = try VocabStore(root: root)
        let card = VocabCard(id: "c", word: "test", meaning: "測試", examples: [])
        let decks = ["a", "b"].map { VocabDeck(id: $0, name: $0, source: "fake", cards: [card]) }
        try installV2(decks)
        try await store.sync(name: "fake")
        let key = try XCTUnwrap(store.session(for: decks[0]).items.first?.id)
        try store.rate(key, .good)
        try installV2([decks[1]])
        try await store.sync(name: "fake")
        try assertRejected(store, .cardNotFound) { try store.rate(key, .again) }
        try assertRejected(store, .cardNotFound) { try store.setNote("筆記", for: key) }
    }

    @MainActor func testRateEnforcesDailyLimitAcrossDecks() async throws {
        var date = Date(timeIntervalSince1970: 0)
        let store = try VocabStore(root: root, now: { date }, timeZone: .gmt, dailyLimit: 1)
        let card = VocabCard(id: "c", word: "test", meaning: "測試", examples: [])
        let seed = VocabCard(id: "s", word: "seed", meaning: "種子", examples: [], seedScore: 90)
        let a = VocabDeck(id: "a", name: "甲", source: "fake", cards: [card, seed])
        let b = VocabDeck(id: "b", name: "乙", source: "fake", cards: [card])
        try installV2([a, b])
        try await store.sync(name: "fake")
        let first = try XCTUnwrap(store.session(for: a).items.first?.id)
        let second = try XCTUnwrap(store.session(for: b).items.first?.id)
        let seeded = VocabKey(source: "fake", deckID: "a", cardID: "s")
        date = try XCTUnwrap(store.progress[seeded]?.state?.due)
        try store.rate(seeded, .good)
        XCTAssertNil(store.progress[seeded]?.firstReviewed)
        try store.rate(first, .again)
        try assertRejected(store, .dailyLimitReached) { try store.rate(second, .good) }
        XCTAssertNil(store.progress[second]?.state)
        date.addTimeInterval(600)
        XCTAssertEqual(store.queue().first?.id, first)
        try store.rate(first, .good)
    }

    @MainActor func testLockedSyncSucceedsWithoutSeedScore() async throws {
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        let file = root.appendingPathComponent("progress.json")
        let broken = Data("{".utf8)
        try broken.write(to: file)
        let store = try VocabStore(root: root)
        XCTAssertTrue(store.progressLocked)
        let backup = try XCTUnwrap(fm.contentsOfDirectory(atPath: root.path).first {
            $0.hasPrefix("progress.json.corrupt-")
        })
        let card = VocabCard(id: "c", word: "test", meaning: "測試", examples: [])
        let deck = VocabDeck(id: "a", name: "甲", source: "fake", cards: [card])
        try installV2([deck])
        try await store.sync(name: "fake")
        guard case .succeeded = store.syncState else { return XCTFail("同步應成功") }
        XCTAssertFalse(fm.fileExists(atPath: file.path))
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent(backup)), broken)
        let reopened = try VocabStore(root: root)
        XCTAssertEqual(reopened.decks, [VocabMock.deck, deck])
        XCTAssertTrue(reopened.progressLocked)
    }

    @MainActor func testLockedSyncPersistsDecksWithoutSeeding() async throws {
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        let file = root.appendingPathComponent("progress.json")
        try Data("{".utf8).write(to: file)
        let store = try VocabStore(root: root)
        XCTAssertTrue(store.progressLocked)
        let card = VocabCard(id: "s", word: "seed", meaning: "種子", examples: [], seedScore: 90)
        let deck = VocabDeck(id: "a", name: "甲", source: "fake", cards: [card])
        try installV2([deck])
        do { try await store.sync(name: "fake"); XCTFail() }
        catch { XCTAssertEqual(error as? VocabError, .locked) }
        XCTAssertEqual(store.syncState, .failed("fake", .locked))
        let reopened = try VocabStore(root: root)
        XCTAssertEqual(reopened.decks, [VocabMock.deck, deck])
        XCTAssertTrue(reopened.progressLocked)
        XCTAssertTrue(store.progress.isEmpty)
        XCTAssertFalse(fm.fileExists(atPath: file.path))
    }

    @MainActor func testSeedMergeAndQuota() async throws {
        var date = Date(timeIntervalSince1970: 0)
        let store = try VocabStore(root: root, now: { date }, timeZone: .gmt)
        func key(_ i: Int) -> VocabKey { .init(source: "fake", deckID: "d", cardID: String(i)) }
        func deck(_ score: Int) -> VocabDeck {
            let cards = (0..<50).map { i in
                VocabCard(id: String(i), word: "word", meaning: "字", examples: [], seedScore: i < 2 ? score : 80)
            }
            return .init(id: "d", name: "字庫", source: "fake", cards: cards)
        }
        // 先同步沒有預填分數的卡，再於第二次同步期間評分。
        let existing = [2, 3].map { VocabCard(id: String($0), word: "word", meaning: "字", examples: []) }
        try installV2([.init(id: "d", name: "字庫", source: "fake", cards: existing)])
        try await store.sync(name: "fake")
        try store.setNote("筆記", for: key(2))
        try installV2([deck(79)], before: "touch \"$3/started\"; sleep 0.2")
        let task = try XCTUnwrap(store.startSync(name: "fake"))
        let marker = root.appendingPathComponent("cache/fake/started")
        for _ in 0..<200 where !fm.fileExists(atPath: marker.path) {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertTrue(fm.fileExists(atPath: marker.path))
        XCTAssertTrue(store.isSyncing)
        try store.rate(key(3), .good)
        let rated = store.progress[key(3)]?.state
        await task.value
        XCTAssertEqual(store.progress[key(3)]?.state, rated)
        XCTAssertEqual(store.progress[key(2)]?.note, "筆記")
        XCTAssertEqual(store.progress[key(2)]?.state?.reps, 3)
        XCTAssertEqual(store.progress[key(2)]?.state?.ease, 2.5)
        XCTAssertEqual(store.progress[key(2)]?.state?.intervalDays, 30)
        XCTAssertEqual(store.progress[key(0)]?.seeded, true)
        XCTAssertEqual(store.progressPercent(for: deck(79)), 94)
        let dates = (4..<50).compactMap { store.progress[key($0)]?.state?.due }
        XCTAssertGreaterThan(Set(dates).count, 1)
        XCTAssertTrue(dates.allSatisfy { (86400...2592000).contains($0.timeIntervalSince(date)) })
        let reopened = try VocabStore(root: root, now: { date }, timeZone: .gmt)
        try installV2([deck(100)])
        try await reopened.sync(name: "fake")
        XCTAssertEqual(reopened.progress, store.progress)
        XCTAssertNil(reopened.progress[key(0)]?.state)
        date = try XCTUnwrap(reopened.progress[key(2)]?.state?.due)
        try reopened.rate(key(2), .good)
        XCTAssertNil(reopened.progress[key(2)]?.firstReviewed)
        reopened.dailyLimit = 1
        try reopened.rate(key(0), .again)
        // 時間已推進到預填卡到期日，須先複習完所有到期卡才會顯示額度用完。
        let due = reopened.queue()
        XCTAssertTrue(due.contains { $0.id == key(3) })
        XCTAssertFalse(reopened.session(for: deck(100)).dailyLimitReached)
        for item in due {
            XCTAssertNotNil(reopened.progress[item.id]?.state)
            try reopened.rate(item.id, .good)
        }
        XCTAssertTrue(reopened.session(for: deck(100)).items.isEmpty)
        XCTAssertTrue(reopened.session(for: deck(100)).dailyLimitReached)
    }

    @MainActor func testSessionSettingsAndRecovery() throws {
        var date = Date(timeIntervalSince1970: 0)
        let store = try VocabStore(root: root, now: { date })
        let cards = (0..<24).map { VocabCard(id: String($0), word: "word", meaning: "字", examples: []) }
        let a = VocabDeck(id: "a", name: "甲", source: "fake", cards: cards)
        let b = VocabDeck(id: "b", name: "乙", source: "fake", cards: cards)
        let empty = VocabDeck(id: "e", name: "空", source: "fake", cards: [])
        try JSONEncoder().encode([VocabMock.deck, a, b, empty]).write(to: root.appendingPathComponent("decks.json"))
        let file = root.appendingPathComponent("vocab-settings.json")
        let broken = Data("{".utf8)
        try broken.write(to: file)
        let recovered = try VocabStore(root: root, now: { date }, timeZone: .gmt)
        XCTAssertEqual(try Data(contentsOf: file), broken)
        let backup = try XCTUnwrap(fm.contentsOfDirectory(atPath: root.path).first { $0.hasPrefix("vocab-settings.json.corrupt-") })
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent(backup)), broken)
        XCTAssertEqual(recovered.settings, store.settings)
        XCTAssertEqual(recovered.session(for: a).items.count, 15)
        XCTAssertEqual(recovered.progressPercent(for: empty), 0)
        try recovered.saveSettings(.init(deckOrder: [b.key, a.key], sessionSize: 3, dailyLimit: 2))
        let loaded = try VocabStore(root: root, now: { date }, timeZone: .gmt)
        XCTAssertEqual(loaded.visibleDecks, [b,a])
        XCTAssertEqual(loaded.settings, recovered.settings)
        let first = loaded.session(for: a).items
        XCTAssertEqual(first.count, 2)
        try loaded.rate(first[1].id, .again)
        XCTAssertEqual(loaded.session(for: a).items, [first[0]])
        date.addTimeInterval(1)
        try loaded.rate(first[0].id, .again)
        XCTAssertTrue(loaded.session(for: b).dailyLimitReached)
        XCTAssertTrue(loaded.session(for: a).items.isEmpty)
        XCTAssertTrue(loaded.session(for: a).dailyLimitReached)
        date.addTimeInterval(600)
        XCTAssertEqual(loaded.session(for: a).items, first.reversed())
        XCTAssertFalse(loaded.session(for: a).dailyLimitReached)
        loaded.dailyLimit = 20
        XCTAssertEqual(loaded.session(for: a).items.map { $0.card.id }, ["1","0","2"])
    }
}

extension VocabCoreTests {
    @MainActor func testSyncWriteFailuresAndLock() async throws {
        let date = Date(timeIntervalSince1970: 0)
        let store = try VocabStore(root: root, now: { date })
        let card = VocabCard(id: "c", word: "test", meaning: "測試", examples: [], seedScore: 80)
        let deck = VocabDeck(id: "d", name: "測試", source: "fake", cards: [card])
        try installV2([deck])
        for name in ["decks.json", "progress.json"] {
            let url = root.appendingPathComponent(name)
            if fm.fileExists(atPath: url.path) {
                try fm.moveItem(at: url, to: url.appendingPathExtension("original"))
            }
            try fm.createDirectory(at: url, withIntermediateDirectories: false)
            do { try await store.sync(name: "fake"); XCTFail() }
            catch { XCTAssertEqual(error as? VocabError, .writeFailed(name)) }
            XCTAssertTrue(store.progress.isEmpty)
            XCTAssertEqual(store.hasRealDecks, name == "progress.json")
            try fm.moveItem(at: url, to: url.appendingPathExtension("blocked"))
        }
        let progressURL = root.appendingPathComponent("progress.json")
        try Data("{".utf8).write(to: progressURL)
        let locked = try VocabStore(root: root, now: { date })
        try installV2([deck, .init(id: "e", name: "空", source: "fake", cards: [])])
        do { try await locked.sync(name: "fake"); XCTFail() }
        catch { XCTAssertEqual(error as? VocabError, .locked) }
        XCTAssertEqual(locked.decks.last?.id, "e")
        XCTAssertFalse(fm.fileExists(atPath: progressURL.path))
        try locked.restartProgress()
        try await locked.sync(name: "fake")
        XCTAssertEqual(locked.progressPercent(for: deck), 100)
    }

    @MainActor func testNineDeckPerformance() throws {
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        let date = Date(timeIntervalSince1970: 0)
        var progress = [VocabKey: VocabProgress]()
        var decks = [VocabDeck]()
        for i in 0..<9 {
            var cards = [VocabCard]()
            for j in stride(from: i, to: 15000, by: 9) {
                let key = VocabKey(source: "fake", deckID: String(i), cardID: String(j))
                cards.append(.init(id: key.cardID, word: "test", meaning: "測試", examples: []))
                if j < 10000 {
                    progress[key] = .init(state: .init(intervalDays: j % 2 == 0 ? 21 : 20, due: date), seeded: true)
                }
            }
            decks.append(.init(id: String(i), name: "測試", source: "fake", cards: cards))
        }
        XCTAssertEqual(progress.count, 10000)
        try JSONEncoder().encode(decks).write(to: root.appendingPathComponent("decks.json"))
        try JSONEncoder().encode(progress).write(to: root.appendingPathComponent("progress.json"))
        let clock = ContinuousClock()
        let start = clock.now
        let store = try VocabStore(root: root, now: { date })
        let percentages = store.visibleDecks.map { store.progressPercent(for: $0) }
        let load = start.duration(to: clock.now)
        XCTAssertEqual(percentages.count, 9)
        XCTAssertTrue(percentages.allSatisfy { (33...34).contains($0) })
        let enter = clock.now
        let items = store.session(for: decks[0]).items
        let queue = enter.duration(to: clock.now)
        XCTAssertEqual(items.count, 15)
        let first = try XCTUnwrap(items.first)
        let rate = try clock.measure { try store.rate(first.id, .good) }
        print("字庫載入與百分比 \(load)，佇列 \(queue)，評分 \(rate)")
        for duration in [load, queue, rate] { XCTAssertLessThan(duration, .seconds(1)) }
    }
}

extension VocabCoreTests {
    func testLegacyAudioFillsMissingUS() throws {
        for uk in ["uk.mp3", nil] {
            let audio = VocabAudio(uk: uk)
            let card = VocabCard(id: "c", word: "test", meaning: "測試", examples: [],
                                 audioPath: "us.mp3", audio: audio)
            XCTAssertEqual(card.audio, VocabAudio(us: "us.mp3", uk: uk))
            let raw = String(decoding: try JSONEncoder().encode(audio), as: UTF8.self)
            let json = #"{"id":"c","word":"test","meaning":"測試","examples":[],"audioPath":"us.mp3","audio":\#(raw)}"#
            let decoded = try JSONDecoder().decode(VocabCard.self, from: Data(json.utf8))
            XCTAssertEqual(decoded, card)
            XCTAssertEqual(decoded.audioPath, "us.mp3")
            XCTAssertEqual(try JSONDecoder().decode(VocabCard.self, from: JSONEncoder().encode(decoded)), card)
        }
        let conflict = #"{"id":"c","word":"test","meaning":"測試","examples":[],"audioPath":"a","audio":{"us":"b"}}"#
        XCTAssertThrowsError(try JSONDecoder().decode(VocabCard.self, from: Data(conflict.utf8))) {
            XCTAssertEqual($0 as? VocabError, .invalid)
        }
    }

    @MainActor func testSettingsBackupPerContent() throws {
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        let file = root.appendingPathComponent("vocab-settings.json")
        for (index, raw) in ["{", "["].enumerated() {
            try Data(raw.utf8).write(to: file)
            for _ in 0..<3 {
                let store = try VocabStore(root: root)
                XCTAssertEqual(store.loadErrors, [.corrupt(file.lastPathComponent)])
            }
            let backups = try fm.contentsOfDirectory(atPath: root.path).filter { $0.hasPrefix("vocab-settings.json.corrupt-") }
            XCTAssertEqual(backups.count, index + 1)
        }
    }

    @MainActor func testSeedAfterV1Sync() async throws {
        let store = try VocabStore(root: root)
        let count = store.progress.count
        try install(payload())
        try await store.sync(name: "fake")
        XCTAssertEqual(store.progress.count, count)
        let key = VocabKey(source: "fake", deckID: "coding", cardID: "loop")
        let card = VocabCard(id: key.cardID, word: "loop", meaning: "迴圈", examples: [], seedScore: 90)
        try installV2([.init(id: key.deckID, name: "test", source: key.source, cards: [card])])
        try await store.sync(name: "fake")
        XCTAssertEqual(store.progress[key]?.seeded, true)
        XCTAssertEqual(store.progress[key]?.state?.intervalDays, 30)
    }

    @MainActor func testDailyLimitSetterErrors() throws {
        let store = try VocabStore(root: root)
        for _ in 0..<2 { store.dailyLimit = -1 }
        XCTAssertEqual(store.loadErrors, [.invalid])
        store.dailyLimit = 1
        XCTAssertTrue(store.loadErrors.isEmpty)
        try fm.moveItem(at: root.appendingPathComponent("vocab-settings.json"), to: root.appendingPathComponent("saved"))
        try fm.createDirectory(at: root.appendingPathComponent("vocab-settings.json"), withIntermediateDirectories: false)
        for _ in 0..<2 { store.dailyLimit = 2 }
        XCTAssertEqual(store.loadErrors, [.writeFailed("vocab-settings.json")])
        XCTAssertEqual(store.dailyLimit, 1)
    }

    @MainActor func testEmptyDeckFileFallsBackToMock() throws {
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        let empty = VocabDeck(id: "e", name: "空", source: "fake", cards: [])
        try JSONEncoder().encode([empty]).write(to: root.appendingPathComponent("decks.json"))
        let store = try VocabStore(root: root)
        XCTAssertFalse(store.hasRealDecks)
        XCTAssertEqual(store.visibleDecks, [VocabMock.deck])
    }

    @MainActor func testFallbackMockCardAllowsRateAndSetNote() throws {
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        try JSONEncoder().encode([VocabDeck]()).write(to: root.appendingPathComponent("decks.json"))
        let store = try VocabStore(root: root)
        XCTAssertTrue(store.decks.isEmpty)
        XCTAssertEqual(store.visibleDecks, [VocabMock.deck])
        let deck = VocabMock.deck
        let key = VocabKey(source: deck.source, deckID: deck.id, cardID: try XCTUnwrap(deck.cards.first).id)
        try store.rate(key, .good)
        try store.setNote("筆記", for: key)
        let reopened = try VocabStore(root: root)
        XCTAssertEqual(reopened.progress[key]?.state?.reps, 1)
        XCTAssertEqual(reopened.progress[key]?.note, "筆記")
    }

    @MainActor func testSettingsAutoPlayWordLegacyDecodeAndPreservation() throws {
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        let order = [VocabDeckKey(source: "fake", deckID: "b"), VocabDeckKey(source: "fake", deckID: "a")]
        let legacyJSON = #"{"deckOrder":[{"source":"fake","deckID":"b"},{"source":"fake","deckID":"a"}],"sessionSize":12,"dailyLimit":18}"#
        try Data(legacyJSON.utf8).write(to: root.appendingPathComponent("vocab-settings.json"))

        let store = try VocabStore(root: root)
        XCTAssertTrue(store.loadErrors.isEmpty)
        XCTAssertEqual(store.settings.deckOrder, order)
        XCTAssertEqual(store.settings.sessionSize, 12)
        XCTAssertEqual(store.settings.dailyLimit, 18)
        XCTAssertNil(store.settings.autoPlayWord)
        XCTAssertTrue(store.settings.isAutoPlayWordEnabled)

        var updated = store.settings
        updated.autoPlayWord = false
        try store.saveSettings(updated)

        let reopened = try VocabStore(root: root)
        XCTAssertEqual(reopened.settings.deckOrder, order)
        XCTAssertEqual(reopened.settings.sessionSize, 12)
        XCTAssertEqual(reopened.settings.dailyLimit, 18)
        XCTAssertEqual(reopened.settings.autoPlayWord, false)
        XCTAssertFalse(reopened.settings.isAutoPlayWordEnabled)
    }
}
