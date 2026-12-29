import Foundation

/// One photo of the iCloud lists "Recently Deleted" or "Hidden", as `helper/icloud_lists.py` reports it.
public struct ICloudAsset: Codable, Hashable {
    public let id: String
    /// The first 7 characters of base64 of the id: icloudpd's file match policy `name-id7` ends the file name with them.
    public let id7: String
    public let name: String
    public let size: Int64
    /// When the photo was taken (Unix time), 0 when iCloud did not say.
    public let date: Int64

    public init(id: String, id7: String, name: String, size: Int64, date: Int64) {
        self.id = id; self.id7 = id7; self.name = name; self.size = size; self.date = date
    }
}

/// One photo of the newest window of the active library.
public struct ICloudRecent: Codable, Hashable {
    public let id: String
    public let id7: String
    public let date: Int64
    public init(id: String, id7: String, date: Int64) { self.id = id; self.id7 = id7; self.date = date }
}

/// The answer of the helper. `ok == false` means nothing is known and nothing may be changed.
public struct ICloudListing: Codable {
    public var version: Int?
    public var ok: Bool
    public var complete: Bool?
    /// when the helper read the lists (Unix time)
    public var generated: Double?
    public var error: String?
    public var message: String?
    public var deleted: [ICloudAsset]?
    public var hidden: [ICloudAsset]?
    /// id7 of every photo of the active library, only when the helper read it completely and the count agrees
    public var active: [String]?
    public var activeComplete: Bool?
    public var activeCount: Int?
    public var activeNote: String?
    public var activeSkipped: String?
    /// the newest photos of the active library (newest first), only when the helper checked that it is complete and ordered
    public var recentActive: [ICloudRecent]?
    public var recentActiveComplete: Bool?
    public var recentActiveN: Int?
    public var recentActiveNote: String?

    enum CodingKeys: String, CodingKey {
        case version, ok, complete, generated, error, message, deleted, hidden, active
        case activeComplete = "active_complete", activeCount = "active_count"
        case activeNote = "active_note", activeSkipped = "active_skipped"
        case recentActive = "recent_active", recentActiveComplete = "recent_active_complete"
        case recentActiveN = "recent_active_n", recentActiveNote = "recent_active_note"
    }

    public init(ok: Bool, complete: Bool? = nil, error: String? = nil, message: String? = nil,
                deleted: [ICloudAsset]? = nil, hidden: [ICloudAsset]? = nil, generated: Double? = nil) {
        self.generated = generated
        self.ok = ok; self.complete = complete; self.error = error; self.message = message
        self.deleted = deleted; self.hidden = hidden
    }

    /// A listing may only be acted on when the helper says it read the lists to their end.
    public var isUsable: Bool { ok && complete == true }
}

/// Reads what the helper printed. Anything that is not a clean listing becomes `ok == false`, so a garbled
/// answer can never be taken for "nothing is deleted" (or worse, "nothing is hidden any more").
public func parseICloudListing(_ output: String) -> ICloudListing {
    // the helper prints one JSON line; anything else in the output (warnings) is ignored
    for line in output.split(whereSeparator: \.isNewline).reversed() where line.hasPrefix("{") {
        if let data = line.data(using: .utf8), let listing = try? JSONDecoder().decode(ICloudListing.self, from: data) {
            return listing
        }
    }
    return ICloudListing(ok: false, error: "other", message: "Unreadable answer: \(output.suffix(200))")
}

/// A file in the download folder.
public struct LocalFile: Hashable {
    public let path: String
    public let name: String
    public let size: Int64
    public let modified: Int64
    /// when the file was made on this disk (the download time); 0 when unknown
    public let created: Int64
    public init(path: String, name: String, size: Int64, modified: Int64, created: Int64 = 0) {
        self.path = path; self.name = name; self.size = size; self.modified = modified; self.created = created
    }
}

/// The files of the download folder, looked up by the end of their name (`name-id7`) or by name and size.
public struct LocalFileIndex {
    public let files: [LocalFile]
    private var byID7: [String: [LocalFile]] = [:]
    private var byNameSize: [String: [LocalFile]] = [:]
    private var byName: [String: [LocalFile]] = [:]

    public init(files: [LocalFile]) {
        self.files = files
        for file in files {
            let stem = file.name.split(separator: ".", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? file.name
            // IMG_0001_abcdefg.HEIC and IMG_0001_abcdefg_HEVC.MOV: a part of exactly 7 characters is an id7
            for part in stem.split(separator: "_").dropFirst() where part.count == 7 {
                byID7[String(part), default: []].append(file)
            }
            byNameSize["\(file.name.uppercased())|\(file.size)", default: []].append(file)
            byName[file.name.uppercased(), default: []].append(file)
        }
    }

    /// Reads the folder (all sub folders; hidden files are skipped).
    public init(directory: String) {
        var files: [LocalFile] = []
        let url = URL(fileURLWithPath: directory, isDirectory: true)
        let keys: [URLResourceKey] = [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey, .creationDateKey]
        if let walker = FileManager.default.enumerator(at: url, includingPropertiesForKeys: keys,
                                                       options: [.skipsHiddenFiles, .skipsPackageDescendants]) {
            for case let item as URL in walker {
                guard let values = try? item.resourceValues(forKeys: Set(keys)), values.isRegularFile == true else { continue }
                files.append(LocalFile(path: item.path, name: item.lastPathComponent,
                                       size: Int64(values.fileSize ?? 0),
                                       modified: Int64(values.contentModificationDate?.timeIntervalSince1970 ?? 0),
                                       created: Int64(values.creationDate?.timeIntervalSince1970 ?? 0)))
            }
        }
        self.init(files: files)
    }

    /// The files (photo and sidecars) that belong to `asset`.
    /// - `useID7`: the download folder was made with `--file-match-policy name-id7`: the file name carries the id.
    ///   Otherwise the photo is found by its name and size (`IMG_1.HEIC` or `IMG_1-<size>.HEIC`).
    public func files(for asset: ICloudAsset, useID7: Bool) -> [LocalFile] {
        if useID7 { return byID7[asset.id7] ?? [] }
        guard !asset.name.isEmpty else { return [] }
        let cleaned = cleanedFileName(asset.name)
        var found = byNameSize["\(cleaned.uppercased())|\(asset.size)"] ?? []
        let ext = (cleaned as NSString).pathExtension
        let stem = (cleaned as NSString).deletingPathExtension
        let withSize = ext.isEmpty ? "\(stem)-\(asset.size)" : "\(stem)-\(asset.size).\(ext)"
        found += byNameSize["\(withSize.uppercased())|\(asset.size)"] ?? []
        // sidecars (.xmp) of those photos
        for file in found where !isSidecar(file.path) {
            found += byName[file.name.uppercased() + ".XMP"] ?? []
        }
        return Array(Set(found)).sorted { $0.path < $1.path }
    }
}

/// icloudpd replaces characters that a file name cannot have with "_".
func cleanedFileName(_ name: String) -> String {
    var result = name
    for character in "<>:\"/\\|?*\0" { result = result.replacingOccurrences(of: String(character), with: "_") }
    return result
}

/// How a pass gets its lists.
public enum ListingSource: Equatable {
    /// iCloud was asked just now
    case fresh
    /// the helper declined to ask again (cool-down or back-off); the list of an earlier run is used
    case saved(ageSeconds: Int)
    /// the helper declined and there is no usable earlier list: nothing to do, and not a problem
    case skipped(message: String)
    case failed(message: String, needsSignIn: Bool)
}

/// A list of an earlier run may be used for this long (the confirmation of a waiting plan uses the same limit).
public let savedListingMaxAge: TimeInterval = 2 * 3600

/// Chooses the list for a pass. A refusal of the helper to ask again so soon is normal and no failure: the list
/// of the last successful run is used when it is younger than two hours, so that a switch turned on after that run
/// takes effect without another request to iCloud.
public func resolveListing(answer: ICloudListing, saved: ICloudListing?, now: Date = Date()) -> (listing: ICloudListing?, source: ListingSource) {
    if answer.isUsable { return (answer, .fresh) }
    if answer.error == "backoff" {
        if let saved, saved.isUsable, let generated = saved.generated {
            let age = now.timeIntervalSince1970 - generated
            if age >= 0, age < savedListingMaxAge { return (saved, .saved(ageSeconds: Int(age))) }
        }
        return (nil, .skipped(message: answer.message ?? "not asking iCloud again yet"))
    }
    return (nil, .failed(message: answer.message ?? answer.error ?? "unknown problem", needsSignIn: answer.error == "sign_in_needed"))
}
