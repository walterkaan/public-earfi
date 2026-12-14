import XCTest

@testable import PublicEarFiCore

final class MeterBallisticsTests: XCTestCase {
  func testAttackIsInstantAndReleaseTakesAbout300ms() {
    var meter = MeterBallistics()
    let start = Date(timeIntervalSince1970: 1_700_000_000)
    XCTAssertEqual(meter.step(target: 0.8, now: start), 0.8)
    // A 100 ms gap: the level falls, but stays well above zero.
    let afterGap = meter.step(target: 0, now: start.addingTimeInterval(0.1))
    XCTAssertGreaterThan(afterGap, 0.5)
    // After about 300 ms it has fallen to roughly 1/e of where it was.
    let later = meter.step(target: 0, now: start.addingTimeInterval(0.4))
    XCTAssertLessThan(later, afterGap)
    XCTAssertGreaterThan(later, 0.15)
  }

  func testBadReadingsCountAsSilenceAndStayInRange() {
    XCTAssertEqual(MeterBallistics.fraction(decibels: .nan), 0)
    XCTAssertEqual(MeterBallistics.fraction(decibels: -.infinity), 0)
    XCTAssertEqual(MeterBallistics.fraction(decibels: -140), 0)
    XCTAssertEqual(MeterBallistics.fraction(decibels: 12), 1)
    var meter = MeterBallistics()
    let now = Date()
    XCTAssertEqual(meter.step(target: .nan, now: now), 0)
    XCTAssertEqual(meter.step(target: 5, now: now), 1)
  }
}
