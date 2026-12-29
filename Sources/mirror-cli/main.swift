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
var args = CommandLine.arguments.dropFirst()
while let arg = args.popFirst() {
    switch arg {
    case "--listing": listingPath = args.popFirst() ?? ""
    case "--directory": directory = args.popFirst() ?? directory
    case "--no-id7": useID7 = false
    case "--library": useLibrary = true
    case "--library-json": libraryJSON = args.popFirst() ?? ""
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
