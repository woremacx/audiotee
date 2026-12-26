import AudioTeeCore
import AudioToolbox
import Darwin
import Dispatch
import Foundation

/// Writes audio to stdout or to a recording file and logs to stderr.
class BinaryAudioOutputHandler: AudioOutputHandler {
  private let outputURL: URL?
  private var rawFile: Int32?
  private var wavFile: AudioFileID?
  private var encoder: FFmpegOutputEncoder?
  private var bytesPerPacket = 0
  private var nextPacket: Int64 = 0
  private var writeError: OutputError?

  var writesWAV: Bool {
    return outputURL?.pathExtension.lowercased() == "wav"
  }

  var writesFLAC: Bool {
    return outputURL?.pathExtension.lowercased() == "flac"
  }

  init(outputPath: String?) {
    outputURL = outputPath.map { URL(fileURLWithPath: $0) }
  }

  deinit {
    try? finish()
  }

  func prepare(format: AudioStreamBasicDescription, cd: Bool, sampleRate: Int?) throws {
    if cd || writesFLAC {
      let container: FFmpegOutputEncoder.Container = writesFLAC ? .flac : (writesWAV ? .wav : .raw)
      encoder = try FFmpegOutputEncoder(
        format: format, outputURL: outputURL, container: container, cd: cd, sampleRate: sampleRate)
      return
    }
    guard let outputURL = outputURL else { return }

    if writesWAV {
      let unsupportedFlags = kAudioFormatFlagIsBigEndian | kAudioFormatFlagIsNonInterleaved
      guard format.mFormatID == kAudioFormatLinearPCM, format.mBytesPerPacket > 0,
        format.mFormatFlags & unsupportedFlags == 0
      else {
        throw OutputError(description: "WAV output requires interleaved little-endian PCM")
      }

      var format = format
      var file: AudioFileID?
      let created = AudioFileCreateWithURL(
        outputURL as CFURL, kAudioFileWAVEType, &format, [], &file)
      guard created == noErr, let file = file else {
        throw OutputError(description: "Could not create \(outputURL.path) (OSStatus \(created))")
      }
      wavFile = file
      bytesPerPacket = Int(format.mBytesPerPacket)

      var deferSizeUpdates: UInt32 = 1
      let configured = AudioFileSetProperty(
        file, kAudioFilePropertyDeferSizeUpdates,
        UInt32(MemoryLayout<UInt32>.size), &deferSizeUpdates)
      guard configured == noErr else {
        throw OutputError(description: "Could not defer WAV size updates (OSStatus \(configured))")
      }
    } else {
      let fd = open(outputURL.path, O_WRONLY | O_CREAT | O_EXCL, 0o666)
      guard fd >= 0 else {
        throw OutputError(description: "Could not create \(outputURL.path) (errno \(errno))")
      }
      rawFile = fd
    }
  }

  func handleAudioData(_ pointer: UnsafeRawPointer, count: Int) {
    guard count > 0, writeError == nil else { return }

    if let file = wavFile {
      let packetCount = UInt32(count / bytesPerPacket)
      guard count % bytesPerPacket == 0 else {
        failWrite("Received incomplete PCM packets for WAV output")
        return
      }

      var packetsWritten = packetCount
      let status = AudioFileWritePackets(
        file, false, UInt32(count), nil, nextPacket, &packetsWritten, pointer)
      guard status == noErr, packetsWritten == packetCount else {
        failWrite("Could not write all WAV audio packets (OSStatus \(status))")
        return
      }
      nextPacket += Int64(packetsWritten)
      return
    }

    let fd = encoder?.input.fileDescriptor ?? rawFile ?? STDOUT_FILENO
    var written = 0
    while written < count {
      let result = write(fd, pointer.advanced(by: written), count - written)
      if result > 0 {
        written += result
      } else if result < 0 && errno == EINTR {
        continue
      } else {
        if encoder != nil || rawFile != nil {
          let destination = encoder != nil ? "ffmpeg" : "the output file"
          failWrite("Could not write PCM to \(destination) (errno \(result < 0 ? errno : EIO))")
        }
        break
      }
    }
  }

  private func failWrite(_ description: String) {
    writeError = OutputError(description: description)
    DispatchQueue.main.async {
      CFRunLoopStop(CFRunLoopGetMain())
    }
  }

  func finish() throws {
    if let encoder = encoder {
      self.encoder = nil
      try encoder.finish()
    }
    var closeError: OutputError?
    if let file = wavFile {
      wavFile = nil
      let status = AudioFileClose(file)
      if status != noErr {
        closeError = OutputError(description: "Could not finalize WAV output (OSStatus \(status))")
      }
    } else if let fd = rawFile {
      rawFile = nil
      if close(fd) != 0 {
        closeError = OutputError(description: "Could not close PCM output (errno \(errno))")
      }
    }
    if let error = writeError ?? closeError {
      throw error
    }
  }

  func handleMetadata(_ metadata: AudioStreamMetadata) {
    let outputMetadata = encoder?.outputMetadata(from: metadata) ?? metadata
    AudioTeeLogging.logger.writeMessage(.metadata, data: outputMetadata)
  }

  func handleStreamStart() {
    AudioTeeLogging.logger.writeMessage(.streamStart, data: Optional<String>.none)
  }

  func handleStreamStop() {
    AudioTeeLogging.logger.writeMessage(.streamStop, data: Optional<String>.none)
  }
}

struct OutputError: Error, CustomStringConvertible {
  let description: String
}
