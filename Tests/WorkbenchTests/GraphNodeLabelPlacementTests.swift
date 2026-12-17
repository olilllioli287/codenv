import AppKit
import Foundation
import XCTest
@testable import Workbench

final class GraphNodeLabelPlacementTests: XCTestCase {
    private let canvas = CGRect(x: 0, y: 0, width: 260, height: 320)

    private func selfCircleRect(center c: CGPoint, radius r: CGFloat) -> CGRect {
        CGRect(x: c.x - r, y: c.y - r, width: r * 2, height: r * 2)
    }

    /// 模擬 draw(_:) 放進 placed 的節點圓外框（一般節點半徑為 r + 1）
    private func placedSelfCircle(center c: CGPoint, radius r: CGFloat) -> CGRect {
        let pr = r + 1
        return CGRect(x: c.x - pr, y: c.y - pr, width: pr * 2, height: pr * 2)
    }

    func testCenterNodeStillPrefersBottomAndNormalSpotsAreNotRejected() throws {
        let c = CGPoint(x: 130, y: 160)
        let r: CGFloat = 6
        let size = CGSize(width: 60, height: 14)
        let selfCircle = selfCircleRect(center: c, radius: r)
        let placedSelf = placedSelfCircle(center: c, radius: r)

        // 無遮擋時選「下方」
        let bottom = try XCTUnwrap(
            ChatGraphView.chooseNodeLabelOrigin(center: c, radius: r, size: size, bounds: canvas, placed: [placedSelf], hot: false)
        )
        XCTAssertEqual(bottom.x, 100, accuracy: 0.001)
        XCTAssertEqual(bottom.y, 168, accuracy: 0.001)
        XCTAssertFalse(CGRect(origin: bottom, size: size).intersects(selfCircle))

        // 依序遮住下、上、右時，未夾回的正常候選（上、右、左）皆不被誤拒
        let bottomBlocker = CGRect(x: 100, y: 170, width: 60, height: 12)
        let top = try XCTUnwrap(
            ChatGraphView.chooseNodeLabelOrigin(center: c, radius: r, size: size, bounds: canvas, placed: [placedSelf, bottomBlocker], hot: false)
        )
        XCTAssertEqual(top.x, 100, accuracy: 0.001)
        XCTAssertEqual(top.y, 138, accuracy: 0.001)

        let topBlocker = CGRect(x: 100, y: 138, width: 60, height: 12)
        let right = try XCTUnwrap(
            ChatGraphView.chooseNodeLabelOrigin(center: c, radius: r, size: size, bounds: canvas, placed: [placedSelf, bottomBlocker, topBlocker], hot: false)
        )
        XCTAssertEqual(right.x, 139, accuracy: 0.001)
        XCTAssertEqual(right.y, 153, accuracy: 0.001)

        let rightBlocker = CGRect(x: 145, y: 154, width: 50, height: 12)
        let left = try XCTUnwrap(
            ChatGraphView.chooseNodeLabelOrigin(center: c, radius: r, size: size, bounds: canvas, placed: [placedSelf, bottomBlocker, topBlocker, rightBlocker], hot: false)
        )
        XCTAssertEqual(left.x, 61, accuracy: 0.001)
        XCTAssertEqual(left.y, 153, accuracy: 0.001)
    }

    func testRightEdgeNodeDoesNotOverlapSelfCircle() throws {
        let r: CGFloat = 6
        let size = CGSize(width: 60, height: 14)

        // (a) 貼右緣且上下都被佔用：右側候選夾回後會壓到自己圓點，應跳過並改選左側
        let c = CGPoint(x: 248, y: 160)
        let selfCircle = selfCircleRect(center: c, radius: r)
        let placedSelf = placedSelfCircle(center: c, radius: r)
        let bottomBlocker = CGRect(x: 196, y: 170, width: 60, height: 12)
        let topBlocker = CGRect(x: 196, y: 138, width: 60, height: 12)

        let origin = try XCTUnwrap(
            ChatGraphView.chooseNodeLabelOrigin(
                center: c,
                radius: r,
                size: size,
                bounds: canvas,
                placed: [placedSelf, bottomBlocker, topBlocker],
                hot: false
            )
        )
        let frame = CGRect(origin: origin, size: size)
        XCTAssertFalse(frame.intersects(selfCircle), "貼右緣節點夾回後的標籤不得與自己圓點重疊")
        XCTAssertLessThan(frame.maxX, c.x - r, "右側夾回壓到自己圓點時應改選左側")
        XCTAssertEqual(origin.x, 179, accuracy: 0.001)
        XCTAssertEqual(origin.y, 153, accuracy: 0.001)
        XCTAssertTrue(canvas.contains(frame))

        // (b) 貼右下角：下方候選夾回後會壓到自己圓點，應改選上方
        let cornerC = CGPoint(x: 248, y: 310)
        let cornerCircle = selfCircleRect(center: cornerC, radius: r)
        let cornerPlacedSelf = placedSelfCircle(center: cornerC, radius: r)
        let cornerOrigin = try XCTUnwrap(
            ChatGraphView.chooseNodeLabelOrigin(
                center: cornerC,
                radius: r,
                size: size,
                bounds: canvas,
                placed: [cornerPlacedSelf],
                hot: false
            )
        )
        let cornerFrame = CGRect(origin: cornerOrigin, size: size)
        XCTAssertFalse(cornerFrame.intersects(cornerCircle), "貼右下角節點的標籤不得與自己圓點重疊")
        XCTAssertLessThan(cornerFrame.maxY, cornerC.y - r, "下方夾回壓到自己圓點時應改選上方")
        XCTAssertEqual(cornerOrigin.x, 196, accuracy: 0.001)
        XCTAssertEqual(cornerOrigin.y, 288, accuracy: 0.001)
        XCTAssertTrue(canvas.contains(cornerFrame))
    }

    func testLeftEdgeNodeDoesNotOverlapSelfCircle() throws {
        let r: CGFloat = 6
        let size = CGSize(width: 60, height: 14)

        // (a) 貼左緣且下、上、右都被佔用：左側候選夾回後會壓到自己圓點，非 hot 節點必須拒絕並回傳 nil
        let c = CGPoint(x: 12, y: 160)
        let selfCircle = selfCircleRect(center: c, radius: r)
        let placedSelf = placedSelfCircle(center: c, radius: r)
        let bottomBlocker = CGRect(x: 4, y: 170, width: 60, height: 12)
        let topBlocker = CGRect(x: 4, y: 138, width: 60, height: 12)
        // rightBlocker 放在 x=[70, 90]，只擋住右側候選（x=[21, 81]），不擋住夾回後的左側候選（x=[4, 64]）
        let rightBlocker = CGRect(x: 70, y: 154, width: 20, height: 12)

        let rejected = ChatGraphView.chooseNodeLabelOrigin(
            center: c,
            radius: r,
            size: size,
            bounds: canvas,
            placed: [placedSelf, bottomBlocker, topBlocker, rightBlocker],
            hot: false
        )
        XCTAssertNil(rejected, "貼左緣且僅剩會夾回壓圓點的左側候選時，非 hot 節點不應硬選它")

        // 下、上被擋而右側空著時，選右側且不壓圓點
        let rightOrigin = try XCTUnwrap(
            ChatGraphView.chooseNodeLabelOrigin(
                center: c,
                radius: r,
                size: size,
                bounds: canvas,
                placed: [placedSelf, bottomBlocker, topBlocker],
                hot: false
            )
        )
        let rightFrame = CGRect(origin: rightOrigin, size: size)
        XCTAssertFalse(rightFrame.intersects(selfCircle))
        XCTAssertGreaterThan(rightFrame.minX, c.x + r)
        XCTAssertTrue(canvas.contains(rightFrame))

        // (b) 貼左下角：下方候選夾回後壓圓點，應改選上方
        let cornerC = CGPoint(x: 12, y: 310)
        let cornerCircle = selfCircleRect(center: cornerC, radius: r)
        let cornerPlacedSelf = placedSelfCircle(center: cornerC, radius: r)
        let cornerOrigin = try XCTUnwrap(
            ChatGraphView.chooseNodeLabelOrigin(
                center: cornerC,
                radius: r,
                size: size,
                bounds: canvas,
                placed: [cornerPlacedSelf],
                hot: false
            )
        )
        let cornerFrame = CGRect(origin: cornerOrigin, size: size)
        XCTAssertFalse(cornerFrame.intersects(cornerCircle), "貼左下角節點的標籤不得與自己圓點重疊")
        XCTAssertLessThan(cornerFrame.maxY, cornerC.y - r)
        XCTAssertEqual(cornerOrigin.x, 4, accuracy: 0.001)
        XCTAssertEqual(cornerOrigin.y, 288, accuracy: 0.001)
        XCTAssertTrue(canvas.contains(cornerFrame))
    }

    func testTopAndBottomEdgesAvoidSelfCircleOverlap() throws {
        let r: CGFloat = 6
        let size = CGSize(width: 60, height: 14)

        // 貼下緣：下方候選夾回後壓圓點，改選上方
        let bottomC = CGPoint(x: 130, y: 310)
        let bottomOrigin = try XCTUnwrap(
            ChatGraphView.chooseNodeLabelOrigin(
                center: bottomC,
                radius: r,
                size: size,
                bounds: canvas,
                placed: [placedSelfCircle(center: bottomC, radius: r)],
                hot: false
            )
        )
        XCTAssertEqual(bottomOrigin.x, 100, accuracy: 0.001)
        XCTAssertEqual(bottomOrigin.y, 288, accuracy: 0.001)
        XCTAssertFalse(CGRect(origin: bottomOrigin, size: size).intersects(selfCircleRect(center: bottomC, radius: r)))

        // 貼上緣且下方被擋：上方候選夾回後壓圓點，改選右側
        let topC = CGPoint(x: 130, y: 10)
        let bottomBlocker = CGRect(x: 100, y: 20, width: 60, height: 12)
        let topOrigin = try XCTUnwrap(
            ChatGraphView.chooseNodeLabelOrigin(
                center: topC,
                radius: r,
                size: size,
                bounds: canvas,
                placed: [placedSelfCircle(center: topC, radius: r), bottomBlocker],
                hot: false
            )
        )
        XCTAssertEqual(topOrigin.x, 139, accuracy: 0.001)
        XCTAssertEqual(topOrigin.y, 4, accuracy: 0.001)
        XCTAssertFalse(CGRect(origin: topOrigin, size: size).intersects(selfCircleRect(center: topC, radius: r)))
    }

    func testHotNodeReturnsNonNilWhenConstrainedOnAllFourSides() throws {
        // (a) 四面皆被其他佔用矩形擋住，且貼右下角（下方與右側夾回後會壓圓點）：
        //     非 hot 回傳 nil；hot 仍回傳非 nil，且 fallback 優先選不壓到自己圓點的上方候選
        let c = CGPoint(x: 248, y: 310)
        let r: CGFloat = 6
        let size = CGSize(width: 60, height: 14)
        let selfCircle = selfCircleRect(center: c, radius: r)
        let placed = [placedSelfCircle(center: c, radius: r), canvas]

        XCTAssertNil(
            ChatGraphView.chooseNodeLabelOrigin(center: c, radius: r, size: size, bounds: canvas, placed: placed, hot: false),
            "四面皆受限時非 hot 節點應維持不畫標籤"
        )

        let hotOrigin = try XCTUnwrap(
            ChatGraphView.chooseNodeLabelOrigin(center: c, radius: r, size: size, bounds: canvas, placed: placed, hot: true)
        )
        let hotFrame = CGRect(origin: hotOrigin, size: size)
        XCTAssertFalse(hotFrame.intersects(selfCircle), "hot 節點 fallback 應優先挑不壓到自己圓點的夾回候選")
        XCTAssertEqual(hotOrigin.x, 196, accuracy: 0.001)
        XCTAssertEqual(hotOrigin.y, 288, accuracy: 0.001)

        // (b) 極小畫布使四個夾回候選全壓到自己圓點：
        //     非 hot 回傳 nil；hot 退回原本 fallback（下方夾回位置），仍回傳非 nil
        let tinyCanvas = CGRect(x: 0, y: 0, width: 60, height: 28)
        let tinyC = CGPoint(x: 30, y: 14)
        let tinyR: CGFloat = 8
        let tinySize = CGSize(width: 50, height: 14)
        let tinyPlaced = [placedSelfCircle(center: tinyC, radius: tinyR)]

        XCTAssertNil(
            ChatGraphView.chooseNodeLabelOrigin(center: tinyC, radius: tinyR, size: tinySize, bounds: tinyCanvas, placed: tinyPlaced, hot: false)
        )
        let tinyHotOrigin = try XCTUnwrap(
            ChatGraphView.chooseNodeLabelOrigin(center: tinyC, radius: tinyR, size: tinySize, bounds: tinyCanvas, placed: tinyPlaced, hot: true)
        )
        XCTAssertEqual(tinyHotOrigin.x, 5, accuracy: 0.001)
        XCTAssertEqual(tinyHotOrigin.y, 10, accuracy: 0.001)
    }
}
