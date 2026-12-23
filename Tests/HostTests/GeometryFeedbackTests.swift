import CoreGraphics
import XCTest
import VistileCore
@testable import Vistile

final class GeometryFeedbackTests: XCTestCase {
    private let first = WindowIdentity(processID: 10, processStartIdentity: 1, windowID: 100)
    private let second = WindowIdentity(processID: 20, processStartIdentity: 2, windowID: 200)
    private let origin = CGRect(x: 0, y: 0, width: 200, height: 100)
    private let target = CGRect(x: 300, y: 200, width: 600, height: 400)
    private let unrelated = CGRect(x: 900, y: 900, width: 100, height: 100)

    func testInFlightIntermediateFramesStayProgrammaticPerWindow() {
        var feedback = GeometryFeedback(attributionWindow: 0.6)
        let secondOrigin = CGRect(x: -600, y: -400, width: 100, height: 80)
        let secondTarget = CGRect(x: -300, y: -200, width: 120, height: 90)
        feedback.begin(first, from: origin, to: target, at: 10)
        feedback.begin(second, from: secondOrigin, to: secondTarget, at: 10)

        let intermediate = CGRect(x: 150, y: 100, width: 400, height: 250)
        XCTAssertEqual(feedback.attribution(for: first, observed: intermediate, at: 10.2), .programmatic)
        XCTAssertEqual(feedback.attribution(for: second, observed: intermediate, at: 10.2), .uncertain)
        XCTAssertEqual(feedback.attribution(for: first, observed: unrelated, at: 10.2), .uncertain)
    }

    func testEndRetainsStartTargetAndActualForDelayedFrames() {
        var feedback = GeometryFeedback(attributionWindow: 0.6)
        let actual = CGRect(x: 240, y: 180, width: 500, height: 300)
        feedback.begin(first, from: origin, to: target, at: 10)
        feedback.end(first, actual: actual, at: 10.1)

        let towardActual = CGRect(x: 120, y: 90, width: 350, height: 200)
        let towardTarget = CGRect(x: 270, y: 190, width: 550, height: 350)
        XCTAssertEqual(feedback.attribution(for: first, observed: towardActual, at: 10.2), .programmatic)
        XCTAssertEqual(feedback.attribution(for: first, observed: towardTarget, at: 10.2), .programmatic)
        XCTAssertEqual(feedback.attribution(for: first, observed: actual, at: 10.2), .programmatic)
        XCTAssertEqual(feedback.attribution(for: first, observed: unrelated, at: 10.2), .uncertain)
    }

    func testExpiredFeedbackReturnsToExistingRulesAndCleansUp() {
        var feedback = GeometryFeedback(attributionWindow: 0.6)
        feedback.begin(first, from: origin, to: target, at: 1)
        feedback.end(first, actual: target, at: 2)

        XCTAssertEqual(feedback.attribution(for: first, observed: unrelated, at: 2.59), .uncertain)
        XCTAssertNil(feedback.attribution(for: first, observed: unrelated, at: 2.61))
        XCTAssertTrue(feedback.isEmpty)
        XCTAssertNil(feedback.attribution(for: first, observed: unrelated, at: 3))
    }

    func testNilActualUsesStartAndTargetOnly() {
        var feedback = GeometryFeedback(attributionWindow: 0.6)
        feedback.begin(first, from: origin, to: target, at: 1)
        feedback.end(first, actual: nil, at: 2)

        let intermediate = CGRect(x: 150, y: 100, width: 400, height: 250)
        XCTAssertEqual(feedback.attribution(for: first, observed: intermediate, at: 2.2), .programmatic)
        XCTAssertEqual(feedback.attribution(for: first, observed: unrelated, at: 2.2), .uncertain)
        XCTAssertNil(feedback.attribution(for: first, observed: intermediate, at: 2.61))
        XCTAssertTrue(feedback.isEmpty)
    }

    func testFreshMousePressEndsDelayedFeedbackButNeverCancelsActiveWrite() {
        var feedback = GeometryFeedback()
        feedback.begin(first, from: origin, to: target, at: 1)
        feedback.userPressed(first)
        XCTAssertEqual(feedback.attribution(for: first, observed: target, at: 1.1), .programmatic)
        feedback.end(first, actual: target, at: 1.2)
        feedback.userPressed(first)
        XCTAssertNil(feedback.attribution(for: first, observed: origin, at: 1.3))
    }

    func testOrphanRepeatedEndAndPruneStayBounded() {
        var feedback = GeometryFeedback(attributionWindow: 0.6)
        feedback.end(first, actual: target, at: 1)
        XCTAssertTrue(feedback.isEmpty)

        feedback.begin(first, from: origin, to: target, at: 2)
        feedback.end(first, actual: target, at: 2.1)
        feedback.end(first, actual: origin, at: 2.5)
        XCTAssertNil(feedback.attribution(for: first, observed: origin, at: 2.71))

        feedback.begin(second, from: origin, to: target, at: 3)
        feedback.begin(first, from: origin, to: target, at: 4)
        feedback.end(first, actual: target, at: 4.1)
        feedback.prune(at: 4.8)
        XCTAssertNil(feedback.attribution(for: first, observed: target, at: 4.8))
        XCTAssertEqual(feedback.attribution(for: second, observed: target, at: 9), .programmatic)
    }
}
