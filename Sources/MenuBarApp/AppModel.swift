import AppKit
import Foundation
import MenuBarCore
import Network
import Photos
import UserNotifications

@MainActor
final class AppModel: ObservableObject {
    enum State: Equatable {
        case stopped
        case starting
        case idle
        case syncing(percent: Int, done: Int, total: Int)
        case waiting(seconds: Int)
        /// "Sync now" was pressed; icloudpd needs a moment to wake up
        case syncRequested
        case needsMFA
        case needsPassword
        /// a problem was found and the app is fixing it by itself
        case recovering
        /// automatic recovery did not help; details are in the log
        case error(String)
        /// iCloud no longer accepts the saved sign-in: the sync is paused until the user signs in again
        case needsSignIn(String)
    }

    @Published private(set) var state: State = .stopped
    @Published private(set) var activity: [ActivityFile] = AppModel.loadActivity()
    @Published var showActivity = DocMode.value == "activity"
    @Published private(set) var importedPaths: Set<String> = AppModel.loadImported()
    @Published private(set) var importStatus = ""
    /// photos deleted in Photos that wait for the user's confirmation (more than the limit at once)
    @Published private(set) var pendingDeletion: [TrashCandidate] = []
    @Published private(set) var deletionStatus = ""
    /// photos deleted in iCloud whose files / Photos copies wait for the user's confirmation
    @Published private(set) var pendingMirror = MirrorPlan()
    @Published private(set) var mirrorStatus = ""
    /// photos that are only in the Photos library (no file in the download folder): always wait for the user
    @Published private(set) var pendingLibrary = LibraryPlan()
    @Published private(set) var libraryStatus = ""
    /// files of photos that vanished from iCloud: always wait for the user
    @Published private(set) var pendingGone: [GoneCandidate] = []
    /// photos deleted permanently on the Mac that are still in iCloud's Recently Deleted: purge only after a confirmation
    @Published private(set) var pendingPurge: [MacDeleted] = []
    @Published private(set) var exportStatus = ""
    /// the sign-in (password and code in the browser) is shared by the menu, notifications and the settings
    let account = AccountModel()
    /// windows for the code and the password, so nobody has to open icloudpd's web page
    let prompter = InputPrompter()
    @Published var signingIn = false

    private var process: Process?
    private var stoppedByUser = false
    private var timer: Timer?
    private var lastDownloadedTotal = -1
    private var syncRequestedAt: Date?
    private var waitingAtRequest = 0
    private var termSource: DispatchSourceSignal?

    // automatic deletion (what was deleted in Photos is deleted from iCloud and/or the disk)
    private var autoDeleting = false
    private var mirroring = false
    private var lastMirrorSignature = ""
    private var mirroredPaths: Set<String> = AppModel.loadMirrored()
    private var mirrorBookkeeping = AppModel.loadBookkeeping()
    private var mirrorProblem = false
    private var libraryOffered = ""
    private var goneState = AppModel.loadGoneState()
    private var goneOffered = ""
    private var unobservedListing: ICloudListing?
    private var macDeletedLog: [MacDeleted] = AppModel.loadJSON("mac-deleted.json") ?? []
    /// Mac deletions seen through the change history that still have to go through the iCloud deletion path
    private var historyPending: [TrashCandidate] = AppModel.loadJSON("history-deletions.json") ?? []
    private var purgeOffered = ""

    private static func loadJSON<T: Decodable>(_ name: String) -> T? {
        guard let data = try? Data(contentsOf: supportFile(name)) else { return nil }
        return try? JSONDecoder().decode(T.self, from: data)
    }

    private static func saveJSON<T: Encodable>(_ value: T, _ name: String) {
        if let data = try? JSONEncoder().encode(value) { try? data.write(to: supportFile(name)) }
    }
    private var lastPendingSignature = ""
    private var deletedFromICloud: Set<String> = AppModel.loadDeletedFromICloud()
    private let notificationDelegate = NotificationDelegate()

    // import into Apple Photos
    private var importQueue: [String] = []
    private var importing = false
    private var importFailureNotified = false

    // automatic recovery
    private var logOffset: UInt64 = 0
    private var retries = 0
    private var lastFailureAt: Date?
    /// the arguments the running icloudpd was started with; when the settings no longer give the same, it restarts
    private var launchedArgs: [String] = []
    private var restartTask: Task<Void, Never>?
    /// false from the moment a problem is shown until a sync pass ends without an error; until then the
    /// problem stays in the header (icloudpd itself just reports "waiting" again after a failed pass)
    private var problemCleared = true
    private var lastLogTriggerAt = Date.distantPast
    private var recoveryTask: Task<Void, Never>?
    /// when the last "sign in again" notification was shown: a banner can be missed, but hourly ones are noise
    private var lastSignInNoticeAt: Date?
    private let signInNoticeInterval: TimeInterval = 6 * 3600
    /// the sign-in page opens by itself at most this often (each attempt is a sign-in request to Apple)
    private var lastAutoSignInAt: Date?
    private let retryDelays: [UInt64] = [30, 120, 300, 900, 1800]

    // The Mac just woke up and the network is not there yet: the first attempts then fail at once and the
    // sync would otherwise wait for the next scheduled pass, up to an hour. So the app watches the network.
    private let pathMonitor = NWPathMonitor()
    private var networkIsUp = true

    init() {
        Prefs.registerDefaults()
        if Bundle.main.bundleIdentifier != nil {
            let center = UNUserNotificationCenter.current()
            center.requestAuthorization(options: [.alert, .sound]) { _, _ in }
            center.delegate = notificationDelegate
            notificationDelegate.onAction = { [weak self] action in
                Task { @MainActor in self?.handleNotificationAction(action) }
            }
            center.setNotificationCategories([
                UNNotificationCategory(
                    identifier: "SIGN_IN",
                    actions: [UNNotificationAction(identifier: "signIn", title: "Sign in…", options: [.foreground])],
                    intentIdentifiers: [], options: []),
                UNNotificationCategory(
                    identifier: "CONFIRM_DELETE",
                    actions: [
                        UNNotificationAction(identifier: "confirmDelete", title: "Delete", options: [.destructive]),
                        UNNotificationAction(identifier: "skipDelete", title: "Not now", options: []),
                    ],
                    intentIdentifiers: [], options: []),
                UNNotificationCategory(
                    identifier: "CONFIRM_MIRROR",
                    actions: [
                        UNNotificationAction(identifier: "confirmMirror", title: "Delete", options: [.destructive]),
                        UNNotificationAction(identifier: "skipMirror", title: "Not now", options: []),
                    ],
                    intentIdentifiers: [], options: []),
            ])
        }
        // Never leave icloudpd running (it would keep port 8080) when the app goes away.
        NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: .main
        ) { [weak self] _ in MainActor.assumeIsolated { self?.terminateChild() } }
        signal(SIGTERM, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        source.setEventHandler { [weak self] in
            MainActor.assumeIsolated { self?.terminateChild() }
            exit(0)
        }
        source.resume()
        termSource = source
        NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in MainActor.assumeIsolated { self?.settingsMayHaveChanged() } }
        startLibraryWatch()
        startNetworkWatch()
        if UserDefaults.standard.bool(forKey: Prefs.startWatchingAtLaunch) {
            DispatchQueue.main.async { self.startWatching() }
        }
    }

    var isRunning: Bool { process?.isRunning == true }

    var iconName: String {
        switch state {
        case .stopped: return "icloud.slash"
        case .starting, .idle, .waiting: return "icloud"
        case .syncing, .syncRequested: return "arrow.triangle.2.circlepath.icloud"
        case .needsMFA, .needsPassword, .recovering: return "exclamationmark.icloud"
        case .error: return "xmark.icloud"
        case .needsSignIn: return "person.crop.circle.badge.exclamationmark"
        }
    }

    /// Short on purpose; the full story is in the log.
    var statusLine: String {
        switch state {
        case .stopped:
            let user = UserDefaults.standard.string(forKey: Prefs.username) ?? ""
            return user.trimmingCharacters(in: .whitespaces).isEmpty ? "No account linked" : "Stopped"
        case .starting: return "Starting…"
        case .idle: return "Idle"
        case .syncing(let percent, let done, let total):
            return total > 0 ? "Syncing \(done)/\(total) (\(percent) %)" : "Syncing…"
        case .waiting(let seconds):
            return "Up to date, next sync in \(seconds / 60) min"
        case .syncRequested: return "Syncing now…"
        case .needsMFA: return "Two-factor code needed"
        case .needsPassword: return "Password needed"
        case .recovering: return "Problem, fixing it…"
        case .error: return "Sync problem"
        case .needsSignIn: return "Sign in to iCloud"
        }
    }

    var hasProblem: Bool {
        switch state {
        case .recovering, .error, .needsSignIn: return true
        default: return false
        }
    }

    var needsSignIn: Bool {
        if case .needsSignIn = state { return true }
        return false
    }

    /// why the sign-in is needed, for the menu
    var signInReason: String {
        if case .needsSignIn(let reason) = state {
            return reason + ". Syncing is paused until you sign in."
        }
        return ""
    }

    /// Starts the sign-in: a page in the browser asks for the password and the two-factor code.
    func signIn() {
        guard !signingIn, !account.busy else { return }
        Task { await account.link(self) }
    }

    /// The sign-in did not work: stay in "Sign in", with the reason (the sync is not started again, it would
    /// only repeat the failed sign-in request to Apple).
    func signInFailed(_ reason: String) {
        recoveryTask?.cancel()
        set(.needsSignIn(reason))
    }

    var needsInput: Bool { state == .needsMFA || state == .needsPassword }

    var isSyncing: Bool {
        switch state {
        case .syncing, .syncRequested: return true
        default: return false
        }
    }

    /// Adds the deletions the app carries out to the history (Sync Activity), next to the downloads.
    func recordEvents(_ kind: ActivityFile.Kind, _ items: [TrashCandidate]) {
        guard !items.isEmpty else { return }
        let now = Date().timeIntervalSince1970
        let events = items.enumerated().map { index, item in
            ActivityFile(name: item.name, path: item.path, size: item.size > 0 ? item.size : nil,
                         time: now + Double(index) * 0.001, kind: kind.rawValue)
        }
        activity = (events + activity).sorted { $0.time > $1.time }.prefix(200).map { $0 }
        saveActivity()
    }

    private var downloadCount: Int { activity.filter { $0.event == .downloaded }.count }

    var activitySummary: String {
        if case .syncing(_, let done, let total) = state {
            return total > 0 ? "Syncing \(done) of \(total) files" : "Syncing…"
        }
        if state == .syncRequested { return "Syncing…" }
        return downloadCount == 0 ? "No files synced yet" : "\(downloadCount) files synced recently"
    }

    // MARK: - Start / stop

    func startWatching() {
        guard !isRunning else { return }
        Task {
            // something already answers on 8080: usually an icloudpd left over from another run
            if await StatusClient.fetch() != nil {
                if freePort() {
                    AppLog.write("stopped a leftover icloudpd that was holding port 8080")
                    try? await Task.sleep(nanoseconds: 1_500_000_000)
                    launch()
                } else {
                    giveUp(Failure(kind: .portInUse, summary: "Port 8080 is used by another program", detail: ""))
                }
            } else {
                launch()
            }
        }
    }

    func stopWatching() {
        recoveryTask?.cancel()
        retries = 0
        stoppedByUser = true
        process?.terminate()
    }

    func stopWatchingAndWait() async {
        stopWatching()
        for _ in 0..<50 where isRunning { try? await Task.sleep(nanoseconds: 100_000_000) }
    }

    private func terminateChild() {
        stoppedByUser = true
        if let p = process, p.isRunning {
            p.terminate()
            p.waitUntilExit()
        }
    }

    private func launch() {
        guard !isRunning else { return }
        lastDownloadedTotal = -1
        let d = UserDefaults.standard
        guard !(d.string(forKey: Prefs.username) ?? "").trimmingCharacters(in: .whitespaces).isEmpty else {
            AppLog.write("no Apple ID is linked yet")
            set(.stopped)  // a normal state, not an error
            return
        }
        let args = Launcher.watchArgs()
        launchedArgs = args
        let p = Launcher.makeProcess(args: args)
        let logURL = AppLog.url
        AppLog.write("starting sync")
        if let handle = AppLog.appendHandle() {  // append mode, so that the app's lines are not overwritten
            p.standardOutput = handle
            p.standardError = handle
        }
        logOffset = (try? FileManager.default.attributesOfItem(atPath: logURL.path)[.size] as? UInt64) ?? 0
        p.standardInput = FileHandle.nullDevice
        p.terminationHandler = { [weak self] proc in
            Task { @MainActor in self?.processEnded(proc) }
        }
        stoppedByUser = false
        do {
            try p.run()
            process = p
            set(.starting)
            startPolling()
        } catch {
            giveUp(Failure(kind: .other, summary: "Cannot start icloudpd", detail: error.localizedDescription))
        }
    }

    /// A sync setting was changed while icloudpd runs: it only knows the values it was started with, so it is
    /// restarted (after a pause, so that a few changes in a row cost one restart).
    private func settingsMayHaveChanged() {
        guard isRunning, Launcher.watchArgs() != launchedArgs else { return }
        restartTask?.cancel()
        restartTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard !Task.isCancelled, let self, self.isRunning, Launcher.watchArgs() != self.launchedArgs else { return }
            AppLog.write("settings changed, restarting the sync")
            await self.stopWatchingAndWait()
            self.startWatching()
        }
    }

    func syncNow() {
        guard isRunning else { return }
        if case .waiting(let seconds) = state { waitingAtRequest = seconds } else { waitingAtRequest = 0 }
        syncRequestedAt = Date()
        set(.syncRequested)  // show it at once instead of "Idle" until icloudpd has woken up
        Task { await StatusClient.resume() }
    }

    func openWebUI() { NSWorkspace.shared.open(webUIURL) }

    /// "Enter code…" / "Enter password…" of the menu: the window again (the web page is the fallback)
    func enterInput() {
        prompter.askAgain()
        Task {
            guard let status = await StatusClient.fetch() else { openWebUI(); return }
            prompter.check(status, user: (UserDefaults.standard.string(forKey: Prefs.username) ?? "")
                .trimmingCharacters(in: .whitespaces))
        }
    }

    func openPhotosApp() {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Photos") else { return }
        NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
    }
    func openLog() { NSWorkspace.shared.open(AppLog.url) }

    // MARK: - Process end and polling

    private func processEnded(_ proc: Process) {
        guard process === proc else { return }  // an older process that was already replaced
        timer?.invalidate()
        timer = nil
        process = nil
        let status = proc.terminationStatus
        let signalled = proc.terminationReason == .uncaughtSignal
        if case .needsSignIn = state { return }  // stopped on purpose until the user signs in
        if stoppedByUser || status == 0 {
            set(.stopped)
        } else if signalled && [SIGTERM, SIGINT, SIGHUP, SIGKILL].contains(status) {
            AppLog.write("icloudpd was stopped from outside (signal \(status))")
            set(.stopped)
        } else {
            AppLog.write("icloudpd exited with code \(status)")
            handleFailure(classifyFailure(tailLines(40)), processExited: true)
        }
    }

    private func startPolling() {
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in
            Task { @MainActor in await self?.poll() }
        }
    }

    private func poll() async {
        guard isRunning else { return }
        settingsMayHaveChanged()  // also catches changes made outside the app, which send no notification
        checkLogForFailure()
        guard let status = await StatusClient.fetch() else { return }  // web server not up yet
        prompter.check(status, user: (UserDefaults.standard.string(forKey: Prefs.username) ?? "")
            .trimmingCharacters(in: .whitespaces))
        if let total = status.downloadedTotal, total != lastDownloadedTotal {
            lastDownloadedTotal = total
            if let response = await StatusClient.fetchActivity() { merge(response.files) }
        }
        let progress = status.progress
        if state == .syncRequested, let requested = syncRequestedAt {
            // keep "Syncing now…" until the pass really started, or finished (the countdown restarted)
            let finished = status.state == "waiting" && progress.waitingSeconds > waitingAtRequest
            if status.state != "syncing", !finished, Date().timeIntervalSince(requested) < 90 { return }
        }
        switch state {
        case .recovering, .error, .needsSignIn:
            // keep showing the problem until a pass has worked
            if !problemCleared, status.state == "waiting" || status.state == "idle" { return }
        default: break
        }
        switch status.state {
        case "idle": set(.idle)
        case "syncing":
            set(.syncing(percent: progress.photosPercent, done: progress.photosCounter, total: progress.photosCount))
        case "waiting": set(.waiting(seconds: progress.waitingSeconds))
        case "need_mfa": set(.needsMFA)
        case "need_password": set(.needsPassword)
        default: set(.idle)  // supplied_* / checking_*: input accepted, being verified
        }
    }

    // MARK: - Network

    private func startNetworkWatch() {
        pathMonitor.pathUpdateHandler = { [weak self] path in
            let up = path.status == .satisfied
            Task { @MainActor in self?.networkChanged(up: up) }
        }
        pathMonitor.start(queue: DispatchQueue(label: "photos-sync.network"))
    }

    private func networkChanged(up: Bool) {
        let wasUp = networkIsUp
        networkIsUp = up
        guard up, !wasUp else { return }
        AppLog.write("the network is back")
        // a problem is being shown: try again now instead of waiting for the next attempt
        guard hasProblem, !stoppedByUser else { return }
        recoveryTask?.cancel()
        retries = 0
        if isRunning { syncNow() } else { startWatching() }
    }

    // MARK: - Automatic recovery

    /// icloudpd keeps running after a failed pass ("Error processing user …" and then waits for the
    /// next interval), so the log is the only place where such failures show up.
    private func checkLogForFailure() {
        let text = newLogText()
        if text.contains("have been downloaded") {  // a pass that ended without an error
            problemCleared = true
            retries = 0
        }
        guard text.contains("Error processing user") || text.contains("Traceback (most recent call last)"),
              Date().timeIntervalSince(lastLogTriggerAt) > 20 else { return }
        lastLogTriggerAt = Date()
        handleFailure(classifyFailure(tailLines(40)), processExited: false)
    }

    private func handleFailure(_ failure: Failure, processExited: Bool) {
        if let last = lastFailureAt, Date().timeIntervalSince(last) > 600 { retries = 0 }
        lastFailureAt = Date()
        AppLog.write("problem: \(failure.summary). \(failure.detail)")

        switch failure.kind {
        case .authRequired:
            giveUp(failure)
        case .portInUse:
            if retries < 3, freePort() {
                retries += 1
                AppLog.write("freed port 8080, restarting sync (\(retries)/3)")
                set(.recovering)
                scheduleRecovery(after: 2) { [weak self] in
                    guard let self else { return }
                    await self.stopWatchingAndWait()
                    self.startWatching()
                }
            } else {
                giveUp(failure)
            }
        case .network, .other:
            if failure.kind == .network, !networkIsUp {
                // no point in trying: the "the network is back" step above does it as soon as there is one
                AppLog.write("waiting for the network")
                set(.recovering)
                return
            }
            guard retries < retryDelays.count else { giveUp(failure); return }
            let delay = retryDelays[retries]
            retries += 1
            AppLog.write("trying again in \(delay) s (\(retries)/\(retryDelays.count))")
            set(.recovering)
            scheduleRecovery(after: delay) { [weak self] in
                guard let self else { return }
                if processExited { self.startWatching() } else { self.syncNow() }
            }
        }
    }

    private func scheduleRecovery(after seconds: UInt64, _ action: @escaping @MainActor () async -> Void) {
        recoveryTask?.cancel()
        recoveryTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: seconds * 1_000_000_000)
            guard !Task.isCancelled, self?.stoppedByUser == false || self?.process == nil else { return }
            await action()
        }
    }

    /// Automatic recovery is exhausted (or pointless): show a short error and explain in a notification.
    private func giveUp(_ failure: Failure) {
        AppLog.write("giving up: \(failure.summary). See the lines above for details.")
        if failure.kind == .authRequired { signInNeeded(failure); return }
        set(.error(failure.summary))
        guard UserDefaults.standard.bool(forKey: Prefs.notifyOnError) else { return }
        var body = failure.summary + "."
        switch failure.kind {
        case .authRequired: break
        case .portInUse: body += " Close the other program or restart your Mac."
        default: body += " Automatic recovery did not help."
        }
        if !failure.detail.isEmpty { body += "\n" + String(failure.detail.suffix(160)) }
        notify("iCloud sync problem", body)
    }

    /// iCloud does not accept the saved sign-in. icloudpd would repeat the failing request every interval, which
    /// only makes Apple refuse longer, so it is stopped. The icon and the menu say "Sign in", a notification
    /// asks, and (unless switched off) the sign-in page opens by itself, at most every few hours.
    private func signInNeeded(_ failure: Failure) {
        UserDefaults.standard.removeObject(forKey: Prefs.linkedAccount)
        recoveryTask?.cancel()
        retries = 0
        set(.needsSignIn(failure.summary))
        if isRunning {
            stoppedByUser = true
            process?.terminate()
        }
        let d = UserDefaults.standard
        if d.bool(forKey: Prefs.notifyOnError),
           lastSignInNoticeAt.map({ Date().timeIntervalSince($0) >= signInNoticeInterval }) ?? true {
            lastSignInNoticeAt = Date()
            notify("Sign in to iCloud again",
                   failure.summary + ". Syncing is paused. Click to sign in.", category: "SIGN_IN")
        }
        if d.bool(forKey: Prefs.autoSignIn), !signingIn,
           lastAutoSignInAt.map({ Date().timeIntervalSince($0) >= signInNoticeInterval }) ?? true {
            lastAutoSignInAt = Date()
            AppLog.write("asking for a new sign-in")
            signIn()
        }
    }

    /// Stops an icloudpd that is not ours and holds the web UI port (a leftover from an earlier run).
    @discardableResult
    private func freePort() -> Bool {
        var killed = false
        for pid in shell("/usr/sbin/lsof", ["-nP", "-iTCP:8080", "-sTCP:LISTEN", "-t"])
            .split(whereSeparator: \.isNewline).compactMap({ Int32($0) }) {
            if let p = process, p.processIdentifier == pid { continue }
            if shell("/bin/ps", ["-o", "command=", "-p", "\(pid)"]).contains("icloudpd") {
                kill(pid, SIGTERM)
                killed = true
            }
        }
        return killed
    }

    private func shell(_ path: String, _ args: [String]) -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return "" }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
    }

    private func newLogText() -> String {
        guard let handle = try? FileHandle(forReadingFrom: AppLog.url) else { return "" }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        if size < logOffset { logOffset = 0 }
        try? handle.seek(toOffset: logOffset)
        let data = (try? handle.readToEnd()) ?? Data()
        logOffset = size
        return String(decoding: data, as: UTF8.self)
    }

    private func tailLines(_ count: Int) -> [String] {
        guard let handle = try? FileHandle(forReadingFrom: AppLog.url) else { return [] }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        try? handle.seek(toOffset: size > 16_384 ? size - 16_384 : 0)
        let text = String(decoding: (try? handle.readToEnd()) ?? Data(), as: UTF8.self)
        return Array(text.split(separator: "\n", omittingEmptySubsequences: true).map(String.init).suffix(count))
    }

    // MARK: - State

    // MARK: - Automatic deletion

    private var lastDeletionTask: Task<Void, Never>?
    private var deletionRetries = 0
    private var exporting = false
    private var exportDeniedNotified = false

    // Deleting in Photos should reach iCloud soon, not at the next sync (up to an hour later): the app
    // watches the Photos database and checks for deleted photos shortly after it changed.
    private var libraryTimer: Timer?
    private var libraryStamp = Date.distantPast
    private var libraryChangedAt: Date?
    private var lastLibraryPassAt = Date.distantPast

    private func startLibraryWatch() {
        libraryStamp = libraryModified()
        libraryTimer = Timer.scheduledTimer(withTimeInterval: 15, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.checkLibrary() }
        }
    }

    private func libraryModified() -> Date {
        let database = URL(fileURLWithPath: UserDefaults.standard.string(forKey: Prefs.photosLibrary) ?? "")
            .appendingPathComponent("database")
        return ["Photos.sqlite", "Photos.sqlite-wal"].compactMap {
            (try? FileManager.default.attributesOfItem(atPath: database.appendingPathComponent($0).path))?[.modificationDate] as? Date
        }.max() ?? .distantPast
    }

    private func checkLibrary() {
        let d = UserDefaults.standard
        guard d.bool(forKey: Prefs.autoDeleteICloud) || d.bool(forKey: Prefs.autoDeleteDisk)
                || d.bool(forKey: Prefs.exportNewToDisk) || d.bool(forKey: Prefs.purgeICloud) else { return }
        let modified = libraryModified()
        if modified > libraryStamp {  // still changing: wait until it is quiet
            libraryStamp = modified
            libraryChangedAt = Date()
            return
        }
        // 20 s without changes, and not more often than once a minute (the deletion check copies the database)
        guard let changed = libraryChangedAt, Date().timeIntervalSince(changed) >= 20,
              Date().timeIntervalSince(lastLibraryPassAt) >= 60 else { return }
        libraryChangedAt = nil
        lastLibraryPassAt = Date()
        runSerialized { await self.autoDeletePass() }
        runSerialized { await self.exportPass() }
    }

    /// Deleting in both directions touches the same files, so the passes run one after another and never
    /// at the same time.
    private func runSerialized(_ work: @escaping @MainActor () async -> Void) {
        let previous = lastDeletionTask
        lastDeletionTask = Task {
            await previous?.value
            await work()
        }
    }

    private static func loadDeletedFromICloud() -> Set<String> {
        guard let data = try? Data(contentsOf: supportFile("deleted-from-icloud.json")),
              let ids = try? JSONDecoder().decode([String].self, from: data) else { return [] }
        return Set(ids)
    }

    private func saveDeletedFromICloud() {
        if let data = try? JSONEncoder().encode(deletedFromICloud.sorted()) {
            try? data.write(to: AppModel.supportFile("deleted-from-icloud.json"))
        }
    }

    /// Runs after every sync pass: what was deleted in Photos is deleted from iCloud and/or the disk,
    /// depending on the two switches in Settings. Above the limit it asks first.
    private func autoDeletePass() async {
        await historyPass()
        await autoDeleteInner()
        await purgePass()
    }

    // MARK: - Deleted on the Mac, also when the trash of Photos was emptied before the pass looked

    /// Photos' change history reports a photo that was deleted for good even if it was never seen in the trash (the
    /// user emptied it within a minute). Only photos of the download folder are known (see `PhotosHistory`).
    private func historyPass() async {
        let d = UserDefaults.standard
        guard d.bool(forKey: Prefs.autoDeleteICloud) || d.bool(forKey: Prefs.autoDeleteDisk) || d.bool(forKey: Prefs.purgeICloud),
              !needsSignIn else { return }
        if PHPhotoLibrary.authorizationStatus(for: .readWrite) == .notDetermined {
            _ = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        }
        let directory = d.string(forKey: Prefs.directory) ?? ""
        let tokenURL = AppModel.supportFile("photos-delete-token.data"), indexURL = AppModel.supportFile("photos-asset-index.json")
        let (index, result) = await Task.detached(priority: .utility) { () -> (LocalFileIndex, PhotosHistory.Result) in
            let files = LocalFileIndex(directory: directory)
            let names = Set(files.files.map { $0.name.uppercased() })
            return (files, PhotosHistory.look(tokenURL: tokenURL, indexURL: indexURL, knownNames: names))
        }.value
        if result.baseline { AppLog.write("info: started watching Photos' change history for deletions") }
        if !result.note.isEmpty { AppLog.write("info: \(result.note)") }
        guard !result.deleted.isEmpty else { return }
        AppLog.write("\(result.deleted.count) photo(s) were deleted on the Mac and are no longer in its trash")
        recordMacDeleted(&macDeletedLog, assets: result.deleted, now: Date().timeIntervalSince1970)
        AppModel.saveJSON(macDeletedLog, "mac-deleted.json")
        for asset in result.deleted {
            let path = index.files.first { $0.name.uppercased() == asset.name.uppercased() }?.path ?? ""
            let item = TrashCandidate(name: asset.name, size: asset.size, createdUnix: asset.created, trashedUnix: 0, path: path)
            if !historyPending.contains(where: { $0.id == item.id }) { historyPending.append(item) }
        }
        AppModel.saveJSON(historyPending, "history-deletions.json")
    }

    private func autoDeleteInner() async {
        let d = UserDefaults.standard
        let wantICloud = d.bool(forKey: Prefs.autoDeleteICloud)
        let wantDisk = d.bool(forKey: Prefs.autoDeleteDisk)
        guard wantICloud || wantDisk, !autoDeleting, !needsSignIn else { return }
        autoDeleting = true
        defer { autoDeleting = false }

        var options = Prefs.scanOptions
        options.maxCandidates = Int.max  // the confirmation limit below decides
        let scan: ScanResult
        do {
            scan = try await Task.detached { try scanTrashCandidates(options) }.value
        } catch {
            AppLog.write("automatic deletion skipped: \(error.localizedDescription)")
            return
        }
        let found = scan.candidates + historyPending.filter { pending in !scan.candidates.contains { $0.id == pending.id } }
        // A photo is forgotten only when it is no longer in Photos' trash (restored or emptied), and not when its
        // file is gone: icloudpd downloads a file again while its photo is still in iCloud, and handling it
        // again each time would delete the same file in a loop.
        deletedFromICloud.formIntersection(scan.trashedKeys)
        let work = found.filter { !deletedFromICloud.contains($0.id) }
        guard !work.isEmpty else { pendingDeletion = []; return }

        if d.bool(forKey: Prefs.confirmLargeDeletes), work.count > d.integer(forKey: Prefs.confirmThreshold) {
            askForConfirmation(work)
        } else {
            await performDeletion(work)
        }
    }

    /// The newest list of iCloud for the classification: the saved one if it is younger than two hours, otherwise
    /// this pass's own run (the helper's cool-down applies). nil when there is none: the caller waits.
    private func deleteSnapshot() async -> ICloudListing? {
        if let saved = ICloudLists.loadListing(), saved.isUsable, let generated = saved.generated,
           Date().timeIntervalSince1970 - generated < savedListingMaxAge { return saved }
        let answer = await ICloudLists.fetch(wantDeleted: true, wantHidden: true)
        guard answer.listing.isUsable else { return nil }
        ICloudLists.saveListing(answer.listing)
        unobservedListing = answer.listing  // the mirror pass of this sync takes it into account as a fresh run
        return answer.listing
    }

    private func askForConfirmation(_ items: [TrashCandidate]) {
        pendingDeletion = items
        let signature = items.map(\.id).sorted().joined(separator: ",")
        guard signature != lastPendingSignature else { return }  // already asked about exactly these
        lastPendingSignature = signature
        let d = UserDefaults.standard
        var targets: [String] = []
        if d.bool(forKey: Prefs.autoDeleteICloud) { targets.append("iCloud") }
        if d.bool(forKey: Prefs.autoDeleteDisk) { targets.append("the disk (to the Trash)") }
        AppLog.write("waiting for confirmation to delete \(items.count) photo(s)")
        notify(
            "Delete \(items.count) photos?",
            "\(items.count) photos deleted in Photos would be deleted from \(targets.joined(separator: " and ")). "
                + "That is more than your limit of \(d.integer(forKey: Prefs.confirmThreshold)), so please confirm.",
            category: "CONFIRM_DELETE")
    }

    private func handleNotificationAction(_ action: String) {
        switch action {
        case "confirmDelete": runSerialized { await self.confirmPendingDeletion() }
        case "skipDelete": AppLog.write("deletion skipped by the user")
        case "confirmMirror": runSerialized { await self.confirmPendingMirror() }
        case "skipMirror": AppLog.write("mirroring what changed in iCloud skipped by the user")
        case "signIn": signIn()
        default: break
        }
    }

    /// The user agreed: look again (the Photos library may have changed) and delete what is still waiting.
    private func confirmPendingDeletion() async {
        guard !autoDeleting else { return }
        autoDeleting = true
        defer { autoDeleting = false }
        let wanted = Set(pendingDeletion.map(\.id))
        var options = Prefs.scanOptions
        options.maxCandidates = Int.max
        guard let found = try? await Task.detached(operation: { try scanTrashCandidates(options).candidates }).value else { return }
        let work = found.filter { wanted.contains($0.id) }
        await performDeletion(work)
    }

    private func performDeletion(_ items: [TrashCandidate]) async {
        let d = UserDefaults.standard
        let wantICloud = d.bool(forKey: Prefs.autoDeleteICloud)
        let wantDisk = d.bool(forKey: Prefs.autoDeleteDisk)
        var summary: [String] = []
        var items = items

        if wantICloud {
            // Ask the newest list of iCloud first: a photo that is not in the active library would make
            // `--delete-list` read the whole library. Only photos that are there are sent.
            let snapshot = await deleteSnapshot()
            var send: [TrashCandidate] = []
            var waiting = Set<String>()
            for item in items {
                switch classifyForICloudDelete(item, snapshot: snapshot, goneState: goneState) {
                case .send: send.append(item)
                case .alreadyDeleted: AppLog.write("info: \(item.name) is already in Recently Deleted in iCloud: nothing to ask iCloud")
                case .hidden: AppLog.write("info: \(item.name) is hidden in iCloud: --delete-list cannot reach hidden photos, left as it is")
                case .gone(let why): AppLog.write("info: \(item.name) is gone from iCloud (\(why)): nothing to ask iCloud")
                case .noSnapshot:
                    AppLog.write("info: \(item.name) waits: no usable list of iCloud yet, it will be looked at in the next pass")
                    waiting.insert(item.id)
                }
            }
            items = items.filter { !waiting.contains($0.id) }  // also not moved to the Trash: iCloud was not asked
            guard !items.isEmpty else { return }
            let todo = send
            if !todo.isEmpty {
                deletionStatus = "Deleting \(todo.count) photo(s) from iCloud…"
                let result = await Deletion.deleteFromICloud(todo, dryRun: false)
                AppLog.write("automatic deletion from iCloud \(result.ok ? "done" : "failed"): \(result.output.suffix(300))")
                if result.ok {
                    deletionRetries = 0
                    recordEvents(.deletedICloud, todo)
                    summary.append("\(todo.count) deleted from iCloud")
                } else if !deleteListShouldRetry(exitCode: result.exitCode, output: result.output) {
                    // stopped by our own stop / unlink: not a failure of iCloud, the next pass decides again
                    AppLog.write("info: the deletion from iCloud was interrupted (exit code \(result.exitCode)); not retried, the next pass looks again")
                    deletionStatus = "Deleting from iCloud was interrupted."
                    return
                } else {
                    deletionRetries += 1
                    let willRetry = deletionRetries <= 3
                    deletionStatus = willRetry
                        ? "Deleting from iCloud failed, trying again in 5 minutes."
                        : "Deleting from iCloud failed, see the log."
                    if willRetry {
                        AppLog.write("deleting from iCloud failed, trying again in 5 minutes (\(deletionRetries)/3)")
                        Task { [weak self] in
                            try? await Task.sleep(nanoseconds: 300 * 1_000_000_000)
                            self?.runSerialized { await self?.autoDeletePass() }
                        }
                    } else if d.bool(forKey: Prefs.notifyOnError) {
                        notify("Deleting from iCloud failed", String(result.output.suffix(200)))
                    }
                    return  // keep the files: they are the only copy left
                }
            }
        }
        if wantDisk {
            let result = Deletion.moveToTrash(items)  // the iCloud step above returned early when it failed
            AppLog.write("moved \(result.moved) file(s) to the Trash. \(result.failures.joined(separator: "; "))")
            recordEvents(.trashedDisk, result.items)
            if result.moved > 0 { summary.append("\(result.moved) moved to the Trash") }
        }
        deletedFromICloud.formUnion(items.map(\.id))  // handled: not touched again while it stays in the trash
        saveDeletedFromICloud()
        if !historyPending.isEmpty {
            let handled = Set(items.map(\.id))
            historyPending.removeAll { handled.contains($0.id) }
            AppModel.saveJSON(historyPending, "history-deletions.json")
        }
        pendingDeletion = []
        lastPendingSignature = ""
        if !summary.isEmpty {
            deletionStatus = summary.joined(separator: ", ") + " at " + Date().formatted(date: .omitted, time: .shortened)
        }
    }

    // MARK: - What was deleted or hidden in iCloud: remove / hide it on the disk and in Photos

    private static func loadMirrored() -> Set<String> {
        guard let data = try? Data(contentsOf: supportFile("mirrored-from-icloud.json")),
              let paths = try? JSONDecoder().decode([String].self, from: data) else { return [] }
        return Set(paths)
    }

    private func saveMirrored() {
        if let data = try? JSONEncoder().encode(mirroredPaths.sorted()) {
            try? data.write(to: AppModel.supportFile("mirrored-from-icloud.json"))
        }
    }

    private static func loadBookkeeping() -> MirrorBookkeeping {
        guard let data = try? Data(contentsOf: supportFile("mirrored-hidden.json")),
              let book = try? JSONDecoder().decode(MirrorBookkeeping.self, from: data) else { return MirrorBookkeeping() }
        return book
    }

    private func saveBookkeeping() {
        if let data = try? JSONEncoder().encode(mirrorBookkeeping) {
            try? data.write(to: AppModel.supportFile("mirrored-hidden.json"))
        }
    }

    /// Runs after every sync pass, and asks iCloud (through the read-only helper, once) what is in "Recently Deleted"
    /// and "Hidden". Photos you deleted in iCloud are removed from the disk (moved to the Trash) and/or from Photos
    /// (macOS asks you to confirm that); photos you hid in iCloud are hidden in Photos (the file stays) and unhidden
    /// again when you unhide them. Depending on the switches in Settings. Above the limit it asks first.
    private func mirrorPass() async {
        let d = UserDefaults.standard
        let wantDeleted = d.bool(forKey: Prefs.mirrorDisk) || d.bool(forKey: Prefs.mirrorPhotos)
        let wantHidden = d.bool(forKey: Prefs.mirrorHidden)
        let wantGone = d.bool(forKey: Prefs.mirrorGone)
        guard wantDeleted || wantHidden || wantGone, !mirroring, !needsSignIn else { return }
        mirroring = true
        defer { mirroring = false }

        // both lists every time: a photo that is hidden and deleted is a deletion
        // the whole active library is only needed (and only read, once a week) for the "gone from iCloud" switch;
        // not for another library (--library), and only when files carry the id (name-id7)
        let goneUsable = wantGone && (d.string(forKey: Prefs.library) ?? "").trimmingCharacters(in: .whitespaces).isEmpty
            && (d.string(forKey: Prefs.fileMatchPolicy) ?? "") == "name-id7"
        let answer = await ICloudLists.fetch(wantDeleted: true, wantHidden: true, wantActive: goneUsable)
        if answer.listing.isUsable { ICloudLists.saveListing(answer.listing) }
        let resolved = resolveListing(answer: answer.listing, saved: ICloudLists.loadListing())
        let fresh: Bool
        switch resolved.source {
        case .fresh:
            fresh = true
        case .saved(let age):
            AppLog.write("info: iCloud is not asked again yet (\(answer.text)); using the list from \(age) s ago")
            // the list was made a moment ago by the deletion pass of this sync and not looked at for "gone" yet
            fresh = unobservedListing?.generated != nil && unobservedListing?.generated == resolved.listing?.generated
        case .skipped(let message):
            AppLog.write("info: skipped, \(message)")  // normal, no problem state
            return
        case .failed(let message, let needsSignIn):
            if needsSignIn {
                AppLog.write("checking what was deleted or hidden in iCloud needs a new sign-in")
            } else {
                AppLog.write("problem: checking what was deleted or hidden in iCloud failed. \(message.suffix(300))")
            }
            mirrorProblem = true
            mirrorStatus = needsSignIn ? "Sign in to iCloud again to check deletions." : "Checking iCloud failed, see the log."
            return
        }
        guard let listing = resolved.listing else { return }
        if fresh { unobservedListing = nil }
        let directory = d.string(forKey: Prefs.directory) ?? ""
        let index = await Task.detached { LocalFileIndex(directory: directory) }.value
        let useID7 = (d.string(forKey: Prefs.fileMatchPolicy) ?? "") == "name-id7"
        let plan = makeMirrorPlan(
            listing: listing, files: index, useID7: useID7, alreadyMirrored: mirroredPaths,
            bookkeeping: mirrorBookkeeping, mirrorDeleted: d.bool(forKey: Prefs.mirrorDisk) || d.bool(forKey: Prefs.mirrorPhotos),
            mirrorHidden: wantHidden, observe: fresh)
        if mirrorProblem { mirrorStatus = ""; mirrorProblem = false }
        mirroredPaths.formIntersection(plan.deletedPaths)  // forget files that are gone
        mirrorBookkeeping = plan.bookkeeping
        saveBookkeeping()
        if goneUsable { gonePass(listing, fresh: fresh, files: index.files) } else { pendingGone = [] }
        if d.bool(forKey: Prefs.mirrorLibrary) { await libraryPass(listing, filePlan: plan, observe: fresh) }
        guard !plan.isEmpty else { pendingMirror = MirrorPlan(); return }

        if d.bool(forKey: Prefs.confirmLargeDeletes), plan.photoCount > d.integer(forKey: Prefs.confirmThreshold) {
            askToConfirmMirror(plan)
        } else {
            await performMirror(plan)
        }
    }

    // MARK: - Deleted permanently on the Mac: purge in iCloud (irreversible, always confirmed)

    private func purgePass() async {
        guard UserDefaults.standard.bool(forKey: Prefs.purgeICloud), !needsSignIn else { pendingPurge = []; return }
        let snapshot = await deleteSnapshot()
        pendingPurge = purgeCandidates(log: macDeletedLog, snapshot: snapshot)
        guard !pendingPurge.isEmpty else { purgeOffered = ""; return }
        let signature = pendingPurge.compactMap(\.id7).sorted().joined(separator: ",")
        guard signature != purgeOffered else { return }
        purgeOffered = signature
        AppLog.write("waiting for confirmation: \(pendingPurge.count) photo(s) deleted permanently on the Mac are still in iCloud's Recently Deleted")
        notify("Photos Sync: \(pendingPurge.count) photos could be removed from iCloud for good",
               "You deleted them permanently on the Mac. They are still in iCloud's Recently Deleted. Open the menu to review them; nothing is removed before you confirm, and it cannot be undone.")
    }

    /// The button in the review window (after its own warning dialog).
    func applyPurge() {
        let alert = NSAlert()
        alert.alertStyle = .critical
        alert.messageText = "Remove \(pendingPurge.count) photos from iCloud for good?"
        alert.informativeText = "They were deleted permanently on the Mac. They will be removed from iCloud's Recently Deleted. This cannot be undone."
        alert.addButton(withTitle: "Remove for good")
        alert.addButton(withTitle: "Cancel")
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        runSerialized { await self.performPurge() }
    }

    func dismissPurge() {
        AppLog.write("purging from iCloud skipped by the user")
        pendingPurge = []
    }

    private func performPurge() async {
        guard !mirroring else { return }
        mirroring = true
        defer { mirroring = false }
        let items = pendingPurge
        guard !items.isEmpty else { return }
        appendAudit(mode: "PURGE", items: items.map(\.trashCandidate))
        let ids = items.compactMap(\.id7)
        AppLog.write("PURGE \(ids.count) photo(s) from iCloud: one request each, no retries")
        let result = await ICloudPurge.run(id7s: ids)
        let done = Set(result.purged ?? [])
        macDeletedLog.removeAll { entry in entry.id7.map { done.contains($0) } ?? false }
        AppModel.saveJSON(macDeletedLog, "mac-deleted.json")
        pendingPurge = pendingPurge.filter { !done.contains($0.id7 ?? "") }
        if result.ok {
            libraryStatus = "\(done.count) removed from iCloud for good at " + Date().formatted(date: .omitted, time: .shortened)
            AppLog.write("PURGE done: \(done.count) removed. Skipped: \(result.skipped ?? [:])")
        } else {
            libraryStatus = "Removing from iCloud stopped: \(result.message ?? "see the log")"
            AppLog.write("problem: PURGE stopped after \(done.count) photo(s): \(result.error ?? "") \(result.message ?? "") (failed: \(result.failed ?? "-")); nothing is retried")
        }
    }

    // MARK: - Photos that vanished from iCloud entirely: never automatic

    private static func loadGoneState() -> GoneState {
        guard let data = try? Data(contentsOf: supportFile("gone-observations.json")),
              let state = try? JSONDecoder().decode(GoneState.self, from: data) else { return GoneState() }
        return state
    }

    private func saveGoneState() {
        if let data = try? JSONEncoder().encode(goneState) { try? data.write(to: AppModel.supportFile("gone-observations.json")) }
    }

    /// A photo that is in no list of iCloud (not active, not Recently Deleted, not Hidden) in two complete runs a day
    /// apart is offered; the user confirms the list every time. Only fresh, complete runs count.
    private func gonePass(_ listing: ICloudListing, fresh: Bool, files: [LocalFile]) {
        if fresh {
            let now = Date().timeIntervalSince1970
            if recordGoneRun(state: &goneState, listing: listing, files: files, now: now) {
                AppLog.write("info: looked for photos gone from iCloud (\(listing.activeCount ?? 0) photos in the library)")
            } else if let note = listing.activeNote {
                AppLog.write("info: photos gone from iCloud: the library list is not trusted this time (\(note))")
            }
            if !recordRecentGoneRun(state: &goneState, listing: listing, files: files, now: now), let note = listing.recentActiveNote {
                AppLog.write("info: the window of the newest photos is not used this time (\(note))")
            }
            saveGoneState()
        }
        pendingGone = allGoneCandidates(state: goneState, files: files)
        guard !pendingGone.isEmpty else { goneOffered = ""; return }
        let signature = pendingGone.map(\.id7).sorted().joined(separator: ",")
        guard signature != goneOffered else { return }
        goneOffered = signature
        AppLog.write("waiting for confirmation: \(pendingGone.count) photo(s) gone from iCloud")
        notify("Photos Sync: \(pendingGone.count) photos are gone from iCloud",
               "They are in no list of iCloud any more, probably deleted permanently. Open the menu to review them; nothing is deleted before you confirm.")
    }

    private func performGone() async {
        guard !mirroring else { return }
        mirroring = true
        defer { mirroring = false }
        let items = pendingGone.map(\.item).filter { FileManager.default.fileExists(atPath: $0.path) }
        guard !items.isEmpty else { pendingGone = []; return }
        appendAudit(mode: "GONE-DELETE", items: items)
        switch await PhotosDelete.delete(items) {  // macOS asks for its own confirmation
        case .deleted(let count, let notInPhotos, let deleted):
            AppLog.write("gone from iCloud: deleted \(count) photo(s) from Photos (\(notInPhotos) were not in Photos)")
            recordEvents(.deletedPhotos, deleted)
        case .cancelled:
            AppLog.write("deleting from Photos was cancelled in the system dialog; the files stay")
            libraryStatus = "Photos: cancelled"
            return
        case .denied:
            libraryStatus = "Not allowed to change Photos."
            return
        case .failed(let message):
            AppLog.write("problem: deleting from Photos failed. \(message)")
            libraryStatus = "Deleting from Photos failed, see the log."
            return
        }
        let result = Deletion.moveToTrash(items)
        AppLog.write("gone from iCloud: moved \(result.moved) file(s) to the Trash. \(result.failures.joined(separator: "; "))")
        recordEvents(.trashedDisk, result.items)
        for candidate in pendingGone where items.contains(where: { $0.path == candidate.file.path }) { goneState.entries[candidate.id7] = nil }
        saveGoneState()
        pendingGone = []
        goneOffered = ""
        libraryStatus = "\(result.moved) gone from iCloud: deleted from Photos, moved to the Trash at " + Date().formatted(date: .omitted, time: .shortened)
    }

    // MARK: - Photos that exist only in the Photos library: never automatic

    /// Matches the iCloud lists with the library itself (name, size and date; read only) for photos that have no
    /// file in the download folder. Whatever matches is only offered: the user confirms the list every time.
    private func libraryPass(_ listing: ICloudListing, filePlan: MirrorPlan, observe: Bool) async {
        let d = UserDefaults.standard
        guard await PHPhotoLibrary.requestAuthorization(for: .readWrite) == .authorized else {
            libraryStatus = "Not allowed to read Photos."
            return
        }
        let all = (listing.deleted ?? []) + (listing.hidden ?? [])
        let library = await Task.detached(priority: .utility) { PhotosLibraryReader.candidates(near: all) }.value
        let plan = makeLibraryPlan(
            listing: listing, library: library, handledID7: filePlan.handledID7, handledNames: filePlan.handledNames,
            bookkeeping: mirrorBookkeeping, mirrorDeleted: d.bool(forKey: Prefs.mirrorPhotos),  // these photos have no file: only Photos is meant
            mirrorHidden: d.bool(forKey: Prefs.mirrorHidden), observe: observe)
        mirrorBookkeeping = plan.bookkeeping
        saveBookkeeping()
        pendingLibrary = plan
        if plan.ambiguous + plan.partial > 0 {
            AppLog.write("library match: \(plan.ambiguous) ambiguous and \(plan.partial) partial match(es) skipped")
        }
        guard !plan.isEmpty else { libraryOffered = ""; return }
        let signature = (plan.deletions + plan.hides).map(\.library.localId).sorted().joined(separator: ",")
            + "|" + plan.unhides.map(\.localId).sorted().joined(separator: ",")
        guard signature != libraryOffered else { return }
        libraryOffered = signature
        AppLog.write("waiting for confirmation: \(plan.deletions.count) to delete, \(plan.hides.count) to hide, \(plan.unhides.count) to unhide in Photos (no file on disk)")
        notify("Photos Sync: \(plan.count) photos in Photos wait",
               "\(plan.deletions.count) deleted, \(plan.hides.count) hidden and \(plan.unhides.count) unhidden in iCloud. "
                   + "They have no file in the download folder, so they are never changed by themselves: open the menu to review them.")
    }

    func dismissLibraryPlan() {
        AppLog.write("changes to photos that are only in Photos / gone from iCloud skipped by the user")
        pendingLibrary = LibraryPlan()
        pendingGone = []
    }

    /// The user confirmed the list in the review window. iCloud is not asked again; a list older than two hours is dropped.
    func applyLibraryPlan() {
        runSerialized {
            if !self.pendingLibrary.isEmpty { await self.performLibraryPlan() }
            if !self.pendingGone.isEmpty { await self.performGone() }
        }
    }

    private func performLibraryPlan() async {
        guard !mirroring else { return }
        mirroring = true
        defer { mirroring = false }
        let plan = pendingLibrary
        guard Date().timeIntervalSince(plan.generated) < 2 * 3600 else {
            AppLog.write("the list of photos waiting for confirmation is out of date; it will be made again")
            pendingLibrary = LibraryPlan()
            libraryOffered = ""
            return
        }
        func audit(_ mode: String, _ names: [(String, Int64)]) {
            appendAudit(mode: mode, items: names.map { TrashCandidate(name: $0.0, size: 0, createdUnix: $0.1, trashedUnix: 0, path: "") })
        }
        var summary: [String] = []
        if !plan.deletions.isEmpty {
            audit("LIB-DELETE", plan.deletions.map { ($0.library.displayName, $0.library.created) })
            switch await PhotosDelete.delete(localIdentifiers: plan.deletions.map(\.library.localId)) {
            case .deleted(let count, _, _):
                if count > 0 { summary.append("\(count) deleted from Photos") }
                for m in plan.deletions { mirrorBookkeeping.markLibraryUnhidden([m.asset.id7]) }
            case .cancelled: summary.append("Photos: cancelled"); AppLog.write("deleting from Photos was cancelled in the system dialog")
            case .denied: libraryStatus = "Not allowed to change Photos."; return
            case .failed(let message): AppLog.write("problem: deleting from Photos failed. \(message)"); libraryStatus = "Deleting from Photos failed, see the log."; return
            }
        }
        if !plan.hides.isEmpty {
            audit("LIB-HIDE", plan.hides.map { ($0.library.displayName, $0.library.created) })
            if case .changed(let count, _, _) = await PhotosHide.setHidden(true, localIdentifiers: plan.hides.map(\.library.localId)) {
                mirrorBookkeeping.markLibraryHidden(plan.hides.map { ($0.asset.id7, $0.library.localId, $0.library.displayName) })
                if count > 0 { summary.append("\(count) hidden in Photos") }
            } else { AppLog.write("problem: hiding in Photos failed or is not allowed") }
        }
        if !plan.unhides.isEmpty {
            audit("LIB-UNHIDE", plan.unhides.map { ($0.name, 0) })
            if case .changed(let count, _, _) = await PhotosHide.setHidden(false, localIdentifiers: plan.unhides.map(\.localId)) {
                mirrorBookkeeping.markLibraryUnhidden(plan.unhides.map(\.id7))
                if count > 0 { summary.append("\(count) unhidden in Photos") }
            } else { AppLog.write("problem: unhiding in Photos failed or is not allowed") }
        }
        saveBookkeeping()
        pendingLibrary = LibraryPlan()
        libraryOffered = ""
        if !summary.isEmpty { libraryStatus = summary.joined(separator: ", ") + " at " + Date().formatted(date: .omitted, time: .shortened) }
    }

    private func mirrorTargets() -> String {
        let d = UserDefaults.standard
        var targets: [String] = []
        if d.bool(forKey: Prefs.mirrorPhotos) { targets.append("Photos") }
        if d.bool(forKey: Prefs.mirrorDisk) { targets.append("the disk (to the Trash)") }
        return targets.joined(separator: " and ")
    }

    private func describe(_ plan: MirrorPlan) -> String {
        var parts: [String] = []
        if !plan.deletionPhotos.isEmpty { parts.append("\(plan.deletionPhotos.count) deleted (removed from \(mirrorTargets()))") }
        if !plan.hides.isEmpty { parts.append("\(plan.hides.count) hidden (hidden in Photos)") }
        if !plan.unhides.isEmpty { parts.append("\(plan.unhides.count) unhidden (unhidden in Photos)") }
        return parts.joined(separator: ", ")
    }

    private func askToConfirmMirror(_ plan: MirrorPlan) {
        pendingMirror = plan
        let signature = (plan.deletions.map(\.path) + plan.hides.map(\.id7) + plan.unhides.map { "u" + $0.id7 }).sorted()
            .joined(separator: ",")
        guard signature != lastMirrorSignature else { return }  // already asked about exactly these
        lastMirrorSignature = signature
        AppLog.write("waiting for confirmation: \(describe(plan)) in iCloud")
        notify(
            "Mirror \(plan.photoCount) iCloud changes?",
            "In iCloud: \(describe(plan)). That is more than your limit of "
                + "\(UserDefaults.standard.integer(forKey: Prefs.confirmThreshold)), so please confirm.",
            category: "CONFIRM_MIRROR")
    }

    /// The panel row: a dialog instead of the notification buttons.
    func confirmMirrorInteractively() {
        let alert = NSAlert()
        alert.messageText = "Mirror \(pendingMirror.photoCount) iCloud changes?"
        alert.informativeText = "In iCloud: \(describe(pendingMirror)). "
            + "Photos asks for its own confirmation before deleting, and deleted photos stay in Recently Deleted there."
        alert.addButton(withTitle: "Mirror")
        alert.addButton(withTitle: "Cancel")
        NSApp.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertFirstButtonReturn { runSerialized { await self.confirmPendingMirror() } }
    }

    /// The user agreed. iCloud is not asked again (that would break the "once per pass" rule of the helper), so the
    /// plan of the last look is used; one that is older than two hours is dropped and made again by the next pass.
    private func confirmPendingMirror() async {
        guard !mirroring else { return }
        mirroring = true
        defer { mirroring = false }
        var plan = pendingMirror
        guard Date().timeIntervalSince(plan.generated) < 2 * 3600 else {
            AppLog.write("the iCloud changes waiting for confirmation are out of date; they will be checked again")
            pendingMirror = MirrorPlan()
            lastMirrorSignature = ""
            return
        }
        plan.deletions = plan.deletions.filter { FileManager.default.fileExists(atPath: $0.path) }
        await performMirror(plan)
    }

    private func performMirror(_ plan: MirrorPlan) async {
        let d = UserDefaults.standard
        var summary: [String] = []
        defer {
            if !summary.isEmpty {
                mirrorStatus = summary.joined(separator: ", ") + " at " + Date().formatted(date: .omitted, time: .shortened)
            }
        }
        let deleted = await performDeletions(plan.deletions, summary: &summary)
        if !deleted { return }  // not allowed or failed: the other parts wait for the next pass as well

        if d.bool(forKey: Prefs.mirrorHidden) {
            if !plan.hides.isEmpty { await performHide(true, plan.hides, summary: &summary) }
            if !plan.unhides.isEmpty { await performHide(false, plan.unhides, summary: &summary) }
        }
        pendingMirror = MirrorPlan()
        lastMirrorSignature = ""
    }

    /// Returns false when the rest of the pass should not go on.
    private func performDeletions(_ items: [TrashCandidate], summary: inout [String]) async -> Bool {
        let d = UserDefaults.standard
        guard !items.isEmpty else { return true }

        if d.bool(forKey: Prefs.mirrorPhotos) {
            mirrorStatus = "Removing from Photos…"
            switch await PhotosDelete.delete(items) {
            case .deleted(let count, let notInPhotos, let deleted):
                AppLog.write("deleted \(count) photo(s) from Photos (\(notInPhotos) were not in Photos)")
                recordEvents(.deletedPhotos, deleted)
                if count > 0 { summary.append("\(count) deleted from Photos") }
            case .cancelled:
                AppLog.write("deleting from Photos was cancelled in the system dialog")
                summary.append("Photos: cancelled")
            case .denied:
                AppLog.write("problem: Photos Sync is not allowed to change the Photos library")
                if d.bool(forKey: Prefs.notifyOnError) {
                    notify("Photos Sync cannot delete from Photos",
                           "Allow it in System Settings, Privacy & Security, Photos.")
                }
                mirrorStatus = "Not allowed to delete from Photos."
                mirroredPaths.formUnion(items.map(\.path))  // do not ask again every hour
                saveMirrored()
                return false
            case .failed(let message):
                AppLog.write("problem: deleting from Photos failed. \(message)")
                mirrorStatus = "Deleting from Photos failed, see the log."
                return false  // not marked as done: tried again next time
            }
        }
        if d.bool(forKey: Prefs.mirrorDisk) {
            let result = Deletion.moveToTrash(items)
            AppLog.write("moved \(result.moved) file(s) to the Trash. \(result.failures.joined(separator: "; "))")
            recordEvents(.trashedDisk, result.items)
            if result.moved > 0 { summary.append("\(result.moved) moved to the Trash") }
        }
        mirroredPaths.formUnion(items.map(\.path))
        saveMirrored()
        return true
    }

    /// Hides (or unhides) the photos in Photos. A photo that is not in Photos is tried again next time when hiding;
    /// when unhiding, there is nothing left to unhide, so it is forgotten.
    private func performHide(_ hidden: Bool, _ entries: [(id7: String, item: TrashCandidate)], summary: inout [String]) async {
        let verb = hidden ? "hide" : "unhide"
        appendAudit(mode: hidden ? "HIDE" : "UNHIDE", items: entries.map(\.item))
        switch await PhotosHide.setHidden(hidden, entries.map(\.item)) {
        case .changed(let count, let notInPhotos, let items):
            AppLog.write("\(verb) in Photos: \(count) changed, \(notInPhotos) were not in Photos")
            let paths = Set(items.map(\.path))
            let done = entries.filter { paths.contains($0.item.path) }
            if hidden {
                mirrorBookkeeping.markHidden(done)
            } else {
                mirrorBookkeeping.markUnhidden(entries.map(\.id7))
            }
            saveBookkeeping()
            recordEvents(hidden ? .hiddenPhotos : .unhiddenPhotos, items)
            if count > 0 { summary.append("\(count) \(hidden ? "hidden" : "unhidden") in Photos") }
        case .denied:
            AppLog.write("problem: Photos Sync is not allowed to change the Photos library")
            mirrorStatus = "Not allowed to change Photos."
        case .failed(let message):
            AppLog.write("problem: \(verb) in Photos failed. \(message)")
            mirrorStatus = "Changing Photos failed, see the log."
        }
    }

    // MARK: - Photos you add to Photos yourself: save a copy to the download folder

    private var exportTokenURL: URL { AppModel.supportFile("photos-change-token.data") }

    /// Called when the switch is turned on: only photos added from now on are saved.
    func resetExportBaseline() {
        try? FileManager.default.removeItem(at: exportTokenURL)
        exportStatus = "Watching for new photos in Photos from now on."
        runSerialized { await self.exportPass() }
    }

    private func exportPass() async {
        let d = UserDefaults.standard
        guard d.bool(forKey: Prefs.exportNewToDisk), !exporting else { return }
        exporting = true
        defer { exporting = false }
        let directory = d.string(forKey: Prefs.directory) ?? ""
        let outcome = await PhotosExport.run(directory: directory,
                                             folderStructure: d.string(forKey: Prefs.folderStructure) ?? "{:%Y/%m/%d}",
                                             tokenURL: exportTokenURL)
        switch outcome {
        case .baselineSet:
            exportStatus = "Watching for new photos in Photos from now on."
        case .saved(let items, let skipped):
            guard !items.isEmpty else { return }
            recordEvents(.savedFromPhotos, items)
            // they come from Photos: they must not be imported into Photos again
            importedPaths.formUnion(items.map(\.path))
            saveImported()
            exportFailureReset()
            AppLog.write("saved \(items.count) file(s) from Photos to the download folder (\(skipped) came from it)")
            exportStatus = "Saved \(items.count) file(s) from Photos at " + Date().formatted(date: .omitted, time: .shortened)
        case .denied:
            AppLog.write("problem: Photos Sync is not allowed to read the Photos library")
            exportStatus = "Not allowed to read Photos."
            if !exportDeniedNotified, d.bool(forKey: Prefs.notifyOnError) {
                exportDeniedNotified = true
                notify("Photos Sync cannot read Photos", "Allow it in System Settings, Privacy & Security, Photos.")
            }
        case .failed(let message):
            AppLog.write("problem: \(message)")
            exportStatus = "Saving from Photos failed, see the log."
        }
    }

    private func exportFailureReset() { exportDeniedNotified = false }

    // MARK: - Import into Apple Photos

    private static func supportFile(_ name: String) -> URL {
        let dir = dataHome().appendingPathComponent("Library/Application Support/icloudpd-menubar", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent(name)
    }

    private static var importedStoreURL: URL { supportFile("imported.json") }

    /// The list of synced files survives restarts of the app and of icloudpd.
    private static func loadActivity() -> [ActivityFile] {
        guard let data = try? Data(contentsOf: supportFile("activity.json")),
              let files = try? JSONDecoder().decode([ActivityFile].self, from: data) else { return [] }
        return files
    }

    private func saveActivity() {
        if let data = try? JSONEncoder().encode(activity) {
            try? data.write(to: AppModel.supportFile("activity.json"))
        }
    }

    private static func loadImported() -> Set<String> {
        guard let data = try? Data(contentsOf: importedStoreURL),
              let paths = try? JSONDecoder().decode([String].self, from: data) else { return [] }
        return Set(paths)
    }

    private func saveImported() {
        if let data = try? JSONEncoder().encode(importedPaths.sorted()) {
            try? data.write(to: AppModel.importedStoreURL)
        }
    }

    /// Files in the download folder that were not imported into Photos yet.
    func notImportedFiles() -> [String] {
        let root = UserDefaults.standard.string(forKey: Prefs.directory) ?? ""
        guard let walker = FileManager.default.enumerator(at: URL(fileURLWithPath: root),
                                                          includingPropertiesForKeys: [.isRegularFileKey]) else { return [] }
        var paths: [String] = []
        for case let url as URL in walker where PhotosImport.fileExtensions.contains(url.pathExtension.lowercased()) {
            if !importedPaths.contains(url.path) { paths.append(url.path) }
        }
        return paths.sorted()
    }

    /// Imports everything downloaded so far that is not in Photos yet (asked for explicitly by the user).
    func importExistingFiles() {
        enqueueImport(notImportedFiles(), force: true)
    }

    private func enqueueImport(_ paths: [String], force: Bool = false) {
        guard force || UserDefaults.standard.bool(forKey: Prefs.autoImportToPhotos) else { return }
        let queued = Set(importQueue)
        importQueue += paths.filter { !importedPaths.contains($0) && !queued.contains($0) }
        Task { await drainImportQueue() }
    }

    private func drainImportQueue() async {
        guard !importing else { return }
        importing = true
        defer { importing = false }
        var imported = 0
        while !importQueue.isEmpty {
            let batch = Array(importQueue.prefix(25))
            importQueue.removeFirst(batch.count)
            let existing = batch.filter { FileManager.default.fileExists(atPath: $0) }
            importStatus = "Importing \(existing.count) file(s) into Photos…"
            let result = await PhotosImport.run(paths: existing)
            if result.ok {
                importedPaths.formUnion(batch)
                saveImported()
                imported += existing.count
                importFailureNotified = false
                AppLog.write("imported \(existing.count) file(s) into Photos")
            } else {
                importQueue.insert(contentsOf: batch, at: 0)
                importStatus = "Import into Photos failed: \(result.message)"
                AppLog.write("problem: import into Photos failed. \(result.message)")
                if !importFailureNotified, UserDefaults.standard.bool(forKey: Prefs.notifyOnError) {
                    importFailureNotified = true
                    notify("Import into Photos failed", result.message)
                }
                return
            }
        }
        if imported > 0 {
            importStatus = "Imported \(imported) file(s) into Photos, last at "
                + Date().formatted(date: .omitted, time: .shortened)
        }
    }

    /// Keeps the history across icloudpd restarts: new entries first, no duplicates, at most 200.
    private func merge(_ files: [ActivityFile]) {
        let known = Set(activity.map(\.id))
        let fresh = files.filter { !known.contains($0.id) }
        enqueueImport(fresh.reversed().map(\.path))  // oldest first
        var seen = Set<String>()
        activity = (files + activity)
            .sorted { $0.time > $1.time }
            .filter { seen.insert($0.id).inserted }
            .prefix(200)
            .map { $0 }
        saveActivity()
    }

    private func set(_ new: State) {
        guard new != state else { return }
        let old = state
        state = new
        switch new {
        case .recovering, .error, .needsSignIn:
            switch old {
            case .recovering, .error, .needsSignIn: break
            default: problemCleared = false
            }
        default: break
        }
        if case .waiting = new {
            if case .waiting = old {} else {  // a sync pass just finished
                runSerialized { await self.autoDeletePass() }
                runSerialized { await self.mirrorPass() }
                runSerialized { await self.exportPass() }
            }
        }
        switch new {
        case .idle, .syncing, .waiting:
            // the sync works, so the Apple ID is linked
            lastSignInNoticeAt = nil
            let user = (UserDefaults.standard.string(forKey: Prefs.username) ?? "").trimmingCharacters(in: .whitespaces)
            if !user.isEmpty, UserDefaults.standard.string(forKey: Prefs.linkedAccount) != user {
                UserDefaults.standard.set(user, forKey: Prefs.linkedAccount)
            }
        case .needsMFA where old != .needsMFA && UserDefaults.standard.bool(forKey: Prefs.notifyOnInput):
            notify("iCloud needs a code", "A window asks for it. If you closed it, open the menu and choose “Enter code…”.")
        case .needsPassword where old != .needsPassword && UserDefaults.standard.bool(forKey: Prefs.notifyOnInput):
            notify("iCloud needs a password", "A window asks for it. If you closed it, open the menu and choose “Enter password…”.")
        default: break
        }
    }

    private func notify(_ title: String, _ body: String, category: String? = nil) {
        guard Bundle.main.bundleIdentifier != nil else { return }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        if let category { content.categoryIdentifier = category }
        UNUserNotificationCenter.current().add(
            UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
    }
}
