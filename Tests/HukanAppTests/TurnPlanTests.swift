import XCTest

@testable import Hukan

/// The desktop app's `ccd_turn` server, its `update_plan` alone: the one function that moves the
/// plan, the plan replayed from the stream and from the transcript, the end of a turn, and the
/// task card drawing the plan in place of Claude Code's own task store.
final class TurnPlanTests: XCTestCase {
  private func items(_ steps: [(String, String)], scope: String? = "first_task") -> [String: Any] {
    var input: [String: Any] = [
      "items": steps.map { ["content": $0.0, "status": $0.1] }
    ]
    if let scope { input["scope"] = scope }
    return input
  }

  private let threeSteps = [
    ("Read the parser", "in_progress"), ("Fix the bug", "pending"), ("Run the tests", "pending"),
  ]

  private func plan(_ statuses: [AgentTask.Status]) -> TurnPlan {
    TurnPlan(
      steps: statuses.enumerated().map {
        TurnPlan.Step(content: "Step \($0.offset + 1)", status: $0.element, session: nil)
      })
  }

  // MARK: The server

  func testTheServerIsOfferedUnderTheDesktopAppsName() throws {
    XCTAssertEqual(TurnPlanMCP.serverName, "ccd_turn")
    XCTAssertEqual(TurnPlanMCP.qualifiedName, "mcp__ccd_turn__update_plan")
    let listing = TurnPlanMCP.toolList
    XCTAssertEqual(listing.compactMap { $0["name"] as? String }, ["update_plan", "wrap_up"])
    let tool = try XCTUnwrap(listing.first)
    XCTAssertEqual((tool["_meta"] as? [String: Any])?["anthropic/alwaysLoad"] as? Bool, true)
    XCTAssertEqual((tool["annotations"] as? [String: Any])?["readOnlyHint"] as? Bool, true)
    let schema = try XCTUnwrap(tool["inputSchema"] as? [String: Any])
    let properties = try XCTUnwrap(schema["properties"] as? [String: Any])
    XCTAssertEqual(
      (properties["scope"] as? [String: Any])?["enum"] as? [String],
      ["first_task", "continuation", "new_task"])
    XCTAssertEqual(Set(properties.keys), ["scope", "items", "advance", "done", "start"])
    // A turn without `wrap_up` still checks off its last step, so the description says so.
    XCTAssertTrue(TurnPlanMCP.description.contains("checked off when your turn ends normally"))
    XCTAssertFalse(TurnPlanMCP.description.lowercased().contains("hukan"))
  }

  func testTheInitializeRequestRegistersTheServer() {
    let servers = ClaudeSession.initializeRequest["sdkMcpServers"] as? [String]
    XCTAssertTrue(servers?.contains("ccd_turn") ?? false)
  }

  /// The card is the call's line, as it is for the engine's own task tools.
  func testTheCallRendersNoTranscriptLine() {
    XCTAssertTrue(Transcript.hasOwnCard(tool: TurnPlanMCP.qualifiedName))
    XCTAssertEqual(
      Transcript.toolUse(name: TurnPlanMCP.qualifiedName, input: ["advance": true]).length, 0)
  }

  /// The call names itself in its `_meta`, which is how a call and its block on the stream are
  /// matched.
  func testACallCarriesItsToolUseID() {
    var received: HukanMCP.Call?
    HukanMCP.handle(
      [
        "jsonrpc": "2.0", "id": 1, "method": "tools/call",
        "params": [
          "name": "update_plan", "arguments": ["advance": true],
          "_meta": ["claudecode/toolUseId": "toolu_1"],
        ],
      ], server: TurnPlanMCP.serverName, tools: TurnPlanMCP.toolList,
      handler: { call, done in
        received = call
        done(.text(""))
      }, reply: { _ in })
    XCTAssertEqual(received?.toolUseID, "toolu_1")
    XCTAssertEqual(received?.server, "ccd_turn")
  }

  // MARK: Applying a call

  func testItemsReplaceThePlanAndNeedAScope() {
    let missing = TurnPlan.apply(items(threeSteps, scope: nil), to: nil)
    XCTAssertTrue(missing.isError)
    XCTAssertNil(missing.plan)
    XCTAssertTrue(missing.text.hasPrefix("items also needs \"scope\""))
    XCTAssertTrue(TurnPlan.apply(items(threeSteps, scope: "someday"), to: nil).isError)

    let shown = TurnPlan.apply(items(threeSteps), to: plan([.completed]))
    XCTAssertFalse(shown.isError)
    XCTAssertEqual(shown.text, "Plan shown (3 steps).")
    XCTAssertEqual(shown.plan?.steps.map(\.content), threeSteps.map(\.0))
    XCTAssertEqual(shown.plan?.steps.map(\.status), [.inProgress, .pending, .pending])
  }

  func testItemsWithoutAStepThatSaysSomethingAreRefused() {
    let old = plan([.inProgress])
    let empty = TurnPlan.apply(["scope": "continuation", "items": [Any]()], to: old)
    XCTAssertTrue(empty.isError)
    XCTAssertEqual(empty.text, "items needs at least one step with content and status.")
    XCTAssertEqual(empty.plan, old, "a refused call changes nothing")
    let blank = TurnPlan.apply(
      ["scope": "continuation", "items": [["content": "  \n ", "status": "pending"]]], to: old)
    XCTAssertTrue(blank.isError)
  }

  /// The app's cap: steps past twelve are dropped, not refused.
  func testAPlanHoldsTwelveStepsAtMost() {
    let many = (1...15).map { ("Step \($0)", "pending") }
    let shown = TurnPlan.apply(items(many), to: nil)
    XCTAssertEqual(shown.plan?.steps.count, 12)
    XCTAssertEqual(shown.text, "Plan shown (12 steps).")
  }

  func testAStepIsFoldedToOneLineCutToLengthAndAnUnknownStatusIsPending() throws {
    let long = String(repeating: "word ", count: 60)
    let shown = TurnPlan.apply(
      [
        "scope": "new_task",
        "items": [
          ["content": "Fix\n  the   bug", "status": "blocked", "session": " parser-fix "],
          ["content": long, "status": "completed"],
        ],
      ], to: nil)
    let steps = try XCTUnwrap(shown.plan?.steps)
    XCTAssertEqual(steps[0].content, "Fix the bug")
    XCTAssertEqual(steps[0].status, .pending)
    XCTAssertEqual(steps[0].session, "parser-fix")
    XCTAssertEqual(steps[1].content.count, TurnPlan.contentLimit)
    XCTAssertNil(steps[1].session)
  }

  func testMoreThanOneStepInProgressIsShownWithAWarning() {
    let shown = TurnPlan.apply(
      items([("One", "in_progress"), ("Two", "in_progress")]), to: nil)
    XCTAssertEqual(shown.text, "Plan shown (2 steps). Keep only one step in_progress.")
  }

  /// `items` sets every status, so an update sent with it is said to have done nothing.
  func testAnUpdateSentWithItemsIsSaidToHaveChangedNothing() {
    var input = items(threeSteps)
    input["advance"] = true
    let shown = TurnPlan.apply(input, to: nil)
    XCTAssertEqual(shown.plan?.steps.map(\.status), [.inProgress, .pending, .pending])
    XCTAssertTrue(shown.text.hasPrefix("Plan shown (3 steps). items sets every step's status"))
  }

  func testAdvanceCompletesTheStepInProgressAndStartsTheNextPendingOne() {
    let first = TurnPlan.apply(["advance": true], to: plan([.inProgress, .pending, .pending]))
    XCTAssertEqual(first.plan?.steps.map(\.status), [.completed, .inProgress, .pending])
    XCTAssertEqual(first.text, "Plan updated: step 2 of 3 is in progress.")

    // The next pending one after it, and failing that the first one left.
    let wrapped = TurnPlan.apply(
      ["advance": "true"], to: plan([.pending, .completed, .inProgress]))
    XCTAssertEqual(wrapped.plan?.steps.map(\.status), [.inProgress, .completed, .completed])

    let last = TurnPlan.apply(["advance": true], to: plan([.completed, .inProgress]))
    XCTAssertEqual(last.plan?.steps.map(\.status), [.completed, .completed])
    XCTAssertEqual(last.text, "Plan updated: every step is done.")
  }

  func testDoneAndStartMarkStepsByNumber() {
    let moved = TurnPlan.apply(
      ["done": [1, 2], "start": 4], to: plan([.inProgress, .pending, .pending, .pending]))
    XCTAssertEqual(
      moved.plan?.steps.map(\.status), [.completed, .completed, .pending, .inProgress])
    XCTAssertEqual(moved.text, "Plan updated: step 4 of 4 is in progress.")

    let two = TurnPlan.apply(["start": 2], to: plan([.inProgress, .pending]))
    XCTAssertEqual(
      two.text,
      "Plan updated: steps 1, 2 of 2 are in progress; keep one and send {\"done\": [n]} for any "
        + "you finished.")
  }

  /// A number naming no step changes nothing at all — not even the steps the others named.
  func testANumberOutOfRangeChangesNothingAndSaysWhichNumbersDo() {
    let old = plan([.inProgress, .pending, .pending])
    for input: [String: Any] in [
      ["done": [1, 4]], ["start": 0], ["done": [2.5]], ["done": [true]], ["start": "2"],
    ] {
      let refused = TurnPlan.apply(input, to: old)
      XCTAssertTrue(refused.isError, "\(input)")
      XCTAssertEqual(refused.plan, old)
      XCTAssertTrue(refused.text.contains("the list has 3 steps"), refused.text)
    }
  }

  func testAnUpdateWithNothingToUpdateIsRefused() {
    let pass =
      "Pass {\"items\": [...]} (whole plan), {\"advance\": true}, or {\"done\": [n], \"start\": m}."
    XCTAssertEqual(TurnPlan.apply([:], to: plan([.inProgress])).text, pass)
    XCTAssertEqual(TurnPlan.apply(["advance": false], to: plan([.inProgress])).text, pass)
    let noPlan = TurnPlan.apply(["advance": true], to: nil)
    XCTAssertTrue(noPlan.isError)
    XCTAssertEqual(noPlan.text, pass)
    XCTAssertNil(noPlan.plan)
  }

  func testTheEndOfATurnChecksOffTheStepLeftInProgress() {
    XCTAssertEqual(
      plan([.completed, .inProgress]).endingTurn().steps.map(\.status), [.completed, .completed])
    XCTAssertEqual(
      plan([.inProgress, .pending]).endingTurn().steps.map(\.status), [.completed, .pending])
    XCTAssertTrue(plan([.completed, .inProgress]).endingTurn().isFinished)
  }

  func testClosingATurnChecksOffEveryStep() {
    XCTAssertEqual(
      plan([.completed, .inProgress, .pending]).closingTurn().steps.map(\.status),
      [.completed, .completed, .completed])
  }

  // MARK: The transcript and the stream

  /// One record per content block, as the engine writes an assistant message.
  private func assistant(
    _ uuid: String, parent: String?, toolUse: (id: String, input: [String: Any])? = nil,
    text: String? = nil, stop: String
  ) -> [String: Any] {
    var content: [[String: Any]] = []
    if let toolUse {
      content.append([
        "type": "tool_use", "id": toolUse.id, "name": TurnPlanMCP.qualifiedName,
        "input": toolUse.input,
      ])
    }
    if let text { content.append(["type": "text", "text": text]) }
    return [
      "type": "assistant", "uuid": uuid, "parentUuid": parent ?? NSNull(),
      "timestamp": "2026-12-06T10:00:00.000Z",
      "message": ["role": "assistant", "content": content, "stop_reason": stop],
    ]
  }

  private func user(_ uuid: String, parent: String?, text: String) -> [String: Any] {
    [
      "type": "user", "uuid": uuid, "parentUuid": parent ?? NSNull(),
      "timestamp": "2026-12-06T10:00:00.000Z",
      "message": ["role": "user", "content": text],
    ]
  }

  private func toolResult(_ uuid: String, parent: String, for id: String) -> [String: Any] {
    [
      "type": "user", "uuid": uuid, "parentUuid": parent,
      "timestamp": "2026-12-06T10:00:00.000Z",
      "message": [
        "role": "user",
        "content": [["type": "tool_result", "tool_use_id": id, "content": "Plan updated."]],
      ],
    ]
  }

  /// Two turns: the first sets a plan, advances, and ends normally on its last step; the second
  /// sets a new plan and is cut off before it ends.
  private var conversation: [[String: Any]] {
    [
      user("u1", parent: nil, text: "fix the parser"),
      assistant(
        "a1", parent: "u1", toolUse: ("t1", items(threeSteps)), stop: "tool_use"),
      toolResult("r1", parent: "a1", for: "t1"),
      assistant("a2", parent: "r1", toolUse: ("t2", ["advance": true]), stop: "tool_use"),
      toolResult("r2", parent: "a2", for: "t2"),
      assistant("a3", parent: "r2", toolUse: ("t3", ["advance": true]), stop: "tool_use"),
      toolResult("r3", parent: "a3", for: "t3"),
      assistant("a4", parent: "r3", text: "Done.", stop: "end_turn"),
      user("u2", parent: "a4", text: "now the docs"),
      assistant(
        "a5", parent: "u2",
        toolUse: ("t4", items([("Read the docs", "in_progress")], scope: "continuation")),
        stop: "tool_use"),
      toolResult("r5", parent: "a5", for: "t4"),
    ]
  }

  private func transcriptRoot() throws -> URL {
    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("hukan-plan-\(UUID().uuidString)").resolvingSymlinksInPath()
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let directory = ClaudeSessionStore.directory(for: root)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    addTeardownBlock {
      try? FileManager.default.removeItem(at: directory)
      try? FileManager.default.removeItem(at: root)
    }
    return root
  }

  private func write(_ records: [[String: Any]], id: UUID, in root: URL) throws {
    let lines = try records.map {
      String(data: try JSONSerialization.data(withJSONObject: $0), encoding: .utf8)!
    }
    try (lines.joined(separator: "\n") + "\n").write(
      to: ClaudeSessionStore.transcriptURL(id: id, worktree: root), atomically: true,
      encoding: .utf8)
  }

  private func spin(until done: () -> Bool, timeout: TimeInterval = 30) {
    let deadline = Date(timeIntervalSinceNow: timeout)
    while !done(), Date() < deadline {
      RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01))
    }
  }

  private let success = ClaudeEvent(
    type: "result", subtype: "success", payload: ["is_error": false, "result": ""])

  /// The same conversation as the stream delivers it: the assistant records, and a `result` at
  /// the end of the turn that ended.
  private func playLive(into session: AgentSession) {
    for record in conversation {
      session.apply(ClaudeEvent(type: record["type"] as! String, subtype: nil, payload: record))
      if record["uuid"] as? String == "a4" { session.apply(success) }
    }
  }

  func testTheTranscriptReplaysToThePlanTheStreamLeft() throws {
    let root = try transcriptRoot()
    let id = UUID()
    try write(conversation, id: id, in: root)
    let history = try XCTUnwrap(ClaudeSessionStore.history(id: id, worktree: root))
    let replayed = TurnPlan.replay(history.planEvents)

    let live = AgentSession(worktreeID: UUID())
    playLive(into: live)
    XCTAssertEqual(live.turnPlan, replayed)
    XCTAssertEqual(replayed?.steps.map(\.content), ["Read the docs"])
    XCTAssertEqual(replayed?.steps.map(\.status), [.inProgress], "the second turn never ended")

    // Read back by a session opened on it, the same plan.
    let reopened = AgentSession(id: id, worktreeID: UUID(), isDetached: true)
    reopened.loadHistoryIfNeeded(at: root)
    spin(until: { reopened.turnPlan != nil })
    XCTAssertEqual(reopened.turnPlan, replayed)
  }

  /// Rolled back to before the second message, the plan is the one the first turn left — read
  /// along the branch that ends at the cut, before anything has been written after it.
  func testARollbackReplaysThePlanUpToTheCut() throws {
    let root = try transcriptRoot()
    let id = UUID()
    try write(conversation, id: id, in: root)
    let kept = ClaudeSessionStore.planEvents(id: id, worktree: root, through: "a4")
    XCTAssertEqual(
      TurnPlan.replay(kept)?.steps.map(\.status), [.completed, .completed, .completed])
    XCTAssertEqual(TurnPlan.replay(kept)?.steps.count, 3)
  }

  /// The first turn alone: its last step, left in progress, is checked off by the turn's end —
  /// live by the `result`, and in the file by the `end_turn` that closed it.
  func testANormalTurnEndChecksOffTheLastStepLiveAndOnReplay() throws {
    let firstTurn = Array(conversation.prefix(8))
    let events = firstTurn.flatMap(TurnPlan.events(inRecord:))
    XCTAssertEqual(
      TurnPlan.replay(events)?.steps.map(\.status), [.completed, .completed, .completed])

    let live = AgentSession(worktreeID: UUID())
    for record in firstTurn {
      live.apply(ClaudeEvent(type: record["type"] as! String, subtype: nil, payload: record))
    }
    XCTAssertEqual(live.turnPlan?.steps.map(\.status), [.completed, .completed, .inProgress])
    XCTAssertTrue(live.hasOpenTasks)
    live.apply(success)
    XCTAssertEqual(live.turnPlan, TurnPlan.replay(events))
    XCTAssertFalse(live.hasOpenTasks, "every step done: the card leaves")
  }

  /// A turn that failed is not one that ended normally, and leaves its step where it was.
  func testAFailedTurnChecksNothingOff() {
    let live = AgentSession(worktreeID: UUID())
    live.apply(
      ClaudeEvent(
        type: "assistant", subtype: nil,
        payload: assistant(
          "a1", parent: nil, toolUse: ("t1", items(threeSteps)), stop: "tool_use")))
    live.apply(
      ClaudeEvent(
        type: "result", subtype: "success", payload: ["is_error": true, "result": "offline"]))
    XCTAssertEqual(live.turnPlan?.steps.first?.status, .inProgress)
    // Nor does a synthetic error message mark a turn's end in the file.
    var synthetic = assistant("e1", parent: nil, text: "API Error", stop: "end_turn")
    synthetic["isApiErrorMessage"] = true
    XCTAssertTrue(TurnPlan.events(inRecord: synthetic).isEmpty)
  }

  /// A local slash command ends in a successful `result` with no message of the agent's. After an
  /// interrupted turn that left a step in progress, it must not check that step off — the replay
  /// of the transcript, which has no `end_turn` for it, would put it back.
  func testATurnTheAgentDidNotCloseChecksNothingOff() {
    let live = AgentSession(worktreeID: UUID())
    live.apply(block("t1", items(threeSteps)))
    // The turn stops on the tool call: no message closed it.
    live.apply(
      ClaudeEvent(type: "result", subtype: "error_during_execution", payload: ["is_error": true]))
    live.apply(success)  // `/cost`, say
    XCTAssertEqual(live.turnPlan?.steps.first?.status, .inProgress)

    // A message the agent closed the turn with, its stop reason unspelt on the stream.
    live.apply(
      ClaudeEvent(
        type: "assistant", subtype: nil,
        payload: [
          "message": ["role": "assistant", "content": [["type": "text", "text": "Done."]]]
        ]))
    live.apply(success)
    XCTAssertEqual(live.turnPlan?.steps.first?.status, .completed)
  }

  /// Two cuts in a row: the first one's read landing last must not bring back what the second
  /// cut dropped.
  func testASupersededRollbackReadIsDropped() {
    let session = AgentSession(worktreeID: UUID())
    let first = session.startPlanRead()
    let second = session.startPlanRead()
    let kept: [TurnPlan.Event] = [.call(id: "t1", input: items([("Kept", "in_progress")]))]
    let dropped: [TurnPlan.Event] = [.call(id: "t0", input: items([("Dropped", "in_progress")]))]
    session.landPlanRead(kept, reads: second)
    session.landPlanRead(dropped, reads: first)
    XCTAssertEqual(session.turnPlan?.steps.map(\.content), ["Kept"])
  }

  /// A branch has the plan its source had at the point it was taken, before its own transcript
  /// exists — so the `advance` its first turn sends moves that plan instead of being refused.
  func testABranchInheritsThePlanUpToItsForkPoint() throws {
    let root = try transcriptRoot()
    let source = UUID()
    try write(conversation, id: source, in: root)
    let branch = AgentSession(worktreeID: UUID())
    branch.loadHistoryIfNeeded(at: root)  // no file of its own yet
    branch.inheritPlan(fromConversation: source, in: root, through: "r2")
    spin(until: { branch.turnPlan != nil })
    XCTAssertEqual(branch.turnPlan?.steps.map(\.status), [.completed, .inProgress, .pending])
    branch.apply(block("b1", ["advance": true]))
    XCTAssertEqual(branch.turnPlan?.steps.map(\.status), [.completed, .completed, .inProgress])
  }

  /// A subagent's call is not the conversation's plan.
  func testASubagentsCallDoesNotMoveThePlan() {
    let live = AgentSession(worktreeID: UUID())
    var record = assistant("s1", parent: nil, toolUse: ("t9", items(threeSteps)), stop: "tool_use")
    record["parent_tool_use_id"] = "toolu_agent"
    live.apply(ClaudeEvent(type: "assistant", subtype: nil, payload: record))
    XCTAssertNil(live.turnPlan)
    XCTAssertFalse(AgentSession.isSubagentMessage(["parent_tool_use_id": NSNull()]))
  }

  // MARK: The call and its block

  private func call(_ input: [String: Any], id: String?) -> HukanMCP.Call {
    HukanMCP.Call(
      name: TurnPlanMCP.updatePlanTool, arguments: input, server: TurnPlanMCP.serverName,
      toolUseID: id)
  }

  /// A call's answer box: filled whenever the session answers, which may be later than the call.
  private final class Answer {
    var value: (text: String, isError: Bool)?
  }

  private func ask(_ session: AgentSession, _ call: HukanMCP.Call) -> Answer {
    let box = Answer()
    session.performTool(call) { outcome in
      switch outcome {
      case .text(let text): box.value = (text, false)
      case .error(let text): box.value = (text, true)
      case .image: box.value = ("image", true)
      }
    }
    return box
  }

  private func block(_ id: String, _ input: [String: Any], subagent: Bool = false) -> ClaudeEvent {
    var payload = assistant(id, parent: nil, toolUse: (id, input), stop: "tool_use")
    payload["parent_tool_use_id"] = subagent ? "toolu_agent" : NSNull()
    return ClaudeEvent(type: "assistant", subtype: nil, payload: payload)
  }

  /// The call and its block arrive in either order, and the plan moves once. A call ahead of its
  /// block is answered when the block arrives, with what the block did.
  func testTheCallAndItsBlockMoveThePlanOnceInEitherOrder() {
    let callFirst = AgentSession(worktreeID: UUID())
    callFirst.turnPlan = plan([.inProgress, .pending, .pending])
    let early = ask(callFirst, call(["advance": true], id: "t1"))
    XCTAssertNil(early.value, "held for its block")
    callFirst.apply(block("t1", ["advance": true]))
    XCTAssertEqual(early.value?.text, "Plan updated: step 2 of 3 is in progress.")

    let blockFirst = AgentSession(worktreeID: UUID())
    blockFirst.turnPlan = plan([.inProgress, .pending, .pending])
    blockFirst.apply(block("t1", ["advance": true]))
    let late = ask(blockFirst, call(["advance": true], id: "t1"))

    XCTAssertEqual(late.value?.text, early.value?.text)
    XCTAssertEqual(callFirst.turnPlan, blockFirst.turnPlan)
    XCTAssertEqual(blockFirst.turnPlan?.steps.map(\.status), [.completed, .inProgress, .pending])
  }

  func testARefusedCallIsAnErrorResult() {
    let session = AgentSession(worktreeID: UUID())
    session.apply(block("t1", ["advance": true]))
    let refused = ask(session, call(["advance": true], id: "t1"))
    XCTAssertEqual(refused.value?.isError, true)
    XCTAssertTrue(refused.value?.text.hasPrefix("Pass {\"items\"") ?? false)
  }

  /// A subagent's call is told it is not shown, whichever of the call and its block came first,
  /// and moves nothing.
  func testASubagentsCallIsRefusedInEitherOrder() {
    let blockFirst = AgentSession(worktreeID: UUID())
    blockFirst.apply(block("s1", items(threeSteps), subagent: true))
    let late = ask(blockFirst, call(items(threeSteps), id: "s1"))
    XCTAssertEqual(late.value?.text, AgentSession.subagentPlanRefusal)
    XCTAssertEqual(late.value?.isError, true)

    let callFirst = AgentSession(worktreeID: UUID())
    let early = ask(callFirst, call(items(threeSteps), id: "s1"))
    XCTAssertNil(early.value)
    callFirst.apply(block("s1", items(threeSteps), subagent: true))
    XCTAssertEqual(early.value?.text, AgentSession.subagentPlanRefusal)

    XCTAssertNil(blockFirst.turnPlan)
    XCTAssertNil(callFirst.turnPlan)
  }

  /// A call whose block never comes is answered once the wait runs out, as a subagent's — and
  /// moves nothing.
  func testACallWhoseBlockNeverComesIsAnsweredAfterTheWait() {
    let saved = AgentSession.planBlockWait
    AgentSession.planBlockWait = 0.05
    defer { AgentSession.planBlockWait = saved }
    let session = AgentSession(worktreeID: UUID())
    let unseen = ask(session, call(items(threeSteps), id: "x1"))
    spin(until: { unseen.value != nil })
    XCTAssertEqual(unseen.value?.text, AgentSession.unseenPlanCallAnswer)
    XCTAssertNil(session.turnPlan)
  }

  // MARK: Conversations

  /// A reset starts a conversation with no plan; what follows is the new one's own.
  func testAResetLeavesThePlanWithTheConversationItReplaced() {
    let oldID = UUID()
    let session = AgentSession(id: oldID, worktreeID: UUID())
    session.apply(block("t1", items(threeSteps)))
    XCTAssertNotNil(session.turnPlan)
    session.apply(
      ClaudeEvent(
        type: "conversation_reset", subtype: nil,
        payload: [
          "type": "conversation_reset", "new_conversation_id": UUID().uuidString.lowercased(),
          "session_id": oldID.uuidString.lowercased(), "trigger": "clear",
        ]))
    XCTAssertNil(session.turnPlan)
    XCTAssertFalse(session.hasOpenTasks)
    session.apply(block("t2", items([("Start over", "in_progress")], scope: "new_task")))
    XCTAssertEqual(session.turnPlan?.steps.map(\.content), ["Start over"])
  }

  /// Going back to a conversation a reset replaced brings back that conversation's plan, read
  /// off its transcript.
  func testGoingBackBringsBackThatConversationsPlan() throws {
    let root = try transcriptRoot()
    let oldID = UUID()
    let newID = UUID()
    try write(conversation, id: oldID, in: root)
    let session = AgentSession(id: oldID, worktreeID: UUID())
    session.loadHistoryIfNeeded(at: root)
    spin(until: { session.turnPlan != nil })
    session.apply(
      ClaudeEvent(
        type: "conversation_reset", subtype: nil,
        payload: [
          "type": "conversation_reset", "new_conversation_id": UUID().uuidString.lowercased(),
          "session_id": oldID.uuidString.lowercased(), "trigger": "clear",
        ]))
    session.apply(
      ClaudeEvent(
        type: "system", subtype: "init",
        payload: ["session_id": newID.uuidString.lowercased(), "model": "claude-test"]))
    session.apply(success)
    XCTAssertNil(session.turnPlan)

    session.resumePreviousConversation()
    XCTAssertEqual(session.id, oldID)
    spin(until: { session.turnPlan != nil })
    XCTAssertEqual(session.turnPlan?.steps.map(\.content), ["Read the docs"])
  }

  /// A history read that lands after the stream has moved the plan keeps the stream's newer calls.
  func testAReadLandingAfterLiveCallsKeepsThem() throws {
    let root = try transcriptRoot()
    let id = UUID()
    try write(Array(conversation.prefix(3)), id: id, in: root)
    let session = AgentSession(id: id, worktreeID: UUID(), isDetached: true)
    // The first call is already in the file; the advance after it is not.
    session.apply(block("t1", items(threeSteps)))
    session.apply(block("t2", ["advance": true]))
    session.loadHistoryIfNeeded(at: root)
    let control = AgentSession(id: id, worktreeID: UUID(), isDetached: true)
    control.loadHistoryIfNeeded(at: root)
    spin(until: { control.turnPlan != nil })
    spin(until: { false }, timeout: 0.3)
    XCTAssertEqual(session.turnPlan?.steps.map(\.status), [.completed, .inProgress, .pending])
  }

  // MARK: The card

  func testTheCardDrawsThePlanInPlaceOfTheTaskStore() {
    let session = AgentSession(worktreeID: UUID())
    session.tasks = [
      AgentTask(id: "1", subject: "From the store", activeForm: "", status: .pending, blockedBy: [])
    ]
    XCTAssertEqual(session.listedTasks.map(\.subject), ["From the store"])
    XCTAssertTrue(session.hasOpenTasks)

    session.turnPlan = TurnPlan(steps: [
      TurnPlan.Step(content: "Fix the bug", status: .completed, session: nil),
      TurnPlan.Step(content: "Run the tests", status: .inProgress, session: "tests"),
    ])
    XCTAssertEqual(session.listedTasks.map(\.subject), ["Fix the bug", "Run the tests"])
    XCTAssertEqual(session.listedTasks.map(\.id), ["1", "2"])
    XCTAssertEqual(session.listedTasks.last?.note, "tests")
    XCTAssertEqual(TaskCard.currentLabel(of: session.listedTasks), "Run the tests")
    XCTAssertTrue(session.hasOpenTasks)

    session.turnPlan = session.turnPlan?.endingTurn()
    XCTAssertFalse(session.hasOpenTasks, "a finished plan has no card, whatever the store holds")
  }

  /// A step handed to a side session shows that session's state, looked up among the sessions
  /// this one started; a name none answers to is shown as given.
  func testAStepNamesItsSideSessionAndWhatItIsDoing() {
    let workspace = Workspace()
    let parent = AgentSession(worktreeID: UUID())
    let side = AgentSession(worktreeID: UUID())
    side.origin = SessionOrigin(parentID: parent.id, name: "tests")
    workspace.sessions = [parent, side]
    parent.turnPlan = TurnPlan(steps: [
      TurnPlan.Step(content: "Run the tests", status: .inProgress, session: "tests"),
      TurnPlan.Step(content: "Write docs", status: .pending, session: "docs"),
    ])
    let notes = workspace.cardTasks(of: parent).map(\.note)
    XCTAssertEqual(notes, ["tests · idle", "docs"])
    XCTAssertEqual(TaskCard.stepState(of: side), "idle")
  }
}
