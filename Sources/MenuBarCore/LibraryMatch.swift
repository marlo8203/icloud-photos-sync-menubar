import Foundation

/// One file ("resource") of a photo in the Photos library.
public struct LibraryResource: Codable, Hashable {
    public let name: String
    /// nil when Photos did not tell
    public let size: Int64?
    public init(name: String, size: Int64?) { self.name = name; self.size = size }
}

/// A photo of the local Photos library, reduced to what matching needs (so it can be mocked in tests).
public struct LibraryAsset: Codable, Hashable {
    public let localId: String
    public let resources: [LibraryResource]
    public let created: Int64
    public let isHidden: Bool
    public init(localId: String, resources: [LibraryResource], created: Int64, isHidden: Bool) {
        self.localId = localId; self.resources = resources; self.created = created; self.isHidden = isHidden
    }
    public var displayName: String { resources.first?.name ?? localId }
}

public struct LibraryMatch {
    public let asset: ICloudAsset
    public let library: LibraryAsset
    /// Why they are the same photo, in words.
    public let reason: String
}

public struct LibraryMatchResult {
    public var matches: [LibraryMatch] = []
    /// iCloud photos with more than one candidate, or whose candidate also fits another iCloud photo: never acted on.
    public var ambiguous: [(asset: ICloudAsset, candidates: [LibraryAsset])] = []
    /// iCloud photos where name and date fit but the size is missing or different: never acted on.
    public var partial: [(asset: ICloudAsset, candidate: LibraryAsset)] = []
    public var unmatched = 0
}

private func sameName(_ a: String, _ b: String) -> Bool {
    a.uppercased() == b.uppercased() || cleanedFileName(a).uppercased() == b.uppercased()
}

/// `IMG_0001_<id7>.HEIC`: the name a photo has when this app imported a file made with `name-id7`.
private func hasID7(_ fileName: String, _ id7: String) -> Bool {
    let stem = fileName.split(separator: ".", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? fileName
    return stem.split(separator: "_").dropFirst().contains { String($0) == id7 }
}

/// Finds, for photos of iCloud's lists, the same photo in the Photos library. A match needs the **same original
/// file name, the same size and the same date (within `dateTolerance` seconds)**; or the id7 of the iCloud id in the
/// file name, which is exact. Anything else, and anything unclear (several candidates, or one library photo that
/// fits two iCloud photos), is reported as ambiguous or partial and never acted on.
public func matchLibrary(icloud: [ICloudAsset], library: [LibraryAsset], dateTolerance: Int64 = 120) -> LibraryMatchResult {
    var result = LibraryMatchResult()
    var candidates: [(asset: ICloudAsset, library: [LibraryAsset], viaID: [Bool])] = []

    for asset in icloud {
        var found: [(LibraryAsset, Bool)] = []
        var partialHit: LibraryAsset?
        for item in library {
            if item.resources.contains(where: { hasID7($0.name, asset.id7) }) {
                found.append((item, true))
                continue
            }
            guard asset.date > 0, !asset.name.isEmpty, abs(item.created - asset.date) <= dateTolerance else { continue }
            let named = item.resources.filter { sameName($0.name, asset.name) }
            if named.isEmpty { continue }
            if asset.size > 0, named.contains(where: { $0.size == asset.size }) {
                found.append((item, false))
            } else {
                partialHit = partialHit ?? item
            }
        }
        if found.isEmpty {
            if let partialHit { result.partial.append((asset, partialHit)) } else { result.unmatched += 1 }
        } else {
            candidates.append((asset, found.map(\.0), found.map(\.1)))
        }
    }

    // one library photo that several iCloud photos claim is ambiguous for all of them
    var claims: [String: Int] = [:]
    for entry in candidates { for item in entry.library { claims[item.localId, default: 0] += 1 } }
    for entry in candidates {
        if entry.library.count == 1, claims[entry.library[0].localId] == 1 {
            let reason = entry.viaID[0]
                ? "file name carries the iCloud id (\(entry.asset.id7))"
                : "same name \(entry.asset.name), same size \(entry.asset.size), date within \(dateTolerance) s"
            result.matches.append(LibraryMatch(asset: entry.asset, library: entry.library[0], reason: reason))
        } else {
            result.ambiguous.append((entry.asset, entry.library))
        }
    }
    return result
}

/// What to do with photos that are in the Photos library but have no file in the download folder.
public struct LibraryPlan {
    public var deletions: [LibraryMatch] = []
    public var hides: [LibraryMatch] = []
    /// photos the app hid in the library itself, that are not hidden in iCloud any more: (id7, localId, name)
    public var unhides: [(id7: String, localId: String, name: String)] = []
    public var ambiguous = 0
    public var partial = 0
    public var bookkeeping = MirrorBookkeeping()
    public var generated = Date()
    public init() {}
    public var isEmpty: Bool { deletions.isEmpty && hides.isEmpty && unhides.isEmpty }
    public var count: Int { deletions.count + hides.count + unhides.count }
}

/// - Parameters:
///   - handledID7: iCloud photos that have a file in the download folder: the file plan handles them.
///   - handledNames: names (upper case) of those files, so a library photo that came from such a file is not handled twice.
public func makeLibraryPlan(
    listing: ICloudListing, library: [LibraryAsset], handledID7: Set<String>, handledNames: Set<String>,
    bookkeeping: MirrorBookkeeping, mirrorDeleted: Bool, mirrorHidden: Bool, observe: Bool = true
) -> LibraryPlan {
    var plan = LibraryPlan()
    plan.bookkeeping = bookkeeping
    guard listing.isUsable else { return plan }
    let deleted = listing.deleted ?? []
    let hidden = listing.hidden ?? []
    let deletedIDs = Set(deleted.map(\.id7))

    // every iCloud photo takes part, also the handled ones, so that claims on one library photo are seen
    let result = matchLibrary(icloud: uniqueByID(deleted + hidden), library: library)
    plan.ambiguous = result.ambiguous.count
    plan.partial = result.partial.count
    let fileHandled: (LibraryMatch) -> Bool = { match in
        handledID7.contains(match.asset.id7) || match.library.resources.contains { handledNames.contains($0.name.uppercased()) }
    }
    let deletedKeys = Set(deleted.map(\.id))
    for match in result.matches where !fileHandled(match) {
        if deletedKeys.contains(match.asset.id) {
            if mirrorDeleted { plan.deletions.append(match) }
        } else if mirrorHidden, !deletedIDs.contains(match.asset.id7), !match.library.isHidden,
                  bookkeeping.libraryHidden[match.asset.id7] == nil {
            plan.hides.append(match)
        }
    }
    plan.deletions.sort { $0.library.localId < $1.library.localId }
    plan.hides.sort { $0.library.localId < $1.library.localId }

    if mirrorHidden {
        let hiddenIDs = Set(hidden.map(\.id7))
        var absent = bookkeeping.libraryAbsentOnce
        for (id7, entry) in bookkeeping.libraryHidden {
            if deletedIDs.contains(id7) {
                plan.bookkeeping.libraryHidden[id7] = nil
                absent.remove(id7)
            } else if hiddenIDs.contains(id7) {
                absent.remove(id7)
            } else if !observe {
                continue
            } else if bookkeeping.libraryAbsentOnce.contains(id7) {
                plan.unhides.append((id7, entry.localId, entry.name))
            } else {
                absent.insert(id7)
            }
        }
        plan.bookkeeping.libraryAbsentOnce = (observe ? absent : bookkeeping.libraryAbsentOnce).intersection(plan.bookkeeping.libraryHidden.keys)
        plan.unhides.sort { $0.id7 < $1.id7 }
    }
    return plan
}

private func uniqueByID(_ assets: [ICloudAsset]) -> [ICloudAsset] {
    var seen = Set<String>()
    return assets.filter { seen.insert($0.id).inserted }
}
