import Foundation
import MenuBarCore

// Prints what Photos Sync would do for an answer of helper/icloud_lists.py. Read only: it touches neither iCloud
// nor Photos nor the files.
//   python3 helper/icloud_lists.py --username you@example.com > listing.json
//   swift run mirror-cli --listing listing.json [--directory ~/Pictures/iCloud] [--no-id7]
var listingPath = ""
var directory = NSHomeDirectory() + "/Pictures/iCloud"
var useID7 = true
var args = CommandLine.arguments.dropFirst()
while let arg = args.popFirst() {
    switch arg {
    case "--listing": listingPath = args.popFirst() ?? ""
    case "--directory": directory = args.popFirst() ?? directory
    case "--no-id7": useID7 = false
    default: print("unknown option \(arg)"); exit(2)
    }
}
guard let data = FileManager.default.contents(atPath: listingPath) else {
    print("usage: mirror-cli --listing FILE [--directory DIR] [--no-id7]"); exit(2)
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
