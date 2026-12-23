import Darwin
import Foundation

/// 私人版資料資料夾一次性遷移（例如由舊名遷移至 Info.plist `CodenvDataFolder` 設定的新名稱）。
/// 僅於真正的 App 啟動流程呼叫一次；`Edition.formalSupportDir` 等 getter 絕不觸發遷移或建立資料夾。
enum DataFolderMigration {
    static let defaultLegacyFolderNames: [String] = ["AI 工作台"]

    enum EntryKind: Equatable {
        case missing
        case directory
        case symlink(destination: String)
        case other
    }

    enum Status: String, Equatable {
        case skipped
        case alreadyMigrated
        case migrated
        case repairedSymlink
        case freshInstall
        case splitBrain
        case lockFailed
        case renameFailed
        case symlinkFailed
        case unexpectedState
    }

    struct Outcome: Equatable {
        let status: Status
        let effectiveFolderName: String
        let message: String
        let userWarningTitle: String?
        let userWarningMessage: String?

        var needsUserWarning: Bool { userWarningMessage != nil }
    }

    struct FileSystemOps {
        var directoryExists: (URL) -> Bool
        var entryKind: (URL) -> EntryKind
        var resolveRealPath: (URL) -> String?
        var fileExists: (URL) -> Bool
        var fileSize: (URL) -> Int64?
        var createDirectory: (URL) throws -> Void
        var renameItem: (URL, URL) throws -> Void
        var createRelativeSymlink: (URL, String) throws -> Void
        var withLock: (URL, () -> Outcome) -> Outcome?

        static let live = FileSystemOps(
            directoryExists: { url in
                var isDir: ObjCBool = false
                return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) && isDir.boolValue
            },
            entryKind: { url in
                var st = stat()
                guard lstat(url.path, &st) == 0 else { return .missing }
                switch st.st_mode & S_IFMT {
                case S_IFDIR:
                    return .directory
                case S_IFLNK:
                    var buf = [CChar](repeating: 0, count: Int(PATH_MAX) + 1)
                    let len = Darwin.readlink(url.path, &buf, Int(PATH_MAX))
                    if len >= 0 {
                        buf[len] = 0
                        return .symlink(destination: String(cString: buf))
                    }
                    return .symlink(destination: "")
                default:
                    return .other
                }
            },
            resolveRealPath: { url in
                guard let resolved = Darwin.realpath(url.path, nil) else { return nil }
                defer { Darwin.free(resolved) }
                return String(cString: resolved)
            },
            fileExists: { url in
                FileManager.default.fileExists(atPath: url.path)
            },
            fileSize: { url in
                var st = stat()
                guard stat(url.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else { return nil }
                return Int64(st.st_size)
            },
            createDirectory: { url in
                try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
            },
            renameItem: { src, dst in
                // 使用 macOS 原子 renamex_np + RENAME_EXCL，避免目標意外存在（含空目錄）時遭到覆蓋。
                let rc = src.path.withCString { s in
                    dst.path.withCString { d in
                        renamex_np(s, d, UInt32(RENAME_EXCL))
                    }
                }
                guard rc == 0 else {
                    let code = errno
                    throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
                }
            },
            createRelativeSymlink: { atURL, destinationName in
                // 目標僅寫資料夾名稱（相對符號連結），不寫絕對路徑。
                try FileManager.default.createSymbolicLink(atPath: atURL.path, withDestinationPath: destinationName)
            },
            withLock: { lockURL, body in
                let fd = open(lockURL.path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
                guard fd >= 0 else { return nil }
                defer { close(fd) }
                while flock(fd, LOCK_EX) != 0 {
                    if errno == EINTR { continue }
                    return nil
                }
                defer { _ = flock(fd, LOCK_UN) }
                return body()
            }
        )
    }

    private static let startupOutcomeLock = NSLock()
    private static var _startupOutcome: Outcome?
    /// 本次正式啟動流程的遷移結果（供 AppDelegate 寫入事件紀錄與必要時顯示非強制提示）。
    static var startupOutcome: Outcome? {
        get {
            startupOutcomeLock.lock()
            let value = _startupOutcome
            startupOutcomeLock.unlock()
            return value
        }
        set {
            startupOutcomeLock.lock()
            _startupOutcome = newValue
            startupOutcomeLock.unlock()
        }
    }

    static func sameFolderName(_ lhs: String, _ rhs: String) -> Bool {
        normalizeForComparison(lhs) == normalizeForComparison(rhs)
    }

    private static func normalizeForComparison(_ value: String) -> String {
        var s = value
        while s.count > 1 && s.hasSuffix("/") { s.removeLast() }
        return s
            .precomposedStringWithCanonicalMapping
            .folding(options: .caseInsensitive, locale: Locale(identifier: "en_US_POSIX"))
            .precomposedStringWithCanonicalMapping
    }

    private static func isValidFolderName(_ name: String) -> Bool {
        !name.isEmpty && !name.contains("/") && name != "." && name != ".." && !name.hasPrefix(".")
    }

    private static func symlinkPointsToTarget(
        symlinkURL: URL,
        destination: String,
        targetURL: URL,
        targetName: String,
        fs: FileSystemOps
    ) -> Bool {
        if let linkReal = fs.resolveRealPath(symlinkURL),
           let targetReal = fs.resolveRealPath(targetURL) {
            return normalizeForComparison(linkReal) == normalizeForComparison(targetReal)
        }
        // 無法 realpath（例如純 mock）時，僅接受指向同層目標名稱的相對連結。
        var cleaned = destination
        while cleaned.count > 1 && cleaned.hasSuffix("/") { cleaned.removeLast() }
        if cleaned.hasPrefix("./") { cleaned = String(cleaned.dropFirst(2)) }
        return !cleaned.contains("/") && sameFolderName(cleaned, targetName)
    }

    private static func resolvesToExistingDirectory(_ url: URL, fs: FileSystemOps) -> Bool {
        guard let real = fs.resolveRealPath(url) else { return false }
        return fs.entryKind(URL(fileURLWithPath: real, isDirectory: true)) == .directory
    }

    /// 執行資料夾遷移狀態機（純函式介面，所有路徑與檔案系統操作皆可注入）。
    static func migrate(
        appSupportRoot: URL,
        configuredFolderName: String?,
        legacyFolderNames: [String] = defaultLegacyFolderNames,
        isPublic: Bool,
        isUnitTest: Bool,
        hasStateDir: Bool,
        fs: FileSystemOps = .live
    ) -> Outcome {
        let trimmedConfig = configuredFolderName?.trimmingCharacters(in: .whitespacesAndNewlines)
        let defaultFallback = (trimmedConfig?.isEmpty == false ? trimmedConfig! : (legacyFolderNames.first ?? "AI 工作台"))

        if isPublic {
            return Outcome(
                status: .skipped,
                effectiveFolderName: defaultFallback,
                message: "公版不執行資料夾遷移",
                userWarningTitle: nil,
                userWarningMessage: nil
            )
        }
        if isUnitTest {
            return Outcome(
                status: .skipped,
                effectiveFolderName: defaultFallback,
                message: "單元測試環境不執行資料夾遷移",
                userWarningTitle: nil,
                userWarningMessage: nil
            )
        }
        if hasStateDir {
            return Outcome(
                status: .skipped,
                effectiveFolderName: defaultFallback,
                message: "隔離測試實例（--state-dir）不執行資料夾遷移",
                userWarningTitle: nil,
                userWarningMessage: nil
            )
        }
        guard let newName = trimmedConfig, isValidFolderName(newName) else {
            return Outcome(
                status: .skipped,
                effectiveFolderName: defaultFallback,
                message: "未設定有效的新資料夾名稱",
                userWarningTitle: nil,
                userWarningMessage: nil
            )
        }

        let validLegacy = legacyFolderNames
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { isValidFolderName($0) }
        guard !validLegacy.isEmpty,
              !validLegacy.contains(where: { sameFolderName($0, newName) }) else {
            return Outcome(
                status: .skipped,
                effectiveFolderName: newName,
                message: "新資料夾名稱與舊名相同或無舊名清單，無需遷移",
                userWarningTitle: nil,
                userWarningMessage: nil
            )
        }

        // Application Support 根目錄尚不存在：全新安裝，不建立任何目錄或鎖檔。
        guard fs.directoryExists(appSupportRoot) else {
            return Outcome(
                status: .freshInstall,
                effectiveFolderName: newName,
                message: "Application Support 根目錄尚未建立（全新安裝）",
                userWarningTitle: nil,
                userWarningMessage: nil
            )
        }

        let lockURL = appSupportRoot.appendingPathComponent(".\(newName).migrate.lock")
        if let lockedOutcome = fs.withLock(lockURL, {
            let newURL = appSupportRoot.appendingPathComponent(newName, isDirectory: true)
            let newKind = fs.entryKind(newURL)

            // 取得鎖後重新判斷舊名狀態：優先選第一個存在的舊名，皆不存在時取清單第一個供補建連結。
            var chosenLegacyName = validLegacy[0]
            var chosenLegacyKind: EntryKind = .missing
            for candidate in validLegacy {
                let kind = fs.entryKind(appSupportRoot.appendingPathComponent(candidate, isDirectory: true))
                if kind != .missing {
                    chosenLegacyName = candidate
                    chosenLegacyKind = kind
                    break
                }
            }
            let oldURL = appSupportRoot.appendingPathComponent(chosenLegacyName, isDirectory: true)

            switch (newKind, chosenLegacyKind) {
            case (.missing, .directory):
                // 狀態 1：新名不存在、舊名是真目錄 → 原子 rename → 建相對符號連結。
                do {
                    try fs.renameItem(oldURL, newURL)
                } catch {
                    // 狀態 7：rename 失敗（含被別的行程搶先）→ 重新判斷一次，若已被遷好就回報已遷移；否則沿用舊資料夾。
                    let recheckNew = fs.entryKind(newURL)
                    let recheckOld = fs.entryKind(oldURL)
                    if case .directory = recheckNew,
                       case .symlink(let dest) = recheckOld,
                       symlinkPointsToTarget(symlinkURL: oldURL, destination: dest, targetURL: newURL, targetName: newName, fs: fs) {
                        return Outcome(
                            status: .alreadyMigrated,
                            effectiveFolderName: newName,
                            message: "rename 失敗後重檢確認已由其他行程完成遷移",
                            userWarningTitle: nil,
                            userWarningMessage: nil
                        )
                    }
                    let errDesc = error.localizedDescription
                    return Outcome(
                        status: .renameFailed,
                        effectiveFolderName: chosenLegacyName,
                        message: "無法將資料夾改名為新名稱（\(errDesc)），本次沿用舊資料夾",
                        userWarningTitle: "資料夾遷移失敗，本次沿用舊資料夾",
                        userWarningMessage: "codenv 嘗試將資料資料夾從「\(chosenLegacyName)」改名為「\(newName)」時失敗（\(errDesc)）。為了保護既有資料，本次將繼續使用「\(chosenLegacyName)」，不會重試成半套狀態。"
                    )
                }

                do {
                    try fs.createRelativeSymlink(oldURL, newName)
                    return Outcome(
                        status: .migrated,
                        effectiveFolderName: newName,
                        message: "已將舊資料夾遷移至新資料夾並建立相對符號連結",
                        userWarningTitle: nil,
                        userWarningMessage: nil
                    )
                } catch {
                    // rename 已成功但建連結失敗：不建空真目錄，仍使用新資料夾（資料已在新位置）並回報警告。
                    let errDesc = error.localizedDescription
                    return Outcome(
                        status: .symlinkFailed,
                        effectiveFolderName: newName,
                        message: "資料夾已移至新位置，但建立相容符號連結失敗（\(errDesc)）",
                        userWarningTitle: "相容符號連結建立失敗",
                        userWarningMessage: "codenv 已將資料移至「\(newName)」，本次將直接使用新資料夾；但建立舊名「\(chosenLegacyName)」的符號連結失敗（\(errDesc)），依賴舊路徑的外部腳本可能暫時找不到資料。"
                    )
                }

            case (.directory, .symlink(let dest)):
                if symlinkPointsToTarget(symlinkURL: oldURL, destination: dest, targetURL: newURL, targetName: newName, fs: fs) {
                    // 狀態 2：已遷移，不動。
                    return Outcome(
                        status: .alreadyMigrated,
                        effectiveFolderName: newName,
                        message: "資料夾已完成遷移，無需變動",
                        userWarningTitle: nil,
                        userWarningMessage: nil
                    )
                }
                // 狀態 6：舊名是指向別處的符號連結 → 不動，若舊名目標是有效目錄則沿用舊名，否則用新資料夾，並警告。
                let effective = resolvesToExistingDirectory(oldURL, fs: fs) ? chosenLegacyName : newName
                return Outcome(
                    status: .unexpectedState,
                    effectiveFolderName: effective,
                    message: "舊名符號連結指向非預期目標，未變動任何檔案",
                    userWarningTitle: "偵測到非預期的資料夾符號連結",
                    userWarningMessage: "「\(chosenLegacyName)」是指向其他位置的符號連結，且「\(newName)」已存在。為了避免資料錯亂，codenv 未更動任何檔案，本次沿用「\(effective)」。"
                )

            case (.directory, .missing):
                // 狀態 3：新名稱是真目錄、舊名不存在 → 補建相對符號連結，用新資料夾。
                do {
                    try fs.createRelativeSymlink(oldURL, newName)
                    return Outcome(
                        status: .repairedSymlink,
                        effectiveFolderName: newName,
                        message: "新資料夾已存在且舊名不存在，已補建相對符號連結",
                        userWarningTitle: nil,
                        userWarningMessage: nil
                    )
                } catch {
                    let errDesc = error.localizedDescription
                    return Outcome(
                        status: .symlinkFailed,
                        effectiveFolderName: newName,
                        message: "新資料夾已存在，但補建相容符號連結失敗（\(errDesc)）",
                        userWarningTitle: "相容符號連結補建失敗",
                        userWarningMessage: "「\(newName)」已存在，codenv 本次將直接使用它；但補建「\(chosenLegacyName)」符號連結失敗（\(errDesc)）。"
                    )
                }

            case (.missing, .missing):
                // 狀態 4：全新安裝 → 建好新資料夾，馬上補舊名連結。codenv-todo、codenv-browser 寫死舊名，
                // 等第二次啟動才補的話，第一次執行期間寫看板就會建出另一個真的舊名資料夾，之後永遠分成兩份。
                do {
                    try fs.createDirectory(newURL)
                    try fs.createRelativeSymlink(oldURL, newName)
                } catch {
                    let errDesc = error.localizedDescription
                    return Outcome(
                        status: .symlinkFailed,
                        effectiveFolderName: newName,
                        message: "全新安裝，但建立新資料夾或相容符號連結失敗（\(errDesc)）",
                        userWarningTitle: "相容符號連結建立失敗",
                        userWarningMessage: "codenv 會使用「\(newName)」；但建立舊名「\(chosenLegacyName)」的符號連結失敗（\(errDesc)）。請先重開 codenv 讓它再試一次，再使用 codenv-todo 等指令，不然看板會分成兩份。"
                    )
                }
                return Outcome(
                    status: .freshInstall,
                    effectiveFolderName: newName,
                    message: "新舊資料夾皆不存在（全新安裝），已建立新資料夾與舊名相對符號連結",
                    userWarningTitle: nil,
                    userWarningMessage: nil
                )

            case (.directory, .directory):
                // 狀態 5：兩邊都是真目錄（資料分裂）→ 不動任何檔；套用共用大小比較規則並警告。
                let choice = selectSplitDirectory(
                    newName: newName,
                    newURL: newURL,
                    legacyName: chosenLegacyName,
                    legacyURL: oldURL,
                    fs: fs
                )
                let effective = choice.effectiveFolderName
                let reason = choice.reason
                return Outcome(
                    status: .splitBrain,
                    effectiveFolderName: effective,
                    message: "新舊兩個真目錄同時存在（資料分裂），未合併且沿用「\(effective)」（\(reason)）",
                    userWarningTitle: "偵測到兩個獨立的資料資料夾",
                    userWarningMessage: "Application Support 底下同時存在「\(chosenLegacyName)」與「\(newName)」兩個實體資料夾。為了避免覆蓋或遺失資料，codenv 未合併任何檔案，本次將沿用「\(effective)」（原因：\(reason)）。請手動確認並整理不需要的資料夾。"
                )

            default:
                // 狀態 6：其他異常狀態（一般檔案、新名是符號連結等）→ 不動檔，盡量沿用可用目錄並警告。
                let effective: String
                if case .directory = chosenLegacyKind {
                    effective = chosenLegacyName
                } else if case .directory = newKind {
                    effective = newName
                } else if case .symlink = chosenLegacyKind, resolvesToExistingDirectory(oldURL, fs: fs) {
                    effective = chosenLegacyName
                } else {
                    effective = newName
                }
                return Outcome(
                    status: .unexpectedState,
                    effectiveFolderName: effective,
                    message: "新舊資料夾處於非預期檔案型態（new=\(newKind), legacy=\(chosenLegacyKind)），未變動任何檔案",
                    userWarningTitle: "資料資料夾狀態異常",
                    userWarningMessage: "Application Support 底下的「\(chosenLegacyName)」或「\(newName)」不是預期的資料夾型態（例如一般檔案或異常符號連結）。codenv 未更動任何檔案，本次沿用「\(effective)」。"
                )
            }
        }) {
            return lockedOutcome
        }

        // fail-closed：取得遷移鎖失敗時不做任何檔案寫入操作；
        // 新舊名皆為真目錄時套用與分裂分支相同的 state.json 大小比較規則；
        // 否則舊名若存在（真目錄或有效符號連結）則沿用舊名，否則用新名稱。
        let newURL = appSupportRoot.appendingPathComponent(newName, isDirectory: true)
        let newIsDirectory: Bool
        if case .directory = fs.entryKind(newURL) {
            newIsDirectory = true
        } else {
            newIsDirectory = false
        }
        var effective = newName
        var splitReason: String? = nil
        for candidate in validLegacy {
            let candidateURL = appSupportRoot.appendingPathComponent(candidate, isDirectory: true)
            switch fs.entryKind(candidateURL) {
            case .directory:
                if newIsDirectory {
                    let choice = selectSplitDirectory(
                        newName: newName,
                        newURL: newURL,
                        legacyName: candidate,
                        legacyURL: candidateURL,
                        fs: fs
                    )
                    effective = choice.effectiveFolderName
                    splitReason = choice.reason
                } else {
                    effective = candidate
                }
            case .symlink:
                if resolvesToExistingDirectory(candidateURL, fs: fs) {
                    effective = candidate
                } else {
                    continue
                }
            case .missing, .other:
                continue
            }
            break
        }
        let reasonSuffix = splitReason.map { "（\($0)）" } ?? ""
        let message = "無法取得資料夾遷移鎖，未執行任何檔案操作，本次沿用「\(effective)」\(reasonSuffix)"
        NSLog("codenv：%@（lock=%@）", message, lockURL.path)
        return Outcome(
            status: .lockFailed,
            effectiveFolderName: effective,
            message: message,
            userWarningTitle: "資料夾遷移鎖定失敗",
            userWarningMessage: "codenv 無法取得資料夾遷移鎖，為了避免並發衝突，本次未移動或修改任何檔案，將沿用「\(effective)」\(reasonSuffix)。"
        )
    }

    /// 兩邊皆為真目錄（資料分裂）時的唯讀選擇規則：
    /// 兩邊皆有 state.json 選位元組較大者（同大小或讀不到大小沿用舊名），
    /// 只有一邊有就選那邊，皆無沿用舊名；全程不做任何寫入。
    private static func selectSplitDirectory(
        newName: String,
        newURL: URL,
        legacyName: String,
        legacyURL: URL,
        fs: FileSystemOps
    ) -> (effectiveFolderName: String, reason: String) {
        let newStateURL = newURL.appendingPathComponent("state.json")
        let oldStateURL = legacyURL.appendingPathComponent("state.json")
        let newHasState = fs.fileExists(newStateURL)
        let oldHasState = fs.fileExists(oldStateURL)
        if newHasState && oldHasState {
            if let newSize = fs.fileSize(newStateURL), let oldSize = fs.fileSize(oldStateURL) {
                if newSize > oldSize {
                    return (newName, "兩邊皆有 state.json，且「\(newName)」的 state.json 較大（\(newSize) > \(oldSize) 位元組）")
                } else if oldSize > newSize {
                    return (legacyName, "兩邊皆有 state.json，且「\(legacyName)」的 state.json 較大（\(oldSize) > \(newSize) 位元組）")
                } else {
                    return (legacyName, "兩邊皆有 state.json 且檔案大小相同（\(oldSize) 位元組），保守沿用舊資料夾")
                }
            } else {
                return (legacyName, "兩邊皆有 state.json 但無法讀取檔案大小，保守沿用舊資料夾")
            }
        } else if newHasState {
            return (newName, "僅「\(newName)」含有 state.json")
        } else if oldHasState {
            return (legacyName, "僅「\(legacyName)」含有 state.json")
        } else {
            return (legacyName, "兩邊皆無 state.json，保守沿用舊資料夾")
        }
    }

    /// 正式 App 啟動流程的單一入口（僅應在 main.swift 通過啟動守衛後呼叫一次）。
    @discardableResult
    static func runStartupMigrationIfNeeded(arguments: [String] = CommandLine.arguments) -> Outcome {
        let appSupportRoot = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let hasStateDir = arguments.contains("--state-dir")
        let outcome = migrate(
            appSupportRoot: appSupportRoot,
            configuredFolderName: Edition.configuredDataFolderName,
            legacyFolderNames: defaultLegacyFolderNames,
            isPublic: Edition.isPublic,
            isUnitTest: ClaudeTestRoots.unitRoot != nil,
            hasStateDir: hasStateDir,
            fs: .live
        )
        startupOutcome = outcome
        if outcome.status != .skipped {
            Edition.setEffectiveDataFolderName(outcome.effectiveFolderName)
            NSLog("codenv：資料夾遷移結果 [%@] effective=%@（%@）", outcome.status.rawValue, outcome.effectiveFolderName, outcome.message)
        }
        return outcome
    }
}
