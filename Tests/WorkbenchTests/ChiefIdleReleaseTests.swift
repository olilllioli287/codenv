import XCTest
@testable import Workbench

/// 閒置回收（releaseBackgroundIdle）規則測試：
/// - 其他 Session 的總指揮（SessionLayout.chief）預設 45 分鐘回收（44 分不收、46 分收）；
/// - 區長（ConvGroup.areaLeadID）與一般成員照 15 分鐘回收（14 分不收、16 分收）；
/// - 目前 Session 的總指揮（即使未擺版面）與獨立視窗（detached）永不因閒置回收；
/// - touch 重置閒置計時；
/// - 跨聊天室 2 小時保留規則（B1）此版維持保留。
final class ChiefIdleReleaseTests: XCTestCase {
    private let chiefThreshold: TimeInterval = TimeInterval(AppDefaults.chiefIdleMinutes * 60)
    private let regularThreshold: TimeInterval = 15 * 60

    func testBackgroundChiefReleasesAt45MinutesNot44() {
        let currentSession = SessionLayout(name: "目前區", windows: [], groups: [UUID()], chief: UUID())
        let bgChief = UUID()
        let bgSession = SessionLayout(
            name: "背景區",
            windows: [WindowLayout(name: "總指揮分頁", root: .leaf(bgChief))],
            groups: [UUID()],
            chief: bgChief
        )
        let sessions = [currentSession, bgSession]
        let candidates = Workspace.backgroundIdleCandidates(
            sessions: sessions,
            currentSessionID: currentSession.id,
            woken: [],
            commanderMode: true
        )
        XCTAssertTrue(candidates.contains(bgChief), "其他 Session 的總指揮應納入閒置候選")
        XCTAssertEqual(
            Workspace.idleReleaseThreshold(
                for: bgChief,
                sessions: sessions,
                chiefThreshold: chiefThreshold,
                regularThreshold: regularThreshold
            ),
            45 * 60
        )

        var idleSince: [UUID: Date] = [:]
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)

        let first = Workspace.evaluateBackgroundIdle(
            candidates: candidates,
            activePaneIDs: [bgChief],
            releasable: { _ in true },
            idleSince: &idleSince,
            now: t0,
            thresholdFor: {
                Workspace.idleReleaseThreshold(for: $0, sessions: sessions, chiefThreshold: self.chiefThreshold, regularThreshold: self.regularThreshold)
            }
        )
        XCTAssertTrue(first.isEmpty)

        let at44Min = Workspace.evaluateBackgroundIdle(
            candidates: candidates,
            activePaneIDs: [bgChief],
            releasable: { _ in true },
            idleSince: &idleSince,
            now: t0.addingTimeInterval(44 * 60),
            thresholdFor: {
                Workspace.idleReleaseThreshold(for: $0, sessions: sessions, chiefThreshold: self.chiefThreshold, regularThreshold: self.regularThreshold)
            }
        )
        XCTAssertTrue(at44Min.isEmpty, "其他 Session 總指揮待命 44 分鐘不應回收")

        let at46Min = Workspace.evaluateBackgroundIdle(
            candidates: candidates,
            activePaneIDs: [bgChief],
            releasable: { _ in true },
            idleSince: &idleSince,
            now: t0.addingTimeInterval(46 * 60),
            thresholdFor: {
                Workspace.idleReleaseThreshold(for: $0, sessions: sessions, chiefThreshold: self.chiefThreshold, regularThreshold: self.regularThreshold)
            }
        )
        XCTAssertEqual(at46Min, [bgChief], "其他 Session 總指揮待命 46 分鐘應回收")
    }

    func testAreaLeadAndRegularMemberReleaseAt15MinutesNot14() {
        let currentSession = SessionLayout(name: "目前區", windows: [], groups: [UUID()], chief: UUID())
        let bgChief = UUID()
        let areaLead = UUID()
        let member = UUID()
        let areaGroup = ConvGroup(name: "子區A", areaLeadID: areaLead)
        XCTAssertEqual(areaGroup.areaLeadID, areaLead, "區長應記在真實的 ConvGroup.areaLeadID 上")

        let bgSession = SessionLayout(
            name: "背景區",
            windows: [WindowLayout(name: "成員視窗", root: .split(vertical: false, ratio: 0.5, a: .leaf(areaLead), b: .leaf(member)))],
            groups: [areaGroup.id],
            chief: bgChief
        )
        let sessions = [currentSession, bgSession]
        let chiefs = Workspace.chiefIDs(in: sessions)
        XCTAssertEqual(chiefs, [currentSession.chief!, bgChief])
        XCTAssertFalse(chiefs.contains(areaLead), "區長（ConvGroup.areaLeadID）不應被當成 SessionLayout.chief")

        let candidates = Workspace.backgroundIdleCandidates(
            sessions: sessions,
            currentSessionID: currentSession.id,
            woken: [],
            commanderMode: true
        )
        XCTAssertEqual(candidates, [areaLead, member])

        var idleSince: [UUID: Date] = [:]
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        _ = Workspace.evaluateBackgroundIdle(
            candidates: candidates,
            activePaneIDs: candidates,
            releasable: { _ in true },
            idleSince: &idleSince,
            now: t0,
            thresholdFor: {
                Workspace.idleReleaseThreshold(for: $0, sessions: sessions, chiefThreshold: self.chiefThreshold, regularThreshold: self.regularThreshold)
            }
        )

        let at14Min = Workspace.evaluateBackgroundIdle(
            candidates: candidates,
            activePaneIDs: candidates,
            releasable: { _ in true },
            idleSince: &idleSince,
            now: t0.addingTimeInterval(14 * 60),
            thresholdFor: {
                Workspace.idleReleaseThreshold(for: $0, sessions: sessions, chiefThreshold: self.chiefThreshold, regularThreshold: self.regularThreshold)
            }
        )
        XCTAssertTrue(at14Min.isEmpty, "區長與一般成員待命 14 分鐘不應回收")

        let at16Min = Workspace.evaluateBackgroundIdle(
            candidates: candidates,
            activePaneIDs: candidates,
            releasable: { _ in true },
            idleSince: &idleSince,
            now: t0.addingTimeInterval(16 * 60),
            thresholdFor: {
                Workspace.idleReleaseThreshold(for: $0, sessions: sessions, chiefThreshold: self.chiefThreshold, regularThreshold: self.regularThreshold)
            }
        )
        XCTAssertEqual(Set(at16Min), [areaLead, member], "區長與一般成員待命 16 分鐘皆應回收")
    }

    func testCurrentSessionChiefUnplacedNeverReleasedAt60Minutes() {
        let curChief = UUID()
        let curSession = SessionLayout(name: "目前區", windows: [], groups: [UUID()], chief: curChief)
        let sessions = [curSession]
        let candidates = Workspace.backgroundIdleCandidates(
            sessions: sessions,
            currentSessionID: curSession.id,
            woken: [curChief],
            commanderMode: true
        )
        XCTAssertFalse(candidates.contains(curChief), "目前 Session 總指揮即使未擺在版面上，也不能成為閒置回收候選")

        var idleSince: [UUID: Date] = [:]
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        _ = Workspace.evaluateBackgroundIdle(
            candidates: candidates,
            activePaneIDs: [curChief],
            releasable: { _ in true },
            idleSince: &idleSince,
            now: t0,
            thresholdFor: { _ in self.chiefThreshold }
        )
        let at60Min = Workspace.evaluateBackgroundIdle(
            candidates: candidates,
            activePaneIDs: [curChief],
            releasable: { _ in true },
            idleSince: &idleSince,
            now: t0.addingTimeInterval(60 * 60),
            thresholdFor: { _ in self.chiefThreshold }
        )
        XCTAssertTrue(at60Min.isEmpty, "目前 Session 總指揮未擺版面且待命 60 分鐘仍不可回收")
    }

    func testDetachedWindowChiefAndMemberNeverReleasedAt60Minutes() {
        let curSession = SessionLayout(name: "目前區", windows: [], groups: [UUID()], chief: UUID())
        let detachedChief = UUID()
        let detachedMember = UUID()
        let bgSession = SessionLayout(
            name: "背景區",
            windows: [
                WindowLayout(
                    name: "獨立視窗",
                    root: .split(vertical: false, ratio: 0.5, a: .leaf(detachedChief), b: .leaf(detachedMember)),
                    detached: true
                )
            ],
            groups: [UUID()],
            chief: detachedChief
        )
        let candidates = Workspace.backgroundIdleCandidates(
            sessions: [curSession, bgSession],
            currentSessionID: curSession.id,
            woken: [detachedChief, detachedMember],
            commanderMode: true
        )
        XCTAssertTrue(candidates.isEmpty, "獨立視窗上的對話（含總指揮與一般成員）永不進入閒置回收候選")
    }

    func testTouchResetsIdleTimerForChiefAndMember() {
        let curSession = SessionLayout(name: "目前區", windows: [], groups: [UUID()], chief: UUID())
        let bgChief = UUID()
        let member = UUID()
        let bgSession = SessionLayout(
            name: "背景區",
            windows: [WindowLayout(name: "視窗", root: .split(vertical: false, ratio: 0.5, a: .leaf(bgChief), b: .leaf(member)))],
            groups: [UUID()],
            chief: bgChief
        )
        let sessions = [curSession, bgSession]
        let candidates: Set<UUID> = [bgChief, member]
        let thresholdFor: (UUID) -> TimeInterval = {
            Workspace.idleReleaseThreshold(for: $0, sessions: sessions, chiefThreshold: self.chiefThreshold, regularThreshold: self.regularThreshold)
        }

        var idleSince: [UUID: Date] = [:]
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)

        _ = Workspace.evaluateBackgroundIdle(
            candidates: candidates,
            activePaneIDs: candidates,
            releasable: { _ in true },
            idleSince: &idleSince,
            now: t0,
            thresholdFor: thresholdFor
        )

        let touchMemberAt = t0.addingTimeInterval(14 * 60)
        Workspace.resetIdleTimer(in: &idleSince, for: member, now: touchMemberAt)

        // 成員 touch 後 10 分鐘（距 t0 已 24 分）：尚未滿重置後 15 分，不收
        let afterMember10Min = Workspace.evaluateBackgroundIdle(
            candidates: candidates,
            activePaneIDs: candidates,
            releasable: { _ in true },
            idleSince: &idleSince,
            now: touchMemberAt.addingTimeInterval(10 * 60),
            thresholdFor: thresholdFor
        )
        XCTAssertTrue(afterMember10Min.isEmpty)

        // 總指揮於 44 分時被 touch 重置；此時成員距 touch 已過 40 分會先收
        let touchChiefAt = t0.addingTimeInterval(44 * 60)
        Workspace.resetIdleTimer(in: &idleSince, for: bgChief, now: touchChiefAt)
        let afterChiefTouch20Min = Workspace.evaluateBackgroundIdle(
            candidates: candidates,
            activePaneIDs: candidates,
            releasable: { _ in true },
            idleSince: &idleSince,
            now: touchChiefAt.addingTimeInterval(20 * 60),
            thresholdFor: thresholdFor
        )
        XCTAssertEqual(afterChiefTouch20Min, [member], "總指揮 touch 後應重新起算 45 分鐘，20 分時不應被收")

        let afterChiefTouch46Min = Workspace.evaluateBackgroundIdle(
            candidates: [bgChief],
            activePaneIDs: [bgChief],
            releasable: { _ in true },
            idleSince: &idleSince,
            now: touchChiefAt.addingTimeInterval(46 * 60),
            thresholdFor: thresholdFor
        )
        XCTAssertEqual(afterChiefTouch46Min, [bgChief], "總指揮從 touch 起算滿 46 分鐘應回收")
    }

    func testChiefIdleMinutesPrefValidationFallsBackTo45() {
        XCTAssertEqual(Prefs.defaultChiefIdleMinutes, 45)
        XCTAssertEqual(Prefs.normalizedChiefIdleMinutes(from: nil), 45)
        XCTAssertEqual(Prefs.normalizedChiefIdleMinutes(from: 0), 45)
        XCTAssertEqual(Prefs.normalizedChiefIdleMinutes(from: -10), 45)
        XCTAssertEqual(Prefs.normalizedChiefIdleMinutes(from: ""), 45)
        XCTAssertEqual(Prefs.normalizedChiefIdleMinutes(from: "abc"), 45)
        XCTAssertEqual(Prefs.normalizedChiefIdleMinutes(from: "-5"), 45)
        XCTAssertEqual(Prefs.normalizedChiefIdleMinutes(from: true), 45)
        XCTAssertEqual(Prefs.normalizedChiefIdleMinutes(from: false), 45)
        XCTAssertEqual(Prefs.normalizedChiefIdleMinutes(from: NSNumber(value: true)), 45)
        XCTAssertEqual(Prefs.normalizedChiefIdleMinutes(from: 12.5), 45)

        XCTAssertEqual(Prefs.normalizedChiefIdleMinutes(from: 30), 30)
        XCTAssertEqual(Prefs.normalizedChiefIdleMinutes(from: "60"), 60)
        XCTAssertEqual(Prefs.normalizedChiefIdleMinutes(from: NSNumber(value: 90)), 90)

        let suite = temporaryTestSuiteName("chiefIdle")
        guard let defaults = UserDefaults(suiteName: suite) else {
            return XCTFail("無法建立隔離 UserDefaults suite")
        }
        defer { removeTestSuiteFile(suite) }

        defaults.set("not-a-number", forKey: Prefs.chiefIdleMinutesKey)
        XCTAssertEqual(Prefs.initialChiefIdleMinutes(defaults: defaults), 45)

        defaults.set(-3, forKey: Prefs.chiefIdleMinutesKey)
        XCTAssertEqual(Prefs.initialChiefIdleMinutes(defaults: defaults), 45)

        defaults.set(true, forKey: Prefs.chiefIdleMinutesKey)
        XCTAssertEqual(Prefs.initialChiefIdleMinutes(defaults: defaults), 45)

        defaults.set(75, forKey: Prefs.chiefIdleMinutesKey)
        XCTAssertEqual(Prefs.initialChiefIdleMinutes(defaults: defaults), 75)
    }

    func testCrossSessionKeepRuleRemainsActive() {
        let a = UUID(), b = UUID()
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let kept = Workspace.excludingRecentCrossSession(
            [a, b],
            lastAt: [a: now.addingTimeInterval(-30 * 60)],
            now: now,
            keep: 2 * 60 * 60
        )
        XCTAssertEqual(kept, [b], "跨聊天室 2 小時保留規則（B1）此版應維持保留")
    }
}
