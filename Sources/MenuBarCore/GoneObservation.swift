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
    public var entries: [String: GoneObservation] = [:]
    public init() {}
}

public struct GoneCandidate: Equatable {
    public let id7: String
    public let file: LocalFile
    public let reason = "gone from iCloud, probably deleted permanently"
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
