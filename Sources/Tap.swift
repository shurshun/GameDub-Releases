import AVFoundation
import AppKit
import CoreAudio

struct Failure: LocalizedError {
  let message: String
  init(_ text: String) { message = text }
  var errorDescription: String? { message }
}
func requireOK(_ status: OSStatus, _ action: String) throws {
  if status != noErr { throw Failure("\(action) (Core Audio \(status))") }
}
struct Endpoint: Identifiable {
  var id: AudioObjectID
  var name: String
  var pid: pid_t = 0
  var active = true
}
enum HAL {
  static func value<T>(_ id: UInt32, _ key: UInt32, _ initial: T) -> T? {
    var a = AudioObjectPropertyAddress(
      mSelector: key, mScope: kAudioObjectPropertyScopeGlobal, mElement: 0)
    var v = initial
    var n = UInt32(MemoryLayout<T>.size)
    let status = withUnsafeMutableBytes(of: &v) {
      AudioObjectGetPropertyData(id, &a, 0, nil, &n, $0.baseAddress!)
    }
    return status == 0 ? v : nil
  }
  static func list(_ key: UInt32) -> [UInt32] {
    var a = AudioObjectPropertyAddress(
      mSelector: key, mScope: kAudioObjectPropertyScopeGlobal, mElement: 0)
    var n: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(1, &a, 0, nil, &n) == 0, n > 0 else { return [] }
    var ids = [UInt32](repeating: 0, count: Int(n / 4))
    guard AudioObjectGetPropertyData(1, &a, 0, nil, &n, &ids) == 0 else { return [] }
    return ids
  }
  static func name(_ id: UInt32, _ key: UInt32) -> String? {
    let result = value(id, key, nil as Unmanaged<CFString>?)
    return result.flatMap { $0?.takeRetainedValue() as String? }
  }
  static func sources() -> [Endpoint] {
    list(kAudioHardwarePropertyProcessObjectList).compactMap { id in
      guard let pid = value(id, kAudioProcessPropertyPID, Int32(0)), pid > 0, pid != getpid(),
        let app = NSRunningApplication(processIdentifier: pid),
        let title = app.localizedName ?? name(id, kAudioProcessPropertyBundleID)
      else { return nil }
      let active = value(id, kAudioProcessPropertyIsRunningOutput, UInt32(0)) == 1
      guard active || title.localizedCaseInsensitiveContains("CouchSubs") else { return nil }
      return Endpoint(id: id, name: "\(title) · PID \(pid)", pid: pid, active: active)
    }.sorted { $0.name < $1.name }
  }
  static func selectOutput(_ id: UInt32, on engine: AVAudioEngine) throws {
    guard outputs().contains(where: { $0.id == id }), let unit = engine.outputNode.audioUnit
    else { throw Failure("Аудиовыход отключён. Выбери доступное устройство.") }
    var device = id
    try requireOK(
      AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &device, 4),
      "Не удалось выбрать выход")
    var size: UInt32 = 4
    try requireOK(
      AudioUnitGetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &device, &size),
      "Не удалось проверить выход")
    guard device == id else { throw Failure("macOS переключила выход. Выбери устройство ещё раз.") }
  }
  static func outputs() -> [Endpoint] {
    list(kAudioHardwarePropertyDevices).compactMap { id in
      var a = AudioObjectPropertyAddress(
        mSelector: kAudioDevicePropertyStreams, mScope: kAudioObjectPropertyScopeOutput, mElement: 0
      )
      var n: UInt32 = 0
      guard AudioObjectGetPropertyDataSize(id, &a, 0, nil, &n) == 0, n > 0,
        let title = name(id, kAudioObjectPropertyName)
      else { return nil }
      return Endpoint(id: id, name: title)
    }
  }
}

final class Tap {
  private var tap: UInt32 = 0, device: UInt32 = 0
  private var proc: AudioDeviceIOProcID?
  private let queue = DispatchQueue(label: "GameVoice.tap", qos: .userInteractive)
  func open(_ endpoint: Endpoint) throws -> AVAudioFormat {
    guard endpoint.pid != getpid(), endpoint.active,
      HAL.value(endpoint.id, kAudioProcessPropertyPID, Int32(0)) == endpoint.pid
    else { throw Failure("Нет активного звука у выбранного процесса") }
    let desc = CATapDescription(stereoMixdownOfProcesses: [endpoint.id])
    desc.isPrivate = true
    desc.muteBehavior = .mutedWhenTapped
    desc.name = "GameDub"
    try requireOK(AudioHardwareCreateProcessTap(desc, &tap), "Не удалось создать захват")
    guard var asbd = HAL.value(tap, kAudioTapPropertyFormat, AudioStreamBasicDescription()),
      let native = AVAudioFormat(streamDescription: &asbd),
      native.commonFormat == .pcmFormatFloat32,
      let format = AVAudioFormat(
        standardFormatWithSampleRate: native.sampleRate, channels: native.channelCount)
    else { throw Failure("Не поддерживается формат источника") }
    let settings: [String: Any] = [
      kAudioAggregateDeviceNameKey: "GameDub Private",
      kAudioAggregateDeviceUIDKey: UUID().uuidString,
      kAudioAggregateDeviceIsPrivateKey: true,
      kAudioAggregateDeviceTapAutoStartKey: true,
      kAudioAggregateDeviceTapListKey: [
        [kAudioSubTapUIDKey: desc.uuid.uuidString, kAudioSubTapDriftCompensationKey: true]
          as [String: Any]
      ],
    ]
    try requireOK(
      AudioHardwareCreateAggregateDevice(settings as CFDictionary, &device),
      "Не удалось подключить вход")
    return format
  }
  func start(_ format: AVAudioFormat, receive: @escaping (AVAudioPCMBuffer) -> Void) throws {
    let channels = Int(format.channelCount)
    try requireOK(
      AudioDeviceCreateIOProcIDWithBlock(&proc, device, queue) { _, input, _, _, _ in
        let buffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
        guard !buffers.isEmpty, buffers[0].mNumberChannels > 0 else { return }
        let n = Int(buffers[0].mDataByteSize) / (4 * Int(buffers[0].mNumberChannels))
        guard n > 0,
          let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(n)),
          let target = pcm.floatChannelData
        else { return }
        pcm.frameLength = AVAudioFrameCount(n)
        if buffers.count == 1 && Int(buffers[0].mNumberChannels) == channels,
          let src = buffers[0].mData?.assumingMemoryBound(to: Float.self)
        {
          for ch in 0..<channels {
            for i in 0..<n { target[ch][i] = src[i * channels + ch] }
          }
        } else {
          guard buffers.count == channels else { return }
          for ch in 0..<channels {
            guard let src = buffers[ch].mData, buffers[ch].mDataByteSize == n * 4 else { return }
            memcpy(target[ch], src, n * 4)
          }
        }
        receive(pcm)
      }, "Не удалось подключить обработчик")
    try requireOK(AudioDeviceStart(device, proc), "Проверь разрешение на запись системного аудио")
  }
  func close() {
    if let proc {
      AudioDeviceStop(device, proc)
      AudioDeviceDestroyIOProcID(device, proc)
      self.proc = nil
    }
    if device != 0 {
      AudioHardwareDestroyAggregateDevice(device)
      device = 0
    }
    if tap != 0 {
      AudioHardwareDestroyProcessTap(tap)
      tap = 0
    }
  }
  deinit { close() }
}
