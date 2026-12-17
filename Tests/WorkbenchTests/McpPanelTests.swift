import XCTest
@testable import Workbench

final class McpPanelTests: XCTestCase {
    // MARK: - 指令解析

    func testParseCommandStatus() {
        XCTAssertEqual(McpPanel.parseCommand("/mcp"), .status)
        XCTAssertEqual(McpPanel.parseCommand("  /mcp  \n"), .status)
    }

    func testParseCommandReconnect() {
        XCTAssertEqual(McpPanel.parseCommand("/mcp reconnect deja"), .reconnect("deja"))
        XCTAssertEqual(McpPanel.parseCommand("  /mcp reconnect   my mcp server  "), .reconnect("my mcp server"))
        XCTAssertEqual(McpPanel.parseCommand("/mcp   reconnect  foo bar"), .reconnect("foo bar"))
    }

    func testParseCommandRestart() {
        XCTAssertEqual(McpPanel.parseCommand("/mcp restart"), .restart)
        XCTAssertEqual(McpPanel.parseCommand("  /mcp   restart  "), .restart)
    }

    func testParseCommandUnrecognizedReturnsNil() {
        XCTAssertNil(McpPanel.parseCommand("/mcp xxx"))
        XCTAssertNil(McpPanel.parseCommand("/mcpx"))
        XCTAssertNil(McpPanel.parseCommand("/mcp reconnect"))
        XCTAssertNil(McpPanel.parseCommand("/mcp reconnect   "))
        XCTAssertNil(McpPanel.parseCommand("/mcp reconnectfoo"))
        XCTAssertNil(McpPanel.parseCommand("/mcp restart now"))
        XCTAssertNil(McpPanel.parseCommand("hello /mcp"))
        XCTAssertNil(McpPanel.parseCommand(""))
    }

    // MARK: - 回應解析（含 error 截斷、不帶 config）

    func testParseStatusResponseClipsErrorAndOmitsConfig() {
        let longError = String(repeating: "x", count: 350)
        let exactError = String(repeating: "y", count: 300)
        let response: [String: Any] = [
            "subtype": "success",
            "request_id": "req-1",
            "response": [
                "mcpServers": [
                    [
                        "name": "deja",
                        "status": "connected",
                        "scope": "user",
                        "config": ["env": ["API_KEY": "secret-should-not-leak"]],
                        "tools": [["name": "search"]],
                    ],
                    [
                        "name": "broken",
                        "status": "failed",
                        "error": longError,
                        "scope": "project",
                        "config": ["command": "node", "args": ["--token", "secret"]],
                    ],
                    [
                        "name": "exact",
                        "status": "needs-auth",
                        "error": exactError,
                    ],
                ],
            ],
        ]

        let servers = McpPanel.parseStatusResponse(response)
        XCTAssertEqual(servers?.count, 3)

        XCTAssertEqual(servers?[0], McpServerInfo(name: "deja", status: "connected", error: nil, scope: "user"))
        XCTAssertEqual(servers?[1].name, "broken")
        XCTAssertEqual(servers?[1].status, "failed")
        XCTAssertEqual(servers?[1].scope, "project")
        XCTAssertEqual(servers?[1].error?.count, McpServerInfo.maxErrorLength)
        XCTAssertTrue(servers?[1].error?.hasSuffix("…") == true)

        XCTAssertEqual(servers?[2].error, exactError)
        XCTAssertNil(servers?[2].scope)

        // 確認送給網頁的字典與 JSON 都不含 config 或裡面的金鑰
        let dict = servers?[0].webDictionary ?? [:]
        XCTAssertNil(dict["config"])
        XCTAssertNil(dict["tools"])
        let json = McpPanel.panelJSON(servers: servers ?? [], note: nil) ?? ""
        XCTAssertFalse(json.contains("config"))
        XCTAssertFalse(json.contains("secret-should-not-leak"))
        XCTAssertFalse(json.contains("API_KEY"))
    }

    func testParseStatusResponseErrorReturnsNil() {
        let errResp: [String: Any] = [
            "subtype": "error",
            "request_id": "req-2",
            "error": "boom",
        ]
        XCTAssertNil(McpPanel.parseStatusResponse(errResp))
        XCTAssertEqual(McpPanel.errorMessage(from: errResp), "boom")
    }

    // MARK: - 重連步驟決定

    func testReconnectPlanDynamicRequiresRestart() {
        let s1 = McpServerInfo(name: "dyn", status: "connected", error: nil, scope: "dynamic")
        let s2 = McpServerInfo(name: "dyn-off", status: "disabled", error: nil, scope: "dynamic")
        XCTAssertEqual(McpPanel.reconnectPlan(for: s1), .restartRequired)
        XCTAssertEqual(McpPanel.reconnectPlan(for: s2), .restartRequired)
    }

    func testReconnectPlanDisabledEnablesOnly() {
        let s = McpServerInfo(name: "off", status: "disabled", error: nil, scope: "user")
        XCTAssertEqual(McpPanel.reconnectPlan(for: s), .enableOnly)
    }

    func testReconnectPlanOtherStatesDisableThenEnable() {
        for st in ["connected", "failed", "needs-auth", "pending"] {
            let s = McpServerInfo(name: "srv", status: st, error: nil, scope: "project")
            XCTAssertEqual(McpPanel.reconnectPlan(for: s), .disableThenEnable)
        }
    }

    func testReconnectAlwaysReenablesAfterDisableEvenWhenSupersededOrTimedOut() {
        var sent: [String] = []
        var cancelled = false
        McpPanel.reconnect(
            name: "alpha",
            sendControl: { req, done in
                switch (req["subtype"] as? String, req["enabled"] as? Bool) {
                case ("mcp_status", _):
                    sent.append("status")
                    done(["subtype": "success", "response": ["mcpServers": [["name": "alpha", "status": "connected", "scope": "user"]]]])
                case (_, false?):
                    sent.append("disable")
                    cancelled = true          // 使用者又按了另一台
                    done(nil)                 // 而且關閉那次逾時
                default:
                    sent.append("enable")
                    done(["subtype": "success"])
                }
            },
            isCancelled: { cancelled },
            onPanel: { _, _ in XCTFail("被取代的流程不該再畫清單") },
            onNotice: { _ in XCTFail("被取代的流程不該再跳提示") }
        )
        XCTAssertEqual(sent, ["status", "disable", "enable"])
    }
}
