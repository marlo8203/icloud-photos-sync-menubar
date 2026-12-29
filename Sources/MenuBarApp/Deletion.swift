import Foundation
import MenuBarCore
import UserNotifications

/// Shared by the "Review iCloud deletions" window and the automatic deletion during sync.
enum Deletion {
    /// Deletes the photos in iCloud with `icloudpd --delete-list`. iCloud keeps them in "Recently Deleted"
    /// for about 30 days. A dry run only reports what would happen.
    static func deleteFromICloud(_ items: [TrashCandidate], dryRun: Bool) async -> (ok: Bool, output: String, exitCode: Int32) {
        guard !items.isEmpty else { return (true, "", 0) }
        let listURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("icloudpd-delete-\(UUID().uuidString).txt")
        defer { try? FileManager.default.removeItem(at: listURL) }
        do { try writeDeleteList(items, to: listURL) } catch {
            return (false, "Cannot write list: \(error.localizedDescription)", -1)
        }
        var args = Launcher.commonArgs() + [
            "--password-provider", "keyring",
            "--delete-list", listURL.path,
            "--delete-list-max", "\(items.count)",  // the limit is enforced by the app before this point
        ]
        if dryRun { args.append("--dry-run") }
        appendAudit(mode: dryRun ? "DRY-RUN" : "DELETE", items: items)
        let (code, text) = await Launcher.runOnce(args: args)
        let ok = deleteListSucceeded(exitCode: code, output: text)
        return (ok, text + (ok ? "" : "\n(exit code \(code))"), code)
    }

    /// Moves the downloaded files to the Trash, so they can still be restored from there.
    static func moveToTrash(_ items: [TrashCandidate]) -> (moved: Int, failures: [String], items: [TrashCandidate]) {
        var moved = 0
        var movedItems: [TrashCandidate] = []
        var failures: [String] = []
        for item in items {
            guard FileManager.default.fileExists(atPath: item.path) else { continue }  // already gone: nothing to do
            do {
                try FileManager.default.trashItem(at: URL(fileURLWithPath: item.path), resultingItemURL: nil)
                moved += 1
                movedItems.append(item)
            } catch {
                failures.append("\(item.name): \(error.localizedDescription)")
            }
        }
        appendAudit(mode: "TRASH", items: items)
        return (moved, failures, movedItems)
    }
}

/// Receives the buttons of a notification ("Delete" / "Not now").
final class NotificationDelegate: NSObject, UNUserNotificationCenterDelegate {
    var onAction: ((String) -> Void)?

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping () -> Void) {
        // a click on the banner itself starts the sign-in when the notification asks to sign in again
        let clicked = response.actionIdentifier == UNNotificationDefaultActionIdentifier
        onAction?(clicked && response.notification.request.content.categoryIdentifier == "SIGN_IN"
            ? "signIn" : response.actionIdentifier)
        completionHandler()
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .list])
    }
}
