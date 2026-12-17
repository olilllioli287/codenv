import AppKit
import Combine

enum ShutdownStatus: String, Codable {
    case queued, working, backgroundPending, awaitingApproval, skipped, held, archived, offline
    case idleBeforeSend, stopped, notStopped, addedDuringShutdown, interrupted
}

struct ShutdownEntry: Codable, Identifiable, Equatable {
    let id: UUID
    let engine: String
    var status: ShutdownStatus
    var notifiedAt: Date?
    var backgroundTasks: Int
    var acknowledged: Bool

    var needsReview: Bool {
        !acknowledged && ![.archived, .offline, .idleBeforeSend, .skipped, .stopped].contains(status)
    }
}

enum ShutdownPhase: Equatable { case idle, counting(deadline: Date), finished }

enum ShutdownFailureKind: Equatable { case corrupt, io }

struct ShutdownRoom {
    let id: UUID
    let engine: String
    var state: ShutdownStatus
    var background = 0
    var progress: ShutdownStatus? = nil
}

private struct ShutdownBatch: Codable, Equatable {
    enum Stage: String, Codable { case counting, finished, cancelled, acknowledged }
    let version: Int
    let id: UUID
    let created: Date
    let deadline: Date
    let ownerPID: pid_t
    let ownerStartedAt: Date
    var stage: Stage
    var entries: [ShutdownEntry]
}

private struct ShutdownFile {
    let url: URL
    enum Failure: Error { case corrupt, io, busy, changed }

    // 每次寫入都在同一把鎖內重讀比對，避免兩個待機視窗同時起跑。
    func access(expected: ShutdownBatch? = nil, replacingWith next: ShutdownBatch? = nil) throws -> ShutdownBatch? {
        if next == nil {
            var info = stat()
            if lstat(url.path, &info) != 0 {
                guard errno == ENOENT else { throw errno == ELOOP ? Failure.corrupt : Failure.io }
                return nil
            }
        }
        let lock = url.appendingPathExtension("lock")
        let backup = url.appendingPathExtension("bak")
        for path in [url, lock, backup] {
            if UnattendedPathGuard.isSymlinkPath(path) { throw Failure.corrupt }
            try UnattendedPathGuard.validateIsolatedTarget(path).get()
        }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let fd = open(lock.path, O_CREAT | O_RDWR | O_NOFOLLOW | O_NONBLOCK, 0o600)
        guard fd >= 0 else { throw errno == ELOOP ? Failure.corrupt : Failure.io }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw Failure.io }
        guard info.st_mode & S_IFMT == S_IFREG else { throw Failure.corrupt }
        let end = ProcessInfo.processInfo.systemUptime + 0.2
        while flock(fd, (next == nil ? LOCK_SH : LOCK_EX) | LOCK_NB) != 0 {
            guard errno == EWOULDBLOCK, ProcessInfo.processInfo.systemUptime < end else { throw Failure.busy }
            usleep(5000)
        }
        var previous: ShutdownBatch?
        var bytes: Data?
        switch UnattendedModeStore.safeReadRegularFile(url) {
        case .notFound: break
        case .failed(let reason):
            var st = stat()
            if reason.contains("符號連結") || reason.contains("非一般檔案")
                || (lstat(url.path, &st) == 0 && (st.st_mode & S_IFMT) != S_IFREG) {
                throw Failure.corrupt
            }
            throw Failure.io
        case .data(let data):
            let batch: ShutdownBatch
            do { batch = try JSONDecoder().decode(ShutdownBatch.self, from: data) }
            catch { throw Failure.corrupt }
            guard batch.version == 1, batch.ownerPID > 0, batch.deadline > batch.created,
                  Set(batch.entries.map(\.id)).count == batch.entries.count,
                  batch.entries.allSatisfy({ ["claude","codex","apple","local","agy","copilot"].contains($0.engine) && $0.backgroundTasks >= 0 })
            else { throw Failure.corrupt }
            previous = batch
            bytes = data
        }
        guard let next else { return previous }
        guard previous == expected else { throw Failure.changed }
        let data = try JSONEncoder().encode(next)
        if let bytes {
            try UnattendedModeStore.atomicWriteBytes(bytes, to: backup, tmpPrefix: "shutdown-bak")
        }
        try UnattendedModeStore.atomicWriteBytes(data, to: url, tmpPrefix: "shutdown")
        return next
    }
}

@MainActor final class ShutdownCapsuleController: ObservableObject {
    @Published private(set) var phase: ShutdownPhase = .idle
    @Published private(set) var entries: [ShutdownEntry] = []
    @Published private(set) var pendingReview: [ShutdownEntry] = []
    @Published private(set) var warning: String?
    @Published private(set) var isReadOnly = false
    @Published private(set) var failureKind: ShutdownFailureKind?
    @Published private(set) var startPending = false
    @Published var showingReview = false
    // 啟動讀檔或接管尚未完成時，先擋住自動作業。
    private(set) var paused = true
    var onPause: ((Bool) -> Void)?
    let sleepGuard: IdleSleepGuard
    private let file: ShutdownFile
    private let clock: () -> Date
    private let rooms: () -> [ShutdownRoom]
    private let deliver: (UUID, String) -> ShutdownStatus
    private let retract: (UUID) -> Void
    private let name: (UUID) -> String?
    private let alive: (pid_t, Date) -> Bool
    private var batch: ShutdownBatch?
    private var owned: UUID?
    private var failed = false
    private var consecutiveBusy = 0
    private var conflictDepth = 0
    // 保留尚未落盤的快照和成功後的動作。重試仍須以原 batch 比對磁碟。
    private struct PendingWrite {
        let batch: ShutdownBatch
        let completion: (ShutdownCapsuleController, ShutdownBatch) -> Void
    }
    private var pendingWrite: PendingWrite?

    private func lockBusy() {
        consecutiveBusy += 1
        if consecutiveBusy >= 5 { fail(.io) }
    }

    init(directory: URL = ClaudeTestRoots.state ?? Edition.supportDir, clock: @escaping () -> Date = Date.init,
         rooms: @escaping () -> [ShutdownRoom] = { [] },
         deliver: @escaping (UUID, String) -> ShutdownStatus = { _, _ in .offline },
         retract: @escaping (UUID) -> Void = { _ in }, name: @escaping (UUID) -> String? = { _ in nil },
         alive: @escaping (pid_t, Date) -> Bool = { pid, start in
             if let actual = ProcessScan.startTime(of: pid), start != .distantPast { return abs(actual.timeIntervalSince(start)) < 0.001 }
             return kill(pid, 0) == 0 || errno != ESRCH
         }, backend: IdleSleepBackend = MockIdleSleepBackend()) {
        file = ShutdownFile(url: directory.appendingPathComponent("shutdown-capsule.json"))
        self.clock = clock
        self.rooms = rooms
        self.deliver = deliver
        self.retract = retract
        self.name = name
        self.alive = alive
        sleepGuard = IdleSleepGuard(backend: backend)
        reloadIfChanged()
    }

    func displayName(for id: UUID) -> String {
        name(id) ?? L("已移除的聊天室（\(id.uuidString.prefix(8))）")
    }

    func remaining(at now: Date) -> TimeInterval? {
        guard case let .counting(deadline) = phase else { return nil }
        return max(0, deadline.timeIntervalSince(now))
    }

    static func notice(_ start: Date, _ deadline: Date) -> String {
        let iso = ISO8601DateFormatter()
        return "收工時間 \(iso.string(from: start))，期限 \(iso.string(from: deadline))。請在期限前完成目前步驟、寫下進度，不再開新背景任務、不開新工作，完成後停下。"
    }

    private func pause(_ value: Bool) {
        guard paused != value else { return }
        paused = value
        onPause?(value)
    }

    private func fail(_ kind: ShutdownFailureKind) {
        pendingWrite = nil
        startPending = false
        failed = true
        failureKind = kind
        isReadOnly = true
        warning = L("收工紀錄無法安全讀寫，已保留原檔。確認後才恢復自動作業。")
        sleepGuard.shutdown()
        phase = .finished
        pause(true)
        showingReview = true
    }

    private func apply(_ next: ShutdownBatch) {
        batch = next
        entries = next.entries
        pendingReview = next.stage == .finished ? entries.filter(\.needsReview) : []
        switch next.stage {
        case .counting: phase = .counting(deadline: next.deadline)
        case .finished: phase = .finished
        case .acknowledged, .cancelled: phase = .idle
        }
        pause(phase != .idle)
        let holding = next.stage == .counting && !isReadOnly
        sleepGuard.sync(mode: holding ? .unattended : .present, activeWorkCount: holding ? 1 : 0)
        if !isReadOnly { warning = sleepGuard.lastWarning.map { _ in L("收工期間無法防止系統休眠。") } }
        if phase == .idle { showingReview = false }
    }

    private func save(_ next: ShutdownBatch,
                      completion: @escaping (ShutdownCapsuleController, ShutdownBatch) -> Void = { _, _ in }) {
        pendingWrite = nil
        do {
            _ = try file.access(expected: batch, replacingWith: next)
            consecutiveBusy = 0
            startPending = false
            apply(next)
            completion(self, next)
        } catch ShutdownFile.Failure.busy {
            pendingWrite = PendingWrite(batch: next, completion: completion)
            startPending = phase == .idle && next.stage == .counting
            lockBusy()
        } catch ShutdownFile.Failure.changed {
            consecutiveBusy = 0
            startPending = false
            // 其他寫入者持續更新時，交回下一次輪詢。
            guard conflictDepth < 3 else { return }
            conflictDepth += 1
            defer { conflictDepth -= 1 }
            reloadIfChanged()
        } catch ShutdownFile.Failure.corrupt {
            fail(.corrupt)
        } catch {
            fail(.io)
        }
    }

    func start(minutes: Int) {
        guard !paused, !isReadOnly, pendingWrite == nil, phase == .idle else { return }
        let now = clock()
        let deadline = now.addingTimeInterval(Double(min(240, max(1, minutes))) * 60)
        let initial = rooms().map { room in
            ShutdownEntry(id: room.id, engine: room.engine, status: room.state, notifiedAt: nil,
                          backgroundTasks: room.background, acknowledged: false)
        }
        let next = ShutdownBatch(version: 1, id: UUID(), created: now, deadline: deadline,
                                 ownerPID: getpid(), ownerStartedAt: ProcessScan.startTime(of: getpid()) ?? .distantPast,
                                 stage: .counting, entries: initial)
        save(next) { controller, saved in controller.beginDelivery(saved) }
    }

    private func beginDelivery(_ saved: ShutdownBatch) {
        owned = saved.id
        var next = saved
        let text = Self.notice(saved.created, saved.deadline)
        for i in saved.entries.indices where saved.entries[i].status == .working {
            guard clock() < saved.deadline else { next.entries[i].status = .notStopped; continue }
            let result = deliver(saved.entries[i].id, text)
            next.entries[i].status = result
            if result == .queued { next.entries[i].notifiedAt = clock() }
        }
        settle(next)
    }

    func cancel() {
        if phase == .idle, pendingWrite?.batch.stage == .counting {
            pendingWrite = nil
            startPending = false
            sleepGuard.shutdown()
            return
        }
        guard !isReadOnly, case .counting = phase, var next = pendingWrite?.batch ?? batch, owned == next.id else { return }
        next.stage = .cancelled
        for i in next.entries.indices { next.entries[i].acknowledged = true }
        // 先撤回，避免等鎖期間通知被消費；後續重試只寫磁碟。
        if pendingWrite?.batch.stage == .cancelled { return }
        for entry in next.entries where entry.notifiedAt != nil { retract(entry.id) }
        save(next)
    }

    func acknowledgeAll() {
        guard phase == .finished else { return }
        if failed {
            showingReview = false
            phase = .idle
            pause(false)
            return
        }
        guard !isReadOnly, var next = batch else { return }
        next.stage = .acknowledged
        for i in next.entries.indices { next.entries[i].acknowledged = true }
        save(next)
    }

    func reloadIfChanged() {
        guard !failed else { return }
        if let pendingWrite {
            var next = pendingWrite.batch
            if owned == next.id, case .counting = phase, next.stage != .cancelled {
                // 等鎖期間可能又有新回合或背景任務，不能直接提交舊的完成判定。
                self.pendingWrite = nil
                next.stage = .counting
                settle(next)
            } else {
                save(next, completion: pendingWrite.completion)
            }
            return
        }
        do {
            let snapshot = try file.access()
            consecutiveBusy = 0
            guard var disk = snapshot else {
                if batch != nil { fail(.io) } else { pause(false) }
                return
            }
            if disk.stage == .counting {
                if owned == disk.id {
                    if batch != disk { apply(disk) }
                    settle(disk)
                    return
                }
                if alive(disk.ownerPID, disk.ownerStartedAt) {
                    if batch != disk || !isReadOnly {
                        isReadOnly = true
                        warning = L("另一個實例正在收工，本視窗僅供檢視。")
                        apply(disk)
                    }
                    return
                }
                batch = disk
                disk.stage = .finished
                for i in disk.entries.indices where disk.entries[i].needsReview {
                    disk.entries[i].status = .interrupted
                }
                save(disk) { controller, _ in
                    controller.isReadOnly = false
                    controller.warning = nil
                    controller.showingReview = true
                }
            } else if disk != batch || isReadOnly {
                isReadOnly = false
                apply(disk)
                showingReview = disk.stage == .finished
            }
        } catch ShutdownFile.Failure.busy {
            lockBusy()
        } catch ShutdownFile.Failure.corrupt {
            fail(.corrupt)
        } catch {
            fail(.io)
        }
    }

    private func settle(_ original: ShutdownBatch) {
        var next = original
        let current = Dictionary(rooms().map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let expired = clock() >= next.deadline
        for i in next.entries.indices {
            var entry = next.entries[i]
            let room = current[entry.id]
            entry.backgroundTasks = room?.background ?? entry.backgroundTasks
            if entry.notifiedAt != nil {
                switch room?.state {
                case .held: entry.status = .held
                case .awaitingApproval: entry.status = .awaitingApproval
                case .offline where entry.backgroundTasks > 0: entry.status = .backgroundPending
                case .offline, .archived, nil: entry.status = .notStopped
                default:
                    entry.status = room?.progress ?? .queued
                    if entry.status == .stopped {
                        if room?.state != .idleBeforeSend { entry.status = .working }
                        else if entry.backgroundTasks > 0 { entry.status = .backgroundPending }
                    }
                }
                if expired && [.queued, .working, .backgroundPending].contains(entry.status) { entry.status = .notStopped }
            } else if [.idleBeforeSend, .offline, .backgroundPending].contains(entry.status),
                      let room, [.idleBeforeSend, .offline].contains(room.state) {
                entry.status = entry.backgroundTasks > 0 ? .backgroundPending : room.state
            } else if [.idleBeforeSend, .offline, .archived, .skipped, .backgroundPending].contains(entry.status),
                      let room, [.working, .held, .awaitingApproval].contains(room.state) {
                entry.status = .addedDuringShutdown
            }
            next.entries[i] = entry
        }
        let known = Set(next.entries.map(\.id))
        for room in current.values where !known.contains(room.id) {
            let background = room.background > 0 && [.idleBeforeSend, .offline].contains(room.state)
            guard background || [.working, .held, .awaitingApproval].contains(room.state) else { continue }
            next.entries.append(ShutdownEntry(id: room.id, engine: room.engine,
                                              status: background ? .backgroundPending : .addedDuringShutdown,
                                              backgroundTasks: room.background, acknowledged: false))
        }
        if expired || !next.entries.contains(where: \.needsReview) { next.stage = .finished }
        guard next != batch else {
            consecutiveBusy = 0
            return
        }
        if expired {
            // 到期後不再讓本層暫存的通知排入新回合。
            for entry in next.entries where entry.notifiedAt != nil && entry.status != .stopped {
                retract(entry.id)
            }
        }
        save(next)
    }
}

@MainActor enum ShutdownCapsuleProbe {
    static func run(in directory: URL) -> Bool {
        var now = Date()
        var sends = 0
        var active = ShutdownRoom(id: UUID(), engine: "apple", state: .working)
        let idle = ShutdownRoom(id: UUID(), engine: "local", state: .idleBeforeSend)
        let archived = ShutdownRoom(id: UUID(), engine: "claude", state: .archived)
        let controller = ShutdownCapsuleController(directory: directory, clock: { now },
            rooms: { [active, idle, archived] }, deliver: { id, text in
                sends += 1
                guard id == active.id, text == ShutdownCapsuleController.notice(now, now.addingTimeInterval(60)) else { return .notStopped }
                return .queued
            })
        guard controller.phase == .idle, controller.entries.isEmpty else { return false }
        controller.start(minutes: 1)
        guard sends == 1, controller.remaining(at: now) == 60, controller.entries.first?.status == .queued else { return false }
        active.state = .idleBeforeSend
        active.progress = .stopped
        controller.reloadIfChanged()
        guard controller.phase == .finished, controller.pendingReview.isEmpty else { return false }
        controller.acknowledgeAll()
        active.state = .working
        active.progress = .queued
        controller.start(minutes: 1)
        now.addTimeInterval(61)
        controller.reloadIfChanged()
        let restart = ShutdownCapsuleController(directory: directory, deliver: { _, _ in sends += 1; return .queued })
        guard restart.paused, restart.showingReview, restart.pendingReview.first?.status == .notStopped else { return false }
        restart.acknowledgeAll()
        return sends == 2 && !restart.paused
    }
}
