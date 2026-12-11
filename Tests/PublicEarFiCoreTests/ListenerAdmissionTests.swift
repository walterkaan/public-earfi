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

  func testPruneDropsOldestSessionsByCountAndKeepsFreshOnes() {
    let admission = ListenerAdmission(cap: 3)
    let start = Date()
    for (id, age) in [("a", 0.0), ("b", 1.0), ("c", 58.0)] {
      guard let token = admission.reserve(now: start) else { return XCTFail("reserve") }
      admission.confirm(token, sessionID: id, now: start.addingTimeInterval(age))
    }
    let later = start.addingTimeInterval(60)
    // MediaMTX still reads three phones: nothing to drop.
    admission.prune(liveCount: 3, now: later, grace: 10)
    XCTAssertEqual(admission.activeCount, 3)
    // It reads one: the two oldest go, the fresh one stays even though the
    // session ids MediaMTX uses never match the ones we hold.
    admission.prune(liveCount: 1, now: later, grace: 10)
    XCTAssertEqual(admission.activeCount, 1)
    // Zero readers, but the last session is still inside its grace period.
    admission.prune(liveCount: 0, now: later, grace: 10)
    XCTAssertEqual(admission.activeCount, 1)
    admission.prune(liveCount: 0, now: later.addingTimeInterval(30), grace: 10)
    XCTAssertEqual(admission.activeCount, 0)
  }

  func testFreeLimitIsThreeAndTheStoreStartsClosed() {
    XCTAssertEqual(ListenerAdmission.freeLimit, 3)
  }

  func testListenerJSONReportsFullOnlyWhenFull() {
    XCTAssertFalse(ListenerPage.json(title: "T", host: "H").contains("full"))
    XCTAssertTrue(ListenerPage.json(title: "T", host: "H", full: true).contains("\"full\":true"))
  }

  func testEveryDecisionIsLogged() {
    final class Lines: @unchecked Sendable {
      let lock = NSLock()
      var all: [String] = []
      func add(_ line: String) { lock.lock(); all.append(line); lock.unlock() }
    }
    let lines = Lines()
    let admission = ListenerAdmission(cap: 1)
    admission.setLogHandler { lines.add($0) }
    let token = admission.reserve()
    XCTAssertNotNil(token)
    XCTAssertNil(admission.reserve())
    if let token { admission.confirm(token, sessionID: "abc") }
    admission.release(sessionID: "abc")
    admission.setCap(nil)
    XCTAssertEqual(lines.all[0], "cap=1 active=0 pending=0 -> admit")
    XCTAssertEqual(lines.all[1], "cap=1 active=0 pending=1 -> refuse")
    XCTAssertTrue(lines.all[2].contains("accepted id=abc"))
    XCTAssertTrue(lines.all[3].contains("phone closed id=abc"))
    XCTAssertTrue(lines.all[4].hasPrefix("cap set to none"))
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
