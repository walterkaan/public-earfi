import Foundation

public enum FFmpegCommand {
  /// Opus RTP always uses a 48 kHz clock (RFC 7587). The app encodes only at
  /// that rate, in 20 ms frames, so listeners never pick a sample rate.
  public static let sampleRate = 48_000
  public static let frameDurationMilliseconds = 20

  /// ffmpeg reads raw PCM on stdin. The app captures with Core Audio.
  /// AVFoundation's ffmpeg device is not used: it stamps audio with the host
  /// clock in uneven bursts, and WebRTC turns that into a regular click even
  /// when the USB device itself is a steady 48 kHz (the same device is clean
  /// in other apps).
  public static func arguments(settings: AppSettings, noiseModelPath: String? = nil) -> [String] {
    var arguments: [String] = [
      "-hide_banner",
      "-nostdin",
      "-loglevel",
      "warning",
      "-thread_queue_size",
      "1024",
      "-f",
      "f32le",
      "-ar",
      String(sampleRate),
      "-ac",
      String(settings.opusChannelCount),
      "-i",
      "pipe:0",
      "-c:a",
      "libopus",
      "-b:a",
      "\(settings.resolvedBitrateKbps)k",
      "-application",
      settings.opusApplication,
      "-frame_duration",
      String(frameDurationMilliseconds),
      "-muxdelay",
      "0",
      "-muxpreload",
      "0",
      "-f",
      "rtsp",
      "-rtsp_transport",
      "tcp",
      "rtsp://127.0.0.1:8554/\(settings.streamName)",
    ]
    // RNNoise runs on the captured PCM, before the Opus encoder.
    if settings.noiseReduction, let noiseModelPath,
      let at = arguments.firstIndex(of: "-c:a")
    {
      arguments.insert(contentsOf: ["-af", noiseFilter(modelPath: noiseModelPath)], at: at)
    }
    return arguments
  }

  /// FFmpeg's arnndn filter with an RNNoise model file. FFmpeg reads the
  /// filter text twice (options, then the filter graph), so special characters
  /// in the path are escaped at both levels. Spaces, colons, commas and
  /// quotes in the app's path are then safe.
  public static func noiseFilter(modelPath: String) -> String {
    func escape(_ text: String, _ special: Set<Character>) -> String {
      var out = ""
      for character in text {
        if special.contains(character) { out.append("\\") }
        out.append(character)
      }
      return out
    }
    let optionLevel = escape(modelPath, ["\\", "'", ":"])
    return "arnndn=m=" + escape(optionLevel, ["\\", "'", "[", "]", ",", ";", "="])
  }
}

public enum CaptureChannelMap {
  /// Zero-based device channels the mix keeps.
  /// Mono keeps every channel so the sum runs before the rate converter.
  /// Stereo takes the desk input chosen in Settings and the next one.
  public static func indices(mode: ChannelMode, inputChannel: Int, inputCount: Int) -> [Int] {
    let count = max(1, inputCount)
    switch mode {
    case .mono:
      return Array(0..<count)
    case .stereo:
      let first = min(max(0, inputChannel - 1), count - 1)
      return [first, min(first + 1, count - 1)]
    }
  }
}
