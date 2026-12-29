import Foundation

/// Response of icloudpd's `GET /api/status` (needs the repo version of icloudpd).
struct APIStatus: Decodable {
    struct Progress: Decodable {
        let photosCount: Int
        let photosCounter: Int
        let photosPercent: Int
        let lastMessage: String?
        let waitingSeconds: Int
    }
    let state: String
    let status: String
    let currentUser: String?
    let error: String?
    let progress: Progress
    let downloadedTotal: Int?  // missing in older icloudpd versions
}

/// One file downloaded by icloudpd (`GET /api/activity`).
struct ActivityFile: Codable, Identifiable, Hashable {
    let name: String
    let path: String
    let size: Int64?
    let time: Double
    /// nil for a download (what icloudpd reports); the app adds the deletions it carries out
    var kind: String? = nil
    var id: String { "\(kind ?? "downloaded")|\(path)|\(time)" }

    enum Kind: String {
        case downloaded
        case deletedICloud
        case deletedPhotos
        case trashedDisk
        case hiddenPhotos
        case unhiddenPhotos
        case savedFromPhotos
    }

    var event: Kind { Kind(rawValue: kind ?? "") ?? .downloaded }
}

struct ActivityResponse: Decodable {
    let total: Int
    let files: [ActivityFile]
}

enum StatusClient {
    static func fetch() async -> APIStatus? {
        var request = URLRequest(url: webUIURL.appendingPathComponent("api/status"))
        request.timeoutInterval = 2
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try? decoder.decode(APIStatus.self, from: data)
    }

    static func fetchActivity() async -> ActivityResponse? {
        var request = URLRequest(url: webUIURL.appendingPathComponent("api/activity"))
        request.timeoutInterval = 2
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return try? JSONDecoder().decode(ActivityResponse.self, from: data)
    }

    /// Sends what the user typed to icloudpd's web UI, the same request as the form of its page.
    /// Returns the HTTP status and the text of the answer (nil without an answer).
    static func postForm(_ path: String, _ fields: [String: String]) async -> (status: Int, body: String)? {
        var request = URLRequest(url: webUIURL.appendingPathComponent(path))
        request.httpMethod = "POST"
        request.timeoutInterval = 10
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        request.httpBody = fields.map { key, value in
            key + "=" + (value.addingPercentEncoding(withAllowedCharacters: allowed) ?? "")
        }.joined(separator: "&").data(using: .utf8)
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              let http = response as? HTTPURLResponse else { return nil }
        return (http.statusCode, String(decoding: data, as: UTF8.self))
    }

    /// Asks Apple for a new two-factor code (needs an icloudpd with the "Send a new code" button).
    /// Returns what to tell the user.
    static func requestNewCode() async -> String {
        guard let answer = await postForm("code/resend", [:]), answer.status == 200 else {
            return "A new code could not be requested. Try again in a minute."
        }
        // the answer is a one-line HTML fragment: <span>message</span>
        return answer.body.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Ends the waiting period and starts the next sync run immediately.
    static func resume() async {
        var request = URLRequest(url: webUIURL.appendingPathComponent("resume"))
        request.httpMethod = "POST"
        request.timeoutInterval = 2
        _ = try? await URLSession.shared.data(for: request)
    }
}
