import AppKit
import Combine

// 手機版接到 codenv 本體的地方（RemoteBackend 的實作）。所有碰 Store／Workspace 的事都丟回主執行緒做。
// 原則：不動使用者的版面、不另外寫一套規則。沒開在格子裡的對話用 Workspace.pane(for:) 開一個不擺進版面的 ChatPane
//（排程喚醒、codenv-todo wake 也這樣用），一段對話一個 pane、一個程序，手機和電腦不可能各跑一個。

final class RemoteBackendImpl: RemoteBackend {
    private weak var store: Store?
    private weak var workspace: Workspace?
    private let files = RemoteFiles()
    private let reader = DispatchQueue(label: "remote-transcript", qos: .userInitiated, attributes: .concurrent)
    private let fileQueue = DispatchQueue(label: "remote-files", qos: .userInitiated)      // 一次只解一張圖，同時幾張大圖會吃光記憶體

    // 以下只在主執行緒存取
    private struct Sink { let watching: UUID?; let send: ([String: Any]) -> Void }
    private var sinks: [UUID: Sink] = [:]
    private var tapped: [UUID: ObjectIdentifier] = [:]               // 對話 id → 接了旁聽的那格
    private var live: [UUID: RemoteLiveText] = [:]                   // 正在吐字的那一段
    private var flushing: Set<UUID> = []
    private var failures: [UUID: String] = [:]                       // 這一輪失敗的原因（有些不會寫進紀錄檔），下一則開始就清掉
    private var bag = Set<AnyCancellable>()
    private var changedWork: DispatchWorkItem?
    private var announced: Data?                                     // 上次通知「清單變了」時的樣子
    private var announceNext = false
    private var writes: [UUID: RemoteWriteWatch] = [:]               // 等紀錄檔寫進去才通知
    private var ticking: Set<UUID> = []
    private var watchTimer: Timer?
    private var ownWoken = Set<UUID>()

    init(store: Store, workspace: Workspace) { self.store = store; self.workspace = workspace }

    private func pane(_ id: UUID) -> ChatPane? { workspace?.panes[id] as? ChatPane }

    /// 手機看得到的：聊天室，以及用終端機打開的對話（只能看）。瀏覽器、掛件、草稿不算
    private static func visible(_ c: Conversation) -> Bool { !c.isBrowser && !c.isGadget && c.draft != true }

    private func conversation(_ id: UUID) -> Conversation? { store?.conversation(id).flatMap { Self.visible($0) ? $0 : nil } }

    private func blocker(_ c: Conversation) -> String? {
        if c.terminal != true, let p = pane(c.id) { return p.remoteReplyBlocker }
        return RemotePolicy.replyBlocker(category: c.modelCategory, terminal: c.terminal == true, modes: [mode(c)], allowBypass: Prefs.shared.remoteAllowBypass)
    }
    /// 現在真的照著跑的模式。電腦上剛換、還沒生效的不算（permissionNote 另外講）
    private func mode(_ c: Conversation) -> String {
        pane(c.id)?.session.confirmedMode ?? PermissionMode.effectiveMode(category: c.modelCategory, stored: c.permissionMode, generalDefault: Prefs.shared.permissionMode)
    }

    private func state(_ c: Conversation) -> RPState {
        switch store?.status[c.id] {
        case .waiting?: return .waiting
        case .working?: return .working
        default: return pane(c.id)?.session.isRunning == true ? .idle : .asleep
        }
    }
    private static func engineName(_ c: Conversation) -> String {
        switch c.modelCategory {
        case "local": return L("本機模型")
        case "apple": return L("Apple 模型")
        default: return PermissionMode.engine(category: c.modelCategory)?.displayName ?? "Claude"
        }
    }

    /// 現在按停止有沒有東西可以停。燈號是待命也可能有：agy 兩輪之間、電腦剛送出還沒回報讀到的，都還在路上
    private func stoppable(_ c: Conversation) -> Bool {
        guard c.terminal != true, let p = pane(c.id) else { return false }
        return store?.status[c.id] != nil || p.session.hasUnacknowledgedInput
    }

    /// 清單和對話畫面共用的狀態欄位
    private func status(_ c: Conversation, model: String? = nil) -> [String: Any] {
        let s = state(c), why = blocker(c), m = mode(c)
        let engine = PermissionMode.engine(category: c.modelCategory) ?? .claude
        var d: [String: Any] = [
            "state": s.rawValue, "stateName": s.label, "engine": c.modelCategory, "engineName": Self.engineName(c),
            "model": model ?? store?.displayModel(c.id) ?? "", "canReply": why == nil, "canStop": c.terminal != true, "canStopNow": stoppable(c),
            "permission": PermissionMode.displayName(engine: engine, mode: m), "asksFirst": ["default", "plan"].contains(m),
        ]
        if let warning = PermissionMode.askIgnoredWarning(engine: engine, mode: m) { d["asksFirst"] = false; d["permissionWarning"] = warning }
        if c.terminal != true, let next = pane(c.id)?.session.pendingPermissionMode, next != m {
            let name = PermissionMode.displayName(engine: engine, mode: next)
            d["permissionNote"] = engine == .agy ? L("等這一輪結束改成「\(name)」") : L("正在改成「\(name)」")
        }
        if let why { d["blockedReason"] = why }
        return d
    }

    // MARK: 清單

    func overview(_ done: @escaping ([String: Any]) -> Void) {
        DispatchQueue.main.async { [weak self] in
            guard let self, let store = self.store else { return done(["commanders": [], "conversations": [], "inbox": 0]) }
            let list = self.buildOverview(store)
            // 有手機拿到跟上次通知時不一樣的清單：下一次變動一定要通知，不然改過去又改回來會看不出來
            if Self.fingerprint(list) != self.announced { self.announceNext = true }
            done(list)
        }
    }

    /// 清單上看得到的東西有沒有變。「最後活動」畫面只顯示到分鐘，用分鐘比，不然有人在工作時每一秒都不同
    private static func fingerprint(_ overview: [String: Any]) -> Data {
        var o = overview
        o["conversations"] = (overview["conversations"] as? [[String: Any]] ?? []).map { c -> [String: Any] in
            var c = c; c["lastActive"] = ((c["lastActive"] as? Double ?? 0) / 60).rounded(.down); return c
        }
        let board = CollabBoardModel.shared      // 件數一樣但內容改了，開著「等你決定」的手機也要知道
        o["inbox"] = board.inbox.map { item in RemoteInbox.rev(item, board.goals.first { $0.id == item.goal }?.steps ?? []) }
        return (try? JSONSerialization.data(withJSONObject: o, options: [.sortedKeys])) ?? Data(UUID().uuidString.utf8)      // 比不了就當成有變
    }

    private func buildOverview(_ store: Store) -> [String: Any] {
            let commanders = store.sessions.filter { $0.area == nil && $0.groups != nil }
            var areas: [UUID: Set<UUID>] = [:]
            let groups = commanders.map { s -> [String: Any] in
                let nodes = store.allAreaNodes(s)
                areas[s.id] = Set(nodes.map(\.group.id))
                return ["id": Self.key(s.id), "name": s.name,
                        "areas": nodes.map { ["id": Self.key($0.group.id), "name": $0.group.name, "depth": $0.depth] as [String: Any] }]
            }
            var ownerOfGroup: [UUID: UUID?] = [:]         // 同一組只查一次屬於哪個總指揮
            let leads = Set(store.groups.compactMap(\.areaLeadID)), chiefs = Set(commanders.compactMap(\.chief))
            var modelNames: [String: String] = [:]        // displayModel 每次都要解一份 JSON，同樣的模型只算一次
            var archived = 0
            let list = store.conversations.filter(Self.visible).sorted(by: store.orderedBefore).compactMap { c -> [String: Any]? in
                let isArchived = store.isArchived(c)
                if isArchived { archived += 1; if archived > 200 { return nil } }
                let modelKey = "\(c.model ?? "")|\(store.liveModel[c.id] ?? "")|\(c.terminal == true)"
                let modelName = modelNames[modelKey] ?? store.displayModel(c.id)
                modelNames[modelKey] = modelName
                var d = self.status(c, model: modelName)
                d["id"] = Self.key(c.id)
                d["title"] = c.title
                d["project"] = store.project(c.projectID)?.name ?? ""
                d["unread"] = store.unread.contains(c.id)
                d["archived"] = isArchived
                d["lastActive"] = store.lastTouched(c).timeIntervalSince1970
                if let g = store.groupOf(c), !store.wantsVocab(c) {
                    let owner = ownerOfGroup[g] ?? store.commanderSessionID(forGroup: g)
                    ownerOfGroup[g] = .some(owner)
                    if let owner {
                        d["commanderId"] = Self.key(owner)
                        if areas[owner]?.contains(g) == true { d["areaId"] = Self.key(g) }
                    }
                }
                if chiefs.contains(c.id) { d["role"] = "chief" } else if leads.contains(c.id) { d["role"] = "lead" }
                return d
            }
            return ["commanders": groups, "conversations": list, "inbox": CollabBoardModel.shared.inbox.count]
    }
    private static func key(_ id: UUID) -> String { id.uuidString.lowercased() }

    // MARK: 看訊息

    func messages(conversation id: UUID, window: RemoteWindow, limit: Int, _ done: @escaping ([String: Any]?) -> Void) {
        DispatchQueue.main.async { [weak self] in
            guard let self, let c = self.conversation(id) else { return done(nil) }
            var out = self.status(c)
            out["title"] = c.title
            let p = self.pane(id)
            out["pendingPermissions"] = (p?.remotePendingRequests ?? []).map { item -> [String: Any] in
                let card = RemotePermission.card(item.request)
                var d: [String: Any] = ["requestId": item.id, "tool": card.tool, "text": card.text]
                // 允許不了的原因：對方沒給內容、手機看不到全部、要看電腦上的選項、或這段對話手機只能看。拒絕一律可以
                if let why = RemotePermission.allowBlocker(item.request, card) ?? self.blocker(c) { d["allowBlocked"] = why }
                return d
            }
            let held = p?.session.pendingHeldPeerMessageIDs.count ?? 0
            var notes: [String] = []
            if held > 0 { notes.append(L("有 \(held) 則別的聊天室傳來的訊息要你核准才送到，這個只能在電腦上按。")) }
            if let returned = self.returned(c, p) {
                if !returned.isEmpty {
                    out["returned"] = returned
                    notes.append(L("有 \(returned.count) 則訊息沒有確定送到，已退回電腦的輸入框，要在電腦上處理。"))
                }
            } else {
                out["returnedUnknown"] = true
                notes.append(L("電腦讀不到這段對話的寄件匣，不確定剛才送的有沒有送到，請到電腦確認。"))
            }
            if let why = self.failures[id] { out["lastError"] = why }
            if let l = self.live[id], !l.text.isEmpty { out["live"] = ["n": l.number, "text": l.text] as [String: Any] }
            let urls = self.transcripts(c, p)
            if urls == nil || urls!.contains(where: { FileManager.default.fileExists(atPath: $0.path) && !FileManager.default.isReadableFile(atPath: $0.path) }) {
                notes.append(L("電腦讀不到這段對話的紀錄檔，看到的可能不完整，請到電腦上看。"))
            }
            if !notes.isEmpty { out["note"] = notes.joined(separator: "\n") }
            let directory = self.store?.workingDirectory(for: c) ?? ""
            // 讀檔不在主執行緒：大紀錄檔要花時間
            self.reader.async {
                let sources = RemoteTranscript.sources(urls ?? [])
                let page: RemoteTranscript.Page
                switch window {
                case .latest: page = RemoteTranscript.page(sources: sources, before: nil, limit: limit)
                case .before(let cursor): page = RemoteTranscript.page(sources: sources, before: cursor, limit: limit)
                case .after(let tail): page = RemoteTranscript.after(sources: sources, tail: tail, limit: limit)
                }
                let roots = RemoteFiles.roots(workingDirectory: directory)
                out["messages"] = page.items.map { self.attachFiles($0, id, roots) }
                out["hasMore"] = page.hasMore
                if let n = page.nextCursor { out["nextCursor"] = n }
                if case .before = window {} else { out["tail"] = page.tail; out["reset"] = page.reset }
                done(out)
            }
        }
    }

    /// 送出後沒有確定送到的（停止時退回、agy 太久沒回應、程序中途結束）：電腦把它們留在寄件匣、放回輸入框。
    /// 手機收過「已送出」，不講的話會以為還在排隊。還在路上的不算。回 nil＝寄件匣讀不到，不知道有沒有
    private func returned(_ c: Conversation, _ pane: ChatPane?) -> [String]? {
        guard let store, let records = try? (pane?.session.outboxPersistence ?? OutboxPersistence(directory: store.directory, conversationID: c.id)).read() else { return nil }
        let flying = pane?.session.inFlightIDs ?? []
        return records.filter { $0.isCommanderDispatch != true && !flying.contains($0.id) }.map(\.id)
    }

    /// 這段對話用過的每一家的紀錄檔，目前這家排第一（格子開著就用它自己的清單，跟桌面同一份）。回 nil＝帳號或歷史目錄驗不過，找不到在哪
    private func transcripts(_ c: Conversation, _ pane: ChatPane?) -> [URL]? {
        if let pane { return pane.session.allTranscripts.map(\.url) }
        guard let store else { return [] }
        if c.claudeAccountID != nil { return (try? store.accountTranscript(c)).map { [$0] } }
        let session = ChatSession(claudeSession: c.claudeSession, directory: store.workingDirectory(for: c))
        switch c.modelCategory {      // 只拿來排順序：目前這家放前面
        case "agy": session.agyModel = c.model
        case "codex": session.codexModel = c.model
        case "copilot": session.copilotModel = c.model
        case "apple": session.appleModel = c.model
        case "local": if c.model?.hasPrefix("local:apple:") == true { session.appleModel = c.model } else if c.model?.hasPrefix("local:mlx:") == true { session.mlxModel = c.model }
        default: break
        }
        return session.allTranscripts.map(\.url)
    }

    /// 圖片和 PDF 換成代號：回覆文字裡提到的（只看模型的回覆），和紀錄裡夾帶的圖片
    private func attachFiles(_ item: RemoteTranscript.Item, _ conversation: UUID, _ roots: [String]) -> [String: Any] {
        var message = item.message
        guard let blocks = message["blocks"] as? [[String: Any]] else { return message }
        let fromModel = message["role"] as? String == "assistant"
        message["blocks"] = blocks.map { block -> [String: Any] in
            var b = block
            if block["type"] as? String == "image", let at = block["at"] as? [Int], let first = at.first {
                b["at"] = nil
                b["file"] = files.register(.embedded(url: item.url, offset: item.offset, place: .init(block: first, inner: at.count > 1 ? at[1] : nil)), in: conversation)
            } else if fromModel, block["type"] as? String == "text", let text = block["text"] as? String {
                let found = RemoteFiles.paths(in: text).prefix(20).filter { var d: ObjCBool = false; return FileManager.default.fileExists(atPath: $0, isDirectory: &d) && !d.boolValue }
                if !found.isEmpty {
                    b["files"] = found.map { path -> [String: Any] in
                        var f: [String: Any] = ["name": (path as NSString).lastPathComponent, "pdf": RemoteFiles.isPDF(path)]
                        if let id = files.register(path: path, in: conversation, roots: roots) { f["id"] = id } else { f["blocked"] = L("這個檔案要在電腦上看") }
                        return f
                    }
                }
            }
            return b
        }
        return message
    }

    func file(conversation id: UUID, id file: String, page: Int, _ done: @escaping (RemoteFiles.Loaded?) -> Void) {
        fileQueue.async { [files] in done(files.load(file, in: id, page: page)) }
    }

    // MARK: 送出、停止、回答

    /// 背景執行緒：確認真的解得開、HEIC 轉 JPEG、太大的縮小（跟電腦輸入框同一套 ChatInputBar.fit）。回 nil＝解不開
    private static let imageQueue = DispatchQueue(label: "remote-image-prep", qos: .userInitiated)
    private static func prepareImages(_ files: [Data], _ done: @escaping ([(data: Data, mediaType: String)]?) -> Void) {
        imageQueue.async {
            var out: [(Data, String)] = []
            for d in files {
                guard let web = RemoteFiles.webImage(d) else { done(nil); return }
                out.append(ChatInputBar.fit(web.0, web.1) ?? web)
            }
            done(out)
        }
    }

    /// 取得（或開一個不擺進版面的）聊天格。標成 woken：跟 codenv-todo wake 一樣，閒置 15 分鐘由 releaseBackgroundIdle 收掉，
    /// 所以手機上接著聊不用每一則都重開程序
    private func open(_ c: Conversation) -> ChatPane? {
        guard c.terminal != true, let ws = workspace, let p = ws.pane(for: c) as? ChatPane else { return nil }
        // 本來就被別的功能（codenv-todo wake、排程）喚醒的不算手機的，放手時不能順手拿掉
        if !ws.woken.contains(c.id) { ownWoken.insert(c.id) }
        ws.woken.insert(c.id)
        syncTaps()
        return p
    }

    func send(conversation id: UUID, messageID: UUID, text: String, attachments: [Data], _ done: @escaping (String?) -> Void) {
        Self.prepareImages(attachments) { [weak self] images in
            DispatchQueue.main.async {
                guard let self, let c = self.conversation(id) else { return done(L("找不到這段對話。")) }
                if let why = self.blocker(c) { return done(why) }
                guard let images else { return done(L("圖片讀不到或格式不支援。")) }
                guard let p = self.open(c) else { return done(L("這段對話開不起來。")) }
                let failure = p.remoteSend(text: text, images: images, messageID: messageID.uuidString)
                if !p.session.isRunning, self.ownWoken.remove(id) != nil { self.workspace?.woken.remove(id) }      // 沒開起來：不要一直標著
                done(failure)
            }
        }
    }

    func stop(conversation id: UUID, _ done: @escaping (String?) -> Void) {
        DispatchQueue.main.async { [weak self] in
            guard let self, let c = self.conversation(id) else { return done(L("找不到這段對話。")) }
            guard c.terminal != true else { return done(L("這段在電腦上用終端機打開，手機不能停止它。")) }
            guard self.stoppable(c), let p = self.pane(id) else { return done(L("這段對話現在沒有在工作。")) }
            p.stopTurn("手機")
            done(nil)
        }
    }

    func answerPermission(conversation id: UUID, requestID: String, allow: Bool, _ done: @escaping (String?) -> Void) {
        DispatchQueue.main.async { [weak self] in
            guard let p = self?.pane(id) else { return done(L("這個詢問已經被回答或收回。")) }
            done(p.remoteAnswerPermission(requestID: requestID, allow: allow))
        }
    }

    // MARK: 新增聊天室

    func options(_ done: @escaping ([String: Any]) -> Void) {
        DispatchQueue.main.async { [weak self] in
            guard let self, let store = self.store else { return done(["commanders": [], "engines": []]) }
            let commanders = store.sessions.filter { $0.area == nil && $0.groups != nil }.map { s -> [String: Any] in
                var d: [String: Any] = ["id": Self.key(s.id), "name": s.name,
                                        "locations": GraphNewChat.locationOptions(in: store, session: s).map { ["id": $0.areaID.map(Self.key) as Any? ?? NSNull(), "name": $0.title] as [String: Any] }]
                if let why = Self.creationBlocker(s, store) { d["blocked"] = why }
                return d
            }
            done(["commanders": commanders, "engines": self.engines().map { e -> [String: Any] in
                var d: [String: Any] = ["id": e.id, "name": e.name, "models": [["id": "", "name": L("預設")]] + e.models.map { ["id": $0.id, "name": $0.name] }]
                if let why = e.missing { d["blocked"] = why }
                // 只是讓手機先看到原因；擋在 newConversation
                if let why = RemotePolicy.creationBlocker(engine: e.id, allowBypass: Prefs.shared.remoteAllowBypass) { d["refused"] = why }
                if let warning = PermissionMode.engine(category: e.id).flatMap({ PermissionMode.askIgnoredWarning(engine: $0, mode: RemotePolicy.newChatMode) }) { d["permissionWarning"] = warning }
                return d
            }])
        }
    }
    /// 手機可以選的引擎與模型。建立時也用這份比對：清單上沒有的不收
    typealias EngineChoice = (id: String, name: String, models: [(id: String, name: String)], missing: String?)
    /// 測試換成固定的清單，不看這台裝了什麼
    var engines: () -> [EngineChoice] = RemoteBackendImpl.installedEngines
    private static func installedEngines() -> [EngineChoice] {
        [("claude", "Claude", ModelChoice.known.filter { Store.normalizeModel($0.value).value != nil }.map { (id: $0.value, name: $0.name) }, nil),
         ("codex", "Codex", CodexBridge.models, CodexBridge.installed ? nil : L("電腦上沒有裝 Codex")),
         ("copilot", "Copilot", CopilotBridge.models.map { ($0.id, $0.name) }, CopilotBridge.installed ? nil : L("電腦上沒有裝 Copilot")),
         ("agy", "agy", AgyBridge.models, AgyBridge.enabled && AgyBridge.installed ? nil : L("電腦上沒有裝或沒有啟用 agy")),
         ("local", L("本機模型"), [], L("本機模型請在電腦上新增"))]
    }
    private static func creationBlocker(_ s: SessionLayout, _ store: Store) -> String? {
        guard let chief = s.chief.flatMap(store.conversation) else { return L("這個總指揮還沒有指定總指揮聊天室") }
        if s.isSoloMode { return L("這個總指揮是單聊天室模式，不能開新的") }
        if chief.claudeAccountID != nil { return L("這個總指揮用的不是預設帳號，請在電腦上新增") }
        return nil
    }

    func newConversation(_ r: RemoteNewConversation, _ done: @escaping (Result<UUID, RemoteBackendError>) -> Void) {
        DispatchQueue.main.async { [weak self] in
            func fail(_ m: String) { done(.failure(RemoteBackendError(message: m))) }
            guard let store = self?.store, let s = store.sessions.first(where: { $0.id == r.commander && $0.area == nil && $0.groups != nil }) else { return fail(L("找不到這個總指揮。")) }
            if let why = Self.creationBlocker(s, store) { return fail(why) }
            guard GraphNewChat.locationOptions(in: store, session: s).contains(where: { $0.areaID == r.area }) else { return fail(L("找不到這個位置，請重新選。")) }
            let model = r.model.flatMap { $0.isEmpty ? nil : $0 }
            guard let engine = self?.engines().first(where: { $0.id == r.engine }), model == nil || engine.models.contains(where: { $0.id == model }) else { return fail(L("找不到這個引擎或模型，請重新選。")) }
            if let why = engine.missing { return fail(why) }
            if let why = RemotePolicy.creationBlocker(engine: engine.id, allowBypass: Prefs.shared.remoteAllowBypass) { return fail(why) }
            // 手機是遠端入口，不算坐在電腦前的使用者：總指揮在沙盒裡，開出來的也在沙盒裡，引擎和資料夾照同一套限制
            let before = (store.conversations, store.groups, store.projects, store.selectedProject, store.vocabConversationIDs)
            let made = GraphNewChat.create(in: store, session: s, name: r.name, engine: r.engine, model: model,
                                           areaGroupID: r.area, openedByUser: false, selectInPanel: false)
            guard made.ok, let c = made.conversation else { return fail(made.error ?? L("建立聊天室失敗")) }
            // 手機新開的一律「每次都問」：不繼承總指揮或同名舊格的「全部不問」。還沒開程序，直接改存檔值就好。
            // 建立到這裡都在主執行緒同一輪，平常的存檔（0.3 秒後）只會存到改過的；這裡立刻存，回給手機成功時硬碟上就是對的
            if let i = store.conversations.firstIndex(where: { $0.id == c.id }) { store.conversations[i].permissionMode = RemotePolicy.newChatMode }
            guard store.saveNow() else {
                // 沒存好就不算建好。都在主執行緒同一輪，中間沒有別人改過：放回建立前的樣子，只少掉剛建的這間
                (store.conversations, store.groups, store.projects, store.selectedProject, store.vocabConversationIDs) = before
                EventLog.log("手機版", "存不進去，剛才從手機開的「\(c.title)」已收回")
                return fail(L("電腦存不了設定（磁碟滿了、沒有權限，或設定檔正被保護），所以沒有建立新聊天室。請到電腦上處理。"))
            }
            done(.success(c.id))
        }
    }

    // MARK: 等你決定（協作看板的「待你處理」）

    func inbox(_ done: @escaping ([[String: Any]]) -> Void) {
        DispatchQueue.main.async { done(RemoteInbox.items(CollabBoardModel.shared)) }
    }
    func answerInbox(_ answer: RemoteInboxAnswer, _ done: @escaping (String?) -> Void) {
        DispatchQueue.main.async { RemoteInbox.answer(answer, CollabBoardModel.shared, done) }
    }

    // MARK: 即時事件：changed＝清單變了；update＝正在看的這段有新東西（內容另外拿）；delta＝正在吐的字

    func subscribe(conversation: UUID?, _ sink: @escaping ([String: Any]) -> Void) -> UUID {
        let token = UUID()
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.sinks[token] = Sink(watching: conversation, send: sink)
            if self.sinks.count == 1 { self.startWatching() }
            self.syncTaps()
        }
        return token
    }

    func unsubscribe(_ token: UUID) {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.sinks.removeValue(forKey: token) != nil else { return }
            if self.sinks.isEmpty { self.stopWatching() }
        }
    }

    private func emit(_ e: [String: Any], to conversation: UUID? = nil) {
        for s in sinks.values where conversation == nil || s.watching == conversation { s.send(e) }
    }

    /// 同步收乾淨（關閉手機版時呼叫，主執行緒）：計時器、旁聽、喚醒標記
    func shutdown() {
        sinks.removeAll()
        stopWatching()
        if let ws = workspace { for id in ownWoken { ws.woken.remove(id) } }
        ownWoken.removeAll()
        workspace?.releaseUnplaced()
    }

    private func startWatching() {
        guard let store else { return }
        let board = CollabBoardModel.shared.$goals.removeDuplicates().dropFirst().map { _ in () }      // 看板每 3 秒重讀一次，內容真的變了才算
        store.objectWillChange.map { _ in () }.merge(with: board).sink { [weak self] _ in
            guard let self, self.changedWork == nil else { return }
            let w = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.changedWork = nil
                self.syncTaps()
                guard let store = self.store else { return }
                let now = Self.fingerprint(self.buildOverview(store))
                guard self.announceNext || now != self.announced else { return }      // 變的是清單看不到的東西
                self.announced = now; self.announceNext = false
                self.emit(["type": "changed"])
            }
            self.changedWork = w
            DispatchQueue.main.asyncAfter(deadline: .now() + 1, execute: w)
        }.store(in: &bag)
        watchTimer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in self?.syncTaps() }
    }

    private func stopWatching() {
        bag.removeAll()
        changedWork?.cancel(); changedWork = nil
        watchTimer?.invalidate(); watchTimer = nil
        for id in tapped.keys { pane(id)?.remoteTap = nil }
        tapped.removeAll(); live.removeAll(); flushing.removeAll(); failures.removeAll(); writes.removeAll(); announced = nil
    }

    /// 替每個聊天格接上旁聽（新開、重開的格子也會接上）；已經消失的清掉
    private func syncTaps() {
        guard let ws = workspace, !sinks.isEmpty else { return }
        for case (let id, let chat as ChatPane) in ws.panes where tapped[id] != ObjectIdentifier(chat) {
            tapped[id] = ObjectIdentifier(chat)
            live[id] = nil
            chat.remoteTap = { [weak self] _, event in self?.heard(event, id) }
        }
        for id in Array(tapped.keys) where ws.panes[id] == nil { tapped[id] = nil; live[id] = nil; writes[id] = nil }
    }

    private func heard(_ event: [String: Any], _ id: UUID) {
        if ["assistant", "user", "result"].contains(event["type"] as? String) { flush(id) }      // 剩下的字先送完，再通知整則好了
        if event["type"] as? String == "result", event["is_error"] as? Bool == true, event["stopped"] as? Bool != true, let why = event["result"] as? String, !why.isEmpty { failures[id] = String(why.prefix(2_000)) }
        else if ["assistant", "user", "stream_event"].contains(event["type"] as? String) { failures[id] = nil }
        var l = live[id] ?? RemoteLiveText()
        let kind = l.observe(event)
        live[id] = l
        switch kind {
        case .none: break
        case .text: flushLater(id)
        case .content:
            writes[id, default: RemoteWriteWatch()].heard(turnEnded: event["type"] as? String == "result", at: Date())
            if ticking.insert(id).inserted { DispatchQueue.main.async { [weak self] in self?.tick(id) } }      // 下一輪：自己記檔的引擎有些是先通知、同一輪再寫
        case .status: emit(["type": "update", "content": false], to: id)
        }
    }
    private func tick(_ id: UUID) {
        guard var w = writes[id], let session = pane(id)?.session else { ticking.remove(id); return }
        guard let url = session.transcriptURL else { ticking.remove(id); emit(["type": "update", "content": true], to: id); return }      // 沒有檔可以盯
        let size = ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? NSNumber)?.uint64Value ?? 0
        let news = w.check(size: size, at: Date())
        writes[id] = w
        if let news { emit(["type": "update", "content": news], to: id) }
        guard w.watching(at: Date()) else { ticking.remove(id); return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in self?.tick(id) }
    }
    /// 一小段時間的字併成一次送，不要一個字一個事件
    private func flushLater(_ id: UUID) {
        guard sinks.values.contains(where: { $0.watching == id }), flushing.insert(id).inserted else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self] in self?.flushing.remove(id); self?.flush(id) }
    }
    private func flush(_ id: UUID) {
        guard var l = live[id], let d = l.takeDelta() else { return }
        live[id] = l
        emit(["type": "delta", "n": d.number, "offset": d.offset, "text": d.text], to: id)
    }
}

/// 什麼時候通知手機「有新訊息」（純邏輯）。手機的內容從紀錄檔讀，但 Claude 的紀錄檔是另一個程序寫的，
/// 事件到了不代表寫好了：看到檔案真的變大才通知，事件之後再盯兩秒（一次變大可能只是別的行）
struct RemoteWriteWatch {
    static let window: TimeInterval = 2
    private var size: UInt64?
    private var owed = false          // 有訊息還沒看到寫進去
    private var ended = false         // 這一輪結束了，狀態要讓手機知道
    private var until = Date.distantPast

    mutating func heard(turnEnded: Bool, at now: Date) {
        if turnEnded { ended = true } else { owed = true }
        until = now.addingTimeInterval(Self.window)
    }
    /// 回 true＝有新內容；false＝只有狀態變了；nil＝先不用說
    mutating func check(size now: UInt64, at time: Date) -> Bool? {
        if now != size { size = now; owed = false; ended = false; return true }
        if ended, !owed { ended = false; return false }
        if owed || ended, time >= until { owed = false; ended = false; return true }      // 等不到也說一聲，手機自己再問
        return nil
    }
    func watching(at time: Date) -> Bool { time < until || owed || ended }
}

/// 正在吐的那一段文字（純邏輯）。offset 用 UTF-16 長度，跟網頁的字串長度一致；手機接到的位置對不上就等整則寫進紀錄
struct RemoteLiveText {
    enum Kind { case none, text, content, status }
    private(set) var number = 0
    private(set) var text = ""
    private var sent = 0

    mutating func observe(_ e: [String: Any]) -> Kind {
        if e["parent_tool_use_id"] is String { return .none }      // 子代理的輸出不是這段對話的回覆
        switch e["type"] as? String {
        case "stream_event":
            guard let ev = e["event"] as? [String: Any] else { return .none }
            switch ev["type"] as? String {
            case "content_block_start":
                guard (ev["content_block"] as? [String: Any])?["type"] as? String == "text" else { return .none }
                restart()
                return .none
            case "content_block_delta":
                guard let d = ev["delta"] as? [String: Any], d["type"] as? String == "text_delta", let t = d["text"] as? String, !t.isEmpty else { return .none }
                if number == 0 { restart() }
                guard text.utf16.count < 200_000 else { return .none }
                text += t
                return .text
            default: return .none
            }
        case "assistant":
            let blocks = (e["message"] as? [String: Any])?["content"] as? [[String: Any]] ?? []
            if blocks.contains(where: { $0["type"] as? String == "text" }) { finish() }      // 整則寫進紀錄了
            return .content
        case "user": return .content
        case "result": finish(); return .content
        case "control_request", "control_cancel_request": return .status
        case "system" where e["subtype"] as? String == "api_retry": return .status      // 排隊的訊息可能被退回了
        default: return .none
        }
    }
    private mutating func restart() { number += 1; finish() }
    private mutating func finish() { text = ""; sent = 0 }

    mutating func takeDelta() -> (number: Int, offset: Int, text: String)? {
        let all = text.utf16
        guard all.count > sent, let piece = String(all.dropFirst(sent)) else { return nil }
        defer { sent = all.count }
        return (number, sent, piece)
    }
}
