import AppKit
import WebKit
import UniformTypeIdentifiers
import ImageIO

/// 聊天室裡 Markdown 放的本機圖片（![說明](絕對路徑/a.png)）：網頁只准讀 App 裡的 chat 資料夾，
/// 所以 chat.js 把本機路徑改寫成 codenv-img://local/<路徑>，由這裡讀檔回傳。
/// 只回圖片：一般圖片由 ImageIO 驗證，PDF 只回單頁 PNG，其他一律 404。
/// 不把 allowingReadAccessTo 放大到 /，網頁照樣讀不到其他檔案。
final class LocalImageScheme: NSObject, WKURLSchemeHandler {
    static let scheme = "codenv-img"
    static let shared = LocalImageScheme()
    /// 太大的不讀（相機原檔之類）：50 MB
    private static let maxBytes = 50 * 1024 * 1024

    /// 讀檔和 ImageIO 驗證放到背景（最多同時 2 張）：start 是在主執行緒呼叫的，慢磁碟或大圖會讓整個畫面卡住；回覆再切回主執行緒
    private let queue = makeQueue("codenv-img")
    private let pdfQueue = makeQueue("codenv-img.pdf")
    private static func makeQueue(_ name: String) -> OperationQueue {
        let q = OperationQueue()
        q.name = name
        q.maxConcurrentOperationCount = 2
        q.qualityOfService = .userInitiated
        return q
    }
    /// 還沒回覆、也還沒被網頁取消的請求（只在主執行緒碰）：取消後不能再對那個 task 呼叫 didReceive／didFinish，會丟例外
    private var active = Set<ObjectIdentifier>()
    /// 給背景佇列看的副本（要加鎖）：網頁已經取消的請求，排在佇列裡就不要再去讀檔、解碼了
    private let activeLock = NSLock()
    private var activeCopy = Set<ObjectIdentifier>()
    private func setActive(_ k: ObjectIdentifier, _ on: Bool) {
        activeLock.lock(); if on { activeCopy.insert(k) } else { activeCopy.remove(k) }; activeLock.unlock()
    }
    private func isActive(_ k: ObjectIdentifier) -> Bool { activeLock.lock(); defer { activeLock.unlock() }; return activeCopy.contains(k) }

    func webView(_ webView: WKWebView, start task: WKURLSchemeTask) {
        start(task) { Self.load($0) }
    }

    @MainActor
    func start(_ task: WKURLSchemeTask, loader: @escaping @Sendable (URL) -> (Data, String)?) {
        let key = ObjectIdentifier(task as AnyObject)
        active.insert(key)
        setActive(key, true)
        let url = task.request.url
        let pdf = url.flatMap(Self.path(of:)).map { ($0 as NSString).pathExtension.lowercased() == "pdf" } ?? false
        if pdf {
            // 從排隊起算。逾時先回 404，同行程無法中止 drawPDFPage，釋放背景工作只能盡最佳努力。
            DispatchQueue.main.asyncAfter(deadline: .now() + 10) { [weak self, weak task] in
                guard let task else { return }
                self?.reply(task, url: url, loaded: nil)
            }
        }
        (pdf ? pdfQueue : queue).addOperation { [weak self] in
            guard let self, self.isActive(key) else { return }
            let loaded = url.flatMap(loader)
            DispatchQueue.main.async { self.reply(task, url: url, loaded: loaded) }
        }
    }

    @MainActor
    private func reply(_ task: WKURLSchemeTask, url: URL?, loaded: (Data, String)?) {
        let key = ObjectIdentifier(task as AnyObject)
        guard active.remove(key) != nil else { return }
        setActive(key, false)
        guard let url, let (data, mime) = loaded else {
            if let url, let r = HTTPURLResponse(url: url, statusCode: 404, httpVersion: "HTTP/1.1", headerFields: nil) {
                task.didReceive(r)
                task.didFinish()
            } else {
                task.didFailWithError(URLError(.fileDoesNotExist))
            }
            return
        }
        let r = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                                headerFields: ["Content-Type": mime, "Content-Length": "\(data.count)", "Cache-Control": "no-store"])!
        task.didReceive(r)
        task.didReceive(data)
        task.didFinish()
    }

    func webView(_ webView: WKWebView, stop task: WKURLSchemeTask) {
        stop(task)
    }

    @MainActor
    func stop(_ task: WKURLSchemeTask) {
        let key = ObjectIdentifier(task as AnyObject)
        active.remove(key)
        setActive(key, false)
    }

    /// codenv-img://local/<百分比編碼的路徑> → 圖片資料和 MIME；不是圖片、不存在回 nil
    static func load(_ url: URL) -> (Data, String)? {
        load(url, cache: pdfCache)
    }

    static func load(_ url: URL, cache: NSCache<NSString, NSData>) -> (Data, String)? {
        guard url.scheme == scheme, let path = path(of: url) else { return nil }
        // 追到 symlink 的盡頭再判斷：.png 的捷徑指到文字檔也不給
        let real = URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath()
        let requestedPDF = (path as NSString).pathExtension.lowercased() == "pdf"
        let resolvedPDF = real.pathExtension.lowercased() == "pdf"
        if requestedPDF || resolvedPDF {
            guard requestedPDF, resolvedPDF, let number = pageNumber(url),
                  let png = pdfPreview(real, page: number, cache: cache) else { return nil }
            return (png, "image/png")
        }
        guard isImageExt(real.path) else { return nil }
        guard let v = try? real.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]), v.isRegularFile == true,
              (v.fileSize ?? 0) <= maxBytes, let data = try? Data(contentsOf: real) else { return nil }
        // 內容也要真的是圖片（改了副檔名的文字檔不給）
        guard let src = CGImageSourceCreateWithData(data as CFData, nil), let t = CGImageSourceGetType(src) as String?,
              let ut = UTType(t), ut.conforms(to: .image) else { return nil }
        return (data, ut.preferredMIMEType ?? "application/octet-stream")
    }

    /// 網址裡的路徑：/~/… 換成家目錄；一定要是絕對路徑
    static func path(of url: URL) -> String? {
        var p = url.path   // 已經解開百分比編碼
        if p.hasPrefix("/~/") || p == "/~" { p = NSHomeDirectory() + p.dropFirst(2) }
        guard !p.utf8.contains(0), p.hasPrefix("/") else { return nil }
        return (p as NSString).standardizingPath
    }

    private static func isImageExt(_ p: String) -> Bool {
        let ext = (p as NSString).pathExtension.lowercased()
        guard !ext.isEmpty, let t = UTType(filenameExtension: ext) else { return false }
        return t.conforms(to: .image)
    }
}

extension LocalImageScheme {
    // WebKit 仍回 no-store。只有 Swift 端用執行緒安全的 NSCache 保存編碼後的 PNG。
    static let pdfCache: NSCache<NSString, NSData> = {
        let cache = NSCache<NSString, NSData>()
        cache.totalCostLimit = 64 * 1024 * 1024
        return cache
    }()

    private static func pageNumber(_ url: URL) -> Int? {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        guard components.percentEncodedQuery != nil else { return 1 }
        // v：聊天網頁每則訊息的編號，只用來讓 WebKit 重新問一次（檔案換過內容），這裡不看它的值
        guard let items = components.queryItems, let first = items.first, first.name == "page",
              items.count == 1 || (items.count == 2 && items[1].name == "v" && items[1].value.map { !$0.isEmpty && $0.allSatisfy(\.isNumber) } == true),
              let value = first.value, let number = Int(value), (1...2000).contains(number),
              value == String(number) else { return nil }
        return number
    }

    private static let maxEdge: CGFloat = 1600
    private static let maxScale: CGFloat = 3

    private static func hasPDFHeader(_ file: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: file) else { return false }
        defer { try? handle.close() }
        return (try? handle.read(upToCount: 5)) == Data("%PDF-".utf8)
    }

    private static func pdfPreview(_ file: URL, page number: Int,
                                   cache: NSCache<NSString, NSData>) -> Data? {
        let deadline = ContinuousClock.now + .seconds(10)
        var info = stat()
        guard stat(file.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size <= maxBytes else { return nil }
        // 大小和修改時間都可能跟舊檔一樣（cp -p、同步工具會把修改時間寫回去）。狀態變更時間由系統記、程式改不了，
        // 檔案編號則認得出整個換掉的；不用讀內容就知道換過
        let version = "\(info.st_dev):\(info.st_ino):\(info.st_size):\(info.st_mtimespec.tv_sec).\(info.st_mtimespec.tv_nsec):\(info.st_ctimespec.tv_sec).\(info.st_ctimespec.tv_nsec)"
        let key = "\(version):\(number):\(maxEdge):\(maxScale):\(file.path)" as NSString
        if let hit = cache.object(forKey: key) { return hit as Data }

        guard hasPDFHeader(file),
              let document = CGPDFDocument(file as CFURL),
              let result = pdfPage(document, page: number, deadline: deadline) else { return nil }
        cache.setObject(result, forKey: key, cost: result.length)
        return result as Data
    }

    /// 已經打開的 PDF 畫一頁成 PNG（手機版也用）
    static func pdfPage(_ document: CGPDFDocument, page number: Int, deadline: ContinuousClock.Instant) -> NSData? {
        guard document.isUnlocked || document.unlockWithPassword(""),
              document.numberOfPages <= 2000, number <= document.numberOfPages,
              let page = document.page(at: number), ContinuousClock.now < deadline else { return nil }

        let box = page.getBoxRect(.cropBox).intersection(page.getBoxRect(.mediaBox))
        // 限制在繪圖浮點數可表示的範圍，避免極端座標讓矩陣退化。
        guard !box.isEmpty, [box.origin.x, box.origin.y, box.width, box.height].allSatisfy({
            $0.isFinite && Float($0).isFinite
        }) else { return nil }
        let scale = min(maxScale, maxEdge / max(box.width, box.height))
        guard scale.isFinite, scale > 0 else { return nil }
        let sideways = page.rotationAngle % 180 != 0
        let width = max(1, Int(((sideways ? box.height : box.width) * scale).rounded()))
        let height = max(1, Int(((sideways ? box.width : box.height) * scale).rounded()))
        guard width * height <= 4_000_000 else { return nil }
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: 0, space: space,
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        let bounds = CGRect(x: 0, y: 0, width: width, height: height)
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(bounds)
        // 以裁切區中心為原點，依 PDF 順時針旋轉角度映射到畫布中心。
        context.translateBy(x: bounds.midX, y: bounds.midY)
        context.scaleBy(x: scale, y: scale)
        context.rotate(by: -CGFloat(page.rotationAngle % 360) * .pi / 180)
        context.translateBy(x: -box.midX, y: -box.midY)
        context.clip(to: box)
        context.drawPDFPage(page)
        // CoreGraphics 的同步呼叫無法中斷，回來時先檢查期限，逾時不再編碼或快取。
        let png = NSMutableData()
        guard ContinuousClock.now < deadline, let image = context.makeImage(),
              let destination = CGImageDestinationCreateWithData(png, UTType.png.identifier as CFString, 1, nil)
        else { return nil }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination), ContinuousClock.now < deadline else { return nil }
        return NSData(data: png as Data)
    }
}
