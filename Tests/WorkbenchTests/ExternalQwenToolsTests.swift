import XCTest
@testable import Workbench

final class ExternalQwenToolsTests: XCTestCase {
    private static let externalModelID = "ext:qwen4-35b-a3b-custom-qwen4-zhtw"
    private var tempDirs: [URL] = []

    override func tearDown() {
        for dir in tempDirs {
            try? FileManager.default.removeItem(at: dir)
        }
        tempDirs.removeAll()
        super.tearDown()
    }

    private func makeTempDir(_ prefix: String = "ext-qwen-tools-test") throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempDirs.append(dir)
        return dir
    }

    private func makeExternalBridge(dir: URL, mode: String? = nil, effort: String? = nil) -> LocalBridge {
        let transcript = dir.appendingPathComponent("transcript-\(UUID().uuidString.lowercased()).jsonl")
        let bridge = LocalBridge(session: UUID(), directory: dir.path, model: Self.externalModelID, transcriptURL: transcript)
        bridge.mode = mode
        bridge.effort = effort
        bridge.ensureLocalServer = { _, done in
            XCTFail("外部模型不得呼叫 mlx 的 LocalServer.ensure")
            done("should not be called")
        }
        bridge.externalBaseURLProvider = { URL(string: "http://127.0.0.1:8080/v1") }
        bridge.ensureExternalServer = { _, done in done(nil); return UUID() }
        return bridge
    }

    private func makeMlxBridge(dir: URL, model: String = LocalBridge.defaultModelID, mode: String? = nil) -> LocalBridge {
        let transcript = dir.appendingPathComponent("mlx-transcript-\(UUID().uuidString.lowercased()).jsonl")
        let bridge = LocalBridge(session: UUID(), directory: dir.path, model: model, transcriptURL: transcript)
        bridge.mode = mode
        bridge.ensureLocalServer = { _, done in done(nil) }
        return bridge
    }

    private func decodeBody(_ request: URLRequest) throws -> [String: Any] {
        let data = try XCTUnwrap(request.httpBody)
        return try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private func encodeArgs(_ input: [String: Any]) throws -> String {
        let data = try JSONSerialization.data(withJSONObject: input)
        return String(decoding: data, as: UTF8.self)
    }

    private func toolNames(in body: [String: Any]) -> [String] {
        let tools = body["tools"] as? [[String: Any]] ?? []
        return tools.compactMap { ($0["function"] as? [String: Any])?["name"] as? String }
    }

    private func readToolSpec(in body: [String: Any]) -> [String: Any]? {
        let tools = body["tools"] as? [[String: Any]] ?? []
        return tools.first { (($0["function"] as? [String: Any])?["name"] as? String) == "Read" }
    }

    private func sendUserMessage(_ bridge: LocalBridge, text: String) {
        bridge.outgoing([
            "type": "user",
            "uuid": UUID().uuidString.lowercased(),
            "message": ["role": "user", "content": text]
        ])
    }

    // MARK: - 7a: 外部模型帶 tools、plan 只帶 Read、內建 mlx 行為不變

    func testExternalAndMlxToolsInRequestBodyAndPlanMode() throws {
        let dir = try makeTempDir("tools-spec")

        // 1. 外部模型一般模式：帶四個工具，Read 描述含 "default 400 lines"，系統提示含工作資料夾與工具說明
        let extBridge = makeExternalBridge(dir: dir)
        defer { extBridge.close() }
        var extBody: [String: Any]?
        extBridge.sseFactory = { request, _, onEvent, onDone in
            extBody = try? self.decodeBody(request)
            onEvent(["choices": [["delta": ["content": "好的"], "finish_reason": "stop"]]])
            onDone(nil)
            return nil
        }
        sendUserMessage(extBridge, text: "檢查看看")

        let capturedExt = try XCTUnwrap(extBody)
        XCTAssertEqual(toolNames(in: capturedExt), ["Read", "Write", "Edit", "Bash"])
        let extReadFn = try XCTUnwrap((readToolSpec(in: capturedExt)?["function"]) as? [String: Any])
        let extReadDesc = try XCTUnwrap(extReadFn["description"] as? String)
        let extReadParams = try XCTUnwrap(extReadFn["parameters"] as? [String: Any])
        let extReadProps = try XCTUnwrap(extReadParams["properties"] as? [String: Any])
        let extLimitDesc = try XCTUnwrap((extReadProps["limit"] as? [String: Any])?["description"] as? String)
        XCTAssertTrue(extReadDesc.contains("default 400 lines"), "外部 Read 工具描述應含 default 400 lines")
        XCTAssertTrue(extLimitDesc.contains("default 400 lines"), "外部 Read limit 描述應含 default 400 lines")

        let extMessages = try XCTUnwrap(capturedExt["messages"] as? [[String: Any]])
        let extSystem = try XCTUnwrap(extMessages.first?["content"] as? String)
        XCTAssertEqual(
            extSystem,
            LocalBridge.externalDefaultSystemPrompt
                + "\n工作資料夾：" + dir.path
                + "。需要看檔案或執行指令時，用提供的工具（路徑用絕對路徑），不要叫使用者貼檔案。"
        )

        // 2. 外部模型 plan 模式：只帶 Read，系統提示加註只能讀檔
        let extPlanBridge = makeExternalBridge(dir: dir, mode: "plan")
        defer { extPlanBridge.close() }
        var extPlanBody: [String: Any]?
        extPlanBridge.sseFactory = { request, _, onEvent, onDone in
            extPlanBody = try? self.decodeBody(request)
            onEvent(["choices": [["delta": ["content": "計畫"], "finish_reason": "stop"]]])
            onDone(nil)
            return nil
        }
        sendUserMessage(extPlanBridge, text: "先規劃")

        let capturedExtPlan = try XCTUnwrap(extPlanBody)
        XCTAssertEqual(toolNames(in: capturedExtPlan), ["Read"])
        let extPlanMessages = try XCTUnwrap(capturedExtPlan["messages"] as? [[String: Any]])
        let extPlanSystem = try XCTUnwrap(extPlanMessages.first?["content"] as? String)
        XCTAssertTrue(extPlanSystem.contains("只能讀檔"), "外部模型 plan 模式系統提示應加註只能讀檔")

        // 3. 內建 mlx 模型（有工具）：仍帶四個工具且 Read limit 描述維持 default 2000；plan 只帶 Read
        let mlxBridge = makeMlxBridge(dir: dir)
        defer { mlxBridge.close() }
        var mlxBody: [String: Any]?
        mlxBridge.sseFactory = { request, _, onEvent, onDone in
            mlxBody = try? self.decodeBody(request)
            onEvent(["choices": [["delta": ["content": "ok"], "finish_reason": "stop"]]])
            onDone(nil)
            return nil
        }
        sendUserMessage(mlxBridge, text: "hello")

        let capturedMlx = try XCTUnwrap(mlxBody)
        XCTAssertEqual(toolNames(in: capturedMlx), ["Read", "Write", "Edit", "Bash"])
        let mlxReadFn = try XCTUnwrap((readToolSpec(in: capturedMlx)?["function"]) as? [String: Any])
        let mlxReadParams = try XCTUnwrap(mlxReadFn["parameters"] as? [String: Any])
        let mlxReadProps = try XCTUnwrap(mlxReadParams["properties"] as? [String: Any])
        let mlxLimitDesc = try XCTUnwrap((mlxReadProps["limit"] as? [String: Any])?["description"] as? String)
        XCTAssertTrue(mlxLimitDesc.contains("default 2000"), "內建 mlx Read limit 描述應維持 default 2000")
        XCTAssertFalse(mlxLimitDesc.contains("400"), "內建 mlx Read limit 描述不應改成 400")

        let mlxPlanBridge = makeMlxBridge(dir: dir, mode: "plan")
        defer { mlxPlanBridge.close() }
        var mlxPlanBody: [String: Any]?
        mlxPlanBridge.sseFactory = { request, _, onEvent, onDone in
            mlxPlanBody = try? self.decodeBody(request)
            onEvent(["choices": [["delta": ["content": "plan"], "finish_reason": "stop"]]])
            onDone(nil)
            return nil
        }
        sendUserMessage(mlxPlanBridge, text: "plan")
        XCTAssertEqual(toolNames(in: try XCTUnwrap(mlxPlanBody)), ["Read"])

        // 4. 內建不支援工具的 mlx 模型（Gemma 3 4B）：依然不帶 tools
        let noToolsBridge = makeMlxBridge(dir: dir, model: "mlx-community/gemma-3-4b-it-qat-4bit")
        defer { noToolsBridge.close() }
        var noToolsBody: [String: Any]?
        noToolsBridge.sseFactory = { request, _, onEvent, onDone in
            noToolsBody = try? self.decodeBody(request)
            onEvent(["choices": [["delta": ["content": "hi"], "finish_reason": "stop"]]])
            onDone(nil)
            return nil
        }
        sendUserMessage(noToolsBridge, text: "hi")
        XCTAssertNil(try XCTUnwrap(noToolsBody)["tools"], "原本 tools: false 的內建模型不得帶 tools")
    }

    // MARK: - 7b: 外部模型權限（auto 要問 Write/Edit/Bash、Read 放行、bypassPermissions 放行 Bash、內建 mlx auto 不變）

    func testExternalAutoModePromptsForWriteEditBashAndDoesNotExecute() throws {
        let dir = try makeTempDir("ext-perm-auto-block")

        // Write：送 control_request，不建檔
        let writeTarget = dir.appendingPathComponent("should-not-exist.txt")
        let writeArgs = try encodeArgs(["file_path": writeTarget.path, "content": "danger"])
        try assertExternalAutoPromptsControlRequest(
            dir: dir,
            toolName: "Write",
            callID: "call_write_1",
            args: writeArgs
        )
        XCTAssertFalse(FileManager.default.fileExists(atPath: writeTarget.path), "未確認前 Write 不得建立檔案")

        // Edit：送 control_request，不改檔
        let editTarget = dir.appendingPathComponent("edit-target.txt")
        try "before".write(to: editTarget, atomically: true, encoding: .utf8)
        let editArgs = try encodeArgs(["file_path": editTarget.path, "old_string": "before", "new_string": "after"])
        try assertExternalAutoPromptsControlRequest(
            dir: dir,
            toolName: "Edit",
            callID: "call_edit_1",
            args: editArgs
        )
        XCTAssertEqual(try String(contentsOf: editTarget, encoding: .utf8), "before", "未確認前 Edit 不得修改檔案")

        // Bash：送 control_request，不執行指令
        let bashSentinel = dir.appendingPathComponent("bash-should-not-run.txt")
        let bashArgs = try encodeArgs(["command": "touch \"\(bashSentinel.path)\"", "description": "create sentinel"])
        try assertExternalAutoPromptsControlRequest(
            dir: dir,
            toolName: "Bash",
            callID: "call_bash_1",
            args: bashArgs
        )
        XCTAssertFalse(FileManager.default.fileExists(atPath: bashSentinel.path), "未確認前 Bash 不得執行")
    }

    private func assertExternalAutoPromptsControlRequest(
        dir: URL,
        toolName: String,
        callID: String,
        args: String
    ) throws {
        let bridge = makeExternalBridge(dir: dir, mode: "auto")
        defer { bridge.close() }

        var sseCalls = 0
        bridge.sseFactory = { _, _, onEvent, onDone in
            sseCalls += 1
            onEvent([
                "choices": [[
                    "delta": [
                        "tool_calls": [[
                            "index": 0,
                            "id": callID,
                            "type": "function",
                            "function": ["name": toolName, "arguments": args]
                        ]]
                    ],
                    "finish_reason": "tool_calls"
                ]]
            ])
            onDone(nil)
            return nil
        }

        var emitted: [[String: Any]] = []
        bridge.emit = { emitted.append($0) }

        sendUserMessage(bridge, text: "請執行 \(toolName)")

        XCTAssertEqual(sseCalls, 1, "\(toolName) 等待確認時不應送出下一輪請求")
        let controlRequests = emitted.filter { ($0["type"] as? String) == "control_request" }
        XCTAssertEqual(controlRequests.count, 1, "外部模型在 auto 模式下呼叫 \(toolName) 必須送出 control_request")
        let req = try XCTUnwrap(controlRequests.first?["request"] as? [String: Any])
        XCTAssertEqual(req["subtype"] as? String, "can_use_tool")
        XCTAssertEqual(req["tool_name"] as? String, toolName)
        XCTAssertEqual(req["tool_use_id"] as? String, callID)
        XCTAssertFalse(emitted.contains { ($0["type"] as? String) == "result" }, "尚未確認前不應結束這一輪")
    }

    func testExternalAutoModeAllowsReadInsideWorkingDirectoryDirectly() throws {
        let dir = try makeTempDir("ext-perm-read-inside")
        let file = dir.appendingPathComponent("inside.txt")
        try "工作資料夾內的內容".write(to: file, atomically: true, encoding: .utf8)
        let readArgs = try encodeArgs(["file_path": file.path])

        let bridge = makeExternalBridge(dir: dir, mode: "auto")
        defer { bridge.close() }

        var capturedBodies: [[String: Any]] = []
        bridge.sseFactory = { request, _, onEvent, onDone in
            if let body = try? self.decodeBody(request) {
                capturedBodies.append(body)
            }
            if capturedBodies.count == 1 {
                onEvent([
                    "choices": [[
                        "delta": [
                            "tool_calls": [[
                                "index": 0,
                                "id": "call_read_inside",
                                "type": "function",
                                "function": ["name": "Read", "arguments": readArgs]
                            ]]
                        ],
                        "finish_reason": "tool_calls"
                    ]]
                ])
                onDone(nil)
            } else {
                onEvent([
                    "choices": [[
                        "delta": ["content": "讀完了"],
                        "finish_reason": "stop"
                    ]]
                ])
                onDone(nil)
            }
            return nil
        }

        var emitted: [[String: Any]] = []
        let doneExp = expectation(description: "read inside completed")
        var fulfilled = false
        bridge.emit = { event in
            emitted.append(event)
            if !fulfilled, (event["type"] as? String) == "result" {
                fulfilled = true
                doneExp.fulfill()
            }
        }

        sendUserMessage(bridge, text: "讀 inside.txt")
        wait(for: [doneExp], timeout: 5)

        XCTAssertEqual(emitted.filter { ($0["type"] as? String) == "control_request" }.count, 0, "工作資料夾內 Read 不應跳權限")
        XCTAssertEqual(capturedBodies.count, 2)
        let secondMsgs = try XCTUnwrap(capturedBodies[1]["messages"] as? [[String: Any]])
        let toolMsg = try XCTUnwrap(secondMsgs.first { ($0["role"] as? String) == "tool" })
        XCTAssertTrue((toolMsg["content"] as? String)?.contains("工作資料夾內的內容") == true)
    }

    func testExternalBypassPermissionsRunsBashDirectly() throws {
        let dir = try makeTempDir("ext-perm-bypass-bash")
        let marker = dir.appendingPathComponent("bash-bypass.txt")
        let bashArgs = try encodeArgs([
            "command": "printf 'bypass-ok' > \"\(marker.path)\" && echo bash-done",
            "description": "write marker"
        ])

        let bridge = makeExternalBridge(dir: dir, mode: "bypassPermissions")
        defer { bridge.close() }

        var capturedBodies: [[String: Any]] = []
        bridge.sseFactory = { request, _, onEvent, onDone in
            if let body = try? self.decodeBody(request) {
                capturedBodies.append(body)
            }
            if capturedBodies.count == 1 {
                onEvent([
                    "choices": [[
                        "delta": [
                            "tool_calls": [[
                                "index": 0,
                                "id": "call_bash_bypass",
                                "type": "function",
                                "function": ["name": "Bash", "arguments": bashArgs]
                            ]]
                        ],
                        "finish_reason": "tool_calls"
                    ]]
                ])
                onDone(nil)
            } else {
                onEvent([
                    "choices": [[
                        "delta": ["content": "執行完成"],
                        "finish_reason": "stop"
                    ]]
                ])
                onDone(nil)
            }
            return nil
        }

        var emitted: [[String: Any]] = []
        let doneExp = expectation(description: "bypassPermissions bash completed")
        var fulfilled = false
        bridge.emit = { event in
            emitted.append(event)
            if !fulfilled, (event["type"] as? String) == "result" {
                fulfilled = true
                doneExp.fulfill()
            }
        }

        sendUserMessage(bridge, text: "跑指令")
        wait(for: [doneExp], timeout: 10)

        XCTAssertEqual(emitted.filter { ($0["type"] as? String) == "control_request" }.count, 0, "bypassPermissions 下 Bash 不應跳權限")
        XCTAssertEqual(try String(contentsOf: marker, encoding: .utf8), "bypass-ok")
        XCTAssertEqual(capturedBodies.count, 2)
        let secondMsgs = try XCTUnwrap(capturedBodies[1]["messages"] as? [[String: Any]])
        let toolMsg = try XCTUnwrap(secondMsgs.first { ($0["role"] as? String) == "tool" })
        XCTAssertTrue((toolMsg["content"] as? String)?.contains("bash-done") == true)
    }

    func testMlxAutoModeUnchangedAndPermissionMatrix() throws {
        // 權限判斷矩陣驗證
        XCTAssertTrue(LocalBridge.shouldAutoApproveTool(name: "Write", mode: "auto", isExternal: false, readInside: false, writeInside: false, alwaysAllowed: false))
        XCTAssertTrue(LocalBridge.shouldAutoApproveTool(name: "Edit", mode: "auto", isExternal: false, readInside: false, writeInside: false, alwaysAllowed: false))
        XCTAssertTrue(LocalBridge.shouldAutoApproveTool(name: "Bash", mode: "auto", isExternal: false, readInside: false, writeInside: false, alwaysAllowed: false))

        XCTAssertFalse(LocalBridge.shouldAutoApproveTool(name: "Write", mode: "auto", isExternal: true, readInside: false, writeInside: false, alwaysAllowed: false))
        XCTAssertFalse(LocalBridge.shouldAutoApproveTool(name: "Edit", mode: "auto", isExternal: true, readInside: false, writeInside: false, alwaysAllowed: false))
        XCTAssertFalse(LocalBridge.shouldAutoApproveTool(name: "Bash", mode: "auto", isExternal: true, readInside: false, writeInside: false, alwaysAllowed: false))
        XCTAssertFalse(LocalBridge.shouldAutoApproveTool(name: "Read", mode: "auto", isExternal: true, readInside: false, writeInside: false, alwaysAllowed: false))

        // 外部模型其他模式／放行規則不變
        XCTAssertTrue(LocalBridge.shouldAutoApproveTool(name: "Read", mode: "auto", isExternal: true, readInside: true, writeInside: false, alwaysAllowed: false))
        XCTAssertTrue(LocalBridge.shouldAutoApproveTool(name: "Write", mode: "acceptEdits", isExternal: true, readInside: false, writeInside: true, alwaysAllowed: false))
        XCTAssertFalse(LocalBridge.shouldAutoApproveTool(name: "Write", mode: "acceptEdits", isExternal: true, readInside: false, writeInside: false, alwaysAllowed: false))
        XCTAssertFalse(LocalBridge.shouldAutoApproveTool(name: "Bash", mode: "acceptEdits", isExternal: true, readInside: false, writeInside: false, alwaysAllowed: false))
        XCTAssertTrue(LocalBridge.shouldAutoApproveTool(name: "Bash", mode: "bypassPermissions", isExternal: true, readInside: false, writeInside: false, alwaysAllowed: false))
        XCTAssertTrue(LocalBridge.shouldAutoApproveTool(name: "Bash", mode: "auto", isExternal: true, readInside: false, writeInside: false, alwaysAllowed: true))

        // 端對端對照：內建 mlx 模型在 mode == "auto" 下 Write 直接執行
        let dir = try makeTempDir("mlx-perm-auto")
        let createdFile = dir.appendingPathComponent("mlx-auto-created.txt")
        let writeArgs = try encodeArgs(["file_path": createdFile.path, "content": "mlx-ok"])

        let mlxBridge = makeMlxBridge(dir: dir, mode: "auto")
        defer { mlxBridge.close() }

        var requests = 0
        mlxBridge.sseFactory = { _, _, onEvent, onDone in
            requests += 1
            if requests == 1 {
                onEvent([
                    "choices": [[
                        "delta": [
                            "tool_calls": [[
                                "index": 0,
                                "id": "call_mlx_write",
                                "type": "function",
                                "function": ["name": "Write", "arguments": writeArgs]
                            ]]
                        ],
                        "finish_reason": "tool_calls"
                    ]]
                ])
                onDone(nil)
            } else {
                onEvent(["choices": [["delta": ["content": "寫好了"], "finish_reason": "stop"]]])
                onDone(nil)
            }
            return nil
        }

        var emitted: [[String: Any]] = []
        let doneExp = expectation(description: "mlx auto write completed")
        var fulfilled = false
        mlxBridge.emit = { event in
            emitted.append(event)
            if !fulfilled, (event["type"] as? String) == "result" {
                fulfilled = true
                doneExp.fulfill()
            }
        }

        sendUserMessage(mlxBridge, text: "寫檔")
        wait(for: [doneExp], timeout: 5)

        XCTAssertEqual(emitted.filter { ($0["type"] as? String) == "control_request" }.count, 0, "內建 mlx 在 auto 模式下不應跳權限")
        XCTAssertEqual(try String(contentsOf: createdFile, encoding: .utf8), "mlx-ok")
    }

    // MARK: - 7c: Read 限量（400 行、offset 續讀、12_000 字上限、內建不變）與工具輸出截斷

    func testExternalReadDefaultLimitOffsetAndCharCapWithMlxUnchanged() throws {
        let dir = try makeTempDir("ext-read-limit")

        // 1000 行暫存檔
        let file1000 = dir.appendingPathComponent("lines-1000.txt")
        let content1000 = (1...1000).map { "line-\($0)" }.joined(separator: "\n")
        try content1000.write(to: file1000, atomically: true, encoding: .utf8)

        // 外部預設只回 400 行，結尾帶還有 600 行、offset=401
        let (extFirst, extFirstOK) = LocalBridge.file("Read", ["file_path": file1000.path], dir: dir.path, external: true)
        XCTAssertTrue(extFirstOK)
        XCTAssertTrue(extFirst.contains("\tline-1\n"))
        XCTAssertTrue(extFirst.contains("\tline-400\n"))
        XCTAssertFalse(extFirst.contains("\tline-401\n"))
        XCTAssertTrue(extFirst.hasSuffix("…（還有 600 行沒顯示，用 offset=401 繼續讀）"))

        // 給 offset=401 能接著讀 401~800
        let (extSecond, extSecondOK) = LocalBridge.file("Read", ["file_path": file1000.path, "offset": 401], dir: dir.path, external: true)
        XCTAssertTrue(extSecondOK)
        XCTAssertFalse(extSecond.contains("\tline-400\n"))
        XCTAssertTrue(extSecond.contains("\tline-401\n"))
        XCTAssertTrue(extSecond.contains("\tline-800\n"))
        XCTAssertFalse(extSecond.contains("\tline-801\n"))
        XCTAssertTrue(extSecond.hasSuffix("…（還有 200 行沒顯示，用 offset=801 繼續讀）"))

        // 給 offset=801 讀完 801~1000，沒有剩餘行提示
        let (extThird, extThirdOK) = LocalBridge.file("Read", ["file_path": file1000.path, "offset": 801], dir: dir.path, external: true)
        XCTAssertTrue(extThirdOK)
        XCTAssertTrue(extThird.contains("\tline-801\n"))
        XCTAssertTrue(extThird.contains("\tline-1000\n"))
        XCTAssertFalse(extThird.contains("繼續讀"))

        // 內建模型預設不變（預設 2000 行，一次讀完 1000 行、無分頁提示）
        let (mlxAll, mlxAllOK) = LocalBridge.file("Read", ["file_path": file1000.path], dir: dir.path)
        XCTAssertTrue(mlxAllOK)
        XCTAssertTrue(mlxAll.contains("\tline-1\n"))
        XCTAssertTrue(mlxAll.contains("\tline-1000\n"))
        XCTAssertFalse(mlxAll.contains("繼續讀"))

        // 字數上限 24_000 截斷（60 行、每行約 1010 字，總計超過 60_000 字）
        let bigFile = dir.appendingPathComponent("big-lines.txt")
        let padding = String(repeating: "x", count: 1000)
        let bigContent = (1...60).map { "row-\($0)-\(padding)" }.joined(separator: "\n")
        try bigContent.write(to: bigFile, atomically: true, encoding: .utf8)

        let (extBig, extBigOK) = LocalBridge.file("Read", ["file_path": bigFile.path], dir: dir.path, external: true)
        XCTAssertTrue(extBigOK)
        XCTAssertLessThanOrEqual(extBig.count, LocalBridge.externalToolResultCharLimit, "外部 Read 單次輸出不得超過 12_000 字")

        let shownRowNumbers = extBig
            .split(separator: "\n")
            .compactMap { line -> Int? in
                guard let tabIndex = line.firstIndex(of: "\t") else { return nil }
                return Int(line[..<tabIndex].trimmingCharacters(in: .whitespaces))
            }
        let lastShownLine = try XCTUnwrap(shownRowNumbers.last)
        XCTAssertGreaterThan(lastShownLine, 1)
        XCTAssertLessThan(lastShownLine, 60)
        let expectedRemaining = 60 - lastShownLine
        let expectedNextOffset = lastShownLine + 1
        XCTAssertTrue(
            extBig.hasSuffix("…（還有 \(expectedRemaining) 行沒顯示，用 offset=\(expectedNextOffset) 繼續讀）"),
            "因字數上限截斷時應精準計算剩餘行數與下一個 offset，實際尾端：\(extBig.suffix(80))"
        )

        // 用回報的 offset 續讀，第一行應正好接上（不漏行不重複）
        let (extBigNext, extBigNextOK) = LocalBridge.file("Read", ["file_path": bigFile.path, "offset": expectedNextOffset], dir: dir.path, external: true)
        XCTAssertTrue(extBigNextOK)
        XCTAssertTrue(extBigNext.hasPrefix(String(format: "%6d\trow-%d-", expectedNextOffset, expectedNextOffset)))

        // 對照：內建模型讀同一份 60_000 字檔案不會在 12_000 字截斷（上限 100_000）
        let (mlxBig, mlxBigOK) = LocalBridge.file("Read", ["file_path": bigFile.path], dir: dir.path)
        XCTAssertTrue(mlxBigOK)
        XCTAssertTrue(mlxBig.contains("\trow-60-"))
    }

    func testExternalToolResultTruncationForModelAndNotMlx() throws {
        let over = String(repeating: "a", count: 13_000)
        let exact = String(repeating: "b", count: 12_000)

        let extTruncated = LocalBridge.truncateToolResultForModel(over, external: true)
        XCTAssertEqual(extTruncated, String(repeating: "a", count: 7_200) + "\n…（中間省略 1000 字）…\n" + String(repeating: "a", count: 4_800))
        XCTAssertEqual(LocalBridge.truncateToolResultForModel(exact, external: true), exact)

        // 頭 60%／尾 40%：尾端的關鍵訊息（例如編譯錯誤）要保留
        let build = String(repeating: "x", count: 20_000) + "error: expected ';' at end"
        let cut = LocalBridge.truncateToolResultForModel(build, external: true)
        XCTAssertTrue(cut.hasSuffix("error: expected ';' at end"), "尾端要留住")
        XCTAssertTrue(cut.hasPrefix(String(repeating: "x", count: 7_200)))
        XCTAssertTrue(cut.contains("…（中間省略 \(build.count - 12_000) 字）…"))
        XCTAssertEqual(LocalBridge.truncateToolResultForModel(over, external: false), over, "內建模型不應截斷")

        // 端對端驗證：外部模型 Bash 輸出 13_000 字時，送進下一輪 messages 的 role=tool 內容被截斷
        let dir = try makeTempDir("ext-finish-tool-trunc")
        let bashArgs = try encodeArgs([
            "command": "awk 'BEGIN { for (i = 0; i < 1300; i++) printf \"0123456789\" }'",
            "description": "emit 13000 chars"
        ])
        let bridge = makeExternalBridge(dir: dir, mode: "bypassPermissions")
        defer { bridge.close() }

        var capturedBodies: [[String: Any]] = []
        bridge.sseFactory = { request, _, onEvent, onDone in
            if let body = try? self.decodeBody(request) {
                capturedBodies.append(body)
            }
            if capturedBodies.count == 1 {
                onEvent([
                    "choices": [[
                        "delta": [
                            "tool_calls": [[
                                "index": 0,
                                "id": "call_long_bash",
                                "type": "function",
                                "function": ["name": "Bash", "arguments": bashArgs]
                            ]]
                        ],
                        "finish_reason": "tool_calls"
                    ]]
                ])
                onDone(nil)
            } else {
                onEvent(["choices": [["delta": ["content": "已收到"], "finish_reason": "stop"]]])
                onDone(nil)
            }
            return nil
        }

        var emitted: [[String: Any]] = []
        let doneExp = expectation(description: "long bash finished")
        var fulfilled = false
        bridge.emit = { event in
            emitted.append(event)
            if !fulfilled, (event["type"] as? String) == "result" {
                fulfilled = true
                doneExp.fulfill()
            }
        }

        sendUserMessage(bridge, text: "印 13000 字")
        wait(for: [doneExp], timeout: 10)

        XCTAssertEqual(capturedBodies.count, 2)
        let secondMsgs = try XCTUnwrap(capturedBodies[1]["messages"] as? [[String: Any]])
        let toolMsg = try XCTUnwrap(secondMsgs.first { ($0["role"] as? String) == "tool" })
        let toolContent = try XCTUnwrap(toolMsg["content"] as? String)
        XCTAssertTrue(toolContent.contains("…（中間省略 1000 字）…"))
        XCTAssertEqual(toolContent.count, 12_000 + "\n…（中間省略 1000 字）…\n".count)
    }

    private func externalBashToolContent(command: String) throws -> String {
        let dir = try makeTempDir("ext-bash-tail")
        let bashArgs = try encodeArgs([
            "command": command,
            "description": "emit long output"
        ])
        let bridge = makeExternalBridge(dir: dir, mode: "bypassPermissions")
        defer { bridge.close() }

        var capturedBodies: [[String: Any]] = []
        bridge.sseFactory = { request, _, onEvent, onDone in
            if let body = try? self.decodeBody(request) {
                capturedBodies.append(body)
            }
            if capturedBodies.count == 1 {
                onEvent([
                    "choices": [[
                        "delta": [
                            "tool_calls": [[
                                "index": 0,
                                "id": "call_long_bash",
                                "type": "function",
                                "function": ["name": "Bash", "arguments": bashArgs]
                            ]]
                        ],
                        "finish_reason": "tool_calls"
                    ]]
                ])
                onDone(nil)
            } else {
                onEvent(["choices": [["delta": ["content": "已收到"], "finish_reason": "stop"]]])
                onDone(nil)
            }
            return nil
        }

        var emitted: [[String: Any]] = []
        let doneExp = expectation(description: "long bash finished")
        var fulfilled = false
        bridge.emit = { event in
            emitted.append(event)
            if !fulfilled, (event["type"] as? String) == "result" {
                fulfilled = true
                doneExp.fulfill()
            }
        }

        sendUserMessage(bridge, text: "印很長的輸出")
        wait(for: [doneExp], timeout: 10)

        XCTAssertEqual(capturedBodies.count, 2)
        let secondMsgs = try XCTUnwrap(capturedBodies[1]["messages"] as? [[String: Any]])
        let toolMsg = try XCTUnwrap(secondMsgs.first { ($0["role"] as? String) == "tool" })
        let toolContent = try XCTUnwrap(toolMsg["content"] as? String)
        return toolContent
    }

    func testExternalBashKeepsHeadAndTailOfHugeOutput() throws {
        // 4 萬字（沒超過讀取上限）：尾端的編譯錯誤要保留，前段也在
        let mid = try externalBashToolContent(command: "awk 'BEGIN { printf \"HEAD-MARK\"; for (i = 0; i < 4000; i++) printf \"0123456789\"; printf \"\\nerror: TAIL-MARK-40K\\n\" }'; exit 2")
        XCTAssertTrue(mid.hasPrefix("HEAD-MARK"), "頭要留")
        XCTAssertTrue(mid.contains("字）…"), "中間要註明省略")
        XCTAssertTrue(mid.contains("error: TAIL-MARK-40K"), "尾端要留")
        XCTAssertTrue(mid.hasSuffix("（結束代碼 2）"), "結束代碼在最尾端")
        XCTAssertLessThanOrEqual(mid.count, 12_000 + 200)

        // 15 萬字（超過 12 萬位元組讀取上限，前段被丟）：尾端仍要留住
        let huge = try externalBashToolContent(command: "awk 'BEGIN { printf \"HEAD-MARK\"; for (i = 0; i < 15000; i++) printf \"0123456789\"; printf \"\\nerror: TAIL-MARK-150K\\n\" }'")
        XCTAssertTrue(huge.hasPrefix("（輸出共 150032 位元組，超過讀取上限"), "超過讀取上限的說明要在最前面、模型看得到並含正確總量，實際：\(huge.prefix(60))")
        XCTAssertTrue(huge.contains("HEAD-MARK"))
        XCTAssertTrue(huge.contains("error: TAIL-MARK-150K"), "超過讀取上限時尾端也要留")
        XCTAssertLessThanOrEqual(huge.count, 12_000 + 200)
    }

    // MARK: - 7d: 外部模型完整工具迴圈（tool_calls -> role=tool -> 最終回覆＋紀錄＋取樣參數與 logit_bias 延續）

    func testExternalToolLoopReadFileAndFinishWithTranscript() throws {
        let dir = try makeTempDir("ext-tool-loop")
        let targetFile = dir.appendingPathComponent("notes.txt")
        try "第一行測試內容\n第二行關鍵字：ALPHA-946".write(to: targetFile, atomically: true, encoding: .utf8)

        let biasFile = dir.appendingPathComponent("zhtw-bias.json")
        try #"{"42": 2.5, "99": -4.0}"#.write(to: biasFile, atomically: true, encoding: .utf8)
        let savedBiasPath = LocalBridge.testLogitBiasPath
        LocalBridge.testLogitBiasPath = biasFile.path
        defer { LocalBridge.testLogitBiasPath = savedBiasPath }

        // A2 改走非阻塞 convertCachedOrTable：隔離系統 opencc 並清快取，確保此測試不依賴本機 opencc 或先前快取
        let savedOpenCCOverride = S2T.testOpenCCExecutableOverride
        S2T.testOpenCCExecutableOverride = "/nonexistent/opencc"
        S2T.clearOpenCCCache()
        defer {
            S2T.openCC.drainPrewarmForTest()
            S2T.testOpenCCExecutableOverride = savedOpenCCOverride
            S2T.clearOpenCCCache()
        }

        let fullArgs = try encodeArgs(["file_path": targetFile.path])
        let splitIdx = fullArgs.index(fullArgs.startIndex, offsetBy: fullArgs.count / 2)
        let argsPart1 = String(fullArgs[..<splitIdx])
        let argsPart2 = String(fullArgs[splitIdx...])

        let bridge = makeExternalBridge(dir: dir, mode: "auto", effort: "high")
        defer { bridge.close() }

        var capturedBodies: [[String: Any]] = []
        bridge.sseFactory = { request, _, onEvent, onDone in
            if let body = try? self.decodeBody(request) {
                capturedBodies.append(body)
            }
            if capturedBodies.count == 1 {
                onEvent(["choices": [["delta": ["reasoning_content": "先检查文件内容"]]]])
                onEvent([
                    "choices": [[
                        "delta": [
                            "tool_calls": [[
                                "index": 0,
                                "id": "call_read_1",
                                "type": "function",
                                "function": ["name": "Read", "arguments": argsPart1]
                            ]]
                        ]
                    ]]
                ])
                onEvent([
                    "choices": [[
                        "delta": [
                            "tool_calls": [[
                                "index": 0,
                                "function": ["arguments": argsPart2]
                            ]]
                        ],
                        "finish_reason": "tool_calls"
                    ]]
                ])
                onDone(nil)
            } else {
                onEvent([
                    "choices": [[
                        "delta": ["content": "这是 ALPHA-946 的测试结果"],
                        "finish_reason": "stop"
                    ]],
                    "usage": ["prompt_tokens": 120, "completion_tokens": 18]
                ])
                onDone(nil)
            }
            return nil
        }

        var emitted: [[String: Any]] = []
        let doneExp = expectation(description: "tool loop finished")
        var fulfilled = false
        bridge.emit = { event in
            emitted.append(event)
            if !fulfilled, (event["type"] as? String) == "result" {
                fulfilled = true
                doneExp.fulfill()
            }
        }

        sendUserMessage(bridge, text: "幫我看 notes.txt 裡有什麼關鍵字")
        wait(for: [doneExp], timeout: 5)

        // 兩次請求都走同一套組裝（含 tools、取樣參數、logit_bias）
        XCTAssertEqual(capturedBodies.count, 2, "工具迴圈應送出兩次模型請求")
        for (idx, body) in capturedBodies.enumerated() {
            XCTAssertEqual(toolNames(in: body), ["Read", "Write", "Edit", "Bash"], "第 \(idx + 1) 輪應帶 tools")
            XCTAssertEqual((body["temperature"] as? NSNumber)?.doubleValue ?? -1, 0.6, accuracy: 1e-9)
            XCTAssertEqual((body["top_p"] as? NSNumber)?.doubleValue ?? -1, 0.95, accuracy: 1e-9)
            XCTAssertEqual((body["top_k"] as? NSNumber)?.intValue, 20)
            XCTAssertEqual((body["presence_penalty"] as? NSNumber)?.doubleValue ?? -1, 1.5, accuracy: 1e-9)
            XCTAssertEqual((body["frequency_penalty"] as? NSNumber)?.doubleValue ?? -1, 0.1, accuracy: 1e-9)
            let bias = body["logit_bias"] as? [String: Double]
            XCTAssertEqual(bias?["42"], 2.5, "第 \(idx + 1) 輪應持續帶上 logit_bias")
        }

        // 第二次請求的 messages 結構：system -> user -> assistant(tool_calls) -> tool(result)
        let secondMsgs = try XCTUnwrap(capturedBodies[1]["messages"] as? [[String: Any]])
        XCTAssertEqual(secondMsgs.count, 4)
        XCTAssertEqual(secondMsgs[0]["role"] as? String, "system")
        XCTAssertEqual(secondMsgs[1]["role"] as? String, "user")
        XCTAssertEqual(secondMsgs[2]["role"] as? String, "assistant")
        let assistantToolCalls = try XCTUnwrap(secondMsgs[2]["tool_calls"] as? [[String: Any]])
        XCTAssertEqual(assistantToolCalls.count, 1)
        XCTAssertEqual(assistantToolCalls[0]["id"] as? String, "call_read_1")
        XCTAssertEqual((assistantToolCalls[0]["function"] as? [String: Any])?["name"] as? String, "Read")

        XCTAssertEqual(secondMsgs[3]["role"] as? String, "tool")
        XCTAssertEqual(secondMsgs[3]["tool_call_id"] as? String, "call_read_1")
        let toolResultText = try XCTUnwrap(secondMsgs[3]["content"] as? String)
        XCTAssertTrue(toolResultText.contains("第一行測試內容"))
        XCTAssertTrue(toolResultText.contains("ALPHA-946"))

        // 最終事件：無權限阻攔、有 assistant 文字事件、result 成功
        XCTAssertEqual(emitted.filter { ($0["type"] as? String) == "control_request" }.count, 0)
        let assistantTextEvents = emitted.filter { event in
            guard (event["type"] as? String) == "assistant",
                  let msg = event["message"] as? [String: Any],
                  let blocks = msg["content"] as? [[String: Any]] else { return false }
            return blocks.contains { ($0["type"] as? String) == "text" && (($0["text"] as? String)?.contains("ALPHA-946") == true) }
        }
        XCTAssertEqual(assistantTextEvents.count, 1, "應送出最終 assistant 文字事件")
        let finalTextBlock = (((assistantTextEvents.first?["message"] as? [String: Any])?["content"] as? [[String: Any]])?.first?["text"]) as? String
        // A2：closeOpen() 改走非阻塞 convertCachedOrTable，未預熱單行先走字表（「结」不在 S2T.table，歷史重載才走完整 OpenCC）
        XCTAssertEqual(finalTextBlock, "這是 ALPHA-946 的測試结果")

        let resultEvent = try XCTUnwrap(emitted.first { ($0["type"] as? String) == "result" })
        XCTAssertEqual(resultEvent["is_error"] as? Bool, false)

        // 紀錄檔：含 user、tool_use、tool_result、原始 assistant 文字（未簡轉繁）
        let rawTranscript = try String(contentsOf: bridge.transcriptURL, encoding: .utf8)
        XCTAssertTrue(rawTranscript.contains("\"type\":\"tool_use\""), "紀錄檔應含 tool_use")
        XCTAssertTrue(rawTranscript.contains("\"name\":\"Read\""), "紀錄檔應含 Read 工具名稱")
        XCTAssertTrue(rawTranscript.contains("\"type\":\"tool_result\""), "紀錄檔應含 tool_result")
        XCTAssertTrue(rawTranscript.contains("ALPHA-946"), "紀錄檔應含讀回的檔案內容")
        XCTAssertTrue(rawTranscript.contains("这是 ALPHA-946 的测试结果"), "紀錄檔應保留模型原始回覆")
    }
}

extension ExternalQwenToolsTests {
    private typealias Step = (text: String, name: String, args: String)

    private func runAgentLoop(_ dir: URL, truncateFirst: Bool = false, onCompact: @escaping () -> Void = {}, respond: @escaping (Int, [[String: Any]]) -> Step?) -> (Int, String?) {
        let bridge = makeExternalBridge(dir: dir, mode: "bypassPermissions")
        defer { bridge.close() }
        bridge.toolGateIncludeProjectSettings = false
        bridge.summarizeForCompact = { _, _, done in
            onCompact()
            done(nil, "測試不呼叫外部摘要服務")
        }
        var count = 0
        var error: String?
        let done = expectation(description: "工具迴圈結束")
        bridge.emit = { event in
            guard event["type"] as? String == "result" else { return }
            if event["is_error"] as? Bool == true { error = event["result"] as? String ?? "" }
            done.fulfill()
        }
        bridge.sseFactory = { request, _, event, finish in
            count += 1
            let body = try? self.decodeBody(request)
            let messages = body?["messages"] as? [[String: Any]] ?? []
            if count <= 6, let step = respond(count, messages) {
                let call: [String: Any] = ["index": 0, "id": "id-\(count)", "type": "function",
                    "function": ["name": step.name, "arguments": step.args]]
                let delta: [String: Any] = ["content": step.text, "tool_calls": [call]]
                event(["choices": [["delta": delta, "finish_reason": truncateFirst && count == 1 ? "length" : "tool_calls"]]])
            } else {
                event(["choices": [["delta": ["content": "完成檔案修改"], "finish_reason": "stop"]], "usage": ["prompt_tokens": 50, "completion_tokens": 2]])
            }
            finish(nil)
            return nil
        }
        sendUserMessage(bridge, text: "建立範例")
        wait(for: [done], timeout: 10)
        return (count, error)
    }

    func testAgentLoopSmallWindowPreservesWriteAndEdits() throws {
        let saved = ExternalModelServer.shared
        defer { ExternalModelServer.shared = saved }
        let payload = #"{"data":[{"id":"qwen4-35b-a3b-custom-qwen4-zhtw","context_length":4096}]}"#
        ExternalModelServer.shared = ExternalModelServer(baseURLProvider: { "http://127.0.0.1:8080/v1" },
            fetcher: { _ in .success(statusCode: 200, data: Data(payload.utf8)) }, log: { _, _ in }, notify: {})
        ExternalModelServer.shared.refreshSync(isLaunch: true)
        let dir = try makeTempDir()
        let path = dir.appendingPathComponent("paint.py").path
        let source = "n=0\n" + String(repeating: "#" + String(repeating: "x", count: 110) + "\n", count: 179)
        let write = try encodeArgs(["file_path": path, "content": source])
        let edits = try (0..<3).map { try encodeArgs(["file_path": path, "old_string": "n=\($0)", "new_string": "n=\($0 + 1)"]) }
        var starts = 0
        var compacted = false
        let (count, error) = runAgentLoop(dir, onCompact: { compacted = true }) { _, messages in
            // 假伺服器超過視窗時只看得到原始需求，於是重頭開始。
            let wire = try! self.encodeArgs(["messages": messages])
            let visible = LocalCompact.estimateTokens(wire) <= 4096 ? messages : []
            let results = visible.filter { $0["role"] as? String == "tool" }
            if results.isEmpty {
                starts += 1
                return ("我先建立一份可執行的範例程式。", "Write", write)
            }
            let ids = visible.flatMap { $0["tool_calls"] as? [[String: Any]] ?? [] }.compactMap { $0["id"] as? String }
            XCTAssertEqual(ids, results.compactMap { $0["tool_call_id"] as? String })
            XCTAssertTrue((results[0]["content"] as? String)?.contains("180") == true)
            guard results.count <= edits.count else { return nil }
            return ("", "Edit", edits[results.count - 1])
        }
        XCTAssertNil(error)
        XCTAssertTrue(compacted, "fit 前的原始用量已超過 4K 視窗的壓縮門檻")
        XCTAssertEqual(starts, 1)
        XCTAssertEqual(count, 5)
        XCTAssertTrue(try String(contentsOfFile: path, encoding: .utf8).hasPrefix("n=3\n"))
    }

    func testAgentLoopStopsDuplicateArgumentsOrOpening() throws {
        for name in ["Write", "Read"] {
            let dir = try makeTempDir()
            let path = dir.appendingPathComponent("sample.txt").path
            let write = try encodeArgs(["file_path": path, "content": "one"])
            let read = try encodeArgs(["file_path": path])
            let (count, error) = runAgentLoop(dir) { n, _ in
                if n == 1 { return ("", "Write", write) }
                if name == "Write" { return ("", name, " " + write) }
                return ("我先確認一下工作環境。", name, n == 2 ? read : " " + read)
            }
            XCTAssertEqual(count, name == "Write" ? 2 : 3)
            XCTAssertTrue(error?.contains(name == "Write" ? "Write" : "開場") == true)
            XCTAssertEqual(try String(contentsOfFile: path, encoding: .utf8), "one")
        }
    }

    func testAgentLoopSharedOpeningAcrossCallsAndChanges() throws {
        let dir = try makeTempDir()
        let path = dir.appendingPathComponent("sample.txt").path
        let opening = "我先確認一下工作環境。"
        let read = try encodeArgs(["file_path": path])
        let steps: [Step] = [
            (opening, "Write", try encodeArgs(["file_path": path, "content": "one"])),
            (opening, "Read", read),
            (opening, "Read", try encodeArgs(["file_path": path, "offset": 1])),
            (opening, "Write", try encodeArgs(["file_path": path, "content": "two"])),
            (opening, "Read", read)
        ]
        let (count, error) = runAgentLoop(dir) { n, _ in n <= steps.count ? steps[n - 1] : nil }
        XCTAssertNil(error)
        XCTAssertEqual(count, steps.count + 1)
        XCTAssertEqual(try String(contentsOfFile: path, encoding: .utf8), "two")
    }

    func testAgentLoopRetriesFailedEditAfterCreatingFile() throws {
        let dir = try makeTempDir()
        let path = dir.appendingPathComponent("sample.txt").path
        let edit = try encodeArgs(["file_path": path, "old_string": "one", "new_string": "two"])
        let write = try encodeArgs(["file_path": path, "content": "one"])
        let (count, error) = runAgentLoop(dir) { n, _ in
            switch n {
            case 1, 3: return ("現在修改檔案。", "Edit", edit)
            case 2: return ("", "Write", write)
            default: return nil
            }
        }
        XCTAssertNil(error)
        XCTAssertEqual(count, 4)
        XCTAssertEqual(try String(contentsOfFile: path, encoding: .utf8), "two")
    }

    func testAgentLoopOnlyRecordsSuccessfulWrites() {
        for name in ["Write", "Edit"] {
            var loop = LocalToolLoop()
            let args = #"{"file_path":"sample.txt"}"#
            XCTAssertFalse(loop.repeatedCall(name, args: args))
            XCTAssertFalse(loop.repeatedCall(name, args: args))
            loop.succeeded(name, args: args)
            loop.succeeded("Bash", args: #"{"command":"mkdir tmp"}"#)
            XCTAssertTrue(loop.repeatedCall(name, args: args))
        }
    }
}

extension ExternalQwenToolsTests {
    func testAgentLoopKeepsLatestBatchAndExitStatus() throws {
        typealias Message = [String: Any]
        func call(_ id: String, _ name: String, _ args: String) -> Message {
            ["id": id, "type": "function", "function": ["name": name, "arguments": args]]
        }
        let output = String(repeating: "x", count: 6000)
        let read = call("r", "Read", #"{"file_path":"example.txt"}"#)
        let bash = call("b", "Bash", try encodeArgs(["command": "echo " + output]))
        let user: Message = ["role": "user", "content": "檢查結果"]
        let batch: [Message] = [
            ["role": "assistant", "content": "", "tool_calls": [read, bash]],
            ["role": "tool", "tool_call_id": "r", "content": "開頭" + output + "結尾"],
            ["role": "tool", "tool_call_id": "b", "content": output + "（結束代碼 7）"]
        ]
        let old = (0..<12).flatMap { _ in batch }
        let history = [user] + old + batch
        let intact = try XCTUnwrap(LocalToolContext.fit(history, budget: 3400, notes: [:]))
        XCTAssertEqual(intact.suffix(2).compactMap { $0["content"] as? String },
                       batch.suffix(2).compactMap { $0["content"] as? String })
        let near = try XCTUnwrap(LocalToolContext.fit(history, budget: 3000, notes: [:]))
        XCTAssertLessThanOrEqual(LocalToolContext.cost(near), 3000)
        XCTAssertGreaterThan((near.suffix(2).first?["content"] as? String)?.count ?? 0, 5000)
        let fitted = try XCTUnwrap(LocalToolContext.fit(history, budget: 350, notes: [:]))
        XCTAssertLessThanOrEqual(LocalToolContext.cost(fitted), 350)
        XCTAssertEqual(fitted.count, 4)
        let calls = try XCTUnwrap(fitted[1]["tool_calls"] as? [Message])
        XCTAssertEqual(calls.compactMap { $0["id"] as? String }, ["r", "b"])
        XCTAssertEqual(fitted.compactMap { $0["tool_call_id"] as? String }, ["r", "b"])
        let result = try XCTUnwrap(fitted[2]["content"] as? String)
        XCTAssertTrue(result.hasPrefix("開頭") && result.hasSuffix("結尾"))
        XCTAssertTrue((fitted[3]["content"] as? String)?.hasSuffix("（結束代碼 7）") == true)
        XCTAssertNil(LocalToolContext.fit(history, budget: 20, notes: [:]))
    }
}

extension ExternalQwenToolsTests {
    func testAgentLoopImageBudget() throws {
        typealias Message = [String: Any]
        func history(_ size: Int, _ count: Int) -> [Message] {
            let image: Message = ["type": "image_url", "image_url": ["url": "data:image/png;base64," + String(repeating: "A", count: size)]]
            let parts: [Message] = [["type": "text", "text": "看圖"]] + Array(repeating: image, count: count)
            return [["role": "user", "content": parts]]
        }
        let large = history(140000, 1)
        XCTAssertEqual(LocalToolContext.cost(large), LocalToolContext.cost(history(4, 1)))
        XCTAssertEqual(LocalToolContext.cost(history(4, 2)) - LocalToolContext.cost(large), 1024)
        let fitted = try XCTUnwrap(LocalToolContext.fit(large, budget: 1500, notes: [:]))
        XCTAssertTrue(NSArray(array: fitted).isEqual(to: large))
    }

    func testAgentLoopStateChanges() {
        let read = #"{"file_path":"a"}"#
        let test = #"{"command":"pytest"}"#
        for change in [("Write", "{}"), ("Edit", "{}"), ("Bash", #"{"command":"echo ok > a"}"#)] {
            var loop = LocalToolLoop()
            let opening = "現在執行測試驗證。"
            let batch = [(id: "1", name: "Bash", args: test)]
            XCTAssertFalse(loop.repeatedCall("Bash", args: test))
            loop.succeeded("Bash", args: test)
            XCTAssertFalse(loop.repeatedOpening(opening, tools: batch))
            XCTAssertFalse(loop.repeatedOpening(opening, tools: batch + [("2", "Read", read)]))
            XCTAssertFalse(loop.repeatedCall("Read", args: read))
            loop.succeeded("Bash", args: #"{"command":"cat a"}"#)
            XCTAssertTrue(loop.repeatedCall("Read", args: read))
            XCTAssertTrue(loop.repeatedCall("Bash", args: test))
            XCTAssertFalse(loop.repeatedCall(change.0, args: change.1))
            XCTAssertTrue(loop.repeatedCall("Read", args: read))
            XCTAssertTrue(loop.repeatedOpening(opening, tools: batch))
            loop.succeeded(change.0, args: change.1)
            XCTAssertFalse(loop.repeatedOpening(opening, tools: batch))
            XCTAssertFalse(loop.repeatedCall("Read", args: read))
            XCTAssertFalse(loop.repeatedCall("Bash", args: test))
            XCTAssertTrue(loop.repeatedCall(change.0, args: change.1))
        }
    }

    func testAgentLoopTruncatedRetryAndOpening() throws {
        let dir = try makeTempDir()
        let path = dir.appendingPathComponent("example.txt").path
        let write = try encodeArgs(["file_path": path, "content": "a"])
        let read = try encodeArgs(["file_path": path])
        let edit = try encodeArgs(["file_path": path, "old_string": "a", "new_string": "b"])
        let steps: [Step] = [
            ("好的，接下來繼續修改。建立檔案", "Write", write),
            ("好的，接下來繼續修改。建立檔案", "Write", write),
            ("好的，接下來繼續修改。讀取檔案", "Read", read),
            ("", "Edit", edit),
            ("完成檔案修改", "Read", read)
        ]
        let (count, error) = runAgentLoop(dir, truncateFirst: true) { n, _ in
            if n == 2 { XCTAssertFalse(FileManager.default.fileExists(atPath: path)) }
            return n <= steps.count ? steps[n - 1] : nil
        }
        XCTAssertNil(error)
        XCTAssertEqual(count, 6)
        XCTAssertEqual(try String(contentsOfFile: path, encoding: .utf8), "b")
    }
}
