import XCTest
import Foundation
import CryptoKit
@testable import Workbench

// 獨立執行，不碰正式鑰匙圈或使用者設定。
enum RemoteAuthChecks {
    static func run() -> [String] {
        var failures: [String] = []
        func check(_ condition: Bool, _ message: String) {
            if !condition { failures.append(message) }
        }
        enum TestError: Error { case missingValue }
        func require<T>(_ value: T?) throws -> T {
            guard let value else { throw TestError.missingValue }; return value
        }
        let oldIterations = RemoteAuth.pbkdf2Iterations
        RemoteAuth.pbkdf2Iterations = 1000
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("RemoteAuthTests-" + UUID().uuidString)
        defer { RemoteAuth.pbkdf2Iterations = oldIterations; try? FileManager.default.removeItem(at: root) }
        let password = "test-password-安全-1234"
        var t = Date(timeIntervalSince1970: 1_800_000_000)
        var serial = 0
        /// 沿用登入的金鑰放在資料夾外面，跟正式的一樣
        func reopened(_ dir: URL, _ store: RemoteSecretStore) -> RemoteAuth { RemoteAuth(directory: dir, secrets: store, keepKey: FileSecretStore(url: dir.appendingPathExtension("key")), now: { t }) }
        func fixture() -> (RemoteAuth, FileSecretStore, URL) {
            serial += 1
            let dir = root.appendingPathComponent(String(serial))
            let store = FileSecretStore(url: dir.appendingPathComponent("secret"))
            return (reopened(dir, store), store, dir)
        }
        func otp(_ store: FileSecretStore, offset: Int64 = 0) -> String {
            RemoteAuth.totp(secret: store.read() ?? Data(), step: Int64(floor(t.timeIntervalSince1970 / 30)) + offset)
        }
        func login(_ auth: RemoteAuth, _ code: String, pass: String? = nil, key: String = "unknown") -> RemoteLoginResult {
            auth.login(password: pass ?? password, code: code, deviceName: "手機\n" + String(repeating: "名", count: 70), userAgent: "UA\u{00}" + String(repeating: "x", count: 100), clientKey: key)
        }
        func token(_ result: RemoteLoginResult) -> String? {
            if case let .ok(value, _, _) = result { return value }; return nil
        }
        do {
            let (a, store, dir) = fixture()
            check(login(a, "123456") == .notConfigured, "未設定應拒絕登入")
            do { _ = try a.configure(password: "short"); failures.append("短密碼未拋錯") } catch {}
            let enrollment = try a.configure(password: password)
            check(a.isConfigured, "設定後狀態")
            check(store.read()?.count == 20 && enrollment.totpSecretBase32.count == 32, "TOTP 秘密長度")
            check(enrollment.otpauthURI == "otpauth://totp/codenv:codenv?secret=\(enrollment.totpSecretBase32)&issuer=codenv&algorithm=SHA1&digits=6&period=30", "otpauth URI")
            check(enrollment.recoveryCodes.count == 10 && Set(enrollment.recoveryCodes).count == 10, "復原碼數量與唯一性")
            let allowed = Set("23456789abcdefghjkmnpqrstvwxyz")
            check(enrollment.recoveryCodes.allSatisfy { $0.count == 11 && Array($0)[5] == "-" && $0.filter { $0 != "-" }.allSatisfy { allowed.contains($0) } }, "復原碼格式")
            let code = otp(store)
            let result = login(a, code)
            guard let first = token(result) else { failures.append("正確登入失敗"); return failures }
            check(first.count == 43 && !first.contains("="), "token 格式")
            check(a.validate(token: first) != nil && a.validate(token: "bad") == nil, "驗證 token")
            check(login(a, code) == .invalid, "TOTP 重放")
            check(a.lockStatus.failures == 1, "重放失敗計數")
            let devices = a.devices(currentToken: first)
            check(devices.count == 1 && devices[0].isCurrent && devices[0].name.count <= 60 && devices[0].userAgentShort.count <= 80, "裝置資訊與長度")
            if let device = devices.first {
                check(!device.name.contains("\n") && !device.userAgentShort.contains("\u{00}"), "控制字元清理")
            }
            let jsonURL = dir.appendingPathComponent("remote-auth.json")
            let data = try Data(contentsOf: jsonURL)
            let text = String(decoding: data, as: UTF8.self)
            check(!text.contains(password) && !text.contains(first) && !text.contains(enrollment.totpSecretBase32), "檔案洩漏敏感明文")
            check(!text.contains((try require(store.read())).base64EncodedString()), "JSON 含秘密二進位編碼")
            for recovery in enrollment.recoveryCodes { check(!text.contains(recovery), "檔案洩漏復原碼") }
            let object = try require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
            check(object["iterations"] as? Int == 1000 && Data(base64Encoded: object["salt"] as? String ?? "")?.count == 16 && Data(base64Encoded: object["passwordHash"] as? String ?? "")?.count == 32, "PBKDF2 保存格式")
            let tokenHash = SHA256.hash(data: Data(first.utf8)).map { String(format: "%02x", $0) }.joined()
            let sessions = try require(object["sessions"] as? [[String: Any]])
            check(sessions.first?["tokenHash"] as? String == tokenHash, "session 僅存 token 雜湊")
            let recovery = try require((object["recovery"] as? [[String: Any]])?.first)
            let salt = try require(Data(base64Encoded: recovery["salt"] as? String ?? ""))
            let normalized = enrollment.recoveryCodes[0].replacingOccurrences(of: "-", with: "")
            let recoveryHash = Data(SHA256.hash(data: salt + Data(normalized.utf8)))
            check(Data(base64Encoded: recovery["hash"] as? String ?? "") == recoveryHash, "復原碼保存加鹽雜湊")
            func mode(_ url: URL) throws -> Int { ((try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber)?.intValue ?? -1) & 0o777 }
            check(try mode(jsonURL) == 0o600, "JSON 權限")
            check(try mode(dir) == 0o700, "資料夾權限")
            check(try mode(dir.appendingPathComponent("secret")) == 0o600, "秘密檔權限")
            a.close(); let restarted = reopened(dir, store); restarted.open()
            check(restarted.validate(token: first) != nil, "重開後 session 與計數")
            check(login(restarted, code) == .invalid, "重開後仍防重放")
            check(restarted.logout(token: first), "登出有存好")
            check(restarted.validate(token: first) == nil, "登出後失效")
            let rcode = enrollment.recoveryCodes[0].uppercased().replacingOccurrences(of: "-", with: " \n")
            check(token(login(restarted, rcode)) != nil && restarted.recoveryCodesRemaining == 9, "復原碼正規化")
            check(login(restarted, enrollment.recoveryCodes[0]) == .invalid, "復原碼重複使用")
            let restartRecovery = RemoteAuth(directory: dir, secrets: store, now: { t }); restartRecovery.open()
            check(restartRecovery.recoveryCodesRemaining == 9 && login(restartRecovery, rcode) == .invalid, "復原碼作廢持久化")
            _ = try restarted.configure(password: password)
            check(restarted.validate(token: first) == nil && restarted.lockStatus.failures == 0 && restarted.recoveryCodesRemaining == 10, "重設清除狀態")
        } catch { failures.append("基本測試拋錯：\(error)") }

        // 各時間窗使用新設定，避免防重放規則干擾邊界測試。
        for offset: Int64 in [-2, -1, 1, 2] {
            do {
                let (a, s, _) = fixture(); _ = try a.configure(password: password)
                let result = login(a, otp(s, offset: offset))
                check((token(result) != nil) == (abs(offset) == 1), "TOTP 視窗 \(offset)")
            } catch { failures.append("視窗測試拋錯") }
        }
        // RFC 6238 的 SHA1 向量取六位，獨立驗證演算法而非只測自洽。
        let rfcSecret = Data("12345678901234567890".utf8)
        for (seconds, expected): (Int64, String) in [(59, "287082"), (1111111109, "081804"), (1111111111, "050471"), (1234567890, "005924"), (2000000000, "279037"), (20000000000, "353130")] {
            check(RemoteAuth.totp(secret: rfcSecret, step: seconds / 30) == expected, "RFC TOTP 向量 \(seconds)")
        }
        check(RemoteAuth.base32(Data("foobar".utf8)) == "MZXW6YTBOI", "RFC Base32 向量")
        check(RemoteAuth.constantTimeEqual(Data([1, 2]), Data([1, 2])), "常數時間相同")
        check(!RemoteAuth.constantTimeEqual(Data([1, 2]), Data([1, 3])), "常數時間不同")
        check(!RemoteAuth.constantTimeEqual(Data([1]), Data([1, 0])), "常數時間不同長度")
        check(RemoteAuth.constantTimeEqual(Data(), Data()), "常數時間空值")
        do {
            let (a, s, dir) = fixture(); _ = try a.configure(password: password)
            let code = otp(s)
            func evalGap(_ x: RemoteAuth) -> TimeInterval { RemoteAuth.evalInterval(failures: x.lockStatus.failures) }
            check(login(a, code, pass: "wrong") == .invalid && a.lockStatus.failures == 1, "密碼錯誤計數")
            check(login(a, "not-a-code") == .invalid && a.lockStatus.failures == 2, "驗證碼錯誤計數")
            for _ in 0..<3 { t += 11; _ = login(a, "bad") }
            check(a.lockStatus.failures == 5 && a.lockStatus.locked, "五次失敗進入限速")
            check(login(a, code) == .locked(retryAfter: 2), "限速期間兩次比對要隔 2 秒")
            t += 3
            check(token(login(a, code)) != nil && a.lockStatus.failures == 0, "限速後正確的帳密仍可登入（不會被鎖死）")
            // 上面錯的 5 次（登入成功也不歸零）照樣算在 15 分鐘 20 次裡
            for n in 1...15 { t += 11; check(login(a, "bad") == (n < 15 ? .invalid : .locked(retryAfter: 45)), "之前的 5 次也算，再錯 \(n) 次") }
            a.unlock()
            // 認不出來源的攻擊者一直亂打：前 20 次每次都比對（都算進失敗）
            for n in 1...20 { t += 11; let r = login(a, "bad"); check(a.lockStatus.failures == n && (n < 20 ? r == .invalid : r == .locked(retryAfter: 45)), "第 \(n) 次照樣比對") }
            check(evalGap(a) == 10, "失敗多時最慢每 10 秒比對一次")
            // 之後 45 秒內全部直接擋掉、不比對（失敗次數不動，連正確的也擋），時間到了只比對一次
            for round in 1...3 {
                for passed in [11.0, 22, 33, 44] { t += 11; check(login(a, passed == 44 ? otp(s) : "bad") == .locked(retryAfter: 45 - passed), "第 \(round) 輪 \(passed) 秒直接擋") }
                check(a.lockStatus.failures == 19 + round, "擋掉的沒有比對")
                t += 1; check(login(a, "bad") == .locked(retryAfter: 45) && a.lockStatus.failures == 20 + round, "時限到了比對一次")
            }
            t += 44; check(login(a, otp(s)) == .locked(retryAfter: 1), "差一秒也不行")
            t += 1; check(token(login(a, otp(s))) != nil, "時限過後正確的密碼進得來")
            a.unlock(); for _ in 0..<20 { t += 11; _ = login(a, "bad") }
            t += 11; check(login(a, otp(s)) == .locked(retryAfter: 34) && token(login(a, otp(s), key: "100.64.0.1")) != nil, "認得出來源的本人不受影響，馬上能登入")
            let restarted = RemoteAuth(directory: dir, secrets: s, now: { t })
            check(!restarted.lockStatus.locked, "限速只在記憶體，重開後不留鎖")
            for _ in 0..<5 { t += 11; _ = login(a, "bad") }
            a.unlock()
            check(!a.lockStatus.locked && a.lockStatus.failures == 0, "解除限速")
        } catch { failures.append("防暴力測試拋錯") }
        do {
            let (a, s, _) = fixture(); _ = try a.configure(password: password)
            let one = try require(token(login(a, otp(s))))
            t += 30
            let two = try require(token(login(a, otp(s))))
            let id = try require(a.validate(token: two)).deviceID
            check(a.revoke(deviceID: id), "踢除有存好")
            check(a.validate(token: two) == nil && a.validate(token: one) != nil, "撤銷單一裝置")
            t += 30
            let three = try require(token(login(a, otp(s))))
            check(a.revokeOthers(exceptToken: three), "登出其他裝置有存好")
            check(a.validate(token: one) == nil && a.validate(token: three) != nil, "撤銷其他裝置")
            _ = try a.configure(password: password)
            check(a.validate(token: three) == nil, "重設使現有 session 失效")
            let first = try require(token(login(a, otp(s))))
            for _ in 0..<10 { t += 30; _ = login(a, otp(s)) }
            check(a.devices(currentToken: nil).count == 10 && a.validate(token: first) == nil, "超過十裝置踢最舊")
            t += 30
            let newest = try require(token(login(a, otp(s))))
            t += 31 * 86400
            check(a.validate(token: newest) == nil, "閒置三十一天到期")
            let absolute = try require(token(login(a, otp(s))))
            for _ in 0..<4 { t += 20 * 86400; check(a.validate(token: absolute) != nil, "滑動有效期間") }
            t += 10 * 86400
            check(a.validate(token: absolute) == nil, "絕對九十天到期")
        } catch { failures.append("工作階段測試拋錯") }
        do {
            let (a, s, dir) = fixture(); _ = try a.configure(password: password)
            let value = try require(token(login(a, otp(s))))
            let file = dir.appendingPathComponent("remote-auth.json")
            let before = try Data(contentsOf: file)
            t += 10; _ = a.validate(token: value); a.flush()
            check(try Data(contentsOf: file) == before, "一分鐘內不寫 lastSeen")
            t += 50; _ = a.isValid(token: value); a.flush()
            check(try Data(contentsOf: file) == before, "推播用的檢查不寫檔")
            _ = a.validate(token: value); a.flush()
            check(try Data(contentsOf: file) != before, "一分鐘後寫 lastSeen")
            let bad = Data("{broken-json".utf8)
            try bad.write(to: file)
            let corrupt = RemoteAuth(directory: dir, secrets: s, now: { t })
            check(!corrupt.isConfigured && login(corrupt, "bad") == .notConfigured, "壞檔視為未設定")
            check(try Data(contentsOf: file) == bad, "載入壞檔不覆蓋原檔")
            func backups() throws -> [URL] { try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil).filter { $0.lastPathComponent.contains(".壞檔-") } }
            check(try backups().isEmpty, "只是載入不搬動檔案")
            _ = try corrupt.configure(password: password)
            check(try backups().count == 1, "真的要寫新的之前才備份壞檔")
            if let backup = try backups().first { check(try Data(contentsOf: backup) == bad, "備份內容完整") }
            check(corrupt.isConfigured, "備份後允許重新設定")
        } catch { failures.append("檔案測試拋錯") }
        do {
            let (a, s, _) = fixture(); _ = try a.configure(password: password)
            // 用其他來源成功登入歸零帳號計數，獨立累積單一來源失敗。
            for _ in 0..<20 {
                _ = login(a, "bad", key: "203.0.113.1")
                t += 30
                check(token(login(a, otp(s), key: "other")) != nil, "其他來源可登入")
            }
            check(login(a, otp(s), key: "203.0.113.1") == .locked(retryAfter: 870), "clientKey 二十次限制")
            a.unlock()
            check(a.lockStatus.sources == 0, "電腦上解除鎖定連單一來源一起放")
            for _ in 0..<20 { t += 30; _ = login(a, "bad", key: "203.0.113.1") }
            check(a.lockStatus.sources == 1 && a.lockStatus.locked, "設定頁看得到有來源被停")
            t += 901
            check(token(login(a, otp(s), key: "203.0.113.1")) != nil, "來源鎖定到期")
            for _ in 0..<19 {
                _ = login(a, "bad", key: "unknown")
                t += 30
                check(token(login(a, otp(s))) != nil, "認不出來源的，額度內不受影響")
            }
            _ = login(a, "bad", key: "unknown"); t += 30
            check(login(a, otp(s)) == .locked(retryAfter: 15), "共用名額用完：隔 45 秒才能再試")
            check(a.lockStatus.sources == 0, "不算單一來源")
            check(token(login(a, otp(s), key: "203.0.113.2")) != nil, "認得出來源的插得進來")
            t += 30
            check(token(login(a, otp(s))) != nil, "不是整段鎖住，過 45 秒本人就能登入")
        } catch { failures.append("來源限制測試拋錯") }
        do {
            let vector = try RemoteAuth.derive("password", salt: Data("salt".utf8), iterations: 1)
            let expected = "120fb6cffcf8b32c43e7225256c4f837a86548c92ccc35480805987cb70be17b"
            check(vector.map { String(format: "%02x", $0) }.joined() == expected, "PBKDF2 SHA256 已知向量")
        } catch { failures.append("PBKDF2 向量拋錯") }
        do {
            let (a, store, dir) = fixture(); _ = try a.configure(password: password)
            let old = try require(token(login(a, otp(store))))
            let file = dir.appendingPathComponent("remote-auth.json")
            let original = try Data(contentsOf: file)
            // 檔名被資料夾佔用，確保 rename 必定失敗，與執行者權限無關。
            try FileManager.default.removeItem(at: file)
            try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
            check(!a.revoke(deviceID: try require(a.validate(token: old)).deviceID), "撤銷沒存好要說")
            check(a.validate(token: old) == nil && !a.isConfigured, "撤銷寫入失敗須停止授權")
            try FileManager.default.removeItem(at: file)
            try original.write(to: file)
            let again = RemoteAuth(directory: dir, secrets: store, now: { t }); again.open()
            check(again.isConfigured && again.validate(token: old) == nil, "寫入失敗後重開不可復活 session，密碼照舊")
        } catch { failures.append("儲存失敗測試拋錯") }
        do {
            let (_, store, dir) = fixture()
            let file = dir.appendingPathComponent("remote-auth.json")
            let bad = Data("broken".utf8)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try bad.write(to: file)
            let a = RemoteAuth(directory: dir, secrets: store, now: { t })
            // 無法取得原檔內容時無法做完整備份，必須保護原檔。
            try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: file.path)
            let blocked = RemoteAuth(directory: dir, secrets: store, now: { t })
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
            check(!blocked.isConfigured && !a.isConfigured, "無法讀取壞檔不可設定")
            do { _ = try blocked.configure(password: password); failures.append("保護原檔時不應允許寫入") } catch {}
            check(try Data(contentsOf: file) == bad, "保護原檔時不覆蓋")
        } catch { failures.append("壞檔保護測試拋錯") }
        do {
            let (a, store, _) = fixture(); _ = try a.configure(password: password)
            let code = otp(store)
            let queue = OperationQueue()
            queue.maxConcurrentOperationCount = 8
            let resultsLock = NSLock()
            final class Results { var successes = 0 }
            let results = Results()
            for _ in 0..<8 {
                queue.addOperation {
                    let result = a.login(password: password, code: code, deviceName: "parallel", userAgent: "test", clientKey: "unknown")
                    if case .ok = result {
                        resultsLock.lock(); results.successes += 1; resultsLock.unlock()
                    }
                }
            }
            queue.waitUntilAllOperationsAreFinished()
            check(results.successes == 1, "並行登入只能消耗一次 TOTP")
        } catch { failures.append("執行緒安全測試拋錯") }
        return failures
    }
}

final class RemoteAuthTests: XCTestCase {
    func testAll() { XCTAssertEqual(RemoteAuthChecks.run(), []) }
}
