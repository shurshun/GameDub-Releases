import AVFoundation

@main struct TranslationPCMTest {
  static func main() throws {
    let library = URL(fileURLWithPath: CommandLine.arguments[1])
    let clips = try Clip.read(library)
    for clip in clips {
      let file = try AVAudioFile(forReading: clip.url(library, true))
      precondition(file.length > 0)
    }
    print("Readable English files:", clips.count)
    for number in [89,90,109,121,137] {
      for name in ["en-wav/1/\(number).wav", "\(number).wav"] {
        let file = try AVAudioFile(forReading: library.appendingPathComponent(name))
        let f = file.processingFormat
        let converter = try TranslationPCM(f)
        let input = AVAudioPCMBuffer(pcmFormat: f, frameCapacity: AVAudioFrameCount(f.sampleRate * 0.04))!
        var total = 0, blocks = 0
        var peak: Float = 0
        func inspect(_ data: Data) throws {
          let b = try TranslationPCM.decode(data)
          precondition(data.count <= 9600 && data.count == Int(b.frameLength)*2)
          let samples = UnsafeBufferPointer(start:b.floatChannelData![0], count:Int(b.frameLength))
          for x in samples { peak = max(abs(x),peak) }
          total += Int(b.frameLength)
          blocks += 1
        }
        while file.framePosition < file.length {
          try file.read(into: input, frameCount: input.frameCapacity)
          try converter.convert(input) { chunk in
            precondition(chunk.count == 9600)
            try inspect(chunk)
          }
        }
        try converter.convert(nil, emit:inspect)
        let drift = Double(total)-Double(file.length)*24000/f.sampleRate
        print(name, blocks, "frames", total, "drift", drift, "peak", peak)
        guard abs(drift) < 3, peak > 0.01 else { throw Failure("PCM duration/peak") }
      }
    }
    let stereo = AVAudioFormat(standardFormatWithSampleRate:48000,channels:2)!
    let c = try TranslationPCM(stereo)
    let b = AVAudioPCMBuffer(pcmFormat:stereo,frameCapacity:480)!
    b.frameLength = 480
    for i in 0..<480 {
      b.floatChannelData![0][i] = 0
      b.floatChannelData![1][i] = -0.5
    }
    var result = Data()
    for _ in 0..<100 { try c.convert(b) { result.append($0) } }
    try c.convert(nil) { result.append($0) }
    let decoded = try TranslationPCM.decode(result)
    let sample = withExtendedLifetime(decoded) { decoded.floatChannelData![0][12000] }
    print("WebRTC 1s", result.count, sample)
    precondition(result.count == 48000 && abs(sample + 0.25) < 0.001)
    do { _ = try TranslationPCM.decode(Data([0])); fatalError("odd PCM accepted") } catch is Failure {}
  }
}
