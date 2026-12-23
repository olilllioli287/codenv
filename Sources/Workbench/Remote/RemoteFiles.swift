import CryptoKit
import Darwin
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// 手機能看的檔案：這個聊天室的訊息裡出現過的圖片與 PDF，而且要在聊天室的工作目錄、codenv 自己的附件資料夾或 Claude 的暫存資料夾裡。
/// 伺服器轉訊息時登記，給手機一個猜不到的代號；手機只能拿代號來要，沒有任何一條路可以帶路徑進來。
final class RemoteFiles {
    enum Target: Equatable {
        /// 真正的位置（捷徑追到底）和登記當下的檔案身分：之後被換成別的檔就不給
        case file(path: String, dev: dev_t, ino: ino_t)
        case embedded(url: URL, offset: UInt64, place: RemoteTranscript.Embedded)
    }
    struct Loaded { let data: Data; let mime: String; let pages: Int }

    private let secret = SymmetricKey(size: .bits256)
    private let lock = NSLock()
    private var table: [UUID: [String: Target]] = [:]
    private var recent: [UUID] = []            // 最近用過的在後面，太多就丟最舊的聊天室

    /// 這個聊天室可以給手機看的資料夾。工作目錄是家目錄（或更上層）的不算，不然等於整台電腦
    /// 只算位置：看訊息不能順手建立、改權限或清掉別人的檔。隔離的測試實例連正式的附件資料夾都不算進來
    static func roots(workingDirectory: String, isolated: Bool = CommandLine.arguments.contains("--state-dir")) -> [String] {
        let home = real(NSHomeDirectory()) ?? NSHomeDirectory()
        let own = isolated ? [] : [TerminalPane.dropFolderPath.path] + ["agy-images", "codex-images"].map { ImageCache.path($0).path }
        return ([workingDirectory] + own)
            .compactMap(real).filter { $0 != "/" && !(home + "/").hasPrefix($0 + "/") }
    }
    private static func real(_ path: String) -> String? {
        guard let p = Darwin.realpath(path, nil) else { return nil }
        defer { free(p) }
        return String(cString: p)
    }
    /// 範圍外（含用捷徑或 ../ 跑出去的）、不是一般檔案回 nil
    func register(path: String, in conversation: UUID, roots: [String]) -> String? {
        guard let real = Self.real(path) else { return nil }
        let parts = real.split(separator: "/")
        let claudeTemp = parts.count > 3 && parts[0] == "private" && parts[1] == "tmp" && parts[2].hasPrefix("claude-")
        var info = stat()
        guard claudeTemp || roots.contains(where: { real.hasPrefix($0 + "/") }), lstat(real, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
        return register(.file(path: real, dev: info.st_dev, ino: info.st_ino), in: conversation)
    }

    func register(_ target: Target, in conversation: UUID) -> String {
        let id = HMAC<SHA256>.authenticationCode(for: Data("\(conversation)|\(target)".utf8), using: secret).prefix(12).map { String(format: "%02x", $0) }.joined()
        lock.lock(); defer { lock.unlock() }
        if recent.last != conversation {
            recent.removeAll { $0 == conversation }
            recent.append(conversation)
            while recent.count > 40 { table[recent.removeFirst()] = nil }
        }
        table[conversation, default: [:]][id] = target
        return id
    }
    func target(_ id: String, in conversation: UUID) -> Target? {
        lock.lock(); defer { lock.unlock() }
        return table[conversation]?[id]
    }

    /// 讀檔、確認真的是圖片／PDF、縮成手機看得順的大小（會花時間，不要在主執行緒呼叫）
    func load(_ id: String, in conversation: UUID, page: Int) -> Loaded? {
        switch target(id, in: conversation) {
        case nil: return nil
        case .embedded(let url, let offset, let place)?:
            guard let data = RemoteTranscript.embeddedImage(url: url, offset: offset, at: place) else { return nil }
            return Self.webImage(data).map { Loaded(data: $0.0, mime: $0.1, pages: 1) }
        case .file(let path, let dev, let ino)?:
            guard let data = Self.read(path, dev: dev, ino: ino) else { return nil }
            guard Self.isPDF(path) else { return page == 1 ? Self.webImage(data).map { Loaded(data: $0.0, mime: $0.1, pages: 1) } : nil }
            guard data.starts(with: Data("%PDF-".utf8)), let provider = CGDataProvider(data: data as CFData), let document = CGPDFDocument(provider),
                  let png = LocalImageScheme.pdfPage(document, page: page, deadline: ContinuousClock.now + .seconds(10)), let web = Self.webImage(png as Data) else { return nil }
            return Loaded(data: web.0, mime: web.1, pages: document.numberOfPages)
        }
    }

    /// 只開一次：確認還是登記的那個檔，從同一個開著的檔讀完
    private static func read(_ path: String, dev: dev_t, ino: ino_t) -> Data? {
        let fd = Darwin.open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_dev == dev, info.st_ino == ino, info.st_size <= 50 * 1_048_576 else { return nil }
        return try? handle.read(upToCount: 50 * 1_048_576)
    }

    static func isPDF(_ path: String) -> Bool { (path as NSString).pathExtension.lowercased() == "pdf" }

    /// 瀏覽器一定看得懂的格式；長邊超過 2400 或超過 2 MB 就縮，省手機流量（重新編碼也順便拿掉照片的位置資訊）
    static func webImage(_ data: Data, maxEdge: Int = 2400) -> (Data, String)? {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil), let type = CGImageSourceGetType(src) as String?,
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              let w = props[kCGImagePropertyPixelWidth] as? Int, let h = props[kCGImagePropertyPixelHeight] as? Int,
              w > 0, h > 0, w <= 30_000, h <= 30_000, w * h <= 100_000_000 else { return nil }
        let direct = ["public.png": "image/png", "public.jpeg": "image/jpeg", "com.compuserve.gif": "image/gif", "org.webmproject.webp": "image/webp"]
        if let mime = direct[type], max(w, h) <= maxEdge, data.count <= 2 * 1_048_576 { return (data, mime) }
        if type == "com.compuserve.gif", data.count <= 8 * 1_048_576 { return (data, "image/gif") }
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                                        kCGImageSourceThumbnailMaxPixelSize: min(maxEdge, max(w, h))]
        guard let image = CGImageSourceCreateThumbnailAtIndex(src, 0, options as CFDictionary) else { return nil }
        let opaque = [.none, .noneSkipFirst, .noneSkipLast].contains(image.alphaInfo)
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out, (opaque ? UTType.jpeg : UTType.png).identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: 0.85] as CFDictionary)
        return CGImageDestinationFinalize(dest) ? (out as Data, opaque ? "image/jpeg" : "image/png") : nil
    }

    // MARK: 訊息裡提到的檔

    private static let extensions = ["png", "jpg", "jpeg", "gif", "webp", "heic", "tif", "tiff", "bmp", "pdf"].map { Array($0.unicodeScalars) }
    private static let breaks = Set("`()<>[]\"'，。、；：！？「」（）".unicodeScalars)

    /// 文字裡提到的圖片／PDF 絕對路徑（![](…)、[](…)、反引號包起來的、直接寫的），照出現順序、不重複。相對路徑不算。
    /// 三種各從頭到尾掃一次，每個字只看固定次數：回覆裡可能有很長的單行紀錄，不能用會回頭重試的正規表示式
    static func paths(in text: String) -> [String] {
        guard text.contains("/") else { return [] }
        let s = Array(text.unicodeScalars)
        var seen = Set<String>()
        let marked = (linked(s) + quoted(s)).sorted { $0.at < $1.at }
        return (marked + bare(s, skipping: marked)).sorted { $0.at < $1.at }.compactMap { clean($0.path) }.filter { seen.insert($0).inserted }
    }
    /// at..<end＝在文字裡佔的範圍
    private typealias Hit = (at: Int, end: Int, path: String)
    private static func string(_ s: ArraySlice<Unicode.Scalar>) -> String { var v = String.UnicodeScalarView(); v.append(contentsOf: s); return String(v) }

    /// ](路徑) 或 ](<路徑> "標題")：到對應的右括號為止。遇到換行、角括號或下一個連結的開頭就不是，從那裡接著找
    private static func linked(_ s: [Unicode.Scalar]) -> [Hit] {
        var hits: [Hit] = [], i = 0
        while i + 1 < s.count {
            guard s[i] == "]", s[i + 1] == "(" else { i += 1; continue }
            let angle = i + 2 < s.count && s[i + 2] == "<", start = i + (angle ? 3 : 2)
            var j = start, depth = 0, end: Int?
            scan: while j < s.count {
                switch s[j] {
                case "\n", "<": break scan
                case ">": if angle { end = j }; break scan
                case "]" where j + 1 < s.count && s[j + 1] == "(": break scan
                case "(" where !angle: depth += 1
                case ")" where !angle: if depth == 0 { end = j; break scan }; depth -= 1
                default: break
                }
                j += 1
            }
            if let end {
                var body = s[start..<end]
                if !angle, body.last == "\"", let open = body.dropLast().lastIndex(of: "\""), open > start, s[open - 1].properties.isWhitespace {      // 標題
                    body = s[start..<open]
                    while body.last?.properties.isWhitespace == true { body.removeLast() }
                }
                if isPath(body, file: true) { hits.append((start, end, string(body))) }
            }
            i = max(j, start)
        }
        return hits
    }
    private static func quoted(_ s: [Unicode.Scalar]) -> [Hit] {
        var hits: [Hit] = [], open: Int?
        for i in s.indices {
            if s[i] == "\n" { open = nil } else if s[i] == "`" {
                if let o = open, isPath(s[(o + 1)..<i], file: false) { hits.append((o + 1, i, string(s[(o + 1)..<i]))); open = nil } else { open = i }
            }
        }
        return hits
    }
    /// 直接寫在句子裡的：用空白和標點切開，每一段裡從 / 或 ~/ 開頭、到第一個後面不接字的副檔名為止
    /// skipping：已經認成連結或反引號的（照位置排好），裡面的括號、空白不能再切出一個不存在的路徑
    private static func bare(_ s: [Unicode.Scalar], skipping marked: [Hit]) -> [Hit] {
        var hits: [Hit] = [], start: Int?, next = 0
        for i in s.indices {
            while next < marked.count, marked[next].end <= i { next += 1 }
            if next < marked.count, marked[next].at <= i { start = nil; continue }
            if s[i].properties.isWhitespace || breaks.contains(s[i]) { start = nil; continue }
            if start == nil, s[i] == "/" || s[i] == "~", hasPrefix(s[i...]), i == 0 || !(isWord(s[i - 1]) || "/~.:(`".unicodeScalars.contains(s[i - 1])) { start = i }
            if let from = start, s[i] == ".", let end = extensionEnd(s, i), end == s.count || !(isWord(s[end]) || s[end] == "/") {
                hits.append((from, end, string(s[from..<end]))); start = nil
            }
        }
        return hits
    }
    private static func isWord(_ u: Unicode.Scalar) -> Bool {
        u.properties.isAlphabetic || [.nonspacingMark, .spacingMark, .enclosingMark, .decimalNumber, .connectorPunctuation].contains(u.properties.generalCategory)
    }
    /// / 開頭（// 不算）或 ~/ 開頭
    private static func hasPrefix(_ s: ArraySlice<Unicode.Scalar>) -> Bool {
        let head = Array(s.prefix(2))
        return head.count == 2 && (head[0] == "/" ? head[1] != "/" : head[0] == "~" && head[1] == "/")
    }
    /// s[dot] 是「.」：後面是認得的副檔名就回結尾位置（同一個開頭取最長的）
    private static func extensionEnd(_ s: [Unicode.Scalar], _ dot: Int) -> Int? {
        let next = s[(dot + 1)...].prefix(4).map { $0.properties.lowercaseMapping }
        return extensions.filter { e in e.count <= next.count && zip(e, next).allSatisfy { String($0) == $1 } }.map { dot + 1 + $0.count }.max()
    }
    private static func isPath(_ s: ArraySlice<Unicode.Scalar>, file: Bool) -> Bool {
        guard hasPrefix(s) || (file && string(s.prefix(7)).lowercased() == "file://") else { return false }
        return extensions.contains { e in s.count > e.count && s[s.endIndex - e.count - 1] == "." && string(s.suffix(e.count)).lowercased() == string(e[...]) }
    }

    private static func clean(_ raw: String) -> String? {
        var p = raw
        if p.lowercased().hasPrefix("file://") {
            guard let u = URL(string: p), u.isFileURL, (u.host ?? "").isEmpty || u.host == "localhost" else { return nil }
            p = u.path
        } else if let d = p.removingPercentEncoding { p = d }
        if p.hasPrefix("~/") { p = NSHomeDirectory() + p.dropFirst(1) }
        guard p.hasPrefix("/"), !p.utf8.contains(0) else { return nil }
        return (p as NSString).standardizingPath
    }
}
