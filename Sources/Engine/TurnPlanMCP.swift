import Foundation

/// The desktop app's turn server, `ccd_turn`, hosted by hukan under the same name: `update_plan`,
/// the task list, and `wrap_up`, the recap and next step that close a turn.
///
/// On Claude 5 models Claude Code no longer gives the agent task tools of its own (`TaskCreate`
/// and `TaskUpdate` are opted into, not offered), so the task list the card drew from the engine's
/// store (`AgentTask`) stays empty. The app keeps the list itself instead, through this tool, and
/// an agent that learnt the app keeps it here unchanged. The server rides the session's stream
/// exactly as `ccd_pr` does (`PullRequestMCP`); only the name and the tools differ.
///
/// `wrap_up` is taken with what of it hukan can honestly offer (`TurnWrapUp`): its box stands with
/// the cards above the composer, and its recap's first sentence on the session's rail row. A turn
/// that ends without one keeps the app's rule for the list: the step left in progress is checked
/// off when the turn ends normally (`TurnPlan.endingTurn`).
enum TurnPlanMCP {
  static let serverName = "ccd_turn"
  static let updatePlanTool = "update_plan"
  static let wrapUpTool = "wrap_up"
  /// The name the model calls it by, and the name the transcript records the call under.
  static let qualifiedName = "mcp__\(serverName)__\(updatePlanTool)"
  static let wrapUpQualifiedName = "mcp__\(serverName)__\(wrapUpTool)"

  /// The app's description, for a host whose turn without `wrap_up` still checks off its last
  /// step, and with no `start_session` offer card: the practice
  /// — one call alongside another, `advance` as steps finish — lives here rather than in the
  /// system prompt, which carries one line naming the tool (`ClaudeSession.planInstruction`).
  static let description =
    "Keep the task list the user sees while you work. Every request that edits files or runs "
    + "more than one command gets one (implement-and-test, investigate-then-fix, anything the "
    + "user listed); only a single-command answer or pure conversation does not.\n\n"
    + "Never spend a message on this tool alone: send it IN THE SAME MESSAGE as another tool "
    + "call (in parallel), so it costs no extra round trip.\n"
    + "- First call: with the VERY FIRST tool call of the turn, even one that only reads or "
    + "lists files: {\"items\": [...]}, the whole plan in order, short imperative phrases (at "
    + "most ~7 words, no numbering), the step you are starting \"in_progress\", the rest "
    + "\"pending\". If you must look around first, make \"Look at how X is set up\" step one "
    + "and refine the list once you know.\n"
    + "- Next step: {\"advance\": true} alongside the call that begins it (completes the "
    + "in_progress step, starts the next pending one); leave the last step in_progress: it is "
    + "checked off when your turn ends normally.\n"
    + "- Out of order: {\"done\": [2], \"start\": 4} (1-based).\n"
    + "- Plan changed, including right after the user interrupts or sends a new instruction "
    + "mid-task: {\"items\": [...]} again, the new whole list, so the list never shows an "
    + "abandoned plan.\n"
    + "- Every {\"items\"} call says in \"scope\" what this request is to the session: "
    + "\"first_task\" (nothing finished here yet); after that, \"new_task\" (unrelated work: it "
    + "builds on nothing done, found or decided here) or \"continuation\" (everything else: "
    + "anything a few tool calls settle, the next iteration, acting on what you just "
    + "investigated or suggested, even if that work gets its own commit or PR; when unsure, "
    + "this one).\n"
    + "Keep exactly one step in_progress while working. Do not also write the plan as a "
    + "numbered list in your message: the list is the plan."

  static let scopes = ["first_task", "continuation", "new_task"]

  static let tools: [HukanMCP.Tool] = [
    HukanMCP.Tool(
      name: updatePlanTool,
      description: description,
      inputSchema: [
        "type": "object",
        "properties": [
          "scope": [
            "type": "string", "enum": scopes,
            "description":
              "Required with items: \"first_task\", \"continuation\" or \"new_task\" (see the "
              + "tool description). Omit on advance / done / start updates.",
          ],
          "items": [
            "type": "array",
            "description": "The whole plan, in order (1–12 steps); replaces the previous list.",
            "items": [
              "type": "object",
              "properties": [
                "content": ["type": "string"],
                "status": [
                  "type": "string", "enum": ["pending", "in_progress", "completed"],
                ],
                "session": [
                  "type": "string",
                  "description":
                    "When you delegated this step to a session you started: that session's "
                    + "short name (from start_session's result). Its live state is shown on "
                    + "the step.",
                ],
              ],
              "required": ["content", "status"],
            ],
          ],
          "advance": ["type": "boolean"],
          "done": ["type": "array", "items": ["type": "integer"]],
          "start": ["type": "integer"],
        ],
      ],
      // It only draws the user's list.
      annotations: ["readOnlyHint": true],
      // Reached for unasked, with the first tool call of a turn — which a tool seen by name alone
      // would not be (see `HukanMCP.Tool.alwaysLoad`).
      alwaysLoad: true,
      searchHint: "task list, plan, todo: show the steps of the work in hand"),
    HukanMCP.Tool(
      name: wrapUpTool,
      description: wrapUpDescription,
      inputSchema: wrapUpSchema,
      // It only fills the box and the row's status.
      annotations: ["readOnlyHint": true],
      // Called unasked at the end of every turn of work, which a tool seen by name alone would
      // not be.
      alwaysLoad: true,
      searchHint: "wrap up, recap, next step: close the turn with a summary and a question"),
  ]

  /// The app's description in its variant where the closing message follows the call — the
  /// answer in full, which the recap never replaces — with the app actions limited to the ones
  /// this host offers (`TurnWrapUp.offeredActions`). One departure: the app names no language,
  /// and its "the project's own words" and English examples, read right after a run of English
  /// tool output, had the box answer a Japanese conversation in English — so the fields the
  /// person reads say they are in the language the user writes in.
  static let wrapUpDescription =
    "Fill the \"next step\" box the app shows at the end of your turn: a two-or-three-sentence "
    + "recap and, when this turn leaves the user a decision to make or a step to take, one "
    + "question and buttons that answer it; a turn with nothing pending ends with the recap "
    + "alone, and the app then draws no box. Call it once in EVERY turn in which you kept a task "
    + "list, changed files, ran commands, or completed multi-step work: when this turn's work is "
    + "done, before any closing message (it also checks off the task list; no closing "
    + "update_plan is needed). Skip it for short answers, pure conversation, or a brief "
    + "read-and-explain turn — a reply that names a follow-up is not brief: ask or propose it, "
    + "and call this.\n\n"
    + "Your closing message is ordinary text right after this call, the last thing you say this "
    + "turn: your answer to the user in full, which the recap never replaces. Never write it "
    + "before this call, where it can reach the user cut to a short summary. The result says "
    + "whether the box shows your question: ask in the message only a question it does not "
    + "show.\n\n"
    + "Fields (write recap last) — ask and recap are said to the user, in the second person; a "
    + "reply button's label is the user's words back to you. All three are in the language the "
    + "user writes to you in, whatever the language of the code, the tools or these "
    + "instructions:\n"
    + "- ask (with actions, only when the next move is the user's call — a choice of approach, a "
    + "go-ahead to fix, commit, push, post or send, an approval): just that ONE decision in one "
    + "short sentence, never two joined by \"and\" (\"Which fix first?\"), with no reason or "
    + "recommendation and without listing the options the buttons give: your pick, actions[0], "
    + "is drawn as the primary button. At most \(TurnWrapUp.askAdvice) characters.\n"
    + "- recap: what is now true or changed, then where it stands, including what is not done or "
    + "not verified (for example: nothing committed, or not checked in the app). Two or three "
    + "short sentences, about 40 words / \(TurnWrapUp.recapAdvice) characters, in the user's "
    + "language and the project's own terms. No recommendation here.\n"
    + "Every field is a top-level parameter holding plain prose (actions: a JSON array); none "
    + "contains markup or another field."

  static let wrapUpSchema: [String: Any] = [
    "type": "object",
    "properties": [
      "ask": [
        "type": "string",
        "description":
          "The one question (≤\(TurnWrapUp.askAdvice) chars), in the user's language, when the "
          + "next move is the user's call — a choice, a go-ahead (to act here on what this turn found, say), an approval: "
          + "the decision alone, with no reason or recommendation and without listing the "
          + "options the buttons give (actions[0] is your pick). Like the recap, never point at "
          + "anything else in the conversation. Omit it, and actions, when nothing waits on the "
          + "user.",
      ],
      "blocked": [
        "type": "boolean",
        "description":
          "true when your work stops here until the user answers (the app marks the session as "
          + "waiting on them); omit when the answer can wait.",
      ],
      "actions": [
        "type": "array",
        "items": [
          "type": "object",
          "properties": [
            "action": [
              "type": "string", "enum": TurnWrapUp.offeredActions,
              "description":
                "An app action that holds now: commit only when the worktree has uncommitted "
                + "changes, create_pr only when the branch has commits its upstream (or the base "
                + "branch) lacks; verify and archive always. One that does not hold is refused, "
                + "so do not guess. A click sends you the request (commit, open the pull "
                + "request, verify) as the user's message; archive puts the session away. Offer "
                + "commit, create_pr or verify only once the work the user asked for is done, "
                + "not every turn. Omit for a reply.",
            ],
            "label": [
              "type": "string",
              "description":
                "For a reply: the button text in the user's language, 1–3 words (4 only when "
                + "three cannot say it) / \(TurnWrapUp.labelLimit) characters — \"Yes, fix 1\", \"Not now\": a button, "
                + "not a sentence. A click sends it to you as the user's answer. Never a "
                + "go-ahead to commit: that is the commit app action. No leading / or !. "
                + "Ignored for an app action.",
            ],
          ],
        ],
        "description":
          "1–\(TurnWrapUp.buttonLimit) buttons, recommendation first. They are answers to your "
          + "ask: the first accepts your recommendation, and another is there only when it is a "
          + "realistic alternative the user might pick instead — not a menu of everything you "
          + "mentioned. When blocked is true, they are the most likely answers to your question. "
          + "Never repeat an offer the user passed over, unless what it acts on has changed since "
          + "or they bring it up.",
      ],
      "recap": [
        "type": "string",
        "description":
          "Two or three short sentences to the user, in their language "
          + "(≤\(TurnWrapUp.recapAdvice) chars): what is "
          + "now true or changed, then where it stands, including what is not done or not "
          + "verified. Its first sentence is the sidebar status. It must stand on its own, since "
          + "it is also read away from the transcript and the box draws under anything you "
          + "write after this call: never point at anything else in the conversation (\"listed "
          + "below\", \"see above\", \"in my message\").",
      ],
    ],
    "required": ["recap"],
  ]

  static var toolList: [[String: Any]] { HukanMCP.listing(tools) }
}

/// The plan `update_plan` keeps, and the one function that moves it.
///
/// Nothing stores it. The transcript records every call with its input and every turn's end, so
/// the plan is those calls replayed in order — live as the stream delivers them, and from the file
/// when a conversation is opened again (`ClaudeSessionStore.History.planEvents`). Both go through
/// `apply` and `endingTurn`, so a reopened session cannot come out with a plan other than the one
/// it showed while it ran; a conversation a reset replaced, or one gone back to, has its own calls
/// and so its own plan.
struct TurnPlan: Equatable {
  struct Step: Equatable {
    let content: String
    var status: AgentTask.Status
    /// The short name of the side session the step was handed to, as the call gave it.
    let session: String?
  }

  var steps: [Step]

  /// The most steps a plan holds — the app's cap; steps past it are dropped, as the app does.
  static let stepLimit = 12
  /// The longest a step's text is kept — the app's figure.
  static let contentLimit = 160

  /// One thing in a conversation that moves the plan or the wrap-up (`TurnWrapUp.Replay`).
  enum Event {
    /// An `update_plan` call, by its tool-use id where the record gives one, with its input.
    case call(id: String?, input: [String: Any])
    /// A `wrap_up` call, the same way. It checks off the step left in progress, as the end of
    /// the turn would.
    case wrapUp(id: String?, input: [String: Any])
    /// A call answered with an error — only a `wrap_up`'s matters: it left no box.
    case refused(id: String)
    /// A turn that ended normally.
    case turnEnded
    /// A message that opens a turn — the person's, or one from elsewhere. The box and the status
    /// of the turn before go with it.
    case prompted

    /// The tool-use id of a call.
    var callID: String? {
      switch self {
      case .call(let id, _), .wrapUp(let id, _): id
      default: nil
      }
    }
  }

  /// What a call does: the plan after it (unchanged on an error) and what the tool answers.
  struct Outcome {
    let plan: TurnPlan?
    let text: String
    let isError: Bool
  }

  /// Apply one call's input to `plan` — the app's semantics, read off its bundle (v18.19841.1).
  ///
  /// `items` replaces the whole plan and needs a `scope`; `done` and `start` mark steps by number,
  /// counted from 1, and `advance` completes the step in progress and starts the next pending
  /// one, in that order. A number naming no step changes nothing and says which numbers do. An
  /// update with no plan to update is refused the way an empty call is: the app answers it with
  /// "Plan updated." and no plan, which reads as something having happened.
  static func apply(_ input: [String: Any], to plan: TurnPlan?) -> Outcome {
    let advance = isTrue(input["advance"])
    var numbers: [Any] = (input["done"] as? [Any]) ?? []
    if let start = input["start"] { numbers.append(start) }
    let updates = advance || !numbers.isEmpty

    if let items = input["items"] as? [Any] {
      guard let scope = input["scope"] as? String, scopes.contains(scope) else {
        return error(
          "items also needs \"scope\": \"first_task\", \"continuation\" or \"new_task\" — what "
            + "this request is to the session. Send the same items again with it.", plan)
      }
      let steps = Self.steps(items)
      guard !steps.isEmpty else {
        return error("items needs at least one step with content and status.", plan)
      }
      let running = steps.filter { $0.status == .inProgress }.count
      var text = "Plan shown (\(steps.count) steps)."
      if running > 1 { text += " Keep only one step in_progress." }
      if updates {
        text +=
          " items sets every step's status, so the advance / done / start sent with it changed "
          + "nothing; send that update again without items if it still applies."
      }
      return Outcome(plan: TurnPlan(steps: steps), text: text, isError: false)
    }

    guard updates, var next = plan else {
      return error(
        "Pass {\"items\": [...]} (whole plan), {\"advance\": true}, or {\"done\": [n], "
          + "\"start\": m}.", plan)
    }
    let count = next.steps.count
    guard numbers.allSatisfy({ stepNumber($0, in: count) != nil }) else {
      return error(
        "Nothing changed: done and start take whole step numbers counted from 1, and the list "
          + "has \(count) step\(count == 1 ? "" : "s"). Send the update again with numbers that "
          + "name a step, or the whole list ({\"items\": [...], \"scope\": \"...\"}) if the plan "
          + "changed.", plan)
    }
    for number in (input["done"] as? [Any]) ?? [] {
      if let index = stepNumber(number, in: count) { next.steps[index].status = .completed }
    }
    if let start = input["start"], let index = stepNumber(start, in: count) {
      next.steps[index].status = .inProgress
    }
    if advance {
      let running = next.steps.firstIndex { $0.status == .inProgress }
      if let running { next.steps[running].status = .completed }
      let after = (running.map { $0 + 1 } ?? 0)
      let pending =
        next.steps[after...].firstIndex { $0.status == .pending }
        ?? next.steps.firstIndex { $0.status == .pending }
      if let pending { next.steps[pending].status = .inProgress }
    }
    return Outcome(plan: next, text: "Plan updated: \(next.summary).", isError: false)
  }

  /// The plan once a turn has ended normally: the step left in progress is checked off — the
  /// app's rule for a turn no `wrap_up` closes.
  func endingTurn() -> TurnPlan {
    var next = self
    for index in next.steps.indices where next.steps[index].status == .inProgress {
      next.steps[index].status = .completed
    }
    return next
  }

  /// The plan once a turn the agent closed with `wrap_up` has ended: every step is checked off,
  /// the ones never started too. `wrap_up` "also checks off the task list", and an agent that
  /// finished without advancing through its steps closes with the rest still pending — which
  /// left the card standing at 6 of 7 over work that was done. What is left undone is the
  /// recap's to say.
  func closingTurn() -> TurnPlan {
    var next = self
    for index in next.steps.indices { next.steps[index].status = .completed }
    return next
  }

  /// The plan a conversation's events leave, oldest first. Nil when no call ever set one. A turn
  /// ends by `closingTurn` when it holds a `wrap_up` that was not refused — the same test that
  /// makes its box (`TurnWrapUp.Replay`), so the card and the box agree on which turns were
  /// closed — and by `endingTurn` otherwise. A read that continues an earlier one passes that
  /// read's wrap-up state, since a turn's `wrap_up` and its end can land in different reads.
  static func replay(
    _ events: [Event], from start: TurnPlan? = nil, wrapUps: TurnWrapUp.Replay = .init()
  ) -> TurnPlan? {
    var plan = start
    var wrapUps = wrapUps
    for event in events {
      switch event {
      case .call(_, let input): plan = apply(input, to: plan).plan
      case .turnEnded: plan = wrapUps.closesTurn ? plan?.closingTurn() : plan?.endingTurn()
      case .wrapUp, .refused, .prompted: break
      }
      wrapUps.apply(event)
    }
    return plan
  }

  /// Whether every step is done — the point the card leaves, as a finished task list does.
  var isFinished: Bool { steps.allSatisfy { $0.status == .completed } }

  /// Where the plan stands, in the app's words.
  var summary: String {
    let running = steps.indices.filter { steps[$0].status == .inProgress }.map { $0 + 1 }
    if running.count == 1 { return "step \(running[0]) of \(steps.count) is in progress" }
    if running.count > 1 {
      return "steps \(running.map(String.init).joined(separator: ", ")) of \(steps.count) are in "
        + "progress; keep one and send {\"done\": [n]} for any you finished"
    }
    let done = steps.filter { $0.status == .completed }.count
    if done == steps.count { return "every step is done" }
    return "no step is in progress (\(done) of \(steps.count) done); {\"start\": n} starts one"
  }

  /// The events one transcript record holds: the `update_plan` calls among an assistant record's
  /// blocks, and the end of a turn when the record closes one. A turn that ended normally is the
  /// one whose last message stopped on `end_turn` — an interrupted turn leaves no such message and
  /// a failed request is filed as a synthetic one stopped otherwise — which is the transcript's
  /// only mark of it: the `result` the live path reads is never written to the file.
  ///
  /// A user record gives the other two: a call answered with an error (`is_error` on its
  /// result), and a message that opens a turn — anything but results, and not the engine's own
  /// meta lines or a compaction's summary.
  static func events(inRecord record: [String: Any]) -> [Event] {
    guard let message = record["message"] as? [String: Any] else { return [] }
    if record["type"] as? String == "user" { return events(inUserRecord: record, message) }
    guard record["type"] as? String == "assistant",
      record["isApiErrorMessage"] as? Bool != true
    else { return [] }
    var events: [Event] = []
    for block in (message["content"] as? [[String: Any]]) ?? []
    where block["type"] as? String == "tool_use" {
      let id = block["id"] as? String
      let input = block["input"] as? [String: Any] ?? [:]
      switch block["name"] as? String {
      case TurnPlanMCP.qualifiedName: events.append(.call(id: id, input: input))
      case TurnPlanMCP.wrapUpQualifiedName: events.append(.wrapUp(id: id, input: input))
      default: break
      }
    }
    if message["stop_reason"] as? String == "end_turn" { events.append(.turnEnded) }
    return events
  }

  private static func events(inUserRecord record: [String: Any], _ message: [String: Any])
    -> [Event]
  {
    guard record["isMeta"] as? Bool != true, record["isCompactSummary"] as? Bool != true,
      record["isVisibleInTranscriptOnly"] as? Bool != true
    else { return [] }
    if message["content"] is String { return [.prompted] }
    let blocks = (message["content"] as? [[String: Any]]) ?? []
    if blocks.contains(where: { $0["type"] as? String != "tool_result" }) { return [.prompted] }
    return blocks.compactMap { block in
      guard block["is_error"] as? Bool == true, let id = block["tool_use_id"] as? String else {
        return nil
      }
      return .refused(id: id)
    }
  }

  private static func error(_ text: String, _ plan: TurnPlan?) -> Outcome {
    Outcome(plan: plan, text: text, isError: true)
  }

  private static var scopes: [String] { TurnPlanMCP.scopes }

  private static func isTrue(_ value: Any?) -> Bool {
    if let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() {
      return number.boolValue
    }
    return value as? String == "true"
  }

  /// A step number as an index, or nil when it names no step: a whole number from 1 to `count`,
  /// and never a boolean, which JSON hands over as a number too.
  private static func stepNumber(_ value: Any, in count: Int) -> Int? {
    guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else {
      return nil
    }
    let double = number.doubleValue
    guard double == double.rounded(), double >= 1, double <= Double(count) else { return nil }
    return Int(double) - 1
  }

  /// The steps an `items` list gives: those with text, at most `stepLimit`, each cut to
  /// `contentLimit` with its whitespace folded to single spaces, and any status but the two the
  /// app knows read as pending.
  private static func steps(_ items: [Any]) -> [Step] {
    var steps: [Step] = []
    for item in items {
      guard let item = item as? [String: Any], let raw = item["content"] as? String else {
        continue
      }
      let content = String(folded(raw).prefix(contentLimit))
      guard !content.isEmpty else { continue }
      let status: AgentTask.Status =
        switch item["status"] as? String {
        case "completed": .completed
        case "in_progress": .inProgress
        default: .pending
        }
      let session = (item["session"] as? String).map(folded).flatMap { $0.isEmpty ? nil : $0 }
      steps.append(Step(content: content, status: status, session: session))
      if steps.count >= stepLimit { break }
    }
    return steps
  }

  private static func folded(_ text: String) -> String {
    text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
  }
}
