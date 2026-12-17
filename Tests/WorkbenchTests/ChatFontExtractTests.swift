import CoreText
import Foundation
import XCTest
@testable import Workbench

final class ChatFontExtractTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("codenv-font-extract-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
        try super.tearDownWithError()
    }

    /// 找一個系統內建（/System/Library/Fonts 底下、唯讀）的 .ttc 作為測試來源，絕不碰 ~/Library/Fonts。
    private func findSystemTTC() -> URL? {
        let candidates = [
            "/System/Library/Fonts/Helvetica.ttc",
            "/System/Library/Fonts/HelveticaNeue.ttc",
            "/System/Library/Fonts/Menlo.ttc",
            "/System/Library/Fonts/Avenir.ttc",
            "/System/Library/Fonts/Optima.ttc",
            "/System/Library/Fonts/PingFang.ttc",
        ]
        for path in candidates {
            let url = URL(fileURLWithPath: path)
            if FileManager.default.fileExists(atPath: path), ChatFontExtract.isTTCFile(url) {
                return url
            }
        }
        return nil
    }

    func testExtractSystemTTCFaceAndPreserveSource() throws {
        guard let sourceURL = findSystemTTC() else {
            throw XCTSkip("找不到 /System/Library/Fonts 底下的系統 .ttc 字型檔")
        }

        let beforeVals = try sourceURL.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        let beforeSize = try XCTUnwrap(beforeVals.fileSize)
        let beforeMtime = try XCTUnwrap(beforeVals.contentModificationDate)

        guard let descriptors = CTFontManagerCreateFontDescriptorsFromURL(sourceURL as CFURL) as? [CTFontDescriptor],
              !descriptors.isEmpty else {
            XCTFail("無法透過 CoreText 讀取系統 TTC：\(sourceURL.path)")
            return
        }

        // 優先挑第 2 面（index 1），驗證能正確抽出非首面
        let targetDesc = descriptors.count > 1 ? descriptors[1] : descriptors[0]
        let psName = try XCTUnwrap(CTFontDescriptorCopyAttribute(targetDesc, kCTFontNameAttribute) as? String)
        let origFont = CTFontCreateWithFontDescriptor(targetDesc, 16, nil)
        let origGlyphCount = CTFontGetGlyphCount(origFont)
        XCTAssertGreaterThan(origGlyphCount, 0)

        let cacheDir = tempDir.appendingPathComponent("cache", isDirectory: true)
        let extractedURL = try XCTUnwrap(
            ChatFontExtract.extractFace(from: sourceURL, postScriptName: psName, into: cacheDir),
            "應成功抽出 TTC 單一面：\(psName)"
        )

        // 抽出的檔必須是獨立 sfnt（非 ttcf）
        XCTAssertTrue(FileManager.default.fileExists(atPath: extractedURL.path))
        XCTAssertFalse(ChatFontExtract.isTTCFile(extractedURL))

        // CoreText 讀得回來、PostScript 名正確、glyph count 與原面相同
        let extractedDescs = try XCTUnwrap(
            CTFontManagerCreateFontDescriptorsFromURL(extractedURL as CFURL) as? [CTFontDescriptor]
        )
        XCTAssertEqual(extractedDescs.count, 1)
        let extractedPS = CTFontDescriptorCopyAttribute(extractedDescs[0], kCTFontNameAttribute) as? String
        XCTAssertEqual(extractedPS, psName)

        let extractedFont = CTFontCreateWithFontDescriptor(extractedDescs[0], 16, nil)
        XCTAssertEqual(CTFontGetGlyphCount(extractedFont), origGlyphCount)

        // 來源檔大小與修改時間完全沒有被更動
        let afterVals = try sourceURL.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        XCTAssertEqual(afterVals.fileSize, beforeSize)
        XCTAssertEqual(afterVals.contentModificationDate, beforeMtime)

        // 再次抽取同一面應直接命中快取、回傳同一個檔案
        let cachedURL = ChatFontExtract.extractFace(from: sourceURL, postScriptName: psName, into: cacheDir)
        XCTAssertEqual(cachedURL, extractedURL)

        // 不應留下任何暫存檔
        let entries = try FileManager.default.contentsOfDirectory(atPath: cacheDir.path)
        XCTAssertFalse(entries.contains { $0.contains(".tmp-") })

        // 不存在的 PostScript 名應回 nil
        XCTAssertNil(ChatFontExtract.extractFace(from: sourceURL, postScriptName: "NoSuchFont-Regular-99999", into: cacheDir))
    }

    func testNonTTCReturnsNil() throws {
        let cacheDir = tempDir.appendingPathComponent("cache", isDirectory: true)

        // 1. 純文字檔（非 TTC）
        let textFile = tempDir.appendingPathComponent("plain.txt")
        try Data("not a font file at all".utf8).write(to: textFile)
        XCTAssertFalse(ChatFontExtract.isTTCFile(textFile))
        XCTAssertNil(ChatFontExtract.extractFace(from: textFile, postScriptName: "Plain", into: cacheDir))

        // 2. 單面 sfnt（若找得到系統 TTC，先抽出一面再把獨立 .ttf 丟回去驗證非 TTC 回 nil）
        if let sourceURL = findSystemTTC(),
           let descs = CTFontManagerCreateFontDescriptorsFromURL(sourceURL as CFURL) as? [CTFontDescriptor],
           let first = descs.first,
           let psName = CTFontDescriptorCopyAttribute(first, kCTFontNameAttribute) as? String,
           let standalone = ChatFontExtract.extractFace(from: sourceURL, postScriptName: psName, into: cacheDir) {
            XCTAssertFalse(ChatFontExtract.isTTCFile(standalone))
            XCTAssertNil(ChatFontExtract.extractFace(from: standalone, postScriptName: psName, into: cacheDir))
        }
    }

    func testCorruptTTCReturnsNilWithoutCrashing() throws {
        let cacheDir = tempDir.appendingPathComponent("corrupt-cache", isDirectory: true)

        // 1. 截斷的 4-byte "ttcf"
        let truncated = tempDir.appendingPathComponent("truncated.ttc")
        try Data([0x74, 0x74, 0x63, 0x66]).write(to: truncated)
        XCTAssertNil(ChatFontExtract.extractFace(from: truncated, postScriptName: "Test-Regular", into: cacheDir))

        // 2. numFonts 超大（溢位攻擊）
        var hugeCount = Data([0x74, 0x74, 0x63, 0x66, 0x00, 0x01, 0x00, 0x00, 0xFF, 0xFF, 0xFF, 0xFF])
        hugeCount.append(Data(repeating: 0, count: 16))
        let hugeFile = tempDir.appendingPathComponent("huge-count.ttc")
        try hugeCount.write(to: hugeFile)
        XCTAssertNil(ChatFontExtract.extractFace(from: hugeFile, postScriptName: "Test-Regular", into: cacheDir))

        // 3. faceOffset 指到檔案外
        let oobFace = Data([
            0x74, 0x74, 0x63, 0x66, // "ttcf"
            0x00, 0x01, 0x00, 0x00, // version 1.0
            0x00, 0x00, 0x00, 0x01, // numFonts = 1
            0x7F, 0xFF, 0xFF, 0xFF, // faceOffset 越界
        ])
        let oobFaceFile = tempDir.appendingPathComponent("oob-face.ttc")
        try oobFace.write(to: oobFaceFile)
        XCTAssertNil(ChatFontExtract.extractFace(from: oobFaceFile, postScriptName: "Test-Regular", into: cacheDir))

        // 4. table record offset/length 越界
        let oobTable = Data([
            0x74, 0x74, 0x63, 0x66, // "ttcf"
            0x00, 0x01, 0x00, 0x00, // version 1.0
            0x00, 0x00, 0x00, 0x01, // numFonts = 1
            0x00, 0x00, 0x00, 0x10, // faceOffset = 16
            // offset table @ 16 (12 bytes)
            0x00, 0x01, 0x00, 0x00, // sfntVersion
            0x00, 0x01,             // numTables = 1
            0x00, 0x10, 0x00, 0x00, 0x00, 0x00,
            // table record @ 28 (16 bytes)
            0x6E, 0x61, 0x6D, 0x65, // "name"
            0x00, 0x00, 0x00, 0x00, // checkSum
            0x00, 0x00, 0x10, 0x00, // offset 越界
            0x00, 0x00, 0x01, 0x00, // length
        ])
        let oobTableFile = tempDir.appendingPathComponent("oob-table.ttc")
        try oobTable.write(to: oobTableFile)
        XCTAssertNil(ChatFontExtract.extractFace(from: oobTableFile, postScriptName: "Test-Regular", into: cacheDir))

        // 5. 結構上找得到 nameID 6，但實際不是合法字型（缺少必要表格 → CoreText 驗證必須失敗並清理暫存檔）
        let fakeName = makeMinimalNameTable(postScriptName: "FakeBroken-Regular")
        var brokenFont = Data([
            0x74, 0x74, 0x63, 0x66, // "ttcf"
            0x00, 0x01, 0x00, 0x00, // version 1.0
            0x00, 0x00, 0x00, 0x01, // numFonts = 1
            0x00, 0x00, 0x00, 0x10, // faceOffset = 16
            // offset table @ 16 (12 bytes)
            0x00, 0x01, 0x00, 0x00, // sfntVersion
            0x00, 0x01,             // numTables = 1
            0x00, 0x10, 0x00, 0x00, 0x00, 0x00,
            // table record @ 28 (16 bytes) -> data starts at 44 (0x2C)
            0x6E, 0x61, 0x6D, 0x65, // "name"
            0x00, 0x00, 0x00, 0x00,
            0x00, 0x00, 0x00, 0x2C,
        ])
        let nameLen = UInt32(fakeName.count)
        brokenFont.append(contentsOf: [
            UInt8((nameLen >> 24) & 0xFF),
            UInt8((nameLen >> 16) & 0xFF),
            UInt8((nameLen >> 8) & 0xFF),
            UInt8(nameLen & 0xFF),
        ])
        brokenFont.append(fakeName)
        let brokenFile = tempDir.appendingPathComponent("broken-coretext.ttc")
        try brokenFont.write(to: brokenFile)
        XCTAssertNil(ChatFontExtract.extractFace(from: brokenFile, postScriptName: "FakeBroken-Regular", into: cacheDir))

        if FileManager.default.fileExists(atPath: cacheDir.path) {
            let leftover = try FileManager.default.contentsOfDirectory(atPath: cacheDir.path)
            XCTAssertTrue(leftover.isEmpty, "失敗時不應留下暫存檔或半截檔：\(leftover)")
        }
    }

    func testSchemeWhitelistAndPathTraversalBlocked() throws {
        let allowedDir = tempDir.appendingPathComponent("allowed", isDirectory: true)
        try FileManager.default.createDirectory(at: allowedDir, withIntermediateDirectories: true)

        let fontFile = allowedDir.appendingPathComponent("sample.ttf")
        let payload = Data([0x00, 0x01, 0x00, 0x00, 0xDE, 0xAD, 0xBE, 0xEF])
        try payload.write(to: fontFile)

        let outsideFile = tempDir.appendingPathComponent("outside.ttf")
        try Data("secret".utf8).write(to: outsideFile)

        // 目錄外的檔案必須拒絕註冊
        XCTAssertNil(ChatFontScheme.shared.register(fileURL: outsideFile, allowedDirectory: allowedDir))

        // 目錄內的檔案可註冊並透過白名單代號讀取
        let schemeStr = try XCTUnwrap(ChatFontScheme.shared.register(fileURL: fontFile, allowedDirectory: allowedDir))
        let validURL = try XCTUnwrap(URL(string: schemeStr))
        XCTAssertEqual(ChatFontScheme.shared.load(validURL), payload)

        // path traversal、未註冊代號、錯誤 host、帶 query 全部必須回 nil
        let blocked = [
            "codenv-font://font/../../etc/passwd",
            "codenv-font://font/%2e%2e/outside.ttf",
            "codenv-font://font/000000000000000000000000.ttf",
            "codenv-font://other/000000000000000000000000.ttf",
            schemeStr + "?x=1",
        ]
        for s in blocked {
            if let u = URL(string: s) {
                XCTAssertNil(ChatFontScheme.shared.load(u), "應拒絕非法網址：\(s)")
            }
        }
    }

    private func makeMinimalNameTable(postScriptName: String) -> Data {
        let encoded = Data(postScriptName.utf8) // ASCII → MacRoman (platform 1, encoding 0)
        var d = Data()
        // format = 0, count = 1, stringOffset = 6 + 12 = 18
        d.append(contentsOf: [0x00, 0x00, 0x00, 0x01, 0x00, 0x12])
        // NameRecord: platform=1, encoding=0, language=0, nameID=6, length, offset=0
        let len = UInt16(encoded.count)
        d.append(contentsOf: [
            0x00, 0x01, // platformID = 1 (Macintosh)
            0x00, 0x00, // encodingID = 0 (Roman)
            0x00, 0x00, // languageID = 0
            0x00, 0x06, // nameID = 6 (PostScript name)
            UInt8((len >> 8) & 0xFF), UInt8(len & 0xFF),
            0x00, 0x00, // stringOffset = 0
        ])
        d.append(encoded)
        return d
    }

    func testSmallSystemCollectionsAreNotExtracted() {
        // Menlo.ttc 只有幾面：不抽，聊天頁照舊用原字型（也就不會在測試或系統字型下寫檔）
        let menlo = URL(fileURLWithPath: "/System/Library/Fonts/Menlo.ttc")
        XCTAssertGreaterThan(ChatFontExtract.faceCount(of: menlo), 0)
        XCTAssertLessThanOrEqual(ChatFontExtract.faceCount(of: menlo), ChatFontExtract.superCollectionFaces)
        XCTAssertNil(ChatFontExtract.shared.faces(forPostScriptName: "Menlo-Regular", onReady: { XCTFail("不該排背景抽取") }))
    }
}
