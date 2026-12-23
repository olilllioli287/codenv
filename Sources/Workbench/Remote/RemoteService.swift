import AppKit

// 手機版的總管：開關、設定、把 HTTP 伺服器／登入／API／本體接口接起來。
// 預設關；沒設好密碼＋TOTP 不准開；只聽 127.0.0.1（對外靠使用者另外接 Tunnel／Tailscale，網址只是設定值）。

final class RemoteService: ObservableObject {
    static let shared = RemoteService()

    /// 這份 App 有沒有手機版：公版沒有；沒帶網頁檔（Resources/remote）的也沒有，不然會開了埠卻沒有畫面。
    /// 設定頁、偏好檔、啟動參數都過這一關，沒有就不碰鑰匙圈、不寫檔、不開埠。測試會改它
    /// 版本看 App 自己的 Info.plist，不看 Edition.isPublic：那個會被測試用的 --edition-plist 蓋掉
    static var available = isAvailable(isPublic: Bundle.main.object(forInfoDictionaryKey: "CodenvEdition") as? String == "public", web: staticDirectory())
    static func isAvailable(isPublic: Bool, web: URL?) -> Bool { !isPublic && web != nil }

    /// 開 App 時呼叫：關著（預設）就直接回去，不建服務、不碰鑰匙圈、不開埠
    static func attachIfEnabled(_ c: MainWindowController?) {
        mainController = c
        guard Prefs.shared.remoteEnabled, available else { return }
        _ = shared.start()
    }
    /// codenv 正常結束時呼叫。手機版開著才留下「登入可以沿用」的憑條；關著的話下次打開要重新登入
    static func quit() {
        guard Prefs.shared.remoteEnabled, available else { return }
        shared.stop(); shared.auth.close()
    }
    private static weak var mainController: MainWindowController?
    /// 測試換成自己的
    var workbench: () -> (store: Store, workspace: Workspace)? = { mainController.map { ($0.store, $0.workspace) } }

    /// 測試實例（一定要有 --state-dir）：--remote-enable 開、--remote-port 埠、--remote-origin 對外網址、--remote-allow-bypass、
    /// --remote-test-setup <密碼> <檔案>：設好帳號，把驗證碼秘密與復原碼寫進檔案。正式版只能從設定頁開
    static func applyTestArguments(_ args: [String]) {
        guard args.contains("--state-dir"), args.contains("--remote-enable"), available else { return }
        func value(_ flag: String, _ n: Int = 1) -> String? { args.firstIndex(of: flag).flatMap { $0 + n < args.count ? args[$0 + n] : nil } }
        if let p = value("--remote-port").flatMap(Int.init) { Prefs.shared.remotePort = p }
        if let o = value("--remote-origin") { Prefs.shared.remotePublicOrigin = o }
        if let password = value("--remote-test-setup"), let file = value("--remote-test-setup", 2) {
            RemoteAuth.pbkdf2Iterations = 20_000
            if let e = try? shared.auth.configure(password: password) {
                try? "secret=\(e.totpSecretBase32)\nrecovery=\(e.recoveryCodes.joined(separator: ","))\n".write(toFile: file, atomically: true, encoding: .utf8)
                _ = shared.auth.confirmEnrollment(e)
            }
        }
        Prefs.shared.remoteAllowBypass = args.contains("--remote-allow-bypass")
        Prefs.shared.remoteEnabled = true
    }

    @Published private(set) var running = false
    @Published private(set) var lastError: String?
    /// 開著，但手機不能傳圖片的原因
    @Published private(set) var uploadProblem: String?
    /// 正在等鑰匙圈或寫檔：設定頁的按鈕先停用
    @Published private(set) var busy = false
    private var jobs = 0 { didSet { busy = jobs > 0 } }
    private let worker = DispatchQueue(label: "remote-settings", qos: .userInitiated)
    /// 鑰匙圈可能很慢、可能跳授權視窗。會碰它的、或要等別人用完它的，一律在這裡依序做，不能讓主執行緒等
    private func inBackground<T>(_ job: @escaping () -> T, then done: @escaping (T) -> Void) {
        jobs += 1
        worker.async { let result = job(); DispatchQueue.main.async { self.jobs -= 1; done(result) } }
    }
    private(set) var server: RemoteHTTPServer?
    private var api: RemoteAPI?
    private var backend: RemoteBackendImpl?
    private static var isTest: Bool { CommandLine.arguments.contains("--state-dir") }

    static let directory: URL = {
        let a = CommandLine.arguments
        if let i = a.firstIndex(of: "--state-dir"), i + 1 < a.count { return URL(fileURLWithPath: a[i + 1]).appendingPathComponent("remote") }
        return Edition.support("remote")
    }()

    lazy var auth: RemoteAuth = {
        let secrets: RemoteSecretStore = Self.isTest
            ? FileSecretStore(url: Self.directory.appendingPathComponent("totp.secret"))
            : KeychainSecretStore(service: Edition.bundleID + ".remote", account: "totp")
        // 沿用登入的一次性金鑰一定放在 remote/ 以外：整個資料夾從備份還原時不能跟著回來
        let keepKey: RemoteSecretStore = Self.isTest
            ? FileSecretStore(url: Self.directory.deletingLastPathComponent().appendingPathComponent("remote-keep.key"))
            : KeychainSecretStore(service: Edition.bundleID + ".remote", account: "keep-logins")
        let auth = RemoteAuth(directory: Self.directory, secrets: secrets, keepKey: keepKey)
        watch(auth)
        return auth
    }()
    func watch(_ auth: RemoteAuth) {
        auth.onRevokeFailure = { [weak self, weak auth] in
            guard let failure = auth?.saveFailure else { return }
            // 讓說明原因的回覆先送出去。這段時間舊的登入在記憶體裡已經全部不認
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { self?.closeAfterFailedSave(failure) }
        }
    }

    var port: Int { Prefs.shared.remotePort }

    /// 網址／Host 清單：本機兩個＋設定頁填的公開網址
    private func config() -> RemoteAPIConfig {
        let p = port
        var hosts: Set<String> = ["127.0.0.1:\(p)", "localhost:\(p)"]
        var origins: Set<String> = ["http://127.0.0.1:\(p)", "http://localhost:\(p)"]
        var publicHost: String?
        if case .success(let origin?) = Self.publicOrigin(Prefs.shared.remotePublicOrigin, allowHTTP: Self.isTest) {
            origins.insert(origin)
            publicHost = String(origin.drop { $0 != "/" }.dropFirst(2))
            hosts.insert(publicHost!)
        }
        let insecure = Self.isTest && CommandLine.arguments.contains("--remote-insecure-cookie")
        return RemoteAPIConfig(allowedHosts: hosts, allowedOrigins: origins, secureCookie: !insecure, publicHost: publicHost)
    }

    struct OriginProblem: Error, Equatable { let message: String }
    /// 對外網址 → 瀏覽器會送的來源寫法（https://主機，非標準埠才帶埠）。空的＝只收本機；寫錯回原因。測試實例才收 http
    static func publicOrigin(_ text: String, allowHTTP: Bool = false) -> Result<String?, OriginProblem> {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.isEmpty { return .success(nil) }
        guard let c = URLComponents(string: t), let scheme = c.scheme?.lowercased(), scheme == "https" || (allowHTTP && scheme == "http"),
              let host = c.host?.lowercased(), !host.isEmpty, host.utf8.allSatisfy({ (97...122).contains($0) || (48...57).contains($0) || $0 == 45 || $0 == 46 }),
              c.user == nil, c.password == nil, c.query == nil, c.fragment == nil, c.path.isEmpty || c.path == "/" else {
            return .failure(OriginProblem(message: L("對外網址要寫成 https://主機名，後面不要接別的。沒有更新。")))
        }
        let port = c.port.flatMap { $0 == (scheme == "https" ? 443 : 80) ? nil : ":\($0)" } ?? ""
        return .success("\(scheme)://\(host)\(port)")
    }

    private static func staticDirectory() -> URL? {
        // swift test、直接跑 .build 裡的執行檔才會用到
        let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Resources/remote")
        return webDirectory(app: Bundle.main.bundleURL, resources: Bundle.main.resourceURL, source: source)
    }
    /// 網頁檔在哪。打包好的 .app 只認自己包裡的：編譯時的原始碼路徑可能在 /tmp，別的程式放得進檔案
    static func webDirectory(app: URL, resources: URL?, source: URL) -> URL? {
        let candidates = [resources?.appendingPathComponent("remote"), app.pathExtension.lowercased() == "app" ? nil : source]
        return candidates.compactMap { $0 }.first { FileManager.default.fileExists(atPath: $0.appendingPathComponent("index.html").path) }
    }

    // MARK: 設定頁的動作（在主執行緒呼叫，都馬上返回）

    /// 開關顯示的樣子＝真的有沒有在跑（檢查中也算，另外看 busy）。偏好是「開 codenv 時要不要自動開」，開不起來時會跟這個不同
    var isOn: Bool { running }
    /// 開關。偏好等背景檢查過了才存成開啟：檢查不過就停在關著
    func setEnabled(_ on: Bool) -> String? {
        guard Self.available else { return fail(Self.missing) }
        if on { return start(enabling: true) }
        stop(); Prefs.shared.remoteEnabled = false; lastError = nil
        return nil
    }
    func changePort(_ p: Int) -> String? {
        guard Self.available else { return fail(Self.missing) }
        Prefs.shared.remotePort = p
        guard running || Prefs.shared.remoteEnabled else { return nil }      // 上次的埠開不起來：換了就重新啟動
        stop(); return start(enabling: true)
    }
    func enroll(password: String, _ done: @escaping (Result<RemoteEnrollment, Error>) -> Void) {
        guard Self.available else { return done(.failure(NSError(domain: "RemoteService", code: 1, userInfo: [NSLocalizedDescriptionKey: fail(Self.missing)]))) }
        stop()
        inBackground({ [auth] in Result { try auth.configure(password: password) } }) { result in
            if case .success = result, Prefs.shared.remoteEnabled { _ = self.start() }      // 開不起來的原因在 lastError
            done(result)
        }
    }
    /// 使用者抄好驗證碼和復原碼了。done(false)＝沒有存好，可以再按一次
    func confirmEnrollment(_ e: RemoteEnrollment, _ done: @escaping (Bool) -> Void) {
        guard Self.available else { return done(false) }
        inBackground({ [auth] in auth.confirmEnrollment(e) }, then: done)
    }
    /// 問鑰匙圈驗證碼的秘密在不在、對不對；結果看 needsReset、secretUnreadable
    func checkAccount(_ done: @escaping () -> Void) {
        guard Self.available else { return }
        guard auth.hasAccount else { return done() }
        inBackground({ [auth] in _ = auth.isConfigured }, then: done)
    }
    /// done(false)＝沒有存好
    func kick(deviceID: String, _ done: @escaping (Bool) -> Void) {
        guard Self.available else { return done(false) }
        inBackground({ [auth] in auth.revoke(deviceID: deviceID) }, then: done)
    }

    /// 開伺服器。回 nil＝開始聽了，字串＝馬上就知道的失敗原因。鑰匙圈的檢查在背景，失敗會自己收掉、原因在 lastError
    @discardableResult
    func start(enabling: Bool = false) -> String? {
        guard !running else { return nil }
        guard Self.available else { return fail(Self.missing) }
        guard auth.hasAccount else { return fail(noAccount) }
        guard let bench = workbench() else { return fail(L("主視窗還沒準備好。")) }
        guard port > 0, port < 65536 else { return fail(L("埠號不合法。")) }
        let backend = RemoteBackendImpl(store: bench.store, workspace: bench.workspace)
        let api = RemoteAPI(auth: auth, backend: backend, config: { [weak self] in self?.config() ?? RemoteAPIConfig(allowedHosts: [], allowedOrigins: [], secureCookie: true) },
                            staticDir: Self.staticDirectory(), uploadDir: Self.directory.appendingPathComponent("uploads"))
        let server = RemoteHTTPServer(port: UInt16(port))
        Self.connect(server, api)
        do { try server.start() } catch { return fail(L("開不起來（埠 \(port) 可能被占用）。")) }
        self.server = server; self.api = api; self.backend = backend
        running = true; lastError = nil; uploadProblem = api.uploadProblem
        if let uploadProblem { EventLog.log(L("手機版"), uploadProblem) }
        // 檢查完之前 API 一律回 503，一個登入都不認。檔案不對勁、金鑰刪不掉、秘密不見了就收掉
        enum Check { case ok, files, key, secret }
        inBackground({ [auth] () -> Check in !auth.secure() ? .files : !auth.open() ? .key : !auth.isConfigured ? .secret : .ok }) { [weak self] check in
            guard let self, self.server === server else { return }
            let why: String
            switch check {
            case .ok: if enabling { Prefs.shared.remoteEnabled = true }; return
            case .files: why = L("手機版的資料夾或設定檔不對勁（可能是捷徑、不屬於你或改不了權限），沒有開啟。請檢查：\(Self.directory.path)")
            case .key: why = L("鑰匙圈裡上次的登入紀錄刪不掉，為了不讓舊的登入復活，沒有開啟手機版。請確認鑰匙圈沒有鎖住，再打開一次。")
            case .secret: why = self.noAccount
            }
            self.stop(); _ = self.fail(why)
        }
        EventLog.log(L("手機版"), L("已開啟（只聽 127.0.0.1:\(port)）"))
        return nil
    }

    /// 伺服器和 API 的接線；測試也走這裡
    static func connect(_ server: RemoteHTTPServer, _ api: RemoteAPI) {
        server.preflight = api.preflight
        server.preflightRejection = api.rejectPreflight
        server.streamingUploads = ["POST /api/upload": 25 * 1024 * 1024]
        server.maxBody = 65_536
        server.handler = { [weak api] req, res in
            if let api { api.handle(req, res) } else { res.send(status: 503) }
        }
    }

    func stop() {
        api?.shutdown()
        server?.stop()
        backend?.shutdown()
        server = nil; api = nil; backend = nil
        if running { EventLog.log(L("手機版"), L("已關閉")) }
        running = false; uploadProblem = nil
    }

    /// 撤銷或重設存不進去：關掉連線，而且下次開 codenv 不會自己再打開，要使用者在這台電腦上按。
    /// 等的時候已經重設成功、或又有另一次失敗，就不是這次的事了
    private func closeAfterFailedSave(_ failure: RemoteAuth.SaveFailure) {
        guard auth.saveFailure == failure else { return }
        stop()
        Prefs.shared.remoteEnabled = false
        let why = noAccount
        EventLog.log(L("手機版"), why)
        _ = fail(why)
    }

    private var noAccount: String {
        if auth.needsReset { return L("驗證碼的設定不完整，現在怎麼輸入都登不進去。要重新設定密碼和驗證碼。") }
        return accountPaused ?? (auth.secretUnreadable ? Self.unreadable : L("還沒設定密碼和驗證碼，不能開啟手機版。"))
    }
    /// 帳號設過、東西也還在，只是這次執行不能用：重開 codenv 就會恢復，不能叫人重設。nil＝不是這種情況
    var accountPaused: String? {
        if auth.needsReset { return nil }
        if auth.fileUnreadable { return L("讀不到手機版的設定檔（權限不對，或磁碟有問題）。原本的密碼和驗證碼沒有被動過，不用重設。修好之後重開 codenv 就會恢復。檔案在：\(Self.directory.path)") }
        guard let failure = auth.saveFailure else { return nil }
        return failure.reset
            ? L("重設沒有存好（鑰匙圈鎖住、磁碟滿了或沒有權限）。手機版已經關掉，所有手機都登出了；原本的密碼和驗證碼還在。處理好之後重開 codenv，再打開手機版，就能用原本的登入，或再重設一次。")
            : L("撤銷沒有存好（磁碟滿了或沒有權限），手機版已經關掉，所有手機都登出了。釋出空間或修好權限後，重開 codenv 再打開手機版，手機要重新登入。")
    }
    private static var missing: String { L("這個版本沒有手機版。") }
    static var unreadable: String { L("讀不到鑰匙圈裡的驗證碼設定。請確認鑰匙圈沒有鎖住、允許 codenv 讀取，再打開一次；還是不行就要重新設定密碼和驗證碼。") }
    private func fail(_ s: String) -> String { lastError = s; return s }
}
