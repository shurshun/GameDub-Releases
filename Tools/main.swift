import AVFoundation
import Accelerate

let root = URL(fileURLWithPath: ".local")
let clips = try Clip.read(root)
func read(_ c: Clip, _ en: Bool) throws -> [Float] {
  let f = try AVAudioFile(forReading: c.url(root, en))
  let buffer = AVAudioPCMBuffer(
    pcmFormat: f.processingFormat, frameCapacity: AVAudioFrameCount(f.length))!
  try f.read(into: buffer)
  var mono = Downmix()
  return mono.push(buffer)
}
let matcher = Matcher()
let url = root.appendingPathComponent("voices.idx")
if !CommandLine.arguments.contains("--check") {
  for (i, c) in clips.enumerated() {
    matcher.add(try read(c, true), index: i)
  }
  try matcher.save(url)
}
try matcher.load(url)
let live = CommandLine.arguments.contains("--stream")
let first = live ? 1920 : 5600
let step = live ? 320 : 1600
let window = live ? 9600 : 8000
var total = 0
var correct = 0
var wrong = 0
var russian = 0
var identical = 0
var empty = 0
var seed: UInt64 = 42
var times = [Int]()
for (i, c) in clips.enumerated() {
  let x = try read(c, true)
  let y = try read(c, false)
  if x == y { identical += 1 }
  if y.isEmpty || vDSP.maximumMagnitude(y) < 0.001 { empty += 1 }
  guard let start = x.firstIndex(where: { abs($0) > 0.012 }), start + 5600 < x.count else {
    continue
  }
  total += 1
  let a = Array(x[start..<min(x.count, start + 16000)])
  let noise = vDSP.rootMeanSquare(a) * 0.86
  let mix = a.map { value -> Float in
    seed = seed &* 6_364_136_223_846_793_005 &+ 1
    return value + noise * (Float(seed >> 40) / 8_388_608 - 1)
  }
  for n in stride(from: first, through: min(mix.count, 15200), by: step) {
    if let hit = matcher.find(Array(mix[max(0, n - window)..<n]), full: !live || n % 960 == 0) {
      if hit.index == i {
        correct += 1
        times.append(n / 8)
      } else {
        wrong += 1
        print("wrong match", c.id, clips[hit.index].id, n / 8)
      }
      if ["vo_0_planedive", "vo_R_1_At_PickUpRadio", "vo_R_1_At_LeaveSphere"].contains(c.id) {
        print(c.id, x.count / 8, y.count / 8, n / 8, clips[hit.index].id, hit.votes)
      }
      break
    }
  }
  if let j = y.firstIndex(where: { abs($0) > 0.012 }),
    matcher.find(Array(y.dropFirst(j).prefix(8000))) != nil
  {
    russian += 1
  }
}
times.sort()
print(
  "tested", total, "correct", correct, "wrong", wrong, "ru hits", russian, "identical", identical,
  "empty", empty, "median ms", times.isEmpty ? 0 : times[times.count / 2], "p90 ms",
  times.isEmpty ? 0 : times[times.count * 9 / 10], "by 500ms", times.filter { $0 <= 500 }.count)
