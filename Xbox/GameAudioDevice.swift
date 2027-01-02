import AVFoundation
import WebRTC

// WebRTC requires all calls to getPlayoutData on the same thread. No hardware
// device here. Xbox is receive-only. Game Assist captures its own microphone.
final class GameAudioDevice: NSObject, RTCAudioDevice, @unchecked Sendable {
  static let format = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 2)!
  let deliver: (AVAudioPCMBuffer) -> Void
  private var delegate: RTCAudioDeviceDelegate?
  private let wake = DispatchSemaphore(value: 0)
  private let finished = DispatchGroup()
  private(set) var isPlaying = false
  private(set) var isPlayoutInitialized = false
  var isInitialized: Bool { delegate != nil }
  let deviceInputSampleRate = 48000.0, deviceOutputSampleRate = 48000.0
  let inputIOBufferDuration = 0.01, outputIOBufferDuration = 0.01
  let inputLatency = 0.0, outputLatency = 0.0
  let inputNumberOfChannels = 1, outputNumberOfChannels = 2
  let isRecordingInitialized = false, isRecording = false
  func initializeRecording() -> Bool { true }
  func startRecording() -> Bool { true }
  func stopRecording() -> Bool { true }

  init(_ deliver: @escaping (AVAudioPCMBuffer) -> Void) { self.deliver = deliver }
  func initialize(with delegate: RTCAudioDeviceDelegate) -> Bool {
    self.delegate = delegate
    return true
  }
  func initializePlayout() -> Bool {
    isPlayoutInitialized = true
    return true
  }
  func terminateDevice() -> Bool {
    _ = stopPlayout()
    isPlayoutInitialized = false
    delegate = nil
    return true
  }
  func startPlayout() -> Bool {
    guard !isPlaying else { return true }
    guard let pull = delegate?.getPlayoutData else { return false }
    isPlaying = true
    finished.enter()
    let thread = Thread { [self] in
      defer { finished.leave() }
      var pcm = [Int16](repeating: 0, count: 960)
      var next = DispatchTime.now()
      var time = AudioTimeStamp()
      time.mFlags = [.sampleTimeValid, .hostTimeValid]
      repeat {
        time.mHostTime = mach_absolute_time()
        autoreleasepool {
          pcm.withUnsafeMutableBytes { data in
            var flags = AudioUnitRenderActionFlags()
            var list = AudioBufferList(
              mNumberBuffers: 1,
              mBuffers: AudioBuffer(
                mNumberChannels: 2, mDataByteSize: 1920, mData: data.baseAddress))
            guard pull(&flags, &time, 0, 480, &list) == noErr,
              let source = list.mBuffers.mData, list.mBuffers.mDataByteSize >= 1920,
              let out = AVAudioPCMBuffer(pcmFormat: Self.format, frameCapacity: 480)
            else { return }
            out.frameLength = 480
            let input = source.assumingMemoryBound(to: Int16.self)
            let channels = out.floatChannelData!
            for i in 0..<480 {
              channels[0][i] = Float(input[2 * i]) / 32768
              channels[1][i] = Float(input[2 * i + 1]) / 32768
            }
            deliver(out)
          }
        }
        time.mSampleTime += 480
        next = next + .milliseconds(10)
        // Keep the absolute 10 ms cadence through short scheduling delays.
        // Limit catch-up to the live queue's capacity after a longer stall.
        let now = DispatchTime.now()
        if next + .milliseconds(60) < now { next = now }
      } while wake.wait(timeout: next) == .timedOut
    }
    thread.qualityOfService = .userInteractive
    thread.start()
    return true
  }
  func stopPlayout() -> Bool {
    if isPlaying {
      isPlaying = false
      wake.signal()
      finished.wait()
      delegate?.notifyAudioOutputInterrupted()
    }
    return true
  }
}
