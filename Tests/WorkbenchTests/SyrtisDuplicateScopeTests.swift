import XCTest
@testable import Workbench

// Syrtis 重複 scope 合併的考卷（規格：audit/2026-12-01/syrtis-dup-scope-spec.md）。
// 全部走「歷史檔 JSON → parseHistoryData → matchScopes」，與實際讀檔路徑相同；時間一律以 now 為基準，不讀牆上時間。

@MainActor
final class SyrtisDuplicateScopeTests: XCTestCase {

    private let now = Date(timeIntervalSince1970: 1_764_000_000)
    private let accountName = "acct-n"
    private let otherAccountName = "acct-q"

    private let c3p = SyrtisQuotaReader.thirdPartyWeeklyKey
    private let cGW = SyrtisQuotaReader.geminiWeeklyKey
    private let c5h = SyrtisQuotaReader.gemini5hKey

    /// 共用帳號的快取週 resetAt（兩個 scope 預設與它完全相同）。
    private var resetGemini: Date { now.addingTimeInterval(2 * 86400) }
    private var resetClaude: Date { now.addingTimeInterval(3 * 86400) }

    /// 第 i 個成對時間點（最早為 now-1 小時，相隔 60 秒，遠大於 10 秒容差，相鄰時間點不會互相配對）。
    private func slot(_ i: Int, offset: TimeInterval = 0) -> Date {
        now.addingTimeInterval(-3600 + Double(i) * 60 + offset)
    }

    private struct Fixture {
        let scope: String
        let geminiWeeklyReset: Date
        let claudeWeeklyReset: Date
        let rows: [(key: String, used: Double, at: Date)]
    }

    private func fixture(
        _ scope: String,
        _ rows: [(key: String, used: Double, at: Date)],
        gemini: Date? = nil,
        claude: Date? = nil
    ) -> Fixture {
        Fixture(
            scope: scope,
            geminiWeeklyReset: gemini ?? resetGemini,
            claudeWeeklyReset: claude ?? resetClaude,
            rows: rows
        )
    }

    /// 只在 Claude 每週視窗放樣本（用於成對數、數值、時間的考卷）。
    private func rows3p(_ values: [Double], offset: TimeInterval = 0) -> [(key: String, used: Double, at: Date)] {
        values.indices.map { i in (key: c3p, used: values[i], at: slot(i, offset: offset)) }
    }

    private func makeAccount(_ name: String) -> AgySwapStatus.Account {
        AgySwapStatus.Account(name: name, invalid: false, exhausted: [:], verifyFailures: 0, verifyFailedAt: nil)
    }

    private func makeCacheEntry(
        account: String,
        readAt: Date,
        geminiWeeklyReset: Date?,
        claudeWeeklyReset: Date?
    ) -> AgySwapUsageCacheEntry {
        var pools: [AgySwapCachedPool] = []
        if let d = geminiWeeklyReset {
            pools.append(AgySwapCachedPool(name: "Gemini 每週", remainingPercent: 50, resetAt: d))
        }
        if let d = claudeWeeklyReset {
            pools.append(AgySwapCachedPool(name: "Claude 每週", remainingPercent: 70, resetAt: d))
        }
        return AgySwapUsageCacheEntry(account: account, readAt: readAt, pools: pools, source: "mac")
    }

    private func makeSample(used: Double, resetAt: Date, sampledAt: Date) -> [String: Any] {
        [
            "usedPercent": used,
            "resetAt": resetAt.timeIntervalSince1970,
            "sampledAt": sampledAt.timeIntervalSince1970,
        ]
    }

    private func makeSeries(scope: String, windowKey: String, samples: [[String: Any]]) -> [String: Any] {
        [
            "providerId": "antigravity",
            "accountScope": scope,
            "windowKey": windowKey,
            "samples": samples,
        ]
    }

    /// 組出歷史檔 JSON。每個 scope 的兩個週視窗各放一筆 50% 的錨點（時間早於所有成對樣本），
    /// 讓 resetAt 指紋一定存在；各 scope 錨點互差 60 秒，不會彼此成對。
    private func historyData(_ fixtures: [Fixture], includeAnchors: Bool = true) throws -> Data {
        var series: [[String: Any]] = []
        let earliestRowAt = fixtures.flatMap(\.rows).map(\.at).min() ?? now
        let anchorBase = min(now.addingTimeInterval(-3600), earliestRowAt)
        for (index, fx) in fixtures.enumerated() {
            var rows = fx.rows
            if includeAnchors {
                let anchorAt = anchorBase.addingTimeInterval(-7200 - Double(index) * 60)
                rows.append((key: cGW, used: 50, at: anchorAt))
                rows.append((key: c3p, used: 50, at: anchorAt))
            }
            for key in [c5h, cGW, c3p] {
                let matching = rows.filter { $0.key == key }
                guard !matching.isEmpty else { continue }
                let resetAt: Date
                if key == c5h {
                    resetAt = now.addingTimeInterval(5 * 3600)
                } else if key == cGW {
                    resetAt = fx.geminiWeeklyReset
                } else {
                    resetAt = fx.claudeWeeklyReset
                }
                let samples = matching.map { makeSample(used: $0.used, resetAt: resetAt, sampledAt: $0.at) }
                series.append(makeSeries(scope: fx.scope, windowKey: key, samples: samples))
            }
        }
        let root: [String: Any] = ["schemaVersion": 4, "series": series]
        return try JSONSerialization.data(withJSONObject: root, options: [.sortedKeys])
    }

    /// 走真實路徑：歷史檔 JSON → parseHistoryData → matchScopes（現用帳號為 nil，只看快取指紋）。
    private func runMatch(
        _ fixtures: [Fixture],
        accounts: [String]? = nil
    ) throws -> SyrtisMatchResult {
        let scopes = try XCTUnwrap(SyrtisQuotaReader.parseHistoryData(try historyData(fixtures)))
        let cache = makeCacheEntry(
            account: accountName,
            readAt: now,
            geminiWeeklyReset: resetGemini,
            claudeWeeklyReset: resetClaude
        )
        return SyrtisQuotaReader.matchScopes(
            scopes: scopes,
            accounts: (accounts ?? [accountName]).map { makeAccount($0) },
            activeAccountName: nil,
            activeLiveBuckets: nil,
            cachedEntries: [accountName: cache],
            savedMatches: [:],
            now: now
        )
    }

    /// 預期「合併成功」：帳號配上、代表 scope 是指定的那個、無衝突。
    private func assertMerged(
        _ res: SyrtisMatchResult,
        into representative: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertEqual(res.matchedByAccount[accountName]?.scope, representative, file: file, line: line)
        XCTAssertEqual(res.matchedByAccount[accountName]?.method, SyrtisMatchMethod.cacheFingerprint, file: file, line: line)
        XCTAssertTrue(res.conflictAccounts.isEmpty, file: file, line: line)
        XCTAssertTrue(res.conflictScopes.isEmpty, file: file, line: line)
    }

    /// 預期「維持衝突」：帳號不配、衝突帳號與衝突 scope 都是指定的。
    private func assertStillConflict(
        _ res: SyrtisMatchResult,
        scopes: Set<String>,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertNil(res.matchedByAccount[accountName], file: file, line: line)
        XCTAssertEqual(res.conflictAccounts, [accountName], file: file, line: line)
        XCTAssertEqual(res.conflictScopes, scopes, file: file, line: line)
    }

    // MARK: - 正例

    /// P1：JmGfor／yZIf-S 的實際數字形狀——3p 5.88/5.88；Gemini 每週 5.28/5.95；Gemini 5h 兩組 2.56/3.33、2.62/3.33。
    /// 兩個週視窗 resetAt 吻合，帳號快取指紋與兩者吻合 → 帳號配上，代表 scope 是較新的那個，無衝突。
    /// 修之前（現行嚴格一對一）必為衝突、配不上。
    func testP1RealShapeDuplicateScopesMergeToNewestAndAccountMatches() throws {
        let a = fixture("scope-p1-a", [
            (key: c3p, used: 5.88, at: slot(0)),
            (key: cGW, used: 5.28, at: slot(0)),
            (key: c5h, used: 2.56, at: slot(1)),
            (key: c5h, used: 2.62, at: slot(2)),
        ])
        let b = fixture("scope-p1-b", [
            (key: c3p, used: 5.88, at: slot(0, offset: 2)),
            (key: cGW, used: 5.95, at: slot(0, offset: 3)),
            (key: c5h, used: 3.33, at: slot(1)),
            (key: c5h, used: 3.33, at: slot(2, offset: 2)),
        ])
        let res = try runMatch([a, b])
        assertMerged(res, into: "scope-p1-b")
    }

    /// N2b：邊界成對（任一邊 ≤ 0.5）不計入成對數、也不當反證。
    /// 三對中間值完全相同，第四對是 0.2 對 40.0（差 39.8）但屬邊界 → 仍然合併。
    func testBoundaryPairIsNotCounterEvidence() throws {
        let a = fixture("scope-a", rows3p([10, 10, 10, 0.2]))
        let b = fixture("scope-b", rows3p([10, 10, 10, 40], offset: 2))
        let res = try runMatch([a, b])
        assertMerged(res, into: "scope-b")
    }

    /// N4b：成對數剛好 3 → 接受（與 N4「成對數 2 → 拒絕」成對，卡住下界）。
    func testExactlyThreeCountedPairsIsAccepted() throws {
        let a = fixture("scope-a", rows3p([10, 10, 10]))
        let b = fixture("scope-b", rows3p([10, 10, 10], offset: 2))
        let res = try runMatch([a, b])
        assertMerged(res, into: "scope-b")
    }

    /// N5b：差恰好 1.0 → 接受（上界包含 1.0）。
    func testPairedDiffExactlyOneIsAccepted() throws {
        let a = fixture("scope-a", rows3p([10, 10, 10]))
        let b = fixture("scope-b", rows3p([11, 11, 11], offset: 2))
        let res = try runMatch([a, b])
        assertMerged(res, into: "scope-b")
    }

    /// N7b：三個 scope 兩兩都通過（差 0.5、0.5、1.0）→ 全部合併，代表是最新的 scope-c。
    func testThreeScopesAllPairsPassMergeIntoNewest() throws {
        let a = fixture("scope-a", rows3p([10, 10, 10]))
        let b = fixture("scope-b", rows3p([10.5, 10.5, 10.5], offset: 2))
        let c = fixture("scope-c", rows3p([11, 11, 11], offset: 4))
        let res = try runMatch([a, b, c])
        assertMerged(res, into: "scope-c")
    }

    /// 停更超過 8 小時：其中一個 scope 在 9 小時前停止更新，另一邊持續更新到現在（> 30 分鐘、> 12 筆）。
    /// 放寬成 7 天 / 2100 筆後，停更前的 ≥3 對吻合樣本仍保留 → 合併成功且帳號配上；
    /// 若停更前其中一對差 > 1.0 → 仍拒絕合併並維持衝突。
    func testDuplicateScopeStoppedOverEightHoursMergesWhenConsistentAndRejectsMismatch() throws {
        let stoppedAt = now.addingTimeInterval(-9 * 3600)
        let stoppedRows: [(key: String, used: Double, at: Date)] = [
            (key: c3p, used: 12.0, at: stoppedAt),
            (key: c3p, used: 14.5, at: stoppedAt.addingTimeInterval(60)),
            (key: c3p, used: 16.0, at: stoppedAt.addingTimeInterval(120)),
            (key: c3p, used: 18.2, at: stoppedAt.addingTimeInterval(180)),
        ]
        let stopped = fixture("scope-stopped", stoppedRows)

        let activeTailRows: [(key: String, used: Double, at: Date)] = (0...32).map { step in
            let at = now.addingTimeInterval(-8 * 3600 + Double(step) * 900)
            return (key: c3p, used: 20.0 + Double(step) * 0.5, at: at)
        }

        let activeMatchingRows: [(key: String, used: Double, at: Date)] = [
            (key: c3p, used: 12.3, at: stoppedAt.addingTimeInterval(2)),
            (key: c3p, used: 14.5, at: stoppedAt.addingTimeInterval(62)),
            (key: c3p, used: 16.8, at: stoppedAt.addingTimeInterval(122)),
            (key: c3p, used: 18.0, at: stoppedAt.addingTimeInterval(182)),
        ] + activeTailRows
        let activeMatching = fixture("scope-active", activeMatchingRows)
        let resMerge = try runMatch([stopped, activeMatching])
        assertMerged(resMerge, into: "scope-active")

        let activeMismatchRows: [(key: String, used: Double, at: Date)] = [
            (key: c3p, used: 12.3, at: stoppedAt.addingTimeInterval(2)),
            (key: c3p, used: 14.5, at: stoppedAt.addingTimeInterval(62)),
            (key: c3p, used: 16.8, at: stoppedAt.addingTimeInterval(122)),
            (key: c3p, used: 19.8, at: stoppedAt.addingTimeInterval(182)),
        ] + activeTailRows
        let activeMismatch = fixture("scope-active", activeMismatchRows)
        let resReject = try runMatch([stopped, activeMismatch])
        assertStillConflict(resReject, scopes: ["scope-stopped", "scope-active"])
    }

    /// 滑動視窗 pairedSamples 與原本 O(n×m) 參考實作在亂序、同時間戳、同差 tie-break 與邊界上完全等價。
    func testPairedSamplesMatchesReferenceOrderAndTieBreaking() {
        func referencePairedSamples(
            _ lhs: [SyrtisWindowSample],
            _ rhs: [SyrtisWindowSample],
            maxGap: TimeInterval
        ) -> [(lhs: SyrtisWindowSample, rhs: SyrtisWindowSample)] {
            var candidates: [(gap: TimeInterval, i: Int, j: Int)] = []
            for i in lhs.indices {
                for j in rhs.indices {
                    let gap = abs(lhs[i].sampledAt.timeIntervalSince(rhs[j].sampledAt))
                    if gap <= maxGap {
                        candidates.append((gap: gap, i: i, j: j))
                    }
                }
            }
            candidates.sort { a, b in
                if a.gap != b.gap { return a.gap < b.gap }
                if a.i != b.i { return a.i < b.i }
                return a.j < b.j
            }
            var usedLeft: Set<Int> = []
            var usedRight: Set<Int> = []
            var pairs: [(lhs: SyrtisWindowSample, rhs: SyrtisWindowSample)] = []
            for candidate in candidates where !usedLeft.contains(candidate.i) && !usedRight.contains(candidate.j) {
                usedLeft.insert(candidate.i)
                usedRight.insert(candidate.j)
                pairs.append((lhs: lhs[candidate.i], rhs: rhs[candidate.j]))
            }
            return pairs
        }

        func makeSampleItem(_ used: Double, offset: TimeInterval) -> SyrtisWindowSample {
            SyrtisWindowSample(
                windowKey: c3p,
                usedPercent: used,
                resetAt: resetClaude,
                sampledAt: now.addingTimeInterval(offset)
            )
        }

        // 故意亂序、包含同時間戳重複、同差 tie-break、搶配最小時間差、精確 10.0 秒與 10.01 秒邊界
        let lhs: [SyrtisWindowSample] = [
            makeSampleItem(10, offset: 50.0),
            makeSampleItem(20, offset: 10.0),
            makeSampleItem(30, offset: 10.0),
            makeSampleItem(40, offset: 12.0),
            makeSampleItem(50, offset: 30.0),
            makeSampleItem(60, offset: 100.0),
            makeSampleItem(70, offset: 200.0),
        ]
        let rhs: [SyrtisWindowSample] = [
            makeSampleItem(11, offset: 110.01), // 與 100.0 差 10.01 > 10.0，不得配
            makeSampleItem(21, offset: 13.0),   // 與 12.0 差 1.0，與 10.0 差 3.0
            makeSampleItem(31, offset: 10.0),   // 與兩個 10.0 同為 gap=0，應配 i=1（原索引較小）
            makeSampleItem(41, offset: 11.0),   // 與 10.0(i=2) 與 12.0(i=3) 差皆 1.0
            makeSampleItem(51, offset: 40.0),   // 與 30.0 / 50.0 差皆 10.0（精確邊界）
            makeSampleItem(61, offset: 200.0 - 10.0), // 與 200.0 差恰好 10.0
        ]

        let actual = SyrtisQuotaReader.pairedSamples(lhs, rhs, maxGap: 10.0)
        let expected = referencePairedSamples(lhs, rhs, maxGap: 10.0)
        XCTAssertEqual(actual.count, expected.count)
        for (a, e) in zip(actual, expected) {
            XCTAssertEqual(a.lhs, e.lhs)
            XCTAssertEqual(a.rhs, e.rhs)
        }

        XCTAssertTrue(SyrtisQuotaReader.pairedSamples([], rhs, maxGap: 10.0).isEmpty)
        XCTAssertTrue(SyrtisQuotaReader.pairedSamples(lhs, [], maxGap: 10.0).isEmpty)
        XCTAssertTrue(SyrtisQuotaReader.pairedSamples(lhs, rhs, maxGap: -1.0).isEmpty)
    }

    // MARK: - 反例（都必須維持衝突）

    /// N1：resetAt 完全相同，但同時段 usedPercent 差 3.0（> 1.0）→ 拒絕。
    func testN1SameResetsButPairedDiffOverOneStaysConflict() throws {
        let a = fixture("scope-a", rows3p([10, 10, 10]))
        let b = fixture("scope-b", rows3p([13, 13, 13], offset: 2))
        let res = try runMatch([a, b])
        assertStillConflict(res, scopes: ["scope-a", "scope-b"])
    }

    /// N2：resetAt 相同，成對樣本只有 0% 與 100% → 全是邊界，成對數 0 → 拒絕。
    func testN2OnlyBoundaryPairsStayConflict() throws {
        let a = fixture("scope-a", rows3p([0, 100, 0]))
        let b = fixture("scope-b", rows3p([0, 100, 0], offset: 2))
        let res = try runMatch([a, b])
        assertStillConflict(res, scopes: ["scope-a", "scope-b"])
    }

    /// N3：沒有時間重疊的樣本（相差 30 秒 > 10 秒）→ 沒有成對 → 拒絕。
    func testN3NoTimeOverlapStaysConflict() throws {
        let a = fixture("scope-a", rows3p([10, 10, 10]))
        let b = fixture("scope-b", rows3p([10, 10, 10], offset: 30))
        let res = try runMatch([a, b])
        assertStillConflict(res, scopes: ["scope-a", "scope-b"])
    }

    /// N4：成對數只有 2（< 3）→ 拒絕。
    func testN4FewerThanThreeCountedPairsStaysConflict() throws {
        let a = fixture("scope-a", rows3p([10, 10]))
        let b = fixture("scope-b", rows3p([10, 10], offset: 2))
        let res = try runMatch([a, b])
        assertStillConflict(res, scopes: ["scope-a", "scope-b"])
    }

    /// N5a：差 1.5（> 1.0）→ 拒絕。與 N5b（差 1.0 接受）成對，卡住上界。
    func testN5aPairedDiffOnePointFiveStaysConflict() throws {
        let a = fixture("scope-a", rows3p([10, 10, 10]))
        let b = fixture("scope-b", rows3p([11.5, 11.5, 11.5], offset: 2))
        let res = try runMatch([a, b])
        assertStillConflict(res, scopes: ["scope-a", "scope-b"])
    }

    /// N6（重點）：低用量區。兩個 scope 實際上是兩個不同帳號（週 resetAt 差 200 秒，超過 120 秒容差），
    /// 但兩者都落在 acct-n 快取的容差內，因此進入衝突候選。成對值全在 2～4%、差距都 < 1，
    /// 若合併只看成對數值，這組會被錯誤合併。此題證明「兩個週 resetAt 都吻合」那一關沒有被成對比對取代：必須仍衝突。
    func testN6LowUsageDifferentResetsStaysConflictEvenWhenValuesAgree() throws {
        let a = fixture(
            "scope-a",
            rows3p([2.0, 3.0, 4.0]),
            gemini: resetGemini.addingTimeInterval(-100)
        )
        let b = fixture(
            "scope-b",
            rows3p([2.5, 2.9, 3.8], offset: 2),
            gemini: resetGemini.addingTimeInterval(100)
        )
        let res = try runMatch([a, b], accounts: [accountName, otherAccountName])
        assertStillConflict(res, scopes: ["scope-a", "scope-b"])
    }

    /// N7：三個 scope 中 A-C 一對差 1.5 → 兩兩不全通過 → 整組維持衝突（A-B 0.5、B-C 1.0 雖然各自通過）。
    func testN7OnePairFailingKeepsWholeThreeScopeGroupConflicting() throws {
        let a = fixture("scope-a", rows3p([10, 10, 10]))
        let b = fixture("scope-b", rows3p([10.5, 10.5, 10.5], offset: 2))
        let c = fixture("scope-c", rows3p([11.5, 11.5, 11.5], offset: 4))
        let res = try runMatch([a, b, c])
        assertStillConflict(res, scopes: ["scope-a", "scope-b", "scope-c"])
    }

    /// N8（重點）：同一衝突 scope 被「只吻合 1 個衝突 scope 的其他衝突帳號」認領時，也必須計入 claimCount，不得合併。
    /// scope-a（-50s）與 scope-b（+50s）彼此都在 120s 容差內，且都吻合 acct-n（0s）；
    /// acct-q（+140s）與 scope-a 差 190s（> 120s）不吻合，但與 scope-b 差 90s（≤ 120s）吻合。
    /// 第一輪一對一將 acct-n、acct-q 與 scope-a、scope-b 全數標為衝突。
    /// 若只從 members.count >= 2 的帳號累計 claimCount，acct-q 會被漏掉，導致 scope-b 被誤併掉（較新者留下、較舊者消失）。
    func testN8SingleMatchConflictAccountBlocksDuplicateScopeCollapse() throws {
        let caches: [String: AgySwapUsageCacheEntry] = [
            accountName: makeCacheEntry(
                account: accountName,
                readAt: now,
                geminiWeeklyReset: resetGemini,
                claudeWeeklyReset: resetClaude
            ),
            otherAccountName: makeCacheEntry(
                account: otherAccountName,
                readAt: now,
                geminiWeeklyReset: resetGemini.addingTimeInterval(140),
                claudeWeeklyReset: resetClaude
            ),
        ]
        let accounts = [makeAccount(accountName), makeAccount(otherAccountName)]

        // 子情境 A：scope-a 較新。修之前 scope-b 會被誤刪，重跑後錯配成 acct-n -> scope-a、零衝突。
        let aNewer = fixture(
            "scope-a",
            rows3p([10, 10, 10], offset: 2),
            gemini: resetGemini.addingTimeInterval(-50)
        )
        let bOlder = fixture(
            "scope-b",
            rows3p([10, 10, 10], offset: 0),
            gemini: resetGemini.addingTimeInterval(50)
        )
        let scopesA = try XCTUnwrap(SyrtisQuotaReader.parseHistoryData(try historyData([aNewer, bOlder])))
        let resA = SyrtisQuotaReader.matchScopes(
            scopes: scopesA,
            accounts: accounts,
            activeAccountName: nil,
            activeLiveBuckets: nil,
            cachedEntries: caches,
            savedMatches: [:],
            now: now
        )
        XCTAssertTrue(resA.matchedByAccount.isEmpty)
        XCTAssertEqual(resA.conflictAccounts, [accountName, otherAccountName])
        XCTAssertEqual(resA.conflictScopes, ["scope-a", "scope-b"])

        // 子情境 B：scope-b 較新。修之前 scope-a 會被誤刪，conflictScopes 會縮水成只剩 ["scope-b"]。
        let aOlder = fixture(
            "scope-a",
            rows3p([10, 10, 10], offset: 0),
            gemini: resetGemini.addingTimeInterval(-50)
        )
        let bNewer = fixture(
            "scope-b",
            rows3p([10, 10, 10], offset: 2),
            gemini: resetGemini.addingTimeInterval(50)
        )
        let scopesB = try XCTUnwrap(SyrtisQuotaReader.parseHistoryData(try historyData([aOlder, bNewer])))
        let resB = SyrtisQuotaReader.matchScopes(
            scopes: scopesB,
            accounts: accounts,
            activeAccountName: nil,
            activeLiveBuckets: nil,
            cachedEntries: caches,
            savedMatches: [:],
            now: now
        )
        XCTAssertTrue(resB.matchedByAccount.isEmpty)
        XCTAssertEqual(resB.conflictAccounts, [accountName, otherAccountName])
        XCTAssertEqual(resB.conflictScopes, ["scope-a", "scope-b"])
    }

    // MARK: - 限量

    /// L1：近期樣本每視窗 ≤ 2100 筆、只留最新樣本往回 7 天內。
    /// 驗證兩項上限：
    /// 1) 灌 2300 筆（每 2 分鐘一筆，最舊約 3.19 天 < 7 天）加上 3 筆 8 天前的過舊樣本 → 應剩最新的 2100 筆；
    /// 2) 灌 10 筆每天一筆（0～9 天前）→ 應截去超過 7 天的，剩 8 筆（0～7 天前）。
    func testL1RecentSamplesCappedAtLimitAndWithinSevenDays() throws {
        var cappedRows: [(key: String, used: Double, at: Date)] = []
        for step in 0..<2300 {
            cappedRows.append((key: c3p, used: 10, at: now.addingTimeInterval(-Double(step) * 120)))
        }
        for k in 0..<3 {
            cappedRows.append((key: c3p, used: 10, at: now.addingTimeInterval(-8 * 86400 - Double(k) * 60)))
        }
        let capData = try historyData([fixture("scope-l1-cap", cappedRows)], includeAnchors: false)
        let capScopes = try XCTUnwrap(SyrtisQuotaReader.parseHistoryData(capData))
        let capSnapshot = try XCTUnwrap(capScopes.first)
        let keptCapped = try XCTUnwrap(capSnapshot.recentSamples[c3p])
        XCTAssertEqual(keptCapped.count, 2100)
        XCTAssertEqual(keptCapped.last?.sampledAt, now)
        XCTAssertEqual(keptCapped.first?.sampledAt, now.addingTimeInterval(-2099 * 120))
        XCTAssertTrue(keptCapped.allSatisfy { $0.sampledAt >= now.addingTimeInterval(-SyrtisQuotaConfig.recentSampleWindowSeconds) })
        XCTAssertEqual(keptCapped.map(\.sampledAt), keptCapped.map(\.sampledAt).sorted())

        let dailyRows: [(key: String, used: Double, at: Date)] = (0..<10).map { day in
            (key: c3p, used: 10, at: now.addingTimeInterval(-Double(day) * 86400))
        }
        let windowData = try historyData([fixture("scope-l1-window", dailyRows)], includeAnchors: false)
        let windowScopes = try XCTUnwrap(SyrtisQuotaReader.parseHistoryData(windowData))
        let windowSnapshot = try XCTUnwrap(windowScopes.first)
        let keptWindow = try XCTUnwrap(windowSnapshot.recentSamples[c3p])
        XCTAssertEqual(keptWindow.count, 8)
        XCTAssertEqual(keptWindow.last?.sampledAt, now)
        XCTAssertEqual(keptWindow.first?.sampledAt, now.addingTimeInterval(-7 * 86400))
        XCTAssertEqual(keptWindow.map(\.sampledAt), keptWindow.map(\.sampledAt).sorted())
    }

    /// L1 補充：限量常數集中定義，修剪函式直接遵守它們（數字本身另外釘住）。
    func testL1ConstantsPinnedAndRetainRulesApplyDirectly() {
        XCTAssertEqual(SyrtisQuotaConfig.recentSampleLimitPerWindow, 2100)
        XCTAssertEqual(SyrtisQuotaConfig.recentSampleWindowSeconds, 7 * 86400)

        // 每小時一筆、共 24 筆：都在 7 天內且未超過上限 → 全留
        let hourly24 = (0..<24).map {
            SyrtisWindowSample(windowKey: c3p, usedPercent: 10, resetAt: resetClaude, sampledAt: now.addingTimeInterval(-Double($0) * 3600))
        }
        XCTAssertEqual(SyrtisQuotaReader.retainRecentSamples(hourly24).count, 24)

        // 每 12 小時一筆、共 20 筆（最舊 228 小時 = 9.5 天前）：7 天（168 小時）內只有 0、12、…、168 小時前共 15 筆
        let twelveHourly = (0..<20).map {
            SyrtisWindowSample(windowKey: c3p, usedPercent: 10, resetAt: resetClaude, sampledAt: now.addingTimeInterval(-Double($0) * 12 * 3600))
        }
        XCTAssertEqual(SyrtisQuotaReader.retainRecentSamples(twelveHourly).count, 15)

        // 每分鐘一筆、共 2200 筆（最舊約 1.53 天 < 7 天）：超過 2100 筆上限 → 截為最新 2100 筆
        let minutely2200 = (0..<2200).map {
            SyrtisWindowSample(windowKey: c3p, usedPercent: 10, resetAt: resetClaude, sampledAt: now.addingTimeInterval(-Double($0) * 60))
        }
        let retainedMinutely = SyrtisQuotaReader.retainRecentSamples(minutely2200)
        XCTAssertEqual(retainedMinutely.count, 2100)
        XCTAssertEqual(retainedMinutely.first?.sampledAt, now.addingTimeInterval(-2099 * 60))
        XCTAssertEqual(retainedMinutely.last?.sampledAt, now)

        XCTAssertTrue(SyrtisQuotaReader.retainRecentSamples([]).isEmpty)
    }
}
