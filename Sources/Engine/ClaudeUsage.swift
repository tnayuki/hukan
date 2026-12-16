import Foundation

/// Account-wide Claude subscription usage — the same figures claude.ai and Claude Code's own
/// `/usage` show: how much of the plan's rolling session window and weekly limits are spent.
///
/// This is *not* a dollar cost and *not* per-session — a Max/Pro plan bills no dollars, and the
/// limits are account-scoped. It is read with the `get_usage` control_request, which a live
/// session answers off the rate-limit headers it has already seen, so asking costs a line on a
/// stream that is open anyway.
///
/// It was `claude -p --output-format json "/usage"` first, and both halves of that were wrong.
/// The spawn cost ~2.6s and, because a slash command is a user message, every probe left a
/// session transcript behind: 2400 files in `~/.claude/projects` over six days, from a poll that
/// runs while the window is up. And the numbers had to be recovered from English prose
/// ("Current session: 18% used · resets Aug 21 at 9:29am"), which is Claude Code's own
/// undocumented rendering and would break on a wording change. The control request supplies
/// numbers directly, without starting a conversation.
enum ClaudeUsage {
  /// One limit bar: its label (`session` is implicit; weekly bars carry "all models", a model
  /// name, …), percent consumed, and when the window resets.
  struct Limit: Equatable {
    let label: String
    let percent: Int
    /// Nil for a window the engine reports without a reset time. Kept as a date rather than as
    /// the CLI's formatted string, so the view decides how to say it.
    let resetsAt: Date?
  }

  /// Either window may be absent. Subscription names alone do not identify the limits
  /// enabled for an account.
  struct Snapshot: Equatable {
    let session: Limit?
    let weekly: [Limit]
  }

  /// Reuse a live session whenever possible. Without one, a short-lived isolated
  /// process can answer the same control request without sending a user message.
  /// Coalesce simultaneous window launches and keep background reads infrequent.
  final class Probe {
    static let shared = Probe()
    private var client: ClaudeSession?
    private var waiting: [(Snapshot?) -> Void] = []
    private var lastStart: Date?
    private var cached: Snapshot?

    func read(_ completion: @escaping (Snapshot?) -> Void) {
      if client != nil {
        waiting.append(completion)
        return
      }
      if let lastStart, Date().timeIntervalSince(lastStart) < 300 {
        return completion(cached)
      }
      lastStart = Date()
      let probe = ClaudeSession(worktree: FileManager.default.temporaryDirectory)
      client = probe
      waiting.append(completion)
      func finish(_ value: Snapshot?) {
        guard self.client === probe else { return }
        self.client = nil
        probe.terminate()
        self.cached = value
        let callbacks = self.waiting
        self.waiting = []
        for callback in callbacks { callback(value) }
      }
      do {
        try probe.startUsageProbe()
      } catch { return finish(nil) }
      // A cold CLI may have the account windows before it has the model breakdown.
      // Keep that reading while giving the existing connection one chance to fill it in.
      var initial: Snapshot?
      probe.requestUsage { reply in
        initial = reply.flatMap(ClaudeUsage.parse)
        let limits = reply?["rate_limits"] as? [String: Any]
        if let initial, let rows = limits?["limits"] as? [Any], !rows.isEmpty {
          return finish(initial)
        }
        guard probe.isRunning, reply?["rate_limits_available"] as? Bool == true else {
          return finish(initial)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
          guard self.client === probe else { return }
          probe.requestUsage { finish($0.flatMap(ClaudeUsage.parse) ?? initial) }
        }
      }
      DispatchQueue.main.asyncAfter(deadline: .now() + 15) { finish(initial) }
    }
  }

  /// Read a `get_usage` reply. Nil when the account has no plan limits to report — an API-key,
  /// Bedrock or Vertex session, whose responses carry no rate-limit headers at all — which is
  /// the case the toolbar hides the indicator for.
  ///
  /// Prefer normalized limits, which also carry the model names. Some replies only
  /// supply `five_hour` and `seven_day`, with a null value for an absent window.
  static func parse(_ payload: [String: Any]) -> Snapshot? {
    guard let rateLimits = payload["rate_limits"] as? [String: Any] else { return nil }
    guard payload["rate_limits_available"] as? Bool != false else { return nil }

    func limit(_ row: [String: Any], _ field: String, label: String) -> Limit? {
      guard let value = row[field] as? NSNumber, CFGetTypeID(value) != CFBooleanGetTypeID(),
        (0...100).contains(value.doubleValue)
      else { return nil }
      let resetsAt = (row["resets_at"] as? String).flatMap(date(fromISO8601:))
      return Limit(label: label, percent: Int(value.doubleValue.rounded()), resetsAt: resetsAt)
    }
    var session: Limit?
    var weekly: [Limit] = []
    for row in rateLimits["limits"] as? [[String: Any]] ?? [] {
      switch row["group"] as? String {
      case "session":
        if let bar = limit(row, "percent", label: "session") { session = bar }
      case "weekly":
        let scope = row["scope"] as? [String: Any]
        let model = scope?["model"] as? [String: Any]
        let name = model?["display_name"] as? String ?? model?["id"] as? String
        if row["kind"] as? String == "weekly_scoped", name?.isEmpty != false { continue }
        if let bar = limit(row, "percent", label: name ?? "all models") { weekly.append(bar) }
      default:
        continue
      }
    }
    if session == nil, let row = rateLimits["five_hour"] as? [String: Any] {
      session = limit(row, "utilization", label: "session")
    }
    if !weekly.contains(where: { $0.label == "all models" }),
      let row = rateLimits["seven_day"] as? [String: Any],
      let week = limit(row, "utilization", label: "all models")
    {
      weekly.insert(week, at: 0)
    }
    if session == nil && weekly.isEmpty { return nil }
    return Snapshot(session: session, weekly: weekly)
  }

  /// The engine stamps `resets_at` with fractional seconds; a formatter without that option
  /// returns nil for every one of them, so both spellings are tried.
  static func date(fromISO8601 text: String) -> Date? {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    if let date = formatter.date(from: text) { return date }
    formatter.formatOptions = [.withInternetDateTime]
    return formatter.date(from: text)
  }
}
