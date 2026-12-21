import Foundation
import Darwin

protocol VocabSourceAdapter {
    func sync() async throws -> [VocabDeck]
}

enum VocabError: Error, LocalizedError, Equatable {
    case writeFailed(String), credentials, timeout, tooLarge, invalid, failed, locked, corrupt(String), logFailed

    case cardNotFound, dailyLimitReached

    var errorDescription: String? {
        switch self {
        case .writeFailed(let file): return L("無法儲存 \(file)。")
        case .credentials: return L("憑證失效，請更新憑證後再同步。")
        case .timeout: return L("單字同步逾時。")
        case .tooLarge: return L("單字資料超過上限。")
        case .invalid: return L("單字來源、資料格式或音檔路徑無效。")
        case .failed: return L("單字同步失敗。")
        case .locked: return L("進度已鎖定，請先確認備份再選「重新開始」。")
        case .corrupt(let file): return L("無法讀取 \(file)，已改名備份。")
        case .cardNotFound: return L("找不到這張單字卡，請重新開啟字庫。")
        case .dailyLimitReached: return L("今日新卡額度已用完。")
        case .logFailed: return L("進度已儲存，但複習紀錄追加失敗。")
        }
    }
}

struct ExternalVocabAdapter: VocabSourceAdapter {
    let name: String
    let root: URL
    let timeout: TimeInterval

    init(name: String, root: URL = Edition.support("vocab"), timeout: TimeInterval = 600) {
        self.name = name
        self.root = root
        self.timeout = timeout
    }

    private struct Payload: Decodable {
        let version: Int
        let decks: [VocabDeck]
    }

    private var cache: URL { root.appendingPathComponent("cache/\(name)") }

    static func isValidName(_ name: String) -> Bool {
        name != "mock" && name.wholeMatch(of: #/[A-Za-z0-9_-]+/#) != nil
    }

    private var validName: Bool {
        Self.isValidName(name)
    }

    private func checkedCache() throws -> String {
        guard let parent = ClaudeEnvironment.physical(root.path),
              let actual = ClaudeEnvironment.physical(cache.path),
              actual == parent + "/cache/" + name else { throw VocabError.invalid }
        return actual
    }

    func audioURL(_ path: String) throws -> URL {
        guard validName, !path.isEmpty, !path.hasPrefix("/"), !path.utf8.contains(0),
              !path.split(separator: "/").contains("..") else { throw VocabError.invalid }
        let base = try checkedCache()
        var url = cache
        for part in path.split(separator: "/") {
            url.appendPathComponent(String(part))
            var info = stat()
            if lstat(url.path, &info) == 0 {
                guard let actual = ClaudeEnvironment.physical(url.path),
                      actual.hasPrefix(base + "/") else { throw VocabError.invalid }
            } else if errno != ENOENT {
                throw VocabError.invalid
            }
        }
        return url
    }

    func sync() async throws -> [VocabDeck] {
        guard validName else { throw VocabError.invalid }
        do {
            let parent = root.appendingPathComponent("cache")
            for directory in [parent, cache] {
                var info = stat()
                if lstat(directory.path, &info) == 0 {
                    guard info.st_mode & S_IFMT == S_IFDIR else { throw VocabError.invalid }
                } else if errno != ENOENT { throw VocabError.invalid }
            }
            try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
            _ = try checkedCache()
            let data = try await run()
            guard let payload = try? JSONDecoder().decode(Payload.self, from: data),
                  (1...2).contains(payload.version) else { throw VocabError.invalid }
            var ids = Set<String>()
            for deck in payload.decks {
                guard deck.source == name, ids.insert(deck.id).inserted,
                      Set(deck.cards.map(\.id)).count == deck.cards.count else { throw VocabError.invalid }
                if let cover = deck.cover { _ = try audioURL(cover) }
                for card in deck.cards {
                    try validate(card.audio)
                    for example in card.examples { try validate(example.audio) }
                }
            }
            return payload.decks
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as VocabError {
            throw error
        } catch {
            throw VocabError.failed
        }
    }

    private func validate(_ audio: VocabAudio?) throws {
        if let us = audio?.us { _ = try audioURL(us) }
        if let uk = audio?.uk { _ = try audioURL(uk) }
    }

    private func spawn(stdout: Int32) throws -> pid_t {
        var actions: posix_spawn_file_actions_t?
        var attr: posix_spawnattr_t?
        guard posix_spawn_file_actions_init(&actions) == 0 else { throw VocabError.failed }
        defer { posix_spawn_file_actions_destroy(&actions) }
        guard posix_spawnattr_init(&attr) == 0 else { throw VocabError.failed }
        defer { posix_spawnattr_destroy(&attr) }
        guard posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT)) == 0,
              posix_spawnattr_setpgroup(&attr, 0) == 0,
              posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0) == 0,
              posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, "/dev/null", O_WRONLY, 0) == 0,
              posix_spawn_file_actions_adddup2(&actions, stdout, STDOUT_FILENO) == 0 else {
            throw VocabError.failed
        }
        let path = root.appendingPathComponent("adapters/\(name)/run").path
        // 型別寫明：CI 的編譯器（macos-latest）無法從 map { strdup($0) } 推出元素型別
        let argStrings: [String] = [path, "sync", "--cache", cache.path]
        var args: [UnsafeMutablePointer<CChar>?] = argStrings.map { strdup($0) }
        defer { args.forEach { free($0) } }
        guard !args.contains(nil) else { throw VocabError.failed }
        args.append(nil)
        var pid: pid_t = 0
        guard posix_spawn(&pid, path, &actions, &attr, &args, environ) == 0 else { throw VocabError.failed }
        return pid
    }

    // EV_CLEAR 讓 EOF 只喚醒一次。即使孫行程仍持有寫端，也能獨立等到主行程退出。
    private final class AdapterEvents: Sendable {
        private let queue: Int32

        init(fd: Int32, pid: pid_t) throws {
            queue = kqueue()
            guard queue >= 0 else { throw VocabError.failed }
            var changes = [
                kevent(ident: UInt(fd), filter: Int16(EVFILT_READ), flags: UInt16(EV_ADD | EV_CLEAR),
                       fflags: 0, data: 0, udata: nil),
                kevent(ident: 0, filter: Int16(EVFILT_USER), flags: UInt16(EV_ADD | EV_CLEAR),
                       fflags: 0, data: 0, udata: nil),
                kevent(ident: UInt(pid), filter: Int16(EVFILT_PROC), flags: UInt16(EV_ADD | EV_ONESHOT),
                       fflags: NOTE_EXIT, data: 0, udata: nil)
            ]
            // 快速退出的子行程可能已無法註冊，接下來的 waitid 仍會取得退出狀態。
            if kevent(queue, &changes, 3, nil, 0, nil) < 0 && errno != ESRCH {
                throw VocabError.failed
            }
        }

        deinit { close(queue) }

        func wait(until deadline: ContinuousClock.Instant) async throws {
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    // 阻塞等待交給 GCD，避免佔用 Swift 並行執行緒。
                    DispatchQueue.global().async { [self] in
                        let remaining = max(.zero, ContinuousClock.now.duration(to: deadline)).components
                        var timeout = timespec(tv_sec: Int(remaining.seconds),
                                               tv_nsec: Int(remaining.attoseconds / 1_000_000_000))
                        var event = kevent()
                        if kevent(queue, nil, 0, &event, 1, &timeout) < 0 && errno != EINTR {
                            continuation.resume(throwing: VocabError.failed)
                        } else {
                            continuation.resume()
                        }
                    }
                }
            } onCancel: { [self] in
                var wake = kevent(ident: 0, filter: Int16(EVFILT_USER), flags: 0,
                                  fflags: UInt32(NOTE_TRIGGER), data: 0, udata: nil)
                while kevent(queue, &wake, 1, nil, 0, nil) < 0 && errno == EINTR {}
            }
        }
    }

    private func run() async throws -> Data {
        let pipe = Pipe()
        let fd = pipe.fileHandleForReading.fileDescriptor
        guard fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else { throw VocabError.failed }
        let pid = try spawn(stdout: pipe.fileHandleForWriting.fileDescriptor)
        defer {
            kill(-pid, SIGKILL)
            while waitpid(pid, nil, 0) == -1 && errno == EINTR {}
        }
        try pipe.fileHandleForWriting.close()
        var info = siginfo_t()
        let deadline = ContinuousClock.now + .seconds(timeout)
        let events = try AdapterEvents(fd: fd, pid: pid)
        defer { withExtendedLifetime(pipe) {} }
        var output = Data()
        var buffer = [UInt8](repeating: 0, count: 65536)
        while true {
            try Task.checkCancellation()
            guard ContinuousClock.now < deadline else { throw VocabError.timeout }
            // 先確認退出再排空管線，保留 PID 直到整組清理完成。
            if info.si_pid == 0 && waitid(P_PID, id_t(pid), &info, WEXITED | WNOHANG | WNOWAIT) != 0 {
                if errno == EINTR { continue }
                throw VocabError.failed
            }
            let n = read(fd, &buffer, buffer.count)
            if n > 0 {
                guard output.count + n <= 50_000_000 else { throw VocabError.tooLarge }
                output.append(contentsOf: buffer.prefix(n))
                continue
            }
            if n < 0 && errno == EINTR { continue }
            if n < 0 && errno != EAGAIN { throw VocabError.failed }
            if info.si_pid == pid { break }
            try await events.wait(until: deadline)
        }
        guard info.si_code == CLD_EXITED else { throw VocabError.failed }
        switch info.si_status {
        case 0: return output
        case 77: throw VocabError.credentials
        default: throw VocabError.failed
        }
    }
}
