import XCTest

@testable import PublicEarFiCore

final class ListenerAdmissionTests: XCTestCase {
  func testNoCapLetsEveryoneIn() {
    let admission = ListenerAdmission()
    for _ in 0..<10 { XCTAssertNotNil(admission.reserve()) }
    XCTAssertFalse(admission.isFull)
  }

  func testCapRefusesTheFourthAndCountsPendingSlots() {
    let admission = ListenerAdmission(cap: 3)
    let refused = RefusalCounter()
    admission.setRefusalHandler { refused.bump() }
    let first = admission.reserve()
    let second = admission.reserve()
    let third = admission.reserve()
    XCTAssertNotNil(first)
    XCTAssertNotNil(second)
    XCTAssertNotNil(third)
    XCTAssertTrue(admission.isFull)
    XCTAssertNil(admission.reserve())
    XCTAssertEqual(refused.count, 1)
  }

  func testCancelFreesASlotAndRelaxingTheCapAdmits() {
    let admission = ListenerAdmission(cap: 1)
    guard let token = admission.reserve() else { return XCTFail("first reserve") }
    XCTAssertNil(admission.reserve())
    admission.cancel(token)
    guard let again = admission.reserve() else { return XCTFail("slot should be free") }
    admission.confirm(again, sessionID: "abc")
    XCTAssertNil(admission.reserve())
    admission.setCap(nil)
    XCTAssertNotNil(admission.reserve())
    admission.setCap(1)
    XCTAssertTrue(admission.isFull)
    admission.release(sessionID: "abc")
  }

  func testPruneKeepsFreshSessionsAndDropsMissingOldOnes() {
    let admission = ListenerAdmission(cap: 2)
    let start = Date()
    for id in ["old", "new"] {
      guard let token = admission.reserve(now: start) else { return XCTFail("reserve") }
      admission.confirm(token, sessionID: id, now: id == "old" ? start : start.addingTimeInterval(55))
    }
    admission.prune(activeIDs: [], now: start.addingTimeInterval(60), grace: 10)
    XCTAssertEqual(admission.activeCount, 1)
    admission.prune(activeIDs: [], now: start.addingTimeInterval(80), grace: 10)
    XCTAssertEqual(admission.activeCount, 0)
  }

  func testListenerJSONReportsFullOnlyWhenFull() {
    XCTAssertFalse(ListenerPage.json(title: "T", host: "H").contains("full"))
    XCTAssertTrue(ListenerPage.json(title: "T", host: "H", full: true).contains("\"full\":true"))
  }
}

private final class RefusalCounter: @unchecked Sendable {
  private let lock = NSLock()
  private var value = 0
  func bump() {
    lock.lock()
    value += 1
    lock.unlock()
  }
  var count: Int {
    lock.lock()
    defer { lock.unlock() }
    return value
  }
}
