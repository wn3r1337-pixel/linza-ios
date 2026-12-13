import Foundation

/// Режет долгую запись с микрофона на куски для распознавания. Работает на звуковой очереди микрофона.
final class ChunkRecorder {
  /// Кусок звука и его частота; приходит на звуковую очередь.
  var onChunk: (([Float], Double, Bool) -> Void)?

  private let seconds: Double
  private var buf: [Float] = []
  private var rate: Double = 16000
  private var sum2: Double = 0

  init(seconds: Double = 50) {
    self.seconds = seconds
    buf.reserveCapacity(Int(48000 * seconds))
  }

  func feed(_ f: [Float], sr: Double) {
    if sr != rate, !buf.isEmpty { flush() }
    rate = sr
    buf.append(contentsOf: f)
    for x in f { sum2 += Double(x * x) }
    if Double(buf.count) >= seconds * sr { flush() }
  }

  /// Отдаёт накопленное. Тихие куски помечаются, чтобы не тратить распознавание на тишину.
  func flush() {
    guard !buf.isEmpty else { return }
    let rms = sqrt(sum2 / Double(buf.count))
    let chunk = buf
    let sr = rate
    buf = []
    buf.reserveCapacity(Int(sr * seconds))
    sum2 = 0
    onChunk?(chunk, sr, rms > 0.0015 && Double(chunk.count) > sr * 1.5)
  }
}

/// Состояние идущей записи конспекта (для экрана).
struct LectureState: Equatable {
  var started = Date()
  var parts: [String] = []
  var pending = 0
  var text: String { parts.filter { !$0.isEmpty }.joined(separator: " ") }
}
