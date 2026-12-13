import Foundation

/// Whether the bundled FFmpeg and the RNNoise model can run noise reduction.
/// A broadcast must never fail because of the Noise reduction switch, so the
/// stream starts without the filter when either is missing.
enum NoiseReductionSupport {
  struct Check {
    var modelPath: String?
    var ffmpegHasArnndn: Bool

    var available: Bool { modelPath != nil && ffmpegHasArnndn }

    var logLine: String {
      if available { return "noise reduction available (RNNoise)" }
      var missing: [String] = []
      if !ffmpegHasArnndn {
        missing.append("the bundled ffmpeg has no arnndn filter (run scripts/build-helpers.sh)")
      }
      if modelPath == nil { missing.append("the RNNoise model lq.rnnn is missing") }
      return "noise reduction unavailable: " + missing.joined(separator: "; ")
    }
  }

  private static let lock = NSLock()
  private static var cached: [String: Check] = [:]

  /// Result for this ffmpeg, probed once per launch.
  static func check(ffmpeg: URL) -> Check {
    lock.lock()
    defer { lock.unlock() }
    if let known = cached[ffmpeg.path] { return known }
    let result = Check(modelPath: modelURL()?.path, ffmpegHasArnndn: hasArnndn(ffmpeg: ffmpeg))
    cached[ffmpeg.path] = result
    return result
  }

  /// lq.rnnn in Contents/Resources, or in a SwiftPM resource bundle next to
  /// the executable (swift run).
  static func modelURL() -> URL? {
    var candidates: [URL] = []
    if let resources = Bundle.main.resourceURL {
      candidates.append(resources.appendingPathComponent("lq.rnnn"))
      candidates.append(resources.appendingPathComponent("Resources/lq.rnnn"))
    }
    candidates.append(Bundle.main.bundleURL.appendingPathComponent("Contents/Resources/lq.rnnn"))
    if let executable = Bundle.main.executableURL?.deletingLastPathComponent() {
      candidates.append(
        executable.appendingPathComponent("../Resources/lq.rnnn").standardizedFileURL)
      let siblings =
        (try? FileManager.default.contentsOfDirectory(
          at: executable, includingPropertiesForKeys: nil)) ?? []
      for bundle in siblings where bundle.pathExtension == "bundle" {
        candidates.append(bundle.appendingPathComponent("lq.rnnn"))
        candidates.append(bundle.appendingPathComponent("Resources/lq.rnnn"))
        candidates.append(bundle.appendingPathComponent("Contents/Resources/lq.rnnn"))
      }
    }
    return candidates.first { FileManager.default.fileExists(atPath: $0.path) }
  }

  /// Runs ffmpeg -hide_banner -filters and looks for the arnndn line.
  /// Any failure to run or read counts as "no arnndn".
  static func hasArnndn(ffmpeg: URL) -> Bool {
    let process = Process()
    process.executableURL = ffmpeg
    process.arguments = ["-hide_banner", "-filters"]
    process.standardInput = FileHandle.nullDevice
    let pipe = Pipe()
    process.standardOutput = pipe
    process.standardError = FileHandle.nullDevice
    do {
      try process.run()
    } catch {
      return false
    }
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    let text = String(decoding: data, as: UTF8.self)
    return text.split(separator: "\n").contains { line in
      line.split(separator: " ", omittingEmptySubsequences: true).dropFirst().first == "arnndn"
    }
  }
}
