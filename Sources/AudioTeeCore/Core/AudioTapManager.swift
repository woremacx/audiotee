import AVFoundation
import AudioToolbox
import CoreAudio
import Foundation

public class AudioTapManager {
  private var tapID: AudioObjectID?
  private var deviceID: AudioObjectID?

  public init() {}

  deinit {
    AudioTeeLogging.logger.debug("Cleaning up audio tap manager")

    if let deviceID = deviceID {
      AudioHardwareDestroyAggregateDevice(deviceID)
    }
    if let tapID = tapID {
      AudioHardwareDestroyProcessTap(tapID)
    }
  }

  /// Sets up the audio tap and aggregate device
  public func setupAudioTap(with config: TapConfiguration) throws {
    AudioTeeLogging.logger.debug("Setting up audio tap manager")

    guard tapID == nil, deviceID == nil else {
      throw AudioTeeError.setupFailed
    }

    let tap = try createSystemAudioTap(with: config)
    var aggregateID: AudioObjectID?
    do {
      let deviceID = try createAggregateDevice()
      aggregateID = deviceID
      try addTapToAggregateDevice(tapID: tap.id, deviceID: deviceID)
      if let nativeSampleRate = tap.nativeSampleRate {
        try configureNativeStereo(deviceID: deviceID, sampleRate: nativeSampleRate)
      }
      self.tapID = tap.id
      self.deviceID = deviceID
    } catch {
      if let aggregateID = aggregateID {
        AudioHardwareDestroyAggregateDevice(aggregateID)
      }
      AudioHardwareDestroyProcessTap(tap.id)
      throw error
    }

    AudioTeeLogging.logger.debug("Audio tap manager setup complete")
  }

  /// Returns the aggregate device ID for recording
  public func getDeviceID() -> AudioObjectID? {
    return deviceID
  }

  private func createSystemAudioTap(with config: TapConfiguration) throws
    -> (id: AudioObjectID, nativeSampleRate: Double?)
  {
    AudioTeeLogging.logger.debug("Creating tap description")
    let processes = try translatePIDsToProcessObjects(config.processes)
    let description: CATapDescription
    if config.useNativeStereo {
      let deviceUID = try defaultOutputDeviceUID()
      if config.isExclusive {
        description = CATapDescription(
          excludingProcesses: processes, deviceUID: deviceUID, stream: 0)
      } else {
        description = CATapDescription(processes: processes, deviceUID: deviceUID, stream: 0)
      }
    } else {
      description = CATapDescription()
      description.processes = processes
      description.isMixdown = true
      description.isMono = config.isMono
      description.isExclusive = config.isExclusive
      description.deviceUID = nil
      description.stream = 0
    }

    description.name = "audiotee-tap"
    description.isPrivate = true
    description.muteBehavior = config.muteBehavior.coreAudioValue

    AudioTeeLogging.logger.debug(
      "Tap description configured",
      context: [
        "name": description.name,
        "processes": String(describing: config.processes),
        "mute": String(describing: description.muteBehavior),
        "mono": String(description.isMono),
        "exclusive": String(description.isExclusive),
        "mixdown": String(description.isMixdown),
        "device_uid": description.deviceUID ?? "",
      ])

    // Create the tap
    AudioTeeLogging.logger.debug("Creating tap")
    var tapID = AudioObjectID(kAudioObjectUnknown)
    let status = AudioHardwareCreateProcessTap(description, &tapID)

    AudioTeeLogging.logger.debug(
      "AudioHardwareCreateProcessTap completed", context: ["status": String(status)])
    guard status == kAudioHardwareNoError, tapID != kAudioObjectUnknown else {
      AudioTeeLogging.logger.error(
        "Failed to create audio tap", context: ["status": String(status)])
      throw AudioTeeError.tapCreationFailed(status)
    }

    // Get the format of the audio tap
    var propertyAddress = getPropertyAddress(selector: kAudioTapPropertyFormat)
    var propertySize = UInt32(MemoryLayout<AudioStreamBasicDescription>.stride)
    var streamDescription = AudioStreamBasicDescription()
    let formatStatus = AudioObjectGetPropertyData(
      tapID, &propertyAddress, 0, nil, &propertySize, &streamDescription)

    if formatStatus == noErr {
      AudioTeeLogging.logger.debug(
        "Tap format retrieved",
        context: [
          "channels": String(streamDescription.mChannelsPerFrame),
          "sample_rate": String(format: "%g", streamDescription.mSampleRate),
        ])
    }

    if config.useNativeStereo {
      if formatStatus != noErr {
        AudioHardwareDestroyProcessTap(tapID)
        throw AudioTeeError.tapFormatUnavailable(formatStatus)
      }
      if !streamDescription.mSampleRate.isFinite || streamDescription.mSampleRate <= 0
        || streamDescription.mChannelsPerFrame != 2
      {
        AudioHardwareDestroyProcessTap(tapID)
        throw AudioTeeError.unsupportedNativeStereoFormat
      }
      return (tapID, streamDescription.mSampleRate)
    }

    return (tapID, nil)
  }

  private func defaultOutputDeviceUID() throws -> String {
    var address = getPropertyAddress(selector: kAudioHardwarePropertyDefaultOutputDevice)
    var deviceID = AudioObjectID(kAudioObjectUnknown)
    var size = UInt32(MemoryLayout<AudioObjectID>.size)
    let deviceStatus = AudioObjectGetPropertyData(
      AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &deviceID)
    guard deviceStatus == noErr, deviceID != kAudioObjectUnknown else {
      throw AudioTeeError.defaultOutputDeviceUnavailable(deviceStatus)
    }

    address = getPropertyAddress(selector: kAudioDevicePropertyDeviceUID)
    var uid: CFString?
    size = UInt32(MemoryLayout<CFString?>.size)
    let uidStatus = withUnsafeMutablePointer(to: &uid) {
      AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, $0)
    }
    guard uidStatus == noErr, let uid = uid, CFStringGetLength(uid) > 0 else {
      throw AudioTeeError.outputDeviceUIDUnavailable(uidStatus)
    }
    return uid as String
  }

  private func configureNativeStereo(deviceID: AudioObjectID, sampleRate: Double) throws {
    var format = try AudioFormatManager.getDeviceFormat(deviceID: deviceID)
    if format.mSampleRate != sampleRate {
      var address = getPropertyAddress(selector: kAudioDevicePropertyNominalSampleRate)
      var desiredRate = sampleRate
      let status = AudioObjectSetPropertyData(
        deviceID, &address, 0, nil, UInt32(MemoryLayout<Double>.size), &desiredRate)
      guard status == noErr else {
        throw AudioTeeError.aggregateSampleRateConfigurationFailed(status)
      }
      format = try AudioFormatManager.getDeviceFormat(
        deviceID: deviceID, matchingSampleRate: sampleRate)
    }

    let flags = format.mFormatFlags
    let isFloat = flags & kAudioFormatFlagIsFloat != 0
    let isSigned = flags & kAudioFormatFlagIsSignedInteger != 0
    let float32 = isFloat && format.mBitsPerChannel == 32 && format.mBytesPerFrame == 8
    let signed16 =
      !isFloat && isSigned && format.mBitsPerChannel == 16 && format.mBytesPerFrame == 4
    guard format.mFormatID == kAudioFormatLinearPCM, format.mChannelsPerFrame == 2,
      flags & (kAudioFormatFlagIsBigEndian | kAudioFormatFlagIsNonInterleaved) == 0,
      float32 || signed16
    else {
      AudioFormatManager.logFormatInfo(format)
      throw AudioTeeError.unsupportedNativeStereoFormat
    }
  }

  private func createAggregateDevice() throws -> AudioObjectID {
    let uid = UUID().uuidString
    let description =
      [
        kAudioAggregateDeviceNameKey: "audiotee-aggregate-device",
        kAudioAggregateDeviceUIDKey: uid,
        kAudioAggregateDeviceSubDeviceListKey: [] as CFArray,
        kAudioAggregateDeviceMasterSubDeviceKey: 0,
        kAudioAggregateDeviceIsPrivateKey: true,
        kAudioAggregateDeviceIsStackedKey: false,
      ] as [String: Any]

    var deviceID: AudioObjectID = 0
    let status = AudioHardwareCreateAggregateDevice(description as CFDictionary, &deviceID)

    guard status == kAudioHardwareNoError else {
      AudioTeeLogging.logger.error(
        "Failed to create aggregate device", context: ["status": String(status)])
      throw AudioTeeError.aggregateDeviceCreationFailed(status)
    }

    return deviceID
  }

  private func addTapToAggregateDevice(tapID: AudioObjectID, deviceID: AudioObjectID) throws {
    // Get the tap's UID
    var propertyAddress = getPropertyAddress(selector: kAudioTapPropertyUID)
    var propertySize = UInt32(MemoryLayout<CFString>.stride)
    var tapUID: CFString = "" as CFString
    let uidStatus = withUnsafeMutablePointer(to: &tapUID) { tapUID in
      AudioObjectGetPropertyData(tapID, &propertyAddress, 0, nil, &propertySize, tapUID)
    }
    guard uidStatus == noErr else {
      throw AudioTeeError.tapAssignmentFailed(uidStatus)
    }

    // Add the tap to the aggregate device
    propertyAddress = getPropertyAddress(
      selector: kAudioAggregateDevicePropertyTapList)
    let tapArray = [tapUID] as CFArray
    propertySize = UInt32(MemoryLayout<CFArray>.stride)

    let status = withUnsafePointer(to: tapArray) { ptr in
      AudioObjectSetPropertyData(deviceID, &propertyAddress, 0, nil, propertySize, ptr)
    }

    guard status == kAudioHardwareNoError else {
      AudioTeeLogging.logger.error(
        "Failed to add tap to aggregate device", context: ["status": String(status)])
      throw AudioTeeError.tapAssignmentFailed(status)
    }
  }
}
