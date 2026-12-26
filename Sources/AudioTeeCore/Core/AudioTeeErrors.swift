import CoreAudio
import Foundation

// MARK: - Core AudioTee Errors

public enum AudioTeeError: Error {
  case setupFailed
  case defaultOutputDeviceUnavailable(OSStatus)
  case outputDeviceUIDUnavailable(OSStatus)
  case tapCreationFailed(OSStatus)
  case tapFormatUnavailable(OSStatus)
  case aggregateDeviceCreationFailed(OSStatus)
  case aggregateSampleRateConfigurationFailed(OSStatus)
  case tapAssignmentFailed(OSStatus)
  case pidTranslationFailed([Int32])
  case deviceFormatUnavailable(AudioObjectID)
  case unsupportedNativeStereoFormat
  case ioProcCreationFailed(OSStatus)
  case deviceStartFailed(OSStatus)
}

// MARK: - Audio Format Conversion Errors

public enum AudioConverterError: Error {
  case invalidFormat
  case creationFailed
}
