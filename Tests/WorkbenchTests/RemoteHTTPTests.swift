import XCTest
import Foundation
import Darwin
import Network
@testable import Workbench

enum RemoteHTTPChecks {
    private final class Observations {
        var uploadOK = false
        var uploadURL: URL?
        var loopback = false
        var duplicateHeader = false
        var queryOK = false
        var closed = 0
    }

    static func run() -> [String] {
        var failures: [String] = []
        func check(_ condition: Bool, _ message: String) { if !condition { failures.append(message) } }
        for (host, expected) in [("127.0.0.1", true), ("::1", true), ("::ffff:127.0.0.1", true), ("127.0.0.2", false), ("192.168.1.5", false), ("10.0.0.1", false), ("fe80::1", false)] {
            check(RemoteHTTPServer.isLoopbackHost(host) == expected, "對端位址判斷：" + host)
            check(RemoteHTTPServer.isLoopbackEndpoint(.hostPort(host: NWEndpoint.Host(host), port: 1234)) == expected, "對端 endpoint 判斷：" + host)
        }
        for host in ["127.0.0.1%lo0", "::1%lo0", "::ffff:127.0.0.1%lo0"] {
            check(RemoteHTTPServer.isLoopbackEndpoint(.hostPort(host: NWEndpoint.Host(host), port: 1234)), "附 lo0 介面的 loopback：" + host)
        }
        let old = (RemoteHTTPServer.headerTimeout, RemoteHTTPServer.bodyTimeout, RemoteHTTPServer.requestTimeout, RemoteHTTPServer.idleTimeout, RemoteHTTPServer.heartbeatInterval)
        RemoteHTTPServer.headerTimeout = 0.7
        RemoteHTTPServer.bodyTimeout = 0.3
        RemoteHTTPServer.requestTimeout = 1.2
        RemoteHTTPServer.idleTimeout = 0.5
        RemoteHTTPServer.heartbeatInterval = 0.15
        defer {
            RemoteHTTPServer.headerTimeout = old.0
            RemoteHTTPServer.bodyTimeout = old.1
            RemoteHTTPServer.requestTimeout = old.2
            RemoteHTTPServer.idleTimeout = old.3
            RemoteHTTPServer.heartbeatInterval = old.4
        }
        let queue = DispatchQueue(label: "remote-http-tests")
        let server = RemoteHTTPServer(port: 0, queue: queue)
        let observed = Observations()
        server.streamingUploads = ["POST /up": 100 * 1024]
        server.handler = { request, responder in
            observed.loopback = request.remoteIsLoopback
            switch request.path {
            case "/up":
                observed.uploadURL = request.bodyFile
                if let url = request.bodyFile, let data = try? Data(contentsOf: url),
                   let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
                   let mode = attrs[.posixPermissions] as? NSNumber {
                    observed.uploadOK = request.body.isEmpty && data == Data(repeating: 65, count: 50 * 1024) && mode.intValue & 0o777 == 0o600
                }
                responder.send(status: 200)
            case "/sse":
                let stream = responder.startSSE()
                stream.onClose = { observed.closed += 1 }
                stream.send(event: "update", data: "one\r\ntwo", id: "42")
            case "/hang": break
            case "/query":
                observed.queryOK = request.query == ["a": "最後", "b": "a b"]
                responder.send(status: 200)
            case "/headers":
                observed.duplicateHeader = request.headers["x-test"] == "last"
                responder.send(status: 200, headers: ["Content-Security-Policy": "default-src 'none'", "Connection": "keep-alive", "Content-Length": "999", "X-Bad": "x\r\ninjected: yes"])
                responder.send(status: 500)
            default:
                responder.sendJSON(status: 200, ["method": request.method, "body": String(data: request.body, encoding: .utf8) ?? ""])
            }
        }
        do { try server.start() } catch { return failures + ["啟動失敗：\(error)"] }
        defer { server.stop() }
        guard let port = server.boundPort else { return ["沒有 boundPort"] }
        check(server.isRunning, "啟動後 isRunning")

        func exchange(_ data: Data) -> String {
            let fd = connect(port)
            guard fd >= 0 else { failures.append("socket 連線失敗"); return "" }
            defer { Darwin.close(fd) }
            _ = write(fd, data)
            Darwin.shutdown(fd, SHUT_WR)
            return read(fd)
        }
        func raw(_ text: String) -> String { exchange(Data(text.utf8)) }
        func status(_ text: String, _ expected: Int, _ name: String) {
            check(text.hasPrefix("HTTP/1.1 \(expected) "), "\(name)：預期 \(expected)，收到 \(text.prefix(70))")
        }
        func get() -> String { raw("GET / HTTP/1.1\r\nHost: localhost\r\n\r\n") }
        status(get(), 200, "GET")
        status(raw("DELETE / HTTP/1.0\r\n\r\n"), 200, "DELETE 與 HTTP/1.0")
        let occupied = RemoteHTTPServer(port: port)
        do { try occupied.start(); failures.append("埠占用應丟錯") } catch { }
        occupied.stop()
        check(queue.sync { observed.loopback }, "loopback 位址")
        let json = raw("POST / HTTP/1.1\r\nHost: localhost\r\nContent-Length: 5\r\n\r\nhello")
        status(json, 200, "POST JSON")
        check(json.contains("application/json; charset=utf-8") && json.contains("no-store") && json.contains("hello"), "JSON 回應內容")
        for field in ["x-content-type-options: nosniff", "x-frame-options: DENY", "referrer-policy: no-referrer", "strict-transport-security: max-age=31536000", "cross-origin-resource-policy: same-origin", "content-security-policy: default-src 'self'", "connection: close"] {
            check(json.contains(field), "缺少安全標頭 \(field)")
        }
        let headers = raw("GET /headers HTTP/1.1\r\nHost: localhost\r\nX-Test: first\r\nX-Test: last\r\n\r\n")
        status(headers, 200, "回應只能一次")
        check(queue.sync { observed.duplicateHeader }, "一般重複標頭取最後值")
        check(headers.contains("content-security-policy: default-src 'none'") && headers.contains("content-length: 0") && !headers.contains("injected:"), "回應 framing 與標頭注入")
        for path in ["/a/../b", "/%2e%2e/x", "//x", "/a%2fb", "/a%2Fb", "/%00", "/%5c", "/%FF", "/%zz", "/a\\b"] {
            status(raw("GET \(path) HTTP/1.1\r\nHost: localhost\r\n\r\n"), 400, "路徑 \(path)")
        }
        status(raw("GET /\(String(repeating: "a", count: 4200)) HTTP/1.1\r\nHost: x\r\n\r\n"), 400, "超長請求行")
        status(raw("GET / HTTP/1.1\r\nHost: x\r\nX: \(String(repeating: "a", count: 17 * 1024))\r\n\r\n"), 400, "標頭大小")
        let many = (0..<64).map { "X-\($0): a\r\n" }.joined()
        status(raw("GET / HTTP/1.1\r\nHost: x\r\n\(many)\r\n"), 400, "65 個標頭")
        var large = Data("POST / HTTP/1.1\r\nHost: x\r\nContent-Length: 2097152\r\n\r\n".utf8)
        large.append(Data(repeating: 65, count: 2 * 1024 * 1024))
        status(exchange(large), 413, "一般內文上限")
        // 只送標頭也應立刻拒絕，不等巨大內文。
        status(raw("POST / HTTP/1.1\r\nHost: x\r\nContent-Length: 2097152\r\n\r\n"), 413, "內文預先拒絕")
        var upload = Data("POST /up HTTP/1.1\r\nHost: x\r\nContent-Length: 51200\r\n\r\n".utf8)
        upload.append(Data(repeating: 65, count: 50 * 1024))
        status(exchange(upload), 200, "串流上傳")
        let uploadResult = queue.sync { (observed.uploadOK, observed.uploadURL) }
        check(uploadResult.0, "上傳內容、空 body、0600")
        if let url = uploadResult.1 { check(!FileManager.default.fileExists(atPath: url.path), "成功回應後刪上傳檔") }
        let before = temporaryUploads()
        server.preflight = { _, _, _, _ in 401 }
        let denied = connect(port)
        if denied >= 0 {
            _ = write(denied, Data("POST /up HTTP/1.1\r\nHost: x\r\nContent-Length: 26214400\r\n\r\n".utf8))
            status(read(denied), 401, "preflight 在內文與大小判斷前拒絕")
            Darwin.close(denied)
            check(temporaryUploads() == before, "preflight 不建立上傳暫存檔")
        } else { failures.append("preflight socket 失敗") }
        server.preflight = nil

        var oversized = Data("POST /up HTTP/1.1\r\nHost: x\r\nContent-Length: 204800\r\n\r\n".utf8)
        oversized.append(Data(repeating: 65, count: 200 * 1024))
        status(exchange(oversized), 413, "串流上限")
        check(temporaryUploads() == before, "超限沒有殘留暫存檔")
        _ = raw("POST /up HTTP/1.1\r\nHost: x\r\nContent-Length: 500\r\n\r\na")
        check(temporaryUploads() == before, "中斷上傳刪暫存檔")
        status(raw("POST / HTTP/1.1\r\nHost: x\r\n\r\n"), 411, "POST 缺長度")
        status(raw("POST / HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n"), 501, "Transfer-Encoding")
        status(raw("POST / HTTP/1.1\r\nHost: x\r\nContent-Length: 0\r\nExpect: 100-continue\r\n\r\n"), 417, "Expect")
        status(raw("GET / HTTP/2.0\r\nHost: x\r\n\r\n"), 505, "HTTP 版本")
        status(raw("PUT / HTTP/1.1\r\nHost: x\r\n\r\n"), 405, "不允許的方法")
        for length in ["-1", "abc", "99999999999999999999", "1\r\nContent-Length: 1"] {
            status(raw("POST / HTTP/1.1\r\nHost: x\r\nContent-Length: \(length)\r\n\r\n"), 400, "非法 Content-Length")
        }
        status(raw("GET / HTTP/1.1\r\nHost: x\r\nHost: y\r\n\r\n"), 400, "重複 Host")
        for malformed in ["GET\r\n\r\n", String(repeating: "\r\n", count: 100), "GET / HTTP/1.1\r\nHost: x\r\nX: \0\r\n\r\n"] {
            let response = raw(malformed)
            check(response.isEmpty || response.hasPrefix("HTTP/1.1 400 "), "畸形輸入安全拒絕")
        }
        status(raw("GET /query?a=first&a=%E6%9C%80%E5%BE%8C&b=a%20b HTTP/1.1\r\nHost: x\r\n\r\n"), 200, "query")
        check(queue.sync { observed.queryOK }, "query 解碼、重複鍵")
        for query in [(0..<33).map { "a\($0)=b" }.joined(separator: "&"), "a=" + String(repeating: "a", count: 2049), "a=%FF", "a=%Q0"] {
            status(raw("GET /?\(query) HTTP/1.1\r\nHost: x\r\n\r\n"), 400, "query 限制")
        }
        let pipelined = raw("GET / HTTP/1.1\r\nHost: x\r\n\r\nGET / HTTP/1.1\r\nHost: x\r\n\r\n")
        check(pipelined.components(separatedBy: "HTTP/1.1 ").count == 2, "只回應第一個請求")
        var seed: UInt64 = 0xC0DE2026
        for index in 0..<200 {
            var bytes = Data([0])
            for _ in 0..<(index * 17 % 400) {
                seed = seed &* 6364136223846793005 &+ 1
                bytes.append(UInt8(truncatingIfNeeded: seed >> 32))
            }
            let response = exchange(bytes)
            check(response.isEmpty || response.hasPrefix("HTTP/1.1 400 "), "亂資料 \(index) 拒絕")
            status(get(), 200, "亂資料 \(index) 後仍可服務")
        }
        let partial = connect(port)
        if partial >= 0 {
            _ = write(partial, Data("GET / HTTP/1.1\r\nHost:".utf8))
            status(get(), 200, "半截請求不阻塞其他連線")
            status(read(partial), 408, "標頭逾時")
            Darwin.close(partial)
        } else { failures.append("半截測試連線失敗") }
        let stalled = connect(port)
        if stalled >= 0 {
            _ = write(stalled, Data("POST /up HTTP/1.1\r\nHost: x\r\nContent-Length: 100\r\n\r\na".utf8))
            status(read(stalled), 408, "內文進展逾時")
            Darwin.close(stalled)
            check(temporaryUploads() == before, "內文逾時刪檔")
        }
        let progressing = connect(port)
        if progressing >= 0 {
            _ = write(progressing, Data("POST / HTTP/1.1\r\nHost: x\r\nContent-Length: 4\r\n\r\n".utf8))
            for _ in 0..<4 {
                Thread.sleep(forTimeInterval: 0.15)
                _ = write(progressing, Data([65]))
            }
            status(read(progressing), 200, "內文每次進展重設時限")
            Darwin.close(progressing)
        }
        let slow = connect(port)
        if slow >= 0 {
            _ = write(slow, Data("POST /up HTTP/1.1\r\nHost: x\r\nContent-Length: 100\r\n\r\n".utf8))
            for _ in 0..<9 {
                Thread.sleep(forTimeInterval: 0.15)
                _ = write(slow, Data([65]))
            }
            status(read(slow), 504, "持續進展仍受整體時限限制")
            Darwin.close(slow)
            check(temporaryUploads() == before, "整體逾時刪檔")
        }
        status(raw("GET /hang HTTP/1.1\r\nHost: x\r\n\r\n"), 504, "handler 未回應")
        let idle = connect(port)
        if idle >= 0 { check(read(idle).isEmpty, "閒置關閉"); Darwin.close(idle) }
        let sse = connect(port)
        if sse >= 0 {
            _ = write(sse, Data("GET /sse HTTP/1.1\r\nHost: x\r\n\r\n".utf8))
            let events = read(sse, until: "event: ping\ndata: 1\n\n")
            status(events, 200, "SSE")
            check(events.contains("event: update\nid: 42\ndata: one\ndata: two\n\n") && events.contains("event: ping\ndata: 1\n\n"), "SSE 事件、換行、心跳")
            Darwin.shutdown(sse, SHUT_RDWR)
            Darwin.close(sse)
            let deadline = Date().addingTimeInterval(2)
            while queue.sync(execute: { observed.closed }) == 0 && Date() < deadline { Thread.sleep(forTimeInterval: 0.01) }
            check(queue.sync { observed.closed } == 1, "SSE 斷線 onClose 一次")
        } else { failures.append("SSE 連線失敗") }
        // 上限測試使用較長時限，避免慢速測試機先把閒置連線清掉。
        server.stop()
        RemoteHTTPServer.headerTimeout = 10
        RemoteHTTPServer.idleTimeout = 15
        RemoteHTTPServer.requestTimeout = 120
        let cappedQueue = DispatchQueue(label: "remote-http-tests-cap")
        let capped = RemoteHTTPServer(port: 0, queue: cappedQueue)
        let capObserved = Observations()
        capped.handler = { _, responder in
            let stream = responder.startSSE()
            stream.onClose = { capObserved.closed += 1 }
        }
        do {
            try capped.start()
            if let cappedPort = capped.boundPort {
                var sockets: [Int32] = []
                for _ in 0..<70 { sockets.append(connect(cappedPort)) }
                for fd in sockets.dropFirst(64) where fd >= 0 {
                    let response = read(fd)
                    check(response.isEmpty || response.hasPrefix("HTTP/1.1 503 "), "第 65 條起拒絕")
                }
                for fd in sockets where fd >= 0 { Darwin.close(fd) }
                capped.stop()
                try capped.start()
                if let streamPort = capped.boundPort {
                    var streams: [Int32] = []
                    for index in 0..<17 {
                        let fd = connect(streamPort)
                        if fd >= 0 {
                            streams.append(fd)
                            _ = write(fd, Data("GET / HTTP/1.1\r\nHost: x\r\n\r\n".utf8))
                            status(read(fd, until: "\r\n\r\n"), index < 16 ? 200 : 503, "SSE 上限 \(index)")
                        } else { failures.append("SSE 上限連線失敗") }
                    }
                    capped.stop()
                    check(cappedQueue.sync { capObserved.closed } == 16, "stop 對所有 SSE 各呼叫一次 onClose")
                    capped.stop()
                    check(cappedQueue.sync { capObserved.closed } == 16, "重複 stop 不重複通知")
                    for fd in streams { Darwin.close(fd) }
                    var refused = false
                    let deadline = Date().addingTimeInterval(2)
                    repeat {
                        let fd = connect(streamPort)
                        if fd < 0 { refused = true; break }
                        Darwin.close(fd)
                        Thread.sleep(forTimeInterval: 0.01)
                    } while Date() < deadline
                    check(refused, "stop 後埠不接受連線")
                }
            }
        } catch { failures.append("上限測試啟動失敗：\(error)") }
        capped.stop()
        check(!server.isRunning && server.boundPort == nil, "stop 狀態")
        return failures
    }

    private static func temporaryUploads() -> Set<String> {
        Set(((try? FileManager.default.contentsOfDirectory(atPath: FileManager.default.temporaryDirectory.path)) ?? []).filter { $0.hasPrefix("remote-http-") })
    }

    private static func connect(_ port: UInt16) -> Int32 {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return -1 }
        var timeout = timeval(tv_sec: 5, tv_usec: 0)
        var one: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        _ = setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let result = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard result == 0 else { Darwin.close(fd); return -1 }
        return fd
    }

    private static func write(_ fd: Int32, _ data: Data) -> Bool {
        data.withUnsafeBytes { bytes in
            guard let base = bytes.baseAddress else { return true }
            var offset = 0
            while offset < bytes.count {
                let n = Darwin.send(fd, base.advanced(by: offset), bytes.count - offset, 0)
                if n < 0 && errno == EINTR { continue }
                guard n > 0 else { return false }
                offset += n
            }
            return true
        }
    }

    private static func read(_ fd: Int32, until marker: String? = nil) -> String {
        var result = Data()
        var buffer = [UInt8](repeating: 0, count: 16_384)
        while result.count < 2 * 1024 * 1024 {
            let n = Darwin.recv(fd, &buffer, buffer.count, 0)
            if n < 0 && errno == EINTR { continue }
            guard n > 0 else { break }
            result.append(contentsOf: buffer.prefix(n))
            if let marker, result.range(of: Data(marker.utf8)) != nil { break }
        }
        return String(data: result, encoding: .utf8) ?? ""
    }
}

final class RemoteHTTPTests: XCTestCase {
    func testAll() { XCTAssertEqual(RemoteHTTPChecks.run(), []) }
}
