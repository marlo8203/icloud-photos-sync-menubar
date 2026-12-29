import Foundation
import MenuBarCore
import Photos

// Prints what Photos Sync would do for an answer of helper/icloud_lists.py. Read only: it touches neither iCloud
// nor Photos nor the files.
//   python3 helper/icloud_lists.py --username you@example.com > listing.json
//   swift run mirror-cli --listing listing.json [--directory ~/Pictures/iCloud] [--no-id7]
//   --library        also match the photos that have no file against the Photos library (read only, and only
//                    when this process may read Photos already: it never asks)
//   --library-json   the same with a saved list of library photos (a JSON array of LibraryAsset), for tests
var listingPath = ""
var directory = NSHomeDirectory() + "/Pictures/iCloud"
var useID7 = true
var useLibrary = false
var libraryJSON = ""
var goneStatePath = ""
var goneAt: Double? = nil
var goneTwiceMinutes: Double? = nil
var args = CommandLine.arguments.dropFirst()
while let arg = args.popFirst() {
    switch arg {
    case "--listing": listingPath = args.popFirst() ?? ""
    case "--directory": directory = args.popFirst() ?? directory
    case "--no-id7": useID7 = false
    case "--library": useLibrary = true
    case "--library-json": libraryJSON = args.popFirst() ?? ""
    case "--gone-state": goneStatePath = args.popFirst() ?? ""
    case "--gone-at": goneAt = Double(args.popFirst() ?? "")
    case "--gone-twice": goneTwiceMinutes = Double(args.popFirst() ?? "")  // simulate a second run N minutes later
    default: print("unknown option \(arg)"); exit(2)
    }
}
guard let data = FileManager.default.contents(atPath: listingPath) else {
    print("usage: mirror-cli --listing FILE [--directory DIR] [--no-id7] [--library | --library-json FILE]"); exit(2)
}
let listing = parseICloudListing(String(decoding: data, as: UTF8.self))
guard listing.isUsable else { print("listing not usable: \(listing.error ?? "?") \(listing.message ?? "")"); exit(1) }

let index = LocalFileIndex(directory: (directory as NSString).expandingTildeInPath)
let plan = makeMirrorPlan(listing: listing, files: index, useID7: useID7, alreadyMirrored: [],
                          bookkeeping: MirrorBookkeeping(), mirrorDeleted: true, mirrorHidden: true)
print("iCloud: \(listing.deleted?.count ?? 0) in Recently Deleted, \(listing.hidden?.count ?? 0) in Hidden")
print("would move to the Trash / delete from Photos: \(plan.deletionPhotos.count) photo(s)")
for item in plan.deletions { print("  delete \(item.path)") }
print("would hide in Photos: \(plan.hides.count) photo(s) (files stay)")
for entry in plan.hides { print("  hide   \(entry.item.path)") }

// photos that vanished from iCloud: needs the whole-library list in the listing (`helper --active`)
if listing.activeComplete == true || listing.recentActiveComplete == true || !goneStatePath.isEmpty {
    var state = GoneState()
    if !goneStatePath.isEmpty, let raw = FileManager.default.contents(atPath: goneStatePath),
       let decoded = try? JSONDecoder().decode(GoneState.self, from: raw) { state = decoded }
    let at = goneAt ?? listing.generated ?? Date().timeIntervalSince1970
    let counted = recordGoneRun(state: &state, listing: listing, files: index.files, now: at)
    let recentCounted = recordRecentGoneRun(state: &state, listing: listing, files: index.files, now: at)
    print("\nGone from iCloud (read only; nothing is saved):")
    print(counted ? "  whole library: complete (\(listing.activeCount ?? 0) active photos), would be recorded"
                  : "  whole library: changes nothing (\(listing.activeNote ?? listing.activeSkipped ?? "no complete list"))")
    print(recentCounted ? "  newest photos: usable window of \(listing.recentActive?.count ?? 0), would be recorded"
                        : "  newest photos: changes nothing (\(listing.recentActiveNote ?? "no usable window"))")
    if let minutes = goneTwiceMinutes {
        print("  absent after the first observation, waiting: \(state.recent.filter { $0.value.absentRuns.count == 1 }.count)")
        recordGoneRun(state: &state, listing: listing, files: index.files, now: at + minutes * 60)
        recordRecentGoneRun(state: &state, listing: listing, files: index.files, now: at + minutes * 60)
        print("  --- after a second observation \(Int(minutes)) minutes later ---")
    }
    let candidates = allGoneCandidates(state: state, files: index.files)
    print("  would offer (delete from Photos + Trash): \(candidates.count)")
    for c in candidates { print("    \(c.file.path)  because: \(c.reason)") }
    let waiting = state.entries.filter { $0.value.absentRuns.count == 1 }.count + state.recent.filter { $0.value.absentRuns.count == 1 }.count
    print("  absent once, waiting for a second run: \(waiting)")
}

// photos that have no file: matched against the Photos library
guard useLibrary || !libraryJSON.isEmpty else { exit(0) }
var library: [LibraryAsset] = []
if !libraryJSON.isEmpty {
    guard let raw = FileManager.default.contents(atPath: libraryJSON),
          let decoded = try? JSONDecoder().decode([LibraryAsset].self, from: raw) else { print("cannot read \(libraryJSON)"); exit(2) }
    library = decoded
} else {
    guard PhotosLibraryReader.mayRead() else {
        print("\nPhotos library: NOT READ. This process is not allowed to read Photos (status \(PHPhotoLibrary.authorizationStatus(for: .readWrite).rawValue)); it does not ask.")
        exit(0)
    }
    let all = (listing.deleted ?? []) + (listing.hidden ?? [])
    library = PhotosLibraryReader.candidates(near: all)
}
let libraryPlan = makeLibraryPlan(listing: listing, library: library, handledID7: plan.handledID7, handledNames: plan.handledNames,
                                  bookkeeping: MirrorBookkeeping(), mirrorDeleted: true, mirrorHidden: true)
print("\nPhotos library (\(library.count) photo(s) near an iCloud date), photos without a file:")
print("would delete (macOS asks): \(libraryPlan.deletions.count)")
for m in libraryPlan.deletions { print("  delete \(m.library.displayName) [\(m.library.localId)]  because: \(m.reason)") }
print("would hide: \(libraryPlan.hides.count)")
for m in libraryPlan.hides { print("  hide   \(m.library.displayName) [\(m.library.localId)]  because: \(m.reason)") }
print("skipped as ambiguous: \(libraryPlan.ambiguous), skipped as partial (name and date fit, size does not): \(libraryPlan.partial)")
let handled = plan.handledID7.count
let total = Set(((listing.deleted ?? []) + (listing.hidden ?? [])).map(\.id7)).count
print("iCloud photos: \(total); with a file: \(handled); matched in the library only: \(libraryPlan.deletions.count + libraryPlan.hides.count)")
