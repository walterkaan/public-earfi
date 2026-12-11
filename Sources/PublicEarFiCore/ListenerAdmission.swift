import Foundation

/// Counts the phones that hold a WHEP session and refuses new ones past a
/// cap. The listener page server asks before it forwards an offer to
/// MediaMTX, so a refused phone never reaches MediaMTX. With no cap every
/// phone is let in. Slots are reserved first and confirmed when MediaMTX
/// answers, so phones that connect at the same moment cannot overshoot.
public final class ListenerAdmission: @unchecked Sendable {
  public struct Token: Hashable, Sendable {
    let id = UUID()
  }

  /// Concurrent listeners on the free version of the App Store build.
  public static let freeLimit = 3

  private let lock = NSLock()
  private var cap: Int?
  private var pending: [Token: Date] = [:]
  private var sessions: [String: Date] = [:]
  private var refusalHandler: (@Sendable () -> Void)?
  private var logHandler: (@Sendable (String) -> Void)?

  public init(cap: Int? = nil) {
    self.cap = cap
  }

  /// Called, off the lock, each time a phone is turned away.
  public func setRefusalHandler(_ handler: (@Sendable () -> Void)?) {
    lock.lock()
    refusalHandler = handler
    lock.unlock()
  }

  /// Called, off the lock, with one line per admission decision.
  public func setLogHandler(_ handler: (@Sendable (String) -> Void)?) {
    lock.lock()
    logHandler = handler
    lock.unlock()
  }

  /// nil means no limit. Takes effect for the next phone that connects.
  public func setCap(_ newCap: Int?) {
    lock.lock()
    cap = newCap
    let line = "cap set to \(Self.capText(newCap)); \(stateLocked())"
    let log = logHandler
    lock.unlock()
    log?(line)
  }

  /// "cap=3 active=2 pending=0". Caller holds the lock.
  private func stateLocked() -> String {
    "cap=\(Self.capText(cap)) active=\(sessions.count) pending=\(pending.count)"
  }

  private static func capText(_ cap: Int?) -> String {
    cap.map(String.init) ?? "none"
  }

  public var stateDescription: String {
    lock.lock()
    defer { lock.unlock() }
    return stateLocked()
  }

  public var currentCap: Int? {
    lock.lock()
    defer { lock.unlock() }
    return cap
  }

  public var activeCount: Int {
    lock.lock()
    defer { lock.unlock() }
    return pending.count + sessions.count
  }

  /// True when the next phone would be turned away.
  public var isFull: Bool {
    lock.lock()
    defer { lock.unlock() }
    guard let cap else { return false }
    return pending.count + sessions.count >= cap
  }

  /// A slot for one offer, or nil when the broadcast is full.
  public func reserve(now: Date = Date()) -> Token? {
    lock.lock()
    let before = stateLocked()
    let log = logHandler
    if let cap, pending.count + sessions.count >= cap {
      let handler = refusalHandler
      lock.unlock()
      log?("\(before) -> refuse")
      handler?()
      return nil
    }
    let token = Token()
    pending[token] = now
    lock.unlock()
    log?("\(before) -> admit")
    return token
  }

  /// MediaMTX accepted the offer and named the session.
  public func confirm(_ token: Token, sessionID: String, now: Date = Date()) {
    lock.lock()
    var line: String?
    if pending.removeValue(forKey: token) != nil {
      sessions[sessionID] = now
      line = "MediaMTX accepted id=\(sessionID); \(stateLocked())"
    }
    let log = logHandler
    lock.unlock()
    if let line { log?(line) }
  }

  /// The offer failed. No effect once the token was confirmed.
  public func cancel(_ token: Token) {
    lock.lock()
    var line: String?
    if pending.removeValue(forKey: token) != nil {
      line = "offer did not complete, slot freed; \(stateLocked())"
    }
    let log = logHandler
    lock.unlock()
    if let line { log?(line) }
  }

  /// The phone closed its session.
  public func release(sessionID: String) {
    lock.lock()
    var line: String?
    if sessions.removeValue(forKey: sessionID) != nil {
      line = "phone closed id=\(sessionID); \(stateLocked())"
    }
    let log = logHandler
    lock.unlock()
    if let line { log?(line) }
  }

  /// Drops the oldest sessions when MediaMTX reads fewer WebRTC readers than
  /// are tracked, for phones that left without closing. This compares counts,
  /// not ids: the WHEP Location header carries a secret, while MediaMTX's API
  /// lists a different session uuid. A new session gets a grace period.
  public func prune(liveCount: Int, now: Date = Date(), grace: TimeInterval = 10) {
    lock.lock()
    let excess = sessions.count - max(0, liveCount)
    var dropped = 0
    if excess > 0 {
      let settled = sessions.filter { now.timeIntervalSince($0.value) >= grace }
        .sorted { $0.value < $1.value }
      for (id, _) in settled.prefix(excess) {
        sessions.removeValue(forKey: id)
        dropped += 1
      }
    }
    let line = dropped > 0
      ? "MediaMTX reads \(liveCount), dropped \(dropped) gone phone(s); \(stateLocked())" : nil
    let log = logHandler
    lock.unlock()
    if let line { log?(line) }
  }

  /// Forget every session, for a fresh broadcast.
  public func reset() {
    lock.lock()
    pending.removeAll()
    sessions.removeAll()
    lock.unlock()
  }
}
