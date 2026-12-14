import XCTest

@testable import PublicEarFiCore

final class NoiseReductionTests: XCTestCase {
  func testOffByDefaultAndNoFilterInTheCommand() {
    XCTAssertFalse(AppSettings.defaults.noiseReduction)
    let arguments = FFmpegCommand.arguments(
      settings: .defaults, noiseModelPath: "/tmp/lq.rnnn")
    XCTAssertFalse(arguments.contains("-af"))
  }

  func testFilterSitsBeforeTheEncoderAndQuotesThePath() throws {
    var settings = AppSettings.defaults
    settings.noiseReduction = true
    let path = "/Applications/Room Cast: it's.app/lq.rnnn"
    let arguments = FFmpegCommand.arguments(settings: settings, noiseModelPath: path)
    let filter = try XCTUnwrap(arguments.firstIndex(of: "-af"))
    XCTAssertLessThan(filter, try XCTUnwrap(arguments.firstIndex(of: "-c:a")))
    XCTAssertGreaterThan(filter, try XCTUnwrap(arguments.firstIndex(of: "-i")))
    XCTAssertEqual(
      arguments[filter + 1], #"arnndn=m=/Applications/Room Cast\\: it\\\'s.app/lq.rnnn"#)
    // No model file: the stream still runs, without the filter.
    XCTAssertFalse(FFmpegCommand.arguments(settings: settings).contains("-af"))
  }

  func testChangingItCountsAsAPendingChange() {
    var settings = AppSettings.defaults
    let before = BroadcastSignature(settings)
    settings.noiseReduction = true
    XCTAssertNotEqual(before, BroadcastSignature(settings))
  }
}
