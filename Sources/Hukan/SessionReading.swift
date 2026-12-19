import Foundation

/// `ccd_session_mgmt`'s two reading tools: a page of another session's transcript
/// (`list_events`) and a search across the window's transcripts (`search_session_transcripts`).
///
/// Both read the calling engine's own store, as the transcript pane and the rail's search do.
/// For Claude, `ClaudeSessionStore.history` returns the live branch of the session's current
/// conversation, so a rolled-back branch, a subagent's sidechain and a conversation a reset
/// replaced are none of them read. Reading asks nobody — the desktop app asks only in managed
/// deployments, which hukan has none of — and a session another process holds is read like any
/// other, since only acting on one is refused (`docs/rail.md`). The files are read off the main
/// thread: a transcript runs to tens of megabytes, and the search reads every one in the window.
///
/// What comes back is another session's text, which may say anything — including words shaped as
/// instructions — so both answers open with `SessionManagementMCP.untrustedNote`. In a page, every
/// line of a block's header is hukan's own words and everything the transcript wrote is indented
/// under it, broken at every line separator a reader may break at, so a forged header or page
/// marker reads as text.
enum SessionReading {
  /// The longest a message's text runs in a block before it is cut, and a tool result's.
  static let messageCap = 4_000
  static let resultCap = 600

  /// The id of each of `records`, oldest first: the uuid of the line it came from, with `#2`,
  /// `#3` on the further records one line gave, and `start` for the reset note heading a new
  /// conversation, which no line of it holds. Cheap, so a whole conversation's are taken to find
  /// a cursor; blocks are drawn only for the page (`page`).
  static func ids(_ records: [HistoryRecord]) -> [String] {
    var seen: [String: Int] = [:]
    return records.map { record in
      guard let line = record.lineUUID else { return "start" }
      let count = seen[line, default: 0] + 1
      seen[line] = count
      return count == 1 ? line : "\(line)#\(count)"
    }
  }

  /// A page of `records`: the newest `limit` before the one `before` names (all of them when
  /// nil), stopping short where the next block would carry the page past `cap` characters —
  /// never before one block, so a page always moves. Only the blocks weighed for the page are
  /// drawn. `range` is where the page stands among `records`; `older` is the id to pass back for
  /// the records before it, nil when the page reaches the start. Nil for a `before` that names
  /// no record.
  static func page(_ records: [HistoryRecord], limit: Int, before: String?, cap: Int)
    -> (blocks: [String], range: Range<Int>, older: String?)?
  {
    let ids = ids(records)
    var end = ids.count
    if let before {
      guard let index = ids.firstIndex(of: before) else { return nil }
      end = index
    }
    var start = end
    var size = 0
    var blocks: [String] = []
    while start > 0, end - start < limit {
      let next = block(records[start - 1])
      if start < end, size + next.count + 2 > cap { break }
      size += next.count + 2
      blocks.append(next)
      start -= 1
    }
    return (blocks.reversed(), start..<end, start > 0 ? ids[start] : nil)
  }

  /// One record as a block: a header line of hukan's own words — its time and what it is, and
  /// nothing the transcript wrote — and under it, indented, everything the transcript did.
  static func block(_ record: HistoryRecord) -> String {
    let time = "[" + (record.stamp.map(WorkspaceWindowController.stamp) ?? "no time") + "] "
    switch record.kind {
    case .userText(let body):
      var head = "user:"
      var lines: [String] = []
      if let titles = record.reports {
        head = "report of side sessions (sent by hukan, not typed by the user):"
        lines.append(
          indented("from " + titles.map { "\u{201C}\($0)\u{201D}" }.joined(separator: ", ")))
      } else if let from = record.from {
        head = "message from another session (not typed by the user):"
        lines.append(indented("from \u{201C}\(from)\u{201D}"))
      }
      lines.append(indented(cut(body, at: messageCap)))
      if !record.images.isEmpty { lines.append("  [\(images(record.images.count))]") }
      return ([time + head] + lines.filter { !$0.isEmpty }).joined(separator: "\n")
    case .assistantText(let body):
      return time + "assistant:\n" + indented(cut(body, at: messageCap))
    case .apiError(let body):
      return time + "API error (the turn failed):\n" + indented(cut(body, at: messageCap))
    case .conversationReset(let trigger):
      return time + Transcript.conversationResetNote(trigger: trigger)
    case .userShell(let command, let exitCode):
      var head = time + "shell command the user ran with `!`, outside a turn"
      if let exitCode { head += " (exit code \(exitCode))" }
      head += ":\n" + indented(cut(command, at: messageCap), by: "    ")
      guard let output = record.result?.text, !output.isEmpty else { return head }
      return head + "\n  output:\n" + indented(cut(output, at: resultCap), by: "    ")
    case .toolUse(let name, let input):
      var call = name
      if let argument = Transcript.toolArgument(tool: name, input: input) {
        call += ": " + argument.summary
      }
      var head = time + "tool call"
      if let changes = record.changes {
        head += " (+\(changes.added) −\(changes.removed) lines)"
      }
      head += ":\n" + indented(call, by: "    ")
      guard let result = record.result else {
        return head + "\n  no result recorded (interrupted, or still running)"
      }
      var outcome = result.isError ? "error" : "ok"
      if !result.images.isEmpty { outcome += ", \(images(result.images.count))" }
      let returned = indented(cut(result.text, at: resultCap), by: "    ")
      return head + "\n  result (\(outcome))" + (returned.isEmpty ? "" : ":\n" + returned)
    }
  }

  /// Whether a session holds every word of `query`, as the rail's search decides it
  /// (`SessionRailViewController.matches`, over the session's label — its title and tags — and its
  /// transcript as the rail reads it), and if so a snippet of where: the first record holding the
  /// first word, else the first holding any, with that record's time — or the title, when the
  /// words are only in the label.
  static func firstMatch(
    of query: String, label: String, title: String, in records: [HistoryRecord]
  ) -> (snippet: String, stamp: Date?)? {
    let terms = SessionRailViewController.terms(query)
    guard !terms.isEmpty,
      SessionRailViewController.matches(
        terms, label: label, gate: SessionRailViewController.gateText(records))
    else { return nil }
    for wanted in [[terms[0]], terms] {
      for record in records {
        for part in SessionRailViewController.searchableParts(record) {
          let text = part as NSString
          for term in wanted {
            let found = text.range(of: term, options: .caseInsensitive)
            guard found.location != NSNotFound else { continue }
            return (
              SessionRailViewController.snippet(
                in: text, around: found.location, length: found.length, lead: 80, trail: 120),
              record.stamp
            )
          }
        }
      }
    }
    return (oneLine(title), nil)
  }

  private static func images(_ count: Int) -> String {
    count == 1 ? "1 image" : "\(count) images"
  }

  /// `text` no longer than `limit` characters, with a note of what was cut.
  static func cut(_ text: String, at limit: Int) -> String {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard trimmed.count > limit else { return trimmed }
    return String(trimmed.prefix(limit)) + "\n[… \(trimmed.count - limit) more characters cut]"
  }

  /// `text`'s lines, broken at every separator a reader may break a line at — CR LF, a lone CR,
  /// NEL, U+2028 and U+2029 as well as LF — so none of them can carry text out from under its
  /// indent. CR LF is one `Character` in Swift, which is why splitting on "\n" alone missed it.
  static func lines(_ text: String) -> [String] {
    text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: .newlines)
  }

  /// `text` on one line, its line breaks as spaces — for a transcript's value put in a line of
  /// hukan's own.
  static func oneLine(_ text: String) -> String {
    lines(text).joined(separator: " ")
  }

  /// Every line of `text` moved in under a header, which no line of it can then pass for.
  static func indented(_ text: String, by prefix: String = "  ") -> String {
    guard !text.isEmpty else { return "" }
    return lines(text).map { prefix + $0 }.joined(separator: "\n")
  }
}

extension WorkspaceWindowController {
  /// `list_events`: a page of another session's current conversation.
  func listEvents(
    _ call: HukanMCP.Call, from caller: AgentSession, done: @escaping (HukanMCP.Outcome) -> Void
  ) {
    typealias Tool = SessionManagementMCP
    let target: AgentSession
    switch sessionTarget(call, for: caller) {
    case .success(let session): target = session
    case .failure(let refusal): return done(.error(refusal.message))
    }
    guard target !== caller else {
      return done(
        .error(
          "list_events reads another session; this session's own conversation is already in "
            + "your context."))
    }
    var limit = Tool.eventsDefaultLimit
    if let asked = call.arguments["limit"] {
      guard let number = asked as? NSNumber, number.intValue >= 1 else {
        return done(.error("`limit` must be a number of events, 1 or more"))
      }
      limit = min(number.intValue, Tool.eventsMaxLimit)
    }
    let before = call.string("before_uuid")?.trimmingCharacters(in: .whitespacesAndNewlines)
      .nilIfEmpty
    let title = "\u{201C}\(SessionReading.oneLine(target.title ?? "New session"))\u{201D}"
    let sessionID = ClaudeSessionStore.name(target.id)
    guard let home = workspace.historyDirectory(of: target) else {
      return done(.text("\(title) has no transcript to read: its worktree is not in this window."))
    }
    let id = target.id
    if target.engine == .codex {
      guard let thread = target.codexThread else {
        return done(.text("\(title) has no transcript yet."))
      }
      let render: ([CodexServer.Object]?) -> Void = { turns in
        DispatchQueue.global(qos: .userInitiated).async {
          let outcome: HukanMCP.Outcome
          if let turns = turns ?? CodexHistory.localTurns(thread, includeImageViews: true) {
            outcome = Self.eventsPage(
              CodexHistory.snapshot(turns: turns).records, limit: limit, before: before,
              heading: "\(title) (session_id \(sessionID))")
          } else {
            outcome = .error("Could not read this Codex thread.")
          }
          DispatchQueue.main.async { done(outcome) }
        }
      }
      if target.engine.unavailableReason != nil { return render(nil) }
      return CodexHistory.read(thread: thread, directory: home, reader: target.codexReader) {
        render(try? $0.get())
      }
    }
    DispatchQueue.global(qos: .userInitiated).async {
      let outcome: HukanMCP.Outcome
      if let history = ClaudeSessionStore.history(id: id, worktree: home) {
        outcome = Self.eventsPage(
          history.records, limit: limit, before: before,
          heading: "\(title) (session_id \(sessionID))")
      } else {
        outcome = .text("\(title) has no transcript yet: nothing has been said in it.")
      }
      DispatchQueue.main.async { done(outcome) }
    }
  }

  private static func eventsPage(
    _ records: [HistoryRecord], limit: Int, before: String?, heading: String
  ) -> HukanMCP.Outcome {
    guard
      let page = SessionReading.page(
        records, limit: limit, before: before, cap: SessionManagementMCP.eventsCharacterCap)
    else {
      return .error(
        "No event \(before ?? "") in that session's current conversation; pass a "
          + "next_before_uuid an earlier list_events gave, or none for the latest events.")
    }
    var lines = [SessionManagementMCP.untrustedNote, ""]
    if page.blocks.isEmpty {
      lines.append("\(heading): no events before that one.")
    } else {
      lines.append(
        "\(heading), its current conversation: events \(page.range.lowerBound + 1)–"
          + "\(page.range.upperBound) of \(records.count), oldest first.")
      lines.append("")
      lines.append(page.blocks.joined(separator: "\n\n"))
    }
    lines.append("")
    lines.append("--- end of the other session's text ---")
    if let older = page.older {
      lines.append("next_before_uuid: \(older) (pass it as before_uuid for the older events)")
    } else if !page.blocks.isEmpty {
      lines.append("This page reaches the start of the conversation.")
    }
    return .text(lines.joined(separator: "\n"))
  }

  /// `search_session_transcripts`: the window's other sessions that hold every word of the query,
  /// as the rail's search decides it, one hit each, most recently active first.
  func searchTranscripts(
    _ call: HukanMCP.Call, from caller: AgentSession, done: @escaping (HukanMCP.Outcome) -> Void
  ) {
    typealias Tool = SessionManagementMCP
    let query = (call.string("query") ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    guard query.count >= Tool.searchMinimumQuery else {
      return done(
        .error("`query` must be at least \(Tool.searchMinimumQuery) characters to search for."))
    }
    let includeArchived = call.arguments["include_archived"] as? Bool ?? false
    var limit = Tool.searchDefaultLimit
    if let asked = call.arguments["limit"] {
      guard let number = asked as? NSNumber, number.intValue >= 1 else {
        return done(.error("`limit` must be a number of sessions, 1 or more"))
      }
      limit = min(number.intValue, Tool.searchMaxLimit)
    }
    // Snapshotted here: a session is not to be touched off the main thread.
    let isCodex = caller.engine == .codex
    let candidates:
      [(id: UUID, title: String, label: String, archived: Bool, home: URL, thread: CodexThread?)] =
        workspace.sessions
        .filter { session in
          session !== caller && session.engine == caller.engine
            && (includeArchived || !workspace.isArchived(session))
        }
        .sorted { lastActivity(of: $0) > lastActivity(of: $1) }
        .compactMap { session in
          guard let home = workspace.transcriptHome(of: session) else { return nil }
          return (
            session.id, session.title ?? "New session",
            SessionRailViewController.searchLabel(of: session),
            workspace.archivedSessionIDs.contains(session.id), home, session.codexThread
          )
        }
    DispatchQueue.global(qos: .userInitiated).async {
      var hits: [[String: Any]] = []
      var stoppedShort = false
      for candidate in candidates {
        // Some sessions are left unread: whether any of them match is not known.
        if hits.count == limit {
          stoppedShort = true
          break
        }
        let records: [HistoryRecord]
        if isCodex {
          let turns = candidate.thread.flatMap { CodexHistory.localTurns($0) } ?? []
          records = CodexHistory.snapshot(turns: turns).records
        } else {
          records =
            ClaudeSessionStore.history(id: candidate.id, worktree: candidate.home)?.records ?? []
        }
        guard
          let match = SessionReading.firstMatch(
            of: query, label: candidate.label, title: candidate.title, in: records)
        else { continue }
        var hit: [String: Any] = [
          "sessionId": ClaudeSessionStore.name(candidate.id), "title": candidate.title,
          "isArchived": candidate.archived, "snippet": match.snippet,
        ]
        if let stamp = match.stamp { hit["matchedAt"] = Self.stamp(stamp) }
        hits.append(hit)
      }
      var answer: [String: Any] = [
        "note": Tool.untrustedNote, "query": query, "results": hits,
      ]
      if stoppedShort {
        answer["truncated"] =
          "Stopped at \(limit) sessions; more may match. Raise limit, or narrow the query."
      }
      let text = Self.json(answer)
      DispatchQueue.main.async { done(.text(text)) }
    }
  }
}

extension String {
  fileprivate var nilIfEmpty: String? { isEmpty ? nil : self }
}
