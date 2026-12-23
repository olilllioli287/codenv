import Foundation
import CryptoKit
import CommonCrypto
import Security
import Darwin

/// batch＝哪一次設定的（那次的 salt）：確認時要對得上，不能拿舊的去確認新的
struct RemoteEnrollment { let batch: Data; let totpSecretBase32: String; let otpauthURI: String; let recoveryCodes: [String] }
enum RemoteLoginResult: Equatable { case ok(token: String, csrf: String, deviceID: String); case invalid; case locked(retryAfter: TimeInterval); case notConfigured; case storage }
struct RemoteSession { let deviceID: String; let csrf: String }
struct RemoteDevice { let deviceID: String; let name: String; let userAgentShort: String; let createdAt: Date; let lastSeen: Date; let isCurrent: Bool }
/// delete 回 true＝真的不在了（本來就沒有也算）
protocol RemoteSecretStore { func load() -> RemoteSecret; func write(_ d: Data) -> Bool; func delete() -> Bool }
/// missing＝真的沒有這一筆；unreadable＝鑰匙圈鎖住、沒按允許、系統出錯：東西可能還在
enum RemoteSecret: Equatable { case value(Data), missing, unreadable }
extension RemoteSecretStore { func read() -> Data? { if case .value(let d) = load() { return d }; return nil } }

private enum RemoteAuthError: Error { case passwordTooShort, random, storage, invalidState, closed }

// 不用 Foundation 的預設寫檔權限，避免敏感暫存檔短暫可被其他帳號讀取。
// unless＝暫存檔寫好、要換上去之前再問一次，回 true 就不換（寫檔可能很慢，等的時候已經結束了）
func remoteAtomicWrite(_ data: Data, to url: URL, unless: () -> Bool = { false }) throws {
    let temp = url.deletingLastPathComponent().appendingPathComponent(".remote-" + UUID().uuidString)
    let fd = Darwin.open(temp.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, mode_t(0o600))
    guard fd >= 0 else { throw RemoteAuthError.storage }
    defer { Darwin.close(fd); Darwin.unlink(temp.path) }
    try data.withUnsafeBytes { bytes in
        var offset = 0
        while offset < bytes.count {
            let n = Darwin.write(fd, bytes.baseAddress!.advanced(by: offset), bytes.count - offset)
            if n < 0 && errno == EINTR { continue }
            guard n > 0 else { throw RemoteAuthError.storage }
            offset += n
        }
    }
    guard fchmod(fd, 0o600) == 0, fsync(fd) == 0 else { throw RemoteAuthError.storage }
    if unless() { throw RemoteAuthError.closed }
    guard Darwin.rename(temp.path, url.path) == 0 else { throw RemoteAuthError.storage }
    // 改名也要落盤：不然剛存好就斷電，重開後會是舊的那份（撤銷過的登入又活了）
    let folder = Darwin.open(url.deletingLastPathComponent().path, O_RDONLY | O_DIRECTORY)
    guard folder >= 0 else { throw RemoteAuthError.storage }
    defer { Darwin.close(folder) }
    guard fsync(folder) == 0 else { throw RemoteAuthError.storage }
}

final class FileSecretStore: RemoteSecretStore {
    private let url: URL
    private let lock = NSLock()
    init(url: URL) { self.url = url }
    func load() -> RemoteSecret {
        lock.lock(); defer { lock.unlock() }
        do { return .value(try Data(contentsOf: url)) } catch CocoaError.fileReadNoSuchFile { return .missing } catch { return .unreadable }
    }
    func write(_ d: Data) -> Bool {
        lock.lock(); defer { lock.unlock() }
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try remoteAtomicWrite(d, to: url)
            return true
        } catch { return false }
    }
    func delete() -> Bool { lock.lock(); defer { lock.unlock() }; return Darwin.unlink(url.path) == 0 || errno == ENOENT }
}

final class KeychainSecretStore: RemoteSecretStore {
    private let service: String
    private let account: String
    private let lock = NSLock()
    init(service: String, account: String) { self.service = service; self.account = account }
    private var query: [String: Any] { [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: account] }
    func load() -> RemoteSecret {
        lock.lock(); defer { lock.unlock() }
        var q = query
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &result)
        if status == errSecItemNotFound { return .missing }
        guard status == errSecSuccess, let data = result as? Data else { return .unreadable }
        return .value(data)
    }
    func write(_ d: Data) -> Bool {
        lock.lock(); defer { lock.unlock() }
        let attrs: [String: Any] = [kSecValueData as String: d, kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly]
        let status = SecItemUpdate(query as CFDictionary, attrs as CFDictionary)
        if status == errSecSuccess { return true }
        guard status == errSecItemNotFound else { return false }
        return SecItemAdd(query.merging(attrs) { _, new in new } as CFDictionary, nil) == errSecSuccess
    }
    func delete() -> Bool { lock.lock(); defer { lock.unlock() }; let s = SecItemDelete(query as CFDictionary); return s == errSecSuccess || s == errSecItemNotFound }
}

final class RemoteAuth {
    // 測試僅在建立實例前調整；每份設定都保存實際使用的成本。
    private static let iterationsLock = NSLock()
    private static var iterationsValue = 310_000
    static var pbkdf2Iterations: Int {
        get { iterationsLock.lock(); defer { iterationsLock.unlock() }; return iterationsValue }
        set { iterationsLock.lock(); defer { iterationsLock.unlock() }; iterationsValue = newValue }
    }
    private struct Recovery: Codable { var salt: Data; var hash: Data; var used: Bool }
    private struct Session: Codable {
        var tokenHash: String; var deviceID: String; var csrf: String
        var createdAt: Date; var lastSeen: Date; var deviceName: String; var userAgentShort: String
    }
    private struct State: Codable {
        var version = 1
        var salt: Data; var iterations: Int; var passwordHash: Data
        var maxStep: Int64 = -1
        var recovery: [Recovery]; var sessions: [Session] = []
        var failures = 0; var lockedUntil: Date?
        /// 驗證碼秘密的雜湊：設定檔和鑰匙圈要是同一次設定的。對不上就永遠登不進去，要請人重新設定，不能顯示成已設定
        var secretHash: Data?
        /// 新設定的第一階段：鑰匙圈和設定檔都換好了，但還沒有人確認看過 QR code。使用者按「我記好了」或手機登入成功才拿掉。
        /// 開 codenv 時還在的話，就是中途結束了：舊的已經作廢、新的沒人知道，要重新設定
        var unconfirmed: Bool?
    }
    private struct Client { var failures: [Date] = []; var until: Date? }
    // 三把鎖，拿的順序固定 loginGate → io → lock：
    // lock 只保護記憶體，拿著時不碰鑰匙圈、不算密碼、不寫檔，主執行緒等它不會久；io 讓寫檔一次一個；loginGate 讓登入一次比對一個，限速才算得準
    private let lock = NSLock()
    private let io = NSLock()
    private let loginGate = NSLock()
    private let writer = DispatchQueue(label: "remote-auth-write", qos: .utility)
    /// 有登入失效了（踢除、登出、重設）：API 接這個立刻切斷那些裝置的即時連線，不管是從手機還是電腦按的
    var onRevoke: (() -> Void)?
    /// 撤銷存不進去：這次執行已經全部不認了、重開後也不會認（沒有憑條），但要讓使用者知道
    var onRevokeFailure: (() -> Void)?
    private let directory: URL
    /// 讀不懂的設定檔原本的內容：真的要寫新的之前才另存一份（只是打開設定頁不動檔案）。拿著 io 才能用
    private var unreadable: Data?
    private var file: URL { directory.appendingPathComponent("remote-auth.json") }
    /// 「上次的登入可以沿用」的憑條：用一次性金鑰對設定檔算的 HMAC。金鑰放在鑰匙圈（keepKey），正常結束時才產生。預設是不沿用：
    /// 開的時候先把金鑰從鑰匙圈刪掉、憑條也刪掉，才認裡面的登入；正常結束、撤銷都存好了才寫一組新的。
    /// 所以撤銷時不管什麼都寫不進去、當機、斷電，或整個資料夾從備份還原（那時的金鑰早就沒了），舊的登入都不算，要重新登入。
    /// 擋不住的只有連鑰匙圈一起倒回去的整機還原
    private static let pass = "keep-logins"
    /// nil＝沒地方放金鑰，一律不沿用
    private let keepKey: RemoteSecretStore?
    /// 結束時等太久，放棄留憑條；left＝憑條和金鑰都留好了。兩個只會有一個成立（都在 lock 裡決定）
    private var abandoned = false, left = false
    /// 結束了就是結束了：晚到的請求不能再打開、改檔，或吃掉剛留的憑條
    private var closed = false
    private var isClosed: Bool { lock.lock(); defer { lock.unlock() }; return closed }
    /// 測試用：讓別的動作剛好卡在這幾步。平常是 nil
    enum Checkpoint { case flushed, left, persisting, hashed, secretSaved }
    var checkpoint: ((Checkpoint) -> Void)?
    /// 這次執行看過憑條了：之後以記憶體為準。還沒看過之前一個登入都不認
    private var opened = false
    private let secrets: RemoteSecretStore
    private let now: () -> Date
    private var state: State?
    private var protectedFile = false
    /// 撤銷或重設沒存成：這次執行全部不認。硬碟上的帳號還在，重開 codenv 就恢復，或這次重設成功。每次失敗一個 id，晚到的收尾才分得出是不是同一次
    struct SaveFailure: Equatable { let id = UUID(); let reset: Bool }
    private var failure: SaveFailure?
    private var storageFailed: Bool { failure != nil }
    var saveFailure: SaveFailure? { lock.lock(); defer { lock.unlock() }; return failure }
    /// 設定檔在，但啟動時讀不到（權限、磁碟）：帳號可能好好的，不能當成沒設過
    var fileUnreadable: Bool { lock.lock(); defer { lock.unlock() }; return protectedFile }
    /// 帳號層級的限速（不是鎖定）：近 15 分鐘的失敗越多，兩次「實際比對」之間要隔越久（最久 10 秒）。
    /// 比對正確一定放行，所以亂打的人最多拖慢本人，不能把本人鎖在外面 24 小時；猜密碼加驗證碼每 10 秒最多一次也猜不完
    private var globalFailures: [Date] = []
    private var lastEval: Date?
    static func evalInterval(failures n: Int) -> TimeInterval { n < 5 ? 0 : (n < 10 ? 2 : (n < 20 ? 5 : 10)) }
    private var clients: [String: Client] = [:]
    private var lastWrite: Date?

    /// 只讀不寫：設定頁一打開就會建這個，不能因此改權限或搬檔案（要開的時候才 secure）
    init(directory: URL, secrets: RemoteSecretStore, keepKey: RemoteSecretStore? = nil, now: @escaping () -> Date = Date.init) {
        self.directory = directory; self.secrets = secrets; self.keepKey = keepKey; self.now = now
        guard FileManager.default.fileExists(atPath: file.path) else { return }
        guard let data = try? Data(contentsOf: file) else { protectedFile = true; return }      // 在但讀不到：不能當成沒設過，也不能蓋掉
        if let loaded = try? JSONDecoder().decode(State.self, from: data), Self.valid(loaded) {
            state = loaded
            if loaded.unconfirmed == true { secretPresent = false }
        } else { unreadable = data }
    }
    /// 沿用上次的登入之前一定要呼叫：用掉憑條，決定還算不算數。同一次執行只看一次；沒看過之前一個登入都不認。
    /// 會碰鑰匙圈，不要在主執行緒呼叫。回 false＝金鑰刪不掉：之後還可能照著它認舊的登入，所以不能開放，也不能說撤銷成功
    @discardableResult
    func open() -> Bool { io.lock(); defer { io.unlock() }; return openLocked() }
    /// 呼叫時持有 io、不持有 lock
    private func openLocked() -> Bool {
        lock.lock(); let done = opened || protectedFile, over = closed; lock.unlock()
        if over { return false }
        if done { return true }
        let pass = takePass()
        let key = pass == nil ? nil : keepKey?.read()      // 沒有憑條就不必讀，少碰一次鑰匙圈
        guard keepKey?.delete() ?? true else { return false }
        // 重讀一次：要跟憑條比的就是現在硬碟上這份
        let disk = try? Data(contentsOf: file)
        var keep = false, next: State?
        if let pass, let key, key.count == 32, let disk { keep = Self.constantTimeEqual(Data(pass.utf8), Data(Self.seal(disk, key).utf8)) }
        lock.lock()
        // 等鑰匙圈的時候結束了：金鑰刪了就好（那是往安全的方向），不再打開，也不寫檔
        if closed { lock.unlock(); return false }
        opened = true
        if let s = disk.flatMap({ try? JSONDecoder().decode(State.self, from: $0) }), Self.valid(s) { state = s } else { keep = false }
        if !keep, state?.sessions.isEmpty == false { state?.sessions = []; next = state }
        lock.unlock()
        if let next {
            EventLog.log("手機版", "上次不是開著手機版正常結束，手機要重新登入")
            _ = write(next)      // 存不進去也沒關係：金鑰沒了，下次一樣不算
        }
        return true
    }
    private static func seal(_ data: Data, _ key: Data) -> String { hex(Data(HMAC<SHA256>.authenticationCode(for: data, using: SymmetricKey(data: key)))) }
    /// 讀出憑條並刪掉。沒有或讀不到回 nil。刪不掉沒關係：對應的金鑰馬上會刪掉，留著的憑條就是廢紙
    private func takePass() -> String? {
        guard let folder = RemoteUploads.openFolder(AT_FDCWD, directory.path) else { return nil }
        defer { Darwin.close(folder) }
        let fd = openat(folder, Self.pass, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        let text = try? FileHandle(fileDescriptor: fd, closeOnDealloc: true).read(upToCount: 200)
        unlinkat(folder, Self.pass, 0)
        return text.map { String(decoding: $0, as: UTF8.self) }
    }
    /// codenv 正常結束、手機版開著的時候呼叫（連線要先關）：撤銷都存好了才留憑條。之後這個物件不再認任何登入。
    /// 會碰鑰匙圈，所以在背景做、最多等 wait 秒，不能拖住 App 結束；等不到就不留憑條，下次重新登入
    func close(wait: TimeInterval = 2) {
        let done = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInitiated).async { self.leavePass(); self.checkpoint?(.left); done.signal() }
        let finished = done.wait(timeout: .now() + wait) == .success
        lock.lock(); opened = false; closed = true; abandoned = !finished && !left; let gaveUp = abandoned; lock.unlock()
        if gaveUp { EventLog.log("手機版", "鑰匙圈太久沒回應，沒有留下沿用登入的憑條，下次手機要重新登入") }
    }
    private func leavePass() {
        flush(); checkpoint?(.flushed)
        io.lock(); defer { io.unlock() }
        // 拿到 io 才關門：在這之前進來的撤銷都已經寫完，算在這次存的裡面
        lock.lock(); let last = opened && !closed && !protectedFile && !storageFailed ? state : nil; closed = true; lock.unlock()
        func late() -> Bool { lock.lock(); defer { lock.unlock() }; return abandoned }
        guard let keepKey, let last, !last.sessions.isEmpty, write(last, closing: true), let saved = try? Data(contentsOf: file),
              let onDisk = try? JSONDecoder().decode(State.self, from: saved), onDisk.sessions.map(\.tokenHash) == last.sessions.map(\.tokenHash),
              let key = try? Self.random(32), !late(), keepKey.delete(), !late() else { return }
        let pass = directory.appendingPathComponent(Self.pass)
        var ok = keepKey.write(key) && !late()
        if ok {
            do { try remoteAtomicWrite(Data(Self.seal(saved, key).utf8), to: pass) }
            catch { ok = false; EventLog.log("手機版", "沒辦法留下可以沿用登入的憑條，下次開手機要重新登入") }
        }
        lock.lock(); left = ok && !abandoned; let keep = left; lock.unlock()
        // 放棄了、或只寫成一半：寫進去的收乾淨。金鑰刪不掉的話，下次開的時候還會再刪一次
        if !keep { Darwin.unlink(pass.path); _ = keepKey.delete() }
    }
    /// 要開放連線之前：資料夾和設定檔要是自己的真檔案（不是捷徑），權限收到只有自己能看。做不到就不能開
    func secure() -> Bool {
        io.lock(); defer { io.unlock() }
        guard !isClosed, Self.tighten(directory, O_DIRECTORY, 0o700) else { return false }
        return !FileManager.default.fileExists(atPath: file.path) || Self.tighten(file, 0, 0o600)
    }
    private static func tighten(_ url: URL, _ flag: Int32, _ mode: mode_t) -> Bool {
        let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | flag)
        guard fd >= 0 else { return false }
        defer { Darwin.close(fd) }
        var info = stat()
        return fstat(fd, &info) == 0 && info.st_uid == getuid() && fchmod(fd, mode) == 0
    }
    private static func valid(_ s: State) -> Bool {
        s.version == 1 && s.salt.count == 16 && s.passwordHash.count == 32 &&
        (1...10_000_000).contains(s.iterations) && s.maxStep >= -1 && s.failures >= 0 &&
        s.recovery.count == 10 && s.recovery.allSatisfy { $0.salt.count == 16 && $0.hash.count == 32 } &&
        s.sessions.count <= 10 && Set(s.sessions.map(\.deviceID)).count == s.sessions.count &&
        s.sessions.allSatisfy { $0.tokenHash.count == 64 && $0.tokenHash.allSatisfy { "0123456789abcdef".contains($0) } && UUID(uuidString: $0.deviceID) != nil && $0.csrf.count == 22 && $0.deviceName.count <= 60 && $0.userAgentShort.count <= 80 && $0.lastSeen >= $0.createdAt }
    }
    /// 驗證碼秘密存不存在：只在啟動、設定、重設、停用時問鑰匙圈，每個請求的 validate 不碰它（鑰匙圈慢、還可能跳視窗）
    private var secretPresent: Bool?
    private var unreadableSecret = false
    /// 上次問鑰匙圈的時候讀不到驗證碼秘密
    var secretUnreadable: Bool { lock.lock(); defer { lock.unlock() }; return unreadableSecret }
    /// 記憶體裡的狀態能不能用。呼叫時要持有 lock
    private var usable: Bool { opened && !closed && !protectedFile && !storageFailed && state != nil && secretPresent == true }
    /// 第一次會讀鑰匙圈，所以不能持有 lock、不要在主執行緒呼叫
    @discardableResult
    private func loadSecret() -> Bool {
        lock.lock()
        let known = protectedFile || storageFailed || state == nil ? false : secretPresent, expected = state?.secretHash
        lock.unlock()
        if let known { return known }
        let secret = secrets.load()
        var present = false      // 不見了、對不上：要重新設定
        if case .value(let d) = secret { present = d.count == 20 && Self.digest(d) == expected }
        // 讀不到不等於不見了：不記下來，下次再問
        lock.lock(); defer { lock.unlock() }
        if secretPresent == nil {      // 等的時候別人問到了、或重設好了，就以那個為準
            unreadableSecret = secret == .unreadable
            if secret != .unreadable { secretPresent = present }
        }
        return secretPresent == true
    }
    /// 鑰匙圈問過了沒。還沒之前不能說「沒登入」（手機會把 cookie 丟掉）
    var isReady: Bool { lock.lock(); defer { lock.unlock() }; return state == nil || (opened && !closed && secretPresent != nil) }
    /// 設過密碼沒有。只看設定檔，不讀鑰匙圈；已經知道鑰匙圈對不上的不算
    var hasAccount: Bool { lock.lock(); defer { lock.unlock() }; return !protectedFile && !storageFailed && state != nil && secretPresent != false }
    /// 設過，但鑰匙圈裡的驗證碼秘密不見了、不是同一次設定的，或上次設定到一半就結束了：要重新設定
    var needsReset: Bool { lock.lock(); defer { lock.unlock() }; return state != nil && secretPresent == false }
    /// 會讀鑰匙圈，不要在主執行緒呼叫
    var isConfigured: Bool { loadSecret() }
    /// 這次執行剛設好，還沒有人確認看過 QR code。這時結束 codenv，下次就要重新設定
    var needsConfirmation: Bool { lock.lock(); defer { lock.unlock() }; return state?.unconfirmed == true && secretPresent == true }
    /// 新設定的第二階段：記好了。回 false＝沒存好（可以再按一次），或已經不是這次設定的
    func confirmEnrollment(_ e: RemoteEnrollment) -> Bool {
        var same = false
        let result = commit { s in
            same = s.salt == e.batch
            guard same, s.unconfirmed == true else { return false }
            s.unconfirmed = nil; return true
        }
        return same && result != .failed
    }

    private enum Saved { case unchanged, saved, failed }
    /// 改設定檔裡的東西。change 回 false＝沒有東西要改。撤銷先在記憶體生效，再寫檔。
    /// 登入和確認只在帳號還能用的時候算數：等 io 的時候撤銷或重設沒存成、或驗證碼秘密對不上了，都不能成功
    private func commit(revocation: Bool = false, _ change: (inout State) -> Bool) -> Saved {
        io.lock(); defer { io.unlock() }
        let failed = { [self] () -> Saved in
            if revocation {
                if !isClosed { loadSecret() }      // 還沒問過鑰匙圈就先問：對不上的話重開也登不進去，要說重新設定
                lock.lock(); failure = SaveFailure(reset: false); if state?.unconfirmed == true { secretPresent = false }; lock.unlock()
            }
            return .failed
        }
        guard openLocked() else { return failed() }
        lock.lock()
        guard revocation || (!storageFailed && secretPresent == true) else { lock.unlock(); return .failed }
        guard !protectedFile, var next = state, change(&next) else { lock.unlock(); return .unchanged }
        if revocation { state = next }
        lock.unlock()
        return write(next) ? .saved : failed()
    }
    /// 撤銷。回 true＝存好了，或本來就沒有這筆
    private func revocation(_ change: (inout State) -> Bool) -> Bool {
        let result = commit(revocation: true, change)
        lock.lock(); let over = closed; lock.unlock()
        if result == .failed, !over { onRevokeFailure?() }      // write 失敗時已經全部不認；憑條早就用掉了，重開後也不認
        onRevoke?()
        return result != .failed
    }
    /// 呼叫時持有 io、不持有 lock。存不進去就回 false，記憶體不變：登入、確認、「最後使用」當作沒發生，磁碟恢復後再做一次就好；
    /// 撤銷、重設由呼叫的人記成 failure，全部不認。
    /// 結束了就不寫；只有關門時的最後一次（closing）例外，那次等太久被放棄了也不寫
    private func write(_ next: State, closing: Bool = false) -> Bool {
        let over = { [self] () -> Bool in lock.lock(); defer { lock.unlock() }; return closing ? abandoned : closed }
        guard !over() else { return false }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            guard Self.tighten(directory, O_DIRECTORY, 0o700) else { throw RemoteAuthError.storage }
            if let bad = unreadable {
                try remoteAtomicWrite(bad, to: directory.appendingPathComponent("remote-auth.json.壞檔-\(Int(now().timeIntervalSince1970))-\(UUID().uuidString)"))
                unreadable = nil
            }
            try remoteAtomicWrite(JSONEncoder().encode(next), to: file, unless: over)
        } catch {
            return false      // 磁碟滿、權限：不刪驗證碼秘密（刪了本人就得重設）
        }
        lock.lock(); defer { lock.unlock() }
        var merged = next      // 寫檔期間別的請求更新過「最後使用」：不要倒退
        for i in merged.sessions.indices {
            if let live = state?.sessions.first(where: { $0.deviceID == merged.sessions[i].deviceID }) { merged.sessions[i].lastSeen = max(live.lastSeen, merged.sessions[i].lastSeen) }
        }
        state = merged; lastWrite = now()
        return true
    }
    private func persistLastSeen() {
        checkpoint?(.persisting)
        io.lock(); defer { io.unlock() }
        lock.lock(); let current = usable ? state : nil; lock.unlock()
        if let current { _ = write(current) }      // 存不進去只是「最後使用」舊一點，下一分鐘再試
    }
    /// 等排著的「最後使用」寫完（測試用）
    func flush() { writer.sync {} }

    func configure(password: String) throws -> RemoteEnrollment {
        defer { onRevoke?() }
        guard password.count >= 12 else { throw RemoteAuthError.passwordTooShort }
        lock.lock(); let blocked = protectedFile; lock.unlock()
        guard !blocked else { throw RemoteAuthError.storage }
        guard open() else { throw RemoteAuthError.storage }      // 先把憑條用掉：萬一新的存不進去，舊的登入重開後也不能再算
        let salt = try Self.random(16), secret = try Self.random(20)
        let iterations = Self.pbkdf2Iterations
        let hash = try Self.derive(password, salt: salt, iterations: iterations)
        var codes: [String] = [], records: [Recovery] = []
        let alphabet = Array("23456789abcdefghjkmnpqrstvwxyz")
        while codes.count < 10 {
            var chars = ""
            // 拒絕取樣避免模數偏差。
            while chars.count < 10 {
                for b in try Self.random(16) where Int(b) < 256 - (256 % alphabet.count) {
                    if chars.count < 10 { chars.append(alphabet[Int(b) % alphabet.count]) }
                }
            }
            let code = String(chars.prefix(5)) + "-" + String(chars.suffix(5))
            if codes.contains(code) { continue }
            let recoverySalt = try Self.random(16)
            codes.append(code)
            records.append(Recovery(salt: recoverySalt, hash: Self.digest(recoverySalt + Data(Self.normalize(code).utf8)), used: false))
        }
        let candidate = State(salt: salt, iterations: iterations, passwordHash: hash, recovery: records, secretHash: Self.digest(secret), unconfirmed: true)
        checkpoint?(.hashed)
        io.lock()
        // 結束了就一步都不再做：每次等完鑰匙圈都再看一次。停在哪一步，下次打開都分得清楚：
        // 鑰匙圈還沒換＝舊的照用；換了而設定檔沒換＝兩邊對不上，要重新設定；都換了＝unconfirmed 還在，要重新設定
        guard !isClosed else { io.unlock(); throw RemoteAuthError.closed }
        lock.lock(); let hadLogins = state != nil; lock.unlock()      // 拿到 io 才看：算密碼的時候別人可能剛設好
        let old = secrets.load()
        guard !isClosed else { io.unlock(); throw RemoteAuthError.closed }
        let wrote = secrets.write(secret)
        checkpoint?(.secretSaved)
        let saved = wrote && write(candidate)
        if isClosed { io.unlock(); throw RemoteAuthError.closed }
        let restored = saved || putBack(old, wrote: wrote, hadLogins: hadLogins)
        // 結果要在放開 io 之前記好：排在後面的登入一拿到 io 就會看
        lock.lock()
        if saved { secretPresent = true; unreadableSecret = false; failure = nil; clients.removeAll(); globalFailures.removeAll(); lastEval = nil }
        // 重設就是要把舊的登入全部作廢：存不進去也一樣，這次執行不認，重開後也不認
        else if hadLogins { failure = SaveFailure(reset: true); if !restored || state?.unconfirmed == true { secretPresent = false } }      // 原本的還沒確認過：重開也不算數
        lock.unlock()
        io.unlock()
        guard saved else {
            if hadLogins { onRevokeFailure?() }
            throw RemoteAuthError.storage
        }
        let base32 = Self.base32(secret)
        return RemoteEnrollment(batch: salt, totpSecretBase32: base32, otpauthURI: "otpauth://totp/codenv:codenv?secret=\(base32)&issuer=codenv&algorithm=SHA1&digits=6&period=30", recoveryCodes: codes)
    }

    /// 重設沒存成：鑰匙圈要是原本的，不然舊密碼配新秘密，永遠登不進去。回 false＝要請人重新設定
    private func putBack(_ old: RemoteSecret, wrote: Bool, hadLogins: Bool) -> Bool {
        switch old {
        case .value(let d):
            lock.lock(); let expected = state?.secretHash; lock.unlock()
            let kept = secrets.read() == d || (secrets.write(d) && secrets.read() == d)
            return kept && Self.digest(d) == expected      // 放回去了，但本來就跟設定檔對不上：一樣登不進去
        case .unreadable: return !wrote      // 新的沒寫進去：原本的沒動過，不能刪；寫進去了：原本的被蓋掉，放不回去
        case .missing: return secrets.delete() && !hadLogins
        }
    }

    func login(password: String, code: String, deviceName: String, userAgent: String, clientKey: String) -> RemoteLoginResult {
        // 一次比對一個：後面的要等前面的算完、失敗次數記好了，才看自己有沒有被限速。同時打進來也不能多猜
        loginGate.lock(); defer { loginGate.unlock() }
        guard loadSecret() else { return .notConfigured }
        let date = now()
        let admitted = { () -> (state: State?, refusal: RemoteLoginResult) in
            lock.lock(); defer { lock.unlock() }
            guard usable, let s = state else { return (nil, .notConfigured) }
            pruneClients(date)
            if let until = clients[clientKey]?.until, until > date { return (nil, .locked(retryAfter: until.timeIntervalSince(date))) }
            globalFailures.removeAll { date.timeIntervalSince($0) >= 900 }
            let gap = Self.evalInterval(failures: globalFailures.count)
            if gap > 0, let last = lastEval, date.timeIntervalSince(last) < gap { return (nil, .locked(retryAfter: gap - date.timeIntervalSince(last))) }
            lastEval = date
            return (s, .invalid)
        }()
        guard let s = admitted.state else { return admitted.refusal }
        // 限速都過了才讀鑰匙圈：被限速的請求（多半是亂打的）不會觸發慢又可能跳視窗的鑰匙圈讀取
        guard let secret = secrets.read(), secret.count == 20 else { return .notConfigured }
        // 即使密碼錯誤也做完整衍生與第二因素比對，不洩漏哪個欄位錯誤。
        let derived = (try? Self.derive(password, salt: s.salt, iterations: s.iterations)) ?? Data()
        let passwordOK = Self.constantTimeEqual(derived, s.passwordHash)
        let step = Int64(floor(date.timeIntervalSince1970 / 30))
        var matchedStep: Int64?
        for offset in -1...1 {
            let candidate = step + Int64(offset)
            let match = Self.constantTimeEqual(Data(Self.totp(secret: secret, step: candidate).utf8), Data(code.utf8))
            if match && candidate > s.maxStep { matchedStep = max(matchedStep ?? candidate, candidate) }
        }
        let normalized = Self.normalize(code)
        var recoveryIndex: Int?
        for i in s.recovery.indices {
            let match = Self.constantTimeEqual(Self.digest(s.recovery[i].salt + Data(normalized.utf8)), s.recovery[i].hash)
            if match && !s.recovery[i].used { recoveryIndex = i }
        }
        let isTOTP = code.utf8.count == 6 && code.utf8.allSatisfy { (48...57).contains($0) }
        let factorOK = isTOTP ? matchedStep != nil : recoveryIndex != nil
        guard passwordOK && factorOK else {
            lock.lock(); defer { lock.unlock() }
            globalFailures.append(date)
            var c = clients[clientKey] ?? Client()
            c.failures.append(date)
            // 認不出來源的共用同一份名額，額度一樣是 15 分鐘 20 次；但不整段鎖住（會連本人一起鎖），改成之後每 45 秒一次。
            // 這樣亂打的人也佔不滿全部的間隔，認得出來源的本人插得進來
            if c.failures.count >= 20 { c.until = date.addingTimeInterval(clientKey == "unknown" ? 45 : 900) }
            clients[clientKey] = c
            if let until = clients[clientKey]?.until, until > date { return .locked(retryAfter: until.timeIntervalSince(date)) }
            return .invalid
        }
        guard let tokenData = try? Self.random(32), let csrfData = try? Self.random(16) else { return .invalid }
        let token = Self.base64url(tokenData), csrf = Self.base64url(csrfData), id = UUID().uuidString
        let saved = commit { cur in
            guard cur.salt == s.salt else { return false }      // 比對的時候剛好重設了密碼
            if isTOTP { cur.maxStep = matchedStep! } else { cur.recovery[recoveryIndex!].used = true }
            cur.failures = 0; cur.lockedUntil = nil
            cur.unconfirmed = nil      // 用新的驗證碼或復原碼登得進來，就是有人看過了
            cur.sessions.removeAll { expired($0, at: date) }
            if cur.sessions.count >= 10 {
                let oldest = cur.sessions.indices.min { cur.sessions[$0].lastSeen < cur.sessions[$1].lastSeen }!
                cur.sessions.remove(at: oldest)
            }
            cur.sessions.append(Session(tokenHash: Self.hex(Self.digest(Data(token.utf8))), deviceID: id, csrf: csrf, createdAt: date, lastSeen: date, deviceName: Self.clean(deviceName, limit: 60), userAgentShort: Self.clean(userAgent, limit: 80)))
            return true
        }
        switch saved {
        case .unchanged: return .invalid
        case .failed: return .storage      // 驗證碼用過沒記下來，不能放行
        case .saved: break
        }
        lock.lock(); globalFailures.removeAll(); lock.unlock()
        return .ok(token: token, csrf: csrf, deviceID: id)
    }

    private func pruneClients(_ date: Date) {
        for key in Array(clients.keys) {
            var c = clients[key]!
            c.failures.removeAll { date.timeIntervalSince($0) >= 900 }
            if let until = c.until, until <= date { c.until = nil }
            if c.failures.isEmpty && c.until == nil { clients.removeValue(forKey: key) } else { clients[key] = c }
        }
    }
    private func expired(_ s: Session, at date: Date) -> Bool {
        date.timeIntervalSince(s.lastSeen) >= 30 * 86400 || date.timeIntervalSince(s.createdAt) >= 90 * 86400
    }
    private func index(_ token: String, in s: State) -> Int? {
        let hash = Data(Self.hex(Self.digest(Data(token.utf8))).utf8)
        var result: Int?
        for i in s.sessions.indices {
            if Self.constantTimeEqual(hash, Data(s.sessions[i].tokenHash.utf8)) { result = i }
        }
        return result
    }
    func validate(token: String) -> RemoteSession? {
        guard loadSecret() else { return nil }
        lock.lock(); defer { lock.unlock() }
        guard usable, let i = state.flatMap({ index(token, in: $0) }) else { return nil }
        let date = now()
        guard var session = state?.sessions[i], !expired(session, at: date) else { return nil }
        session.lastSeen = max(session.lastSeen, date)
        state?.sessions[i] = session
        if lastWrite == nil || date.timeIntervalSince(lastWrite!) >= 60 {
            lastWrite = date
            writer.async { [weak self] in self?.persistLastSeen() }
        }
        return RemoteSession(deviceID: session.deviceID, csrf: session.csrf)
    }
    /// 只看還有沒有效：不更新時間、不寫檔、不讀鑰匙圈。推播從主執行緒來，用這個
    func isValid(token: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard usable, let s = state, let i = index(token, in: s) else { return false }
        return !expired(s.sessions[i], at: now())
    }
    /// 以下三個回 false＝撤銷沒有存好（這次執行已經全部不認，見 onRevokeFailure）
    func logout(token: String) -> Bool {
        revocation { s in
            guard let i = index(token, in: s) else { return false }
            s.sessions.remove(at: i); return true
        }
    }
    func devices(currentToken: String?) -> [RemoteDevice] {
        lock.lock(); defer { lock.unlock() }
        guard opened, !protectedFile, !storageFailed, let s = state else { return [] }      // 只是列出來，不必讀鑰匙圈
        let current = currentToken.flatMap { index($0, in: s) }.map { s.sessions[$0].deviceID }
        let date = now()
        return s.sessions.filter { !expired($0, at: date) }.sorted { $0.lastSeen > $1.lastSeen }.map {
            RemoteDevice(deviceID: $0.deviceID, name: $0.deviceName, userAgentShort: $0.userAgentShort, createdAt: $0.createdAt, lastSeen: $0.lastSeen, isCurrent: $0.deviceID == current)
        }
    }
    func revoke(deviceID: String) -> Bool {
        revocation { s in
            guard s.sessions.contains(where: { $0.deviceID == deviceID }) else { return false }
            s.sessions.removeAll { $0.deviceID == deviceID }; return true
        }
    }
    func revokeOthers(exceptToken: String) -> Bool {
        revocation { s in
            guard let i = index(exceptToken, in: s), !expired(s.sessions[i], at: now()) else { return false }
            s.sessions = [s.sessions[i]]; return true
        }
    }
    /// sources＝輸錯太多次、被單獨停 15 分鐘的來源數
    var lockStatus: (locked: Bool, until: Date?, failures: Int, sources: Int) {
        lock.lock(); defer { lock.unlock() }
        let date = now()
        let recent = globalFailures.filter { date.timeIntervalSince($0) < 900 }.count
        let gap = Self.evalInterval(failures: recent)
        let until = lastEval.map { $0.addingTimeInterval(gap) }.flatMap { gap > 0 && $0 > date ? $0 : nil }
        let sources = clients.filter { $0.key != "unknown" && ($0.value.until ?? .distantPast) > date }.count
        return (recent >= 5 || sources > 0, until, recent, sources)
    }
    /// 只能從電腦按。連單一來源的一起放：本人就是在那個來源輸錯的
    func unlock() {
        lock.lock(); defer { lock.unlock() }
        globalFailures.removeAll(); lastEval = nil; clients.removeAll()
    }
    var recoveryCodesRemaining: Int {
        lock.lock(); defer { lock.unlock() }; return state?.recovery.filter { !$0.used }.count ?? 0
    }
    static func constantTimeEqual(_ a: Data, _ b: Data) -> Bool {
        let x = [UInt8](a), y = [UInt8](b)
        var difference = UInt64(x.count ^ y.count)
        for i in 0..<max(x.count, y.count) {
            difference |= UInt64((i < x.count ? x[i] : 0) ^ (i < y.count ? y[i] : 0))
        }
        return difference == 0
    }
    private static func random(_ count: Int) throws -> Data {
        var d = Data(count: count)
        let status = d.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, count, $0.baseAddress!) }
        guard status == errSecSuccess else { throw RemoteAuthError.random }; return d
    }
    static func derive(_ password: String, salt: Data, iterations: Int) throws -> Data {
        guard (1...10_000_000).contains(iterations) else { throw RemoteAuthError.invalidState }
        let bytes = Array(password.utf8)
        var result = Data(count: 32)
        let status = result.withUnsafeMutableBytes { out in
            salt.withUnsafeBytes { saltBytes in
                bytes.withUnsafeBytes { passwordBytes in
                    CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2), passwordBytes.baseAddress?.assumingMemoryBound(to: Int8.self), bytes.count, saltBytes.baseAddress!.assumingMemoryBound(to: UInt8.self), salt.count, CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256), UInt32(iterations), out.baseAddress!.assumingMemoryBound(to: UInt8.self), 32)
                }
            }
        }
        guard status == kCCSuccess else { throw RemoteAuthError.invalidState }; return result
    }
    private static func digest(_ data: Data) -> Data { Data(SHA256.hash(data: data)) }
    private static func hex(_ data: Data) -> String { data.map { String(format: "%02x", $0) }.joined() }
    private static func base64url(_ data: Data) -> String { data.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "") }
    private static func normalize(_ code: String) -> String { String(code.lowercased().filter { $0 != "-" && !$0.isWhitespace }) }
    private static func clean(_ value: String, limit: Int) -> String {
        String(String(value.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }).prefix(limit))
    }
    static func base32(_ data: Data) -> String {
        let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ234567")
        var buffer: UInt32 = 0, bits = 0, result = ""
        for b in data {
            buffer = (buffer << 8) | UInt32(b); bits += 8
            while bits >= 5 { bits -= 5; result.append(alphabet[Int((buffer >> bits) & 31)]) }
        }
        if bits > 0 { result.append(alphabet[Int((buffer << (5 - bits)) & 31)]) }
        return result
    }
    static func totp(secret: Data, step: Int64) -> String {
        guard step >= 0 else { return "" }
        var counter = UInt64(step).bigEndian
        let message = withUnsafeBytes(of: &counter) { Data($0) }
        let hash = Array(HMAC<Insecure.SHA1>.authenticationCode(for: message, using: SymmetricKey(data: secret)))
        let offset = Int(hash[19] & 15)
        let value = (UInt32(hash[offset] & 127) << 24) | (UInt32(hash[offset + 1]) << 16) | (UInt32(hash[offset + 2]) << 8) | UInt32(hash[offset + 3])
        return String(format: "%06u", value % 1_000_000)
    }
}
