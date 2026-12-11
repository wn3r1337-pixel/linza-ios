import Foundation
import UIKit
#if canImport(MWDATCore)
import MWDATCamera
import MWDATCore
#endif

/// Камера очков через Meta Wearables Device Access Toolkit.
@MainActor
final class Glasses: ObservableObject {
  @Published private(set) var registered = false
  @Published private(set) var statusText = "Не подключено к Meta AI"
  @Published private(set) var deviceCount = 0
  @Published private(set) var busy = false
  @Published var message: String?

  private(set) static var configured = false
  private(set) static var configureError = ""

  static func configureSDK() {
    #if canImport(MWDATCore)
    do {
      try Wearables.configure()
      configured = true
    } catch {
      configured = false
      configureError = error.localizedDescription
      NSLog("[Linza] Wearables.configure: \(error)")
    }
    #endif
  }

  var available: Bool { Self.configured }

  #if canImport(MWDATCore)
  private var session: DeviceSession?
  private var idleStop: Task<Void, Never>?
  // Селектор живёт всё время: он узнаёт об очках из devicesStream не сразу.
  private var selector: AutoDeviceSelector?
  #endif
  @Published var deviceReady = false

  init() {
    #if canImport(MWDATCore)
    guard Self.configured else {
      statusText = "SDK очков не запустился: \(Self.configureError)"
      return
    }
    let w = Wearables.shared
    apply(w.registrationState)
    deviceCount = w.devices.count
    Task { [weak self] in
      for await st in w.registrationStateStream() { self?.apply(st) }
    }
    Task { [weak self] in
      for await d in w.devicesStream() { self?.deviceCount = d.count }
    }
    let sel = AutoDeviceSelector(wearables: w)
    selector = sel
    deviceReady = sel.activeDevice != nil
    Task { [weak self] in
      for await id in sel.activeDeviceStream() { self?.deviceReady = id != nil }
    }
    #else
    statusText = "Камера очков недоступна в этой сборке"
    #endif
  }

  #if canImport(MWDATCore)
  private func apply(_ st: RegistrationState) {
    registered = st == .registered
    switch st {
    case .registered: statusText = "Подключено к Meta AI"
    case .registering: statusText = "Подключаю… подтверди в приложении Meta AI"
    case .available: statusText = "Не подключено к Meta AI"
    case .unavailable: statusText = "Meta AI недоступно: установи приложение и включи режим разработчика"
    }
  }
  #endif

  // MARK: Регистрация

  func register() {
    #if canImport(MWDATCore)
    guard available else { message = statusText; return }
    Task {
      do { try await Wearables.shared.startRegistration() } catch { self.message = error.localizedDescription }
    }
    #endif
  }

  func unregister() {
    #if canImport(MWDATCore)
    guard available else { return }
    stopSession()
    Task {
      do { try await Wearables.shared.startUnregistration() } catch { self.message = error.localizedDescription }
    }
    #endif
  }

  func handle(_ url: URL) {
    #if canImport(MWDATCore)
    guard available,
          let c = URLComponents(url: url, resolvingAgainstBaseURL: false),
          c.queryItems?.contains(where: { $0.name == "metaWearablesAction" }) == true else { return }
    Task {
      do { _ = try await Wearables.shared.handleUrl(url) } catch { self.message = error.localizedDescription }
    }
    #endif
  }

  /// Что SDK знает об очках: для поиска причин, почему камера недоступна.
  func diagnostics() async -> String {
    #if canImport(MWDATCore)
    guard Self.configured else { return "SDK не запущен: \(Self.configureError)" }
    let w = Wearables.shared
    var lines = ["Регистрация: \(w.registrationState)"]
    let cam = (try? await w.checkPermissionStatus(.camera)).map { "\($0)" } ?? "ошибка проверки"
    lines.append("Доступ к камере: \(cam)")
    lines.append("Активные очки: \(selector?.activeDevice != nil ? "есть" : "нет")")
    if w.devices.isEmpty { lines.append("Очков в списке SDK нет") }
    for id in w.devices {
      guard let d = w.deviceForIdentifier(id) else { lines.append("\(id): нет данных"); continue }
      lines.append("""
      \(d.nameOrId()) (\(d.deviceType()))
      связь: \(d.linkState)
      совместимость: \(d.compatibility().displayString)
      надеты: \(d.donState), дужки: \(d.hingeState)
      батарея: \(d.batteryLevel.map { "\($0)%" } ?? "?"), нагрев: \(d.thermalLevel)
      """)
    }
    return lines.joined(separator: "\n")
    #else
    return "Камера очков недоступна в этой сборке"
    #endif
  }

  /// Запрашивает доступ к камере (открывает Meta AI). Вызывать только с открытым приложением.
  func requestCameraPermission() async -> Bool {
    #if canImport(MWDATCore)
    guard available else { return false }
    do {
      if try await Wearables.shared.checkPermissionStatus(.camera) == .granted { return true }
      let r = try await Wearables.shared.requestPermission(.camera)
      if r != .granted { message = "Доступ к камере очков не выдан" }
      return r == .granted
    } catch {
      message = error.localizedDescription
      return false
    }
    #else
    return false
    #endif
  }

  // MARK: Фото

  /// Делает снимок камерой очков и возвращает JPEG (уменьшенный для модели).
  func capturePhoto(appActive: Bool) async throws -> Data {
    #if canImport(MWDATCore)
    guard available else { throw AppError(statusText) }
    guard registered else {
      throw AppError("Камера очков не подключена: в настройках Линзы нажми «Подключить к Meta AI».")
    }
    busy = true
    defer { busy = false }
    idleStop?.cancel()

    let w = Wearables.shared
    let status = try await w.checkPermissionStatus(.camera)
    if status != .granted {
      guard appActive else { throw AppError("Нет доступа к камере очков. Открой Линзу и выдай доступ в настройках.") }
      guard try await w.requestPermission(.camera) == .granted else { throw AppError("Доступ к камере очков не выдан") }
    }

    let s = try await ensureSession()
    let config = StreamConfiguration(videoCodec: .raw, resolution: .medium, frameRate: 15)
    guard let camera = try s.addCamera(config: config) else { throw AppError("Не удалось включить камеру очков") }
    defer {
      camera.stop()
      // Сразу закрываем сессию: пока она открыта, iPhone сидит в Wi-Fi очков без интернета,
      // и распознавание речи и запрос к модели не проходят.
      stopSession()
    }
    let raw = try await shoot(camera.stream)
    return ImagePrep.prepare(raw) ?? raw
    #else
    throw AppError("Камера очков недоступна в этой сборке")
    #endif
  }

  #if canImport(MWDATCore)
  private func ensureSession() async throws -> DeviceSession {
    if let s = session {
      if s.state == .started { return s }
      s.stop()
      session = nil
    }
    let w = Wearables.shared
    let sel = selector ?? AutoDeviceSelector(wearables: w)
    selector = sel
    if sel.activeDevice == nil {
      // Ждём до 8 с, пока очки станут доступны (надеты, дужки открыты).
      let found = await withTaskGroup(of: Bool.self) { g -> Bool in
        g.addTask {
          for await id in sel.activeDeviceStream() where id != nil { return true }
          return false
        }
        g.addTask {
          try? await Task.sleep(nanoseconds: 8_000_000_000)
          return false
        }
        let r = await g.next() ?? false
        g.cancelAll()
        return r
      }
      guard found else {
        throw AppError("Очки не готовы: наденьте их, откройте дужки и проверьте, что они подключены к телефону. В Meta AI → App info → Developer mode должна быть завершена установка (Install).")
      }
    }
    let s = try w.createSession(deviceSelector: sel)
    let states = s.stateStream()
    try s.start()
    session = s
    let ok = await withTaskGroup(of: Bool.self) { g -> Bool in
      g.addTask {
        for await st in states {
          if st == .started { return true }
          if st == .stopped { return false }
        }
        return false
      }
      g.addTask {
        try? await Task.sleep(nanoseconds: 15_000_000_000)
        return false
      }
      let r = await g.next() ?? false
      g.cancelAll()
      return r
    }
    guard ok, s.state == .started else {
      s.stop()
      session = nil
      throw AppError("Очки не ответили. Проверь, что они включены, надеты и подключены к Meta AI.")
    }
    return s
  }

  private enum CamEvent {
    case state(StreamState)
    case photo(Data)
    case error(String)
    case timeout(Int)
  }

  private final class FrameBox: @unchecked Sendable {
    private let lock = NSLock()
    private var frame: VideoFrame?
    func set(_ f: VideoFrame) { lock.lock(); frame = f; lock.unlock() }
    func get() -> VideoFrame? { lock.lock(); defer { lock.unlock() }; return frame }
  }

  private func shoot(_ stream: MWDATCamera.Stream) async throws -> Data {
    let bag = ListenerTokenBag()
    defer { bag.clear() }
    let (events, ec) = AsyncStream<CamEvent>.makeStream()
    let frames = FrameBox()
    stream.statePublisher.listen { _ = ec.yield(.state($0)) }.store(in: bag)
    stream.photoDataPublisher.listen { _ = ec.yield(.photo($0.data)) }.store(in: bag)
    stream.errorPublisher.listen { _ = ec.yield(.error($0.localizedDescription)) }.store(in: bag)
    stream.videoFramePublisher.listen { frames.set($0) }.store(in: bag)

    var timer: Task<Void, Never>?
    var tick = 0
    func arm(_ seconds: Double) {
      timer?.cancel()
      tick += 1
      let t = tick
      timer = Task {
        try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
        if !Task.isCancelled { _ = ec.yield(.timeout(t)) }
      }
    }
    defer {
      timer?.cancel()
      ec.finish()
    }

    stream.start()
    arm(20)
    var capturing = false
    for await ev in events {
      switch ev {
      case .state(let st):
        if st == .streaming && !capturing {
          capturing = true
          try? await Task.sleep(nanoseconds: 400_000_000)   // дать экспозиции устояться
          if stream.capturePhoto(format: .jpeg) {
            arm(10)
          } else if let img = frames.get()?.makeUIImage(), let d = img.jpegData(compressionQuality: 0.85) {
            return d
          } else {
            arm(3)
          }
        } else if st == .stopped && capturing {
          if let img = frames.get()?.makeUIImage(), let d = img.jpegData(compressionQuality: 0.85) { return d }
          throw AppError("Камера очков остановилась")
        }
      case .photo(let d):
        return d
      case .error(let m):
        if capturing, let img = frames.get()?.makeUIImage(), let d = img.jpegData(compressionQuality: 0.85) { return d }
        throw AppError("Камера очков: \(m)")
      case .timeout(let t):
        guard t == tick else { continue }
        if let img = frames.get()?.makeUIImage(), let d = img.jpegData(compressionQuality: 0.85) { return d }
        throw AppError(capturing ? "Очки не прислали снимок" : "Камера очков не включилась. Очки должны быть надеты и раскрыты.")
      }
    }
    throw AppError("Камера очков не ответила")
  }

  private func scheduleIdleStop() {
    idleStop?.cancel()
    idleStop = Task { [weak self] in
      try? await Task.sleep(nanoseconds: 90_000_000_000)
      guard !Task.isCancelled else { return }
      self?.stopSession()
    }
  }
  #endif

  func stopSession() {
    #if canImport(MWDATCore)
    idleStop?.cancel()
    session?.stop()
    session = nil
    #endif
  }
}

// MARK: - Подготовка снимков

enum ImagePrep {
  /// Уменьшает снимок до 1280 пикселей по длинной стороне и пережимает в JPEG.
  static func prepare(_ data: Data, maxSide: CGFloat = 1280) -> Data? {
    guard let img = UIImage(data: data) else { return nil }
    let size = img.size
    let scale = min(1, maxSide / max(size.width, size.height))
    let target = CGSize(width: (size.width * scale).rounded(), height: (size.height * scale).rounded())
    let format = UIGraphicsImageRendererFormat()
    format.scale = 1
    let out = UIGraphicsImageRenderer(size: target, format: format).image { _ in
      img.draw(in: CGRect(origin: .zero, size: target))
    }
    return out.jpegData(compressionQuality: 0.8)
  }
}
