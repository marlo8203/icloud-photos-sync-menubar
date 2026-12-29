import Foundation
import Photos

/// Reads (never changes) the System Photo Library with PhotoKit, for `matchLibrary`.
public enum PhotosLibraryReader {
    /// True when this process may read the library already. Does NOT ask the user (a command line tool has no
    /// permission prompt of its own).
    public static func mayRead() -> Bool {
        let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        return status == .authorized
    }

    /// The library photos whose date is close to the date of an iCloud photo: the only ones a match can be among.
    /// A fetch per iCloud photo keeps this fast also in a large library.
    public static func candidates(near icloud: [ICloudAsset], tolerance: Int64 = 120) -> [LibraryAsset] {
        var found: [String: LibraryAsset] = [:]
        for asset in icloud where asset.date > 0 {
            let options = PHFetchOptions()
            options.includeHiddenAssets = true
            options.predicate = NSPredicate(
                format: "creationDate >= %@ AND creationDate <= %@",
                Date(timeIntervalSince1970: TimeInterval(asset.date - tolerance)) as NSDate,
                Date(timeIntervalSince1970: TimeInterval(asset.date + tolerance)) as NSDate)
            PHAsset.fetchAssets(with: options).enumerateObjects { item, _, _ in
                if found[item.localIdentifier] == nil { found[item.localIdentifier] = describe(item) }
            }
        }
        return Array(found.values)
    }

    static func describe(_ item: PHAsset) -> LibraryAsset {
        let resources = PHAssetResource.assetResources(for: item).map { resource -> LibraryResource in
            // `fileSize` is not documented, but every PHAssetResource has it
            var size: Int64?
            if resource.responds(to: NSSelectorFromString("fileSize")),
               let number = resource.value(forKey: "fileSize") as? NSNumber { size = number.int64Value }
            return LibraryResource(name: resource.originalFilename, size: size)
        }
        return LibraryAsset(localId: item.localIdentifier, resources: resources,
                            created: Int64(item.creationDate?.timeIntervalSince1970 ?? 0), isHidden: item.isHidden)
    }
}
