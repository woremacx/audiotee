import AudioTeeCore
import AudioToolbox
import Foundation

/// Sends the recorder's PCM to ffmpeg and lets it finish the output on EOF.
final class FFmpegOutputEncoder {
  enum Container: String {
    case wav
    case flac
    case raw = "s16le"
  }

  static let cdSampleRate = 44_100
  private let process = Process()
  private let sampleRate: Int
  private let channels: UInt32
  private let bitsPerChannel: UInt32
  private let encoding: String
  let input: FileHandle

  init(
    format: AudioStreamBasicDescription, outputURL: URL?, container: Container, cd: Bool,
    sampleRate requestedRate: Int?
  ) throws {
    let flags = format.mFormatFlags
    let unsupportedFlags = kAudioFormatFlagIsBigEndian | kAudioFormatFlagIsNonInterleaved
    guard format.mFormatID == kAudioFormatLinearPCM, flags & unsupportedFlags == 0,
      let rate = Int(exactly: format.mSampleRate), rate > 0, format.mChannelsPerFrame > 0,
      format.mBytesPerFrame == format.mChannelsPerFrame * (format.mBitsPerChannel / 8)
    else {
      throw OutputError(description: "ffmpeg output requires interleaved little-endian PCM input")
    }

    let inputFormat: String
    if flags & kAudioFormatFlagIsFloat != 0, format.mBitsPerChannel == 32 {
      inputFormat = "f32le"
    } else if flags & kAudioFormatFlagIsSignedInteger != 0, format.mBitsPerChannel == 16 {
      inputFormat = "s16le"
    } else {
      throw OutputError(
        description: "ffmpeg output requires 32-bit float or signed 16-bit PCM input")
    }

    sampleRate = cd ? Self.cdSampleRate : requestedRate ?? rate
    channels = cd ? 2 : format.mChannelsPerFrame
    let use24BitFLAC = container == .flac && !cd && requestedRate == nil && inputFormat == "f32le"
    bitsPerChannel = use24BitFLAC ? 24 : 16
    encoding = container == .flac ? "flac" : "pcm_s16le"

    let searchPath = ProcessInfo.processInfo.environment["PATH"] ?? ""
    let executable = searchPath.split(separator: ":", omittingEmptySubsequences: false)
      .map { URL(fileURLWithPath: $0.isEmpty ? "." : String($0)).appendingPathComponent("ffmpeg") }
      .first { FileManager.default.isExecutableFile(atPath: $0.path) }
    guard let executable = executable else {
      throw OutputError(description: "--cd and FLAC output require ffmpeg on PATH")
    }
    if let outputURL = outputURL, FileManager.default.fileExists(atPath: outputURL.path) {
      throw OutputError(description: "Output file already exists: \(outputURL.path)")
    }

    let pipe = Pipe()
    input = pipe.fileHandleForWriting
    process.executableURL = executable
    var arguments = [
      "-hide_banner", "-loglevel", "error", "-nostdin", "-n",
      "-f", inputFormat, "-ar", String(rate), "-ac", String(format.mChannelsPerFrame),
      "-i", "pipe:0", "-ar", String(sampleRate), "-ac", String(channels), "-c:a", encoding,
    ]
    if container == .flac {
      arguments += [
        "-sample_fmt", use24BitFLAC ? "s32" : "s16", "-bits_per_raw_sample", String(bitsPerChannel),
      ]
    }
    arguments += ["-f", container.rawValue, outputURL?.path ?? "pipe:1"]
    process.arguments = arguments
    process.standardInput = pipe
    process.standardOutput = FileHandle.standardOutput
    process.standardError = FileHandle.standardError
    try process.run()
  }

  func outputMetadata(from input: AudioStreamMetadata) -> AudioStreamMetadata {
    return AudioStreamMetadata(
      sampleRate: Double(sampleRate), channelsPerFrame: channels,
      bitsPerChannel: bitsPerChannel, isFloat: false, captureMode: input.captureMode,
      deviceName: input.deviceName, deviceUID: input.deviceUID, encoding: encoding)
  }

  func finish() throws {
    try input.close()
    process.waitUntilExit()
    guard process.terminationReason == .exit, process.terminationStatus == 0 else {
      throw OutputError(description: "ffmpeg failed (status \(process.terminationStatus))")
    }
  }
}
