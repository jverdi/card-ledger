import XCTest
@testable import CardLedger

final class LiveCardBoundaryTests: XCTestCase {
    private let width = 180, height = 320
    private let card = CGRect(x: 36, y: 84, width: 108, height: 152)
    private let panel = CGRect(x: 36, y: 160, width: 108, height: 76)

    private func rectangle(_ box: CGRect) -> CardRectangle {
        let w = CGFloat(width), h = CGFloat(height)
        return CardRectangle(points: [CGPoint(x: box.minX / w, y: box.minY / h),
                                      CGPoint(x: box.maxX / w, y: box.minY / h),
                                      CGPoint(x: box.maxX / w, y: box.maxY / h),
                                      CGPoint(x: box.minX / w, y: box.maxY / h)],
                             confidence: 0.95, pixelSize: CGSize(width: width, height: height))
    }

    private func frame(card: CGRect?, panel: CGRect? = nil) -> LiveCardEdges {
        var bytes = [UInt8](repeating: 255, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let point = CGPoint(x: x, y: y)
                let color: [UInt8]
                if panel?.contains(point) == true { color = [215, 204, 163] }
                else if card?.contains(point) == true { color = [28, 56, 63] }
                else { color = [119, 64, 32] }
                let index = (y * width + x) * 4
                for channel in 0..<3 { bytes[index + channel] = color[channel] }
            }
        }
        return LiveCardEdges(bytes: bytes, width: width, height: height, rowBytes: width * 4)
    }

    func testCapturesFullBackWhenOnlyPrintedPanelIsReported() throws {
        var boundary = LiveCardBoundary(), gate = CaptureGate()
        let pixels = frame(card: card, panel: panel)
        let outer = rectangle(card), inner = rectangle(panel)
        var captures = 0
        for i in 0..<15 {
            let time = Double(i) / 10
            let proposals = boundary.needsSearch(at: time) ? (i.isMultiple(of: 2) ? [inner] : []) : nil
            let measured = try XCTUnwrap(boundary.observe(pixels, proposals: proposals, at: time))
            XCTAssertLessThan(measured.movement(from: outer), 0.025)
            if gate.observe(measured, at: time, appearance: pixels.appearance(of: measured)) { captures += 1 }
        }
        XCTAssertEqual(captures, 1)
    }

    func testDisappearanceKeepsOutlineBrieflyAndCannotSupplyCaptureCorners() throws {
        var boundary = LiveCardBoundary()
        let pixels = frame(card: card, panel: panel), empty = frame(card: nil)
        let outer = rectangle(card)
        _ = try XCTUnwrap(boundary.observe(pixels, proposals: [outer], at: 0))
        // Even a stale detector proposal on a blank frame has no supporting edges.
        XCTAssertNil(boundary.observe(empty, proposals: [outer], at: 0.1))
        XCTAssertNotNil(boundary.outline)
        XCTAssertNil(boundary.observe(empty, proposals: [], at: 0.5))
        XCTAssertNil(boundary.outline)
        let landscape = CGRect(x: 22, y: 105, width: 140, height: 100)
        let next = try XCTUnwrap(boundary.observe(frame(card: landscape), proposals: [rectangle(landscape)], at: 0.7))
        XCTAssertLessThan(next.movement(from: rectangle(landscape)), 0.025)
    }

    func testClippedCardPreventsPromotionOfInternalPanel() {
        let clipped = CGRect(x: 0, y: 26, width: 170, height: 240)
        let pixels = frame(card: clipped, panel: panel)
        var boundary = LiveCardBoundary()
        for i in 0..<12 {
            XCTAssertNil(boundary.observe(pixels, proposals: [rectangle(panel), rectangle(clipped)], at: Double(i)/10))
        }
    }

    func testSingleLargerDistractorCannotStealAnEstablishedLock() throws {
        var boundary = LiveCardBoundary()
        let inner = rectangle(panel)
        _ = try XCTUnwrap(boundary.observe(frame(card: panel), proposals: [inner], at: 0))
        let sample = frame(card: card, panel: panel)
        let incumbent = try XCTUnwrap(boundary.observe(sample, proposals: [rectangle(card), inner], at: 0.1))
        XCTAssertTrue(boundary.hasChallenger)
        XCTAssertLessThan(incumbent.movement(from: inner), 0.025)
        XCTAssertLessThan(try XCTUnwrap(boundary.outline).movement(from: inner), 0.025)
        let upgraded = try XCTUnwrap(boundary.observe(sample, proposals: [inner, rectangle(card)], at: 0.4))
        XCTAssertFalse(boundary.hasChallenger)
        XCTAssertLessThan(upgraded.movement(from: rectangle(card)), 0.025)
    }
}
