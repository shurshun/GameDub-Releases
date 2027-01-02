import SwiftUI
import UniformTypeIdentifiers
import CryptoKit

extension Model {
  private var type: UTType { UTType(exportedAs:"local.gamedub.pack",conformingTo:.package) }

  func choosePackage() {
    let panel = NSOpenPanel()
    panel.allowedContentTypes = [type]
    panel.treatsFilePackagesAsDirectories = false
    panel.prompt = "Установить"
    if panel.runModal() == .OK, let url = panel.url { installPackage(url) }
  }

  func installPackage(_ url: URL) {
    guard url.isFileURL, url.pathExtension.lowercased() == PackTransfer.suffix else { return }
    guard !running, !busy, transfer == nil else {
      let alert = NSAlert()
      alert.messageText = "Заверши текущий сеанс или перенос и снова открой пакет."
      alert.runModal()
      return
    }
    if loading { pendingPack = url; return }
    do {
      let pack = try GamePack(url)
      let alert = NSAlert()
      if let icon = pack.icon { alert.icon = NSImage(cgImage:icon,size:NSSize(width:64,height:64)) }
      alert.messageText = "Установить озвучку «\(pack.info.game)»?"
      alert.informativeText = [pack.info.author,pack.info.project?.host].compactMap { $0 }.joined(separator:" · ") + "\n" + "\(pack.title)\n\(pack.info.count) реплик. Устанавливай пакеты только из доверенных источников."
      alert.addButton(withTitle:"Установить")
      alert.addButton(withTitle:"Отмена")
      guard alert.runModal() == .alertFirstButtonReturn else { return }
      let home = try FileManager.default.url(for:.applicationSupportDirectory,in:.userDomainMask,
                                             appropriateFor:nil,create:true).appendingPathComponent("GameDub/Packs")
      try FileManager.default.createDirectory(at:home,withIntermediateDirectories:true)
      let receipt = try GamePack.checked(pack.folder,"GameDub-SHA256.json",max:48*1024*1024)
      let sums = try JSONDecoder().decode([String:Data].self,from:Data(contentsOf:receipt))
      let encoder = JSONEncoder()
      encoder.outputFormatting = [.sortedKeys]
      let id = SHA256.hash(data:try encoder.encode(sums)).map { String(format:"%02x",$0) }.joined()
      let destination = home.appendingPathComponent(id)
      if FileManager.default.fileExists(atPath:destination.path) {
        select(try GamePack(destination))
        return
      }
      transferPackage(url,destination,installing:true)
    } catch { status = error.localizedDescription }
  }

  func exportPackage() {
    guard let current else { return }
    let panel = NSSavePanel()
    panel.allowedContentTypes = [type]
    panel.nameFieldStringValue = (current.info.game + " - " + current.info.edition)
      .replacingOccurrences(of:"/",with:"-").replacingOccurrences(of:":",with:"-") + ".gamedubpack"
    panel.prompt = "Экспортировать"
    panel.message = "Включает оригинальные образцы для тестов. Выбери новое имя."
    guard panel.runModal() == .OK, let url = panel.url else { return }
    transferPackage(current.folder,url,installing:false)
  }

  private func transferPackage(_ from: URL, _ to: URL, installing: Bool) {
    guard !loading, !running, !busy else { return }
    loading = true
    let label = installing ? "Установка" : "Экспорт"
    status = label + "…"
    let job = Task.detached(priority:.userInitiated) { [weak self] in
      try PackTransfer.copy(from:from,to:to,installing:installing) { [weak self] value in
        DispatchQueue.main.async { [weak self] in
          if let self, self.transfer != nil { self.status = "\(label) · \(value)%" }
        }
      }
    }
    transfer = job
    Task {
      let result = await job.result
      transfer = nil
      loading = false
      switch result {
      case .success(let pack):
        if installing {
          select(pack)
          let voices=VoiceManager.shared
          if pack.info.requiresVoiceModel && !voices.available && !voices.busy,let store=voices.store {
            let dialog=NSAlert()
            dialog.messageText="Дикторы для "+pack.info.game
            dialog.informativeText=(pack.info.narrators ?? []).map(\.name).joined(separator:", ")+"\nVoxCPM2 · "+VoiceManager.bytes(store.catalog.bytes)+". Готовые реплики уже работают. Управление загрузкой — Настройки → Модели."
            dialog.addButton(withTitle:voices.old==nil ? "Скачать и установить":"Использовать найденную модель")
            dialog.addButton(withTitle:"Позже")
            if dialog.runModal() == .alertFirstButtonReturn { voices.run(source:voices.old) }
          }
        }
        else {
          status = "Пакет готов · " + pack.info.game
          NSWorkspace.shared.activateFileViewerSelecting([pack.folder])
        }
      case .failure(let error):
        status = error is CancellationError ? "Перенос отменён" : error.localizedDescription
      }
    }
  }
}
