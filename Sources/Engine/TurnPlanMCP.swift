import Foundation

/// The desktop app's turn server, `ccd_turn`, hosted by hukan under the same name — its
/// `update_plan` alone.
///
/// On Claude 5 models Claude Code no longer gives the agent task tools of its own (`TaskCreate`
/// and `TaskUpdate` are opted into, not offered), so the task list the card drew from the engine's
/// store (`AgentTask`) stays empty. The app keeps the list itself instead, through this tool, and
/// an agent that learnt the app keeps it here unchanged. The server rides the session's stream
/// exactly as `ccd_pr` does (`PullRequestMCP`); only the name and the tool differ.
///
/// The app's other tool, `wrap_up`, is not taken: it draws a recap and buttons under every turn
/// and asks for a call every turn, which changes how a conversation reads — a step to decide on
/// once the list is in use (`docs/model.md`). Without it the app's own rule stands: the last step
/// is left in progress and is checked off when the turn ends normally (`TurnPlan.endingTurn`).
enum TurnPlanMCP {
  static let serverName = "ccd_turn"
  static let updatePlanTool = "update_plan"
  /// The name the model calls it by, and the name the transcript records the call under.
  static let qualifiedName = "mcp__\(serverName)__\(updatePlanTool)"

  /// The app's description, with `wrap_up` absent and no `start_session` offer card: the practice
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
      searchHint: "task list, plan, todo: show the steps of the work in hand")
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

  /// One thing in a conversation that moves the plan.
  enum Event {
    /// An `update_plan` call, by its tool-use id where the record gives one, with its input.
    case call(id: String?, input: [String: Any])
    /// A turn that ended normally.
    case turnEnded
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

  /// The plan once a turn has ended normally: the step left in progress is checked off, as the
  /// app does when no `wrap_up` closes the turn.
  func endingTurn() -> TurnPlan {
    var next = self
    for index in next.steps.indices where next.steps[index].status == .inProgress {
      next.steps[index].status = .completed
    }
    return next
  }

  /// The plan a conversation's events leave, oldest first. Nil when no call ever set one.
  static func replay(_ events: [Event], from start: TurnPlan? = nil) -> TurnPlan? {
    events.reduce(start) { plan, event in
      switch event {
      case .call(_, let input): apply(input, to: plan).plan
      case .turnEnded: plan?.endingTurn()
      }
    }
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
  static func events(inRecord record: [String: Any]) -> [Event] {
    guard record["type"] as? String == "assistant",
      record["isApiErrorMessage"] as? Bool != true,
      let message = record["message"] as? [String: Any]
    else { return [] }
    var events: [Event] = []
    for block in (message["content"] as? [[String: Any]]) ?? []
    where block["type"] as? String == "tool_use"
      && block["name"] as? String == TurnPlanMCP.qualifiedName
    {
      events.append(
        .call(id: block["id"] as? String, input: block["input"] as? [String: Any] ?? [:]))
    }
    if message["stop_reason"] as? String == "end_turn" { events.append(.turnEnded) }
    return events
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
