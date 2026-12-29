import Foundation
import MenuBarCore

/// Asks iCloud what is in "Recently Deleted" and "Hidden", through `helper/icloud_lists.py`.
///
/// The helper is read-only and reuses the session that icloudpd saved: it never sees a password, makes no retries
/// and backs off by itself after a problem (see the top of the script). The app calls it at most once per sync pass.
enum ICloudLists {
    struct Answer {
        var listing: ICloudListing
        var exitCode: Int32
        /// iCloud wants a new sign-in
        var needsSignIn: Bool { listing.error == "sign_in_needed" }
        var text: String { listing.message ?? listing.error ?? "unknown problem" }
    }

    /// The helper script: inside the app bundle (build_app.sh copies it), or next to the sources when run from
    /// the repository.
    static func scriptPath() -> String? {
        var candidates: [String] = []
        if let resources = Bundle.main.resourceURL {
            candidates.append(resources.appendingPathComponent("helper/icloud_lists.py").path)
        }
        if let override = ProcessInfo.processInfo.environment["PHOTOSSYNC_HELPER"] { candidates.insert(override, at: 0) }
        return candidates.first { FileManager.default.fileExists(atPath: $0) }
    }

    static func stateFile() -> String {
        let dir = dataHome().appendingPathComponent("Library/Application Support/icloudpd-menubar", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("icloud-lists-state.json").path
    }

    private static var listingFile: URL { URL(fileURLWithPath: stateFile()).deletingLastPathComponent().appendingPathComponent("icloud-lists-last.json") }

    /// The last list that was read to its end, for the passes in which the helper does not ask iCloud again.
    static func saveListing(_ listing: ICloudListing) {
        if let data = try? JSONEncoder().encode(listing) { try? data.write(to: listingFile) }
    }

    static func loadListing() -> ICloudListing? {
        guard let data = try? Data(contentsOf: listingFile) else { return nil }
        return try? JSONDecoder().decode(ICloudListing.self, from: data)
    }

    static func fetch(wantDeleted: Bool, wantHidden: Bool, wantActive: Bool = false, wantRecent: Bool = true) async -> Answer {
        guard let script = scriptPath() else {
            return Answer(listing: ICloudListing(ok: false, error: "other", message: "helper/icloud_lists.py is missing from the app"),
                          exitCode: -1)
        }
        let d = UserDefaults.standard
        var args = [script, "--username", d.string(forKey: Prefs.username) ?? "", "--state-file", stateFile()]
        if !wantDeleted { args.append("--no-deleted") }
        if !wantHidden { args.append("--no-hidden") }
        if wantRecent { args.append("--recent-active") }  // the newest 300 photos: three pages, in the same run
        if wantActive { args.append("--active") }  // the helper reads the whole library at most once in 20 hours
        let (code, text) = await Launcher.runPython(args: args, timeout: wantActive ? 3600 : 300)
        var listing = parseICloudListing(text)
        if code != 0 && listing.ok { listing = ICloudListing(ok: false, error: "other", message: "exit code \(code)") }
        return Answer(listing: listing, exitCode: code)
    }
}
