import XCTest
import Foundation
import Darwin
@testable import Workbench

// 用真實 TCP 驗證路由邊界，避免假的 responder 隱藏串流問題。
enum RemoteAPIChecks {
    private final class Backend: RemoteBackend {
        let lock = NSLock()
        var sinks: [UUID: ([String: Any]) -> Void] = [:]
        var calls = 0
        var unsubscribed = 0
        var sentText = ""
        var sentFiles: [Data] = []
        var lastLimit = 0
        var permissionOK = false
        var sendFailure: String?
        var holdSend = false
        var pending: ((String?) -> Void)?
        func access<T>(_ body: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return body() }
        var count: Int { access { calls } }
        var subscriptions: Int { access { sinks.count } }
        var watching: [UUID?] = []
        var lastWindow: RemoteWindow?
        var lastNew: RemoteNewConversation?
        var lastInbox: RemoteInboxAnswer?
        func overview(_ done: @escaping ([String: Any]) -> Void) { access { calls += 1 }; done(["conversations": [["id": UUID().uuidString]], "commanders": [], "inbox": 0]) }
        func options(_ done: @escaping ([String: Any]) -> Void) { access { calls += 1 }; done(["commanders": [], "engines": []]) }
        func inbox(_ done: @escaping ([[String: Any]]) -> Void) { access { calls += 1 }; done([]) }
        func answerInbox(_ answer: RemoteInboxAnswer, _ done: @escaping (String?) -> Void) { access { calls += 1; lastInbox = answer }; done(nil) }
        func messages(conversation: UUID, window: RemoteWindow, limit: Int, _ done: @escaping ([String: Any]?) -> Void) { access { calls += 1; lastLimit = limit; lastWindow = window }; done(["messages": [], "hasMore": false]) }
        let files = RemoteFiles()
        func file(conversation: UUID, id: String, page: Int, _ done: @escaping (RemoteFiles.Loaded?) -> Void) { access { calls += 1 }; done(files.load(id, in: conversation, page: page)) }
        func send(conversation: UUID, messageID: UUID, text: String, attachments: [Data], _ done: @escaping (String?) -> Void) {
            let hold = access { () -> Bool in calls += 1; sentText = text; sentFiles = attachments; if holdSend { pending = done }; return holdSend }
            if !hold { done(sendFailure) }
        }
        func stop(conversation: UUID, _ done: @escaping (String?) -> Void) { access { calls += 1 }; done(nil) }
        func answerPermission(conversation: UUID, requestID: String, allow: Bool, _ done: @escaping (String?) -> Void) { access { calls += 1 }; done(permissionOK ? nil : "這個詢問已經被回答或收回。") }
        func newConversation(_ request: RemoteNewConversation, _ done: @escaping (Result<UUID, RemoteBackendError>) -> Void) { access { calls += 1; lastNew = request }; done(.success(UUID())) }
        func subscribe(conversation: UUID?, _ sink: @escaping ([String: Any]) -> Void) -> UUID { access { let id = UUID(); sinks[id] = sink; watching.append(conversation); return id } }
        func unsubscribe(_ token: UUID) { access { if sinks.removeValue(forKey: token) != nil { unsubscribed += 1 } } }
        func emit(_ event: [String: Any]) { let callbacks = access { Array(sinks.values) }; callbacks.forEach { $0(event) } }
    }
    private final class Clock {
        let lock = NSLock()
        var date = Date(timeIntervalSince1970: 1_800_000_000)
        func now() -> Date { lock.lock(); defer { lock.unlock() }; return date }
        func advance(_ seconds: Double) { lock.lock(); date.addTimeInterval(seconds); lock.unlock() }
    }
    private struct Reply {
        let status: Int
        let headers: [String: String]
        let body: Data
        var object: [String: Any] { (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:] }
        init(_ data: Data) {
            guard let end = data.range(of: Data([13,10,13,10])) else { status = 0; headers = [:]; body = data; return }
            let lines = String(decoding: data[..<end.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
            status = lines.first.flatMap { Int($0.split(separator: " ").dropFirst().first ?? "") } ?? 0
            var h: [String: String] = [:]
            for line in lines.dropFirst() {
                let p = line.split(separator: ":", maxSplits: 1)
                if p.count == 2 { h[String(p[0]).lowercased()] = p[1].trimmingCharacters(in: .whitespaces) }
            }
            headers = h; body = data.subdata(in: end.upperBound..<data.count)
        }
    }
    private static func connect(_ port: UInt16) -> Int32 {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return -1 }
        var noSignal: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in(); addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size); addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian; addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let result = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        if result != 0 { Darwin.close(fd); return -1 }; return fd
    }
    private static func write(_ fd: Int32, _ data: Data) -> Bool {
        data.withUnsafeBytes { b in
            var offset = 0
            while offset < b.count {
                let n = Darwin.send(fd, b.baseAddress!.advanced(by: offset), b.count - offset, 0)
                if n < 0 && errno == EINTR { continue }; if n <= 0 { return false }; offset += n
            }; return true
        }
    }
    private static func read(_ fd: Int32, seconds: Double = 2, untilHeaders: Bool = false) -> (Data, Bool) {
        var data = Data(); let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            var p = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let ready = poll(&p, 1, 50)
            if ready <= 0 { continue }
            var bytes = [UInt8](repeating: 0, count: 8192)
            let n = recv(fd, &bytes, bytes.count, 0)
            if n == 0 { return (data, true) }
            if n < 0 { if errno == EINTR { continue }; return (data, true) }
            data.append(contentsOf: bytes.prefix(n))
            if untilHeaders && data.range(of: Data([13,10,13,10])) != nil { return (data, false) }
        }
        return (data, false)
    }
    private static func wait(_ condition: () -> Bool) -> Bool {
        let end = Date().addingTimeInterval(2)
        while Date() < end { if condition() { return true }; Thread.sleep(forTimeInterval: 0.01) }; return condition()
    }

    static func preflightTests() -> [String] {
        var failures: [String] = []
        func check(_ ok: Bool, _ label: String) { if !ok { failures.append(label) } }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("remote-preflight-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let old = RemoteAuth.pbkdf2Iterations
        RemoteAuth.pbkdf2Iterations = 1000
        defer { RemoteAuth.pbkdf2Iterations = old }
        let secrets = FileSecretStore(url: root.appendingPathComponent("secret"))
        let auth = RemoteAuth(directory: root, secrets: secrets)
        do { _ = try auth.configure(password: "preflight-password") } catch { return ["preflight 環境建立失敗"] }
        let api = RemoteAPI(auth: auth, backend: Backend(), config: {
            RemoteAPIConfig(allowedHosts: ["localhost"], allowedOrigins: ["https://localhost"], secureCookie: false)
        }, staticDir: nil, uploadDir: root.appendingPathComponent("uploads"))
        defer { api.shutdown() }
        var h = ["host": "localhost", "origin": "https://localhost"]
        check(api.preflight("POST", "/api/upload", h, true) == 401, "preflight 未登入拒絕")
        h["host"] = "evil.example"
        check(api.preflight("POST", "/api/login", h, true) == 403, "preflight Host 優先")
        h["host"] = "localhost"; h["origin"] = "https://evil.example"
        check(api.preflight("POST", "/api/upload", h, true) == 403, "preflight Origin 優先")
        h["origin"] = "https://localhost"
        check(api.preflight("POST", "/api/login", h, true) == nil, "preflight 登入免 session")
        check(api.preflight("GET", "/", ["host": "localhost"], true) == nil, "preflight 靜態免 session")
        let code = RemoteAuth.totp(secret: secrets.read() ?? Data(), step: Int64(Date().timeIntervalSince1970 / 30))
        guard case .ok(let token, let csrf, _) = auth.login(password: "preflight-password", code: code, deviceName: "test", userAgent: "", clientKey: "unknown") else { return failures + ["preflight 測試登入失敗"] }
        h["cookie"] = "cdv_session=" + token
        h["x-csrf-token"] = "wrong"
        check(api.preflight("POST", "/api/upload", h, true) == 403, "preflight 錯 CSRF 拒絕")
        h["x-csrf-token"] = csrf
        check(api.preflight("POST", "/api/upload", h, true) == nil, "preflight session 與 CSRF 有效")
        h.removeValue(forKey: "origin")
        check(api.preflight("DELETE", "/api/upload", h, true) == 403, "preflight 缺 Origin 拒絕")
        h["sec-fetch-site"] = "same-origin"
        check(api.preflight("DELETE", "/api/upload", h, true) == nil, "preflight same-origin 替代")
        auth.logout(token: token)
        check(api.preflight("GET", "/api/me", h, true) == 401, "preflight 撤銷立即生效")
        return failures
    }

    static func run() -> [String] {
        var failures = preflightTests()
        func check(_ ok: Bool, _ message: String) { if !ok { failures.append(message) } }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("remote-api-test-" + UUID().uuidString)
        let staticDir = root.appendingPathComponent("static"), uploadDir = root.appendingPathComponent("uploads")
        defer { try? FileManager.default.removeItem(at: root) }
        let clock = Clock(), backend = Backend()
        let secrets = FileSecretStore(url: root.appendingPathComponent("secret"))
        let previousIterations = RemoteAuth.pbkdf2Iterations
        RemoteAuth.pbkdf2Iterations = 1000
        defer { RemoteAuth.pbkdf2Iterations = previousIterations }
        let auth = RemoteAuth(directory: root.appendingPathComponent("auth"), secrets: secrets, now: clock.now)
        let password = "api-test-password-123"
        do {
            _ = try auth.configure(password: password)
            try FileManager.default.createDirectory(at: staticDir, withIntermediateDirectories: true)
            for file in ["index.html", "app.js", "style.css", "sw.js", "manifest.webmanifest", "icon-192.png", "icon-512.png", "apple-touch-icon.png", "private.txt"] { try Data("shell".utf8).write(to: staticDir.appendingPathComponent(file)) }
        } catch { return ["測試環境建立失敗"] }
        let server = RemoteHTTPServer(port: 0)
        var host = "", origin = ""
        let api = RemoteAPI(auth: auth, backend: backend, config: { RemoteAPIConfig(allowedHosts: [host], allowedOrigins: [origin], secureCookie: false, publicHost: host) }, staticDir: staticDir, uploadDir: uploadDir)
        server.streamingUploads = ["POST /api/upload": 25 * 1024 * 1024]
        server.preflight = api.preflight
        server.preflightRejection = api.rejectPreflight
        server.handler = api.handle
        do { try server.start() } catch { return failures + ["測試伺服器啟動失敗"] }
        defer { api.shutdown(); server.stop() }
        guard let port = server.boundPort else { return ["測試伺服器未取得連接埠"] }
        host = "127.0.0.1:\(port)"; origin = "http://" + host
        func wire(_ method: String, _ path: String, _ body: Data, _ headers: [String: String]) -> Data {
            var h = ["Host": host, "Content-Length": String(body.count)]
            for (k,v) in headers { h[k] = v }
            var head = "\(method) \(path) HTTP/1.1\r\n"
            for (k,v) in h { head += "\(k): \(v)\r\n" }
            return Data((head + "\r\n").utf8) + body
        }
        func request(_ method: String, _ path: String, _ body: Data = Data(), _ headers: [String: String] = [:]) -> Reply {
            let fd = connect(port); guard fd >= 0 else { return Reply(Data()) }; defer { Darwin.close(fd) }
            guard write(fd, wire(method, path, body, headers)) else { return Reply(Data()) }
            return Reply(read(fd).0)
        }
        func encoded(_ body: [String: Any]) -> Data { (try? JSONSerialization.data(withJSONObject: body)) ?? Data() }
        func message(_ body: [String: Any], id: UUID = UUID()) -> Data { encoded(body.merging(["id": id.uuidString]) { a, _ in a }) }
        func login(_ badPassword: String? = nil, code: String? = nil) -> Reply {
            let code = code ?? RemoteAuth.totp(secret: secrets.read() ?? Data(), step: Int64(clock.now().timeIntervalSince1970 / 30))
            return request("POST", "/api/login", encoded(["password": badPassword ?? password, "code": code, "deviceName": "測試手機"]), ["Origin": origin])
        }
        struct Identity { let cookie: String; let csrf: String; let device: String }
        func identity(_ reply: Reply) -> Identity {
            Identity(cookie: reply.headers["set-cookie"]?.components(separatedBy: ";").first ?? "", csrf: reply.object["csrf"] as? String ?? "", device: reply.object["deviceId"] as? String ?? "")
        }
        func headers(_ id: Identity, _ csrf: String? = nil) -> [String: String] { ["Cookie": id.cookie, "Origin": origin, "X-CSRF-Token": csrf ?? id.csrf] }
        let uuid = UUID().uuidString, prefix = "/api/conversations/"
        let routes: [(String, String)] = [("GET", "/api/me"), ("POST", "/api/logout"), ("GET", "/api/devices"), ("POST", "/api/devices/revoke"), ("POST", "/api/devices/revoke-others"), ("GET", "/api/conversations"), ("POST", "/api/conversations"), ("GET", "/api/options"), ("GET", "/api/inbox"), ("POST", "/api/inbox"), ("GET", prefix + uuid + "/files/" + String(repeating: "a", count: 24)), ("GET", prefix + uuid + "/messages"), ("POST", prefix + uuid + "/send"), ("POST", prefix + uuid + "/stop"), ("POST", prefix + uuid + "/permission"), ("POST", "/api/upload"), ("GET", "/api/events"), ("GET", "/api/unknown")]
        for (method,path) in routes {
            let r = request(method, path, encoded([:]), ["Origin": origin])
            check(r.status == 401 && r.headers["set-cookie"] == "cdv_session=; Max-Age=0; Path=/", "未登入必須擋下並清 cookie：" + path)
            check(r.headers["cache-control"] == "no-store", "未登入 JSON 禁止快取：" + path)
        }
        check(backend.count == 0, "未登入不可呼叫後端")
        let firstLogin = login(); let first = identity(firstLogin)
        check(firstLogin.status == 200 && !first.csrf.isEmpty && UUID(uuidString: first.device) != nil, "登入取得 cookie、csrf、deviceId")
        check(firstLogin.headers["set-cookie"]?.contains("HttpOnly; SameSite=Strict; Max-Age=2592000") == true && firstLogin.headers["set-cookie"]?.contains("Secure") == false, "HTTP 測試 cookie 屬性")
        check(login().status == 401, "TOTP 重放必須拒絕")
        check(login("wrong-password").status == 401, "錯密碼 401")
        check(request("GET", "/api/me", Data(), headers(first)).status == 200, "cookie 登入有效")
        func temporaryUploads() -> Set<String> {
            Set(((try? FileManager.default.contentsOfDirectory(atPath: FileManager.default.temporaryDirectory.path)) ?? []).filter { $0.hasPrefix("remote-http-") })
        }
        func headersOnly(_ h: [String: String], expected: Int, label: String) {
            let before = temporaryUploads()
            let fd = connect(port)
            guard fd >= 0 else { check(false, label + " socket 失敗"); return }
            defer { Darwin.close(fd) }
            var head = "POST /api/upload HTTP/1.1\r\nHost: \(host)\r\nContent-Length: 26214400\r\n"
            for (k, v) in h { head += "\(k): \(v)\r\n" }
            _ = write(fd, Data((head + "\r\n").utf8))
            let result = read(fd)
            check(Reply(result.0).status == expected && result.1, label + " 在 body 前拒絕並關閉")
            check(temporaryUploads() == before, label + " 不建立暫存檔")
        }
        headersOnly(["Origin": origin], expected: 401, label: "未登入 25 MiB upload")
        var wrongOrigin = headers(first); wrongOrigin["Origin"] = "https://evil.example"
        headersOnly(wrongOrigin, expected: 403, label: "錯 Origin")
        headersOnly(headers(first, "wrong"), expected: 403, label: "錯 CSRF")
        var slowSockets: [Int32] = []
        for _ in 0..<8 {
            let fd = connect(port); slowSockets.append(fd)
            if fd >= 0 { _ = write(fd, Data("GET / HTTP/1.1\r\nHost:".utf8)) }
        }
        check(wait { server.activeConnectionCount == 8 }, "八條慢速未驗證連線已接收")
        let ninth = connect(port)
        if ninth >= 0 {
            _ = write(ninth, Data("GET / HTTP/1.1\r\nHost:".utf8))
            let result = read(ninth)
            check(Reply(result.0).status == 503 && result.1, "第九條未驗證慢速連線 503 並關閉")
            Darwin.close(ninth)
        } else { check(false, "第九條 socket 失敗") }
        check(request("GET", "/api/me", Data(), headers(first)).status == 200, "慢速未驗證額度不影響已登入請求")
        for fd in slowSockets where fd >= 0 { Darwin.close(fd) }
        check(wait { server.activeConnectionCount == 0 }, "慢速連線關閉後釋放額度")

        check(request("GET", "/api/me?token=" + first.cookie).status == 401, "query token 不可登入")
        check(request("POST", "/api/logout", encoded(["token": first.cookie]), ["Origin": origin]).status == 401, "body token 不可登入")
        check(request("GET", "/api/me", Data(), ["Cookie": first.cookie + "; " + first.cookie]).status == 401, "重複 session cookie 拒絕")
        for (method,path) in [("GET", "/"), ("POST", "/api/login"), ("GET", "/api/me"), ("GET", "/unknown")] {
            let r = request(method, path, encoded([:]), ["Host": "evil.example", "Origin": origin])
            check(r.status == 403 && r.headers["content-type"]?.hasPrefix("text/plain") == true, "Host 必須優先檢查：" + path)
        }
        check(request("OPTIONS", "/api/login", Data(), ["Host": "evil.example"]).status == 405, "OPTIONS 一律 405")
        check(request("GET", "/api/me", Data(), ["Host": host.uppercased(), "Cookie": first.cookie]).status == 200, "Host 小寫比對")
        check(request("POST", "/api/login", encoded([:]), ["Origin": "https://evil.example"]).status == 403, "登入也驗 Origin")
        check(request("POST", "/api/logout", encoded([:]), ["Cookie": first.cookie, "X-CSRF-Token": first.csrf]).status == 403, "修改缺 Origin 拒絕")
        check(request("POST", "/api/conversations/" + uuid + "/stop", encoded([:]), ["Origin": origin, "Cookie": first.cookie]).status == 403, "缺 CSRF 拒絕")
        check(request("POST", prefix + uuid + "/stop", encoded([:]), headers(first, "bad")).status == 403, "錯 CSRF 拒絕")
        check(request("POST", prefix + uuid + "/stop", encoded([:]), ["Cookie": first.cookie, "X-CSRF-Token": first.csrf, "Sec-Fetch-Site": "same-origin"]).status == 200, "same-origin 可替代缺少的 Origin")
        var badOrigin = headers(first); badOrigin["Origin"] = "null"; badOrigin["Sec-Fetch-Site"] = "same-origin"
        check(request("POST", prefix + uuid + "/stop", encoded([:]), badOrigin).status == 403, "已帶壞 Origin 不可由 Fetch-Site 繞過")
        check(request("GET", "/api/events", Data(), badOrigin).status == 403, "SSE 壞 Origin 拒絕")
        for path in ["/../x", "/app.js/../../etc/passwd", "/%2e%2e/"] { check(request("GET", path).status == 400, "HTTP 層拒絕路徑穿越：" + path) }
        for path in ["/private.txt", "/etc/passwd", "/api/uploads/anything", "/terminal", "/browser"] { check(request("GET", path, Data(), headers(first)).status == 404, "不得提供任意資源：" + path) }
        for path in ["/", "/app.js", "/style.css", "/sw.js", "/manifest.webmanifest", "/icon-192.png", "/icon-512.png", "/apple-touch-icon.png"] { check(request("GET", path).status == 200, "免登入靜態白名單：" + path) }
        let sw = request("GET", "/sw.js")
        check(sw.headers["cache-control"] == "no-cache" && sw.headers["service-worker-allowed"] == "/", "Service Worker 標頭")
        check(request("POST", "/app.js", encoded([:]), headers(first)).status == 405, "靜態方法錯誤 405")
        check(request("DELETE", "/api/options", encoded([:]), headers(first)).status == 405, "API 方法錯誤 405")
        for body in [Data("{".utf8), Data("[]".utf8), Data("null".utf8), Data("true".utf8)] { check(request("POST", prefix + uuid + "/send", body, headers(first)).status == 400, "畸形或非物件 JSON 拒絕") }
        let oversized = encoded(["text": String(repeating: "x", count: 66_000)])
        check(request("POST", prefix + uuid + "/send", oversized, headers(first)).status == 413, "一般 POST 64 KiB 上限")
        check(request("POST", "/api/login", oversized, ["Origin": origin]).status == 413, "登入 64 KiB 上限")
        check(request("GET", prefix + "not-a-uuid/messages", Data(), headers(first)).status == 400, "非 UUID 路徑拒絕")
        for body: [String: Any] in [["text": 1], ["text": true], ["text": "ok", "attachments": [1]], ["text": "ok", "attachments": "x"], ["text": String(repeating: "字", count: 20_001)], ["text": "ok", "attachments": (0..<11).map { String($0) }]] { check(request("POST", prefix + uuid + "/send", message(body), headers(first)).status == 400, "send 型別、長度、附件數量驗證") }
        for body: [String: Any] in [["requestId": 1, "allow": true], ["requestId": "r", "allow": 1], ["requestId": "r", "allow": "true"], ["requestId": String(repeating: "r", count: 101), "allow": true]] { check(request("POST", prefix + uuid + "/permission", encoded(body), headers(first)).status == 400, "permission 欄位型別嚴格驗證") }
        let permission = request("POST", prefix + uuid + "/permission", encoded(["requestId": "r", "allow": true]), headers(first))
        check(permission.status == 409 && permission.object["error"] as? String == "這個詢問已經被回答或收回。", "已失效 permission 回 409")
        check(request("POST", prefix + uuid + "/send", message(["text": "a\0b"]), headers(first)).status == 200 && backend.access { backend.sentText == "ab" }, "送出前移除 NUL")
        for (query,expected) in [("",40), ("?limit=0",1), ("?limit=500",100)] { check(request("GET", prefix + uuid + "/messages" + query, Data(), headers(first)).status == 200 && backend.access { backend.lastLimit == expected }, "messages limit 預設與夾限") }
        check(request("GET", prefix + uuid + "/messages?limit=bad", Data(), headers(first)).status == 400, "limit 非整數拒絕")
        for (m,p) in [("GET", "/api/conversations"), ("GET", "/api/options"), ("GET", "/api/inbox"), ("GET", "/api/devices")] { let r = request(m,p,Data(),headers(first)); check(r.status == 200 && r.headers["cache-control"] == "no-store", "列表與 no-store：" + p) }
        let create: [String: Any] = ["commanderId": uuid, "requestId": UUID().uuidString, "engine": "codex", "name": "測試"]
        for (key, bad) in [("commanderId", "x"), ("requestId", 1), ("engine", 1), ("name", String(repeating: "a", count: 201)), ("areaId", "../x"), ("model", 1)] as [(String, Any)] {
            check(request("POST", "/api/conversations", encoded(create.merging([key: bad]) { _, b in b }), headers(first)).status == 400, "新增聊天室欄位驗證：" + key)
        }
        let made = request("POST", "/api/conversations", encoded(create), headers(first)), madeCalls = backend.count
        check(made.status == 200 && UUID(uuidString: made.object["id"] as? String ?? "") != nil && backend.access { backend.lastNew?.engine == "codex" }, "新增聊天室")
        let repeated = request("POST", "/api/conversations", encoded(create), headers(first))
        check(repeated.object["id"] as? String == made.object["id"] as? String && backend.count == madeCalls, "同一個編號不會開兩間")
        for body in [["id": "p-1", "rev": "r", "action": "delete"], ["id": "p-1", "action": "approve"], ["id": 1, "rev": "r", "action": "approve"]] as [[String: Any]] { check(request("POST", "/api/inbox", encoded(body), headers(first)).status == 400, "待決定欄位驗證") }
        check(request("POST", "/api/inbox", encoded(["id": "p-1", "rev": "r", "action": "approve"]), headers(first)).status == 200 && backend.access { backend.lastInbox?.action == .approve }, "待決定送達")
        check(request("GET", prefix + uuid + "/messages?after=a:1", Data(), headers(first)).status == 200 && backend.access { backend.lastWindow == .after("a:1") }, "追新的")
        check(request("GET", prefix + uuid + "/messages?after=a:1&before=a:1", Data(), headers(first)).status == 400, "前後游標不可同時給")
        // 檔案：只認這個聊天室登記過的代號
        let picture = root.appendingPathComponent("圖 1.png"), other = UUID()
        try? RemoteFilesTests.png(width: 8, height: 8).write(to: picture)
        let fid = backend.files.register(path: picture.path, in: UUID(uuidString: uuid)!, roots: RemoteFiles.roots(workingDirectory: root.path)) ?? ""
        let shown = request("GET", prefix + uuid + "/files/" + fid, Data(), headers(first))
        check(shown.status == 200 && shown.headers["content-type"] == "image/png" && shown.headers["cache-control"] == "private, no-store" && !shown.body.isEmpty, "登記過的圖片看得到")
        check(request("GET", prefix + uuid + "/files/" + fid).status == 401, "沒登入看不到圖片")
        check(request("GET", prefix + other.uuidString + "/files/" + fid, Data(), headers(first)).status == 404, "別的聊天室不能用這個代號")
        for name in [String(repeating: "0", count: 24), "x", fid + "0", "etc", String(repeating: "Z", count: 24)] { check(request("GET", prefix + uuid + "/files/" + name, Data(), headers(first)).status == 404, "沒登記的代號：" + name) }
        for name in ["../../../etc/passwd", "..%2f..%2fetc%2fpasswd", "%2e%2e/x", "%2Fetc%2Fpasswd"] { check([400, 404].contains(request("GET", prefix + uuid + "/files/" + name, Data(), headers(first)).status), "路徑穿越：" + name) }
        for page in ["0", "-1", "x", "2001"] { check(request("GET", prefix + uuid + "/files/" + fid + "?page=" + page, Data(), headers(first)).status == 400, "頁碼：" + page) }
        check(request("GET", "/api/events?conversation=x", Data(), headers(first)).status == 400, "SSE 對話編號驗證")
        let locale = request("GET", "/locale.js")
        check(locale.status == 200 && String(decoding: locale.body, as: UTF8.self).hasPrefix("window.cdvLocale = {"), "登入前就能載入介面語言")
        clock.advance(30); let second = identity(login())
        check(!second.cookie.isEmpty, "第二裝置登入")
        let png = Data([137,80,78,71,13,10,26,10,0,0,0,0])
        func upload(_ id: Identity, _ data: Data, type: String = "image/png", filename: String = "../../private.png") -> Reply {
            var h = headers(id); h["Content-Type"] = type; h["X-Filename"] = filename
            return request("POST", "/api/upload", data, h)
        }
        check(upload(first, Data("not image".utf8)).status == 415, "上傳 magic 不符拒絕")
        check(upload(first, png, type: "application/octet-stream").status == 415, "上傳 MIME 白名單")
        check(upload(first, png, filename: "picture.exe").status == 415, "上傳副檔名白名單")
        let uploaded = upload(first, png); let uploadID = uploaded.object["id"] as? String ?? ""
        check(uploaded.status == 200 && UUID(uuidString: uploadID) != nil, "上傳回隨機 id")
        let stored = uploadDir.appendingPathComponent(uploadID + ".png")
        let attrs = try? FileManager.default.attributesOfItem(atPath: stored.path)
        check((attrs?[.posixPermissions] as? NSNumber)?.intValue == 0o600 && stored.deletingLastPathComponent().standardizedFileURL.path == uploadDir.standardizedFileURL.path && (try? Data(contentsOf: stored)) == png, "上傳只存在 uploadDir 且權限 0600")
        let sendBody = message(["text": "hi", "attachments": [uploadID]]), reuse = message(["text": "hi", "attachments": [uploadID]])
        check(request("POST", prefix + uuid + "/send", sendBody, headers(second)).status == 400, "跨裝置上傳 id 不可使用")
        check(request("POST", prefix + uuid + "/send", message(["text": "hi", "attachments": [uploadID,uploadID]]), headers(first)).status == 400, "同一次送出不可重複附件")
        check(request("POST", prefix + uuid + "/send", sendBody, headers(first)).status == 200 && !FileManager.default.fileExists(atPath: stored.path), "成功送出刪除上傳")
        check(request("POST", prefix + uuid + "/send", reuse, headers(first)).status == 400, "不可重用已送出的附件")
        let sends = backend.count
        check(request("POST", prefix + uuid + "/send", sendBody, headers(first)).status == 200 && backend.count == sends, "同一個編號再送一次：回成功但不重送")
        check(request("POST", prefix + uuid + "/send", encoded(["text": "hi"]), headers(first)).status == 400 && request("POST", prefix + uuid + "/send", encoded(["id": "x", "text": "hi"]), headers(first)).status == 400, "送出一定要有 UUID 編號")
        // 第一次還沒有結果（回覆斷在半路）就再試：排著等同一個結果，本體只收到一次
        backend.access { backend.holdSend = true }
        let slow = message(["text": "慢"])
        let before = backend.count, group = DispatchGroup()
        var statuses: [Int] = []; let statusLock = NSLock()
        for _ in 0..<3 { DispatchQueue.global().async(group: group) { let r = request("POST", prefix + uuid + "/send", slow, headers(first)); statusLock.lock(); statuses.append(r.status); statusLock.unlock() } }
        check(wait { backend.count == before + 1 }, "慢的那次已經到本體"); Thread.sleep(forTimeInterval: 0.2)
        backend.access { let p = backend.pending; backend.pending = nil; backend.holdSend = false; return p }?(nil)
        group.wait()
        check(statuses == [200, 200, 200] && backend.count == before + 1, "同時重試只送一次、三個都拿到結果")
        backend.sendFailure = "手機版不能送以 ! 或 / 開頭的訊息"
        let failed = request("POST", prefix + uuid + "/send", message(["text": "secret"]), headers(first))
        check(failed.status == 409 && failed.object["error"] as? String == "手機版不能送以 ! 或 / 開頭的訊息", "後端給的失敗原因傳到手機")
        backend.sendFailure = nil
        let again = message(["text": "失敗後重試"]); backend.sendFailure = "先失敗"
        let firstTry = request("POST", prefix + uuid + "/send", again, headers(first)); backend.sendFailure = nil
        check(firstTry.status == 409 && request("POST", prefix + uuid + "/send", again, headers(first)).status == 200, "失敗的編號可以再試")
        for _ in 0..<20 { check(upload(second, png).status == 200, "每裝置可保留 20 個上傳") }
        check(upload(second, png).status == 429, "第 21 個上傳拒絕")
        func openEvents(_ id: Identity, originHeader: Bool = true) -> (Int32, Reply) {
            let fd = connect(port); guard fd >= 0 else { return (-1, Reply(Data())) }
            var h = headers(id); if !originHeader { h.removeValue(forKey: "Origin") }
            _ = write(fd, wire("GET", "/api/events", Data(), h))
            return (fd, Reply(read(fd, untilHeaders: true).0))
        }
        var streams: [Int32] = []
        for index in 0..<3 { let (fd,r) = openEvents(first, originHeader: index != 0); streams.append(fd); check(r.status == 200, "每裝置 SSE 可開三條且可無 Origin") }
        let (extra, rejected) = openEvents(first); if extra >= 0 { Darwin.close(extra) }; check(rejected.status == 429, "第 4 條 SSE 拒絕")
        check(wait { backend.subscriptions == 3 }, "SSE 已訂閱")
        backend.emit(["type": "update", "conversation": uuid, "text": "event-test"])
        for fd in streams {
            let result = read(fd, seconds: 0.15)
            let text = String(decoding: result.0, as: UTF8.self)
            check(text.contains("event: update\n") && text.contains("data: ") && text.contains("event-test"), "SSE 事件與 JSON 轉發")
        }
        if let fd = streams.popLast() { Darwin.close(fd) }
        check(wait { backend.subscriptions == 2 }, "SSE 斷線 unsubscribe")
        check(request("POST", "/api/devices/revoke", encoded(["deviceId": first.device]), headers(second)).status == 200, "踢除裝置成功")
        check(request("GET", "/api/me", Data(), headers(first)).status == 401, "踢除後舊 cookie 立即失效")
        for fd in streams { check(read(fd, seconds: 1).1, "踢除後 SSE 立即關閉"); Darwin.close(fd) }
        check(wait { backend.subscriptions == 0 }, "踢除後取消所有訂閱")
        let (logoutFD, logoutSSE) = openEvents(second)
        check(logoutSSE.status == 200, "登出前 SSE")
        check(request("POST", "/api/logout", encoded([:]), headers(second)).status == 200, "登出成功")
        check(request("GET", "/api/me", Data(), headers(second)).status == 401, "登出 cookie 失效")
        if logoutFD >= 0 { check(read(logoutFD, seconds: 1).1, "登出關 SSE"); Darwin.close(logoutFD) }
        clock.advance(30); let third = identity(login())
        clock.advance(30); let fourth = identity(login())
        check(request("POST", "/api/devices/revoke-others", encoded([:]), headers(fourth)).status == 200, "撤銷其他裝置")
        check(request("GET", "/api/me", Data(), headers(third)).status == 401 && request("GET", "/api/me", Data(), headers(fourth)).status == 200, "撤銷其他裝置只保留目前 cookie")
        for i in 0..<6 { let r = login("wrong-password"); check(r.status == (i == 5 ? 429 : 401), "第 \(i + 1) 次錯誤的暴力防護"); if i == 5 { check(Int(r.headers["retry-after"] ?? "") ?? 0 > 0, "限速附 Retry-After") } }
        clock.advance(31)
        check(login().status == 200, "限速不會鎖死本人，過幾秒正確登入成功")
        // 每次推進時鐘，避免帳號層級節流掩蓋來源 IP 的獨立額度。
        func failedFrom(_ ip: String?) -> Reply {
            var h = ["Origin": origin]
            if let ip { h["CF-Connecting-IP"] = ip }
            return request("POST", "/api/login", encoded(["password": "wrong", "code": "000000", "deviceName": "wire"]), h)
        }
        clock.advance(901)
        for index in 0..<20 {
            clock.advance(11)
            check(failedFrom("203.0.113.7").status == (index == 19 ? 429 : 401), "真實 loopback 的 CF 來源第 \(index + 1) 次限速")
        }
        clock.advance(11)
        check(failedFrom("203.0.113.7").status == 429, "同 CF IP 保持鎖定")
        check(failedFrom("203.0.113.8").status == 401, "更換 CF IP 有獨立額度")
        for index in 0..<20 {
            clock.advance(11)
            check(failedFrom(nil).status == (index == 19 ? 429 : 401), "認不出來源的共用同一份名額，第 \(index + 1) 次")
        }
        clock.advance(11)
        check(failedFrom(nil).status == 429, "共用名額用完，要隔久一點")
        check(failedFrom("203.0.113.8").status == 401, "認得出來源的不受影響")
        clock.advance(46)
        check(failedFrom(nil).status == 429 && failedFrom("203.0.113.8").status == 429, "隔夠久可以再試一次，全域間隔照算")
        api.shutdown()
        check((try? FileManager.default.contentsOfDirectory(atPath: uploadDir.path).isEmpty) == true, "shutdown 刪除所有暫存上傳")
        check(backend.subscriptions == 0, "shutdown 取消所有訂閱")
        return failures
    }
}

final class RemoteAPITests: XCTestCase {
    func testAll() { XCTAssertEqual(RemoteAPIChecks.run(), []) }
}
