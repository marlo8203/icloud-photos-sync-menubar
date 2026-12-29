import MenuBarCore
import SwiftUI

/// Lists the photos that are only in the Photos library (no file in the download folder) and that iCloud says were
/// deleted or hidden. Nothing happens until the user presses the button.
struct LibraryReviewView: View {
    @EnvironmentObject var app: AppModel

    var body: some View {
        let plan = app.pendingLibrary
        VStack(alignment: .leading, spacing: 10) {
            Text("Photos that are only in Photos").font(.headline)
            Text("These photos have no file in the download folder. They match a photo of iCloud's Recently Deleted or Hidden by original file name, size and date. Nothing is changed until you confirm; macOS asks once more before it deletes.")
                .font(.callout).foregroundStyle(.secondary)
            if plan.isEmpty && app.pendingGone.isEmpty && app.pendingPurge.isEmpty {
                Text("Nothing waits.").foregroundStyle(.secondary)
            }
            List {
                if !plan.deletions.isEmpty {
                    Section("Delete from Photos (\(plan.deletions.count))") {
                        ForEach(plan.deletions, id: \.library.localId) { row($0.library.displayName, $0.reason) }
                    }
                }
                if !plan.hides.isEmpty {
                    Section("Hide in Photos (\(plan.hides.count))") {
                        ForEach(plan.hides, id: \.library.localId) { row($0.library.displayName, $0.reason) }
                    }
                }
                if !app.pendingGone.isEmpty {
                    Section("Gone from iCloud: delete from Photos and move the file to the Trash (\(app.pendingGone.count))") {
                        ForEach(app.pendingGone, id: \.id7) { row($0.file.name, $0.reason) }
                    }
                }
                if !app.pendingPurge.isEmpty {
                    Section("Remove from iCloud for good (\(app.pendingPurge.count))") {
                        ForEach(app.pendingPurge, id: \.name) { row($0.name, "deleted permanently on the Mac: remove from iCloud for good (cannot be undone)") }
                    }
                }
                if !plan.unhides.isEmpty {
                    Section("Unhide in Photos (\(plan.unhides.count))") {
                        ForEach(plan.unhides, id: \.localId) { row($0.name, "no longer hidden in iCloud (twice in a row); the app hid it") }
                    }
                }
            }
            .frame(minHeight: 220)
            HStack {
                Text("Skipped as unclear: \(plan.ambiguous + plan.partial)").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Not now") { app.dismissLibraryPlan() }.disabled(plan.isEmpty && app.pendingGone.isEmpty)
                Button("Apply \(plan.count + app.pendingGone.count) changes") { app.applyLibraryPlan() }
                    .keyboardShortcut(.defaultAction).disabled(plan.isEmpty && app.pendingGone.isEmpty)
            }
            if !app.pendingPurge.isEmpty {
                HStack {
                    Spacer()
                    Button("Not now (purge)") { app.dismissPurge() }
                    Button("Remove \(app.pendingPurge.count) from iCloud for good…", role: .destructive) { app.applyPurge() }
                }
            }
            if !app.libraryStatus.isEmpty { Text(app.libraryStatus).font(.callout).foregroundStyle(.secondary) }
        }
        .padding(16)
        .frame(minWidth: 520, minHeight: 380)
    }

    private func row(_ name: String, _ reason: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(name)
            Text(reason).font(.caption).foregroundStyle(.secondary)
        }
    }
}
