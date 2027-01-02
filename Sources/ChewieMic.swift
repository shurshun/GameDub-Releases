import AVFoundation
import CoreAudio

// Bind capture to one device without opening the Bluetooth default input first.
final class ChewieMic: NSObject, AVCaptureAudioDataOutputSampleBufferDelegate {
  static func devices() -> [AVCaptureDevice] {
    AVCaptureDevice.DiscoverySession(deviceTypes:[.microphone],mediaType:.audio,position:.unspecified).devices
  }
  static func bluetooth(_ device: AVCaptureDevice) -> Bool {
    device.transportType == Int32(kAudioDeviceTransportTypeBluetooth) ||
      device.transportType == Int32(kAudioDeviceTransportTypeBluetoothLE)
  }
  static func preferred(_ devices:[AVCaptureDevice]) -> AVCaptureDevice? {
    devices.first { $0.transportType == Int32(kAudioDeviceTransportTypeBuiltIn) }
      ?? devices.first { $0.uniqueID == AVCaptureDevice.default(for:.audio)?.uniqueID }
  }
  private let capture = AVCaptureSession()
  private let control = DispatchQueue(label:"GameDub.microphone.control")
  private let samples = DispatchQueue(label:"GameDub.microphone.samples")
  var receive: ((Data)->Void)?
  func start(_ device:AVCaptureDevice) async throws {
    try await withCheckedThrowingContinuation { (done:CheckedContinuation<Void,Error>) in
      control.async { [self] in
        do {
          let input = try AVCaptureDeviceInput(device:device)
          let output = AVCaptureAudioDataOutput()
          // Request native samples. Convert on the capture queue after inspecting the actual format.
          guard capture.canAddInput(input) else { throw Failure("Микрофон недоступен") }
          capture.addInput(input)
          guard capture.canAddOutput(output) else { throw Failure("Нет входного звука") }
          capture.addOutput(output)
          output.setSampleBufferDelegate(self,queue:samples)
          capture.startRunning()
          guard capture.isRunning else { throw Failure("Не удалось включить микрофон") }
          done.resume()
        } catch { done.resume(throwing:error) }
      }
    }
  }
  func stop() { control.async { [self] in capture.stopRunning() } }
  private var converter: AVAudioConverter?
  private let target = AVAudioFormat(commonFormat:.pcmFormatInt16,sampleRate:16000,channels:1,interleaved:true)!
  func captureOutput(_ output:AVCaptureOutput,didOutput buffer:CMSampleBuffer,from connection:AVCaptureConnection) {
    guard let desc = CMSampleBufferGetFormatDescription(buffer) else { return }
    let format = AVAudioFormat(cmAudioFormatDescription:desc)
    guard format.sampleRate > 0, format.channelCount > 0 else { return }
    let n = CMSampleBufferGetNumSamples(buffer)
    guard n > 0, let input = AVAudioPCMBuffer(pcmFormat:format, frameCapacity:AVAudioFrameCount(n)) else { return }
    input.frameLength = input.frameCapacity
    guard CMSampleBufferCopyPCMDataIntoAudioBufferList(buffer,at:0,frameCount:Int32(n),into:input.mutableAudioBufferList) == noErr else { return }
    if converter?.inputFormat != format {
      converter = AVAudioConverter(from:format,to:target)
      converter?.downmix = true
    }
    guard let converter,
          let pcm = AVAudioPCMBuffer(pcmFormat:target,frameCapacity:AVAudioFrameCount(256 + ceil(Double(n)*16000/format.sampleRate))) else { return }
    var sent = false
    var error: NSError?
    let result = converter.convert(to:pcm,error:&error) { _,status in
      if sent { status.pointee = .noDataNow; return nil }
      sent = true
      status.pointee = .haveData
      return input
    }
    guard result != .error, pcm.frameLength > 0, let ptr = pcm.int16ChannelData?[0] else { return }
    receive?(Data(bytes:ptr,count:Int(pcm.frameLength)*2))
  }
}
