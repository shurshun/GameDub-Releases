import AVFoundation
import Accelerate

struct Clip: Codable {
  let bank, id: String
  let en, ru: Int
  func url(_ root: URL, _ english: Bool) -> URL {
    root.appendingPathComponent("\(english ? "en" : "ru")-wav/\(bank)/\(english ? en : ru).wav")
  }
  static func read(_ root: URL) throws -> [Clip] {
    try JSONDecoder().decode(
      [Clip].self, from: Data(contentsOf: root.appendingPathComponent("catalog.json")))
  }
}

// Integrate samples across each 8 kHz interval, preserving phase between input buffers.
struct Downmix {
  var sum: Float = 0
  var count = 0
  var phase = 0.0
  mutating func push(_ input: AVAudioPCMBuffer) -> [Float] {
    let channels = Int(input.format.channelCount)
    let rate = input.format.sampleRate
    guard let src = input.floatChannelData else { return [] }
    var result = [Float]()
    for i in 0..<Int(input.frameLength) {
      sum += channels == 1 ? src[0][i] : (src[0][i] + src[1][i]) * 0.5
      count += 1
      phase += 8000
      if phase >= rate {
        result.append(sum / Float(count))
        sum = 0
        count = 0
        phase -= rate
      }
    }
    return result
  }
}

final class Spectrum {
  private let fft = vDSP_create_fftsetup(9, FFTRadix(kFFTRadix2))!
  private let window = vDSP.window(
    ofType: Float.self, usingSequence: .hanningDenormalized, count: 512, isHalfWindow: false)
  deinit { vDSP_destroy_fftsetup(fft) }

  func power(_ samples: ArraySlice<Float>) -> [Float] {
    var re = vDSP.multiply(window, samples)
    var im = [Float](repeating: 0, count: 512)
    var power = [Float](repeating: 0, count: 224)
    re.withUnsafeMutableBufferPointer { r in
      im.withUnsafeMutableBufferPointer { i in
        var z = DSPSplitComplex(realp: r.baseAddress!, imagp: i.baseAddress!)
        vDSP_fft_zip(fft, &z, 1, 9, FFTDirection(FFT_FORWARD))
        vDSP_zvmags(&z, 1, &power, 1, 224)
      }
    }
    return power
  }
  func peaks(_ samples: ArraySlice<Float>) -> [Int] {
    let power = power(samples)
    let threshold = max(0.0005, (power.max() ?? 0) * 0.002)
    var candidates = [Int]()
    for k in 7..<221
    where power[k] > threshold && power[k] > power[k - 1] && power[k] >= power[k + 1] {
      candidates.append(k)
    }
    candidates.sort { power[$0] * Float($0) > power[$1] * Float($1) }
    return Array(candidates.prefix(3))
  }

  func scan(_ x: [Float], emit: (Int, Int) -> Void) {
    var history = [[Int]]()
    for i in stride(from: 0, through: x.count - 512, by: 160) {
      let p = peaks(x[i..<i + 512])
      let frame = history.count
      for lag in [4, 9] where frame >= lag {
        for a in history[frame - lag].prefix(3) {
          for b in p.prefix(3) where abs(a - b) > 2 {
            emit((lag == 4 ? 0 : 65536) | (a << 8) | b, frame)
          }
        }
      }
      history.append(p)
    }
  }
}

struct Hit {
  let index, votes, offset: Int
}
final class Matcher {
  var bank: BankIndex?
  private let prefix = PrefixSearch()
  private let lines = Landmarks()
  let movies = Landmarks(count: 32, width: 10000)
  var titles = [String]()
  var durations = [Double]()
  let analysis = DispatchQueue(label: "GameVoice.match", qos: .userInitiated)
  func add(_ samples: [Float], index: Int) {
    prefix.add(samples)
    lines.add(samples, index: index)
  }
  func save(_ url: URL) throws {
    try prefix.save(url.appendingPathExtension("starts"))
    try lines.save(url)
  }
  func load(_ url: URL, count: Int? = nil) throws {
    try prefix.load(url.appendingPathExtension("starts"), count: count)
    try lines.load(url, count: count)
    let root = url.deletingLastPathComponent()
    if FileManager.default.fileExists(atPath: root.appendingPathComponent("movies.idx").path) {
      titles = try JSONDecoder().decode([String].self, from: Data(contentsOf: root.appendingPathComponent("movies.json")))
      guard !titles.isEmpty, titles.count <= 32768, titles.allSatisfy({ $0.range(of:"^[a-zA-Z0-9_-]+$",options:.regularExpression) != nil }) else { throw CocoaError(.fileReadCorruptFile) }
      try movies.load(root.appendingPathComponent("movies.idx"),count:titles.count)
    }
    if count != nil || !titles.isEmpty {
      durations = try JSONDecoder().decode([Double].self, from: Data(contentsOf: root.appendingPathComponent("durations.json")))
    }
  }
  func dialogues(_ samples:[Float], full:Bool, prepare:((Int)->Void)? = nil) -> [Hit] {
    if let bank { return full ? bank.dialogues(samples) : [] }
    var hits = [Hit]()
    if let first = find(samples,full:full,prepare:prepare) { hits.append(first) }
    if full && samples.count >= 4800 && hits.isEmpty {
      for hit in lines.overlap where !hits.contains(where:{ $0.index == hit.index }) {
        hits.append(hit)
      }
    }
    return hits
  }
  func find(_ samples: [Float], full: Bool = true, prepare: ((Int) -> Void)? = nil) -> Hit? {
    if let bank { return full ? bank.find(samples) : nil }
    lines.overlap = []
    if let hit = prefix.find(samples, early: true, prepare: prepare) { return hit }
    if let hit = prefix.find(samples) { return hit }
    if full && samples.count >= 4800 { return lines.find(samples) }
    // Probe just the most recent audio between full scans. Keep offsets relative to the whole window.
    guard samples.count >= 3200 else { return nil }
    let tail = samples.suffix(3840)
    guard let h = lines.find(Array(tail)), h.votes >= 42, h.offset <= 65 else { return nil }
    return Hit(index:h.index, votes:h.votes, offset:h.offset - (samples.count-tail.count)/160)
  }
}

final class Landmarks {
  let fft = Spectrum()
  private let width: Int
  private var scores: [UInt16]
  init(count: Int = 1600, width: Int = 9000) {
    self.width = width
    scores = [UInt16](repeating: 0, count: count * width)
  }
  var buckets = [[Int32]](repeating: [], count: 131072)
  func add(_ samples: [Float], index: Int) {
    fft.scan(samples) { key, frame in
      if buckets[key].count < 401 {
        buckets[key].append(Int32(truncatingIfNeeded:index << 16 | frame))
      }
    }
  }
  func save(_ url: URL) throws {
    var words = [Int32]()
    for bucket in buckets {
      let n = bucket.count > 400 ? 0 : bucket.count
      words.append(Int32(n))
      if n > 0 { words += bucket }
    }
    try words.withUnsafeBytes { try Data($0).write(to: url, options: .atomic) }
  }
  func load(_ url: URL, count: Int? = nil) throws {
    let bytes = try Data(contentsOf: url)
    guard bytes.count % 4 == 0 else { throw CocoaError(.fileReadCorruptFile) }
    if let count { scores = [UInt16](repeating:0,count:count * width) }
    try bytes.withUnsafeBytes { raw in
      let words = raw.bindMemory(to: Int32.self)
      var j = 0
      for k in buckets.indices {
        guard j < words.count else { throw CocoaError(.fileReadCorruptFile) }
        let n = Int(words[j])
        j += 1
        guard (0...400).contains(n), j + n <= words.count else {
          throw CocoaError(.fileReadCorruptFile)
        }
        let group = words[j..<j+n]
        guard group.allSatisfy({ Int(UInt32(bitPattern:$0) >> 16) < scores.count / width && Int($0 & 65535) + 513 < width }) else { throw CocoaError(.fileReadCorruptFile) }
        buckets[k] = Array(group)
        j += n
      }
      guard j == words.count else { throw CocoaError(.fileReadCorruptFile) }
    }
  }
  var overlap = [Hit]()
  // One score per clip and alignment. Reuse storage on the serial analysis queue.
  func find(_ samples: [Float], following: (index: Int, offset: Int)? = nil) -> Hit? {
    var strong = [Int]()
    var touched = [Int]()
    fft.scan(samples) { key, frame in
      for pos in buckets[key] {
        let k = Int(UInt32(bitPattern:pos) >> 16) * width + Int(pos & 65535) - frame + 512
        guard k > 0, k < scores.count - 1 else { continue }
        if scores[k] == 0 { touched.append(k) }
        if scores[k] < UInt16.max { scores[k] += 1 }
        if scores[k] == 5 { strong.append(k) }
      }
    }
    var best = 0
    var winner = 0
    var second = 0
    var leaders = [Int:Hit]()
    var continuation: Hit?
    for k in strong {
      let score = Int(scores[k]) + Int(scores[k - 1]) + Int(scores[k + 1])
      if following == nil && score >= 70 && score > (leaders[k/width]?.votes ?? 0) {
        leaders[k/width] = Hit(index:k/width,votes:score,offset:k%width-512)
      }
      // Once locked, verify just the expected edit and time. Repeated sounds
      // elsewhere in the movie can tie this score during quiet passages.
      if let following, k / width == following.index,
         abs(k % width - 512 - following.offset) <= 4,
         score >= 70, score > (continuation?.votes ?? 0) {
        continuation = Hit(index: following.index, votes: score, offset: k % width - 512)
      }
      if score > best {
        if abs(k - winner) > 3 { second = best }
        winner = k
        best = score
      } else if abs(k - winner) > 3 {
        second = max(second, score)
      }
    }
    for k in touched { scores[k] = 0 }
    overlap = leaders.count == 2 && best < second * 2 ? leaders.values.sorted { $0.votes > $1.votes } : []
    if let continuation { return continuation }
    guard best >= 28, best >= second * 2 else { return nil }
    return Hit(index: winner / width, votes: best, offset: (winner % width) - 512)
  }
}

// Select short reference windows by spectral shape, then confirm sample alignment.
// The compact 8 kHz prefixes and the original landmark index use the same clip order.
private final class PrefixSearch {
  static let length = 1792  // 224 ms
  static let span = 16000
  static let hop = 320
  private let spectrum = Spectrum()
  private var references = [Float]()
  private var features = [Float]()
  private var offsets = [Int]()
  private var similarity = [Float]()
  private let width = 100
  private static let earlyLength = 1152  // Three 64 ms spectra, 40 ms apart.
  private var earlyFeatures = [Float]()
  private var earlyOffsets = [Int]()

  func add(_ samples: [Float]) {
    let part = samples.prefix(Self.span)
    references += part
    references += repeatElement(0, count: Self.span - part.count)
  }

  func save(_ url: URL) throws {
    try references.withUnsafeBytes { try Data($0).write(to: url, options: .atomic) }
  }
  func load(_ url: URL, count: Int? = nil) throws {
    let data = try Data(contentsOf: url)
    if let count, data.count != count * Self.span * 4 { throw CocoaError(.fileReadCorruptFile) }
    guard !data.isEmpty, data.count % (Self.span * 4) == 0 else {
      throw CocoaError(.fileReadCorruptFile)
    }
    references = data.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
    guard references.allSatisfy({ $0.isFinite && abs($0) <= 16 }) else { throw CocoaError(.fileReadCorruptFile) }
    features.removeAll()
    offsets.removeAll()
    earlyFeatures.removeAll()
    earlyOffsets.removeAll()
    for p in stride(from: 0, to: references.count, by: Self.span) {
      // Reuse the decoded starts from format 1, without changing packs on disk.
      for j in stride(from: p, through: p + 12000, by: Self.hop) {
        if let f = describe(references[j..<j + Self.earlyLength], frames: 3) {
          earlyFeatures += f
          earlyOffsets.append(j)
        }
      }
      for j in stride(from: p, through: p + Self.span - Self.length, by: Self.hop) {
        if let f = describe(references[j..<j + Self.length]) {
          features += f
          offsets.append(j)
        }
      }
    }
    similarity = [Float](repeating: 0, count: max(offsets.count, earlyOffsets.count))
  }

  private func describe(_ x: ArraySlice<Float>, frames: Int = 5) -> [Float]? {
    var f = [Float]()
    f.reserveCapacity(width)
    for t in 0..<frames {
      let start = x.startIndex + t * Self.hop
      let bins = spectrum.power(x[start..<start + 512])
      var base = 6
      for band in 0..<20 {
        let end = base + 3 + band / 2
        let power = vDSP.sum(bins[base..<end])
        f.append(sqrt(power))
        base = end
      }
    }
    let norm = sqrt(vDSP.sumOfSquares(f))
    guard norm > 0.2 else { return nil }
    return vDSP.divide(f, norm)
  }

  func find(_ samples: [Float], confirming: Bool = false, early: Bool = false,
            prepare: ((Int) -> Void)? = nil) -> Hit? {
    let length = early ? Self.earlyLength : Self.length
    let offsets = early ? earlyOffsets : self.offsets
    let features = early ? earlyFeatures : self.features
    let width = early ? 60 : self.width
    guard samples.count >= length, !offsets.isEmpty,
      let f = describe(samples.suffix(length), frames: early ? 3 : 5)
    else { return nil }
    vDSP_mmul(features, 1, f, 1, &similarity, 1, vDSP_Length(offsets.count), 1, vDSP_Length(width))
    // The scratch buffer is shared, so exclude the previous pass’s unused tail.
    if offsets.count < similarity.count {
      similarity.withUnsafeMutableBufferPointer { ptr in
        vDSP_vclr(ptr.baseAddress! + offsets.count, 1, vDSP_Length(ptr.count - offsets.count))
      }
    }
    let query = Array(samples.suffix(length))
    let energy = vDSP.sumOfSquares(query)
    var best: Float = 0
    var other: Float = 0
    var winner = -1
    var alignment = 0
    var corr = [Float](repeating: 0, count: Self.hop + 1)
    for rank in 0..<12 {
      let (idx, score) = vDSP.indexOfMaximum(similarity)
      guard score > 0.66 else { break }
      // Shared radio static has many nearly identical references.
      if early && rank == 11 && score > 0.90 { return nil }
      let pos = offsets[Int(idx)]
      similarity[Int(idx)] = 0
      let clip = pos / Self.span
      let start = max(clip * Self.span, pos - Self.hop / 2)
      let end = min((clip + 1) * Self.span - length, pos + Self.hop / 2)
      let count = end - start + 1
      references.withUnsafeBufferPointer { b in
        vDSP_conv(
          b.baseAddress! + start, 1, query, 1, &corr, 1, vDSP_Length(count),
          vDSP_Length(length))
      }
      // Normalize every lag before picking the strongest one. A louder neighbour
      // can otherwise hide the competing match for a shared recording.
      var refEnergy = Double(vDSP.sumOfSquares(references[start..<start + length]))
      var value: Float = 0
      var location = start
      for lag in 0..<count {
        if lag > 0 {
          let outgoing = Double(references[start + lag - 1])
          let incoming = Double(references[start + lag - 1 + length])
          refEnergy += incoming * incoming - outgoing * outgoing
        }
        let normalized = corr[lag] / sqrt(max(1e-12, energy * Float(refEnergy)))
        if normalized > value {
          value = normalized
          location = start + lag
        }
      }
      if value > best {
        if clip != winner { other = best }
        best = value
        winner = clip
        alignment = location - clip * Self.span
      } else if clip != winner {
        other = max(other, value)
      }
    }
    if early && best > 0.72 && best - other > 0.12 { prepare?(winner) }
    guard best > (early ? 0.96 : 0.82), best - other > (early ? 0.22 : 0.18) else { return nil }
    // A shared effect or a single peak must not decide which line is played.
    let base = winner * Self.span + alignment
    let quarter = length / 4
    for j in stride(from: 0, to: length, by: quarter) {
      let part = query[j..<j + quarter]
      let ref = references[base + j..<base + j + quarter]
      let norm = sqrt(vDSP.sumOfSquares(part) * vDSP.sumOfSquares(ref))
      guard vDSP.dot(part, ref) > max(0.0001, (early ? 0.68 : 0.52) * norm) else { return nil }
    }
    if !early && !confirming && samples.count >= length + Self.hop && alignment >= Self.hop {
      guard
        let prior = find(Array(samples.dropLast(Self.hop).suffix(length)), confirming: true),
        prior.index == winner, abs(prior.offset * 160 + Self.hop - alignment) <= 100
      else { return nil }
    }
    // A short excerpt can also occur inside a different, longer recording.
    let previous = min(length, alignment, samples.count - length)
    if previous >= length / 2 {
      let before = samples.dropLast(length).suffix(previous)
      let ref = references[base - previous..<base]
      let norm = sqrt(vDSP.sumOfSquares(before) * vDSP.sumOfSquares(ref))
      if norm > 0.01 && vDSP.dot(before, ref) < 0.32 * norm { return nil }
    }
    return Hit(
      index: winner, votes: Int(best * 100),
      offset: Int((Double(alignment + length - samples.count) / 160).rounded()))
  }
}

// A film has a different edit from its isolated dialogue. Follow the source clock
// across quiet passages and release the mix if the timeline stops advancing.
struct MovieTracker {
  enum Action {
    case dialogue, hold, begin(String, Double), release
  }
  private var candidate: (id: Int, origin: Int, end: Int)?
  private var locked = false
  private var lockedAt = 0
  private(set) var latest: Hit?

  mutating func update(_ matcher: Matcher, _ window: [Float], end: Int, full: Bool) -> Action {
    guard full, !matcher.titles.isEmpty else { return locked ? .hold : .dialogue }
    let expected = locked ? candidate.map { ($0.id, (end - window.count - $0.origin) / 160) } : nil
    latest = matcher.movies.find(window, following: expected)
    // WebRTC can suppress several seconds of background audio. Allow a longer
    // gap only on an established timeline while the input still carries sound.
    let established = locked && end - lockedAt >= 5 * 8000
    let timeout = established && vDSP.maximumMagnitude(window) > 0.001 ? 4 * 8000 : 2 * 8000
    if let h = latest, h.votes >= 70, matcher.titles.indices.contains(h.index) {
      let origin = end - window.count - h.offset * 160
      // Check the first full scan crossing the timeout before releasing the movie.
      if let previous = candidate, previous.id == h.index,
         abs(origin - previous.origin) <= 640,
         end - previous.end <= (locked ? timeout + 960 : 2400) {
        candidate = (h.index, previous.origin, end)
        if locked { return .hold }
        locked = true
        lockedAt = end
        return .begin(matcher.titles[h.index], Double(end - origin) / 8000)
      }
      if !locked { candidate = (h.index, origin, end) }
    }
    if locked, let previous = candidate, end - previous.end > timeout {
      locked = false
      candidate = nil
      return .release
    }
    return locked ? .hold : .dialogue
  }
}

// Resolve only known catalog entries. Unlisted dialogue keeps the standard track.
struct DialoguePack {
  var compressed: URL?
  let tracks: [String:URL]
  init(tracks: [String:URL]) { self.tracks = tracks }
  init(folder: URL, catalog: [Clip]) throws {
    let list = try JSONDecoder().decode([Clip].self, from: Data(contentsOf:folder.appendingPathComponent("pack.json")))
    var files = [String:URL]()
    for item in list {
      guard let clip = catalog.first(where: { $0.id == item.id && $0.bank == item.bank &&
        $0.en == item.en && $0.ru == item.ru }), files[item.id] == nil else {
        throw Failure("Пакет не соответствует каталогу или содержит повторы")
      }
      let url = clip.url(folder,false)
      guard let file = try? AVAudioFile(forReading:url), file.length > 0 else {
        throw Failure("Нет звука для " + item.id)
      }
      files[item.id] = url
    }
    guard !files.isEmpty else { throw Failure("Пустой пакет озвучки") }
    tracks = files
  }
}

// Format 2: use sparse triples of spectral peaks and verify candidates against
// the original frame sequence. No score matrix proportional to catalogue size.
final class BankIndex {
  static let bins = 1 << 24
  static let limit = 512
  static let frameMask = 16383
  static func frames(_ x:[Float], _ fft:Spectrum) -> [UInt32] {
    var result = [UInt32]()
    guard x.count >= 512 else { return [] }
    for j in stride(from:0,through:x.count-512,by:160) {
      var word: UInt32 = 0
      for (i,p) in fft.peaks(x[j..<j+512]).enumerated() { word |= UInt32(p) << (8*i) }
      result.append(word)
    }
    return result
  }
  static func triples(_ seq:ArraySlice<UInt32>, query:Bool, _ emit:(Int,Int)->Void) {
    let n = query ? 3 : 2
    for j in stride(from:9,to:seq.count,by:query ? 1 : 2) {
      let p = j + seq.startIndex
      for i in 0..<n {
        let a = Int(seq[p-9] >> (8*i)) & 255
        if a == 0 { break }
        for k in 0..<n {
          let b = Int(seq[p-4] >> (8*k)) & 255
          if b == 0 { break }
          if a == b { continue }
          for l in 0..<n {
            let c = Int(seq[p] >> (8*l)) & 255
            if c == 0 { break }
            if b != c && a != c { emit((a<<16)|(b<<8)|c,j) }
          }
        }
      }
    }
  }
  private let data: Data
  private let starts: [Int]
  private let refs: Int
  private let postings: Int
  private let playable: Int
  private var originalFrames = [UInt32:[UInt32]]()
  private let fft = Spectrum()
  init(_ url:URL,count:Int,playable:Int) throws {
    self.playable = playable
    let d = try Data(contentsOf:url,options:.alwaysMapped)
    let bad = CocoaError(.fileReadCorruptFile)
    guard d.count % 4 == 0, d.count/4 > count+Self.bins+4 else { throw bad }
    let (s,r,p) = try d.withUnsafeBytes { raw -> ([Int],Int,Int) in
      let w = raw.bindMemory(to:UInt32.self)
      guard w[0] == 0x32424447, Int(w[1]) == count else { throw bad }
      let s = w[2..<(3+count)].map(Int.init)
      let r = count+4+Self.bins
      let p = r+s[count]
      guard s[0]==0, p <= w.count else { throw bad }
      for i in 0..<count {
        guard (0...16384).contains(s[i+1]-s[i]) else { throw bad }
      }
      let b = count+3
      guard w[b]==0, Int(w[b+Self.bins]) == w.count-p else { throw bad }
      for i in b..<(r-1) {
        guard w[i+1]>=w[i], w[i+1]-w[i]<=Self.limit else { throw bad }
      }
      return (s,r,p)
    }
    data=d; starts=s; refs=r; postings=p
    // Common cross-frame triples are pruned from the main index. Keep an
    // independent lookup for sustained sounds, grouped by within-frame peaks.
    d.withUnsafeBytes { raw in
      let w=raw.bindMemory(to:UInt32.self)
      for id in playable..<count {
        for j in s[id]..<s[id+1] {
          let key=Self.chord(w[r+j])
          if key != 0 { originalFrames[key,default:[]].append(UInt32((id<<14)|(j-s[id]))) }
        }
      }
    }
  }
  private static func chord(_ word:UInt32) -> UInt32 {
    let a=word&255, b=(word>>8)&255, c=(word>>16)&255
    guard c>0 else { return 0 }
    let lo=min(a,b,c), hi=max(a,b,c)
    return lo | ((a+b+c-lo-hi)<<8) | (hi<<16)
  }
  private func originalMatches(_ q:[UInt32], threshold:Int) -> Bool {
    var votes=[Int:Int]()
    for (j,word) in q.enumerated() {
      guard let positions=originalFrames[Self.chord(word)], positions.count<=2048 else { continue }
      for v in positions {
        let key=(Int(v>>14)<<16) | (Int(v&16383)+512-j)
        votes[key,default:0]+=1
      }
    }
    return data.withUnsafeBytes { raw in
      let w=raw.bindMemory(to:UInt32.self)
      for (key,n) in votes where n>=3 {
        let id=key>>16, start=starts[id], end=starts[id+1]
        let anchor=start+(key&65535)-512
        var score=0
        for j in q.indices where anchor+j>=start && anchor+j<end {
          score+=Self.matches(q[j],w[refs+anchor+j])
        }
        if score>=threshold { return true }
      }
      return false
    }
  }
  private static func matches(_ query:UInt32,_ ref:UInt32) -> Int {
    var n=0
    for shift in [0,8,16] {
      let a=(query>>shift)&255
      if a != 0 && (a == ref&255 || a == (ref>>8)&255 || a == (ref>>16)&255) { n+=1 }
    }
    return n
  }
  func find(_ x:[Float]) -> Hit? { dialogues(x).first }
  func dialogues(_ x:[Float]) -> [Hit] {
    let q = Self.frames(x,fft)
    return search(q).compactMap { checked($0,q,x) }
  }
  private func checked(_ hit:Hit,_ q:[UInt32],_ x:[Float]) -> Hit? {
    guard hit.index < playable else { return nil }
    // Playback always starts at the beginning. Reject stale cues before preemption.
    guard x.count + hit.offset * 160 <= 5 * 8000 else { return nil }
    // A sustained background tone can accumulate many votes for a line.
    // Count distinct shared frequencies only for the winner, never promote a runner-up.
    let diverse = data.withUnsafeBytes { raw -> Bool in
      let w = raw.bindMemory(to: UInt32.self)
      let start = starts[hit.index], end = starts[hit.index+1]
      var bins = Set<UInt32>()
      for j in q.indices {
        let pos = start + hit.offset + j
        guard pos >= start, pos < end else { continue }
        let ref = w[refs+pos]
        for shift in [0,8,16] {
          let a = (q[j] >> shift) & 255
          if a != 0 && (a == ref&255 || a == (ref>>8)&255 || a == (ref>>16)&255) {
            bins.insert(a)
          }
        }
        if bins.count >= 10 { return true }
      }
      return false
    }
    guard diverse else { return nil }
    // The same sound may straddle the 20 ms frame grid. Before playing, check
    // the other half-step for a clearer original-only match.
    if !originalFrames.isEmpty {
      let threshold=hit.votes-7
      if originalMatches(q,threshold:threshold) ||
         originalMatches(Self.frames(Array(x.dropFirst(80)),fft),threshold:threshold) { return nil }
    }
    return hit
  }
  private func search(_ q:[UInt32]) -> [Hit] {
    guard q.count>=18 else { return [] }
    return data.withUnsafeBytes { raw -> [Hit] in
      let w = raw.bindMemory(to:UInt32.self)
      let b = starts.count+2
      var votes = [Int:Int]()
      Self.triples(q[...],query:true) { key,j in
        let lo = Int(w[b+key]), hi = Int(w[b+key+1])
        for k in lo..<hi {
          let v = Int(w[postings+k])
          let id = v >> 14
          guard id < starts.count-1 else { continue }
          let offset = (v & Self.frameMask)-j
          let bucket = (id<<16) | (offset+512)
          votes[bucket,default:0] += 1
        }
      }
      var candidates = [Int:Hit]()
      for (key,n) in votes where n>=4 {
        let id = key>>16, offset = (key&65535)-512
        let start = starts[id], end = starts[id+1]
        var score = 0, good = 0, active = 0
        for j in q.indices {
          let p = start+j+offset
          if p<start || p>=end || w[refs+p]==0 { continue }
          active+=1
          let ref = w[refs+p]
          let matches = Self.matches(q[j],ref)
          score += matches
          if matches>=2 { good+=1 }
        }
        guard good>=9, score>=30, score*10>=active*8 else { continue }
        if score > (candidates[id]?.votes ?? 0) {
          candidates[id] = Hit(index:id,votes:score,offset:offset)
        }
      }
      let ranked = candidates.values.sorted { $0.votes > $1.votes }
      guard let first = ranked.first, first.index < playable, first.votes >= 38 else { return [] }
      guard ranked.count > 1 else { return [first] }
      let second = ranked[1]
      let single = first.votes >= second.votes+8 ? [first] : []
      guard second.index < playable, second.votes >= 38,
            ranked.count < 3 || second.votes >= ranked[2].votes+8 else { return single }
      // Each speaker must explain peaks the other recording cannot explain.
      func reference(_ hit:Hit,_ j:Int) -> UInt32 {
        let p = starts[hit.index]+j+hit.offset
        return p >= starts[hit.index] && p < starts[hit.index+1] ? w[refs+p] : 0
      }
      var left = 0, right = 0
      for j in q.indices {
        let a = reference(first,j), b = reference(second,j)
        for shift in [0,8,16] {
          let bin = (q[j]>>shift)&255
          let diff = Self.matches(bin,a)-Self.matches(bin,b)
          if diff > 0 { left+=1 }
          if diff < 0 { right+=1 }
        }
      }
      return min(left,right) >= 24 ? [first,second] : single
    }
  }
}
