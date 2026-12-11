import CoreLocation
import Foundation

/// Примерное местоположение для поиска и подсказок модели (только если включено в настройках).
@MainActor
final class Geo: NSObject, CLLocationManagerDelegate {
  static let shared = Geo()

  private let mgr = CLLocationManager()
  private(set) var info: GeoInfo?
  private var at = Date.distantPast
  private var pending = false

  override init() {
    super.init()
    mgr.delegate = self
    mgr.desiredAccuracy = kCLLocationAccuracyKilometer
  }

  func refresh() {
    guard Date().timeIntervalSince(at) > 300 else { return }
    switch mgr.authorizationStatus {
    case .notDetermined:
      pending = true
      mgr.requestWhenInUseAuthorization()
    case .authorizedWhenInUse, .authorizedAlways:
      mgr.requestLocation()
    default:
      break
    }
  }

  private func got(_ l: CLLocation) {
    at = Date()
    let keep = info
    info = GeoInfo(lat: l.coordinate.latitude, lon: l.coordinate.longitude,
                   city: keep?.city, region: keep?.region, country: keep?.country)
    CLGeocoder().reverseGeocodeLocation(l, preferredLocale: Locale(identifier: "ru_RU")) { marks, _ in
      guard let p = marks?.first else { return }
      let city = p.locality, region = p.administrativeArea, country = p.isoCountryCode
      DispatchQueue.main.async {
        MainActor.assumeIsolated {
          self.info?.city = city
          self.info?.region = region
          self.info?.country = country
        }
      }
    }
  }

  nonisolated func locationManager(_ m: CLLocationManager, didUpdateLocations locs: [CLLocation]) {
    guard let l = locs.last else { return }
    DispatchQueue.main.async { MainActor.assumeIsolated { self.got(l) } }
  }

  nonisolated func locationManager(_ m: CLLocationManager, didFailWithError error: Error) {
    NSLog("[Linza] location: \(error)")
  }

  nonisolated func locationManagerDidChangeAuthorization(_ m: CLLocationManager) {
    DispatchQueue.main.async {
      MainActor.assumeIsolated {
        let st = self.mgr.authorizationStatus
        if self.pending, st == .authorizedWhenInUse || st == .authorizedAlways {
          self.pending = false
          self.mgr.requestLocation()
        }
      }
    }
  }

  /// Строка для системного промпта.
  var promptLine: String? {
    guard let g = info else { return nil }
    var s = "Примерное местоположение пользователя: "
    if let c = g.city {
      s += c
      if let r = g.region, r != c { s += ", \(r)" }
      s += String(format: " (широта %.3f, долгота %.3f).", g.lat, g.lon)
    } else {
      s += String(format: "широта %.3f, долгота %.3f.", g.lat, g.lon)
    }
    return s
  }
}
