import Foundation
import XCTest

@testable import PublicEarFiCore

/// Opt-in end-to-end check against a real MediaMTX and real browsers.
/// RC_E2E_DIR=/tmp/rc-e2e swift test --filter AdmissionEndToEnd
/// writes mediamtx.yml there, serves the listener page on 8889 with a cap of 3
/// for RC_E2E_SECONDS, and polls and prunes the way the app does. Start
/// MediaMTX, a publisher and the browsers yourself.
final class AdmissionEndToEndTests: XCTestCase {
  func testRealMediaMTXAndBrowsers() throws {
    guard let dir = ProcessInfo.processInfo.environment["RC_E2E_DIR"] else {
      throw XCTSkip("set RC_E2E_DIR to run")
    }
    let seconds = Double(ProcessInfo.processInfo.environment["RC_E2E_SECONDS"] ?? "60") ?? 60
    let settings = AppSettings()
    try MediaMTXConfigWriter.yaml(settings: settings).write(
      toFile: dir + "/mediamtx.yml", atomically: true, encoding: .utf8)
    let admission = ListenerAdmission(cap: 3)
    admission.setLogHandler { print("E2E admission: \($0)") }
    let server = ListenerHTTPServer(
      port: settings.listenerPort,
      upstreamPort: MediaMTXConfigWriter.webrtcHTTPPort(
        listenerPort: settings.listenerPort, icePort: settings.icePort),
      title: "E2E", streamName: settings.streamName, host: "box",
      admission: admission)
    try server.start()
    defer { server.stop() }
    FileManager.default.createFile(atPath: dir + "/ready", contents: Data())
    let end = Date().addingTimeInterval(seconds)
    while Date() < end {
      Thread.sleep(forTimeInterval: 1)
      var live = -1
      if let url = URL(string: "http://127.0.0.1:9997/v3/paths/get/\(settings.streamName)"),
        let data = try? Data(contentsOf: url),
        let snapshot = try? MediaMTXAPI.parsePath(data)
      {
        live = snapshot.webrtcListeners
        admission.prune(liveCount: live)
      }
      print("E2E tick mediamtxReaders=\(live) admitted=\(admission.activeCount)")
    }
  }
}
