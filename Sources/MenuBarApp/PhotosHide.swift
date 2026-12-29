import AppKit
import MenuBarCore
import Photos

/// Hides photos in the Photos library (and unhides them) with PhotoKit: `PHAssetChangeRequest.isHidden`.
/// Nothing is deleted; a hidden photo moves to Photos' "Hidden" album and can be unhidden there at any time.
/// PhotoKit only sees the System Photo Library. Photos are found like in `PhotosDelete`: by original file name
/// and date.
enum PhotosHide {
    enum Outcome {
        case changed(count: Int, notInPhotos: Int, items: [TrashCandidate])
        case denied
        case failed(String)
    }

    /// The same for photos found in the library by `matchLibrary`; `count` is how many were changed.
    static func setHidden(_ hidden: Bool, localIdentifiers: [String]) async -> Outcome {
        guard await PHPhotoLibrary.requestAuthorization(for: .readWrite) == .authorized else { return .denied }
        let assets = PhotosDelete.fetch(localIdentifiers)
        let todo = assets.filter { $0.isHidden != hidden }
        if !todo.isEmpty {
            do {
                try await PHPhotoLibrary.shared().performChanges {
                    for asset in todo { PHAssetChangeRequest(for: asset).isHidden = hidden }
                }
            } catch { return .failed(error.localizedDescription) }
        }
        return .changed(count: todo.count, notInPhotos: localIdentifiers.count - assets.count, items: [])
    }

    static func setHidden(_ hidden: Bool, _ items: [TrashCandidate]) async -> Outcome {
        guard await PHPhotoLibrary.requestAuthorization(for: .readWrite) == .authorized else { return .denied }
        let (assets, matched, missing) = await Task.detached(priority: .userInitiated) {
            () -> ([PHAsset], [TrashCandidate], Int) in
            var assets: [PHAsset] = []
            var matched: [TrashCandidate] = []
            var missing = 0
            for item in items where !isSidecar(item.path) {
                let found = PhotosDelete.assetsNamed(item.name, around: TimeInterval(item.createdUnix))
                if found.isEmpty { missing += 1 } else { assets += found; matched.append(item) }
            }
            return (assets, matched, missing)
        }.value
        // what already is in the wanted state needs no change (and is counted as done)
        let todo = assets.filter { $0.isHidden != hidden }
        if !todo.isEmpty {
            do {
                try await PHPhotoLibrary.shared().performChanges {
                    for asset in todo { PHAssetChangeRequest(for: asset).isHidden = hidden }
                }
            } catch {
                return .failed(error.localizedDescription)
            }
        }
        return .changed(count: todo.count, notInPhotos: missing, items: matched)
    }
}
