import AppKit
import XCTest
@testable import Workbench

final class ShutdownCapsuleTests: XCTestCase {
    private func directory() throws -> URL {
        let root = ProcessInfo.processInfo.environment["CODENV_STATE_DIR"].map { URL(fileURLWithPath: $0) } ?? FileManager.default.temporaryDirectory
        let dir = root.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @MainActor func testClockJumpWakeAndRestart() throws {
        let dir = try directory()
        var now = Date()
        let room = ShutdownRoom(id: UUID(), engine: "apple", state: .working)
        var sends = 0
        let c = ShutdownCapsuleController(directory: dir, clock: { now }, rooms: { [room] },
                                          deliver: { _, _ in sends += 1; return .queued })
        c.start(minutes: 0)
        XCTAssertEqual(c.remaining(at: now), 60)
        XCTAssertTrue(c.paused && c.sleepGuard.isHolding)
        let other = ShutdownCapsuleController(directory: dir)
        XCTAssertTrue(other.isReadOnly && other.paused)
        other.cancel()
        now.addTimeInterval(100)
        c.reloadIfChanged()
        XCTAssertEqual(c.phase, .finished)
        XCTAssertFalse(c.sleepGuard.isHolding)
        XCTAssertEqual(c.pendingReview.first?.status, .notStopped)
        c.start(minutes: 5)
        XCTAssertEqual(sends, 1)
        let restart = ShutdownCapsuleController(directory: dir)
        XCTAssertTrue(restart.paused)
        restart.acknowledgeAll()
        XCTAssertFalse(ShutdownCapsuleController(directory: dir).paused)
    }
}

extension ShutdownCapsuleTests {
    @MainActor func testEligibilityAddedCancelAndInterruption() throws {
        let dir = try directory()
        let states: [ShutdownStatus] = [.working, .held, .awaitingApproval, .idleBeforeSend, .offline, .archived]
        var rooms = states.map { ShutdownRoom(id: UUID(), engine: "claude", state: $0) }
        var sent = [UUID](), withdrawn = [UUID]()
        let c = ShutdownCapsuleController(directory: dir, rooms: { rooms }, deliver: { id, _ in
            sent.append(id)
            return .queued
        }, retract: { withdrawn.append($0) })
        c.start(minutes: 300)
        XCTAssertEqual(sent, [rooms[0].id])
        XCTAssertEqual(c.entries.map(\.status), [.queued] + states.dropFirst())
        XCTAssertGreaterThan(c.remaining(at: Date()) ?? 0, 14390)
        rooms.append(ShutdownRoom(id: UUID(), engine: "local", state: .working))
        c.reloadIfChanged()
        XCTAssertEqual(c.entries.last?.status, .addedDuringShutdown)
        c.cancel()
        XCTAssertEqual(sent, withdrawn)
        XCTAssertEqual(sent.count, 1)
        XCTAssertFalse(ShutdownCapsuleController(directory: dir).paused)
        c.start(minutes: 5)
        let restart = ShutdownCapsuleController(directory: dir, alive: { _, _ in false })
        XCTAssertEqual(restart.phase, .finished)
        XCTAssertEqual(restart.pendingReview.first?.status, .interrupted)
        XCTAssertTrue(restart.paused)
    }

    @MainActor func testCorruptionSymlinkLockAndIsolation() throws {
        let dir = try directory()
        let file = dir.appendingPathComponent("shutdown-capsule.json")
        let bad = Data("broken".utf8)
        try bad.write(to: file)
        let c = ShutdownCapsuleController(directory: dir)
        XCTAssertTrue(c.paused && c.isReadOnly)
        XCTAssertEqual(c.failureKind, .corrupt)
        XCTAssertNotNil(c.warning)
        c.acknowledgeAll()
        c.start(minutes: 5)
        XCTAssertFalse(c.paused)
        XCTAssertTrue(c.isReadOnly && c.warning != nil && c.phase == .idle)
        XCTAssertEqual(c.failureKind, .corrupt)
        XCTAssertEqual(try Data(contentsOf: file), bad)
        let d2 = try directory()
        try FileManager.default.createSymbolicLink(at: d2.appendingPathComponent(file.lastPathComponent), withDestinationURL: file)
        let symlinkController = ShutdownCapsuleController(directory: d2)
        XCTAssertTrue(symlinkController.isReadOnly)
        XCTAssertEqual(symlinkController.failureKind, .corrupt)
        let d3 = try directory()
        let invalidSchema = Data(#"{"version":99,"id":"00000000-0000-0000-0000-000000000001","created":0,"deadline":60,"ownerPID":1,"ownerStartedAt":0,"stage":"counting","entries":[]}"#.utf8)
        try invalidSchema.write(to: d3.appendingPathComponent(file.lastPathComponent))
        let invalidSchemaController = ShutdownCapsuleController(directory: d3)
        XCTAssertTrue(invalidSchemaController.isReadOnly)
        XCTAssertEqual(invalidSchemaController.failureKind, .corrupt)
    }

    @MainActor func testBusyStartup() throws {
        let d3 = try directory()
        let writer = ShutdownCapsuleController(directory: d3)
        writer.start(minutes: 1)
        XCTAssertEqual(writer.phase, .finished)
        let fd = open(d3.appendingPathComponent("shutdown-capsule.json.lock").path, O_CREAT | O_RDWR, 0o600)
        defer { close(fd) }
        XCTAssertEqual(flock(fd, LOCK_EX | LOCK_NB), 0)
        let reader = ShutdownCapsuleController(directory: d3)
        XCTAssertTrue(reader.paused)
        XCTAssertEqual(flock(fd, LOCK_UN), 0)
        reader.reloadIfChanged()
        XCTAssertTrue(reader.paused && reader.phase == .finished)
        reader.acknowledgeAll()
        XCTAssertEqual(flock(fd, LOCK_EX | LOCK_NB), 0)
        let idle = ShutdownCapsuleController(directory: d3)
        XCTAssertTrue(idle.paused)
        XCTAssertEqual(flock(fd, LOCK_UN), 0)
        idle.reloadIfChanged()
        XCTAssertFalse(idle.paused)

        let room = ShutdownRoom(id: UUID(), engine: "agy", state: .working)
        let owner = ShutdownCapsuleController(directory: d3, rooms: { [room] }, deliver: { _, _ in .queued })
        owner.start(minutes: 1)
        XCTAssertEqual(flock(fd, LOCK_SH | LOCK_NB), 0)
        let recovery = ShutdownCapsuleController(directory: d3, alive: { _, _ in false })
        XCTAssertTrue(recovery.paused)
        XCTAssertEqual(flock(fd, LOCK_UN), 0)
        recovery.reloadIfChanged()
        XCTAssertTrue(recovery.paused)
        XCTAssertEqual(recovery.pendingReview.first?.status, .interrupted)
    }

    @MainActor func testPaneBridgeFixedTextReplayAndApprovalRaces() throws {
        let dir = try directory()
        let files = ["state.json", "collab.json", "unattended.json"].map { dir.appendingPathComponent($0) }
        let bytes = Data("PRIVATE_FIXTURE".utf8)
        let store = Store(directory: dir)
        XCTAssertTrue(store.saveNow())
        let state = try Data(contentsOf: files[0])
        for file in files.dropFirst() { try bytes.write(to: file) }
        let s = ChatSession(claudeSession: UUID(), directory: dir.path)
        s.isRunningForTest = true
        let outbox = OutboxPersistence(directory: dir, conversationID: s.claudeSession)
        s.outboxPersistence = outbox
        let pane = ChatPane(session: s, theme: Theme(font: .monospacedSystemFont(ofSize: 14, weight: .regular),
            boldFont: .monospacedSystemFont(ofSize: 14, weight: .bold), lineSpacing: 1, light: Theme.defaultLight, dark: Theme.defaultDark))
        pane.inputBar.textView.string = "PRIVATE_FIXTURE"
        s.nameProvider = { "PRIVATE_FIXTURE" }
        s.topicProvider = { "PRIVATE_FIXTURE" }
        var writes = [[String: Any]]()
        s.outgoingWriteForTest = { writes.append($0); return true }
        func event(_ obj: [String: Any]) {
            s.processClaudeEvent(line: "", event: obj)
        }
        let ok: [String: Any] = ["type": "result", "subtype": "success", "is_error": false]
        XCTAssertEqual(pane.sendShutdownNotice("x"), .idleBeforeSend)
        event(["type": "control_request", "request_id": "test", "request": ["subtype": "can_use_tool"]])
        XCTAssertEqual(pane.sendShutdownNotice("x"), .awaitingApproval)
        event(["type": "control_cancel_request", "request_id": "test"])
        event(["type": "system", "subtype": "peer_message_hold", "hold_id": "one", "state": "held"])
        XCTAssertEqual(pane.sendShutdownNotice("x"), .held)
        event(["type": "system", "subtype": "peer_message_hold", "hold_id": "one", "state": "released"])
        XCTAssertTrue(writes.isEmpty)
        let start = Date(timeIntervalSince1970: 0)
        let text = ShutdownCapsuleController.notice(start, start.addingTimeInterval(60))
        XCTAssertEqual(text, "收工時間 1970-01-01T00:00:00Z，期限 1970-01-01T00:01:00Z。請在期限前完成目前步驟、寫下進度，不再開新背景任務、不開新工作，完成後停下。")
        XCTAssertEqual(pane.sendShutdownNotice(text), .queued)
        XCTAssertTrue(try outbox.read().isEmpty)
        let message = try XCTUnwrap(writes.first?["message"] as? [String: Any])
        XCTAssertEqual(message["content"] as? [[String: String]], [["type": "text", "text": text]])
        event(ok)
        XCTAssertEqual(s.shutdownState, .queued)
        event(["type": "user", "isReplay": true, "uuid": try XCTUnwrap(writes.first?["uuid"] as? String)])
        XCTAssertEqual(s.shutdownState, .working)
        event(["type": "result", "is_error": true])
        XCTAssertNotEqual(s.shutdownState, .stopped)
        event(["type": "assistant"])
        XCTAssertEqual(pane.sendShutdownNotice(text), .queued)
        event(["type": "user", "isReplay": true, "uuid": try XCTUnwrap(writes.last?["uuid"] as? String)])
        event(ok)
        XCTAssertEqual(s.shutdownState, .stopped)
        XCTAssertEqual(pane.inputBar.textView.string, "PRIVATE_FIXTURE")
        XCTAssertNotNil(s.pendingNameNote())
        XCTAssertFalse(FileManager.default.fileExists(atPath: outbox.fileURL.path))
        XCTAssertEqual(try Data(contentsOf: files[0]), state)
        XCTAssertTrue(try outbox.read().isEmpty)
        for file in files.dropFirst() { XCTAssertEqual(try Data(contentsOf: file), bytes) }
    }
}

extension ShutdownCapsuleTests {
    @MainActor func testStateTableBackgroundAndLateArrival() throws {
        let dir = try directory()
        var room = ShutdownRoom(id: UUID(), engine: "claude", state: .working)
        var extra = [ShutdownRoom]()
        let c = ShutdownCapsuleController(directory: dir, rooms: { [room] + extra },
                                          deliver: { _, _ in .queued })
        c.start(minutes: 1)
        let table: [(ShutdownStatus, ShutdownStatus?, Int, ShutdownStatus)] = [
            (.idleBeforeSend, nil, 0, .queued),
            (.idleBeforeSend, .notStopped, 0, .notStopped),
            (.working, .working, 0, .working),
            (.held, .stopped, 0, .held),
            (.awaitingApproval, .stopped, 0, .awaitingApproval),
            (.idleBeforeSend, .stopped, 2, .backgroundPending),
            (.offline, .stopped, 1, .backgroundPending),
            (.offline, .stopped, 0, .notStopped)
        ]
        for (state, progress, count, expected) in table {
            room.state = state
            room.progress = progress
            room.background = count
            c.reloadIfChanged()
            XCTAssertEqual(c.entries.first?.status, expected)
            XCTAssertTrue(c.paused && c.sleepGuard.isHolding)
        }
        room.state = .idleBeforeSend
        extra = [ShutdownRoom(id: UUID(), engine: "codex", state: .awaitingApproval)]
        c.reloadIfChanged()
        XCTAssertEqual(c.entries.map(\.status), [.stopped, .addedDuringShutdown])
        XCTAssertTrue(c.sleepGuard.isHolding)
        c.cancel()
        XCTAssertFalse(c.sleepGuard.isHolding)
    }

    @MainActor func testPauseUntilAcknowledgedAndProbe() throws {
        XCTAssertTrue(ShutdownCapsuleProbe.run(in: try directory()))
        let dir = try directory()
        let store = Store(directory: dir)
        let root = ConvGroup(name: "測試組")
        let proj = Project(name: "P", path: dir.path, groupID: root.id)
        var chief = Conversation(projectID: proj.id, title: "總指揮"); chief.groupID = root.id
        var worker = Conversation(projectID: proj.id, title: "施工C"); worker.groupID = root.id; worker.model = "codex:gpt-6-luna"
        let msgID = UUID().uuidString.lowercased()
        worker.commanderDispatches = [
            CommanderDispatch(messageID: msgID, assignerID: chief.id, sequence: 1, started: true, state: .running)
        ]
        store.groups = [root]
        store.projects = [proj]
        store.conversations = [chief, worker]
        store.sessions = [SessionLayout(name: "測試組", windows: [], groups: [root.id], chief: chief.id)]
        store.status[worker.id] = .working

        let base: TimeInterval = 5 * 60
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)

        var notices = [UUID]()
        let stuck = CommanderStuck.makeForTest(store: store, autoWatchCheck: { $0 == worker.id }) { id, _ in notices.append(id) }
        stuck.seedStagesForTest(worker.id, assignerID: chief.id, messageID: msgID, sequence: 1, text: "任務", now: t0, alreadyNudged: true)
        let due = t0.addingTimeInterval(base * 2 + 5)
        let c = ShutdownCapsuleController(directory: dir)
        c.onPause = { stuck.shutdownPaused = $0 }
        c.start(minutes: 1)
        XCTAssertEqual(c.phase, .finished)
        XCTAssertTrue(stuck.shutdownPaused)
        stuck.tick(now: due)
        XCTAssertTrue(notices.isEmpty)
        c.acknowledgeAll()
        XCTAssertFalse(stuck.shutdownPaused)
        stuck.tick(now: due)
        XCTAssertEqual(notices, [chief.id])
        XCTAssertFalse(ShutdownCapsuleController(directory: dir).showingReview)
    }

    @MainActor func testSixEnginesOnlyQueueNoControlOperations() throws {
        final class BridgeStub {
            var sent = 0
            var interrupt = 0, stopTask = 0, processStop = 0, steer = 0
            func write(_ wire: [String: Any]) -> Bool {
                let request = wire["request"] as? [String: Any]
                switch request?["subtype"] as? String ?? wire["type"] as? String {
                case "user": sent += 1
                case "interrupt": interrupt += 1
                case "stop_task": stopTask += 1
                case "steer", "send_now": steer += 1
                default: XCTFail("非預期的控制要求")
                }
                return true
            }
        }
        let stub = BridgeStub()
        let dir = try directory()
        let rooms = ["apple", "agy", "local", "copilot", "codex", "claude"].map {
            ShutdownRoom(id: UUID(), engine: $0, state: .working)
        }
        let sessions = Dictionary(uniqueKeysWithValues: rooms.map { room in
            let s = ChatSession(claudeSession: room.id, directory: dir.path)
            s.outgoingWriteForTest = stub.write
            s.isRunningForTest = true
            s.processClaudeEvent(line: "", event: ["type": "assistant"])
            return (room.id, s)
        })
        let c = ShutdownCapsuleController(directory: dir, rooms: { rooms }, deliver: { id, text in
            sessions[id]!.sendShutdownNotice(text)
        }, retract: { sessions[$0]?.retractShutdownNotice() }, name: { _ in "PRIVATE_FIXTURE" })
        c.start(minutes: 1)
        XCTAssertEqual(c.entries.map(\.status), Array(repeating: .queued, count: 6))
        c.cancel()
        XCTAssertTrue(sessions.values.allSatisfy { $0.shutdownState == nil })
        XCTAssertEqual(stub.sent, 6)
        XCTAssertEqual(stub.interrupt, 0)
        XCTAssertEqual(stub.stopTask, 0)
        XCTAssertEqual(stub.steer, 0)
        // ProcessScan 不走 Bridge，直接檢查實際入口的呼叫點，避免假 Bridge 漏報。
        let src = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Sources/Workbench")
        for (file, begin, end) in [("ShutdownCapsule", "import AppKit", "EOF"),
                                   ("ChatPane", "func sendShutdownNotice", "func sendText"),
                                   ("ChatSession", "func sendShutdownNotice", "private func failUnacknowledgedInputs")] {
            let code = try String(contentsOf: src.appendingPathComponent(file + ".swift"), encoding: .utf8)
            let body = try XCTUnwrap(code.components(separatedBy: begin).dropFirst().first).components(separatedBy: end).first ?? ""
            XCTAssertFalse(body.isEmpty)
            stub.processStop += body.components(separatedBy: "ProcessScan.stop").count - 1
        }
        XCTAssertEqual(stub.processStop, 0)
        for suffix in ["", ".bak"] {
            let json = try String(contentsOf: dir.appendingPathComponent("shutdown-capsule.json" + suffix), encoding: .utf8)
            XCTAssertFalse(json.contains("PRIVATE_FIXTURE") || json.contains("收工時間"))
        }
    }
}

extension ShutdownCapsuleTests {
    @MainActor func testStaleWriterCannotReplaceUnreadBatch() throws {
        let dir = try directory()
        let room = ShutdownRoom(id: UUID(), engine: "codex", state: .working)
        var delivered = 0
        let first = ShutdownCapsuleController(directory: dir, rooms: { [room] },
                                              deliver: { _, _ in delivered += 1; return .queued })
        let stale = ShutdownCapsuleController(directory: dir, rooms: { [room] },
                                              deliver: { _, _ in delivered += 1; return .queued })
        first.start(minutes: 1)
        let path = dir.appendingPathComponent("shutdown-capsule.json")
        let original = try Data(contentsOf: path)
        stale.start(minutes: 1)
        XCTAssertTrue(stale.isReadOnly && stale.paused)
        XCTAssertEqual(try Data(contentsOf: path), original)
        XCTAssertEqual(delivered, 1)
        first.cancel()
        stale.reloadIfChanged()
        XCTAssertFalse(stale.paused || stale.isReadOnly)
        XCTAssertEqual(try Data(contentsOf: path.appendingPathExtension("bak")), original)
    }

    @MainActor func testExpiredRescanAndNoDeliveryOnRecovery() throws {
        let dir = try directory()
        var now = Date()
        var rooms = [ShutdownRoom(id: UUID(), engine: "local", state: .working)]
        let c = ShutdownCapsuleController(directory: dir, clock: { now }, rooms: { rooms },
                                          deliver: { _, _ in .queued })
        c.start(minutes: 1)
        rooms.append(ShutdownRoom(id: UUID(), engine: "apple", state: .working))
        now.addTimeInterval(600)
        c.reloadIfChanged()
        let restart = ShutdownCapsuleController(directory: dir, rooms: { rooms }, deliver: { _, _ in
            XCTFail("重啟或確認不得自動代送")
            return .notStopped
        })
        XCTAssertEqual(restart.pendingReview.map(\.status), [.notStopped, .addedDuringShutdown])
        XCTAssertTrue(restart.showingReview && restart.paused)
        restart.acknowledgeAll()
        XCTAssertFalse(restart.showingReview || restart.paused)
    }
}

extension ShutdownCapsuleTests {
    @MainActor func testStoppedThenAbnormalTurn() throws {
        let dir = try directory()
        for reason in ["error", "quota", "api", "disconnect", "clear", "pending", "permissionFirst"] {
            let s = ChatSession(claudeSession: UUID(), directory: dir.path)
            s.isRunningForTest = true
            var uuid: String?
            s.outgoingWriteForTest = { uuid = $0["uuid"] as? String; return true }
            func event(_ o: [String: Any]) { s.processClaudeEvent(line: "", event: o) }
            let success: [String: Any] = ["type": "result", "subtype": "success", "is_error": false]
            event(["type": "assistant"])
            XCTAssertEqual(s.sendShutdownNotice("test"), .queued)
            event(["type": "user", "isReplay": true, "uuid": try XCTUnwrap(uuid)])
            event(success)
            XCTAssertEqual(s.shutdownState, .stopped)
            if reason != "permissionFirst" {
                event(["type": "assistant"])
                XCTAssertEqual(s.shutdownState, .working, reason)
            }
            switch reason {
            case "error": event(["type": "result", "is_error": true])
            case "quota":
                event(["type": "assistant", "isApiErrorMessage": true, "error": "rate_limit",
                       "apiErrorStatus": 429, "message": ["model": "<synthetic>"]])
                event(success)
            case "api":
                event(["type": "assistant", "isApiErrorMessage": true])
                event(success)
            case "disconnect": s.terminate()
            case "clear": s.isRunningForTest = false; s.interrupt()
            default:
                event(["type": "control_request", "request_id": "a", "request": ["subtype": "can_use_tool"]])
                XCTAssertTrue(s.hasPendingPermission)
                event(success)
            }
            XCTAssertEqual(s.shutdownState, .notStopped, reason)
        }
    }

    @MainActor func testSharedReadAndBusyLimit() throws {
        let dir = try directory()
        let lock = dir.appendingPathComponent("shutdown-capsule.json.lock")
        let c = ShutdownCapsuleController(directory: dir)
        c.reloadIfChanged()
        XCTAssertFalse(FileManager.default.fileExists(atPath: lock.path))
        c.start(minutes: 1)
        let fd = open(lock.path, O_RDWR)
        defer { close(fd) }
        XCTAssertEqual(flock(fd, LOCK_SH | LOCK_NB), 0)
        let reader = ShutdownCapsuleController(directory: dir)
        XCTAssertFalse(reader.isReadOnly)
        XCTAssertEqual(flock(fd, LOCK_EX | LOCK_NB), 0)
        for _ in 1...4 { reader.reloadIfChanged(); XCTAssertFalse(reader.isReadOnly) }
        XCTAssertEqual(flock(fd, LOCK_UN), 0)
        reader.reloadIfChanged()
        XCTAssertEqual(flock(fd, LOCK_EX | LOCK_NB), 0)
        for _ in 1...4 {
            reader.reloadIfChanged()
            XCTAssertFalse(reader.isReadOnly)
            XCTAssertNil(reader.failureKind)
        }
        reader.reloadIfChanged()
        XCTAssertTrue(reader.isReadOnly && reader.paused)
        XCTAssertEqual(reader.failureKind, .io)
    }

    @MainActor func testBusyStartAndCancelRetry() throws {
        let dir = try directory()
        let room = ShutdownRoom(id: UUID(), engine: "agy", state: .working)
        var sent = 0, removed = [UUID]()
        let c = ShutdownCapsuleController(directory: dir, rooms: { [room] },
            deliver: { _, _ in sent += 1; return .queued }, retract: { removed.append($0) })
        let fd = open(dir.appendingPathComponent("shutdown-capsule.json.lock").path, O_CREAT | O_RDWR, 0o600)
        defer { close(fd) }
        XCTAssertEqual(flock(fd, LOCK_EX | LOCK_NB), 0)
        c.start(minutes: 1)
        XCTAssertFalse(c.isReadOnly)
        XCTAssertTrue(c.startPending)
        XCTAssertEqual(sent, 0)
        XCTAssertEqual(flock(fd, LOCK_UN), 0)
        c.reloadIfChanged()
        XCTAssertFalse(c.startPending)
        XCTAssertEqual(sent, 1)
        XCTAssertEqual(flock(fd, LOCK_EX | LOCK_NB), 0)
        c.cancel()
        XCTAssertTrue(c.paused && !c.isReadOnly)
        XCTAssertEqual(flock(fd, LOCK_UN), 0)
        c.reloadIfChanged()
        c.reloadIfChanged()
        XCTAssertEqual(removed, [room.id])
        XCTAssertEqual(c.phase, .idle)
        XCTAssertEqual(ShutdownCapsuleController(directory: dir).phase, .idle)
    }

    @MainActor func testOfflineAndNewBackground() throws {
        var rooms = [ShutdownRoom(id: UUID(), engine: "claude", state: .offline, background: 1)]
        let c = ShutdownCapsuleController(directory: try directory(), rooms: { rooms })
        c.start(minutes: 1)
        XCTAssertEqual(c.entries.first?.status, .backgroundPending)
        XCTAssertNotNil(c.remaining(at: Date()))
        rooms[0].background = 0
        for state in [ShutdownStatus.offline, .idleBeforeSend] {
            rooms.append(ShutdownRoom(id: UUID(), engine: "claude", state: state, background: 2))
        }
        c.reloadIfChanged()
        XCTAssertEqual(c.entries.map(\.status), [.offline, .backgroundPending, .backgroundPending])
        XCTAssertNotNil(c.remaining(at: Date()))
        for i in rooms.indices { rooms[i].background = 0 }
        c.reloadIfChanged()
        XCTAssertEqual(c.phase, .finished)
        XCTAssertTrue(c.pendingReview.isEmpty)
    }

    func testEnglishWarningKeys() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let data = try Data(contentsOf: root.appendingPathComponent("Resources/i18n/en.json"))
        let table = try JSONDecoder().decode([String: String].self, from: data)
        let id = UUID()
        let label: LString = "已移除的聊天室（\(id.uuidString.prefix(8))）"
        XCTAssertEqual(String(format: try XCTUnwrap(table[label.key]), arguments: label.args), "Removed chat (\(id.uuidString.prefix(8)))")
        for key in ["收工期間無法防止系統休眠。", "已移除的聊天室（%@）", "另一個實例正在收工，本視窗僅供檢視。", "收工紀錄無法安全讀寫，已保留原檔。確認後才恢復自動作業。"] {
            let value = try XCTUnwrap(table[key])
            XCTAssertTrue(!value.isEmpty && value.allSatisfy(\.isASCII), key)
        }
    }

    func testChatEngineDomain() {
        var room = Conversation(projectID: UUID(), title: "test")
        room.browser = "https://example.test"
        XCTAssertEqual(room.modelCategory, "browser")
        XCTAssertFalse(Store.isChat(room))
        room.browser = nil
        for model in ["agy", "gemini", "codex", "chatgpt", "copilot", "local", "mlx", "apple", "unknown"] {
            room.model = model
            XCTAssertTrue(Store.isChat(room))
            XCTAssertTrue(["agy", "codex", "copilot", "local", "apple", "claude"].contains(room.modelCategory))
        }
    }
}

extension ShutdownCapsuleTests {
    @MainActor func testCopilotShutdownQueueWhileTurnActive() throws {
        let dir = try directory()
        let s = ChatSession(claudeSession: UUID(), directory: dir.path)
        let bridge = CopilotBridge(session: s.claudeSession, directory: dir.path, model: "test")
        var sent = [String]()
        bridge.beginBusyTurnForTest { sent.append($0) }
        s.isRunningForTest = true
        s.outgoingWriteForTest = { bridge.outgoing($0); return true }
        s.processClaudeEvent(line: "", event: ["type": "assistant"])
        XCTAssertEqual(s.sendShutdownNotice("test"), .queued)
        XCTAssertEqual(bridge.queuedMessageIDsForTest.count, 1)
        s.retractShutdownNotice(copilot: bridge)
        XCTAssertNil(s.shutdownState)
        XCTAssertTrue(bridge.queuedMessageIDsForTest.isEmpty)
        bridge.finishBusyTurnForTest()
        XCTAssertTrue(sent.isEmpty)
        XCTAssertTrue(bridge.queuedMessageIDsForTest.isEmpty)
    }

    @MainActor func testLocalShutdownQueueWhileTurnActive() throws {
        let dir = try directory()
        let s = ChatSession(claudeSession: UUID(), directory: dir.path)
        let bridge = LocalBridge(session: s.claudeSession, directory: dir.path, model: "test")
        var sent = [String]()
        bridge.beginBusyTurnForTest { sent.append($0) }
        s.isRunningForTest = true
        s.outgoingWriteForTest = { bridge.outgoing($0); return true }
        s.processClaudeEvent(line: "", event: ["type": "assistant"])
        XCTAssertEqual(s.sendShutdownNotice("test"), .queued)
        XCTAssertEqual(bridge.queuedMessageIDsForTest.count, 1)
        s.retractShutdownNotice(mlx: bridge)
        XCTAssertNil(s.shutdownState)
        XCTAssertTrue(bridge.queuedMessageIDsForTest.isEmpty)
        bridge.finishBusyTurnForTest()
        XCTAssertTrue(sent.isEmpty)
        XCTAssertTrue(bridge.queuedMessageIDsForTest.isEmpty)
    }

    @MainActor func testAppleShutdownQueueWhileTurnActive() throws {
        let dir = try directory()
        let s = ChatSession(claudeSession: UUID(), directory: dir.path)
        let bridge = AppleBridge(session: s.claudeSession, directory: dir.path)
        var sent = [String]()
        bridge.beginBusyTurnForTest { sent.append($0) }
        s.isRunningForTest = true
        s.outgoingWriteForTest = { bridge.outgoing($0); return true }
        s.processClaudeEvent(line: "", event: ["type": "assistant"])
        XCTAssertEqual(s.sendShutdownNotice("test"), .queued)
        XCTAssertEqual(bridge.queuedMessageIDsForTest.count, 1)
        s.retractShutdownNotice(apple: bridge)
        XCTAssertNil(s.shutdownState)
        XCTAssertTrue(bridge.queuedMessageIDsForTest.isEmpty)
        bridge.finishBusyTurnForTest()
        XCTAssertTrue(sent.isEmpty)
        XCTAssertTrue(bridge.queuedMessageIDsForTest.isEmpty)
    }

    @MainActor func testCodexShutdownQueueWhileTurnActive() throws {
        let dir = try directory()
        let s = ChatSession(claudeSession: UUID(), directory: dir.path)
        let bridge = CodexBridge(session: s.claudeSession, directory: dir.path, model: "test",
                                 transcriptURL: dir.appendingPathComponent("codex.jsonl"),
                                 loadThread: { nil }, saveThread: { _ in })
        var sent = [[String: Any]]()
        bridge.send = { sent.append($0) }
        bridge.start()
        let request = try XCTUnwrap(sent.first { $0["method"] as? String == "thread/start" })
        bridge.incoming(["id": try XCTUnwrap(request["id"]), "result": ["thread": ["id": "t"]]])
        bridge.incoming(["method": "turn/started", "params": ["turn": ["id": "active"]]])
        sent.removeAll()
        s.isRunningForTest = true
        s.attachShutdownCodexForTest(bridge)
        s.processClaudeEvent(line: "", event: ["type": "assistant"])
        XCTAssertEqual(s.sendShutdownNotice("test"), .queued)
        XCTAssertEqual(bridge.queuedMessageIDsForTest.count, 1)
        s.retractShutdownNotice()
        XCTAssertNil(s.shutdownState)
        XCTAssertTrue(bridge.queuedMessageIDsForTest.isEmpty)
        XCTAssertTrue(sent.isEmpty)
    }

    @MainActor func testAgyShutdownDeferredAndDrainRetract() throws {
        let dir = try directory()
        let s = ChatSession(claudeSession: UUID(), directory: dir.path)
        let bridge = AgyBridge(session: s.claudeSession, model: "test", transcriptURL: dir.appendingPathComponent("agy.jsonl"))
        _ = bridge.outgoing(["type": "user", "uuid": "active", "message": ["role": "user", "content": "test"]])
        _ = bridge.incoming(["event": "step_update", "step_update": ["step_type": "user_input", "step_index": 1, "state": "DONE"]])
        _ = bridge.incoming(["event": "result", "result": ["error": "503"]])
        XCTAssertTrue(bridge.retryAwaitingSend)
        s.isRunningForTest = true
        s.attachBusyAgyForTest(bridge)
        for drain in [false, true] {
            if drain { s.beginShutdownDrainForTest() }
            XCTAssertEqual(s.sendShutdownNotice("test"), .queued)
            XCTAssertEqual(s.shutdownBuffersForTest.map { $0.map { $0["type"] as? String } },
                           drain ? [["user"], []] : [[], ["user"]])
            s.retractShutdownNotice()
            XCTAssertTrue(s.shutdownBuffersForTest.allSatisfy(\.isEmpty))
            XCTAssertNil(s.shutdownState)
            XCTAssertTrue(bridge.retryAwaitingSend)
        }
    }
}

extension ShutdownCapsuleTests {
    @MainActor func testBusyAfterDeliveryThenCancel() throws {
        let dir = try directory()
        let room = ShutdownRoom(id: UUID(), engine: "agy", state: .working)
        let fd = open(dir.appendingPathComponent("shutdown-capsule.json.lock").path, O_CREAT | O_RDWR, 0o600)
        defer { close(fd) }
        var removed = [UUID]()
        let c = ShutdownCapsuleController(directory: dir, rooms: { [room] }, deliver: { _, _ in
            XCTAssertEqual(flock(fd, LOCK_EX | LOCK_NB), 0)
            return .queued
        }, retract: { removed.append($0) })
        c.start(minutes: 1)
        XCTAssertFalse(c.isReadOnly)
        c.cancel()
        XCTAssertEqual(flock(fd, LOCK_UN), 0)
        c.reloadIfChanged()
        XCTAssertEqual(removed, [room.id])
        XCTAssertEqual(c.phase, .idle)
    }
}

extension ShutdownCapsuleTests {
    @MainActor func testBusyFinishRescansBeforeRetry() throws {
        let dir = try directory()
        var room = ShutdownRoom(id: UUID(), engine: "claude", state: .offline, background: 1)
        let c = ShutdownCapsuleController(directory: dir, rooms: { [room] })
        c.start(minutes: 1)
        let fd = open(dir.appendingPathComponent("shutdown-capsule.json.lock").path, O_RDWR)
        defer { close(fd) }
        XCTAssertEqual(flock(fd, LOCK_SH | LOCK_NB), 0)
        room.background = 0
        c.reloadIfChanged()
        XCTAssertTrue(c.sleepGuard.isHolding)
        room.background = 2
        XCTAssertEqual(flock(fd, LOCK_UN), 0)
        c.reloadIfChanged()
        XCTAssertTrue(c.sleepGuard.isHolding)
        XCTAssertEqual(c.entries.first?.backgroundTasks, 2)
        XCTAssertEqual(c.entries.first?.status, .backgroundPending)
    }
}

extension ShutdownCapsuleTests {
    @MainActor func testCancelBeforeBusyStartCommits() throws {
        let dir = try directory()
        let url = dir.appendingPathComponent("shutdown-capsule.json")
        let room = ShutdownRoom(id: UUID(), engine: "agy", state: .working)
        var sends = 0
        let c = ShutdownCapsuleController(directory: dir, rooms: { [room] },
            deliver: { _, _ in sends += 1; return .queued })
        let fd = open(url.appendingPathExtension("lock").path, O_CREAT | O_RDWR, 0o600)
        defer { close(fd) }
        XCTAssertEqual(flock(fd, LOCK_EX | LOCK_NB), 0)
        c.start(minutes: 1)
        XCTAssertTrue(c.startPending)
        c.cancel()
        XCTAssertFalse(c.startPending)
        XCTAssertEqual(flock(fd, LOCK_UN), 0)
        c.reloadIfChanged()
        c.reloadIfChanged()
        XCTAssertEqual(sends, 0)
        XCTAssertFalse(c.sleepGuard.isHolding)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    @MainActor func testOwnedConflictBoundAndConvergence() throws {
        let dir = try directory()
        let url = dir.appendingPathComponent("shutdown-capsule.json")
        var room = ShutdownRoom(id: UUID(), engine: "agy", state: .offline, background: 1)
        var snapshots = [Data]()
        var attempts = 0
        let c = ShutdownCapsuleController(directory: dir, rooms: {
            if !snapshots.isEmpty {
                attempts += 1
                do { try snapshots.removeFirst().write(to: url, options: .atomic) }
                catch { XCTFail("寫入測試快照失敗") }
            }
            return [room]
        })
        c.start(minutes: 1)
        let original = try Data(contentsOf: url)
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: original) as? [String: Any])
        var entries = try XCTUnwrap(json["entries"] as? [[String: Any]])
        for count in 2...8 {
            entries[0]["backgroundTasks"] = count
            json["entries"] = entries
            snapshots.append(try JSONSerialization.data(withJSONObject: json))
        }
        snapshots.append(original) // 舊版最後也能退出遞迴，避免測試程序崩潰。
        try snapshots.removeFirst().write(to: url)
        room.background = 10
        c.reloadIfChanged()
        XCTAssertLessThanOrEqual(attempts, 4)
        snapshots.removeAll()
        c.reloadIfChanged()
        XCTAssertEqual(c.entries.first?.backgroundTasks, 10)
        XCTAssertEqual(ShutdownCapsuleController(directory: dir).entries.first?.backgroundTasks, 10)
    }

    @MainActor func testTakeoverBusyCancelPreservesInterruptedRecord() throws {
        let dir = try directory()
        let room = ShutdownRoom(id: UUID(), engine: "agy", state: .working)
        var retracted = [UUID]()
        let owner = ShutdownCapsuleController(directory: dir, rooms: { [room] },
                                              deliver: { _, _ in .queued })
        owner.start(minutes: 5)
        XCTAssertEqual(owner.entries.first?.status, .queued)

        var ownerAlive = true
        let observer = ShutdownCapsuleController(directory: dir, retract: { retracted.append($0) },
                                                 alive: { _, _ in ownerAlive })
        XCTAssertTrue(observer.isReadOnly)
        if case .counting = observer.phase {} else {
            XCTFail("Expected observer in counting phase while owner is alive")
        }

        // 實例 A 異常結束，但鎖被共享鎖佔用，讓 B 讀到 .counting 後接管寫入落入 busy pendingWrite
        ownerAlive = false
        let lockPath = dir.appendingPathComponent("shutdown-capsule.json.lock").path
        let fd = open(lockPath, O_RDWR)
        XCTAssertGreaterThanOrEqual(fd, 0)
        defer { close(fd) }
        XCTAssertEqual(flock(fd, LOCK_SH | LOCK_NB), 0)

        observer.reloadIfChanged()
        XCTAssertTrue(observer.isReadOnly)

        // 接管尚未落盤前呼叫 cancel() 不得改寫中斷紀錄或撤回通知
        observer.cancel()
        XCTAssertTrue(retracted.isEmpty)

        XCTAssertEqual(flock(fd, LOCK_UN), 0)
        observer.reloadIfChanged()
        XCTAssertEqual(observer.phase, .finished)
        XCTAssertFalse(observer.isReadOnly)
        XCTAssertNil(observer.warning)
        XCTAssertTrue(observer.showingReview)
        XCTAssertEqual(observer.pendingReview.map(\.status), [.interrupted])
        XCTAssertEqual(observer.pendingReview.first?.acknowledged, false)

        let reopened = ShutdownCapsuleController(directory: dir)
        XCTAssertEqual(reopened.phase, .finished)
        XCTAssertEqual(reopened.pendingReview.map(\.status), [.interrupted])
        XCTAssertEqual(reopened.pendingReview.first?.acknowledged, false)
    }
}
