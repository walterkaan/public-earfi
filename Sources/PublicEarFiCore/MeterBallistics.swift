import Foundation

/// Level meter ballistics: instant attack, smooth release. The displayed
/// level follows a louder reading at once and falls toward a quieter one
/// with a time constant of about `releaseSeconds`, so brief gaps in the
/// input do not make the meter blink. Readings that are not finite count
/// as silence.
public struct MeterBallistics: Equatable {
  public static let releaseSeconds = 0.3
  public private(set) var displayed = 0.0
  private var lastTime: Date?

  public init() {}

  /// Fraction 0...1 for a dB reading, clamped to the -60 dB floor.
  public static func fraction(decibels: Double) -> Double {
    guard decibels.isFinite else { return 0 }
    return min(1, max(0, (decibels + 60) / 60))
  }

  @discardableResult
  public mutating func step(target: Double, now: Date) -> Double {
    let goal = target.isFinite ? min(1, max(0, target)) : 0
    defer { lastTime = now }
    guard let lastTime else {
      displayed = goal
      return displayed
    }
    if goal >= displayed {
      displayed = goal
      return displayed
    }
    let dt = max(0, now.timeIntervalSince(lastTime))
    let keep = exp(-dt / Self.releaseSeconds)
    displayed = goal + (displayed - goal) * keep
    if displayed < 0.002 { displayed = goal }
    return displayed
  }
}
