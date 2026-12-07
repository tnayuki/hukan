import Foundation

/// What `wrap_up` — the desktop app's `ccd_turn` tool that closes a turn — leaves: a recap, and
/// when the turn leaves the person something to decide, one question and the buttons that answer
/// it. The recap's first sentence is the session's status on the rail; the rest is the next-step
/// box above the composer.
///
/// Nothing stores it. Like `update_plan`'s plan (`TurnPlan`), it is the conversation's calls
/// replayed: the transcript records each call with its input, each refusal as an error result,
/// each turn that ended normally and each message that opened a turn, so a reopened session shows
/// the box and the status it showed while it ran (`replay`).
struct TurnWrapUp: Equatable {
  /// One button. An app action is something the window offers on its own terms; a reply is
  /// words the click sends back as the person's answer.
  enum Action: Equatable {
    case app(String)
    case reply(String)
  }

  /// The tool-use id of the call, where the record gives one.
  let id: String?
  let recap: String
  /// The question, kept only when the box asks one: when the call is blocked or its first button
  /// is one the box can draw.
  let ask: String?
  /// The agent's work stops here until the person answers.
  let blocked: Bool
  /// The buttons, recommendation first; empty unless there is a question for them to answer.
  let actions: [Action]

  /// The first sentence of the recap — the rail's status line for the session.
  var status: String { Self.firstSentence(of: recap) }

  /// Whether there is a box at all: something waits on the person. A recap alone is the status
  /// and nothing more.
  var showsBox: Bool { blocked || (ask != nil && !actions.isEmpty) }

  // MARK: The app's figures

  /// The app actions hukan can offer. The app's others are refused: `merge` (hukan never merges),
  /// the pull-request ones (hukan reads no PR state), `new_session` (gone from the app too).
  static let offeredActions = ["commit", "create_pr", "verify", "archive"]
  /// Every app action the app's schema names, for telling a known one from a typo.
  static let appActions = [
    "commit", "create_pr", "merge", "fix_ci", "address_comments", "resolve_conflicts", "verify",
    "archive",
  ]
  /// The app's limits, read off its bundle (v18.19841.1).
  static let recapAdvice = 300
  static let askAdvice = 100
  static let labelLimit = 24
  static let labelWords = 4
  static let buttonLimit = 2
  /// What the box keeps of each, as the app cuts them.
  static let recapLimit = 300
  static let askLimit = 200
  static let shownLabelLimit = 40
  static let statusLimit = 200
  /// What a field is cut to before anything is measured — the app's ceiling.
  static let fieldLimit = 1200

  /// What a call did: the box it leaves (nil when it was refused) and what the tool answers.
  struct Outcome {
    let wrapUp: TurnWrapUp?
    let text: String
    let isError: Bool
  }

  // MARK: Reading a call

  /// Read one call's input the way the app's handler does, given which of the offered app
  /// actions hold right now (`available`; nil when that is not known, as on replay — every
  /// offered action then counts).
  static func read(_ input: [String: Any], id: String? = nil, available: Set<String>? = nil)
    -> Outcome
  {
    if let swallowed = swallowedField(in: input) {
      return refused(swallowedRefusal(field: swallowed.field, taken: swallowed.taken))
    }
    let usedOldNames =
      input["recap"] == nil && (input["outcome"] != nil || input["next_actions"] != nil)
    guard let recapText = trimmed(input["recap"]) ?? trimmed(input["outcome"]) else {
      return refused(
        "recap is required: what is now true or changed and where it stands, said to the user in "
          + "two or three sentences.")
    }
    let rawActions = (input["actions"] ?? input["next_actions"]) as? [Any] ?? []
    let entries = actionEntries(rawActions)
    let buttons = entries.prefix(buttonLimit).filter { $0.action != "new_session" }

    // Refused outright, as the app refuses an action that does not hold: the box would draw no
    // button for it and lose the question with it.
    let named = buttons.compactMap(\.action)
    if named.contains("merge") {
      return refused(
        "Not shown: merge is not an action here — hukan does not merge branches; work reaches "
          + "the base branch through a pull request. Call wrap_up again without it: offer "
          + "create_pr if the branch is ready for one, or the recap alone.")
    }
    let unread = named.filter { ["fix_ci", "address_comments", "resolve_conflicts"].contains($0) }
    if !unread.isEmpty {
      return refused(
        "Not shown: \(unread.joined(separator: ", ")) \(unread.count == 1 ? "needs" : "need") "
          + "the pull request's state, which this app does not read, so it cannot draw that "
          + "button. Call wrap_up again without it; if the work still needs doing, ask in a reply "
          + "({\"label\": \"…\"}) only for something you can do yourself when it is clicked, or "
          + "send the recap alone.")
    }
    let unavailable = named.filter { offeredActions.contains($0) && !isAvailable($0, available) }
    if !unavailable.isEmpty {
      let holds = offeredActions.filter { isAvailable($0, available) }
      let why = unavailable.map { action -> String in
        switch action {
        case "commit": "commit (the worktree has nothing to commit)"
        case "create_pr": "create_pr (the branch has no commits its upstream or base lacks)"
        default: action
        }
      }
      return refused(
        "Not shown: \(why.joined(separator: ", ")) \(unavailable.count == 1 ? "does" : "do") not "
          + "hold right now (app actions available: \(holds.joined(separator: ", "))), so the "
          + "app could not draw that button and would drop your question with it. Call wrap_up "
          + "again with only available app actions, or with the recap alone.")
    }

    var notes: [String] = []
    if usedOldNames {
      notes.append(
        "This call used the previous field names (outcome, next_ask, next_actions); they were "
          + "read this time. The tool now takes ask, blocked, actions and recap, and what "
          + "failed, is unfinished or is unverified goes in recap.")
    }
    let askRaw = input["ask"] ?? input["next_ask"] ?? input["next_brief"]
    let askText = trimmed(askRaw) ?? ""
    let blocked = isTrue(input["blocked"])
    let droppedNewSession = entries.contains { $0.action == "new_session" }
    let nothingPending = askText.isEmpty && rawActions.isEmpty && !blocked
    if droppedNewSession {
      notes.append(
        "new_session is no longer an action: propose the session with start_session instead. "
          + "Leave it out of actions.")
    }
    if !droppedNewSession, !nothingPending, askText.isEmpty || buttons.isEmpty {
      notes.append(
        "The box drew no buttons: it needs ask and at least one entry in actions "
          + "({\"action\": \"commit\"} or {\"label\": \"Yes, do it\"}); when nothing is left for "
          + "the user, the recap alone (no ask, no actions, not blocked) is the whole call.")
    } else if askText.count > askAdvice {
      notes.append(
        "ask is the decision alone, in one short sentence (about \(askAdvice) characters) with no "
          + "reason or recommendation; this one ran \(askText.count).")
    }
    if entries.count > buttonLimit {
      notes.append(
        "actions is 1–\(buttonLimit) buttons; this call had \(entries.count), and the app drops "
          + "every one past the first \(buttonLimit).")
    }
    let replies = buttons.filter { $0.action == nil }
    if replies.contains(where: { runsACommand($0.label) || runsACommand($0.message) }) {
      notes.append(
        "The app drops a reply whose label starts with \"/\" or \"!\", or carries an invisible "
          + "character (sent text would run a command or hide what it sends) — and, when that "
          + "reply was the recommendation, the question with it. Rewrite it without those.")
    }
    if let long = replies.map({ ($0.label ?? "") }).first(where: {
      $0.count > labelLimit || $0.split(whereSeparator: \.isWhitespace).count > labelWords
    }) {
      notes.append(
        "A reply label is a button, 1–3 words (\(labelWords) at most, \(labelLimit) characters); "
          + "\"\(long)\" is too long and the button clips it. Keep the label to the answer itself.")
    }
    if replies.contains(where: { $0.message != nil }) {
      notes.append("A reply takes no message: a click sends its label alone. Leave message out.")
    }
    let recapClean = cleaned(recapText, limit: fieldLimit) ?? ""
    if recapClean.count > recapAdvice {
      notes.append(
        "recap is two or three sentences (about \(recapAdvice) characters); this one ran "
          + "\(recapClean.count). Keep it to what is now true and where it stands.")
    }

    guard let box = box(input, id: id, available: available) else {
      // The recap cleaned to nothing — all of it markup.
      return refused(
        "recap is required: what is now true or changed and where it stands, said to the user in "
          + "two or three sentences.")
    }
    let asks = !askText.isEmpty
    let firstHolds = box.actions.first != nil && box.ask != nil
    let shown = blocked || (asks && firstHolds)
    let closes = asks && (blocked || firstHolds)
    var parts: [String] = [
      shown
        ? "Shown in the next-step box."
        : nothingPending
          ? "Nothing is pending, so the app draws no box; the recap is the session's status."
          : "The app draws no box for this call; the recap is the session's status."
    ]
    if !notes.isEmpty {
      parts.append(
        "Do not call wrap_up again this turn; the advice that follows is for your next call.")
      parts += notes
    }
    parts.append(
      closes
        ? "Your closing message is your answer to the user: write it now, in full, as the last "
          + "thing you say this turn. The box asks your question, so do not ask it again."
        : nothingPending
          ? "Your closing message is your answer to the user: write it now, as the last thing you "
            + "say this turn."
          : "Write your closing message now, as the last thing you say this turn, and put your "
            + "question to the user there.")
    return Outcome(wrapUp: box, text: parts.joined(separator: " "), isError: false)
  }

  /// The box a call leaves, the way the app draws it: the recap cut to size, the question only
  /// when the call is blocked or its first button can be drawn, and the buttons only with a
  /// question to answer. Nil when there is no recap.
  static func box(_ input: [String: Any], id: String?, available: Set<String>?) -> TurnWrapUp? {
    guard let recap = cleaned(input["recap"] ?? input["outcome"], limit: recapLimit) else {
      return nil
    }
    let blocked = isTrue(input["blocked"])
    let raw = (input["actions"] ?? input["next_actions"]) as? [Any] ?? []
    let buttons: [Action?] = actionEntries(raw).prefix(buttonLimit).compactMap {
      entry -> Action?? in
      if let action = entry.action {
        if action == "new_session" { return nil }
        return offeredActions.contains(action) && isAvailable(action, available)
          ? .some(.app(action)) : .some(nil)
      }
      // Judged on what the call sent, before it is cleaned or cut — the same test `read` warns
      // by, so a reply the warning says was dropped is dropped here, live and on replay.
      guard !runsACommand(entry.label), !runsACommand(entry.message),
        let label = cleaned(entry.label, limit: shownLabelLimit)
      else { return .some(nil) }
      return .some(.reply(label))
    }
    let firstHolds = buttons.first.map { $0 != nil } ?? false
    let ask =
      blocked || firstHolds
      ? cleaned(input["ask"] ?? input["next_ask"] ?? input["next_brief"], limit: askLimit) : nil
    return TurnWrapUp(
      id: id, recap: recap, ask: ask, blocked: blocked,
      actions: ask != nil && firstHolds ? buttons.compactMap { $0 } : [])
  }

  // MARK: Replay

  /// The box and status a conversation's events leave. Each turn's last accepted call becomes
  /// the box when the turn ends normally; a message opening a turn clears it. A call answered
  /// with an error is refused, whichever of the call and its answer the events give first.
  struct Replay: Equatable {
    var shown: TurnWrapUp?
    var pending: [TurnWrapUp] = []
    var refused: Set<String> = []

    /// Whether the turn under way holds a call that was not refused — one that closes it.
    var closesTurn: Bool { !pending.isEmpty }

    mutating func apply(_ event: TurnPlan.Event) {
      switch event {
      case .call:
        break
      case .wrapUp(let id, let input):
        if let id, refused.contains(id) { return }
        if let box = TurnWrapUp.box(input, id: id, available: nil) { pending.append(box) }
      case .refused(let id):
        refused.insert(id)
        pending.removeAll { $0.id == id }
      case .turnEnded:
        // A turn that called nothing leaves what stood: every turn opens on a message, which
        // has cleared it already — and this way an end read twice, once off the file and once
        // off the stream, is the same as one.
        if let last = pending.last { shown = last }
        pending = []
      case .prompted:
        shown = nil
        pending = []
      }
    }
  }

  static func replay(_ events: [TurnPlan.Event], from start: Replay = Replay()) -> Replay {
    events.reduce(into: start) { $0.apply($1) }
  }

  // MARK: Pieces

  private static func refused(_ text: String) -> Outcome {
    Outcome(wrapUp: nil, text: text, isError: true)
  }

  private static func isAvailable(_ action: String, _ available: Set<String>?) -> Bool {
    available.map { $0.contains(action) } ?? true
  }

  private struct Entry {
    let action: String?
    let label: String?
    let message: String?
  }

  /// The entries the app counts: an object naming an app action it knows, or a reply with a
  /// label.
  private static func actionEntries(_ raw: [Any]) -> [Entry] {
    raw.compactMap { item in
      guard let item = item as? [String: Any] else { return nil }
      if let action = item["action"] as? String {
        guard action == "new_session" || appActions.contains(action) else { return nil }
        return Entry(action: action, label: nil, message: nil)
      }
      guard let label = trimmed(item["label"]) else { return nil }
      return Entry(action: nil, label: label, message: item["message"] as? String)
    }
  }

  private static func trimmed(_ value: Any?) -> String? {
    guard let text = value as? String else { return nil }
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.isEmpty ? nil : String(trimmed.prefix(fieldLimit))
  }

  /// A field as the box shows it: its whitespace folded, whatever markup a mis-closed parameter
  /// left at its end cut off, and capped at `limit`. Nil when nothing is left.
  static func cleaned(_ value: Any?, limit: Int) -> String? {
    guard let text = value as? String else { return nil }
    var folded = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    if let range = folded.range(of: strayMarkup, options: .regularExpression) {
      folded = String(folded[..<range.lowerBound])
    }
    let result = folded.trimmingCharacters(in: .whitespaces)
    return result.isEmpty ? nil : String(result.prefix(limit))
  }

  /// A tag of the tool-call syntax, or of one of the tool's own fields, and everything after it:
  /// what a value carries when a closing tag was misspelt. The app's pattern.
  private static let strayMarkup =
    #"(?:</[\w.:-]*>?\s*)?</?(?:antml:\w+|recap|ask|actions|blocked|outcome|failures|"#
    + #"not_verified|needs_user|next_recap|next_ask|next_brief|next_actions|next|parameter|"#
    + #"invoke)\b[^<>]*(?:>|(?=<))[\s\S]*$"#

  private static let fields = ["ask", "blocked", "actions", "recap"]

  /// A string field holding the start of another parameter the call did not send, or of another
  /// tool call — the sign that a closing tag was misspelt and the rest of the call was swallowed.
  private static func swallowedField(in input: [String: Any]) -> (field: String, taken: String)? {
    let parameter = try? NSRegularExpression(
      pattern: #"<(?:antml:)?parameter\s+name="(\#(fields.joined(separator: "|")))""#)
    let invoke = try? NSRegularExpression(pattern: #"<(?:antml:)?invoke\s+name=""#)
    for field in ["ask", "recap"] {
      guard let text = input[field] as? String else { continue }
      let whole = NSRange(text.startIndex..., in: text)
      for match in parameter?.matches(in: text, range: whole) ?? [] {
        guard let range = Range(match.range(at: 1), in: text) else { continue }
        let taken = String(text[range])
        if input[taken] == nil { return (field, taken) }
      }
      if invoke?.firstMatch(in: text, range: whole) != nil { return (field, "invoke") }
    }
    return nil
  }

  private static func swallowedRefusal(field: String, taken: String) -> String {
    let again =
      "Call wrap_up again with each field in its own parameter, recap last, each closed with its "
      + "exact closing tag."
    if taken == "invoke" {
      return "Not shown: \(field)'s value holds the start of another tool call, so that call did "
        + "not run (a closing tag was probably misspelt). Make that call again if it is still "
        + "needed. \(again)"
    }
    return "Not shown: \(field)'s value holds the start of the \(taken) parameter, so the box "
      + "would lose \(taken) (a closing tag was probably misspelt). \(again)"
  }

  /// Text a click would send as a command — a leading `/` or `!` — or that hides what it sends
  /// behind an invisible character. A reply button is never one.
  static func runsACommand(_ text: String?) -> Bool {
    guard let text else { return false }
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed.hasPrefix("/") || trimmed.hasPrefix("!") { return true }
    return trimmed.unicodeScalars.contains {
      $0.properties.isDefaultIgnorableCodePoint
        || ($0.properties.generalCategory == .format && $0 != "\u{200C}" && $0 != "\u{200D}")
    }
  }

  /// The recap's first sentence: up to the first `.`, `!` or `?` followed by a space or the end —
  /// the app's rule — or a full stop of Japanese or Chinese, which no space follows; the whole
  /// recap when it has none.
  static func firstSentence(of recap: String) -> String {
    let folded = recap.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    var end = folded.endIndex
    var index = folded.startIndex
    while index < folded.endIndex {
      let character = folded[index]
      let next = folded.index(after: index)
      if "。！？".contains(character) {
        end = next
        break
      }
      if ".!?".contains(character), next == folded.endIndex || folded[next] == " " {
        end = next
        break
      }
      index = next
    }
    return String(folded[..<end].prefix(statusLimit))
  }

  private static func isTrue(_ value: Any?) -> Bool {
    if let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() {
      return number.boolValue
    }
    return value as? String == "true"
  }
}
