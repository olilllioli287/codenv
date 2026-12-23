import Foundation
import Network
import Darwin

struct HTTPRequest {
    let method: String
    let path: String
    let query: [String: String]
    let headers: [String: String]
    let body: Data
    let bodyFile: URL?
    let remoteIsLoopback: Bool
}

final class HTTPResponder {
    private weak var client: RemoteHTTPClient?
    fileprivate init(_ client: RemoteHTTPClient) { self.client = client }

    func send(status: Int, headers: [String: String] = [:], body: Data = Data()) {
        guard let client else { return }
        client.server?.perform { client.reply(status, headers: headers, body: body) }
    }

    func sendJSON(status: Int, _ object: Any) {
        guard JSONSerialization.isValidJSONObject([object]),
              let data = try? JSONSerialization.data(withJSONObject: object, options: [.fragmentsAllowed]) else {
            send(status: 500)
            return
        }
        send(status: status, headers: ["Content-Type": "application/json; charset=utf-8", "Cache-Control": "no-store"], body: data)
    }

    func startSSE(headers: [String: String] = [:]) -> SSEStream {
        guard let client, let server = client.server else { return SSEStream(client: nil) }
        return server.perform { client.beginSSE(headers) }
    }
}

final class SSEStream {
    private weak var client: RemoteHTTPClient?
    private let owner: RemoteHTTPServer?
    private var closed = false
    private var callback: (() -> Void)?
    private var notified = false

    fileprivate init(client: RemoteHTTPClient?) {
        self.client = client
        owner = client?.server
        closed = client == nil
    }

    /// 沒有真的接上連線（SSE 總額滿了回 503、連線已斷）就是 false：呼叫端不要為它註冊訂閱
    var isOpen: Bool { guard let owner else { return false }; return owner.perform { client != nil && !closed } }

    var onClose: (() -> Void)? {
        get { guard let owner else { return nil }; return owner.perform { callback } }
        set {
            guard let owner else { return }
            owner.perform {
                callback = newValue
                notifyClose()
            }
        }
    }

    func send(event: String?, data: String, id: String? = nil) {
        owner?.later { [self] in
            guard !closed else { return }
            var text = ""
            // 欄位不能插入新行，避免偽造另一個事件。
            if let event, !event.contains(where: { $0 == "\r" || $0 == "\n" || $0 == "\0" }) { text += "event: \(event)\n" }
            if let id, !id.contains(where: { $0 == "\r" || $0 == "\n" || $0 == "\0" }) { text += "id: \(id)\n" }
            let normalized = data.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
            for line in normalized.components(separatedBy: "\n") { text += "data: \(line)\n" }
            client?.writeStream(Data((text + "\n").utf8))
        }
    }

    func close() { owner?.perform { client?.finish() } }
    fileprivate func disconnected() { closed = true; notifyClose() }
    private func notifyClose() {
        guard closed, !notified, let callback else { return }
        notified = true
        self.callback = nil
        callback()
    }
}

final class RemoteHTTPServer {
    // 測試只在啟動前調整；每個實例保留自己的時限。
    static var headerTimeout: TimeInterval = 10
    static var bodyTimeout: TimeInterval = 30
    static var requestTimeout: TimeInterval = 120
    static var idleTimeout: TimeInterval = 15
    static var heartbeatInterval: TimeInterval = 20

    fileprivate let queue: DispatchQueue
    private let key = DispatchSpecificKey<UInt8>()
    private let port: UInt16
    private var listener: NWListener?
    private var running = false
    private var actualPort: UInt16?
    private var entry: ((HTTPRequest, HTTPResponder) -> Void)?
    var preflight: ((_ method: String, _ path: String, _ headers: [String: String], _ remoteIsLoopback: Bool) -> Int?)? {
        get { perform { admission } }
        set { perform { admission = newValue } }
    }
    private var admission: ((String, String, [String: String], Bool) -> Int?)?
    private var rejection: ((Int, HTTPResponder) -> Void)?
    var preflightRejection: ((Int, HTTPResponder) -> Void)? {
        get { perform { rejection } }
        set { perform { rejection = newValue } }
    }
    private var uploads: [String: Int] = [:]
    fileprivate var clients: [UUID: RemoteHTTPClient] = [:]
    fileprivate let headerLimit = RemoteHTTPServer.headerTimeout
    fileprivate let bodyLimit = RemoteHTTPServer.bodyTimeout
    fileprivate let requestLimit = RemoteHTTPServer.requestTimeout
    fileprivate let idleLimit = RemoteHTTPServer.idleTimeout
    fileprivate let heartbeat = RemoteHTTPServer.heartbeatInterval

    init(port: UInt16, queue: DispatchQueue = DispatchQueue(label: "remote-http")) {
        self.port = port
        self.queue = queue
        queue.setSpecific(key: key, value: 1)
    }

    /// 不等：推播從主執行緒來，不能被這條 queue 上的工作卡住。順序不變
    fileprivate func later(_ work: @escaping () -> Void) {
        if DispatchQueue.getSpecific(key: key) != nil { work() } else { queue.async(execute: work) }
    }
    fileprivate func perform<T>(_ work: () throws -> T) rethrows -> T {
        if DispatchQueue.getSpecific(key: key) != nil { return try work() }
        return try queue.sync(execute: work)
    }

    var handler: ((HTTPRequest, HTTPResponder) -> Void)? {
        get { perform { entry } }
        set { perform { entry = newValue } }
    }
    var streamingUploads: [String: Int] {
        get { perform { uploads } }
        set { perform { uploads = newValue } }
    }
    /// 一般請求的內文上限（上傳另外設）；看標頭就先擋，不等內文進來
    var maxBody: Int {
        get { perform { bodyMax } }
        set { perform { bodyMax = newValue } }
    }
    fileprivate var bodyMax = 1_048_576
    var activeConnectionCount: Int { perform { clients.count } }
    var isRunning: Bool { perform { running } }
    var boundPort: UInt16? { perform { actualPort } }

    func start() throws {
        // 等待 ready 才能可靠回報綁定失敗；不可阻塞 listener 自己的 queue。
        guard DispatchQueue.getSpecific(key: key) == nil else { throw POSIXError(.EDEADLK) }
        let ready = DispatchSemaphore(value: 0)
        let candidate: NWListener? = try perform {
            if listener != nil { return nil }
            let params = NWParameters.tcp
            guard let endpointPort = NWEndpoint.Port(rawValue: port) else { throw POSIXError(.EINVAL) }
            params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: endpointPort)
            let candidate = try NWListener(using: params)
            listener = candidate
            candidate.newConnectionHandler = { [weak self] connection in self?.accept(connection) }
            candidate.stateUpdateHandler = { [weak self, weak candidate] state in
                guard let self, let candidate, self.listener === candidate else { ready.signal(); return }
                switch state {
                case .ready:
                    self.actualPort = candidate.port?.rawValue
                    self.running = true
                    ready.signal()
                case .failed, .cancelled:
                    self.running = false
                    ready.signal()
                default: break
                }
            }
            candidate.start(queue: queue)
            return candidate
        }
        guard let candidate else { return }
        let result = ready.wait(timeout: .now() + 10)
        try perform {
            guard result == .success, running, listener === candidate else {
                if listener === candidate { stop() }
                throw POSIXError(.EADDRINUSE)
            }
        }
    }

    func stop() {
        perform {
            listener?.stateUpdateHandler = nil
            listener?.newConnectionHandler = nil
            listener?.cancel()
            listener = nil
            running = false
            actualPort = nil
            for client in Array(clients.values) { client.finish() }
        }
    }

    static func isLoopbackHost(_ host: String) -> Bool {
        var v4 = in_addr(), v6 = in6_addr()
        if inet_pton(AF_INET, host, &v4) == 1 { return v4.s_addr == inet_addr("127.0.0.1") }
        guard inet_pton(AF_INET6, host, &v6) == 1 else { return false }
        let bytes = withUnsafeBytes(of: &v6) { Array($0) }
        return isLoopbackAddress(Data(bytes))
    }
    private static func isLoopbackAddress(_ bytes: Data) -> Bool {
        bytes == Data([127, 0, 0, 1]) || bytes == Data(Array(repeating: 0, count: 15) + [1]) ||
            bytes == Data(Array(repeating: 0, count: 10) + [255, 255, 127, 0, 0, 1])
    }
    static func isLoopbackEndpoint(_ endpoint: NWEndpoint) -> Bool {
        guard case .hostPort(let host, _) = endpoint else { return false }
        switch host {
        // 位址可能附帶 lo0 介面；只比較原始 IP，避免把真實本機連線誤拒。
        case .ipv4(let address): return isLoopbackAddress(address.rawValue)
        case .ipv6(let address): return isLoopbackAddress(address.rawValue)
        default: return false
        }
    }
    fileprivate func unauthenticatedCount(excluding id: UUID) -> Int {
        clients.values.filter { $0.id != id && !$0.authenticated && !$0.admissionProbe }.count
    }
    fileprivate var admittedCount: Int { clients.values.filter { !$0.admissionProbe }.count }
    private func accept(_ connection: NWConnection) {
        guard running, Self.isLoopbackEndpoint(connection.endpoint) else { connection.cancel(); return }
        // 未登入的額滿之後，新連線先當「探測」：短時間內交出有效登入的標頭才轉正。探測另算名額、滿了請最舊的讓位，
        // 所以不送資料或很慢的陌生連線擠不掉已登入的
        let probe = admission != nil && unauthenticatedCount(excluding: UUID()) >= 8
        if probe {
            let probes = clients.values.filter(\.admissionProbe)
            if probes.count >= 16 { probes.min { $0.started < $1.started }?.finish() }
        } else if admittedCount >= 64 {
            // 不保留超額連線，避免拒絕回應本身成為資源耗盡入口。
            connection.start(queue: queue)
            connection.send(content: RemoteHTTPClient.response(503, headers: [:], body: Data("Unavailable\n".utf8)), completion: .contentProcessed { _ in connection.cancel() })
            queue.asyncAfter(deadline: .now() + 1) { connection.cancel() }
            return
        }
        let client = RemoteHTTPClient(connection, server: self)
        client.admissionProbe = probe
        clients[client.id] = client
        client.start()
    }
}

fileprivate final class RemoteHTTPClient {
    enum Phase { case headers, body, handler, writing, sse, closed }
    let id = UUID()
    weak var server: RemoteHTTPServer?
    private let connection: NWConnection
    fileprivate var authenticated = false
    fileprivate var admissionProbe = false
    private var phase = Phase.headers
    private var buffer = Data()
    private var body = Data()
    private var expected = 0
    private var received = 0
    private var request: HTTPRequest?
    private var file: URL?
    private var fileFD: Int32 = -1
    private var timer: DispatchSourceTimer?
    fileprivate let started = ProcessInfo.processInfo.systemUptime
    private var progress = ProcessInfo.processInfo.systemUptime
    private var lastPing = ProcessInfo.processInfo.systemUptime
    private var pendingBytes = 0
    private(set) var stream: SSEStream?

    init(_ connection: NWConnection, server: RemoteHTTPServer) { self.connection = connection; self.server = server }

    func start() {
        guard let server else { return }
        connection.stateUpdateHandler = { [weak self] state in
            switch state { case .failed, .cancelled: self?.finish(); default: break }
        }
        connection.start(queue: server.queue)
        let timer = DispatchSource.makeTimerSource(queue: server.queue)
        timer.schedule(deadline: .now() + 0.05, repeating: 0.05)
        timer.setEventHandler { [weak self] in self?.tick() }
        self.timer = timer
        timer.resume()
        receive()
    }

    private func tick() {
        guard let server, phase != .closed else { return }
        let now = ProcessInfo.processInfo.systemUptime
        // 探測名額不能被完全不送資料的連線占住。
        if admissionProbe && now - started >= 0.25 { reply(503); return }
        if phase == .sse {
            if now - lastPing >= server.heartbeat { lastPing = now; writeStream(Data("event: ping\ndata: 1\n\n".utf8)) }   // 具名事件：註解行 EventSource 的 JS 聽不到，前端看門狗會以為斷線
            return
        }
        if now - started >= server.requestLimit {
            if phase == .writing { finish() } else { reply(504) }
        } else if phase == .headers && now - started >= server.headerLimit {
            reply(408)
        } else if phase == .body && !authenticated && server.preflight != nil && now - started >= server.headerLimit {
            reply(408)      // 還沒登入的（登入表單很小）不給慢慢送
        } else if phase == .body && now - progress >= server.bodyLimit {
            reply(408)
        } else if phase == .headers && buffer.isEmpty && now - progress >= server.idleLimit {
            finish()
        }
    }

    private func receive() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { [weak self] data, _, complete, error in
            guard let self, self.phase != .closed else { return }
            if let data, !data.isEmpty {
                self.progress = ProcessInfo.processInfo.systemUptime
                switch self.phase {
                case .headers: self.buffer.append(data); self.parseHeaders()
                case .body: self.consume(data)
                case .sse: self.finish() // SSE 是單向通道。
                default: break // 每條連線只處理第一個請求。
                }
            }
            if error != nil { self.finish(); return }
            if complete {
                if self.phase == .headers || self.phase == .body || self.phase == .sse { self.finish() }
                return
            }
            if self.phase != .closed && self.phase != .writing { self.receive() }
        }
    }

    private static func token(_ text: String) -> Bool {
        !text.isEmpty && text.utf8.allSatisfy { (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || "!#$%&'*+-.^_`|~".utf8.contains($0) }
    }

    private func parseHeaders() {
        let delimiter = Data([13, 10, 13, 10])
        let end = buffer.range(of: delimiter)
        let headSize = end?.upperBound ?? buffer.count
        if let line = buffer.range(of: Data([13, 10])) {
            guard line.lowerBound <= 4096 else { reply(400); return }
        } else if buffer.count > 4096 { reply(400); return }
        guard headSize <= 16_384 else { reply(400); return }
        guard let end else { return }      // 標頭可能分好幾包到；探測的期限由 tick 管
        let head = buffer.subdata(in: 0..<end.lowerBound)
        guard head.allSatisfy({ $0 == 13 || $0 == 10 || (32...126).contains($0) }),
              let text = String(data: head, encoding: .utf8) else { reply(400); return }
        var lines = text.components(separatedBy: "\r\n")
        guard let first = lines.first else { reply(400); return }
        lines.removeFirst()
        let words = first.components(separatedBy: " ")
        guard words.count == 3, let method = words.first, let target = words.dropFirst().first,
              let version = words.last, Self.token(method), !target.isEmpty else { reply(400); return }
        guard version == "HTTP/1.1" || version == "HTTP/1.0" else { reply(505); return }
        guard lines.count <= 64 else { reply(400); return }
        var headers: [String: String] = [:]
        for line in lines {
            guard let colon = line.firstIndex(of: ":") else { reply(400); return }
            let name = String(line[..<colon]).lowercased()
            let raw = line[line.index(after: colon)...]
            guard Self.token(name), !raw.contains("\r"), !raw.contains("\n") else { reply(400); return }
            if (name == "content-length" || name == "host"), headers[name] != nil { reply(400); return }
            headers[name] = raw.trimmingCharacters(in: .whitespaces)
        }
        if version == "HTTP/1.1", headers["host", default: ""].isEmpty { reply(400); return }
        guard let (path, query) = Self.target(target) else { reply(400); return }
        if headers["transfer-encoding"] != nil { reply(501); return }
        if headers["expect"] != nil { reply(417); return }
        if let length = headers["content-length"] {
            guard !length.isEmpty, length.utf8.allSatisfy({ (48...57).contains($0) }), let value = Int(length) else { reply(400); return }
            expected = value
        } else if method == "POST" { reply(411); return }
        guard ["GET", "POST", "DELETE"].contains(method) else { reply(405, headers: ["Allow": "GET, POST, DELETE"]); return }
        guard let server else { finish(); return }
        let loopback = RemoteHTTPServer.isLoopbackEndpoint(connection.endpoint)
        if let status = server.preflight?(method, path, headers, loopback) {
            if let reject = server.preflightRejection { phase = .handler; reject(status, HTTPResponder(self)) }
            else { reply(status, headers: ["Cache-Control": "no-store"]) }
            return
        }
        // 只有受 session 保護的 API 通過 preflight 才能退出未驗證額度。
        authenticated = server.preflight != nil && path.hasPrefix("/api/") && path != "/api/login"
        if server.preflight != nil && !authenticated && server.unauthenticatedCount(excluding: id) >= 8 { reply(503); return }
        if admissionProbe && server.admittedCount >= 64 { reply(503); return }
        admissionProbe = false
        if method == "GET" && expected > 0 { reply(400); return }
        let uploadLimit = server.streamingUploads["\(method) \(path)"]
        let limit = uploadLimit ?? server.bodyMax
        guard limit >= 0, expected <= limit else { reply(413); return }
        if uploadLimit != nil {
            // O_EXCL 與 0600 避免暫存檔被替換或讓其他使用者讀取。
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("remote-http-\(UUID().uuidString)")
            let fd = Darwin.open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, mode_t(0o600))
            guard fd >= 0 else { reply(500); return }
            file = url
            fileFD = fd
        }
        request = HTTPRequest(method: method, path: path, query: query, headers: headers, body: Data(), bodyFile: file, remoteIsLoopback: loopback)
        let remainder = buffer.subdata(in: end.upperBound..<buffer.count)
        buffer = Data()
        phase = .body
        consume(remainder)
    }

    private static func target(_ raw: String) -> (String, [String: String])? {
        guard raw.hasPrefix("/"), !raw.contains("#") else { return nil }
        let pieces = raw.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)
        guard let encoded = pieces.first, !encoded.lowercased().contains("%2f"),
              let path = decode(String(encoded)), !path.contains(".."), !path.contains("//"),
              !path.contains("\0"), !path.contains("\\"),
              !path.unicodeScalars.contains(where: { $0.value < 32 || $0.value == 127 }) else { return nil }
        var query: [String: String] = [:]
        if let rawQuery = pieces.dropFirst().first, !rawQuery.isEmpty {
            let pairs = rawQuery.split(separator: "&", omittingEmptySubsequences: false)
            guard pairs.count <= 32 else { return nil }
            for pair in pairs {
                let fields = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                guard let keyPart = fields.first, let key = decode(String(keyPart)),
                      let value = decode(fields.dropFirst().first.map(String.init) ?? ""), value.utf8.count <= 2048,
                      !key.contains("\0"), !value.contains("\0") else { return nil }
                query[key] = value
            }
        }
        return (path, query)
    }

    private static func decode(_ text: String) -> String? {
        // removingPercentEncoding 同時驗證逸出序列與 UTF-8。
        text.removingPercentEncoding
    }

    private func consume(_ data: Data) {
        guard phase == .body else { return }
        let count = min(data.count, expected - received)
        let chunk = data.prefix(count)
        if fileFD >= 0 {
            let success = chunk.withUnsafeBytes { bytes -> Bool in
                guard let base = bytes.baseAddress else { return true }
                var offset = 0
                while offset < bytes.count {
                    let n = Darwin.write(fileFD, base.advanced(by: offset), bytes.count - offset)
                    if n < 0 && errno == EINTR { continue }
                    guard n > 0 else { return false }
                    offset += n
                }
                return true
            }
            guard success else { reply(500); return }
        } else { body.append(contentsOf: chunk) }
        received += count
        guard received == expected, let request, let server else { return }
        closeFile()
        phase = .handler
        let complete = HTTPRequest(method: request.method, path: request.path, query: request.query, headers: request.headers, body: body, bodyFile: file, remoteIsLoopback: request.remoteIsLoopback)
        self.request = nil
        body = Data()
        if let handler = server.handler { handler(complete, HTTPResponder(self)) }
        else { reply(404) }
    }

    static func response(_ status: Int, headers: [String: String], body: Data, sse: Bool = false) -> Data {
        let reasons = [200: "OK", 201: "Created", 204: "No Content", 400: "Bad Request", 404: "Not Found", 405: "Method Not Allowed", 408: "Request Timeout", 411: "Length Required", 413: "Content Too Large", 417: "Expectation Failed", 500: "Internal Server Error", 501: "Not Implemented", 503: "Service Unavailable", 504: "Gateway Timeout", 505: "HTTP Version Not Supported"]
        var fields = ["x-content-type-options": "nosniff", "x-frame-options": "DENY", "referrer-policy": "no-referrer", "strict-transport-security": "max-age=31536000", "cross-origin-resource-policy": "same-origin", "content-security-policy": "default-src 'self'; img-src 'self' data: blob:; style-src 'self' 'unsafe-inline'; script-src 'self'; connect-src 'self'; frame-ancestors 'none'; base-uri 'none'; form-action 'self'", "content-type": "text/plain; charset=utf-8"]
        for (key, value) in headers where token(key) && value.utf8.allSatisfy({ (32...126).contains($0) }) {
            fields[key.lowercased()] = value
        }
        // framing 由伺服器決定，避免 handler 意外產生歧義。
        fields.removeValue(forKey: "transfer-encoding")
        fields["connection"] = "close"
        fields["content-length"] = sse ? nil : String(body.count)
        if sse { fields["content-type"] = "text/event-stream"; fields["cache-control"] = "no-store" }
        let safeStatus = (100...599).contains(status) ? status : 500
        var text = "HTTP/1.1 \(safeStatus) \(reasons[safeStatus] ?? "Response")\r\n"
        for key in fields.keys.sorted() { if let value = fields[key] { text += "\(key): \(value)\r\n" } }
        var result = Data((text + "\r\n").utf8)
        result.append(body)
        return result
    }

    func reply(_ status: Int, headers: [String: String] = [:], body: Data = Data()) {
        guard phase != .writing, phase != .closed, phase != .sse else { return }
        phase = .writing
        cleanupFile()
        let payload = body.isEmpty && status >= 400 ? Data("Request failed\n".utf8) : body
        connection.send(content: Self.response(status, headers: headers, body: payload), completion: .contentProcessed { [weak self] _ in self?.finish() })
    }

    func beginSSE(_ headers: [String: String]) -> SSEStream {
        guard phase == .handler, let server else { return SSEStream(client: nil) }
        guard server.clients.values.filter({ $0.stream != nil }).count < 16 else {
            reply(503)
            return SSEStream(client: nil)
        }
        phase = .sse
        cleanupFile()
        let stream = SSEStream(client: self)
        self.stream = stream
        lastPing = ProcessInfo.processInfo.systemUptime
        writeStream(Self.response(200, headers: headers, body: Data(), sse: true))
        return stream
    }

    func writeStream(_ data: Data) {
        guard phase == .sse else { return }
        // 慢速讀者也不能讓待送資料無限累積。
        guard data.count <= 1_048_576 - pendingBytes else { finish(); return }
        pendingBytes += data.count
        connection.send(content: data, completion: .contentProcessed { [weak self] error in
            guard let self else { return }
            self.pendingBytes -= data.count
            if error != nil { self.finish() }
        })
    }

    private func closeFile() { if fileFD >= 0 { Darwin.close(fileFD); fileFD = -1 } }
    private func cleanupFile() { closeFile(); if let file { try? FileManager.default.removeItem(at: file) }; file = nil }
    func finish() {
        guard phase != .closed else { return }
        phase = .closed
        timer?.cancel()
        timer = nil
        cleanupFile()
        connection.stateUpdateHandler = nil
        connection.cancel()
        server?.clients.removeValue(forKey: id)
        let stream = self.stream
        self.stream = nil
        stream?.disconnected()
    }
}
