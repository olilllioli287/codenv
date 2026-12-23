import Foundation
import Darwin
import CryptoKit

/// 手機版跟本體的接口。這裡不出現 Mac 專屬的東西（協定見 docs/remote-api.md），別的主機實作同一套就能用同一個網頁。
/// 回傳 String? 的：nil＝成功，字串＝沒做的原因，原樣顯示給使用者
protocol RemoteBackend: AnyObject {
    func overview(_ done: @escaping ([String: Any]) -> Void)
    func options(_ done: @escaping ([String: Any]) -> Void)
    func inbox(_ done: @escaping ([[String: Any]]) -> Void)
    func answerInbox(_ answer: RemoteInboxAnswer, _ done: @escaping (String?) -> Void)
    func messages(conversation: UUID, window: RemoteWindow, limit: Int, _ done: @escaping ([String: Any]?) -> Void)
    func file(conversation: UUID, id: String, page: Int, _ done: @escaping (RemoteFiles.Loaded?) -> Void)
    func send(conversation: UUID, messageID: UUID, text: String, attachments: [Data], _ done: @escaping (String?) -> Void)
    func stop(conversation: UUID, _ done: @escaping (String?) -> Void)
    func answerPermission(conversation: UUID, requestID: String, allow: Bool, _ done: @escaping (String?) -> Void)
    func newConversation(_ request: RemoteNewConversation, _ done: @escaping (Result<UUID, RemoteBackendError>) -> Void)
    /// conversation：正在看哪一段（只有這段會收到內容更新）；nil＝只看清單
    func subscribe(conversation: UUID?, _ sink: @escaping ([String: Any]) -> Void) -> UUID
    func unsubscribe(_ token: UUID)
}
struct RemoteBackendError: Error { let message: String }
enum RemoteWindow: Equatable { case latest, before(String), after(String) }
struct RemoteNewConversation: Equatable { let commander: UUID; let area: UUID?; let engine: String; let model: String?; let name: String }
struct RemoteInboxAnswer: Equatable {
    enum Action: String { case approve, reject, reply }
    let id: String; let rev: String; let action: Action; let text: String
}
struct RemoteAPIConfig {
    var allowedHosts: Set<String>
    var allowedOrigins: Set<String>
    var secureCookie: Bool = true
    /// 設定頁填的對外網址的主機（非標準埠才帶埠）；只有問這個主機的請求才看代理寫的來源位址
    var publicHost: String?
}

/// 有 https（Secure）時用 __Host- 前綴：瀏覽器會強制它只能由這個網域用 Secure＋Path=/ 設定，子網域或明文頁面蓋不掉。本機測試的明文 http 才用原名
func remoteCookieName(secure: Bool) -> String { secure ? "__Host-cdv_session" : "cdv_session" }

final class RemoteAPI {
    private struct Upload { let device: String; let name: String; let size: Int; let created: Date; var busy = false }
    private struct Events { let device: String; let token: String; let stream: SSEStream; var subscription: UUID? }
    private let auth: RemoteAuth
    private let backend: RemoteBackend
    private let config: () -> RemoteAPIConfig
    private let staticDir: URL?
    private let folder: RemoteUploads
    /// 不能收圖片的原因（資料夾不對勁）；nil＝可以
    var uploadProblem: String? { folder.problem }
    private let lock = NSLock()
    private let uploadLock = NSLock()
    private var uploads: [String: Upload] = [:]
    private var events: [UUID: Events] = [:]
    private var openingEvents: [UUID: String] = [:]
    private var stopped = false
    /// 手機每次送出都帶自己產生的編號：網路斷在回覆途中時手機會用同一個編號再問一次，這裡認得就不重做
    /// unsure＝上次執行時收下了、但沒等到結果 codenv 就關了：不知道做了沒，不能重做
    private enum Attempt { case running([HTTPResponder], Date); case done([String: Any], Date); case unsure(Date) }
    private var attempts: [String: Attempt] = [:]
    /// 編號存一份（remote/sent.json：編號、時間、做完沒、新聊天室的 id，沒有訊息內容），codenv 重開後手機再試也認得。
    /// 先存好才交給引擎；存不進去就不送，不然重開後會再做一次
    private struct Sent: Codable { let key: String; let at: Date; let done: Bool; let id: String? }
    private static let keepDone: TimeInterval = 86400, maxDone = 500
    private let sentFile: URL
    private let sentQueue = DispatchQueue(label: "remote-sent", qos: .userInitiated)
    private var timer: DispatchSourceTimer?
    /// 登入要讀鑰匙圈、算密碼，不能佔著收請求的那條 queue
    private let loginQueue = DispatchQueue(label: "remote-login", qos: .userInitiated)
    private let locale: Data

    init(auth: RemoteAuth, backend: RemoteBackend, config: @escaping () -> RemoteAPIConfig, staticDir: URL?, uploadDir: URL) {
        self.auth = auth; self.backend = backend; self.config = config; self.staticDir = staticDir; folder = RemoteUploads(uploadDir)
        sentFile = uploadDir.deletingLastPathComponent().appendingPathComponent("sent.json")
        locale = RemoteLocale.script(staticDir: staticDir)
        do {
            for d in try JSONDecoder().decode([Sent].self, from: Data(contentsOf: sentFile)) where Date().timeIntervalSince(d.at) < Self.keepDone {
                var body: [String: Any] = ["ok": true]
                if let id = d.id { body["id"] = id }
                attempts[d.key] = d.done ? .done(body, d.at) : .unsure(d.at)
            }
        } catch CocoaError.fileReadNoSuchFile {      // 第一次用
        } catch {
            // 認不得以前的編號，只影響「重開前沒收到回覆、重開後又重試」的那幾則；擋下全部送出沒有比較好，記一筆就好
            EventLog.log("手機版", "送出紀錄讀不懂，重開前的編號認不得了")
        }
        // 可能是主執行緒按的，切連線不要讓它等
        auth.onRevoke = { [weak self] in DispatchQueue.global(qos: .userInitiated).async { self?.closeInvalidEvents() } }
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "remote-api-maintenance"))
        timer.schedule(deadline: .now() + 30, repeating: 30)
        timer.setEventHandler { [weak self] in self?.maintain() }
        self.timer = timer; timer.resume()
    }
    deinit { shutdown() }
    private func state<T>(_ body: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return body() }
    func shutdown() {
        timer?.cancel()
        let snapshot = state { () -> ([Events], [Upload]) in
            stopped = true; openingEvents.removeAll()
            let result = (Array(events.values), Array(uploads.values)); events.removeAll(); uploads.removeAll(); return result
        }
        for e in snapshot.0 { if let token = e.subscription { backend.unsubscribe(token) }; e.stream.close() }
        for u in snapshot.1 { folder.remove(u.name) }
    }
    private func maintain() {
        let snapshot = state { Array(events.values) }
        for e in snapshot where !auth.isValid(token: e.token) { closeEvents { $0.token == e.token } }
        let old = state { () -> [Upload] in
            let ids = uploads.filter { !$0.value.busy && Date().timeIntervalSince($0.value.created) >= 600 }.map(\.key)
            return ids.compactMap { uploads.removeValue(forKey: $0) }
        }
        for u in old { folder.remove(u.name) }
        state {
            attempts = attempts.filter {
                switch $0.value {
                case .running: return true
                case .done(_, let at), .unsure(let at): return Date().timeIntervalSince(at) < Self.keepDone
                }
            }
        }
    }
    private func closeEvents(_ predicate: (Events) -> Bool) {
        let removed = state { () -> [Events] in
            let ids = events.filter { predicate($0.value) }.map(\.key)
            return ids.compactMap { events.removeValue(forKey: $0) }
        }
        // 不持鎖呼叫 HTTP，避免跨 queue 的關閉回呼死鎖。
        for e in removed { if let token = e.subscription { backend.unsubscribe(token) }; e.stream.close() }
    }
    private func json(_ res: HTTPResponder, _ status: Int, _ object: [String: Any], headers: [String: String] = [:]) {
        guard let data = try? JSONSerialization.data(withJSONObject: object) else { res.sendJSON(status: 500, ["error": L("資料暫時無法使用")]); return }
        res.send(status: status, headers: headers.merging(["Content-Type": "application/json; charset=utf-8", "Cache-Control": "no-store"]) { _, b in b }, body: data)
    }
    private func error(_ res: HTTPResponder, _ status: Int, _ message: String = L("請求不正確")) { json(res, status, ["error": message]) }
    private func object(_ req: HTTPRequest) -> [String: Any]? {
        guard req.bodyFile == nil, req.body.count <= 65_536 else { return nil }
        return (try? JSONSerialization.jsonObject(with: req.body)) as? [String: Any]
    }
    private func cookie(_ req: HTTPRequest, name: String) -> String? {
        let values = (req.headers["cookie"] ?? "").split(separator: ";").compactMap { part -> String? in
            let pair = part.trimmingCharacters(in: .whitespaces).split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            return pair.count == 2 && pair[0] == name ? String(pair[1]) : nil
        }
        return values.count == 1 && !values[0].isEmpty ? values[0] : nil
    }
    /// 這次登入是哪個裝置來的，只用來分開計算輸錯次數，不當成身分。對外的連線都是這台 Mac 上的代理轉進來的，來源位址只能看代理寫的標頭：
    /// 連線要來自本機，而且問的是設定頁填的那個網址，才看「那個網址該用的代理」寫的那一個標頭；其他都算認不出來（共用比較嚴的名額）。
    /// - ts.net：tailscale serve 會把 X-Forwarded-For 整個換成來源裝置的位址，客戶端自己帶的留不下來。不在 Tailscale 位址範圍的（例如誤開 Funnel）不算
    /// - 其他（Cloudflare Tunnel）：CF-Connecting-IP 由 Cloudflare 寫，它同時會把同一個位址接在 X-Forwarded-For 最後；對不上就是別的代理轉來的
    static func clientKey(_ req: HTTPRequest, publicHost: String?) -> String {
        guard req.remoteIsLoopback, let publicHost, req.headers["host"]?.lowercased() == publicHost else { return "unknown" }
        let forwarded = req.headers["x-forwarded-for"]
        if publicHost.split(separator: ":")[0].hasSuffix(".ts.net") {
            guard let forwarded, let ip = address(forwarded), isTailscale(ip) else { return "unknown" }
            return forwarded
        }
        guard let ip = req.headers["cf-connecting-ip"], address(ip) != nil else { return "unknown" }
        if let forwarded, forwarded.split(separator: ",").last.map({ $0.trimmingCharacters(in: .whitespaces) }) != ip { return "unknown" }
        return ip
    }
    /// 剛好一個 IP 才算；多個、主機名、帶介面名的都不算
    private static func address(_ text: String) -> [UInt8]? {
        guard !text.isEmpty, text.utf8.allSatisfy({ $0 > 32 && $0 < 127 }), !text.contains("%") else { return nil }
        var v4 = in_addr(); var v6 = in6_addr()
        if inet_pton(AF_INET, text, &v4) == 1 { return withUnsafeBytes(of: v4) { Array($0) } }
        return inet_pton(AF_INET6, text, &v6) == 1 ? withUnsafeBytes(of: v6) { Array($0) } : nil
    }
    /// Tailscale 給裝置的位址：100.64.0.0/10、fd7a:115c:a1e0::/48
    private static func isTailscale(_ ip: [UInt8]) -> Bool {
        ip.count == 4 ? ip[0] == 100 && ip[1] & 0xC0 == 64 : ip.starts(with: [0xFD, 0x7A, 0x11, 0x5C, 0xA1, 0xE0])
    }
    private func originOK(_ req: HTTPRequest, _ cfg: RemoteAPIConfig, required: Bool) -> Bool {
        if let origin = req.headers["origin"] { return cfg.allowedOrigins.contains(origin) }
        return !required || req.headers["sec-fetch-site"] == "same-origin"
    }
    private struct Admission {
        var status: Int?
        var token: String?
        var session: RemoteSession?
    }
    private func admission(_ req: HTTPRequest, _ cfg: RemoteAPIConfig) -> Admission {
        guard let host = req.headers["host"], cfg.allowedHosts.contains(host.lowercased()) else { return Admission(status: 403) }
        guard !state({ stopped }) else { return Admission(status: 503) }
        let modifies = req.method == "POST" || req.method == "DELETE"
        if (modifies || req.path == "/api/events") && !originOK(req, cfg, required: modifies) { return Admission(status: 403) }
        guard req.path.hasPrefix("/api/") else { return Admission() }
        guard auth.isReady else { return Admission(status: 503) }      // 剛開 App，還在問鑰匙圈：不能回 401，手機會以為被登出
        if req.path == "/api/login" { return Admission() }
        guard let token = cookie(req, name: remoteCookieName(secure: cfg.secureCookie)), let session = auth.validate(token: token) else { return Admission(status: 401) }
        if modifies && !RemoteAuth.constantTimeEqual(Data((req.headers["x-csrf-token"] ?? "").utf8), Data(session.csrf.utf8)) { return Admission(status: 403) }
        return Admission(token: token, session: session)
    }
    func preflight(_ method: String, _ path: String, _ headers: [String: String], _ remoteIsLoopback: Bool) -> Int? {
        admission(HTTPRequest(method: method, path: path, query: [:], headers: headers, body: Data(), bodyFile: nil, remoteIsLoopback: remoteIsLoopback), config()).status
    }
    func rejectPreflight(_ status: Int, _ res: HTTPResponder) {
        if status == 401 {
            let cfg = config()
            closeInvalidEvents()
            json(res, 401, ["error": L("請先登入")], headers: ["Set-Cookie": "\(remoteCookieName(secure: cfg.secureCookie))=; Max-Age=0; Path=/" + (cfg.secureCookie ? "; Secure" : "")])
        } else {
            res.send(status: status, headers: ["Content-Type": "text/plain; charset=utf-8", "Cache-Control": "no-store"], body: Data(L("請求遭拒絕").utf8))
        }
    }
    func handle(_ req: HTTPRequest, _ res: HTTPResponder) {
        let cfg = config()
        let cname = remoteCookieName(secure: cfg.secureCookie)
        if req.method == "OPTIONS" { error(res, 405); return }
        // 收完內文後再驗一次，讓傳輸期間的撤銷立即生效。
        let admitted = admission(req, cfg)
        if let status = admitted.status { rejectPreflight(status, res); return }
        let modifies = req.method == "POST" || req.method == "DELETE"
        let shells: [String: (String, String)] = ["/": ("index.html", "text/html; charset=utf-8"), "/app.js": ("app.js", "text/javascript; charset=utf-8"), "/boot.js": ("boot.js", "text/javascript; charset=utf-8"), "/md.js": ("md.js", "text/javascript; charset=utf-8"), "/style.css": ("style.css", "text/css; charset=utf-8"), "/sw.js": ("sw.js", "text/javascript; charset=utf-8"), "/manifest.webmanifest": ("manifest.webmanifest", "application/manifest+json"), "/icon-192.png": ("icon-192.png", "image/png"), "/icon-512.png": ("icon-512.png", "image/png"), "/apple-touch-icon.png": ("apple-touch-icon.png", "image/png")]
        if let (file, type) = shells[req.path] {
            guard req.method == "GET" else { error(res, 405); return }
            guard let dir = staticDir else { error(res, 404); return }
            let url = dir.appendingPathComponent(file)
            // 白名單也不可透過符號連結離開靜態目錄。
            guard url.resolvingSymlinksInPath().deletingLastPathComponent() == dir.resolvingSymlinksInPath(), let data = try? Data(contentsOf: url) else { error(res, 404); return }
            var headers = ["Content-Type": type]
            headers["Cache-Control"] = "no-cache"
            if file == "sw.js" { headers["Service-Worker-Allowed"] = "/" }
            res.send(status: 200, headers: headers, body: data); return
        }
        if req.path == "/locale.js" {
            guard req.method == "GET" else { error(res, 405); return }
            res.send(status: 200, headers: ["Content-Type": "text/javascript; charset=utf-8", "Cache-Control": "no-cache"], body: locale); return
        }
        if req.path == "/api/login" {
            guard req.method == "POST" else { error(res, 405); return }
            guard let body = object(req), let password = body["password"] as? String, let code = body["code"] as? String, let name = body["deviceName"] as? String else { error(res, req.body.count > 65_536 ? 413 : 400); return }
            loginQueue.async { [self] in
            switch auth.login(password: password, code: code, deviceName: name, userAgent: req.headers["user-agent"] ?? "", clientKey: Self.clientKey(req, publicHost: cfg.publicHost)) {
            case .ok(let token, let csrf, let device):
                closeInvalidEvents()
                json(res, 200, ["ok": true, "csrf": csrf, "deviceId": device], headers: ["Set-Cookie": "\(cname)=\(token); Path=/; HttpOnly; SameSite=Strict; Max-Age=2592000" + (cfg.secureCookie ? "; Secure" : "")])
            case .invalid: error(res, 401, L("帳號或驗證碼不對"))
            case .locked(let seconds): json(res, 429, ["error": L("帳號或驗證碼不對")], headers: ["Retry-After": String(Int(ceil(seconds)))])
            case .notConfigured: error(res, 503, L("尚未設定遠端登入"))
            case .storage: error(res, 503, L("電腦存不了登入紀錄（磁碟滿了或沒有權限），請到電腦上處理。"))
            }
            }
            return
        }
        guard req.path.hasPrefix("/api/") else { error(res, 404); return }
        guard let token = admitted.token, let session = admitted.session else { error(res, 401); return }
        if modifies && req.path != "/api/upload" && req.body.count > 65_536 { error(res, 413); return }
        let method = req.method
        switch req.path {
        case "/api/me":
            guard method == "GET" else { error(res, 405); return }; json(res, 200, ["ok": true, "csrf": session.csrf, "deviceId": session.deviceID, "host": host])
        case "/api/logout", "/api/devices/revoke-others":
            guard method == "POST" else { error(res, 405); return }
            guard object(req) != nil else { error(res, 400); return }
            let revoked = req.path == "/api/logout" ? auth.logout(token: token) : auth.revokeOthers(exceptToken: token)
            closeInvalidEvents()
            // 登出沒存好也要把這支手機的 cookie 清掉
            let clear = req.path == "/api/logout" ? ["Set-Cookie": "\(cname)=; Max-Age=0; Path=/" + (cfg.secureCookie ? "; Secure" : "")] : [:]
            json(res, revoked ? 200 : 500, revoked ? ["ok": true] : ["error": L("撤銷沒有存好，手機版先關掉了。請到電腦上處理。")], headers: clear)
        case "/api/devices":
            guard method == "GET" else { error(res, 405); return }
            json(res, 200, ["ok": true, "devices": auth.devices(currentToken: token).map { ["deviceId": $0.deviceID, "name": $0.name, "userAgentShort": $0.userAgentShort, "createdAt": $0.createdAt.timeIntervalSince1970, "lastSeen": $0.lastSeen.timeIntervalSince1970, "isCurrent": $0.isCurrent] as [String: Any] }])
        case "/api/devices/revoke":
            guard method == "POST" else { error(res, 405); return }
            guard let b = object(req), let id = b["deviceId"] as? String, let uuid = UUID(uuidString: id) else { error(res, 400); return }
            let revoked = auth.revoke(deviceID: uuid.uuidString); closeInvalidEvents()
            guard revoked else { error(res, 500, L("撤銷沒有存好，手機版先關掉了。請到電腦上處理。")); return }
            json(res, 200, ["ok": true])
        case "/api/options":
            guard method == "GET" else { error(res, 405); return }
            backend.options { self.json(res, 200, $0.merging(["ok": true]) { _, b in b }) }
        case "/api/inbox":
            if method == "GET" { backend.inbox { self.json(res, 200, ["ok": true, "items": $0]) }; return }
            guard method == "POST" else { error(res, 405); return }
            guard let b = object(req), let id = b["id"] as? String, id.count <= 200, let rev = b["rev"] as? String, rev.count <= 100,
                  let action = (b["action"] as? String).flatMap(RemoteInboxAnswer.Action.init), let text = (b["text"] ?? "") as? String, text.count <= 20_000 else { error(res, 400); return }
            backend.answerInbox(RemoteInboxAnswer(id: id, rev: rev, action: action, text: text.replacingOccurrences(of: "\0", with: ""))) { self.finish(res, $0) }
        case "/api/conversations":
            if method == "GET" { backend.overview { self.json(res, 200, $0.merging(["ok": true]) { _, b in b }) }; return }
            guard method == "POST" else { error(res, 405); return }
            guard let b = object(req), let commander = Self.uuid(b["commanderId"]), let request = Self.uuid(b["requestId"]),
                  b["areaId"] == nil || b["areaId"] is NSNull || Self.uuid(b["areaId"]) != nil, b["model"] == nil || b["model"] is NSNull || b["model"] is String,
                  let engine = b["engine"] as? String, engine.count <= 20, let name = b["name"] as? String, name.count <= 200 else { error(res, 400); return }
            let key = session.deviceID + ":new:" + request.uuidString
            once(key, res, unsure: L("codenv 中途重開過，不確定這間建好了沒。請先看清單，沒有的話再新增一次。")) { [self] in
                backend.newConversation(RemoteNewConversation(commander: commander, area: Self.uuid(b["areaId"]), engine: engine, model: b["model"] as? String, name: name)) { result in
                    switch result {
                    case .success(let id): self.end(key, success: ["ok": true, "id": id.uuidString.lowercased()], failure: nil)
                    case .failure(let e): self.end(key, success: nil, failure: e.message.isEmpty ? L("無法建立對話") : e.message)
                    }
                }
            }
        case "/api/upload":
            guard method == "POST" else { error(res, 405); return }; upload(req, res, session.deviceID)
        case "/api/events":
            guard method == "GET" else { error(res, 405); return }
            guard req.query["conversation"] == nil || Self.uuid(req.query["conversation"]) != nil else { error(res, 400); return }
            startEvents(res, token, session.deviceID, watching: Self.uuid(req.query["conversation"]))
        default:
            let p = req.path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
            let action = p.count > 4 ? p[4] : ""
            guard p.count == (action == "files" ? 6 : 5), p[1] == "api", p[2] == "conversations", ["messages", "files", "send", "stop", "permission"].contains(action) else { error(res, 404); return }
            guard let id = UUID(uuidString: p[3]) else { error(res, 400); return }
            guard method == (["messages", "files"].contains(action) ? "GET" : "POST") else { error(res, 405); return }
            if action == "files" {
                let page = req.query["page"] ?? "1"
                guard p[5].count == 24, p[5].utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { error(res, 404); return }
                guard let n = Int(page), (1...2000).contains(n) else { error(res, 400); return }
                backend.file(conversation: id, id: p[5], page: n) { loaded in
                    guard let loaded else { self.error(res, 404, L("這個檔案現在看不到")); return }
                    res.send(status: 200, headers: ["Content-Type": loaded.mime, "Cache-Control": "private, no-store", "X-Pages": String(loaded.pages)], body: loaded.data)
                }
                return
            }
            if action == "messages" {
                let limit: Int
                if let raw = req.query["limit"] { guard let n = Int(raw) else { error(res, 400); return }; limit = min(100, max(1, n)) } else { limit = 40 }
                let window: RemoteWindow
                switch (req.query["before"], req.query["after"]) {
                case (nil, nil): window = .latest
                case (let before?, nil): window = .before(before)
                case (nil, let after?): window = .after(after)
                default: error(res, 400); return
                }
                backend.messages(conversation: id, window: window, limit: limit) { data in
                    guard var data else { self.error(res, 404, L("找不到這段對話。")); return }; data["ok"] = true; self.json(res, 200, data)
                }
                return
            }
            guard let b = object(req) else { error(res, 400); return }
            if action == "send" {
                guard let message = Self.uuid(b["id"]) else { error(res, 400); return }
                let key = session.deviceID + ":" + id.uuidString + ":" + message.uuidString
                once(key, res, unsure: L("codenv 中途重開過，不確定這則送到了沒。請先看對話紀錄，沒有的話再送一次。")) { [self] in
                    guard let input = takeInput(b, device: session.deviceID) else { end(key, success: nil, failure: L("請求不正確"), status: 400); return }
                    let images = input.2.compactMap { folder.read($0) }
                    guard images.count == input.2.count else { finishUploads(input.1, success: false); end(key, success: nil, failure: L("圖片讀不到或格式不支援。")); return }
                    backend.send(conversation: id, messageID: message, text: input.0, attachments: images) { failure in
                        self.finishUploads(input.1, success: failure == nil)
                        self.end(key, success: failure == nil ? ["ok": true] : nil, failure: failure)
                    }
                }
            } else if action == "stop" {
                backend.stop(conversation: id) { self.finish(res, $0) }
            } else {
                guard let request = b["requestId"] as? String, request.count <= 100, let value = b["allow"] as? NSNumber, String(cString: value.objCType) == "c" else { error(res, 400); return }
                backend.answerPermission(conversation: id, requestID: request, allow: value.boolValue) { self.finish(res, $0) }
            }
        }
    }
    /// 給網頁看的主機資訊：功能清單讓別的主機可以先做一部分
    private var host: [String: Any] { ["platform": "macos", "api": 2, "version": Edition.version, "capabilities": ["new", "inbox", "files", "stream"] + (uploadProblem == nil ? ["upload"] : [])] }
    private static func uuid(_ value: Any?) -> UUID? { (value as? String).flatMap { UUID(uuidString: $0) } }
    private func finish(_ res: HTTPResponder, _ failure: String?) {
        if let failure { error(res, 409, String(failure.prefix(300))) } else { json(res, 200, ["ok": true]) }
    }
    /// 同一個編號只做一次：第一次來先存編號再做 work（做完要呼叫 end）；正在做就排著等同一個結果；做過了回上次的結果；不確定做了沒就說不確定，不重做
    private func once(_ key: String, _ res: HTTPResponder, unsure: String, _ work: @escaping () -> Void) {
        enum Next { case run, wait, answer([String: Any]), unsure }
        let next = state { () -> Next in
            switch attempts[key] {
            case nil:
                if attempts.count > 2000 {      // 只丟最舊的
                    let oldest = attempts.compactMap { k, a -> (String, Date)? in
                        switch a { case .running: return nil; case .done(_, let at), .unsure(let at): return (k, at) }
                    }.sorted { $0.1 > $1.1 }.dropFirst(Self.maxDone)
                    for (k, _) in oldest { attempts[k] = nil }
                }
                attempts[key] = .running([res], Date()); return .run
            case .running(let waiting, let at)?: attempts[key] = .running(waiting + [res], at); return .wait
            case .done(let body, _)?: return .answer(body)
            case .unsure?: return .unsure
            }
        }
        switch next {
        case .wait: break
        case .answer(let body): json(res, 200, body)
        case .unsure: error(res, 409, unsure)
        case .run:
            sentQueue.async { [self] in
                guard saveSent() else { end(key, success: nil, failure: L("電腦存不了送出紀錄（磁碟滿了或沒有權限），所以沒有送出。請到電腦上處理。"), status: 500); return }
                work()
            }
        }
    }
    /// 成功的記住；失敗的忘掉，讓使用者能用同一則再試
    private func end(_ key: String, success: [String: Any]?, failure: String?, status: Int = 409) {
        let waiting = state { () -> [HTTPResponder] in
            defer { attempts[key] = success.map { .done($0, Date()) } }
            if case .running(let r, _)? = attempts[key] { return r }
            return []
        }
        // 先記下來再回手機。這裡多半是主執行緒，寫檔換到別條。
        // 這次存不進去沒關係：硬碟上還是「收下了、沒有結果」，重開後會回不確定，不會重做
        sentQueue.async { [self] in
            _ = saveSent()
            for r in waiting { if let success { json(r, 200, success) } else { error(r, status, String((failure ?? L("無法送出訊息")).prefix(300))) } }
        }
    }
    private func saveSent() -> Bool {
        let list = state {
            attempts.map { key, a -> Sent in
                switch a {
                case .running(_, let at), .unsure(let at): return Sent(key: key, at: at, done: false, id: nil)
                case .done(let body, let at): return Sent(key: key, at: at, done: true, id: body["id"] as? String)
                }
            }
        }.sorted { $0.at > $1.at }.prefix(Self.maxDone)
        do {
            try FileManager.default.createDirectory(at: sentFile.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try remoteAtomicWrite(JSONEncoder().encode(Array(list)), to: sentFile)
            return true
        } catch {
            EventLog.log("手機版", "送出紀錄存不進去：\((error as NSError).domain) \((error as NSError).code)")
            return false
        }
    }
    private func closeInvalidEvents() {
        let snapshot = state { Array(events.values) }
        let invalid = Set(snapshot.filter { !auth.isValid(token: $0.token) }.map(\.token))
        closeEvents { invalid.contains($0.token) }
    }
    private func takeInput(_ b: [String: Any], device: String) -> (String, [String], [String])? {
        guard let text = b["text"] as? String, text.count <= 20_000,
              b["attachments"] == nil || b["attachments"] is [String] else { return nil }
        let ids = b["attachments"] as? [String] ?? []
        guard ids.count <= 10, Set(ids).count == ids.count else { return nil }
        return state {
            var files: [String] = []; var size = 0
            for id in ids {
                guard let u = uploads[id], u.device == device, !u.busy, Date().timeIntervalSince(u.created) < 600 else { return nil }
                size += u.size; files.append(u.name)
            }
            guard !stopped, size <= 50 * 1024 * 1024 else { return nil }
            for id in ids { uploads[id]?.busy = true }
            return (text.replacingOccurrences(of: "\0", with: ""), ids, files)
        }
    }
    private func finishUploads(_ ids: [String], success: Bool) {
        let files = state { () -> [String] in
            if success { return ids.compactMap { uploads.removeValue(forKey: $0)?.name } }
            for id in ids { uploads[id]?.busy = false }; return []
        }
        files.forEach(folder.remove)
    }
    private func upload(_ req: HTTPRequest, _ res: HTTPResponder, _ device: String) {
        guard uploadLock.try() else { error(res, 429); return }
        defer { uploadLock.unlock() }
        guard state({ uploads.values.filter { $0.device == device }.count < 20 }) else { error(res, 429); return }
        guard let file = req.bodyFile else { error(res, 400); return }
        defer { try? FileManager.default.removeItem(at: file) }      // 收進來的暫存檔；連線結束時還會再清一次
        if let why = uploadProblem { error(res, 409, why); return }
        guard let type = req.headers["content-type"], let ext = RemoteUploads.types[type], let filename = req.headers["x-filename"], !filename.isEmpty else { error(res, 415); return }
        let suffix = (filename as NSString).pathExtension.lowercased()
        guard suffix == ext || (ext == "jpg" && suffix == "jpeg") else { error(res, 415); return }
        let fd = Darwin.open(file.path, O_RDONLY | O_NOFOLLOW)
        guard fd >= 0 else { error(res, 415); return }
        defer { Darwin.close(fd) }
        var statbuf = stat(); var bytes = [UInt8](repeating: 0, count: 64)
        let n = Darwin.read(fd, &bytes, bytes.count)
        let validFile = fstat(fd, &statbuf) == 0 && (statbuf.st_mode & S_IFMT) == S_IFREG && statbuf.st_size > 0 && statbuf.st_size <= 25 * 1024 * 1024
        let data = n > 0 ? Array(bytes.prefix(n)) : []
        func prefix(_ b: [UInt8]) -> Bool { data.starts(with: b) }
        let magic: Bool
        switch ext {
        case "png": magic = prefix([137,80,78,71,13,10,26,10])
        case "jpg": magic = prefix([255,216,255])
        case "gif": magic = prefix(Array("GIF87a".utf8)) || prefix(Array("GIF89a".utf8))
        case "webp": magic = data.count >= 12 && prefix(Array("RIFF".utf8)) && Array(data[8..<12]) == Array("WEBP".utf8)
        default:
            let brands = ["heic", "heix", "hevc", "hevx"]
            magic = data.count >= 12 && Array(data[4..<8]) == Array("ftyp".utf8) && brands.contains(String(bytes: data[8..<12], encoding: .ascii) ?? "")
        }
        guard validFile && magic else { error(res, 415); return }
        let id = UUID().uuidString, name = id + "." + ext
        guard folder.add(fd, name: name) else { error(res, 500, L("無法保存圖片")); return }
        let accepted = state { () -> Bool in
            guard !stopped else { return false }
            uploads[id] = Upload(device: device, name: name, size: Int(statbuf.st_size), created: Date()); return true
        }
        guard accepted else { folder.remove(name); error(res, 503); return }
        json(res, 200, ["ok": true, "id": id])
    }
    private func startEvents(_ res: HTTPResponder, _ token: String, _ device: String, watching: UUID?) {
        let id = UUID()
        // 先保留名額，避免同裝置並行超過上限。
        let accepted = state { () -> Bool in
            guard !stopped, events.values.filter({ $0.device == device }).count + openingEvents.values.filter({ $0 == device }).count < 3 else { return false }
            openingEvents[id] = device; return true
        }
        guard accepted else { error(res, 429); return }
        let stream = res.startSSE()
        guard stream.isOpen else { state { _ = openingEvents.removeValue(forKey: id) }; return }
        let inserted = state { () -> Bool in
            openingEvents.removeValue(forKey: id)
            guard !stopped else { return false }
            events[id] = Events(device: device, token: token, stream: stream); return true
        }
        guard inserted else { stream.close(); return }
        stream.onClose = { [weak self] in
            guard let self else { return }
            let subscription = self.state { self.events.removeValue(forKey: id)?.subscription }
            if let subscription { self.backend.unsubscribe(subscription) }
        }
        let subscription = backend.subscribe(conversation: watching) { [weak self, weak stream] event in
            guard let self, let stream, self.auth.isValid(token: token),
                  let type = event["type"] as? String, ["changed", "update", "delta"].contains(type),
                  let data = try? JSONSerialization.data(withJSONObject: event), let text = String(data: data, encoding: .utf8) else { return }
            stream.send(event: type, data: text)
        }
        let kept = state { () -> Bool in guard events[id] != nil else { return false }; events[id]?.subscription = subscription; return true }
        if !kept { backend.unsubscribe(subscription) }
        if !auth.isValid(token: token) { closeEvents { $0.token == token } }
    }
}
