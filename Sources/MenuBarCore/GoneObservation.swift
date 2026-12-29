import Foundation

/// Photos that vanished from iCloud entirely: in neither the active library nor Recently Deleted nor Hidden
/// (typically deleted permanently from Recently Deleted). No list shows them, so they are found by absence, and
/// absence is only trusted after it was seen twice, a day apart, in complete runs.
///
/// Decisions (documented in the README):
/// - A file is a candidate only if its name ends with `_<id7>.<ext>` and the id7 starts with "Q" (every iCloud
///   record name starts with "A", whose base64 starts with "Q"; this keeps words like "Capture" out).
/// - A collision of id7 between two photos can only make a file look present, never gone.
/// - A file never seen present in any run counts only if it was downloaded before the first complete run (its
///   creation time on this disk is older): it came from iCloud, so it was there once. Files that arrive later must
///   be seen present first.

/// The id7 a downloaded file carries (`IMG_7155_QVhLYnZ.HEIC` → `QVhLYnZ`), nil for other names.
public func goneID7(fileName: String) -> String? {
    let ext = (fileName as NSString).pathExtension
    guard !ext.isEmpty, ext.lowercased() != "xmp" else { return nil }
    let stem = (fileName as NSString).deletingPathExtension
    guard let part = stem.split(separator: "_", omittingEmptySubsequences: false).last, stem.contains("_"),
          part.count == 7, part.first == "Q",
          part.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "+" || $0 == "/") }) else { return nil }
    return String(part)
}

public struct GoneObservation: Codable, Equatable {
    /// the id7 was in the lists of a complete run at least once
    public var seenPresent = false
    /// times (Unix) of complete runs in which it was absent, at least `minGap` apart; the last two are kept
    public var absentRuns: [Double] = []
    public init() {}
}

public struct GoneState: Codable, Equatable {
    public var firstRun: Double?
    /// whole-library observations (a run a day or more apart)
    public var entries: [String: GoneObservation] = [:]
    /// observations against the window of the newest photos (runs 45 minutes or more apart)
    public var recent: [String: GoneObservation] = [:]
    public init() {}

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        firstRun = try c.decodeIfPresent(Double.self, forKey: .firstRun)
        entries = try c.decodeIfPresent([String: GoneObservation].self, forKey: .entries) ?? [:]
        recent = try c.decodeIfPresent([String: GoneObservation].self, forKey: .recent) ?? [:]
    }
}

public let goneReasonLibrary = "gone from iCloud, probably deleted permanently"
public let goneReasonRecent = "deleted permanently on the iPhone (not in Recently Deleted)"

public struct GoneCandidate: Equatable {
    public let id7: String
    public let file: LocalFile
    public let reason: String
    public init(id7: String, file: LocalFile, reason: String = goneReasonLibrary) {
        self.id7 = id7; self.file = file; self.reason = reason
    }
    public var item: TrashCandidate {
        TrashCandidate(name: file.name, size: file.size, createdUnix: file.modified, trashedUnix: 0, path: file.path)
    }
}

/// Two complete runs at least this far apart.
public let goneMinGap: Double = 20 * 3600

/// More than this share of the downloaded files absent at once (with at least 10 files) is a sign that the list
/// is wrong, not that the photos are gone: such a run counts no absence.
public let goneMaxAbsentShare = 0.5

/// Takes one run into account. Only a complete run (the lists read to their end, and the whole active library
/// with a count that agrees) changes anything; a partial, failed or skipped run changes nothing.
@discardableResult
public func recordGoneRun(state: inout GoneState, listing: ICloudListing, files: [LocalFile], now: Double,
                          minGap: Double = goneMinGap) -> Bool {
    guard listing.isUsable, listing.activeComplete == true, let active = listing.active, !active.isEmpty else { return false }
    let present = Set(active)
        .union((listing.deleted ?? []).map(\.id7))
        .union((listing.hidden ?? []).map(\.id7))
    if state.firstRun == nil { state.firstRun = now }

    var local: [String: LocalFile] = [:]
    for file in files { if let id7 = goneID7(fileName: file.name), local[id7] == nil { local[id7] = file } }
    state.entries = state.entries.filter { local[$0.key] != nil }  // files that are gone from the disk are forgotten

    let absent = local.keys.filter { !present.contains($0) }
    let suspicious = local.count >= 10 && Double(absent.count) / Double(local.count) > goneMaxAbsentShare
    for id7 in local.keys {
        var entry = state.entries[id7] ?? GoneObservation()
        if present.contains(id7) {
            entry.seenPresent = true
            entry.absentRuns = []  // one run where it is present resets it
        } else if !suspicious {
            if let last = entry.absentRuns.last {
                if now - last >= minGap { entry.absentRuns = Array((entry.absentRuns + [now]).suffix(2)) }
            } else {
                entry.absentRuns = [now]
            }
        }
        state.entries[id7] = entry
    }
    return true
}

/// The files to offer: absent in two complete runs at least a day apart, and known to have been in iCloud.
public func goneCandidates(state: GoneState, files: [LocalFile]) -> [GoneCandidate] {
    var result: [GoneCandidate] = []
    var seen = Set<String>()
    for file in files {
        guard let id7 = goneID7(fileName: file.name), !seen.contains(id7), let entry = state.entries[id7],
              entry.absentRuns.count >= 2 else { continue }
        let cameFromICloud = entry.seenPresent || (state.firstRun.map { first in file.created > 0 && Double(file.created) < first } ?? false)
        guard cameFromICloud else { continue }
        seen.insert(id7)
        result.append(GoneCandidate(id7: id7, file: file))
    }
    return result.sorted { $0.file.path < $1.file.path }
}


// MARK: - the window of the newest photos: fast detection of photos deleted permanently a moment ago

/// Two observations against the window at least this far apart (seconds).
public let recentGoneMinGap: Double = 45 * 60
/// A file must be newer than the oldest photo of the window by this much (seconds), so a photo at the edge is
/// never judged by a window that may end just before it.
public let recentWindowMargin: Int64 = 24 * 3600

public struct RecentWindow {
    public let ids: Set<String>
    public let oldest: Int64
    public let newest: Int64

    /// Usable only with usable deleted and hidden lists from the same run, and a window the helper marked complete
    /// whose dates really are in descending order.
    public init?(_ listing: ICloudListing) {
        guard listing.isUsable, listing.deleted != nil, listing.hidden != nil, listing.recentActiveComplete == true,
              let items = listing.recentActive, !items.isEmpty else { return nil }
        let dates = items.map(\.date)
        guard dates.allSatisfy({ $0 > 0 }), zip(dates, dates.dropFirst()).allSatisfy({ $0 >= $1 }) else { return nil }
        ids = Set(items.map(\.id7))
            .union((listing.deleted ?? []).map(\.id7))
            .union((listing.hidden ?? []).map(\.id7))
        oldest = dates.last!
        newest = dates.first!
        activeIDs = Set(items.map(\.id7))
    }

    /// id7 of the window itself (without Recently Deleted and Hidden)
    public let activeIDs: Set<String>

    /// Strictly inside the window, with the safety margin at the old end.
    public func contains(date: Int64) -> Bool { date > oldest + recentWindowMargin && date <= newest }
}

/// Takes one run into account for the window rule. Only a usable window counts; a file whose date is outside
/// the window is not judged at all. Present (in the window, Recently Deleted or Hidden; a collision of id7 counts
/// as present) resets the observation.
@discardableResult
public func recordRecentGoneRun(state: inout GoneState, listing: ICloudListing, files: [LocalFile], now: Double,
                                minGap: Double = recentGoneMinGap) -> Bool {
    guard let window = RecentWindow(listing) else { return false }
    var local: [String: LocalFile] = [:]
    for file in files { if let id7 = goneID7(fileName: file.name), local[id7] == nil { local[id7] = file } }
    state.recent = state.recent.filter { local[$0.key] != nil }

    let inside = local.filter { window.contains(date: $0.value.modified) }
    let absent = inside.keys.filter { !window.ids.contains($0) }
    // most files of the window absent at once points to a wrong window, not to deletions
    let suspicious = inside.count >= 10 && Double(absent.count) / Double(inside.count) > goneMaxAbsentShare
    for (id7, _) in inside {
        var entry = state.recent[id7] ?? GoneObservation()
        if window.ids.contains(id7) {
            entry.seenPresent = true
            entry.absentRuns = []
        } else if !suspicious {
            if let last = entry.absentRuns.last {
                if now - last >= minGap { entry.absentRuns = Array((entry.absentRuns + [now]).suffix(2)) }
            } else {
                entry.absentRuns = [now]
            }
        }
        state.recent[id7] = entry
    }
    return true
}

/// The window candidates: two observations at least 45 minutes apart, file still on the disk.
public func recentGoneCandidates(state: GoneState, files: [LocalFile]) -> [GoneCandidate] {
    var result: [GoneCandidate] = []
    var seen = Set<String>()
    for file in files {
        guard let id7 = goneID7(fileName: file.name), !seen.contains(id7), let entry = state.recent[id7],
              entry.absentRuns.count >= 2 else { continue }
        seen.insert(id7)
        result.append(GoneCandidate(id7: id7, file: file, reason: goneReasonRecent))
    }
    return result.sorted { $0.file.path < $1.file.path }
}

/// Everything to offer: the window candidates and the whole-library ones (the window reason wins).
public func allGoneCandidates(state: GoneState, files: [LocalFile]) -> [GoneCandidate] {
    let recent = recentGoneCandidates(state: state, files: files)
    let taken = Set(recent.map(\.id7))
    return (recent + goneCandidates(state: state, files: files).filter { !taken.contains($0.id7) })
        .sorted { $0.file.path < $1.file.path }
}

// MARK: - deleting in Photos → deleting in iCloud: do not ask iCloud for what is not there

public enum ICloudDeleteDecision: Equatable {
    /// in the active library (or not classifiable): `icloudpd --delete-list` can find it
    case send
    case alreadyDeleted
    case hidden
    case gone(String)
    /// no usable list of iCloud: wait for the next pass instead of calling `--delete-list` blindly
    case noSnapshot
}

/// Decides, from the newest list the helper made, what to do with a photo that was deleted in Photos.
/// `--delete-list` searches the active library by date; for a photo that is not in it, it reads the whole
/// library, which is exactly what must not happen. A snapshot older than two hours is not used.
public func classifyForICloudDelete(_ item: TrashCandidate, snapshot: ICloudListing?, goneState: GoneState,
                                    now: Date = Date()) -> ICloudDeleteDecision {
    guard let id7 = goneID7(fileName: item.name) else { return .send }  // not classifiable: as before
    guard let snapshot, snapshot.isUsable, let deleted = snapshot.deleted, let hidden = snapshot.hidden,
          let generated = snapshot.generated, now.timeIntervalSince1970 - generated >= 0,
          now.timeIntervalSince1970 - generated < savedListingMaxAge else { return .noSnapshot }
    if deleted.contains(where: { $0.id7 == id7 }) { return .alreadyDeleted }
    if hidden.contains(where: { $0.id7 == id7 }) { return .hidden }
    if let window = RecentWindow(snapshot) {
        if window.activeIDs.contains(id7) { return .send }
        if window.contains(date: item.createdUnix) {
            return .gone("not among the newest \(snapshot.recentActive?.count ?? 0) photos of iCloud, but its date is inside them")
        }
    }
    if let entry = goneState.entries[id7], entry.absentRuns.count >= 2 { return .gone("gone from iCloud (two complete library reads)") }
    return .send
}

/// What to do after `icloudpd --delete-list` failed: only a real failure is tried again. A run that was killed by
/// our own stop or unlink (SIGTERM) is not retried (the next pass decides again), and a run that ended with only
/// `not_found` entries is already done (see `deleteListSucceeded`).
public func deleteListShouldRetry(exitCode: Int32, output: String) -> Bool {
    if deleteListSucceeded(exitCode: exitCode, output: output) { return false }
    if exitCode == 15 || exitCode == -15 || exitCode == 143 { return false }
    return true
}
