import AppKit
import XCTest

@testable import Hukan

/// A reset (`/clear`, leaving plan mode with a cleared context, …) replaces the conversation under
/// a running engine. The row stays the same session; the conversation under it, and so its id, is
/// the new one from then on — and everything hukan keys by the id goes with it, the old one kept
/// as a previous conversation the row can go back to.
final class ConversationResetTests: XCTestCase {
  private let oldID = UUID()
  private let newID = UUID()

  /// The frames as 2.1.330 writes them for `/clear`, in order: the reset, carrying the *old* id
  /// and a `new_conversation_id` that names no file, then the new conversation's `init`, then the
  /// result of the turn the command was.
  private func reset(trigger: String? = "clear", from id: UUID) -> ClaudeEvent {
    var payload: [String: Any] = [
      "type": "conversation_reset", "new_conversation_id": UUID().uuidString.lowercased(),
      "uuid": UUID().uuidString.lowercased(), "session_id": id.uuidString.lowercased(),
      "timestamp": "2026-12-05T22:30:01.563Z",
    ]
    if let trigger { payload["trigger"] = trigger }
    return ClaudeEvent(type: "conversation_reset", subtype: nil, payload: payload)
  }

  private func initEvent(_ id: UUID) -> ClaudeEvent {
    ClaudeEvent(
      type: "system", subtype: "init",
      payload: ["session_id": id.uuidString.lowercased(), "model": "claude-test"])
  }

  private func result(_ id: UUID) -> ClaudeEvent {
    ClaudeEvent(
      type: "result", subtype: "success",
      payload: ["session_id": id.uuidString.lowercased(), "is_error": false, "result": ""])
  }

  // MARK: The frame

  func testTheFrameIsReadWithItsTriggerAndTheConversationItReplaced() throws {
    let read = try XCTUnwrap(ConversationReset(reset(trigger: "plan_mode_exit", from: oldID)))
    XCTAssertEqual(read.trigger, .planModeExit)
    XCTAssertEqual(read.previousID, oldID)
    XCTAssertNotNil(read.timestamp)
  }

  func testAnUnknownOrAbsentTriggerIsStillAReset() throws {
    XCTAssertNil(try XCTUnwrap(ConversationReset(reset(trigger: "someday", from: oldID))).trigger)
    XCTAssertNil(try XCTUnwrap(ConversationReset(reset(trigger: nil, from: oldID))).trigger)
  }

  func testAFrameWithoutANewConversationIsDropped() {
    XCTAssertNil(
      ConversationReset(
        ClaudeEvent(
          type: "conversation_reset", subtype: nil, payload: ["session_id": oldID.uuidString])))
    XCTAssertNil(ConversationReset(initEvent(newID)))
  }

  func testEachTriggerIsWordedInTheNote() {
    let notes = ["clear", "plan_mode_exit", "fresh_session", "onboarding", nil].map {
      Transcript.conversationResetNote(trigger: $0)
    }
    XCTAssertEqual(Set(notes).count, notes.count, "every trigger says what set it off")
    XCTAssertTrue(notes[0].hasPrefix("Context cleared"))
  }

  // MARK: The session follows it

  func testTheSessionTakesTheNewConversationsIDFromTheInitThatFollows() {
    let session = AgentSession(id: oldID, worktreeID: UUID())
    var changedFrom: [UUID] = []
    session.onConversationChange = { changedFrom.append($0) }
    session.apply(initEvent(oldID))
    session.apply(
      ClaudeEvent(
        type: "assistant", subtype: nil,
        payload: ["message": ["content": [["type": "text", "text": "the old answer"]]]]))
    session.apply(result(oldID))
    XCTAssertTrue(session.transcript.string.contains("the old answer"))

    session.apply(reset(from: oldID))
    XCTAssertEqual(session.id, oldID, "the frame does not name the new conversation")
    XCTAssertFalse(
      session.transcript.string.contains("the old answer"), "the pane starts over")
    XCTAssertTrue(
      session.transcript.string.contains(Transcript.conversationResetNote(trigger: "clear")))
    // Something between the two still carrying the old id is not the new conversation.
    session.apply(
      ClaudeEvent(
        type: "system", subtype: "background_tasks_changed",
        payload: ["session_id": oldID.uuidString.lowercased()]))
    XCTAssertEqual(session.id, oldID)
    XCTAssertTrue(changedFrom.isEmpty)

    session.apply(initEvent(newID))
    XCTAssertEqual(session.id, newID)
    XCTAssertEqual(session.previousConversationIDs, [oldID])
    XCTAssertEqual(changedFrom, [oldID])

    session.apply(result(newID))
    XCTAssertEqual(session.id, newID)
    XCTAssertEqual(session.state, .idle)
    XCTAssertEqual(changedFrom, [oldID], "told once")
    XCTAssertTrue(session.answers(to: oldID), "what was handed out before still reaches the row")
  }

  func testAnIDChangeWithoutAResetIsNotFollowed() {
    let session = AgentSession(id: oldID, worktreeID: UUID())
    session.apply(initEvent(newID))
    XCTAssertEqual(session.id, oldID)
    XCTAssertTrue(session.previousConversationIDs.isEmpty)
  }

  func testGoingBackSwapsTheTwoConversations() {
    let session = AgentSession(id: oldID, worktreeID: UUID())
    session.apply(reset(from: oldID))
    session.apply(initEvent(newID))
    XCTAssertFalse(session.canResumePreviousConversation, "not while the turn is under way")
    session.apply(result(newID))
    XCTAssertTrue(session.canResumePreviousConversation)

    var changedFrom: [UUID] = []
    session.onConversationChange = { changedFrom.append($0) }
    session.resumePreviousConversation()
    XCTAssertEqual(session.id, oldID)
    XCTAssertEqual(session.previousConversationIDs, [newID], "the one left is a click away")
    XCTAssertEqual(changedFrom, [newID])
    XCTAssertTrue(session.isDetached, "the next start resumes the conversation gone back to")
    XCTAssertFalse(session.transcript.string.contains("Context cleared"))

    session.resumePreviousConversation()
    XCTAssertEqual(session.id, newID)
    XCTAssertEqual(session.previousConversationIDs, [oldID])
  }

  func testTheNewestPreviousConversationIsLast() {
    let third = UUID()
    XCTAssertEqual(SessionNote.previous([], after: oldID, becomes: newID), [oldID])
    XCTAssertEqual(
      SessionNote.previous([oldID], after: newID, becomes: third), [oldID, newID])
    XCTAssertEqual(
      SessionNote.previous([oldID, newID], after: third, becomes: newID), [oldID, third],
      "going back takes the newest out and puts the one left at the end")
  }

  // MARK: What is keyed by the id moves

  private func workspace(store: SessionNotesStore) -> (Workspace, Worktree) {
    let repository = Repository(id: "/repo/main")
    let main = Worktree(
      url: URL(fileURLWithPath: "/repo/main"), branch: "main", repository: repository)
    repository.worktrees = [main]
    let workspace = Workspace()
    workspace.notes = store
    workspace.transcriptExists = { _ in true }
    workspace.repositories = [repository]
    return (workspace, main)
  }

  func testTheNoteMovesWholeAndRecordsThePreviousConversation() throws {
    let directory = FileManager.default.temporaryDirectory
      .appendingPathComponent("hukan-reset-\(UUID().uuidString)")
    addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
    let store = SessionNotesStore(directory: directory)
    let (workspace, main) = workspace(store: store)
    let session = AgentSession(id: oldID, worktreeID: main.id)
    let child = AgentSession(worktreeID: main.id)
    child.origin = SessionOrigin(parentID: oldID, name: "probe")
    session.setTags(["JIRA: ABC-1"])
    session.effort = "high"
    session.model = "opus"
    session.lastInstructedAt = Date(timeIntervalSinceReferenceDate: 800_000)
    workspace.sessions = [session, child]
    XCTAssertTrue(workspace.setArchived(true, for: [session]))
    workspace.selectedSessionID = oldID
    workspace.collapsedFamilies = [oldID.uuidString]
    workspace.saveNotes()
    let before = try XCTUnwrap(store.note(for: oldID, inRepository: "/repo/main"))

    session.onConversationChange = { [weak workspace, weak session] previous in
      guard let workspace, let session else { return }
      workspace.conversationChanged(session, from: previous)
    }
    session.apply(reset(from: oldID))
    session.apply(initEvent(newID))

    XCTAssertNil(store.note(for: oldID, inRepository: "/repo/main"), "the note left the old id")
    var expected = before
    expected.previousConversations = [oldID]
    XCTAssertEqual(store.note(for: newID, inRepository: "/repo/main"), expected)
    XCTAssertEqual(child.origin?.parentID, newID, "a side session still answers to its starter")
    XCTAssertEqual(child.origin?.familyID, oldID, "the family keeps the folder it was told of")
    XCTAssertTrue(workspace.archivedSessionIDs.contains(newID))
    XCTAssertFalse(workspace.archivedSessionIDs.contains(oldID))
    XCTAssertEqual(workspace.selectedSessionID, newID)
    XCTAssertEqual(workspace.collapsedFamilies, [newID.uuidString])

    // And what the window saves next says the same, read back in another process.
    workspace.saveNotes()
    store.dropCache()
    let revived = AgentSession(id: newID, worktreeID: main.id, isDetached: true)
    workspace.applyNote(to: revived, inRepository: "/repo/main", fallback: .distantPast)
    XCTAssertEqual(revived.previousConversationIDs, [oldID])
    XCTAssertEqual(revived.tags, ["JIRA: ABC-1"])
    XCTAssertEqual(revived.effort, "high")
  }

  func testGoingBackMovesTheNoteTheOtherWay() {
    let store = SessionNotesStore(directory: nil)
    var note = SessionNote()
    note.tags = ["kind: x"]
    note.previousConversations = [oldID]
    store.update([newID: note], inRepository: "/repo")
    store.moveNote(from: newID, to: oldID, inRepository: "/repo")
    XCTAssertNil(store.note(for: newID, inRepository: "/repo"))
    XCTAssertEqual(store.note(for: oldID, inRepository: "/repo")?.tags, ["kind: x"])
    XCTAssertEqual(store.note(for: oldID, inRepository: "/repo")?.previousConversations, [newID])
    XCTAssertEqual(store.previousConversations(inRepository: "/repo"), [newID])
  }

  /// The desk is the session's, so it is the same desk under the new id: the tabs, their order and
  /// the one showing — and what the window saves names the new id, for the next launch.
  func testTheDeskFollowsTheSessionsNewID() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    addTeardownBlock { try? FileManager.default.removeItem(at: root) }
    for name in ["a.swift", "b.swift"] {
      try "let a = 1\n".write(
        to: root.appendingPathComponent(name), atomically: true, encoding: .utf8)
    }
    let workspace = Workspace()
    workspace.notes = SessionNotesStore(directory: nil)
    let main = workspace.addWorktree(root)
    let session = deskSession(in: main, of: workspace)
    let old = session.id
    let desk = WorktreeDeskViewController()
    desk.workspace = workspace
    let window = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 900, height: 500),
      styleMask: [.titled], backing: .buffered, defer: false)
    window.contentView = desk.view
    desk.reload(deskID: old)
    desk.openFile(worktree: main, path: "a.swift", preview: false)
    desk.openFile(worktree: main, path: "b.swift", preview: false)
    workspace.selectedSessionID = old
    session.onConversationChange = { [weak workspace, weak session] previous in
      guard let workspace, let session else { return }
      workspace.conversationChanged(session, from: previous)
      desk.rekeyDesk(from: previous, to: session.id)
    }

    session.apply(reset(from: old))
    session.apply(initEvent(newID))

    XCTAssertEqual(desk.deskID, newID, "the desk on screen is the same desk, renamed")
    XCTAssertEqual(desk.openFilePaths, ["a.swift", "b.swift"])
    XCTAssertEqual(Set(desk.restorableFileTabs.map(\.deskID)), [newID])
    desk.reload(deskID: nil)
    desk.reload(deskID: newID)
    XCTAssertEqual(desk.openFilePaths, ["a.swift", "b.swift"], "and it comes back under that id")
  }

  /// Going back from the rail goes through the window, which wires the session first: a row
  /// restored at launch and not opened since has nobody listening for its id to change, and the
  /// swap would otherwise leave its note and archive under the id it left.
  @MainActor
  func testGoingBackFromARowNobodyOpenedMovesWhatIsKeyedByTheID() throws {
    let store = SessionNotesStore(directory: nil)
    let (workspace, main) = workspace(store: store)
    let session = AgentSession(id: newID, worktreeID: main.id, isDetached: true)
    session.previousConversationIDs = [oldID]
    session.setTags(["kind: x"])
    let other = AgentSession(worktreeID: main.id, isDetached: true)
    workspace.sessions = [session, other]
    XCTAssertTrue(workspace.setArchived(true, for: [session]))
    workspace.selectedWorktreeID = main.id
    workspace.selectedSessionID = other.id
    workspace.saveNotes()
    let controller = WorkspaceWindowController(workspace: workspace)
    let window = try XCTUnwrap(controller.window)
    addTeardownBlock { window.close() }
    XCTAssertNil(session.onConversationChange, "a restored row nobody opened is not wired")

    controller.resumePreviousConversation(of: session)

    XCTAssertEqual(session.id, oldID)
    XCTAssertNil(store.note(for: newID, inRepository: "/repo/main"), "the note left the new id")
    XCTAssertEqual(store.note(for: oldID, inRepository: "/repo/main")?.tags, ["kind: x"])
    XCTAssertEqual(
      store.note(for: oldID, inRepository: "/repo/main")?.previousConversations, [newID])
    XCTAssertTrue(workspace.archivedSessionIDs.contains(oldID))
    XCTAssertFalse(workspace.archivedSessionIDs.contains(newID))
  }

  /// The registry keys the two conversations apart, so a `claude --resume` of the previous one in
  /// a terminal does not hold the row. Going back to it then would be a second engine on that
  /// transcript — refused, whether the holder is only in the registry or already a row here.
  @MainActor
  func testGoingBackIsRefusedWhileThePreviousConversationIsHeldElsewhere() throws {
    let (workspace, main) = workspace(store: SessionNotesStore(directory: nil))
    let session = AgentSession(id: newID, worktreeID: main.id, isDetached: true)
    session.previousConversationIDs = [oldID]
    workspace.sessions = [session]
    XCTAssertTrue(session.canResumePreviousConversation, "the row's own hold does not see it")
    XCTAssertTrue(workspace.previousConversationIsFree(for: session, owners: [:]))
    XCTAssertTrue(
      workspace.previousConversationIsFree(
        for: session, owners: [newID: ClaudeSessionStore.SessionOwner(pid: 1, cwd: nil)]))
    XCTAssertFalse(
      workspace.previousConversationIsFree(
        for: session, owners: [oldID: ClaudeSessionStore.SessionOwner(pid: 1, cwd: nil)]))

    // The terminal's process, adopted as a row of its own.
    let adopted = AgentSession(id: oldID, worktreeID: main.id, isDetached: true)
    workspace.sessions.append(adopted)
    XCTAssertFalse(workspace.previousConversationIsFree(for: session, owners: [:]))
    let controller = WorkspaceWindowController(workspace: workspace)
    let window = try XCTUnwrap(controller.window)
    addTeardownBlock { window.close() }
    controller.resumePreviousConversation(of: session)
    XCTAssertEqual(session.id, newID, "no swap onto an id something else has")
    XCTAssertEqual(session.previousConversationIDs, [oldID])
  }

  /// Back and Forward keep places by session id, so the row's places follow it to its new id —
  /// left on the old one, Back stepped over the session as if it had gone.
  @MainActor
  func testBackReachesARowAfterItsIDChanged() throws {
    let (workspace, main) = workspace(store: SessionNotesStore(directory: nil))
    let session = AgentSession(id: newID, worktreeID: main.id, isDetached: true)
    session.previousConversationIDs = [oldID]
    let other = AgentSession(worktreeID: main.id, isDetached: true)
    workspace.sessions = [session, other]
    let controller = WorkspaceWindowController(workspace: workspace)
    let window = try XCTUnwrap(controller.window)
    addTeardownBlock { window.close() }
    for visited in [session, other] {
      workspace.selectedWorktreeID = main.id
      workspace.selectedSessionID = visited.id
      controller.reload()
    }

    controller.resumePreviousConversation(of: session)
    XCTAssertEqual(session.id, oldID)
    controller.goBackInSessions(nil)
    XCTAssertEqual(workspace.selectedSessionID, oldID)
  }

  func testAHistoryPlaceFollowsTheSessionsNewID() {
    var history = SelectionHistory()
    let elsewhere = SelectionHistory.Place.worktree(UUID())
    for place in [.session(oldID), elsewhere, .session(oldID)] { history.visit(place) }
    history.rekey(oldID, to: newID)
    XCTAssertEqual(history.places, [.session(newID), elsewhere, .session(newID)])
  }

  // MARK: Discovery and the transcript on disk

  private func transcriptDirectory() throws -> URL {
    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("hukan-reset-\(UUID().uuidString)").resolvingSymlinksInPath()
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let directory = ClaudeSessionStore.directory(for: root)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    addTeardownBlock {
      try? FileManager.default.removeItem(at: directory)
      try? FileManager.default.removeItem(at: root)
    }
    return root
  }

  private func writeTranscript(_ id: UUID, saying text: String, in root: URL) throws {
    let line =
      #"{"parentUuid":null,"type":"user","message":{"role":"user","content":"\#(text)"},"uuid":"u1","timestamp":"2026-12-05T22:00:00.000Z"}"#
    try (line + "\n").write(
      to: ClaudeSessionStore.transcriptURL(id: id, worktree: root), atomically: true,
      encoding: .utf8)
  }

  private func spin(until done: () -> Bool, timeout: TimeInterval = 5) {
    let deadline = Date(timeIntervalSinceNow: timeout)
    while !done(), Date() < deadline {
      RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01))
    }
  }

  /// A read of the old conversation still on its way when the frame arrives is dropped, though
  /// the session still has the old id until the event after the frame names the new one.
  func testAHistoryReadLandingAfterTheFrameIsDropped() throws {
    let root = try transcriptDirectory()
    try writeTranscript(oldID, saying: "the old question", in: root)
    let session = AgentSession(id: oldID, worktreeID: UUID(), isDetached: true)
    session.loadHistoryIfNeeded(at: root)
    session.apply(reset(from: oldID))
    // The same read for a session no frame reached, to know when the first one has landed.
    let control = AgentSession(id: oldID, worktreeID: UUID(), isDetached: true)
    control.loadHistoryIfNeeded(at: root)
    // A generous bound: the reads run on a global queue, which a full parallel test run can keep
    // busy for seconds. The wait ends the moment the control's read lands.
    spin(until: { control.transcript.string.contains("the old question") }, timeout: 30)
    XCTAssertTrue(control.transcript.string.contains("the old question"))
    spin(until: { false }, timeout: 0.3)

    XCTAssertEqual(session.id, oldID)
    XCTAssertFalse(session.transcript.string.contains("the old question"))
    XCTAssertTrue(
      session.transcript.string.contains(Transcript.conversationResetNote(trigger: "clear")))
  }

  /// The same for an older slice the reader scrolled up into: rendering when the frame arrives, it
  /// lands on a pane that has started over, and is not the new conversation's past.
  func testAnEarlierSliceLandingAfterTheFrameIsDropped() {
    let past = [HistoryRecord(kind: .userText("the old past"), stamp: Date())]
    let session = AgentSession(id: oldID, worktreeID: UUID())
    session.pendingPrefix = past
    var prepended = false
    session.onPrepend = { _ in prepended = true }
    session.loadEarlierIfNeeded()
    session.apply(reset(from: oldID))
    // The same slice for a session no frame reached, to know when the first one has landed.
    let control = AgentSession(id: oldID, worktreeID: UUID())
    control.pendingPrefix = past
    var controlLanded = false
    control.onPrepend = { _ in controlLanded = true }
    control.loadEarlierIfNeeded()
    spin(until: { controlLanded }, timeout: 30)
    XCTAssertTrue(controlLanded)
    spin(until: { false }, timeout: 0.3)

    XCTAssertFalse(prepended)
    XCTAssertFalse(session.hasPendingPrefix, "the old past is not put back")
    XCTAssertFalse(session.transcript.string.contains("the old past"))
  }

  /// The rail's matches and hits were found in the conversation left: under the new id they would
  /// say the new conversation holds what only the old one does. The query is asked again.
  @MainActor
  func testARailQueryIsAskedAgainOfTheNewConversation() throws {
    let root = try transcriptDirectory()
    try writeTranscript(oldID, saying: "where is the needle", in: root)
    try writeTranscript(newID, saying: "something else", in: root)
    let repository = Repository(id: root.path)
    let main = Worktree(url: root, branch: "main", repository: repository)
    repository.worktrees = [main]
    let workspace = Workspace()
    workspace.notes = SessionNotesStore(directory: nil)
    workspace.repositories = [repository]
    workspace.selectedWorktreeID = main.id
    let session = AgentSession(id: oldID, worktreeID: main.id)
    session.title = "Session"
    workspace.sessions = [session]
    let rail = SessionRailViewController()
    rail.workspace = workspace
    let window = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 300, height: 500), styleMask: [.titled],
      backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentViewController = rail
    addTeardownBlock { window.close() }
    rail.loadViewIfNeeded()
    rail.reload()
    rail.applyScriptedSearch("needle")
    XCTAssertEqual(rail.filteredSessionIDs, [oldID])

    session.onConversationChange = { [weak workspace, weak session] previous in
      guard let workspace, let session else { return }
      workspace.conversationChanged(session, from: previous)
      rail.sessionRekeyed(from: previous, to: session.id)
    }
    session.apply(reset(from: oldID))
    session.apply(initEvent(newID))

    XCTAssertEqual(rail.filteredSessionIDs, [], "the old conversation's match is not the new one's")
    spin(until: { false }, timeout: 0.5)
    XCTAssertEqual(rail.filteredSessionIDs, [], "and the new conversation does not hold it")
    XCTAssertEqual(rail.searchQuery, "needle")
  }

  func testDiscoveryListsAPreviousConversationAsNoRowOfItsOwn() throws {
    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("hukan-reset-\(UUID().uuidString)").resolvingSymlinksInPath()
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let directory = ClaudeSessionStore.directory(for: root)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    addTeardownBlock {
      try? FileManager.default.removeItem(at: directory)
      try? FileManager.default.removeItem(at: root)
    }
    for id in [oldID, newID] {
      try #"{"type":"user","message":{"role":"user","content":"hello"}}"#.write(
        to: ClaudeSessionStore.transcriptURL(id: id, worktree: root), atomically: true,
        encoding: .utf8)
    }
    let workspace = Workspace()
    workspace.notes = SessionNotesStore(directory: nil)
    let worktree = workspace.addWorktree(root)
    var note = SessionNote()
    note.previousConversations = [oldID]
    workspace.notes.update([newID: note], inRepository: worktree.repositoryID)

    workspace.discoverSessions()

    XCTAssertEqual(workspace.sessions.map(\.id), [newID])
    XCTAssertEqual(workspace.sessions.first?.previousConversationIDs, [oldID])
  }

  func testAResetTranscriptOpensOnTheNote() throws {
    let url = FileManager.default.temporaryDirectory
      .appendingPathComponent("hukan-reset-\(UUID().uuidString).jsonl")
    addTeardownBlock { try? FileManager.default.removeItem(at: url) }
    let lines = [
      #"{"type":"mode","mode":"normal","sessionId":"\#(newID.uuidString.lowercased())"}"#,
      #"{"type":"derived-from","v":1,"sessionId":"\#(newID.uuidString.lowercased())","sessions":[{"type":"claude_code_session","id":"\#(oldID.uuidString.lowercased())","via":"clear"}]}"#,
      #"{"parentUuid":null,"type":"user","message":{"role":"user","content":"<command-name>/clear</command-name>"},"uuid":"u1","timestamp":"2026-12-05T22:30:01.202Z"}"#,
      #"{"parentUuid":"u1","type":"user","message":{"role":"user","content":"next"},"uuid":"u2","timestamp":"2026-12-05T22:31:00.000Z"}"#,
    ]
    try lines.joined(separator: "\n").appending("\n").write(
      to: url, atomically: true, encoding: .utf8)

    let origin = try XCTUnwrap(
      ClaudeSessionStore.resetOrigin(inTranscript: try Data(contentsOf: url)))
    XCTAssertEqual(origin.previousID, oldID)
    XCTAssertEqual(origin.trigger, .clear)

    let history = try XCTUnwrap(ClaudeSessionStore.history(at: url))
    guard case .conversationReset(let trigger) = history.records.first?.kind else {
      return XCTFail("the note heads the conversation")
    }
    XCTAssertEqual(trigger, "clear")
    let rendered = Transcript.render(history.records).string
    XCTAssertTrue(rendered.contains(Transcript.conversationResetNote(trigger: "clear")))
    XCTAssertFalse(rendered.contains("<command-name>"), "the command that cleared it is not said")
  }

  func testAForkIsNotAReset() {
    let line =
      #"{"type":"derived-from","v":1,"sessions":[{"type":"claude_code_session","id":"\#(oldID.uuidString)","via":"fork"}]}"#
    XCTAssertNil(ClaudeSessionStore.resetOrigin(inTranscript: Data(line.utf8)))
  }
}
