import Foundation

// A single local model stays warm between turns. Never execute files from game packs.
@MainActor final class GameSpeaker {

  private var process:Process?
  private var input:FileHandle?
  private var reader:Task<Void,Never>?
  private var idle:Task<Void,Never>?
  private var pending:AsyncThrowingStream<Data,Error>.Continuation?
  var installed:Bool {VoiceManager.shared.available && VoiceRuntime.present}
  func stop() {
    idle?.cancel()
    reader?.cancel()
    reader = nil
    pending?.finish(throwing:CancellationError())
    pending = nil
    try? input?.close()
    input = nil
    if let process,process.isRunning { process.terminate() }
    process = nil
  }
  func warm() throws {
    if process?.isRunning == true { return }
    stop()
    guard installed,let home=VoiceManager.shared.store?.folder,let script = Bundle.main.url(forResource:"game_voice",withExtension:"py") else {
      throw Failure("Установи VoxCPM2 в настройках «Модели».")
    }
    let p = Process(), incoming = Pipe(), outgoing = Pipe()
    p.executableURL = VoiceRuntime.interpreter
    p.arguments = ["-I","-B","-u",script.path]
    p.currentDirectoryURL = home
    p.environment = ["HOME":NSHomeDirectory(),"PATH":"/usr/bin:/bin","TMPDIR":NSTemporaryDirectory(),
                     "HF_HUB_OFFLINE":"1","TRANSFORMERS_OFFLINE":"1","TOKENIZERS_PARALLELISM":"false"]
    p.standardInput = incoming
    p.standardOutput = outgoing
    p.standardError = FileHandle.nullDevice
    try p.run()
    process = p
    input = incoming.fileHandleForWriting
    reader = Task.detached { [weak self] in
      do {
        for try await line in outgoing.fileHandleForReading.bytes.lines {
          guard !Task.isCancelled else { return }
          if let msg = try? JSONDecoder().decode(Message.self,from:Data(line.utf8)) {
            await self?.receive(msg,from:p)
          }
        }
      } catch {}
      await self?.ended(p)
    }
    expire()
  }
  private struct Message:Decodable,Sendable {
    var pcm:Data?
    var done:Bool?
    var error:String?
  }
  private func receive(_ msg:Message,from p:Process) {
    guard p === process else { return }
    if let data = msg.pcm { pending?.yield(data) }
    else if msg.done == true { pending?.finish() }
    else if msg.error != nil { pending?.finish(throwing:Failure("Не удалось синтезировать речь на Mac")) }
  }
  private func ended(_ p:Process) {
    guard p === process else { return }
    pending?.finish(throwing:Failure("Локальный синтезатор остановился"))
    stop()
  }
  private func expire() {
    idle?.cancel()
    idle = Task { [weak self] in
      try? await Task.sleep(for:.seconds(120))
      if !Task.isCancelled { self?.stop() }
    }
  }
  func say(_ text:String, voice:GamePack.Narrator, folder:URL, play:(Data)throws->Void) async throws {
    try Task.checkCancellation()
    guard pending == nil else { throw Failure("Локальный голос занят") }
    try warm()
    guard let input,let p=process else { throw Failure("Нет связи с локальным голосом") }
    idle?.cancel()
    let (stream,sink) = AsyncThrowingStream<Data,Error>.makeStream()
    pending = sink
    let timeout = Task {
      try? await Task.sleep(for:.seconds(100))
      if !Task.isCancelled { sink.finish(throwing:Failure("Локальный голос не ответил вовремя")) }
    }
    defer {
      timeout.cancel()
      if process === p { pending = nil; expire() }
    }
    do {
      var fields:[String:Any]=["text":String(text.prefix(600)),"style":voice.style,"dry":voice.dry ?? 0]
      if voice.reference {
        fields["reference"]=try GamePack.checked(folder,voice.path,max:4000000).path
      }
      var job=try JSONSerialization.data(withJSONObject:fields)

      job.append(10)
      try input.write(contentsOf:job)
      for try await data in stream {
        try Task.checkCancellation()
        try play(data)
      }
      try Task.checkCancellation()
    } catch {
      if process === p { stop() }
      throw error
    }
  }
}
