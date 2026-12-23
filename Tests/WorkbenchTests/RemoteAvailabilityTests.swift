import XCTest
@testable import Workbench

/// 公版沒有手機版。這個檔跟著公版走，所以不能用到 Resources/remote
final class RemoteAvailabilityTests: XCTestCase {
    private let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    private var root: URL!
    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("remote-available-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }
    override func tearDown() { try? FileManager.default.removeItem(at: root) }

    /// 私人版有、公版沒有（同一題在兩邊都跑）
    func testOnlyThePrivateEditionHasPhone() throws {
        let info = try XCTUnwrap(NSDictionary(contentsOf: repo.appendingPathComponent("Info.plist")))
        let isPublic = info["CodenvEdition"] as? String == "public"
        XCTAssertEqual(RemoteService.available, !isPublic)
        XCTAssertEqual(FileManager.default.fileExists(atPath: repo.appendingPathComponent("Resources/remote").path), !isPublic, "公版不帶網頁檔")
    }

    func testPackagedAppOnlyTrustsItsOwnFiles() throws {
        func web(_ name: String) throws -> URL {
            let d = root.appendingPathComponent(name); try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
            try Data().write(to: d.appendingPathComponent("index.html")); return d
        }
        let app = root.appendingPathComponent("codenv.app"), resources = app.appendingPathComponent("Contents/Resources"), source = try web("src/Resources/remote")
        XCTAssertNil(RemoteService.webDirectory(app: app, resources: resources, source: source), "打包好的 App 不看編譯時的原始碼路徑")
        XCTAssertEqual(RemoteService.webDirectory(app: root.appendingPathComponent("debug"), resources: resources, source: source), source, "開發時照舊")
        let own = try web("codenv.app/Contents/Resources/remote")
        XCTAssertEqual(RemoteService.webDirectory(app: app, resources: resources, source: source)?.path, own.path)
        XCTAssertFalse(RemoteService.isAvailable(isPublic: true, web: own), "公版就算有檔案也不開")
        XCTAssertFalse(RemoteService.isAvailable(isPublic: false, web: nil))
        XCTAssertTrue(RemoteService.isAvailable(isPublic: false, web: own))
    }

    /// 沒有手機版時，每個入口都不能改偏好、碰鑰匙圈、寫檔、開埠。帳號和主視窗都先備好：不然少了關卡也會因為「還沒設帳號」停下來，測不出來
    func testNothingHappensWithoutPhone() throws {
        final class Secrets: RemoteSecretStore {
            private let lock = NSLock(); private var data: Data?, count = 0
            private func locked<T>(_ body: () -> T) -> T { lock.lock(); defer { lock.unlock() }; count += 1; return body() }
            var touched: Int { lock.lock(); defer { lock.unlock() }; return count }
            func reset() { lock.lock(); count = 0; lock.unlock() }
            func load() -> RemoteSecret { locked { data.map { .value($0) } ?? .missing } }
            func write(_ d: Data) -> Bool { locked { data = d; return true } }
            func delete() -> Bool { locked { data = nil; return true } }
        }
        let had = RemoteService.available, on = Prefs.shared.remoteEnabled, port = Prefs.shared.remotePort, origin = Prefs.shared.remotePublicOrigin, cost = RemoteAuth.pbkdf2Iterations
        let dir = root.appendingPathComponent("auth"), setup = root.appendingPathComponent("setup"), secrets = Secrets(), keep = Secrets(), s = RemoteService()
        defer {
            s.stop(); RemoteService.available = had; RemoteAuth.pbkdf2Iterations = cost
            Prefs.shared.remoteEnabled = on; Prefs.shared.remotePort = port; Prefs.shared.remotePublicOrigin = origin
        }
        RemoteAuth.pbkdf2Iterations = 1000
        let first = RemoteAuth(directory: dir, secrets: secrets, keepKey: keep), made = try first.configure(password: "password-123456")
        XCTAssertTrue(first.confirmEnrollment(made))      // 沒確認過的，重開後不算設好
        s.auth = RemoteAuth(directory: dir, secrets: secrets, keepKey: keep)      // 跟重開 App 一樣：帳號在，鑰匙圈還沒問過
        let store = Store(directory: root.appendingPathComponent("state")), font = NSFont.monospacedSystemFont(ofSize: 14, weight: .regular)
        let bench = (store: store, workspace: Workspace(store: store, theme: Theme(font: font, boldFont: font, lineSpacing: 1, light: Theme.defaultLight, dark: Theme.defaultDark)))
        s.workbench = { bench }
        let probe = RemoteHTTPServer(port: 0); try probe.start(); let free = Int(try XCTUnwrap(probe.boundPort)); probe.stop()
        func files() throws -> [String: Data] {
            Dictionary(uniqueKeysWithValues: try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil).map { ($0.lastPathComponent, (try? Data(contentsOf: $0)) ?? Data()) })
        }
        let before = try files()
        XCTAssertTrue(s.auth.hasAccount); XCTAssertFalse(before.isEmpty); secrets.reset(); keep.reset()

        RemoteService.available = false
        for enabled in [false, true] {
            Prefs.shared.remoteEnabled = enabled; Prefs.shared.remotePort = free
            RemoteService.applyTestArguments(["codenv", "--state-dir", root.path, "--remote-enable", "--remote-port", "18002", "--remote-origin", "https://x.test", "--remote-test-setup", "password-123456", setup.path])
            XCTAssertNotNil(s.start(), "start"); XCTAssertNotNil(s.setEnabled(true)); XCTAssertNotNil(s.setEnabled(false)); XCTAssertNotNil(s.changePort(18_003))
            var enrolled: Result<RemoteEnrollment, Error>?, confirmed: Bool?, kicked: Bool?
            s.enroll(password: "password-123456") { enrolled = $0 }
            s.confirmEnrollment(made) { confirmed = $0 }
            s.kick(deviceID: "x") { kicked = $0 }
            s.checkAccount { XCTFail("沒有手機版就不問鑰匙圈") }
            guard case .failure = enrolled else { return XCTFail("要馬上回失敗") }
            XCTAssertEqual(confirmed, false, "confirmEnrollment"); XCTAssertEqual(kicked, false); XCTAssertFalse(s.busy, "背景也沒有在做事")
            XCTAssertEqual(Prefs.shared.remoteEnabled, enabled); XCTAssertEqual(Prefs.shared.remotePort, free); XCTAssertEqual(Prefs.shared.remotePublicOrigin, origin)
            XCTAssertFalse(s.running); XCTAssertNil(s.server)
        }
        XCTAssertEqual(secrets.touched + keep.touched, 0, "鑰匙圈")
        XCTAssertEqual(try files(), before, "登入資料"); XCTAssertFalse(FileManager.default.fileExists(atPath: setup.path), "檔案")

        // 對照：同一份帳號和主視窗，有手機版時這兩個入口真的會動。上面擋下來的是關卡，不是少了前置
        func wait(_ done: () -> Bool) -> Bool { let end = Date().addingTimeInterval(8); while !done(), Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }; return done() }
        RemoteService.available = true; Prefs.shared.remoteEnabled = false
        var checked = false; s.checkAccount { checked = true }
        XCTAssertTrue(wait { checked }); XCTAssertGreaterThan(secrets.touched, 0)
        XCTAssertNil(s.start()); XCTAssertTrue(s.running); XCTAssertTrue(wait { !s.busy }); XCTAssertTrue(s.running, s.lastError ?? "")
    }

    /// 是不是公版只看 App 自己的 Info.plist，測試用的 --edition-plist 蓋不掉。available 一個程序只算一次，所以另開一個測試程序來算：
    /// 自己的 Info.plist 寫公版、包裡放了網頁檔，再用 --edition-plist 假裝私人版
    func testEditionPlistCannotUnlockPhone() throws {
        let role = "CODENV_TEST_PRETEND_PRIVATE"
        if let dir = ProcessInfo.processInfo.environment[role].map({ URL(fileURLWithPath: $0) }) { return try checkPretendingToBePrivate(dir) }
        try FileManager.default.createDirectory(at: root.appendingPathComponent("remote"), withIntermediateDirectories: true)
        try Data().write(to: root.appendingPathComponent("remote/index.html"))
        try PropertyListSerialization.data(fromPropertyList: ["CFBundleShortVersionString": "99.88.77"], format: .xml, options: 0).write(to: root.appendingPathComponent("private.plist"))
        let p = Process(), log = root.appendingPathComponent("child.log")
        XCTAssertTrue(FileManager.default.createFile(atPath: log.path, contents: nil))
        let out = try FileHandle(forWritingTo: log); defer { try? out.close() }
        p.executableURL = try XCTUnwrap(Bundle.main.executableURL)
        p.arguments = ["-XCTest", "WorkbenchTests.RemoteAvailabilityTests/testEditionPlistCannotUnlockPhone", Bundle(for: Self.self).bundlePath]
        p.environment = ProcessInfo.processInfo.environment.merging([role: root.path]) { $1 }
        p.standardInput = FileHandle.nullDevice; p.standardOutput = out; p.standardError = out
        let ended = expectation(description: "另一個測試程序跑完"); p.terminationHandler = { _ in ended.fulfill() }
        try p.run(); defer { if p.isRunning { p.terminate() } }
        wait(for: [ended], timeout: 60)
        let text = String(decoding: try Data(contentsOf: log), as: UTF8.self)
        guard !p.isRunning else { return XCTFail("沒有跑完：\(text.suffix(2000))") }
        XCTAssertEqual(p.terminationStatus, 0, String(text.suffix(3000)))
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("checked").path), "真的有檢查到最後：\(text.suffix(2000))")
    }

    /// 只在另開的程序裡跑，換掉的東西不必還原
    private func checkPretendingToBePrivate(_ dir: URL) throws {
        let main = Bundle.main
        func replace(_ name: String, _ make: (IMP) -> Any) throws {
            let m = try XCTUnwrap(class_getInstanceMethod(Bundle.self, NSSelectorFromString(name)))
            method_setImplementation(m, imp_implementationWithBlock(make(method_getImplementation(m))))
        }
        try replace("objectForInfoDictionaryKey:") { old in
            typealias F = @convention(c) (Bundle, Selector, NSString) -> AnyObject?
            let call = unsafeBitCast(old, to: F.self), sel = NSSelectorFromString("objectForInfoDictionaryKey:")
            let new: @convention(block) (Bundle, NSString) -> AnyObject? = { $0 === main && $1 == "CodenvEdition" ? "public" as NSString : call($0, sel, $1) }
            return new
        }
        try replace("resourceURL") { old in
            typealias F = @convention(c) (Bundle, Selector) -> NSURL?
            let call = unsafeBitCast(old, to: F.self), sel = NSSelectorFromString("resourceURL")
            let new: @convention(block) (Bundle) -> NSURL? = { $0 === main ? dir as NSURL : call($0, sel) }
            return new
        }
        CommandLine.arguments += ["--state-dir", dir.path, "--edition-plist", dir.appendingPathComponent("private.plist").path]
        // 前置都成立：蓋過去的那份有被讀到、看起來是私人版、網頁檔也找得到。這樣還是 false，只可能是看了自己的 Info.plist
        XCTAssertEqual(Edition.version, "99.88.77"); XCTAssertFalse(Edition.isPublic)
        let web = RemoteService.webDirectory(app: main.bundleURL, resources: main.resourceURL, source: dir.appendingPathComponent("none"))
        XCTAssertTrue(RemoteService.isAvailable(isPublic: Edition.isPublic, web: web))
        XCTAssertFalse(RemoteService.available, "--edition-plist 不能把公版變成有手機版")
        try Data().write(to: dir.appendingPathComponent("checked"))
    }
}
