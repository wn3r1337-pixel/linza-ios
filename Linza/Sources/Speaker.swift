import Foundation

/// Очередь озвучки: режет поток ответа на фразы, заранее загружает облачный голос и говорит по порядку.
@MainActor
final class Speaker {
  private final class Item {
    let text: String
    var audio: Task<Result<Data, Error>, Never>?
    init(_ text: String) { self.text = text }
  }

  var onStart: (() -> Void)?
  var onWarn: ((Error) -> Void)?
  /// Языки, между которыми выбирать голос iPhone (переводчик); пусто — любой.
  var langs: [String] = []

  private let clip = ClipPlayer()
  private let voice = SystemVoice()
  private var gen = 0
  private var items: [Item] = []
  private var inputDone = true
  private var buffer = ""
  private var engine: TTSMode = .system
  private var snap: Snap?
  private var started = false
  private var warned = false
  private var finished = true
  private var waiter: CheckedContinuation<Void, Never>?
  private var doneWaiters: [CheckedContinuation<Void, Never>] = []

  var isActive: Bool { !finished }

  func begin(_ engine: TTSMode, snap: Snap) {
    stop()
    self.engine = engine
    self.snap = snap
    items = []
    inputDone = false
    buffer = ""
    started = false
    warned = false
    finished = false
    let g = gen
    Task { await self.loop(g) }
  }

  func feed(_ t: String) {
    buffer += t
    while true {
      let i = SpeechText.splitAt(buffer)
      if i <= 0 { break }
      let ns = buffer as NSString
      push(ns.substring(to: i))
      buffer = ns.substring(from: i)
    }
  }

  func finish() {
    if !buffer.trimmed.isEmpty { push(buffer) }
    buffer = ""
    inputDone = true
    poke()
  }

  /// Ждёт, пока всё сказанное прозвучит (или озвучку остановят).
  func waitDone() async {
    if finished { return }
    await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in doneWaiters.append(c) }
  }

  func stop() {
    gen += 1
    for it in items { it.audio?.cancel() }
    items = []
    inputDone = true
    buffer = ""
    clip.stop()
    voice.stop()
    poke()
    markDone()
  }

  private func push(_ raw: String) {
    let text = SpeechText.speakable(raw)
    guard !text.isEmpty else { return }
    let it = Item(text)
    if engine != .system, let snap {
      let eng = engine
      it.audio = Task { () -> Result<Data, Error> in
        do { return .success(try await TTS.fetch(eng, text: text, snap: snap)) } catch { return .failure(error) }
      }
    }
    items.append(it)
    poke()
  }

  private func poke() {
    let w = waiter
    waiter = nil
    w?.resume()
  }

  private func markDone() {
    finished = true
    let ws = doneWaiters
    doneWaiters = []
    for w in ws { w.resume() }
  }

  private func loop(_ g: Int) async {
    while g == gen {
      if items.isEmpty {
        if inputDone { break }
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in waiter = c }
        continue
      }
      let it = items.removeFirst()
      if !started {
        started = true
        onStart?()
      }
      if let task = it.audio {
        let r = await task.value
        if g != gen { break }
        switch r {
        case .success(let data):
          await clip.play(data)
          continue
        case .failure(let e):
          if !isCancel(e) && !warned {
            warned = true
            onWarn?(e)
          }
        }
      }
      if g != gen { break }
      await voice.say(it.text, rate: snap?.s.ttsRate ?? 1, voiceId: snap?.s.ttsVoiceSystem ?? "", langs: langs)
    }
    if g == gen { markDone() }
  }
}
