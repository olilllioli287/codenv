import AppKit
import CoreText
import CryptoKit
import Foundation
import WebKit

/// 聊天頁專用 TTC 字型抽取器：
/// 巨大的 TTC（如數百個字型面的 SuperTTC）在 WKWebView 裡偶爾會讓 WebKit 認錯字型面而整頁亂碼。
/// 這裡把聊天頁實際用到的字型面從 TTC 唯讀抽成獨立 sfnt 檔，放進 App 自己的資料夾，
/// 再透過 `codenv-font://` 供聊天頁以 `@font-face` 載入；原生 AppKit／SwiftUI 介面不動。
final class ChatFontExtract {
    static let shared = ChatFontExtract()

    /// 抽出來的單一字型面（供聊天頁組 @font-face）
    struct ExtractedFace: Equatable {
        let postScriptName: String
        let fileURL: URL
        let schemeURL: String
        let weight: Int
        let style: String   // "normal" 或 "italic"
    }

    /// 抽出檔案的存放資料夾：跟其他 App Support 資料同一套路徑邏輯；--state-dir 測試實例放在 state-dir 底下。
    static var cacheDirectory: URL {
        let args = CommandLine.arguments
        if let i = args.firstIndex(of: "--state-dir"), i + 1 < args.count, !args[i + 1].hasPrefix("--") {
            return URL(fileURLWithPath: args[i + 1], isDirectory: true)
                .appendingPathComponent("chat-fonts", isDirectory: true)
        }
        return Edition.supportDir.appendingPathComponent("chat-fonts", isDirectory: true)
    }

    private enum CacheEntry {
        case pending([() -> Void])
        case ready([ExtractedFace])
        case none
    }

    /// 只繞過超大合集（Sarasa-SuperTTC 是 480 面）：Menlo、PingFang 這類系統 TTC 只有幾面，沒有認錯字型面的問題，不必抽
    static let superCollectionFaces = 64

    /// TTC 檔頭第 8～11 位元組是面數；讀不到回 0
    static func faceCount(of url: URL) -> Int {
        guard isTTCFile(url), let handle = try? FileHandle(forReadingFrom: url) else { return 0 }
        defer { try? handle.close() }
        guard let head = try? handle.read(upToCount: 12), head.count == 12 else { return 0 }
        return head[8..<12].reduce(0) { $0 << 8 | Int($1) }
    }

    private let workQueue = DispatchQueue(label: "codenv.chat-font-extract", qos: .utility)
    private var entries: [String: CacheEntry] = [:]   // 只在主執行緒存取

    /// 取得某個 PostScript 名對應家族的抽出面（只在主執行緒呼叫）。
    /// - 若已抽好：立即回傳面清單。
    /// - 若非 TTC 或抽取失敗：立即回傳 nil。
    /// - 若尚未抽過或正在背景抽取：立即回傳 nil（聊天頁先照舊用原字型），並在背景抽完後於主執行緒呼叫 `onReady`。
    func faces(forPostScriptName rawName: String, onReady: @escaping () -> Void) -> [ExtractedFace]? {
        let psName = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !psName.isEmpty else { return nil }

        if let entry = entries[psName] {
            switch entry {
            case .ready(let faces):
                return faces.isEmpty ? nil : faces
            case .none:
                return nil
            case .pending(var callbacks):
                callbacks.append(onReady)
                entries[psName] = .pending(callbacks)
                return nil
            }
        }

        guard let url = Self.ttcFileURL(forPostScriptName: psName), Self.faceCount(of: url) > Self.superCollectionFaces else {
            entries[psName] = CacheEntry.none
            return nil
        }

        entries[psName] = .pending([onReady])
        let destDir = Self.cacheDirectory
        workQueue.async { [weak self] in
            let extracted = Self.extractFamily(forPostScriptName: psName, into: destDir)
            DispatchQueue.main.async {
                guard let self else { return }
                let callbacks: [() -> Void]
                if case .pending(let list) = self.entries[psName] {
                    callbacks = list
                } else {
                    callbacks = []
                }
                if let extracted, !extracted.isEmpty {
                    self.entries[psName] = .ready(extracted)
                    for cb in callbacks { cb() }
                } else {
                    self.entries[psName] = .none
                }
            }
        }
        return nil
    }

    // MARK: - 家族解析與整組抽取

    /// 從已安裝字型的 PostScript 名找出其 TTC 檔；若不是 TTC 或找不到則回 nil。
    static func fontDescriptor(forPostScriptName psName: String) -> CTFontDescriptor? {
        let trimmed = psName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let query = CTFontDescriptorCreateWithAttributes([kCTFontNameAttribute: trimmed] as CFDictionary)
        guard let matched = CTFontDescriptorCreateMatchingFontDescriptor(query, nil) else { return nil }
        if let actual = CTFontDescriptorCopyAttribute(matched, kCTFontNameAttribute) as? String,
           actual != trimmed {
            return nil
        }
        return matched
    }

    /// 給一個已安裝字型的 PostScript 名，用 CoreText 找到它的檔案（kCTFontURLAttribute）。
    /// 只有檔案開頭是 "ttcf"（TTC）時才回傳 URL；其他情況回 nil。
    static func ttcFileURL(forPostScriptName psName: String) -> URL? {
        guard let desc = fontDescriptor(forPostScriptName: psName),
              let url = CTFontDescriptorCopyAttribute(desc, kCTFontURLAttribute) as? URL,
              isTTCFile(url) else {
            return nil
        }
        return url
    }

    /// 檢查檔案開頭前 4 個位元組是否為 "ttcf"（唯讀開啟，不修改原檔）。
    static func isTTCFile(_ url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        guard let magic = try? handle.read(upToCount: 4), magic.count == 4 else { return false }
        return magic[0] == 0x74 && magic[1] == 0x74 && magic[2] == 0x63 && magic[3] == 0x66
    }

    /// 只抽使用者設定的那一面。多抽粗體／斜體每一面是 40 幾 MB，每個聊天網頁都要各吃一份記憶體
    /// （實測四面 +290 MB、兩面 +115 MB、一面 +30 MB），所以粗體、斜體讓 WebKit 合成。非 TTC 或失敗回 nil。
    static func extractFamily(forPostScriptName psName: String, into cacheDir: URL) -> [ExtractedFace]? {
        guard let desc = fontDescriptor(forPostScriptName: psName),
              let sourceURL = CTFontDescriptorCopyAttribute(desc, kCTFontURLAttribute) as? URL,
              isTTCFile(sourceURL),
              let fileURL = extractFace(from: sourceURL, postScriptName: psName, into: cacheDir),
              let schemeURL = ChatFontScheme.shared.register(fileURL: fileURL, allowedDirectory: cacheDir) else {
            return nil
        }
        let info = descriptorStyleInfo(desc)
        return [ExtractedFace(postScriptName: psName, fileURL: fileURL, schemeURL: schemeURL,
                              weight: info.cssWeight, style: info.isItalic ? "italic" : "normal")]
    }

    /// 兩個字型是不是同一個 TTC 裡的等寬面：是的話，程式碼區直接共用介面字型抽出的那一面
    static func sharesMonospaceTTC(ui: String, mono: String) -> Bool {
        guard let uiDesc = fontDescriptor(forPostScriptName: ui),
              let uiURL = ttcFileURL(forPostScriptName: ui),
              let monoURL = ttcFileURL(forPostScriptName: mono) else { return false }
        guard let monoDesc = fontDescriptor(forPostScriptName: mono) else { return false }
        let traits = CTFontGetSymbolicTraits(CTFontCreateWithFontDescriptor(uiDesc, 13, nil))
        return traits.contains(.traitMonoSpace) && uiURL.standardizedFileURL == monoURL.standardizedFileURL
            && descriptorStyleInfo(uiDesc).cssWeight == descriptorStyleInfo(monoDesc).cssWeight
    }

    private struct DescriptorStyleInfo {
        let rawWeight: CGFloat
        let cssWeight: Int
        let isBold: Bool
        let isItalic: Bool
    }

    private static func descriptorStyleInfo(_ desc: CTFontDescriptor) -> DescriptorStyleInfo {
        let traits = CTFontDescriptorCopyAttribute(desc, kCTFontTraitsAttribute) as? NSDictionary
        let rawWeight = CGFloat((traits?[kCTFontWeightTrait as String] as? NSNumber)?.doubleValue ?? 0)
        let symbolic = (traits?[kCTFontSymbolicTrait as String] as? NSNumber)?.uint32Value ?? 0
        let isBold = (symbolic & CTFontSymbolicTraits.traitBold.rawValue) != 0 || rawWeight >= 0.3
        let isItalic = (symbolic & CTFontSymbolicTraits.traitItalic.rawValue) != 0
        let cssWeight: Int
        switch rawWeight {
        case ..<(-0.5): cssWeight = 200
        case ..<(-0.2): cssWeight = 300
        case ..<0.1: cssWeight = 400
        case ..<0.25: cssWeight = 500
        case ..<0.45: cssWeight = 600
        case ..<0.6: cssWeight = 700
        default: cssWeight = 800
        }
        return DescriptorStyleInfo(rawWeight: rawWeight, cssWeight: cssWeight, isBold: isBold, isItalic: isItalic)
    }

    /// 從 TTC 檔案抽出指定 PostScript 名那一面並寫成獨立 sfnt 檔，放進 `cacheDir`。
    /// 檔名含 PostScript 名與來源檔大小＋修改時間（來源變了就重抽）。
    /// 先寫暫存檔、用 CoreText 驗證可讀且 PostScript 名正確，才原子 rename；失敗則刪掉暫存檔回 nil。
    /// 絕不寫入、改名或刪除來源檔。
    static func extractFace(from sourceURL: URL, postScriptName: String, into cacheDir: URL) -> URL? {
        let trimmedPS = postScriptName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedPS.isEmpty else { return nil }

        guard let values = try? sourceURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]),
              values.isRegularFile == true,
              let fileSize = values.fileSize, fileSize >= 12 else {
            return nil
        }
        let mtimeMillis = Int64(((values.contentModificationDate ?? Date(timeIntervalSince1970: 0)).timeIntervalSince1970 * 1000).rounded())

        let destName = cacheFileName(postScriptName: trimmedPS, fileSize: fileSize, mtimeMillis: mtimeMillis)
        let destURL = cacheDir.appendingPathComponent(destName)

        // 若快取檔已存在且通過驗證，直接重用
        if FileManager.default.fileExists(atPath: destURL.path) {
            if verifyExtractedFont(at: destURL, expectedPostScriptName: trimmedPS) {
                return destURL
            }
            try? FileManager.default.removeItem(at: destURL)
        }

        guard let sfntData = buildStandaloneSFNT(from: sourceURL, fileSize: UInt64(fileSize), postScriptName: trimmedPS) else {
            return nil
        }

        do {
            try FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        } catch {
            return nil
        }

        let tempURL = cacheDir.appendingPathComponent(".\(destName).tmp-\(UUID().uuidString)")
        do {
            try sfntData.write(to: tempURL, options: .withoutOverwriting)
        } catch {
            try? FileManager.default.removeItem(at: tempURL)
            return nil
        }

        guard verifyExtractedFont(at: tempURL, expectedPostScriptName: trimmedPS) else {
            try? FileManager.default.removeItem(at: tempURL)
            return nil
        }

        // POSIX rename 在同一個資料夾下是原子替換，即使多個實例同時寫也不會留下半截檔
        if rename(tempURL.path, destURL.path) != 0 {
            try? FileManager.default.removeItem(at: tempURL)
            return nil
        }
        removeStaleCopies(of: trimmedPS, keeping: destName, in: cacheDir)
        return destURL
    }

    /// 來源字型更新過：同一面舊大小／舊時間的抽出檔刪掉（只比對這個資料夾裡自己命名格式的檔）
    private static func removeStaleCopies(of postScriptName: String, keeping name: String, in cacheDir: URL) {
        guard let cut = name.range(of: #"-\d+-\d+\.ttf$"#, options: .regularExpression) else { return }
        let prefix = String(name[..<cut.lowerBound])   // 名字-雜湊
        let pattern = "^" + NSRegularExpression.escapedPattern(for: prefix) + #"-\d+-\d+\.ttf$"#
        for other in (try? FileManager.default.contentsOfDirectory(atPath: cacheDir.path)) ?? [] where other != name {
            if other.range(of: pattern, options: .regularExpression) != nil {
                try? FileManager.default.removeItem(at: cacheDir.appendingPathComponent(other))
            }
        }
    }

    private static func cacheFileName(postScriptName: String, fileSize: Int, mtimeMillis: Int64) -> String {
        let safeChars = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789._-")
        let sanitized = String(postScriptName.unicodeScalars.map { safeChars.contains($0) ? Character($0) : "_" }.prefix(80))
        let hash = SHA256.hash(data: Data(postScriptName.utf8)).prefix(4).map { String(format: "%02x", $0) }.joined()
        return "\(sanitized)-\(hash)-\(fileSize)-\(mtimeMillis).ttf"
    }

    /// 用 CTFontManagerCreateFontDescriptorsFromURL 驗證抽出的檔案可讀且 PostScript 名正確。
    static func verifyExtractedFont(at url: URL, expectedPostScriptName: String) -> Bool {
        guard let array = CTFontManagerCreateFontDescriptorsFromURL(url as CFURL) as? [CTFontDescriptor],
              !array.isEmpty else {
            return false
        }
        return array.contains { desc in
            (CTFontDescriptorCopyAttribute(desc, kCTFontNameAttribute) as? String) == expectedPostScriptName
        }
    }

    // MARK: - TTC / sfnt 二進位解析與重建

    private struct TableRecord {
        let tag: UInt32
        let checkSum: UInt32
        let offset: UInt32
        let length: UInt32
    }

    private static let ttcTagMagic: UInt32 = 0x74746366      // "ttcf"
    private static let nameTag: UInt32 = 0x6E616D65          // "name"
    private static let headTag: UInt32 = 0x68656164          // "head"
    private static let maxTTCFonts: UInt32 = 100_000
    private static let maxTablesPerFace: UInt16 = 512

    /// 唯讀解析 TTC 並把目標 PostScript 名的那一面重建為獨立 sfnt 資料；任何邊界或格式異常皆回 nil。
    static func buildStandaloneSFNT(from sourceURL: URL, fileSize: UInt64, postScriptName: String) -> Data? {
        guard fileSize >= 12,
              let handle = try? FileHandle(forReadingFrom: sourceURL) else {
            return nil
        }
        defer { try? handle.close() }

        // 1. 讀取 TTC Header (12 bytes)
        guard let header = readExact(handle, offset: 0, count: 12, fileSize: fileSize),
              readUInt32BE(header, at: 0) == ttcTagMagic else {
            return nil
        }
        let majorVersion = readUInt16BE(header, at: 4)
        guard majorVersion == 1 || majorVersion == 2 else { return nil }
        let numFonts = readUInt32BE(header, at: 8)
        guard numFonts > 0, numFonts <= maxTTCFonts else { return nil }

        let offsetsByteCount = UInt64(numFonts) * 4
        guard let offsetsEnd = UInt64(12).checkedAdd(offsetsByteCount),
              offsetsEnd <= fileSize,
              offsetsByteCount <= UInt64(Int.max),
              let offsetsData = readExact(handle, offset: 12, count: Int(offsetsByteCount), fileSize: fileSize) else {
            return nil
        }

        // 2. 逐面檢查 Table Directory 與 name table（nameID 6）
        var matchedFace: (sfntVersion: UInt32, records: [TableRecord])?
        for i in 0..<Int(numFonts) {
            let faceOffset = UInt64(readUInt32BE(offsetsData, at: i * 4))
            guard let dirHeader = readExact(handle, offset: faceOffset, count: 12, fileSize: fileSize) else {
                return nil
            }
            let sfntVersion = readUInt32BE(dirHeader, at: 0)
            let numTables = readUInt16BE(dirHeader, at: 4)
            guard numTables > 0, numTables <= maxTablesPerFace else { return nil }

            let dirByteCount = Int(numTables) * 16
            guard let recordsOffset = faceOffset.checkedAdd(12),
                  let recordsData = readExact(handle, offset: recordsOffset, count: dirByteCount, fileSize: fileSize) else {
                return nil
            }

            var records: [TableRecord] = []
            records.reserveCapacity(Int(numTables))
            var nameRecord: TableRecord?
            for t in 0..<Int(numTables) {
                let base = t * 16
                let rec = TableRecord(
                    tag: readUInt32BE(recordsData, at: base),
                    checkSum: readUInt32BE(recordsData, at: base + 4),
                    offset: readUInt32BE(recordsData, at: base + 8),
                    length: readUInt32BE(recordsData, at: base + 12)
                )
                guard let end = UInt64(rec.offset).checkedAdd(UInt64(rec.length)), end <= fileSize else {
                    return nil
                }
                if rec.tag == nameTag { nameRecord = rec }
                records.append(rec)
            }

            guard let nameRec = nameRecord,
                  nameRec.length <= 64 * 1024 * 1024,
                  let nameData = readExact(handle, offset: UInt64(nameRec.offset), count: Int(nameRec.length), fileSize: fileSize) else {
                continue
            }

            if postScriptNames(inNameTable: nameData).contains(postScriptName) {
                matchedFace = (sfntVersion, records)
                break
            }
        }

        guard let face = matchedFace else { return nil }

        // 3. 依 tag 排序並計算新 Offset Table、各表 offset（4 位元組對齊）與 checksum
        let sortedRecords = face.records.sorted { $0.tag < $1.tag }
        let numTables = UInt16(sortedRecords.count)

        var maxPow2: UInt16 = 1
        var entrySelector: UInt16 = 0
        while maxPow2 &* 2 <= numTables {
            maxPow2 &*= 2
            entrySelector += 1
        }
        let searchRange: UInt16 = maxPow2 * 16
        let rangeShift: UInt16 = numTables * 16 - searchRange

        let headerSize = 12 + sortedRecords.count * 16
        var currentOffset = UInt64(headerSize)

        var newRecords: [TableRecord] = []
        newRecords.reserveCapacity(sortedRecords.count)
        var tablePayloads: [Data] = []
        tablePayloads.reserveCapacity(sortedRecords.count)
        var headOutOffset: Int?

        for rec in sortedRecords {
            guard currentOffset <= UInt64(UInt32.max),
                  let rawTable = readExact(handle, offset: UInt64(rec.offset), count: Int(rec.length), fileSize: fileSize) else {
                return nil
            }
            var tableData = rawTable
            if rec.tag == headTag {
                guard tableData.count >= 12 else { return nil }
                headOutOffset = Int(currentOffset)
                // head.checkSumAdjustment 在算 head checksum 與整檔 checksum 時必須先歸零
                tableData[8] = 0
                tableData[9] = 0
                tableData[10] = 0
                tableData[11] = 0
            }

            let checksum = sfntChecksum(tableData)
            newRecords.append(TableRecord(
                tag: rec.tag,
                checkSum: checksum,
                offset: UInt32(currentOffset),
                length: UInt32(tableData.count)
            ))
            tablePayloads.append(tableData)

            let pad = (4 - (tableData.count % 4)) % 4
            guard let nextOffset = currentOffset.checkedAdd(UInt64(tableData.count + pad)),
                  nextOffset <= UInt64(Int.max) else {
                return nil
            }
            currentOffset = nextOffset
        }

        // 4. 寫出完整 sfnt 並回填 head.checkSumAdjustment
        var out = Data()
        out.reserveCapacity(Int(currentOffset))

        appendUInt32BE(&out, face.sfntVersion)
        appendUInt16BE(&out, numTables)
        appendUInt16BE(&out, searchRange)
        appendUInt16BE(&out, entrySelector)
        appendUInt16BE(&out, rangeShift)

        for rec in newRecords {
            appendUInt32BE(&out, rec.tag)
            appendUInt32BE(&out, rec.checkSum)
            appendUInt32BE(&out, rec.offset)
            appendUInt32BE(&out, rec.length)
        }

        let zeroPad = Data([0, 0, 0])
        for payload in tablePayloads {
            out.append(payload)
            let pad = (4 - (payload.count % 4)) % 4
            if pad > 0 {
                out.append(zeroPad[0..<pad])
            }
        }

        if let headPos = headOutOffset, headPos + 12 <= out.count {
            let wholeChecksum = sfntChecksum(out)
            let adjustment = UInt32(0xB1B0AFBA) &- wholeChecksum
            out[headPos + 8] = UInt8((adjustment >> 24) & 0xFF)
            out[headPos + 9] = UInt8((adjustment >> 16) & 0xFF)
            out[headPos + 10] = UInt8((adjustment >> 8) & 0xFF)
            out[headPos + 11] = UInt8(adjustment & 0xFF)
        }

        return out
    }

    /// 解析 name table 裡所有 nameID == 6（PostScript 名）的字串。
    private static func postScriptNames(inNameTable data: Data) -> [String] {
        guard data.count >= 6 else { return [] }
        let count = Int(readUInt16BE(data, at: 2))
        let storageOffset = Int(readUInt16BE(data, at: 4))
        guard 6 + count * 12 <= data.count, storageOffset <= data.count else { return [] }

        var names: [String] = []
        for i in 0..<count {
            let recBase = 6 + i * 12
            let platformID = readUInt16BE(data, at: recBase)
            let encodingID = readUInt16BE(data, at: recBase + 2)
            let nameID = readUInt16BE(data, at: recBase + 6)
            guard nameID == 6 else { continue }

            let strLen = Int(readUInt16BE(data, at: recBase + 8))
            let strOffset = Int(readUInt16BE(data, at: recBase + 10))
            let start = storageOffset + strOffset
            let end = start + strLen
            guard start >= storageOffset, end <= data.count, start <= end else { continue }

            let slice = data[start..<end]
            let decoded: String?
            if platformID == 3 || platformID == 0 {
                decoded = String(data: slice, encoding: .utf16BigEndian)
            } else if platformID == 1 && encodingID == 0 {
                decoded = String(data: slice, encoding: .macOSRoman) ?? String(data: slice, encoding: .ascii)
            } else {
                decoded = String(data: slice, encoding: .utf8) ?? String(data: slice, encoding: .utf16BigEndian)
            }
            if let s = decoded, !s.isEmpty {
                names.append(s)
            }
        }
        return names
    }

    /// OpenType table / 整檔 checksum（大端序每 4 位元組加總，尾端不足補 0）。
    static func sfntChecksum(_ data: Data) -> UInt32 {
        var sum: UInt32 = 0
        data.withUnsafeBytes { raw in
            let count = raw.count
            var i = 0
            while i + 4 <= count {
                let v = (UInt32(raw[i]) << 24)
                    | (UInt32(raw[i + 1]) << 16)
                    | (UInt32(raw[i + 2]) << 8)
                    | UInt32(raw[i + 3])
                sum = sum &+ v
                i += 4
            }
            if i < count {
                var tail: UInt32 = 0
                let rem = count - i
                for j in 0..<rem {
                    tail |= UInt32(raw[i + j]) << (24 - j * 8)
                }
                sum = sum &+ tail
            }
        }
        return sum
    }

    private static func readExact(_ handle: FileHandle, offset: UInt64, count: Int, fileSize: UInt64) -> Data? {
        guard count >= 0,
              let end = offset.checkedAdd(UInt64(count)),
              end <= fileSize else {
            return nil
        }
        if count == 0 { return Data() }
        do {
            try handle.seek(toOffset: offset)
            guard let data = try handle.read(upToCount: count), data.count == count else {
                return nil
            }
            return data
        } catch {
            return nil
        }
    }

    private static func readUInt16BE(_ data: Data, at offset: Int) -> UInt16 {
        let base = data.startIndex + offset
        return (UInt16(data[base]) << 8) | UInt16(data[base + 1])
    }

    private static func readUInt32BE(_ data: Data, at offset: Int) -> UInt32 {
        let base = data.startIndex + offset
        return (UInt32(data[base]) << 24)
            | (UInt32(data[base + 1]) << 16)
            | (UInt32(data[base + 2]) << 8)
            | UInt32(data[base + 3])
    }

    private static func appendUInt16BE(_ data: inout Data, _ value: UInt16) {
        data.append(UInt8((value >> 8) & 0xFF))
        data.append(UInt8(value & 0xFF))
    }

    private static func appendUInt32BE(_ data: inout Data, _ value: UInt32) {
        data.append(UInt8((value >> 24) & 0xFF))
        data.append(UInt8((value >> 16) & 0xFF))
        data.append(UInt8((value >> 8) & 0xFF))
        data.append(UInt8(value & 0xFF))
    }
}

private extension UInt64 {
    func checkedAdd(_ other: UInt64) -> UInt64? {
        let (sum, overflow) = addingReportingOverflow(other)
        return overflow ? nil : sum
    }
}

/// 聊天頁抽取字型的自訂 URL scheme（codenv-font://）：
/// 比照 LocalImageScheme，只允許回傳「已註冊且位於抽出資料夾內」的檔案（固定代號對照，不接受任意路徑、不可 path traversal）。
final class ChatFontScheme: NSObject, WKURLSchemeHandler {
    static let scheme = "codenv-font"
    static let shared = ChatFontScheme()

    private struct RegisteredFile {
        let fileURL: URL
        let allowedDirPath: String
    }

    private let registryLock = NSLock()
    private var registry: [String: RegisteredFile] = [:]

    private let queue: OperationQueue = {
        let q = OperationQueue()
        q.name = "codenv-font"
        q.maxConcurrentOperationCount = 2
        q.qualityOfService = .userInitiated
        return q
    }()

    /// 還沒回覆、也還沒被網頁取消的請求（只在主執行緒碰）
    private var active = Set<ObjectIdentifier>()
    private let activeLock = NSLock()
    private var activeCopy = Set<ObjectIdentifier>()

    private func setActive(_ k: ObjectIdentifier, _ on: Bool) {
        activeLock.lock()
        if on { activeCopy.insert(k) } else { activeCopy.remove(k) }
        activeLock.unlock()
    }

    private func isActive(_ k: ObjectIdentifier) -> Bool {
        activeLock.lock()
        defer { activeLock.unlock() }
        return activeCopy.contains(k)
    }

    /// 註冊抽出資料夾內的字型檔，回傳固定代號組成的 `codenv-font://font/<token>.ttf`。
    /// 檔案必須實際位於 `allowedDirectory` 底下，否則拒絕註冊並回 nil。
    @discardableResult
    func register(fileURL: URL, allowedDirectory: URL) -> String? {
        let realDir = allowedDirectory.standardizedFileURL.resolvingSymlinksInPath().path
        let dirPrefix = realDir.hasSuffix("/") ? realDir : realDir + "/"
        let realFile = fileURL.standardizedFileURL.resolvingSymlinksInPath()
        guard realFile.path.hasPrefix(dirPrefix) else { return nil }

        let token = SHA256.hash(data: Data(realFile.path.utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
        registryLock.lock()
        registry[token] = RegisteredFile(fileURL: realFile, allowedDirPath: dirPrefix)
        registryLock.unlock()
        return "\(Self.scheme)://font/\(token).ttf"
    }

    /// 從 `codenv-font://font/<24位hex>.ttf` 查白名單並讀取檔案內容；任何非法路徑、未註冊代號或目錄外檔案一律回 nil。
    func load(_ url: URL) -> Data? {
        guard url.scheme == Self.scheme,
              url.host == "font",
              url.query == nil,
              url.fragment == nil else {
            return nil
        }
        // 只認嚴格的 "/<24位小寫hex>.ttf"，拒絕任何多層路徑或 ".."
        let rawPath = url.path
        guard rawPath.hasPrefix("/"), rawPath.hasSuffix(".ttf") else { return nil }
        let token = String(rawPath.dropFirst().dropLast(4))
        guard token.count == 24,
              token.unicodeScalars.allSatisfy({ ($0 >= "0" && $0 <= "9") || ($0 >= "a" && $0 <= "f") }) else {
            return nil
        }

        registryLock.lock()
        let entry = registry[token]
        registryLock.unlock()
        guard let entry else { return nil }

        let realFile = entry.fileURL.standardizedFileURL.resolvingSymlinksInPath()
        guard realFile.path.hasPrefix(entry.allowedDirPath),
              let v = try? realFile.resourceValues(forKeys: [.isRegularFileKey]),
              v.isRegularFile == true else {
            return nil
        }
        return try? Data(contentsOf: realFile)
    }

    func webView(_ webView: WKWebView, start task: WKURLSchemeTask) {
        let key = ObjectIdentifier(task as AnyObject)
        active.insert(key)
        setActive(key, true)
        let url = task.request.url
        queue.addOperation { [weak self] in
            guard let self, self.isActive(key) else { return }
            let data = url.flatMap { self.load($0) }
            DispatchQueue.main.async {
                guard self.active.remove(key) != nil else { return }
                self.setActive(key, false)
                guard let url, let data else {
                    if let url, let r = HTTPURLResponse(
                        url: url,
                        statusCode: 404,
                        httpVersion: "HTTP/1.1",
                        headerFields: ["Access-Control-Allow-Origin": "*"]
                    ) {
                        task.didReceive(r)
                        task.didFinish()
                    } else {
                        task.didFailWithError(URLError(.fileDoesNotExist))
                    }
                    return
                }
                let r = HTTPURLResponse(
                    url: url,
                    statusCode: 200,
                    httpVersion: "HTTP/1.1",
                    headerFields: [
                        "Content-Type": "font/ttf",
                        "Content-Length": "\(data.count)",
                        "Access-Control-Allow-Origin": "*",
                        "Cache-Control": "public, max-age=31536000, immutable",
                    ]
                )!
                task.didReceive(r)
                task.didReceive(data)
                task.didFinish()
            }
        }
    }

    func webView(_ webView: WKWebView, stop task: WKURLSchemeTask) {
        let key = ObjectIdentifier(task as AnyObject)
        active.remove(key)
        setActive(key, false)
    }
}
