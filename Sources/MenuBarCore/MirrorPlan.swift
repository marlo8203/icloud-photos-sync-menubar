import Foundation

/// What the app remembers about photos it hid in Photos because they are hidden in iCloud.
public struct MirrorBookkeeping: Codable, Equatable {
    /// id7 of a photo → the photo, for every photo the app hid (so only those are ever unhidden).
    public var hiddenByApp: [String: TrashCandidate] = [:]
    /// id7 of photos that were missing from iCloud's Hidden list in the last pass.
    public var absentOnce: Set<String> = []
    /// The same for photos that have no file and were found in the Photos library itself.
    public var libraryHidden: [String: LibraryHidden] = [:]
    public var libraryAbsentOnce: Set<String> = []

    public struct LibraryHidden: Codable, Equatable {
        public let localId: String
        public let name: String
        public init(localId: String, name: String) { self.localId = localId; self.name = name }
    }

    public init() {}

    // files written by an earlier version of the app have no library fields
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        hiddenByApp = try c.decodeIfPresent([String: TrashCandidate].self, forKey: .hiddenByApp) ?? [:]
        absentOnce = try c.decodeIfPresent(Set<String>.self, forKey: .absentOnce) ?? []
        libraryHidden = try c.decodeIfPresent([String: LibraryHidden].self, forKey: .libraryHidden) ?? [:]
        libraryAbsentOnce = try c.decodeIfPresent(Set<String>.self, forKey: .libraryAbsentOnce) ?? []
    }

    public mutating func markHidden(_ items: [(id7: String, item: TrashCandidate)]) {
        for entry in items { hiddenByApp[entry.id7] = entry.item }
    }

    public mutating func markUnhidden(_ id7s: [String]) {
        for id7 in id7s { hiddenByApp[id7] = nil; absentOnce.remove(id7) }
    }

    public mutating func markLibraryHidden(_ items: [(id7: String, localId: String, name: String)]) {
        for entry in items { libraryHidden[entry.id7] = LibraryHidden(localId: entry.localId, name: entry.name) }
    }

    public mutating func markLibraryUnhidden(_ id7s: [String]) {
        for id7 in id7s { libraryHidden[id7] = nil; libraryAbsentOnce.remove(id7) }
    }
}

/// What one look at iCloud asks the app to do.
public struct MirrorPlan {
    /// Files of photos deleted in iCloud (photos and their sidecars): to the Trash / out of Photos.
    public var deletions: [TrashCandidate] = []
    /// Photos hidden in iCloud: to hide in Photos. The file stays where it is.
    public var hides: [(id7: String, item: TrashCandidate)] = []
    /// Photos the app hid that are no longer hidden in iCloud: to unhide in Photos.
    public var unhides: [(id7: String, item: TrashCandidate)] = []
    /// The bookkeeping after this look (before the actions are carried out).
    public var bookkeeping = MirrorBookkeeping()
    /// Every local file that belongs to a photo that is deleted in iCloud now, handled or not.
    public var deletedPaths: Set<String> = []
    /// iCloud photos (id7) that have a file in the download folder, and the names of those files (upper case)
    public var handledID7: Set<String> = []
    public var handledNames: Set<String> = []
    public var generated = Date()

    public init() {}

    public var deletionPhotos: [TrashCandidate] { deletions.filter { !isSidecar($0.path) } }
    /// What counts against the confirmation limit.
    public var photoCount: Int { deletionPhotos.count + hides.count + unhides.count }
    public var isEmpty: Bool { deletions.isEmpty && hides.isEmpty && unhides.isEmpty }
}

/// Decides, from the lists of iCloud and the files on the disk, what to mirror. Pure: it changes nothing.
///
/// - Deleted in iCloud: the matching files are offered for deletion (unless they were handled already).
/// - Hidden in iCloud: the matching photos are hidden in Photos, unless the app did that before. A photo that is
///   deleted as well is a deletion, not a hide.
/// - Not hidden any more: only photos the app hid itself are unhidden, and only when they were missing from the
///   Hidden list in two passes in a row, so one odd answer of iCloud cannot undo anything.
public func makeMirrorPlan(
    listing: ICloudListing,
    files: LocalFileIndex,
    useID7: Bool,
    alreadyMirrored: Set<String>,
    bookkeeping: MirrorBookkeeping,
    mirrorDeleted: Bool,
    mirrorHidden: Bool,
    observe: Bool = true
) -> MirrorPlan {
    var plan = MirrorPlan()
    plan.bookkeeping = bookkeeping
    guard listing.isUsable else { return plan }

    let deleted = listing.deleted ?? []
    let deletedIDs = Set(deleted.map(\.id7))

    for asset in deleted + (listing.hidden ?? []) {
        let found = files.files(for: asset, useID7: useID7)
        if !found.isEmpty { plan.handledID7.insert(asset.id7) }
        for file in found { plan.handledNames.insert(file.name.uppercased()) }
    }

    if mirrorDeleted {
        for asset in deleted {
            for file in files.files(for: asset, useID7: useID7) {
                plan.deletedPaths.insert(file.path)
                if !alreadyMirrored.contains(file.path) { plan.deletions.append(candidate(file, asset: asset)) }
            }
        }
        plan.deletions.sort { $0.path < $1.path }
    }

    if mirrorHidden, let hidden = listing.hidden {
        let hiddenIDs = Set(hidden.map(\.id7))
        for asset in hidden where !deletedIDs.contains(asset.id7) && bookkeeping.hiddenByApp[asset.id7] == nil {
            let photos = files.files(for: asset, useID7: useID7).filter { !isSidecar($0.path) }
            if let file = photos.first { plan.hides.append((asset.id7, candidate(file, asset: asset))) }
        }
        var absent = bookkeeping.absentOnce
        for (id7, item) in bookkeeping.hiddenByApp {
            if deletedIDs.contains(id7) {
                plan.bookkeeping.hiddenByApp[id7] = nil  // deleted now: the deletion takes over
                absent.remove(id7)
            } else if hiddenIDs.contains(id7) {
                absent.remove(id7)  // still hidden
            } else if !observe {
                continue  // a saved list is the same observation again: it counts for nothing
            } else if bookkeeping.absentOnce.contains(id7) {
                plan.unhides.append((id7, item))  // second pass in a row without it
            } else {
                absent.insert(id7)
            }
        }
        plan.bookkeeping.absentOnce = observe ? absent.intersection(plan.bookkeeping.hiddenByApp.keys) : bookkeeping.absentOnce.intersection(plan.bookkeeping.hiddenByApp.keys)
    }
    plan.unhides.sort { $0.id7 < $1.id7 }
    plan.hides.sort { $0.id7 < $1.id7 }
    return plan
}

private func candidate(_ file: LocalFile, asset: ICloudAsset) -> TrashCandidate {
    // icloudpd sets a file's modification date to the date the photo was taken; Photos is searched by that date
    let created = file.modified > 0 ? file.modified : asset.date
    return TrashCandidate(name: file.name, size: file.size, createdUnix: created, trashedUnix: 0, path: file.path)
}
