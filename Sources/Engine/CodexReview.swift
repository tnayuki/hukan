import Foundation

/// What Codex's reviewer answered, when the session lets it decide the escalations
/// (`CodexSandbox.autoReview`).
///
/// Only what it did not let through is worth a line. What it approved runs and is drawn as any
/// command is; a refusal leaves a call that did nothing, and the reason is in this notification
/// alone. Codex marks its shape as unstable, so everything but the status may be missing.
enum CodexReview {
  static func refusal(_ params: [String: Any]) -> String? {
    guard let review = params["review"] as? [String: Any] else { return nil }
    let verdict: String
    switch review["status"] as? String {
    case "denied": verdict = "Auto-review denied"
    case "timedOut": verdict = "Auto-review timed out, so this did not run:"
    default: return nil
    }
    let subject = subject(params["action"] as? [String: Any] ?? [:])
    let line = [verdict, subject ?? "a request"].joined(separator: " ")
    guard let reason = review["rationale"] as? String, !reason.isEmpty else { return line }
    return line + " — " + reason
  }

  private static func subject(_ action: [String: Any]) -> String? {
    let text: String?
    switch action["type"] as? String {
    case "command":
      text = (action["command"] as? String).map(CodexHistory.userShellCommand)
    case "execve":
      text = (action["argv"] as? [String])?.joined(separator: " ")
    case "applyPatch":
      text = (action["files"] as? [String])?.joined(separator: ", ")
    case "networkAccess": text = action["host"] as? String
    case "mcpToolCall": text = action["toolName"] as? String
    default: text = nil
    }
    guard let line = text?.split(whereSeparator: \.isNewline).first, !line.isEmpty else {
      return nil
    }
    return line.count > 90 ? line.prefix(90) + "…" : String(line)
  }
}
