import AudioTeeCore
import CoreAudio
import Dispatch
import Foundation

struct AudioTee {
  var includeProcesses: [Int32] = []
  var excludeProcesses: [Int32] = []
  var mute: Bool = false
  var stereo: Bool = false
  var nativeStereo: Bool = false
  var cd: Bool = false
  var outputPath: String?
  var sampleRate: Double?
  var chunkDuration: Double = 0.2

  init() {}

  static func main() {
    let parser = SimpleArgumentParser(
      programName: "audiotee",
      abstract: "Capture system audio to stdout or a file",
      discussion: """
        AudioTee captures system audio using Core Audio taps and streams it as structured output.

        Process filtering:
        • include-processes: Only tap specified process IDs (empty = all processes)
        • exclude-processes: Tap all processes except specified ones
        • mute: How to handle processes being tapped

        Examples:
          audiotee                              # Auto format, tap all processes
          audiotee --native-stereo -o take.wav   # Record a WAV file, stop with Ctrl+C
          audiotee --cd -o cd.wav                # Record stereo 44.1 kHz, 16-bit PCM
          audiotee --native-stereo -o take.flac  # Encode the device stream with ffmpeg
          audiotee --sample-rate 16000          # Convert to 16kHz mono for ASR
          audiotee --sample-rate 8000           # Convert to 8kHz for telephony
          audiotee --include-processes 1234     # Only tap process 1234
          audiotee --include-processes 1234 5678 9012  # Tap only these processes
          audiotee --exclude-processes 1234 5678       # Tap everything except these
          audiotee --mute                       # Mute processes being tapped
        """
    )

    // Configure arguments
    parser.addArrayOption(
      name: "include-processes",
      help: "Process IDs to include (space-separated, empty = all processes)")
    parser.addArrayOption(
      name: "exclude-processes", help: "Process IDs to exclude (space-separated)")
    parser.addFlag(name: "mute", help: "Mute processes being tapped")
    parser.addFlag(name: "stereo", help: "Records in stereo")
    parser.addFlag(
      name: "cd", help: "Capture with --native-stereo and use ffmpeg for 44.1 kHz, 16-bit PCM")
    parser.addFlag(
      name: "native-stereo",
      help: "Capture the default output device's first stream, which must be stereo")
    parser.addOption(
      name: "output", shortName: "o",
      help: "Create a .wav, .flac (via ffmpeg), or raw PCM output file")
    parser.addOption(
      name: "sample-rate",
      help: "Target sample rate (8000, 16000, 22050, 24000, 32000, 44100, 48000)")
    parser.addOption(
      name: "chunk-duration", help: "Audio chunk duration in seconds", defaultValue: "0.2")

    // Parse arguments
    do {
      try parser.parse()

      var audioTee = AudioTee()

      // Extract values
      audioTee.includeProcesses = try parser.getArrayValue("include-processes", as: Int32.self)
      audioTee.excludeProcesses = try parser.getArrayValue("exclude-processes", as: Int32.self)
      audioTee.mute = parser.getFlag("mute")
      audioTee.stereo = parser.getFlag("stereo")
      audioTee.nativeStereo = parser.getFlag("native-stereo")
      audioTee.cd = parser.getFlag("cd")
      audioTee.outputPath = try parser.getOptionalValue("output", as: String.self)
      audioTee.sampleRate = try parser.getOptionalValue("sample-rate", as: Double.self)
      audioTee.chunkDuration = try parser.getValue("chunk-duration", as: Double.self)

      // Validate
      try audioTee.validate()

      // Run
      try audioTee.run()

    } catch ArgumentParserError.helpRequested {
      parser.printHelp()
      exit(0)
    } catch ArgumentParserError.validationFailed(let message) {
      print("Error: \(message)", to: &standardError)
      exit(1)
    } catch let error as ArgumentParserError {
      print("Error: \(error.description)", to: &standardError)
      parser.printHelp()
      exit(1)
    } catch {
      print("Error: \(error)", to: &standardError)
      exit(1)
    }
  }

  func validate() throws {
    if !includeProcesses.isEmpty && !excludeProcesses.isEmpty {
      throw ArgumentParserError.validationFailed(
        "Cannot specify both --include-processes and --exclude-processes")
    }
    if cd, let sampleRate = sampleRate, sampleRate != Double(FFmpegOutputEncoder.cdSampleRate) {
      throw ArgumentParserError.validationFailed("--cd requires a sample rate of 44100 Hz")
    }
  }

  func run() throws {
    let outputHandler = BinaryAudioOutputHandler(outputPath: outputPath)
    let useFFmpeg = cd || outputHandler.writesFLAC
    var ffmpegRate: Int?
    if useFFmpeg {
      if let sampleRate = sampleRate {
        guard AudioFormatConverter.isValidSampleRate(sampleRate) else {
          throw ArgumentParserError.validationFailed(
            "Unsupported --sample-rate value \(sampleRate)")
        }
        ffmpegRate = Int(sampleRate)
      }
      // A closed ffmpeg pipe must report a write error rather than terminate the recorder.
      signal(SIGPIPE, SIG_IGN)
    }
    var stopRequested = false
    let signalSources = [SIGINT, SIGTERM].map { number in
      let source = DispatchSource.makeSignalSource(signal: number, queue: .main)
      source.setEventHandler {
        stopRequested = true
        let name = number == SIGINT ? "SIGINT" : "SIGTERM"
        AudioTeeLogging.logger.info("Received \(name), initiating graceful shutdown...")
        CFRunLoopStop(CFRunLoopGetMain())
      }
      signal(number, SIG_IGN)
      source.activate()
      return source
    }
    defer {
      for source in signalSources {
        source.cancel()
      }
    }

    AudioTeeLogging.logger.info("Starting AudioTee...")

    // Validate chunk duration
    guard chunkDuration > 0 && chunkDuration <= 5.0 else {
      AudioTeeLogging.logger.error(
        "Invalid chunk duration",
        context: ["chunk_duration": String(chunkDuration), "valid_range": "0.0 < duration <= 5.0"])
      throw ExitCode.failure
    }

    // Convert include/exclude processes to TapConfiguration format
    let (processes, isExclusive) = convertProcessFlags()
    let useNativeStereo = nativeStereo || cd

    let tapConfig = TapConfiguration(
      processes: processes,
      muteBehavior: mute ? .muted : .unmuted,
      isExclusive: isExclusive,
      isMono: !stereo && !useNativeStereo,
      useNativeStereo: useNativeStereo
    )

    let audioTapManager = AudioTapManager()
    do {
      try audioTapManager.setupAudioTap(with: tapConfig)
    } catch AudioTeeError.pidTranslationFailed(let failedPIDs) {
      AudioTeeLogging.logger.error(
        "Failed to translate process IDs to audio objects",
        context: [
          "failed_pids": failedPIDs.map(String.init).joined(separator: ", "),
          "suggestion": "Check that the process IDs exist and are running",
        ])
      throw ExitCode.failure
    } catch {
      AudioTeeLogging.logger.error(
        "Failed to setup audio tap", context: ["error": String(describing: error)])
      throw ExitCode.failure
    }

    guard let deviceID = audioTapManager.getDeviceID() else {
      AudioTeeLogging.logger.error("Failed to get device ID from audio tap manager")
      throw ExitCode.failure
    }

    let recorder = try AudioRecorder(
      deviceID: deviceID, outputHandler: outputHandler,
      convertToSampleRate: useFFmpeg ? nil : sampleRate,
      chunkDuration: chunkDuration, allowUnconvertedFallback: !outputHandler.writesWAV)
    try outputHandler.prepare(format: recorder.outputFormat, cd: cd, sampleRate: ffmpegRate)
    try recorder.startRecording()

    // Run until the run loop is stopped (by signal handler)
    while !stopRequested {
      let result = CFRunLoopRunInMode(CFRunLoopMode.defaultMode, 0.1, false)
      if result == CFRunLoopRunResult.stopped || result == CFRunLoopRunResult.finished {
        break
      }
    }

    AudioTeeLogging.logger.info("Shutting down...")
    recorder.stopRecording(includePartialChunk: outputHandler.writesWAV || useFFmpeg)
    try outputHandler.finish()
  }

  private func convertProcessFlags() -> ([Int32], Bool) {
    if !includeProcesses.isEmpty {
      // Include specific processes only
      return (includeProcesses, false)
    } else if !excludeProcesses.isEmpty {
      // Exclude specific processes (tap everything except these)
      return (excludeProcesses, true)
    } else {
      // Default: tap everything
      return ([], true)
    }
  }
}

// Helper for stderr output
var standardError = FileHandle.standardError

extension FileHandle: TextOutputStream {
  public func write(_ string: String) {
    let data = Data(string.utf8)
    self.write(data)
  }
}

// Exit code handling
enum ExitCode: Error {
  case failure
}

extension ExitCode {
  var code: Int32 {
    switch self {
    case .failure:
      return 1
    }
  }
}
