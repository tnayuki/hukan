import AppKit
import XCTest

@testable import Hukan

/// The desktop app's `ccd_session_mgmt` server: the rail's rows read out, the rail's acts called
/// on them, and which act waits on the person's card in which permission mode.
final class SessionManagementTests: XCTestCase {
  private var root: URL!
  private var other: URL!
  private var controller: WorkspaceWindowController?

  override func setUpWithError() throws {
    Git.initialize()
    let tmp = URL(fileURLWithPath: NSTemporaryDirectory())
      .appendingPathComponent("hukan-mgmt-\(UUID().uuidString)")
    try FileManager.default.createDirectory(
      at: tmp.appendingPathComponent("one"), withIntermediateDirectories: true)
    try FileManager.default.createDirectory(
      at: tmp.appendingPathComponent("two"), withIntermediateDirectories: true)
    root = tmp.resolvingSymlinksInPath().appendingPathComponent("one")
    other = tmp.resolvingSymlinksInPath().appendingPathComponent("two")
  }

  override func tearDownWithError() throws {
    controller?.window?.close()
    controller = nil
    try? FileManager.default.removeItem(at: root.deletingLastPathComponent())
  }

  // MARK: The server

  func testTheServerIsOfferedUnderTheDesktopAppsNameAndNothingIsAlwaysLoaded() {
    XCTAssertEqual(SessionManagementMCP.serverName, "ccd_session_mgmt")
    let names = SessionManagementMCP.toolList.compactMap { $0["name"] as? String }
    XCTAssertEqual(
      names,
      [
        "list_sessions", "get_session", "archive_session", "unarchive_session", "delete_session",
        "stop_session", "set_session_title", "set_session_model", "set_session_permission_mode",
        "set_session_effort", "set_remote_control", "get_usage", "detach_session",
      ])
    for tool in SessionManagementMCP.toolList {
      let meta = tool["_meta"] as? [String: Any]
      XCTAssertNil(meta?["anthropic/alwaysLoad"], "\(tool["name"] ?? "")")
    }
    for never in [
      "list_events", "search_session_transcripts", "send_message", "clear_session",
      "set_session_fast_mode", "set_session_output_style", "read_cloud_session",
      "export_transcript",
    ] {
      XCTAssertFalse(names.contains(never), never)
    }
    let archive = SessionManagementMCP.tools.first { $0.name == "archive_session" }
    XCTAssertTrue(archive?.description.contains("never removes one") ?? false)
    let delete = SessionManagementMCP.tools.first { $0.name == "delete_session" }
    XCTAssertTrue(delete?.description.contains("whatever this session's permission mode") ?? false)

    let request = ClaudeSession.initializeRequest
    XCTAssertTrue((request["sdkMcpServers"] as? [String])?.contains("ccd_session_mgmt") ?? false)
    let configs = request["sdkMcpServerConfigs"] as? [String: [String: Any]]
    XCTAssertEqual(configs?["ccd_session_mgmt"]?["timeout"] as? Int, 86_400_000)

    // No line of the system prompt names them: they are reached for when the person asks.
    XCTAssertFalse(ClaudeSession.systemPromptAppendix.contains("ccd_session_mgmt"))
  }

  /// `detach_session` moved to the desktop app's server, and stays listed on hukan's own —
  /// deferred now — for the conversations that froze that list into their transcript.
  func testDetachIsOfferedInBothPlacesAndLoadedInNeither() {
    XCTAssertTrue(SessionManagementMCP.tools.contains { $0.name == "detach_session" })
    let hukan = HukanMCP.toolList.first { $0["name"] as? String == HukanMCP.detachSessionTool }
    XCTAssertNotNil(hukan)
    XCTAssertNil((hukan?["_meta"] as? [String: Any])?["anthropic/alwaysLoad"])
  }

  // MARK: A window to ask in

  private struct Fixture {
    let workspace: Workspace
    let controller: WorkspaceWindowController
    let main: Worktree
    let caller: AgentSession
  }

  private func fixture(mode: PermissionMode = .default) -> Fixture {
    let repository = Repository(id: root.path)
    let main = Worktree(url: root, branch: "main", repository: repository)
    repository.worktrees = [main]
    let workspace = Workspace()
    workspace.notes = SessionNotesStore(directory: nil)
    workspace.transcriptExists = { _ in true }
    workspace.repositories = [repository]
    let caller = AgentSession(worktreeID: main.id)
    caller.title = "Caller"
    caller.permissionMode = mode
    workspace.sessions = [caller]
    let controller = WorkspaceWindowController(workspace: workspace)
    self.controller = controller
    return Fixture(workspace: workspace, controller: controller, main: main, caller: caller)
  }

  private func add(
    _ fixture: Fixture, _ title: String, startedBy parent: AgentSession? = nil,
    in worktree: Worktree? = nil
  ) -> AgentSession {
    let session = AgentSession(worktreeID: (worktree ?? fixture.main).id)
    session.title = title
    if let parent {
      session.origin = SessionOrigin(
        parentID: parent.id, name: title.lowercased(), familyID: parent.origin?.familyID)
    }
    fixture.workspace.sessions.append(session)
    return session
  }

  /// A result as it came back, or nil while the call still waits on a card.
  private final class Answer {
    var outcome: HukanMCP.Outcome?
    var ok: Bool {
      if case .text = outcome { return true }
      return false
    }
    var text: String {
      switch outcome {
      case .text(let text)?, .error(let text)?: return text
      default: return ""
      }
    }
  }

  @discardableResult
  private func call(
    _ fixture: Fixture, _ name: String, _ arguments: [String: Any] = [:],
    from caller: AgentSession? = nil
  ) -> Answer {
    let answer = Answer()
    fixture.controller.performSessionTool(
      HukanMCP.Call(name: name, arguments: arguments, server: SessionManagementMCP.serverName),
      from: caller ?? fixture.caller
    ) { answer.outcome = $0 }
    return answer
  }

  private func rows(_ answer: Answer) throws -> [[String: Any]] {
    try XCTUnwrap(
      JSONSerialization.jsonObject(with: Data(answer.text.utf8)) as? [[String: Any]])
  }

  private func object(_ answer: Answer) throws -> [String: Any] {
    try XCTUnwrap(JSONSerialization.jsonObject(with: Data(answer.text.utf8)) as? [String: Any])
  }

  /// A turn in flight, the way the engine reports one: a backgrounded task keeps it working.
  private func makeWorking(_ session: AgentSession) {
    session.apply(ClaudeEvent(type: "system", subtype: "init", payload: [:]))
    session.apply(
      ClaudeEvent(
        type: "system", subtype: "task_started",
        payload: ["task_id": "t1", "task_type": "local_bash", "is_backgrounded": true]))
  }

  private func id(_ session: AgentSession) -> String { ClaudeSessionStore.name(session.id) }

  // MARK: Reading

  @MainActor
  func testListSessionsFiltersArchivedLinkedGroupAndLimit() throws {
    let f = fixture()
    let repository2 = Repository(id: other.path)
    let elsewhere = Worktree(url: other, branch: "feature", repository: repository2)
    repository2.worktrees = [elsewhere]
    f.workspace.repositories.append(repository2)
    let group = f.workspace.createGroup(name: "Customer")
    f.workspace.moveRailRepository(repository2.id, to: group, at: 0)

    let old = add(f, "Old")
    old.lastInstructedAt = Date(timeIntervalSinceNow: -3600)
    let archived = add(f, "Archived")
    f.workspace.archivedSessionIDs.insert(archived.id)
    let child = add(f, "Child", startedBy: f.caller)
    child.lastInstructedAt = Date()
    child.permissionMode = .plan
    let grandchild = add(f, "Grandchild", startedBy: child)
    grandchild.lastInstructedAt = Date(timeIntervalSinceNow: -60)
    let grouped = add(f, "Grouped", in: elsewhere)
    grouped.lastInstructedAt = Date(timeIntervalSinceNow: -120)
    _ = grouped.setTags(["JIRA: X-1"])
    grouped.pullRequests = ["https://github.com/o/r/pull/3", "https://github.com/o/r/pull/9"]
    grouped.state = .needsAttention

    let all = try rows(call(f, "list_sessions"))
    XCTAssertEqual(
      all.map { $0["title"] as? String }, ["Child", "Grandchild", "Grouped", "Old"],
      "most recent first, the caller and the archived left out")
    let first = try XCTUnwrap(all.first)
    XCTAssertEqual(first["sessionId"] as? String, id(child))
    XCTAssertEqual(first["nestedUnder"] as? String, id(f.caller))
    XCTAssertEqual(first["permissionMode"] as? String, "plan", "the caller started it")
    XCTAssertEqual(first["startedBy"] as? String, id(f.caller))
    XCTAssertEqual(first["name"] as? String, "child")
    XCTAssertEqual(first["cwd"] as? String, root.path)
    XCTAssertEqual(first["branch"] as? String, "main")
    XCTAssertEqual(first["state"] as? String, "idle")
    XCTAssertNil(all[1]["permissionMode"], "a grandchild is not the caller's own")
    XCTAssertEqual(all[1]["startedBy"] as? String, id(child), "but it is linked")
    let groupedRow = all[2]
    XCTAssertEqual(groupedRow["state"] as? String, "needs_input")
    XCTAssertEqual(groupedRow["prNumber"] as? Int, 9)
    XCTAssertNil(groupedRow["prState"])
    XCTAssertEqual(groupedRow["tags"] as? [String], ["JIRA: X-1"])
    XCTAssertEqual((groupedRow["group"] as? [String: Any])?["name"] as? String, "Customer")
    XCTAssertNil(groupedRow["startedBy"])
    XCTAssertNil(all[3]["group"])

    let withArchived = try rows(call(f, "list_sessions", ["include_archived": true]))
    XCTAssertTrue(withArchived.contains { $0["title"] as? String == "Archived" })
    XCTAssertEqual(
      withArchived.first { $0["title"] as? String == "Archived" }?["isArchived"] as? Bool, true)

    XCTAssertEqual(
      try rows(call(f, "list_sessions", ["linked": true])).map { $0["title"] as? String },
      ["Child", "Grandchild"])
    // Seen from the child, the family is its starter and its own side session.
    XCTAssertEqual(
      try rows(call(f, "list_sessions", ["linked": true], from: child)).map {
        $0["title"] as? String
      }, ["Grandchild", "Caller"])

    XCTAssertEqual(
      try rows(call(f, "list_sessions", ["group": "Customer"])).map { $0["title"] as? String },
      ["Grouped"])
    XCTAssertEqual(try rows(call(f, "list_sessions", ["group": group])).count, 1)
    XCTAssertFalse(call(f, "list_sessions", ["group": "Nobody"]).ok)

    XCTAssertEqual(
      try rows(call(f, "list_sessions", ["limit": 2])).map { $0["title"] as? String },
      ["Child", "Grandchild"])
    XCTAssertFalse(call(f, "list_sessions", ["limit": 0]).ok)
  }

  @MainActor
  func testGetSessionReadsSelfOrAnIdAndRefusesWhatIsNotHere() throws {
    let f = fixture(mode: .acceptEdits)
    f.caller.effort = "high"
    let child = add(f, "Child", startedBy: f.caller)
    let previous = UUID()
    child.previousConversationIDs = [previous]

    let me = try object(call(f, "get_session", ["session_id": "self"]))
    XCTAssertEqual(me["sessionId"] as? String, id(f.caller))
    XCTAssertEqual(me["permissionMode"] as? String, "acceptEdits")
    XCTAssertEqual(me["effort"] as? String, "high")
    let worktree = try XCTUnwrap(me["worktree"] as? [String: Any])
    XCTAssertEqual(worktree["path"] as? String, root.path)
    XCTAssertEqual(worktree["isMain"] as? Bool, true)

    // An old conversation's id still reaches the row, in either spelling.
    let viaOld = try object(
      call(f, "get_session", ["session_id": previous.uuidString.uppercased()]))
    XCTAssertEqual(viaOld["sessionId"] as? String, id(child))
    XCTAssertEqual(viaOld["parentSessionId"] as? String, id(f.caller))
    XCTAssertEqual(viaOld["detached"] as? Bool, false)
    XCTAssertEqual(
      viaOld["previousConversationIds"] as? [String], [ClaudeSessionStore.name(previous)])

    XCTAssertFalse(call(f, "get_session", ["session_id": UUID().uuidString]).ok)
    XCTAssertFalse(call(f, "get_session").ok)
  }

  /// A cleared conversation resumed in a terminal is adopted as a row of its own, under the very
  /// id the row it was cleared from still answers to: the id names the row holding it.
  @MainActor
  func testAnIDNamesTheRowHoldingItBeforeTheRowItWasClearedFrom() throws {
    let f = fixture()
    let cleared = UUID()
    let row = add(f, "Row")
    row.previousConversationIDs = [cleared]
    let adopted = AgentSession(id: cleared, worktreeID: f.main.id, isDetached: true)
    adopted.title = "Adopted"
    f.workspace.sessions.append(adopted)

    let got = try object(call(f, "get_session", ["session_id": ClaudeSessionStore.name(cleared)]))
    XCTAssertEqual(got["sessionId"] as? String, id(adopted))
    XCTAssertTrue(
      f.workspace.sessions.first(answering: cleared) === adopted, "the scripting lookup")
    XCTAssertTrue(ExternalMCP.located(cleared, in: [f.workspace])?.1 === adopted)
    // Across windows too: the row holding it in another window wins over the alias in this one.
    let other = Workspace()
    other.sessions = [AgentSession(id: cleared, worktreeID: UUID(), isDetached: true)]
    f.workspace.sessions.removeAll { $0 === adopted }
    XCTAssertTrue(ExternalMCP.located(cleared, in: [f.workspace, other])?.0 === other)
    XCTAssertTrue(ExternalMCP.located(cleared, in: [f.workspace])?.1 === row, "else the alias")
  }

  @MainActor
  func testGetUsageWithNoEngineUpSaysSo() throws {
    let f = fixture()
    let usage = try object(call(f, "get_usage"))
    XCTAssertTrue(usage["plan"] is NSNull)
    XCTAssertTrue(usage["context"] is NSNull)
  }

  // MARK: Archive and unarchive

  @MainActor
  func testArchiveAsksUnlessAutoAndRefusesWhatIsBusy() throws {
    let f = fixture(mode: .default)
    let idle = add(f, "Idle")
    let answer = call(f, "archive_session", ["session_id": id(idle), "reason": "done"])
    XCTAssertNil(answer.outcome, "the call waits on the card")
    let consent = try XCTUnwrap(f.caller.pendingGrant?.consent)
    XCTAssertEqual(consent.act, "archive \u{201C}Idle\u{201D}")
    XCTAssertTrue(consent.detail.contains("worktree stay"))
    XCTAssertTrue(consent.detail.contains("Why: done"))
    XCTAssertEqual(
      ExternalMCP.waitingOn(f.caller), "consent to let the agent archive \u{201C}Idle\u{201D}")
    f.caller.resolveGrant(nil)
    XCTAssertTrue(answer.text.hasPrefix("The user declined"))
    XCTAssertFalse(f.workspace.archivedSessionIDs.contains(idle.id))

    let again = call(f, "archive_session", ["session_id": id(idle)])
    f.caller.resolveGrant(.drive)
    XCTAssertTrue(again.ok, again.text)
    XCTAssertTrue(f.workspace.archivedSessionIDs.contains(idle.id))
    XCTAssertTrue(call(f, "archive_session", ["session_id": id(idle)]).text.contains("already"))

    // In auto, no card.
    f.caller.permissionMode = .auto
    let quiet = add(f, "Quiet")
    XCTAssertTrue(call(f, "archive_session", ["session_id": id(quiet)]).ok)
    XCTAssertNil(f.caller.pendingGrant)
    XCTAssertTrue(f.workspace.archivedSessionIDs.contains(quiet.id))

    // Working, waiting on the person, or another process's: refused before any card.
    let working = add(f, "Working")
    makeWorking(working)
    XCTAssertFalse(call(f, "archive_session", ["session_id": id(working)]).ok)
    let waiting = add(f, "Waiting")
    waiting.state = .needsAttention
    XCTAssertTrue(
      call(f, "archive_session", ["session_id": id(waiting)]).text.contains("theirs to give"))
    let held = add(f, "Held")
    held.markHeldElsewhere(by: getpid())
    XCTAssertTrue(
      call(f, "archive_session", ["session_id": id(held)]).text.contains("another process"))
    XCTAssertFalse(f.workspace.archivedSessionIDs.contains(working.id))
    XCTAssertFalse(f.workspace.archivedSessionIDs.contains(held.id))
  }

  @MainActor
  func testArchivingSelfAnswersFirstThenArchives() {
    let f = fixture(mode: .bypassPermissions)
    makeWorking(f.caller)
    let answer = call(f, "archive_session", ["session_id": "self"])
    XCTAssertTrue(answer.text.contains("This conversation ends here"))
    XCTAssertFalse(f.workspace.archivedSessionIDs.contains(f.caller.id), "not before the answer")
    // The archive is queued behind the answer; wait for it rather than for a fixed time, which a
    // full parallel run can outlast.
    let deadline = Date(timeIntervalSinceNow: 10)
    while !f.workspace.archivedSessionIDs.contains(f.caller.id), Date() < deadline {
      RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01))
    }
    XCTAssertTrue(f.workspace.archivedSessionIDs.contains(f.caller.id))
  }

  @MainActor
  func testUnarchiveAsksOnlyForASessionTheCallerDidNotStart() {
    let f = fixture(mode: .default)
    let child = add(f, "Child", startedBy: f.caller)
    let stranger = add(f, "Stranger")
    f.workspace.archivedSessionIDs = [child.id, stranger.id]

    XCTAssertTrue(call(f, "unarchive_session", ["session_id": id(child)]).ok)
    XCTAssertNil(f.caller.pendingGrant)
    XCTAssertFalse(f.workspace.archivedSessionIDs.contains(child.id))

    let asked = call(f, "unarchive_session", ["session_id": id(stranger)])
    XCTAssertNotNil(f.caller.pendingGrant?.consent)
    f.caller.resolveGrant(.drive)
    XCTAssertTrue(asked.ok)
    XCTAssertFalse(f.workspace.archivedSessionIDs.contains(stranger.id))

    f.workspace.archivedSessionIDs = [stranger.id]
    f.caller.permissionMode = .auto
    XCTAssertTrue(call(f, "unarchive_session", ["session_id": id(stranger)]).ok)
    XCTAssertNil(f.caller.pendingGrant)
    XCTAssertTrue(call(f, "unarchive_session", ["session_id": id(stranger)]).text.contains("not"))
  }

  /// Archiving takes the settled side sessions with it, but not one another process holds.
  @MainActor
  func testArchivingLeavesASideSessionAnotherProcessHolds() {
    let f = fixture(mode: .auto)
    let parent = add(f, "Parent")
    let settled = add(f, "Settled", startedBy: parent)
    let held = add(f, "Held", startedBy: parent)
    held.markHeldElsewhere(by: getpid())
    XCTAssertTrue(call(f, "archive_session", ["session_id": id(parent)]).ok)
    XCTAssertTrue(f.workspace.archivedSessionIDs.contains(parent.id))
    XCTAssertTrue(f.workspace.archivedSessionIDs.contains(settled.id))
    XCTAssertFalse(f.workspace.archivedSessionIDs.contains(held.id))
  }

  /// Unarchiving and detaching are acts too, and another process's session is never acted on —
  /// checked again when the card is answered.
  @MainActor
  func testUnarchiveAndDetachLeaveASessionAnotherProcessHolds() {
    let f = fixture(mode: .auto)
    let held = add(f, "Held", startedBy: f.caller)
    f.workspace.archivedSessionIDs = [held.id]
    held.markHeldElsewhere(by: getpid())
    XCTAssertTrue(
      call(f, "unarchive_session", ["session_id": id(held)]).text.contains("another process"))
    XCTAssertTrue(f.workspace.archivedSessionIDs.contains(held.id))
    let detach = call(f, "detach_session", ["session_id": id(held)])
    XCTAssertFalse(detach.ok)
    XCTAssertTrue(detach.text.contains("another process"), detach.text)
    XCTAssertEqual(held.origin?.detached, false)

    f.caller.permissionMode = .default
    let stranger = add(f, "Stranger")
    f.workspace.archivedSessionIDs.insert(stranger.id)
    let asked = call(f, "unarchive_session", ["session_id": id(stranger)])
    XCTAssertNotNil(f.caller.pendingGrant?.consent)
    stranger.markHeldElsewhere(by: getpid())
    f.caller.resolveGrant(.drive)
    XCTAssertFalse(asked.ok)
    XCTAssertTrue(f.workspace.archivedSessionIDs.contains(stranger.id))
  }

  // MARK: Delete

  @MainActor
  func testDeleteAsksOnceEvenInBypassAndSkipsWhatItMayNotTake() throws {
    let f = fixture(mode: .bypassPermissions)
    let one = add(f, "One")
    let two = add(f, "Two")
    // A reset left two conversations behind it, which go with it.
    two.previousConversationIDs = [UUID(), UUID()]
    let working = add(f, "Working")
    makeWorking(working)
    let held = add(f, "Held")
    held.markHeldElsewhere(by: getpid())
    let unknown = UUID().uuidString

    let answer = call(
      f, "delete_session",
      ["session_ids": [id(one), id(two), id(working), id(held), "self", unknown]])
    XCTAssertNil(answer.outcome, "bypass still asks")
    let grant = try XCTUnwrap(f.caller.pendingGrant)
    XCTAssertEqual(grant.consent?.act, "delete 2 sessions")
    XCTAssertEqual(grant.consent?.destructive, true)
    XCTAssertTrue(grant.consent?.detail.contains("cannot be undone") ?? false)
    XCTAssertTrue(grant.consent?.detail.contains("Worktrees and branches stay") ?? false)
    XCTAssertTrue(
      grant.consent?.detail.hasPrefix(
        "Their conversations and 2 earlier conversations will be deleted") ?? false,
      grant.consent?.detail ?? "")
    f.caller.resolveGrant(.drive)
    XCTAssertTrue(answer.ok, answer.text)
    XCTAssertTrue(answer.text.contains(id(one)))
    XCTAssertTrue(answer.text.contains("Skipped"))
    XCTAssertTrue(answer.text.contains(unknown))
    XCTAssertTrue(answer.text.contains("cannot delete itself"))
    XCTAssertFalse(f.workspace.sessions.contains { $0 === one || $0 === two })
    XCTAssertTrue(f.workspace.sessions.contains { $0 === working })
    XCTAssertTrue(f.workspace.sessions.contains { $0 === held })
    XCTAssertTrue(f.workspace.sessions.contains { $0 === f.caller })
    XCTAssertTrue(FileManager.default.fileExists(atPath: root.path), "the worktree stays")

    // Declined: nothing goes.
    let three = add(f, "Three")
    let declined = call(f, "delete_session", ["session_ids": [id(three)]])
    XCTAssertEqual(f.caller.pendingGrant?.consent?.act, "delete \u{201C}Three\u{201D}")
    f.caller.resolveGrant(nil)
    XCTAssertTrue(declined.text.hasPrefix("The user declined"))
    XCTAssertTrue(f.workspace.sessions.contains { $0 === three })

    // Nothing left to ask about: refused without a card.
    XCTAssertFalse(call(f, "delete_session", ["session_ids": [id(working)]]).ok)
    XCTAssertNil(f.caller.pendingGrant)
    XCTAssertFalse(
      call(f, "delete_session", ["session_ids": Array(repeating: id(three), count: 26)]).ok)
    XCTAssertFalse(call(f, "delete_session", ["session_ids": [String]()]).ok)
  }

  /// The card names conversations; one a reset replaces while it stands is not the one agreed to.
  @MainActor
  func testADeleteLeavesASessionThatMovedOnToANewConversationWhileTheCardStood() throws {
    let f = fixture(mode: .bypassPermissions)
    let target = add(f, "Target")
    let agreedID = target.id
    let answer = call(f, "delete_session", ["session_ids": [id(target)]])
    XCTAssertNotNil(f.caller.pendingGrant)

    // `/clear` typed into it while the card is open: the same row, a new conversation.
    let newID = UUID()
    target.apply(
      ClaudeEvent(
        type: "conversation_reset", subtype: nil,
        payload: [
          "type": "conversation_reset", "new_conversation_id": UUID().uuidString.lowercased(),
          "session_id": ClaudeSessionStore.name(agreedID),
        ]))
    target.apply(
      ClaudeEvent(
        type: "system", subtype: "init",
        payload: ["session_id": ClaudeSessionStore.name(newID), "model": "claude-test"]))
    target.apply(
      ClaudeEvent(
        type: "result", subtype: "success",
        payload: ["session_id": ClaudeSessionStore.name(newID), "is_error": false, "result": ""]))
    XCTAssertEqual(target.id, newID)
    XCTAssertFalse(target.isWorking)

    f.caller.resolveGrant(.drive)
    XCTAssertFalse(answer.ok, answer.text)
    XCTAssertTrue(answer.text.contains("moved on to a new conversation"), answer.text)
    XCTAssertTrue(f.workspace.sessions.contains { $0 === target })
  }

  /// "Deleted" is said of a conversation whose transcript is gone, not of a row taken off.
  @MainActor
  func testADeleteWhoseTranscriptCannotBeRemovedDoesNotSayDeleted() throws {
    let f = fixture(mode: .bypassPermissions)
    let target = add(f, "Target")
    let directory = ClaudeSessionStore.directory(for: root)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer {
      try? FileManager.default.setAttributes(
        [.posixPermissions: 0o755], ofItemAtPath: directory.path)
      try? FileManager.default.removeItem(at: directory)
    }
    let transcript = ClaudeSessionStore.transcriptURL(id: target.id, worktree: root)
    try Data("{}\n".utf8).write(to: transcript)
    try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: directory.path)

    let answer = call(f, "delete_session", ["session_ids": [id(target)]])
    f.caller.resolveGrant(.drive)
    XCTAssertFalse(answer.ok, answer.text)
    XCTAssertFalse(answer.text.contains("Deleted:"), answer.text)
    XCTAssertTrue(answer.text.contains("could not be removed"), answer.text)
    XCTAssertTrue(FileManager.default.fileExists(atPath: transcript.path))
  }

  // MARK: Stop

  @MainActor
  func testStopInterruptsAndAsksOnlyForAnotherSessionsTurn() {
    let f = fixture(mode: .default)
    XCTAssertFalse(call(f, "stop_session", ["session_id": "self"]).ok)

    let idle = add(f, "Idle")
    let left = call(f, "stop_session", ["session_id": id(idle)])
    XCTAssertTrue(left.ok)
    XCTAssertTrue(left.text.contains("idle, so it was left alone"))
    f.workspace.archivedSessionIDs.insert(idle.id)
    XCTAssertTrue(call(f, "stop_session", ["session_id": id(idle)]).text.contains("archived"))

    let child = add(f, "Child", startedBy: f.caller)
    makeWorking(child)
    XCTAssertTrue(call(f, "stop_session", ["session_id": id(child)]).text.hasPrefix("Stopped"))
    XCTAssertNil(f.caller.pendingGrant, "the caller started it")

    let stranger = add(f, "Stranger")
    makeWorking(stranger)
    let asked = call(f, "stop_session", ["session_id": id(stranger)])
    XCTAssertEqual(f.caller.pendingGrant?.consent?.act, "stop \u{201C}Stranger\u{201D}")
    f.caller.resolveGrant(.drive)
    XCTAssertTrue(asked.text.hasPrefix("Stopped"))

    f.caller.permissionMode = .auto
    let another = add(f, "Another")
    makeWorking(another)
    XCTAssertTrue(call(f, "stop_session", ["session_id": id(another)]).text.hasPrefix("Stopped"))
    XCTAssertNil(f.caller.pendingGrant)

    // A decision put to the person is not cut from here.
    let waiting = add(f, "Waiting")
    waiting.state = .needsAttention
    XCTAssertFalse(call(f, "stop_session", ["session_id": id(waiting)]).ok)
  }

  /// A card can stand while the session it names leaves the window — its repository closed, or
  /// gone to another window. The yes is not acted on there: nothing is stopped, renamed or switched.
  @MainActor
  func testAnActIsDroppedWhenItsSessionLeftTheWindowUnderTheCard() {
    let f = fixture(mode: .default)
    let stranger = add(f, "Stranger")
    makeWorking(stranger)
    let stop = call(f, "stop_session", ["session_id": id(stranger)])
    XCTAssertNotNil(f.caller.pendingGrant?.consent)
    f.workspace.sessions.removeAll { $0 === stranger }
    f.caller.resolveGrant(.drive)
    XCTAssertFalse(stop.ok)
    XCTAssertTrue(stop.text.contains("no longer in this window"), stop.text)
    XCTAssertTrue(stranger.isWorking, "its turn goes on wherever it went")

    let other = add(f, "Other")
    other.model = "haiku"
    let model = call(f, "set_session_model", ["session_id": id(other), "model": "opus"])
    XCTAssertNotNil(f.caller.pendingGrant?.consent)
    f.workspace.sessions.removeAll { $0 === other }
    f.caller.resolveGrant(.drive)
    XCTAssertTrue(model.text.contains("no longer in this window"), model.text)
    XCTAssertEqual(other.model, "haiku")
  }

  // MARK: Settings

  @MainActor
  func testRenamingNeedsAnEngineAndAWholeTitle() {
    let f = fixture()
    let other = add(f, "Other")
    XCTAssertTrue(
      call(f, "set_session_title", ["session_id": id(other), "title": "New"]).text.contains(
        "no engine running"))
    XCTAssertFalse(call(f, "set_session_title", ["session_id": id(other), "title": "  "]).ok)
    XCTAssertFalse(
      call(
        f, "set_session_title",
        ["session_id": id(other), "title": String(repeating: "x", count: 201)]
      )
      .ok)
    XCTAssertNil(f.caller.pendingGrant)
  }

  @MainActor
  func testAModelChangeIsFreeOnlyForTheCallersOwnSessionGoingNoHigher() {
    let f = fixture(mode: .bypassPermissions)
    XCTAssertFalse(call(f, "set_session_model", ["session_id": "self", "model": "haiku"]).ok)

    let child = add(f, "Child", startedBy: f.caller)
    child.model = "opus"
    XCTAssertTrue(call(f, "set_session_model", ["session_id": id(child), "model": "sonnet"]).ok)
    XCTAssertNil(f.caller.pendingGrant)
    XCTAssertEqual(child.model, "sonnet")

    // Up a family: asked, bypass or not.
    let up = call(f, "set_session_model", ["session_id": id(child), "model": "opus"])
    XCTAssertNotNil(f.caller.pendingGrant?.consent)
    f.caller.resolveGrant(nil)
    XCTAssertTrue(up.text.hasPrefix("The user declined"))
    XCTAssertEqual(child.model, "sonnet")

    // Someone else's session: asked even going down.
    let stranger = add(f, "Stranger")
    stranger.model = "opus"
    let down = call(f, "set_session_model", ["session_id": id(stranger), "model": "haiku"])
    XCTAssertNotNil(f.caller.pendingGrant?.consent)
    f.caller.resolveGrant(.drive)
    XCTAssertTrue(down.ok)
    XCTAssertEqual(stranger.model, "haiku")
  }

  /// A stopped session resumes on the model its engine remembered, which `--model` does not
  /// override on a resume; so a model set while it is down is held for its next start to send, the
  /// way a pick on a running engine is sent — the result's "next starts" being true.
  @MainActor
  func testAModelSetOnAStoppedSessionIsHeldForItsNextStart() {
    let f = fixture(mode: .bypassPermissions)
    let child = add(f, "Child", startedBy: f.caller)
    child.model = "opus"
    child.isDetached = true
    let answer = call(f, "set_session_model", ["session_id": id(child), "model": "sonnet"])
    XCTAssertTrue(answer.text.contains("when its engine next starts"), answer.text)
    XCTAssertEqual(child.modelPickedWhileDown, "sonnet")
  }

  @MainActor
  func testAWiderModeIsAlwaysAskedAndANarrowerOneIsFreeOnSelfAndOwnSessions() {
    let f = fixture(mode: .bypassPermissions)
    let child = add(f, "Child", startedBy: f.caller)
    child.permissionMode = .default

    // Wider, even from bypass, even for its own side session.
    let wider = call(
      f, "set_session_permission_mode", ["session_id": id(child), "mode": "acceptEdits"])
    XCTAssertTrue(f.caller.pendingGrant?.consent?.detail.contains("ask you less") ?? false)
    f.caller.resolveGrant(.drive)
    XCTAssertTrue(wider.ok)
    XCTAssertEqual(child.permissionMode, .acceptEdits)

    XCTAssertTrue(
      call(f, "set_session_permission_mode", ["session_id": id(child), "mode": "plan"]).ok)
    XCTAssertNil(f.caller.pendingGrant)
    XCTAssertEqual(child.permissionMode, .plan)

    XCTAssertTrue(
      call(f, "set_session_permission_mode", ["session_id": "self", "mode": "default"]).ok)
    XCTAssertNil(f.caller.pendingGrant)
    XCTAssertEqual(f.caller.permissionMode, .default)

    let selfWider = call(
      f, "set_session_permission_mode", ["session_id": "self", "mode": "bypassPermissions"])
    XCTAssertNotNil(f.caller.pendingGrant?.consent)
    f.caller.resolveGrant(nil)
    XCTAssertTrue(selfWider.text.hasPrefix("The user declined"))
    XCTAssertEqual(f.caller.permissionMode, .default)

    // Someone else's session: asked even going narrower.
    let stranger = add(f, "Stranger")
    stranger.permissionMode = .auto
    _ = call(f, "set_session_permission_mode", ["session_id": id(stranger), "mode": "plan"])
    XCTAssertNotNil(f.caller.pendingGrant?.consent)
    f.caller.resolveGrant(nil)
    XCTAssertEqual(stranger.permissionMode, .auto)

    XCTAssertFalse(
      call(f, "set_session_permission_mode", ["session_id": id(child), "mode": "yolo"]).ok)
    let waiting = add(f, "Waiting")
    waiting.state = .needsAttention
    XCTAssertFalse(
      call(f, "set_session_permission_mode", ["session_id": id(waiting), "mode": "plan"]).ok)
  }

  @MainActor
  func testEffortIsFreeForTheCallersOwnSessionAtOrBelowItsOwn() {
    let f = fixture(mode: .auto)
    f.caller.effort = "high"
    XCTAssertFalse(call(f, "set_session_effort", ["session_id": "self", "effort": "low"]).ok)

    let child = add(f, "Child", startedBy: f.caller)
    let lower = call(f, "set_session_effort", ["session_id": id(child), "effort": "medium"])
    XCTAssertNil(f.caller.pendingGrant)
    XCTAssertTrue(lower.text.contains("when its engine next starts"), lower.text)
    XCTAssertEqual(child.effort, "medium")

    let higher = call(f, "set_session_effort", ["session_id": id(child), "effort": "max"])
    XCTAssertNotNil(f.caller.pendingGrant?.consent)
    f.caller.resolveGrant(.drive)
    XCTAssertTrue(higher.ok)
    XCTAssertEqual(child.effort, "max")

    // A caller on the model's default has no level to compare with.
    f.caller.effort = "default"
    _ = call(f, "set_session_effort", ["session_id": id(child), "effort": "low"])
    XCTAssertNotNil(f.caller.pendingGrant?.consent)
    f.caller.resolveGrant(nil)
    XCTAssertEqual(child.effort, "max")
    XCTAssertFalse(call(f, "set_session_effort", ["session_id": id(child), "effort": "huge"]).ok)
  }

  /// What stood when the card went up may not when it is answered: a session that started waiting
  /// on the person, or that another process took, is not moved to another mode under it.
  @MainActor
  func testAModeChangeIsCheckedAgainWhenTheCardIsAnswered() {
    let f = fixture(mode: .default)
    let waiting = add(f, "Waiting")
    waiting.permissionMode = .default
    let asked = call(
      f, "set_session_permission_mode", ["session_id": id(waiting), "mode": "acceptEdits"])
    XCTAssertNotNil(f.caller.pendingGrant?.consent)
    waiting.state = .needsAttention
    f.caller.resolveGrant(.drive)
    XCTAssertFalse(asked.ok)
    XCTAssertTrue(asked.text.contains("theirs to give"), asked.text)
    XCTAssertEqual(waiting.permissionMode, .default)

    let held = add(f, "Held")
    held.permissionMode = .default
    let again = call(f, "set_session_permission_mode", ["session_id": id(held), "mode": "plan"])
    held.markHeldElsewhere(by: getpid())
    f.caller.resolveGrant(.drive)
    XCTAssertTrue(again.text.contains("another process"), again.text)
    XCTAssertEqual(held.permissionMode, .default)

    let gone = add(f, "Gone")
    gone.permissionMode = .default
    let third = call(f, "set_session_permission_mode", ["session_id": id(gone), "mode": "plan"])
    f.workspace.sessions.removeAll { $0 === gone }
    f.caller.resolveGrant(.drive)
    XCTAssertTrue(third.text.contains("no longer in this window"), third.text)
    XCTAssertEqual(gone.permissionMode, .default)
  }

  /// Effort is launch-only, so a change restarts the engine — which would drop a card the session
  /// is waiting on. A model goes over the live engine at its next turn, so it stays allowed.
  @MainActor
  func testAnEffortIsNotChangedUnderACardButAModelIs() {
    let f = fixture(mode: .auto)
    f.caller.effort = "high"
    let child = add(f, "Child", startedBy: f.caller)
    child.state = .needsAttention
    let refused = call(f, "set_session_effort", ["session_id": id(child), "effort": "low"])
    XCTAssertTrue(refused.text.contains("theirs to give"), refused.text)
    XCTAssertNil(f.caller.pendingGrant)
    XCTAssertNotEqual(child.effort, "low")

    child.model = "opus"
    XCTAssertTrue(call(f, "set_session_model", ["session_id": id(child), "model": "sonnet"]).ok)
    XCTAssertEqual(child.model, "sonnet")

    // And when it starts waiting while the caller's card stands.
    let other = add(f, "Other", startedBy: f.caller)
    let asked = call(f, "set_session_effort", ["session_id": id(other), "effort": "max"])
    XCTAssertNotNil(f.caller.pendingGrant?.consent)
    other.state = .needsAttention
    f.caller.resolveGrant(.drive)
    XCTAssertFalse(asked.ok)
    XCTAssertNotEqual(other.effort, "max")
  }

  @MainActor
  func testRemoteControlNeedsTheSessionsEngine() {
    let f = fixture(mode: .bypassPermissions)
    let answer = call(f, "set_remote_control", ["session_id": "self", "enabled": true])
    XCTAssertFalse(answer.ok)
    XCTAssertTrue(answer.text.contains("no engine running"))
    XCTAssertFalse(call(f, "set_remote_control", ["session_id": "self"]).ok)
    XCTAssertNil(f.caller.pendingGrant)
  }

  // MARK: Detach

  @MainActor
  func testDetachUnderTheDesktopAppsServerMovesASideSessionToTopLevel() {
    let f = fixture()
    let child = add(f, "Child", startedBy: f.caller)
    let stranger = add(f, "Stranger")
    XCTAssertFalse(call(f, "detach_session", ["session_id": id(stranger)]).ok)
    XCTAssertTrue(call(f, "detach_session", ["session_id": id(child)]).ok)
    XCTAssertEqual(child.origin?.detached, true)
    XCTAssertNil(f.caller.pendingGrant)
  }

  // MARK: The card

  /// The card names the act and offers a yes and a no, the yes styled destructive for a delete.
  @MainActor
  func testTheCardAsksAboutTheActOnTheNamedSession() throws {
    var decided: [BrowserGrant.Level?] = []
    let grant = PendingGrant(
      tabID: UUID(), title: "delete \u{201C}Old\u{201D}", url: "", level: .drive,
      consent: SessionConsent(
        act: "delete \u{201C}Old\u{201D}", detail: "Gone for good.", confirm: "Delete",
        destructive: true)
    ) { decided.append($0) }
    let card = GrantCard(grant: grant) { decided.append($0) }
    let labels = Self.texts(in: card)
    XCTAssertTrue(labels.contains("Let the agent delete \u{201C}Old\u{201D}?"))
    XCTAssertEqual(Self.scrollBoxes(in: card).map(\.content.string), ["Gone for good."])
    let buttons = Self.buttons(in: card).filter { !$0.isHidden }
    XCTAssertEqual(buttons.map(\.title), ["Don\u{2019}t Allow", "Delete"])
    XCTAssertTrue(buttons.last?.hasDestructiveAction ?? false)
  }

  /// A batch delete names every session it takes, and none of the names may fall off the card:
  /// past a few lines the detail scrolls inside a bounded height rather than truncating.
  @MainActor
  func testTheCardShowsEveryNameOfALongBatchAndStaysBounded() throws {
    let names = (1...25).map { "\u{201C}A session with a fairly long title, number \($0)\u{201D}" }
    let detail =
      "Their conversations will be deleted for good — this cannot be undone. "
      + names.joined(separator: ", ") + "."
    let grant = PendingGrant(
      tabID: UUID(), title: "delete 25 sessions", url: "", level: .drive,
      consent: SessionConsent(
        act: "delete 25 sessions", detail: detail, confirm: "Delete", destructive: true)
    ) { _ in }
    let card = GrantCard(grant: grant) { _ in }
    card.translatesAutoresizingMaskIntoConstraints = false
    let container = NSView(frame: NSRect(x: 0, y: 0, width: 420, height: 2000))
    container.addSubview(card)
    NSLayoutConstraint.activate([
      card.leadingAnchor.constraint(equalTo: container.leadingAnchor),
      card.trailingAnchor.constraint(equalTo: container.trailingAnchor),
      card.topAnchor.constraint(equalTo: container.topAnchor),
    ])
    container.layoutSubtreeIfNeeded()
    container.layoutSubtreeIfNeeded()

    // Nothing shows the detail as a label that could cut it short.
    XCTAssertFalse(Self.texts(in: card).contains(detail))
    let box = try XCTUnwrap(Self.scrollBoxes(in: card).first)
    XCTAssertEqual(box.content.string, detail)
    XCTAssertLessThanOrEqual(box.frame.height, box.maxHeight)
    XCTAssertGreaterThan(box.frame.height, 40, "a few lines show before it scrolls")
    XCTAssertLessThan(card.frame.height, 220, "the card stays a card")
  }

  private static func scrollBoxes(in view: NSView) -> [ScrollBox] {
    var found: [ScrollBox] = []
    if let box = view as? ScrollBox { found.append(box) }
    for sub in view.subviews { found += scrollBoxes(in: sub) }
    return found
  }

  private static func texts(in view: NSView) -> [String] {
    var found: [String] = []
    if let field = view as? NSTextField { found.append(field.stringValue) }
    for sub in view.subviews { found += texts(in: sub) }
    return found
  }

  private static func buttons(in view: NSView) -> [NSButton] {
    var found: [NSButton] = []
    if let button = view as? NSButton { found.append(button) }
    for sub in view.subviews { found += buttons(in: sub) }
    return found
  }
}
