import Foundation
import Photos

// Deletions made on the Mac that the trash of Photos no longer shows: PhotoKit's persistent change history reports
// the deleted asset (by local identifier only), so a small index of the photos that came from the download
// folder (local identifier → name, size, date) is kept to say which photo it was.

/// A photo of the Photos library that belongs to a downloaded file.
public struct KnownAsset: Codable, Equatable {
    public let name: String
    public let size: Int64
    public let created: Int64
    public init(name: String, size: Int64, created: Int64) { self.name = name; self.size = size; self.created = created }
}

public struct AssetIndex: Codable, Equatable {
    public var assets: [String: KnownAsset] = [:]
    public init() {}
}

/// What one look at the change history found: photos inserted (with what they are) and local identifiers deleted.
public struct HistoryDelta {
    public var inserted: [(localId: String, asset: KnownAsset?)]
    public var deleted: [String]
    public init(inserted: [(localId: String, asset: KnownAsset?)], deleted: [String]) { self.inserted = inserted; self.deleted = deleted }
}

/// Applies a delta to the index and returns the known photos that were deleted. Inserts are applied first, so a
/// photo that was added and deleted between two looks is still reported. A deleted photo that is not in the index
/// (not one of ours) is ignored.
public func applyHistory(index: inout AssetIndex, delta: HistoryDelta) -> [KnownAsset] {
    for entry in delta.inserted { if let asset = entry.asset { index.assets[entry.localId] = asset } }
    var gone: [KnownAsset] = []
    for id in delta.deleted {
        if let asset = index.assets.removeValue(forKey: id) { gone.append(asset) }
    }
    return gone
}

/// A photo the user deleted permanently on the Mac (reported by the change history), kept until it is handled.
public struct MacDeleted: Codable, Equatable {
    public let name: String
    public let size: Int64
    public let created: Int64
    /// when the app saw the deletion (Unix)
    public let at: Double
    public var id7: String? { goneID7(fileName: name) }
    public init(name: String, size: Int64, created: Int64, at: Double) { self.name = name; self.size = size; self.created = created; self.at = at }
    public var trashCandidate: TrashCandidate { TrashCandidate(name: name, size: size, createdUnix: created, trashedUnix: 0, path: "") }
}

/// How long a Mac deletion is remembered (iCloud keeps a deleted photo about 30 days).
public let macDeletedKeepDays: Double = 35

public func recordMacDeleted(_ log: inout [MacDeleted], assets: [KnownAsset], now: Double) {
    for asset in assets where !log.contains(where: { $0.name == asset.name && $0.size == asset.size && $0.created == asset.created }) {
        log.append(MacDeleted(name: asset.name, size: asset.size, created: asset.created, at: now))
    }
    log.removeAll { now - $0.at > macDeletedKeepDays * 86400 }
}

/// Photos to purge from iCloud for good: deleted permanently on the Mac, AND in iCloud's Recently Deleted according to
/// a usable list younger than two hours. Never from a photo that is merely in Photos' trash.
public func purgeCandidates(log: [MacDeleted], snapshot: ICloudListing?, now: Date = Date()) -> [MacDeleted] {
    guard let snapshot, snapshot.isUsable, let deleted = snapshot.deleted, let generated = snapshot.generated,
          now.timeIntervalSince1970 - generated >= 0, now.timeIntervalSince1970 - generated < savedListingMaxAge else { return [] }
    let inICloud = Set(deleted.map(\.id7))
    // an id7 shared by two entries of the log is not unique enough to purge anything
    var count: [String: Int] = [:]
    for entry in log { if let id7 = entry.id7 { count[id7, default: 0] += 1 } }
    return log.filter { entry in
        guard let id7 = entry.id7, inICloud.contains(id7), count[id7] == 1 else { return false }
        return true
    }
}

// MARK: - PhotoKit side (thin: it reads, never changes the library)

public enum PhotosHistory {
    public struct Result {
        public var deleted: [KnownAsset] = []
        public var baseline = false
        public var note = ""
    }

    /// Looks at the change history since the last look. `knownNames` are the names (upper case) of the files in the
    /// download folder: only photos with such a name are kept in the index. The first look only builds the index.
    /// Needs read access to Photos already (it does not ask).
    public static func look(tokenURL: URL, indexURL: URL, knownNames: Set<String>) -> Result {
        guard PHPhotoLibrary.authorizationStatus(for: .readWrite) == .authorized else {
            return Result(note: "not allowed to read Photos")
        }
        let library = PHPhotoLibrary.shared()
        let current = library.currentChangeToken
        var index = loadIndex(indexURL)
        var result = Result()

        func rebuild() {
            index = AssetIndex()
            let options = PHFetchOptions()
            options.includeHiddenAssets = true
            PHAsset.fetchAssets(with: options).enumerateObjects { asset, _, _ in
                if let known = describe(asset, knownNames: knownNames) { index.assets[asset.localIdentifier] = known }
            }
        }

        guard let saved = loadToken(tokenURL), !index.assets.isEmpty || FileManager.default.fileExists(atPath: indexURL.path) else {
            rebuild()
            saveIndex(index, to: indexURL)
            saveToken(current, to: tokenURL)
            result.baseline = true
            return result
        }
        do {
            var inserted: [String] = []
            var deleted: [String] = []
            for change in try library.fetchPersistentChanges(since: saved) {
                if let details = try? change.changeDetails(for: .asset) {
                    inserted += details.insertedLocalIdentifiers
                    deleted += details.deletedLocalIdentifiers
                }
            }
            var entries: [(localId: String, asset: KnownAsset?)] = []
            if !inserted.isEmpty {
                let options = PHFetchOptions()
                options.includeHiddenAssets = true
                PHAsset.fetchAssets(withLocalIdentifiers: inserted, options: options).enumerateObjects { asset, _, _ in
                    entries.append((asset.localIdentifier, describe(asset, knownNames: knownNames)))
                }
            }
            result.deleted = applyHistory(index: &index, delta: HistoryDelta(inserted: entries, deleted: deleted))
        } catch {
            // the history of that token is gone: deletions in between cannot be known
            rebuild()
            result.note = "the change history was not available (\(error.localizedDescription)); deletions since the last look may be missed"
        }
        saveIndex(index, to: indexURL)
        saveToken(current, to: tokenURL)
        return result
    }

    static func describe(_ asset: PHAsset, knownNames: Set<String>) -> KnownAsset? {
        for resource in PHAssetResource.assetResources(for: asset) where knownNames.contains(resource.originalFilename.uppercased()) {
            var size: Int64 = 0
            if resource.responds(to: NSSelectorFromString("fileSize")),
               let number = resource.value(forKey: "fileSize") as? NSNumber { size = number.int64Value }
            return KnownAsset(name: resource.originalFilename, size: size, created: Int64(asset.creationDate?.timeIntervalSince1970 ?? 0))
        }
        return nil
    }

    static func loadIndex(_ url: URL) -> AssetIndex {
        guard let data = try? Data(contentsOf: url), let index = try? JSONDecoder().decode(AssetIndex.self, from: data) else { return AssetIndex() }
        return index
    }

    static func saveIndex(_ index: AssetIndex, to url: URL) {
        if let data = try? JSONEncoder().encode(index) { try? data.write(to: url) }
    }

    static func loadToken(_ url: URL) -> PHPersistentChangeToken? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? NSKeyedUnarchiver.unarchivedObject(ofClass: PHPersistentChangeToken.self, from: data)
    }

    static func saveToken(_ token: PHPersistentChangeToken, to url: URL) {
        if let data = try? NSKeyedArchiver.archivedData(withRootObject: token, requiringSecureCoding: true) { try? data.write(to: url) }
    }
}
