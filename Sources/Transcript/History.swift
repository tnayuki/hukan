import AppKit

/// One event of a saved conversation — the unit `Transcript.render` turns into styled text. The
/// engine parses these out of the jsonl and hands them over; turning them into a transcript is the
/// caller's job, so the store never touches rendering (and stays testable without AppKit).
struct HistoryRecord {
  enum Kind {
    case userText(String)
    case assistantText(String)
    /// An assistant message the engine synthesized to report a failed request rather than
    /// received from a model (`isApiErrorMessage`, `model: "<synthetic>"`). It is the agent's
    /// turn ending badly, not the agent speaking, so it is kept apart from `assistantText`:
    /// rendered as the engine's own words it is indistinguishable from an answer.
    case apiError(String)
    case toolUse(name: String, input: [String: Any])
    /// The conversation this one replaced, ended by a reset (`ConversationReset`): drawn as the
    /// note the live path draws when the reset arrives, worded by what set it off — the engine's
    /// `trigger`, nil when it gave none. Read off the `derived-from` record the engine heads the
    /// new transcript with, which is outside the conversation's chain.
    case conversationReset(trigger: String?)
    /// A command the person ran after `!`, outside the agent's turn: Claude Code's bash mode or
    /// Codex's user shell. What it printed is the record's `result`, which can arrive on a later
    /// line than the command (Claude Code files the two as two messages); `exitCode` is the one
    /// the engine recorded, nil where it records none.
    case userShell(command: String, exitCode: Int?)
  }
  var kind: Kind
  /// The record's own timestamp, so `render` can place a time separator wherever the
  /// conversation paused — nil when the jsonl line carried none.
  let stamp: Date?
  /// The uuid of the transcript record immediately *before* this one, which is what a fork
  /// truncates at: `--resume-session-at` keeps the anchor and everything above it, so anchoring
  /// a user message on its predecessor reproduces the conversation as it stood the moment
  /// before that message was sent. Nil on the first record (there is nothing to fork from) and
  /// on every kind but `userText`, which is the only block a fork can be started from.
  let forkAnchor: String?
  /// The record's *own* uuid, which is what a rewind names: `--resume-session-at` cuts at the
  /// record before a message, while `rewind_conversation` is told the message itself. Carried
  /// only for `userText`, the one kind either verb can be aimed at.
  let messageUUID: String?
  /// A tool call's own id, which is what names the subagent an `Agent` call launched in the
  /// engine's record of it (`toolUseId`). Carried only for `toolUse`.
  let toolUseID: String?
  /// The lines a `toolUse` changed, as its result reported them — filled in once the result has
  /// been read, which is a later line of the file than the call.
  var changes: LineChanges?
  /// What a `toolUse` returned, filled in from its result the same way `changes` is.
  var result: ToolResult?
  /// A native image-view event identifies the local file the agent inspected.
  /// Ordinary tool arguments, even if they contain a path, never set this.
  var viewedImage: URL?
  /// Who sent a `userText` nobody typed in this conversation: the name of the Claude session that
  /// sent it (`SendMessage`). Nil for a message typed here, which is every other one.
  let from: String?
  /// A `userText` that is hukan's own report of the side sessions a session started, with the
  /// titles it reports: drawn as the note it was drawn as live, not as the wording written for
  /// the model, which nobody typed.
  let reports: [String]?
  /// The images a `userText` carried, as the engine filed them: the encoded bytes of each base64
  /// image block, in the order they were sent. The jsonl is the only place a pasted image is kept
  /// — whether it was pasted here, in the desktop app or on a phone — so it is drawn from there,
  /// not from a file that may be gone. Empty on every other kind.
  let images: [Data]
  /// The uuid of the transcript line the record was read from, on every kind a line gives — what
  /// `list_events` pages by. Several records can come off one line (an assistant message of
  /// several blocks), so it names the line, not the record. Nil on the reset note, which no line
  /// of this conversation's chain holds.
  let lineUUID: String?

  init(
    kind: Kind, stamp: Date?, forkAnchor: String? = nil, messageUUID: String? = nil,
    toolUseID: String? = nil, from: String? = nil, reports: [String]? = nil, images: [Data] = [],
    lineUUID: String? = nil
  ) {
    self.kind = kind
    self.stamp = stamp
    self.forkAnchor = forkAnchor
    self.messageUUID = messageUUID
    self.toolUseID = toolUseID
    self.from = from
    self.reports = reports
    self.images = images
    self.lineUUID = lineUUID
  }
}

extension Transcript {
  /// The line over a message another Claude session sent, so it does not read as one somebody
  /// typed here — the same idiom as the note a message from an outside client carries.
  static func peerNote(_ from: String) -> String { "Sent from session “\(from)”." }

  /// The note a conversation starts with when a reset replaced the one before it — the engine's
  /// `trigger` worded, an unknown or absent one as a reset of no particular kind. The previous
  /// conversation is not gone, which the note says, since a transcript that empties itself in
  /// front of you reads as something lost.
  static func conversationResetNote(trigger: String?) -> String {
    let what: String
    switch trigger {
    case "clear": what = "Context cleared"
    case "plan_mode_exit": what = "Context cleared on leaving plan mode"
    case "fresh_session": what = "A fresh conversation for the plan"
    case "onboarding": what = "Onboarding started over"
    default: what = "Conversation reset"
    }
    return "\(what) — a new conversation starts here. The previous one is kept."
  }

  /// The line in place of a report of side sessions: who reported, and how many are waiting.
  static func reportsNote(titles: [String], waiting: Int) -> String {
    var line = "← reports from " + titles.map { "\u{201C}\($0)\u{201D}" }.joined(separator: ", ")
    if waiting > 0 { line += " (\(waiting) waiting on you)" }
    return line
  }

  /// Render a saved conversation into the transcript, a time separator wherever it paused.
  /// Mirrors the live path's block choices (thinking left out), so a restored
  /// session and a running one look the same.
  ///
  /// `previousStamp` is the last stamp of whatever was rendered before this batch — the one
  /// piece of state a record carries across to the next. Threading it through is what makes
  /// rendering in slices exact: `render(all)` and the concatenation of `render(prefix)` and
  /// `render(rest, previousStamp: prefix's last stamp)` are the same text, so a transcript
  /// loaded tail-first ends up byte-identical to one loaded whole, and every offset computed
  /// against a full render (the rail's search hits) stays true once the prefix lands.
  ///
  /// `subagent` is how an opened `Agent` call finds the conversation of the subagent it launched:
  /// given the call's id, the rendering of that conversation, asked for when the call is opened.
  static func render(
    _ records: [HistoryRecord], previousStamp: Date? = nil,
    subagent: ((String) -> NSAttributedString?)? = nil
  ) -> NSAttributedString {
    let result = NSMutableAttributedString()
    var previous = previousStamp
    for record in records {
      if let stamp = record.stamp {
        if previous.map({ stamp.timeIntervalSince($0) >= timeGap }) ?? true {
          result.append(timeSeparator(stamp))
        }
        previous = stamp
      }
      switch record.kind {
      case .userText(let body):
        if let titles = record.reports {
          result.append(note(Transcript.reportsNote(titles: titles, waiting: 0)))
          continue
        }
        if let from = record.from { result.append(note(Transcript.peerNote(from))) }
        result.append(
          userMessage(
            body, images: record.images.compactMap(NSImage.init(data:)),
            forkAnchor: record.forkAnchor))
      case .assistantText(let body):
        result.append(markdown(body))
        result.append(text("\n"))
      case .apiError(let body):
        // Never markdown: the engine's wording is a sentence about the request, and the point
        // of the line is that it is not prose the agent wrote.
        result.append(error(body))
        result.append(text("\n"))
      case .conversationReset(let trigger):
        result.append(note(conversationResetNote(trigger: trigger)))
      case .userShell(let command, let exitCode):
        result.append(userShell(command, output: record.result?.text, exitCode: exitCode))
      case .toolUse(let name, let input):
        let child = record.toolUseID.flatMap { id in subagent.map { find in { find(id) } } }
        result.append(
          toolUse(
            name: name, input: input, subagent: child, id: record.toolUseID,
            changes: record.changes, result: record.result))
        if let file = record.viewedImage, let image = LocalImageAttachment(viewing: file) {
          result.append(image.block(font: mono))
        }
      }
    }
    return result
  }
}
