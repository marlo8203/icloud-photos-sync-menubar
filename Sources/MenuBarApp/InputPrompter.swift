import AppKit

/// Asks for the two-factor code and the password in a window of the app, so nobody has to find a web page:
/// icloudpd waits for them in its web UI, and this sends what the user types to the same address.
@MainActor
final class InputPrompter {
    enum CodeChoice {
        case submit(String)
        case resend
        case cancel
    }

    private var showing = false
    /// the waits (need_mfa / need_password) whose window the user closed; asked again at the next wait
    private var dismissed: Set<String> = []

    /// Call with every status. Opens a window when icloudpd waits for a code or a password.
    func check(_ status: APIStatus, user: String) {
        let state = status.state
        for wait in ["need_mfa", "need_password"] where state != wait { dismissed.remove(wait) }
        guard !showing, state == "need_mfa" || state == "need_password", !dismissed.contains(state) else { return }
        showing = true
        let error = status.error
        Task {
            await ask(state: state, user: user, error: error)
            showing = false
        }
    }

    /// "Enter code…" in the menu: ask again even if the window was closed before.
    func askAgain() { dismissed.removeAll() }

    private func ask(state: String, user: String, error: String?) async {
        var message = error
        while true {
            if state == "need_mfa" {
                switch Self.askCode(user: user, message: message) {
                case .cancel:
                    dismissed.insert(state)
                    return
                case .resend:
                    message = await StatusClient.requestNewCode()
                case .submit(let code):
                    guard let answer = await StatusClient.postForm("code", ["code": code]), answer.status == 200 else {
                        message = "A code has six digits."
                        continue
                    }
                    guard let verdict = await Self.verdict(for: state) else { return }
                    message = verdict
                }
            } else {
                guard let password = Self.askPassword(user: user, message: message) else {
                    dismissed.insert(state)
                    return
                }
                guard let answer = await StatusClient.postForm("password", ["password": password]),
                      answer.status == 200 else {
                    message = "The password was not accepted."
                    continue
                }
                guard let verdict = await Self.verdict(for: state) else { return }
                message = verdict
            }
        }
    }

    /// Waits for icloudpd to check what was sent. nil: accepted (or nothing more to ask); else the reason.
    private static func verdict(for state: String) async -> String? {
        for _ in 0..<30 {
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            guard let status = await StatusClient.fetch() else { continue }
            if status.state == state, let error = status.error { return error }
            if status.state != state, !status.state.hasPrefix("supplied"), !status.state.hasPrefix("checking") {
                return nil
            }
        }
        return nil
    }

    private static func askCode(user: String, message: String?) -> CodeChoice {
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 240, height: 24))
        field.placeholderString = "123 456"
        let alert = NSAlert()
        alert.messageText = "Enter the iCloud code"
        alert.informativeText = (message.map { $0 + "\n\n" } ?? "")
            + "Apple sent a six-digit code to your devices for \(user). Type the newest one; spaces do not matter."
        alert.accessoryView = field
        alert.addButton(withTitle: "Submit")
        alert.addButton(withTitle: "Send a New Code")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = field
        NSApp.activate(ignoringOtherApps: true)
        switch alert.runModal() {
        case .alertFirstButtonReturn:
            return .submit(field.stringValue.filter { "0123456789".contains($0) })
        case .alertSecondButtonReturn:
            return .resend
        default:
            return .cancel
        }
    }

    private static func askPassword(user: String, message: String?) -> String? {
        let field = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 240, height: 24))
        let alert = NSAlert()
        alert.messageText = "Enter the Apple ID password"
        alert.informativeText = (message.map { $0 + "\n\n" } ?? "")
            + "The password of \(user) is needed to sign in to iCloud. It is saved in the macOS keychain."
        alert.accessoryView = field
        alert.addButton(withTitle: "Sign In")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = field
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn, !field.stringValue.isEmpty else { return nil }
        return field.stringValue
    }
}
