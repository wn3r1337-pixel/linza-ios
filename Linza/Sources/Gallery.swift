import Photos
import UIKit

/// Следит за галереей: когда в неё попадает новое фото (например, снятое кнопкой очков
/// и импортированное приложением Meta AI), отдаёт его в Линзу.
@MainActor
final class GalleryWatcher: NSObject, PHPhotoLibraryChangeObserver {
  var onNewPhoto: ((Data) -> Void)?
  private var started = false
  private var images: PHFetchResult<PHAsset>?

  /// Запрашивает доступ к галерее (нужно открытое приложение) и начинает следить.
  @discardableResult
  func start() async -> Bool {
    if started { return true }
    var st = PHPhotoLibrary.authorizationStatus(for: .readWrite)
    if st == .notDetermined { st = await PHPhotoLibrary.requestAuthorization(for: .readWrite) }
    guard st == .authorized || st == .limited else { return false }
    let o = PHFetchOptions()
    o.predicate = NSPredicate(format: "mediaType == %d", PHAssetMediaType.image.rawValue)
    images = PHAsset.fetchAssets(with: o)
    PHPhotoLibrary.shared().register(self)
    started = true
    return true
  }

  func stop() {
    guard started else { return }
    PHPhotoLibrary.shared().unregisterChangeObserver(self)
    images = nil
    started = false
  }

  nonisolated func photoLibraryDidChange(_ change: PHChange) {
    Task { @MainActor in self.handle(change) }
  }

  private func handle(_ change: PHChange) {
    guard let fr = images, let det = change.changeDetails(for: fr) else { return }
    images = det.fetchResultAfterChanges
    // Только свежие снимки: старые фото, которые докачались из iCloud, не берём. Скриншоты тоже.
    let fresh = det.insertedObjects.filter { a in
      !a.mediaSubtypes.contains(.photoScreenshot)
        && (a.creationDate.map { Date().timeIntervalSince($0) < 30 * 60 } ?? true)
    }
    guard let a = fresh.max(by: { ($0.creationDate ?? .distantPast) < ($1.creationDate ?? .distantPast) }) else { return }
    let o = PHImageRequestOptions()
    o.deliveryMode = .highQualityFormat
    o.isNetworkAccessAllowed = true
    o.version = .current
    PHImageManager.default().requestImageDataAndOrientation(for: a, options: o) { [weak self] data, _, _, _ in
      guard let data else { return }
      Task { @MainActor in self?.onNewPhoto?(data) }
    }
  }
}
