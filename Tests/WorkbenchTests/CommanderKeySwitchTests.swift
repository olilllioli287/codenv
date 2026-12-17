import Foundation
import XCTest
@testable import Workbench

/// ⌃ Tab／⌃ ⇧ Tab 切總指揮：選取順序、頭尾循環、跟滑鼠點左欄一樣的行為
final class CommanderKeySwitchTests: XCTestCase {
    private func makeStore(commanders: Int, withOther: Bool = false) throws -> (Store, [SessionLayout]) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("cmd-key-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        let store = Store(directory: dir)
        store.area = "home"
        var list: [SessionLayout] = (0..<commanders).map { i in
            SessionLayout(name: "總指揮\(i + 1)", windows: [WindowLayout(name: "w")], groups: [], chief: nil)
        }
        if withOther { list.insert(SessionLayout(name: "其他版面", windows: [WindowLayout(name: "o")], groups: nil, chief: nil), at: 1) }
        store.sessions = list
        store.currentSession = list.first?.id
        return (store, list)
    }

    private func name(_ s: Store) -> String { s.currentSessionLayout?.name ?? "nil" }

    func testKeyDirectionMapping() {
        XCTAssertEqual(Store.commanderKeyOffset(shift: false), -1, "⌃ Tab 往上")
        XCTAssertEqual(Store.commanderKeyOffset(shift: true), 1, "⌃ ⇧ Tab 往下")
    }

    func testDownThenWrapAround() throws {
        let (s, _) = try makeStore(commanders: 3)
        XCTAssertEqual(name(s), "總指揮1")
        XCTAssertTrue(s.switchCommander(offset: 1)); XCTAssertEqual(name(s), "總指揮2")
        XCTAssertTrue(s.switchCommander(offset: 1)); XCTAssertEqual(name(s), "總指揮3")
        XCTAssertTrue(s.switchCommander(offset: 1)); XCTAssertEqual(name(s), "總指揮1", "到底再往下回到第一個")
    }

    func testUpThenWrapAround() throws {
        let (s, _) = try makeStore(commanders: 3)
        XCTAssertTrue(s.switchCommander(offset: -1)); XCTAssertEqual(name(s), "總指揮3", "第一個再往上回到最後一個")
        XCTAssertTrue(s.switchCommander(offset: -1)); XCTAssertEqual(name(s), "總指揮2")
    }

    func testOtherLayoutsAreSkippedAndEnteringFromThemGoesToEnds() throws {
        let (s, list) = try makeStore(commanders: 3, withOther: true)
        XCTAssertEqual(s.commanderListSessions.map(\.name), ["總指揮1", "總指揮2", "總指揮3"])
        s.currentSession = list[1].id   // 「其他版面」
        XCTAssertEqual(name(s), "其他版面")
        XCTAssertTrue(s.switchCommander(offset: 1)); XCTAssertEqual(name(s), "總指揮1")
        s.currentSession = list[1].id
        XCTAssertTrue(s.switchCommander(offset: -1)); XCTAssertEqual(name(s), "總指揮3")
        // 從總指揮2往下不會停在「其他版面」
        XCTAssertTrue(s.switchCommander(offset: -1)); XCTAssertEqual(name(s), "總指揮2")
        XCTAssertTrue(s.switchCommander(offset: 1)); XCTAssertEqual(name(s), "總指揮3")
    }

    func testClearsScopeLikeMouseClick() throws {
        let (s, _) = try makeStore(commanders: 2)
        s.scope = UUID()
        XCTAssertTrue(s.switchCommander(offset: 1))
        XCTAssertNil(s.scope)
        XCTAssertEqual(name(s), "總指揮2")
    }

    func testSingleCommanderConsumesKeyWithoutChange() throws {
        let (s, _) = try makeStore(commanders: 1)
        XCTAssertTrue(s.switchCommander(offset: 1)); XCTAssertEqual(name(s), "總指揮1")
        XCTAssertTrue(s.switchCommander(offset: -1)); XCTAssertEqual(name(s), "總指揮1")
    }

    func testNoCommandersOrNotHomeAreaPassKeyThrough() throws {
        let (empty, _) = try makeStore(commanders: 0)
        XCTAssertFalse(empty.switchCommander(offset: 1))
        let (s, _) = try makeStore(commanders: 2)
        let before = s.currentSession
        s.area = "codelab"
        XCTAssertFalse(s.switchCommander(offset: 1), "程式碼學習專區不切總指揮")
        XCTAssertEqual(s.currentSession, before)
    }
}
