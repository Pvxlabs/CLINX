import AppKit
import Foundation

/// Local-only shortcut from an observed task to its tmux session.
///
/// The Observer stays read-only: this type only builds a shell command and asks
/// Terminal.app to run it on this Mac. It never writes to the engine or the session.
enum TmuxSessionAccess {
    static let templateKey = "monitor.tmuxOpenCommand"
    static let defaultTemplate = "ssh {host} -t {command}"

    /// Stored template, falling back to the documented SSH form. `{host}` and
    /// `{command}` are replaced with shell-quoted values.
    static var template: String {
        let stored = UserDefaults.standard.string(forKey: templateKey)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return stored.isEmpty ? defaultTemplate : stored
    }

    static func command(for task: ObservedTask,
                        template: String = TmuxSessionAccess.template) -> String? {
        guard let attach = task.tmuxAttachCommand else { return nil }
        let host = task.hostText.trimmingCharacters(in: .whitespacesAndNewlines)
        let quotedAttach = shellQuoted(attach)
        let hasHost = !host.isEmpty && host != "—"

        if template.contains("{host}") && !hasHost {
            // A host-less task is already local; SSH would target nothing.
            return attach
        }
        var command = template
        if hasHost {
            command = command.replacingOccurrences(of: "{host}", with: shellQuoted(host))
        }
        if command.contains("{command}") {
            command = command.replacingOccurrences(of: "{command}", with: quotedAttach)
        }
        return command
    }

    /// Single-quote a shell argument so session names cannot inject commands.
    static func shellQuoted(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// Escape a command for an AppleScript string literal used by `do script`.
    static func appleScriptLiteral(_ value: String) -> String {
        let escaped = value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
        return "\"\(escaped)\""
    }

    @MainActor
    static func open(_ task: ObservedTask) {
        guard let command = command(for: task) else { return }
        let script = """
        tell application "Terminal"
            activate
            do script \(appleScriptLiteral(command))
        end tell
        """
        var error: NSDictionary?
        NSAppleScript(source: script)?.executeAndReturnError(&error)
    }
}
