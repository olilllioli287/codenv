import Foundation
import XCTest
@testable import Workbench

/// 鎖住 BugReportSanitizer 的敏感鍵名判斷（isSensitiveKey）：
/// 鍵名以 _ - 空白切詞後，命中單一敏感詞，或「api／access／private／secret ＋ key」相鄰詞組，值才會被遮蔽。
/// 這個函式拆成小段運算式（避免 CI 編譯器型別檢查逾時）時，判斷結果一個字都不能變。
final class BugReportSensitiveKeyTests: XCTestCase {
    private func redact(_ s: String) -> String {
        BugReportSanitizer.redact(s, homeDir: "/Users/bob", currentUser: "bob")
    }

    /// 無引號的 key: value（A4 路徑，鍵名只含 字母數字 _ -）
    func testSensitiveBareKeysAreRedacted() {
        let keys = ["password", "passwd", "pwd", "secret", "token", "cookie", "apikey", "accesstoken",
                    "refreshtoken", "authtoken", "secretkey", "clientsecret", "privatekey", "sessiontoken", "accesskey", "authorization",
                    "api_key", "api-key", "access_key", "access-key", "private_key", "secret_key",
                    "x_token", "db_password", "MY_SECRET", "Api_Key", "my-token-value-secret"]
        for key in keys {
            let out = redact("\(key): hunter2value")
            XCTAssertFalse(out.contains("hunter2value"), "\(key) 應被遮蔽，實際：\(out)")
            XCTAssertTrue(out.contains("[REDACTED]"), "\(key) 應出現 [REDACTED]，實際：\(out)")
        }
    }

    /// 帶引號的鍵可以含空白（A2 路徑）
    func testSensitiveQuotedKeysWithSpacesAreRedacted() {
        for key in ["api key", "access key", "private key", "secret key", "my token", "db password", "api_key", "access-key"] {
            let out = redact("{\"\(key)\": \"hunter2value\"}")
            XCTAssertFalse(out.contains("hunter2value"), "\(key) 應被遮蔽，實際：\(out)")
        }
    }

    /// 看起來像、但不是敏感鍵名的，不能被誤遮
    func testLookalikeKeysAreNotRedacted() {
        let keys = ["keyboard", "monkey", "turkey", "key", "api", "tokenizer", "passport", "secretary", "key_api",
                    "public_key", "primary_key", "sort_key", "cache_key", "access", "private", "apis_key"]
        for key in keys {
            let out = redact("\(key): hello-visible")
            XCTAssertTrue(out.contains("hello-visible"), "\(key) 不該被遮蔽，實際：\(out)")
        }
    }

    /// 相鄰詞組要「api／access／private／secret」在前、「key」在後，順序反了不算
    func testAdjacentPairOrderMatters() {
        XCTAssertFalse(redact("key_api: hello-visible").contains("[REDACTED]"))
        XCTAssertTrue(redact("x_api_key: hunter2value").contains("[REDACTED]"))
        XCTAssertTrue(redact("my-private-key-file: hunter2value").contains("[REDACTED]"))
    }

    /// 分隔符重複、頭尾有分隔符，仍要切成同樣的詞（保護「略過空片段」的切詞方式）
    func testSeparatorsAreCollapsed() {
        for key in ["api__key", "api-_key", "api_key_", "_api_key_", "-access--key-"] {
            let out = redact("\(key): hunter2value")
            XCTAssertFalse(out.contains("hunter2value"), "\(key) 應被遮蔽，實際：\(out)")
        }
        let quoted = redact("{\"api  key\": \"hunter2value\"}")
        XCTAssertFalse(quoted.contains("hunter2value"), "api  key 應被遮蔽，實際：\(quoted)")
    }

    /// 前綴與 key 必須「相鄰」：中間隔了別的詞、或順序相反都不算；空鍵與純分隔符不能崩潰、也不遮
    func testNonAdjacentOrReversedPairsAndEmptyKeysAreNotRedacted() {
        for key in ["api_foo_key", "access_my_key", "private_ssh_key", "key_access", "key_private"] {
            let out = redact("\(key): hello-visible")
            XCTAssertTrue(out.contains("hello-visible"), "\(key) 不該被遮蔽，實際：\(out)")
        }
        for key in ["", "___", " - _ "] {
            let out = redact("{\"\(key)\": \"hello-visible\"}")
            XCTAssertTrue(out.contains("hello-visible"), "鍵「\(key)」不該被遮蔽，實際：\(out)")
        }
    }
}
