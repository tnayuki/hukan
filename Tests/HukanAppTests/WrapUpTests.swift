import XCTest

@testable import Hukan

/// The desktop app's `wrap_up`, on hukan's `ccd_turn` server: the handler's checks and answers,
/// the box and the status replayed from the stream and from the transcript, the box's life above
/// the composer, the rail's status line and blocked state, and the task list it checks off.
final class WrapUpTests: XCTestCase {
  // MARK: The server

  func testTheToolIsListedLoadedAndReadOnlyWithTheOfferedActions() throws {
    XCTAssertEqual(TurnPlanMCP.wrapUpQualifiedName, "mcp__ccd_turn__wrap_up")
    let tool = try XCTUnwrap(TurnPlanMCP.toolList.first { $0["name"] as? String == "wrap_up" })
    XCTAssertEqual((tool["_meta"] as? [String: Any])?["anthropic/alwaysLoad"] as? Bool, true)
    XCTAssertEqual((tool["annotations"] as? [String: Any])?["readOnlyHint"] as? Bool, true)
    let schema = try XCTUnwrap(tool["inputSchema"] as? [String: Any])
    XCTAssertEqual(schema["required"] as? [String], ["recap"])
    let properties = try XCTUnwrap(schema["properties"] as? [String: Any])
    XCTAssertEqual(Set(properties.keys), ["ask", "blocked", "actions", "recap"])
    let item = try XCTUnwrap(
      ((properties["actions"] as? [String: Any])?["items"] as? [String: Any])?["properties"]
        as? [String: Any])
    XCTAssertEqual(
      (item["action"] as? [String: Any])?["enum"] as? [String],
      ["commit", "create_pr", "verify", "archive"])
    XCTAssertFalse(TurnPlanMCP.wrapUpDescription.lowercased().contains("hukan"))
    XCTAssertTrue(TurnPlanMCP.wrapUpDescription.contains("it also checks off the task list"))
    // The fields the person reads name their language, which the app's wording does not.
    XCTAssertTrue(
      TurnPlanMCP.wrapUpDescription.contains("in the language the user writes to you in"))
    for field in ["ask", "recap"] {
      let text = (properties[field] as? [String: Any])?["description"] as? String ?? ""
      XCTAssertTrue(text.contains("language"), field)
    }
    XCTAssertTrue(
      ((item["label"] as? [String: Any])?["description"] as? String ?? "").contains(
        "user's language"))
  }

  /// The box is the call's card; the call draws no transcript line.
  func testTheCallRendersNoTranscriptLine() {
    XCTAssertTrue(Transcript.hasOwnCard(tool: TurnPlanMCP.wrapUpQualifiedName))
  }

  // MARK: The handler

  private let all: Set<String> = ["commit", "create_pr", "verify", "archive"]

  private func read(_ input: [String: Any], available: Set<String>? = nil) -> TurnWrapUp.Outcome {
    TurnWrapUp.read(input, id: "w1", available: available ?? all)
  }

  func testARecapIsRequired() {
    for input: [String: Any] in [[:], ["recap": "   "], ["ask": "Ship it?"]] {
      let outcome = read(input)
      XCTAssertTrue(outcome.isError)
      XCTAssertNil(outcome.wrapUp)
      XCTAssertTrue(outcome.text.hasPrefix("recap is required"), outcome.text)
    }
  }

  func testARecapAloneIsTheStatusAndDrawsNoBox() throws {
    let outcome = read(["recap": "The parser is fixed. Tests pass."])
    XCTAssertFalse(outcome.isError)
    XCTAssertEqual(
      outcome.text,
      "Nothing is pending, so the app draws no box; the recap is the session's status. Your "
        + "closing message is your answer to the user: write it now, as the last thing you say "
        + "this turn.")
    let wrapUp = try XCTUnwrap(outcome.wrapUp)
    XCTAssertFalse(wrapUp.showsBox)
    XCTAssertEqual(wrapUp.status, "The parser is fixed.")
  }

  func testAQuestionWithButtonsIsShownInTheBox() throws {
    let outcome = read([
      "recap": "The fix is in; nothing committed.", "ask": "Commit it?",
      "actions": [["action": "commit"], ["label": "Not yet"]],
    ])
    XCTAssertEqual(
      outcome.text,
      "Shown in the next-step box. Your closing message is your answer to the user: write it "
        + "now, in full, as the last thing you say this turn. The box asks your question, so do "
        + "not ask it again.")
    let wrapUp = try XCTUnwrap(outcome.wrapUp)
    XCTAssertTrue(wrapUp.showsBox)
    XCTAssertEqual(wrapUp.ask, "Commit it?")
    XCTAssertEqual(wrapUp.actions, [.app("commit"), .reply("Not yet")])
  }

  /// A question with no button to answer it is no box; the advice says why.
  func testAQuestionWithoutButtonsDrawsNoBox() throws {
    let outcome = read(["recap": "Done.", "ask": "Which first?"])
    XCTAssertFalse(outcome.isError)
    XCTAssertTrue(
      outcome.text.hasPrefix(
        "The app draws no box for this call; the recap is the session's status. Do not call "
          + "wrap_up again this turn"), outcome.text)
    XCTAssertTrue(outcome.text.contains("The box drew no buttons"))
    XCTAssertTrue(
      outcome.text.hasSuffix("and put your question to the user there."), outcome.text)
    XCTAssertFalse(try XCTUnwrap(outcome.wrapUp).showsBox)
  }

  /// Blocked is a box on its own, and the session waits on the person.
  func testBlockedIsShownEvenWithoutButtons() throws {
    let outcome = read([
      "recap": "Stopped at the schema.", "ask": "Drop the column?", "blocked": true,
    ])
    XCTAssertTrue(outcome.text.hasPrefix("Shown in the next-step box."))
    let wrapUp = try XCTUnwrap(outcome.wrapUp)
    XCTAssertTrue(wrapUp.blocked)
    XCTAssertTrue(wrapUp.showsBox)
    XCTAssertEqual(wrapUp.ask, "Drop the column?")
  }

  func testMergeIsRefusedHukanDoesNotMerge() {
    let outcome = read(["recap": "Ready.", "ask": "Merge?", "actions": [["action": "merge"]]])
    XCTAssertTrue(outcome.isError)
    XCTAssertNil(outcome.wrapUp)
    XCTAssertTrue(outcome.text.contains("hukan does not merge"), outcome.text)
  }

  func testThePullRequestActionsAreRefusedForWantOfItsState() {
    for action in ["fix_ci", "address_comments", "resolve_conflicts"] {
      let outcome = read(["recap": "Red.", "ask": "Fix?", "actions": [["action": action]]])
      XCTAssertTrue(outcome.isError, action)
      XCTAssertTrue(outcome.text.contains("pull request's state"), outcome.text)
    }
  }

  func testAnActionThatDoesNotHoldIsRefused() {
    let commit = read(
      ["recap": "Read only.", "ask": "Commit?", "actions": [["action": "commit"]]],
      available: ["verify", "archive"])
    XCTAssertTrue(commit.isError)
    XCTAssertTrue(commit.text.contains("commit (the worktree has nothing to commit)"), commit.text)
    XCTAssertTrue(commit.text.contains("app actions available: verify, archive"), commit.text)
    let pr = read(
      ["recap": "Done.", "ask": "Open a PR?", "actions": [["action": "create_pr"]]],
      available: ["commit", "verify", "archive"])
    XCTAssertTrue(pr.isError)
    XCTAssertTrue(pr.text.contains("create_pr (the branch has no commits"), pr.text)
    // One that holds is drawn.
    XCTAssertFalse(
      read(
        ["recap": "Done.", "ask": "Open a PR?", "actions": [["action": "create_pr"]]],
        available: ["create_pr"]
      ).isError)
  }

  /// A value holding the start of another parameter swallowed it: refused, saying which.
  func testASwallowedParameterIsRefused() {
    let swallowed = read([
      "recap": "Done.</recap>\n<parameter name=\"ask\">Ship it?", "actions": [["label": "Yes"]],
    ])
    XCTAssertTrue(swallowed.isError)
    XCTAssertTrue(
      swallowed.text.hasPrefix("Not shown: recap's value holds the start of the ask parameter"),
      swallowed.text)
    let invoke = read(["recap": "Done. <invoke name=\"Bash\">"])
    XCTAssertTrue(invoke.isError)
    XCTAssertTrue(invoke.text.contains("start of another tool call"), invoke.text)
    // A field that was sent on its own is no swallowed one; the stray tag is only cut off.
    let sent = read(["recap": "Done. <parameter name=\"ask\">x", "ask": "Ship it?"])
    XCTAssertFalse(sent.isError)
    XCTAssertEqual(sent.wrapUp?.recap, "Done.")
  }

  func testThePreviousFieldNamesAreReadWithANote() throws {
    let outcome = read([
      "outcome": "Migrated.", "next_ask": "Deploy?", "next_actions": [["label": "Deploy"]],
    ])
    XCTAssertFalse(outcome.isError)
    XCTAssertTrue(outcome.text.contains("previous field names"), outcome.text)
    let wrapUp = try XCTUnwrap(outcome.wrapUp)
    XCTAssertEqual(wrapUp.recap, "Migrated.")
    XCTAssertEqual(wrapUp.ask, "Deploy?")
    XCTAssertEqual(wrapUp.actions, [.reply("Deploy")])
  }

  func testTheAdviceOnLengthsAndCounts() throws {
    let long = String(repeating: "word ", count: 80)
    let outcome = read([
      "recap": long, "ask": String(repeating: "q", count: 120) + "?",
      "actions": [
        ["label": "Yes please do all of it now"], ["label": "No", "message": "x"],
        ["label": "Later"],
      ],
    ])
    XCTAssertFalse(outcome.isError)
    XCTAssertTrue(outcome.text.contains("ask is the decision alone"), outcome.text)
    XCTAssertTrue(outcome.text.contains("actions is 1–2 buttons; this call had 3"), outcome.text)
    XCTAssertTrue(outcome.text.contains("A reply label is a button"), outcome.text)
    XCTAssertTrue(outcome.text.contains("A reply takes no message"), outcome.text)
    XCTAssertTrue(outcome.text.contains("recap is two or three sentences"), outcome.text)
    let wrapUp = try XCTUnwrap(outcome.wrapUp)
    XCTAssertEqual(wrapUp.actions.count, 2, "past the second, dropped")
    XCTAssertEqual(wrapUp.recap.count, TurnWrapUp.recapLimit)
  }

  /// A reply that would run a command is dropped — and, as the recommendation, the question too.
  func testAReplyThatWouldRunACommandIsDropped() throws {
    let outcome = read(["recap": "Done.", "ask": "Next?", "actions": [["label": "/clear"]]])
    XCTAssertTrue(outcome.text.contains("starts with \"/\" or \"!\""), outcome.text)
    let wrapUp = try XCTUnwrap(outcome.wrapUp)
    XCTAssertNil(wrapUp.ask)
    XCTAssertTrue(wrapUp.actions.isEmpty)
    XCTAssertFalse(wrapUp.showsBox)
    let second = try XCTUnwrap(
      read([
        "recap": "Done.", "ask": "Next?", "actions": [["label": "Go"], ["label": "!rm"]],
      ]).wrapUp)
    XCTAssertEqual(second.actions, [.reply("Go")])
  }

  /// The box drops what the warning says it drops, judged on what was sent: a legacy `message`
  /// that would run a command, and an invisible character past where the label is cut.
  func testTheBoxDropsWhatTheWarningSaysItDrops() throws {
    let hidden = String(repeating: "a", count: TurnWrapUp.shownLabelLimit + 2) + "\u{FE0F}"
    for reply: [String: Any] in [["label": "Yes", "message": "/clear"], ["label": hidden]] {
      let input: [String: Any] = [
        "recap": "Done.", "ask": "Go?", "actions": [reply, ["label": "No"]],
      ]
      let outcome = read(input)
      XCTAssertTrue(outcome.text.contains("The app drops a reply"), outcome.text)
      let wrapUp = try XCTUnwrap(outcome.wrapUp)
      XCTAssertTrue(wrapUp.actions.isEmpty, "the recommendation went, and the question with it")
      XCTAssertNil(wrapUp.ask)
      XCTAssertEqual(TurnWrapUp.box(input, id: "w1", available: nil), wrapUp, "replay agrees")
    }
  }

  func testNewSessionIsDroppedWithANote() throws {
    let outcome = read([
      "recap": "Done.", "ask": "Split it?",
      "actions": [["action": "new_session"], ["label": "Here"]],
    ])
    XCTAssertFalse(outcome.isError)
    XCTAssertTrue(outcome.text.contains("new_session is no longer an action"), outcome.text)
    XCTAssertEqual(try XCTUnwrap(outcome.wrapUp).actions, [.reply("Here")])
  }

  func testTheStatusIsTheRecapsFirstSentence() {
    XCTAssertEqual(TurnWrapUp.firstSentence(of: "v1.2 is out. Notes are up."), "v1.2 is out.")
    XCTAssertEqual(TurnWrapUp.firstSentence(of: "修正しました。テストは通っています。"), "修正しました。")
    XCTAssertEqual(TurnWrapUp.firstSentence(of: "No full stop here"), "No full stop here")
    XCTAssertEqual(TurnWrapUp.firstSentence(of: "Line\n  one. Two."), "Line one.")
  }

  // MARK: The stream and the transcript

  private func user(_ uuid: String, parent: String?, text: String) -> [String: Any] {
    [
      "type": "user", "uuid": uuid, "parentUuid": parent ?? NSNull(),
      "timestamp": "2026-12-06T10:00:00.000Z", "isReplay": true,
      "message": ["role": "user", "content": text],
    ]
  }

  private func assistant(
    _ uuid: String, parent: String?, tool: (id: String, name: String, input: [String: Any])? = nil,
    text: String? = nil, stop: String
  ) -> [String: Any] {
    var content: [[String: Any]] = []
    if let tool {
      content.append(["type": "tool_use", "id": tool.id, "name": tool.name, "input": tool.input])
    }
    if let text { content.append(["type": "text", "text": text]) }
    return [
      "type": "assistant", "uuid": uuid, "parentUuid": parent ?? NSNull(),
      "timestamp": "2026-12-06T10:00:00.000Z", "parent_tool_use_id": NSNull(),
      "message": ["role": "assistant", "content": content, "stop_reason": stop],
    ]
  }

  private func result(_ uuid: String, parent: String, for id: String, error: Bool = false)
    -> [String: Any]
  {
    [
      "type": "user", "uuid": uuid, "parentUuid": parent,
      "timestamp": "2026-12-06T10:00:00.000Z",
      "message": [
        "role": "user",
        "content": [
          ["type": "tool_result", "tool_use_id": id, "content": "ok", "is_error": error]
        ],
      ],
    ]
  }

  private let plan: [String: Any] = [
    "scope": "first_task",
    "items": [
      ["content": "Fix it", "status": "completed"],
      ["content": "Test it", "status": "in_progress"],
      ["content": "Write docs", "status": "pending"],
    ],
  ]

  private let blockedWrapUp: [String: Any] = [
    "recap": "The fix is in. Nothing committed.", "ask": "Commit it?", "blocked": true,
    "actions": [["action": "verify"], ["label": "Not yet"]],
  ]

  /// One turn: a plan, a refused wrap-up, an accepted one, the closing text.
  private var conversation: [[String: Any]] {
    [
      user("u1", parent: nil, text: "fix the parser"),
      assistant(
        "a1", parent: "u1", tool: ("p1", TurnPlanMCP.qualifiedName, plan), stop: "tool_use"),
      result("r1", parent: "a1", for: "p1"),
      assistant(
        "a2", parent: "r1",
        tool: (
          "w0", TurnPlanMCP.wrapUpQualifiedName, ["recap": "x", "actions": [["action": "merge"]]]
        ),
        stop: "tool_use"),
      result("r2", parent: "a2", for: "w0", error: true),
      assistant(
        "a3", parent: "r2", tool: ("w1", TurnPlanMCP.wrapUpQualifiedName, blockedWrapUp),
        stop: "tool_use"),
      result("r3", parent: "a3", for: "w1"),
      assistant("a4", parent: "r3", text: "Here is what changed, in full.", stop: "end_turn"),
    ]
  }

  private let success = ClaudeEvent(
    type: "result", subtype: "success", payload: ["is_error": false, "result": ""])

  private func event(_ record: [String: Any]) -> ClaudeEvent {
    ClaudeEvent(type: record["type"] as! String, subtype: nil, payload: record)
  }

  private func call(_ input: [String: Any], id: String?) -> HukanMCP.Call {
    HukanMCP.Call(
      name: TurnPlanMCP.wrapUpTool, arguments: input, server: TurnPlanMCP.serverName,
      toolUseID: id)
  }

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

  /// The conversation as the stream delivers it, each hosted call answered after its block.
  private func playLive(into session: AgentSession) {
    for record in conversation {
      session.apply(event(record))
      if record["uuid"] as? String == "a2" {
        let refused = ask(
          session, call(["recap": "x", "actions": [["action": "merge"]]], id: "w0"))
        XCTAssertEqual(refused.value?.isError, true)
      }
      if record["uuid"] as? String == "a3" {
        let shown = ask(session, call(blockedWrapUp, id: "w1"))
        XCTAssertEqual(shown.value?.text.hasPrefix("Shown in the next-step box."), true)
      }
    }
    session.apply(success)
  }

  private func transcriptRoot() throws -> URL {
    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("hukan-wrapup-\(UUID().uuidString)").resolvingSymlinksInPath()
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

  func testTheTranscriptReplaysToTheBoxTheStreamLeft() throws {
    let live = AgentSession(worktreeID: UUID())
    playLive(into: live)
    let shown = try XCTUnwrap(live.turnWrapUp)
    XCTAssertEqual(shown.id, "w1", "the refused call left no box")
    XCTAssertTrue(shown.blocked)

    let root = try transcriptRoot()
    let id = UUID()
    try write(conversation, id: id, in: root)
    let history = try XCTUnwrap(ClaudeSessionStore.history(id: id, worktree: root))
    XCTAssertEqual(TurnWrapUp.replay(history.planEvents).shown, shown)

    let reopened = AgentSession(id: id, worktreeID: UUID(), isDetached: true)
    reopened.loadHistoryIfNeeded(at: root)
    spin(until: { reopened.turnWrapUp != nil })
    XCTAssertEqual(reopened.turnWrapUp, shown)
    XCTAssertEqual(reopened.nextStep, shown)
    XCTAssertEqual(reopened.railState, .needsAttention)
    XCTAssertEqual(reopened.turnPlan, live.turnPlan)

    // The tail the rail reads at launch says the same.
    XCTAssertEqual(ClaudeSessionStore.wrapUpTail(id: id, worktree: root).shown, shown)
    // Cut mid-line inside the turn, past the call: the tail starts at the next whole line and
    // still holds the call and the turn's end.
    let lastThree = try conversation.suffix(3).map {
      try JSONSerialization.data(withJSONObject: $0).count + 1
    }.reduce(0, +)
    XCTAssertEqual(
      ClaudeSessionStore.wrapUpTail(id: id, worktree: root, bytes: lastThree + 20).shown, shown)
    // A tail that misses the call reads as no wrap-up rather than a wrong one.
    XCTAssertNil(ClaudeSessionStore.wrapUpTail(id: id, worktree: root, bytes: 300).shown)
  }

  /// Once the person has written again, there is no box to bring back — on replay as live.
  func testAMessageAfterTheTurnLeavesNoBoxOnReplay() throws {
    let root = try transcriptRoot()
    let id = UUID()
    try write(conversation + [user("u2", parent: "a4", text: "go on")], id: id, in: root)
    let history = try XCTUnwrap(ClaudeSessionStore.history(id: id, worktree: root))
    XCTAssertNil(TurnWrapUp.replay(history.planEvents).shown)
    XCTAssertNil(ClaudeSessionStore.wrapUpTail(id: id, worktree: root).shown)
  }

  /// The box stands only after the turn: while the turn runs, nothing; at its normal end, the
  /// box, the status and the blocked state; a message puts all three away.
  func testTheBoxLifecycle() {
    let session = AgentSession(worktreeID: UUID())
    var records = conversation
    let closing = records.removeLast()
    for record in records { session.apply(event(record)) }
    XCTAssertNil(session.turnWrapUp, "not until the turn ends")
    XCTAssertNil(session.wrapUpStatus)
    session.apply(event(closing))
    session.apply(success)
    XCTAssertNotNil(session.nextStep)
    XCTAssertEqual(session.wrapUpStatus, "The fix is in.")
    XCTAssertEqual(session.railState, .needsAttention)
    XCTAssertEqual(session.state, .idle, "the row's state, not the session's")
    XCTAssertEqual(ExternalMCP.waitingOn(session), "an answer to \"Commit it?\"")
    // Said, but not refused: the turn is over, so a send from outside cuts nothing.
    guard
      case .text = ExternalMCP.send("commit it", to: session, from: "Claude", reattaching: nil)
    else { return XCTFail("a send after a blocked wrap-up was refused") }

    // The person's next message — here as the engine replays it — opens a turn.
    session.apply(event(user("u2", parent: "a4", text: "commit it")))
    XCTAssertNil(session.nextStep)
    XCTAssertNil(session.wrapUpStatus)
    XCTAssertEqual(session.railState, .idle)
    XCTAssertNil(ExternalMCP.waitingOn(session))
  }

  /// A box waits on the person whether or not the agent said `blocked`: the turn is over and the
  /// next move is theirs. A recap alone draws no box and waits on no one.
  func testAnyBoxWaitsOnThePerson() {
    func ended(on input: [String: Any]) -> AgentSession {
      let session = AgentSession(worktreeID: UUID())
      let records: [[String: Any]] = [
        user("u1", parent: nil, text: "fix the parser"),
        assistant(
          "a1", parent: "u1", tool: ("w1", TurnPlanMCP.wrapUpQualifiedName, input),
          stop: "tool_use"),
        result("r1", parent: "a1", for: "w1"),
        assistant("a2", parent: "r1", text: "Done.", stop: "end_turn"),
      ]
      for record in records { session.apply(event(record)) }
      session.apply(success)
      return session
    }
    let asked = ended(on: [
      "recap": "The fix is in.", "ask": "Commit it?", "actions": [["label": "Commit"]],
    ])
    XCTAssertNotNil(asked.nextStep)
    XCTAssertEqual(asked.railState, .needsAttention)
    let told = ended(on: ["recap": "The fix is in."])
    XCTAssertNil(told.nextStep)
    XCTAssertEqual(told.railState, .idle)
  }

  /// A turn that failed shows no box, even after a wrap-up.
  func testAFailedTurnShowsNoBox() {
    let session = AgentSession(worktreeID: UUID())
    for record in conversation.dropLast() { session.apply(event(record)) }
    session.apply(
      ClaudeEvent(type: "result", subtype: "success", payload: ["is_error": true, "result": "x"]))
    XCTAssertNil(session.turnWrapUp)
  }

  /// Archive is the rail's own act: it puts the box away and archives; it sends nothing. The
  /// others send the request.
  func testTheButtons() {
    let session = AgentSession(worktreeID: UUID())
    for record in conversation { session.apply(event(record)) }
    session.apply(success)
    var archived = false
    session.takeNextStep(.app("archive")) { archived = true }
    XCTAssertTrue(archived)
    XCTAssertNil(session.nextStep)
    XCTAssertEqual(session.railState, .idle)
    XCTAssertEqual(session.wrapUpStatus, "The fix is in.", "the status stays")
    XCTAssertEqual(AgentSession.request(forAction: "commit"), "Commit the changes.")
    XCTAssertEqual(
      AgentSession.request(forAction: "create_pr"), "Open a pull request for this work.")
    XCTAssertEqual(AgentSession.request(forAction: "verify"), "Verify the change works.")
    XCTAssertNil(AgentSession.request(forAction: "archive"))
    XCTAssertEqual(NextStepCard.title(of: .app("create_pr")), "Create PR")
    XCTAssertEqual(NextStepCard.title(of: .reply("Not yet")), "Not yet")
  }

  /// The card draws the question and every button, and a click reaches the session's answer.
  func testTheCardOffersTheButtonsInOrder() throws {
    let wrapUp = try XCTUnwrap(TurnWrapUp.box(blockedWrapUp, id: "w1", available: nil))
    var pressed: [TurnWrapUp.Action] = []
    let card = NextStepCard(wrapUp: wrapUp) { pressed.append($0) }
    card.press(0)
    card.press(1)
    XCTAssertEqual(pressed, [.app("verify"), .reply("Not yet")])
  }

  /// The plan: a wrap-up's turn checks off the whole list, the step never started too — live
  /// and when the transcript is read back.
  func testTheTurnItClosesChecksOffEveryStep() {
    let session = AgentSession(worktreeID: UUID())
    playLive(into: session)
    XCTAssertEqual(session.turnPlan?.steps.map(\.status), [.completed, .completed, .completed])
    XCTAssertFalse(session.hasOpenTasks, "the card leaves")
    let events = conversation.flatMap(TurnPlan.events(inRecord:))
    XCTAssertEqual(TurnPlan.replay(events), session.turnPlan)
  }

  /// A followed transcript read in two pieces — the wrap-up in one, the turn's end in the next —
  /// checks off what one read of the whole does.
  func testATailReadCarriesTheWrapUpIntoTheTurnsEnd() {
    let events = conversation.flatMap(TurnPlan.events(inRecord:))
    let cut = events.lastIndex { if case .turnEnded = $0 { true } else { false } }!
    let first = Array(events[..<cut])
    let rest = Array(events[cut...])
    let split = TurnPlan.replay(
      rest, from: TurnPlan.replay(first), wrapUps: TurnWrapUp.replay(first))
    XCTAssertEqual(split, TurnPlan.replay(events))
    XCTAssertEqual(split?.isFinished, true)
  }

  /// A turn whose only wrap-up was refused was not closed by it: only the step in progress is
  /// checked off, live and on replay.
  func testARefusedWrapUpChecksOffOnlyTheStepInProgress() {
    let records = conversation.filter { !["a3", "r3"].contains($0["uuid"] as? String) }
    let session = AgentSession(worktreeID: UUID())
    for record in records {
      session.apply(event(record))
      if record["uuid"] as? String == "a2" {
        _ = ask(session, call(["recap": "x", "actions": [["action": "merge"]]], id: "w0"))
      }
    }
    session.apply(success)
    XCTAssertEqual(session.turnPlan?.steps.map(\.status), [.completed, .completed, .pending])
    XCTAssertEqual(TurnPlan.replay(records.flatMap(TurnPlan.events(inRecord:))), session.turnPlan)
  }

  /// A subagent's call is refused and changes nothing, whichever of call and block came first.
  func testASubagentsCallIsRefusedAndChangesNothing() {
    var record = assistant(
      "s1", parent: nil, tool: ("s1", TurnPlanMCP.wrapUpQualifiedName, blockedWrapUp),
      stop: "tool_use")
    record["parent_tool_use_id"] = "toolu_agent"

    let blockFirst = AgentSession(worktreeID: UUID())
    blockFirst.apply(event(record))
    let late = ask(blockFirst, call(blockedWrapUp, id: "s1"))
    XCTAssertEqual(late.value?.text, AgentSession.subagentPlanRefusal)

    let callFirst = AgentSession(worktreeID: UUID())
    let early = ask(callFirst, call(blockedWrapUp, id: "s1"))
    XCTAssertNil(early.value, "held for its block")
    callFirst.apply(event(record))
    XCTAssertEqual(early.value?.text, AgentSession.subagentPlanRefusal)
    XCTAssertEqual(early.value?.isError, true)

    for session in [blockFirst, callFirst] {
      session.apply(event(assistant("e", parent: nil, text: "done", stop: "end_turn")))
      session.apply(success)
      XCTAssertNil(session.turnWrapUp)
    }
  }

  /// A call ahead of its block is answered once the block arrives.
  func testACallAheadOfItsBlockIsAnsweredWhenItArrives() {
    let session = AgentSession(worktreeID: UUID())
    let early = ask(session, call(blockedWrapUp, id: "w1"))
    XCTAssertNil(early.value)
    session.apply(
      event(
        assistant(
          "a3", parent: nil, tool: ("w1", TurnPlanMCP.wrapUpQualifiedName, blockedWrapUp),
          stop: "tool_use")))
    XCTAssertEqual(early.value?.text.hasPrefix("Shown in the next-step box."), true)
  }

  /// A call refused for an action that does not hold leaves no box, live or replayed.
  func testARefusedCallLeavesNoBox() {
    let session = AgentSession(worktreeID: UUID())
    session.nextStepAvailability = { answer in answer(["verify", "archive"]) }
    let input: [String: Any] = [
      "recap": "Done.", "ask": "Commit?", "actions": [["action": "commit"]],
    ]
    session.apply(
      event(
        assistant(
          "a1", parent: nil, tool: ("w2", TurnPlanMCP.wrapUpQualifiedName, input),
          stop: "tool_use")))
    let refused = ask(session, call(input, id: "w2"))
    XCTAssertEqual(refused.value?.isError, true)
    session.apply(event(assistant("a2", parent: "a1", text: "ok", stop: "end_turn")))
    session.apply(success)
    XCTAssertNil(session.turnWrapUp)
  }

  // MARK: The rail

  /// The status shares the branch's line when there is room, and takes one of its own when not —
  /// in the same layout the row's height is worked out from.
  func testTheStatusClosesTheLineUnderTheTitle() {
    let branch = BranchMark.Content(name: "main", path: "/tmp/x")
    let bare = TagFlowView.height(of: [], branch: branch, width: 300)
    XCTAssertEqual(
      TagFlowView.height(of: [], branch: branch, status: "The fix is in.", width: 300), bare)
    let narrow = BranchMark.size(of: branch).width + TagFlowView.statusMinimum - 10
    XCTAssertGreaterThan(
      TagFlowView.height(of: [], branch: branch, status: "The fix is in.", width: narrow), bare)
    // Never more than one line of it, however long.
    let long = String(repeating: "Long status ", count: 40)
    XCTAssertEqual(
      TagFlowView.height(of: [], branch: branch, status: long, width: 300), bare)
  }

  func testTheDesktopAppsStateNamesTheBlockedSessionAsWaiting() {
    let session = AgentSession(worktreeID: UUID())
    for record in conversation { session.apply(event(record)) }
    session.apply(success)
    XCTAssertEqual(WorkspaceWindowController.state(of: session), "needs_input")
  }

  // MARK: A blocked question and the session family

  private func blockedSession(worktreeID: UUID = UUID()) -> AgentSession {
    let session = AgentSession(worktreeID: worktreeID)
    for record in conversation { session.apply(event(record)) }
    session.apply(success)
    XCTAssertEqual(session.railState, .needsAttention)
    return session
  }

  private func workspace() -> (Workspace, Worktree) {
    let repository = Repository(id: "/repo/main")
    let main = Worktree(
      url: URL(fileURLWithPath: "/repo/main"), branch: "main", repository: repository)
    repository.worktrees = [main]
    let workspace = Workspace()
    let notes = FileManager.default.temporaryDirectory
      .appendingPathComponent("hukan-wrapup-notes-\(UUID().uuidString)")
    addTeardownBlock { try? FileManager.default.removeItem(at: notes) }
    workspace.notes = SessionNotesStore(directory: notes)
    workspace.transcriptExists = { _ in true }
    workspace.repositories = [repository]
    return (workspace, main)
  }

  /// A side session's report does not continue a session whose turn ended blocked on the
  /// person: the continuation's turn would put the question away unanswered. It waits for them.
  func testABlockedSessionIsNotContinuedWithReports() {
    let parent = blockedSession()
    XCTAssertEqual(parent.state, .idle)
    XCTAssertFalse(SideSessionReports.mayContinue(parent))
    parent.notePrompted()  // the person answered
    XCTAssertTrue(SideSessionReports.mayContinue(parent))
  }

  /// Archiving a session takes along the side sessions with nothing left to do — not one whose
  /// turn ended blocked on a question only the person can answer.
  func testArchivingTheStarterLeavesASideSessionBlockedOnTheUser() {
    let (workspace, main) = workspace()
    let parent = AgentSession(worktreeID: main.id)
    let child = blockedSession(worktreeID: main.id)
    child.origin = SessionOrigin(parentID: parent.id, name: "probe")
    workspace.sessions = [parent, child]
    XCTAssertTrue(workspace.setArchived(true, for: [parent]))
    XCTAssertFalse(workspace.archivedSessionIDs.contains(child.id))
    XCTAssertNotNil(child.nextStep, "its question still stands")
    XCTAssertEqual(child.railState, .needsAttention)
  }

  /// An archived session opened from its history keeps its box put away, however the wrap-up
  /// reaches it — here the whole transcript, with no tail read before it.
  func testAnArchivedSessionsHistoryBringsNoBoxBack() throws {
    let root = try transcriptRoot()
    let id = UUID()
    try write(conversation, id: id, in: root)
    let (workspace, main) = workspace()
    let session = AgentSession(id: id, worktreeID: main.id, isDetached: true)
    workspace.sessions = [session]
    workspace.archivedSessionIDs.insert(id)
    session.loadHistoryIfNeeded(at: root)
    spin(until: { session.turnWrapUp != nil })
    XCTAssertNotNil(session.turnWrapUp)
    XCTAssertNil(session.nextStep)
    XCTAssertEqual(session.railState, .idle)
    XCTAssertEqual(session.wrapUpStatus, "The fix is in.", "the status stays")
  }
}
