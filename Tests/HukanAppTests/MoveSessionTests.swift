import XCTest

@testable import Hukan

/// Moving a session to a checkout of another open repository: the engine's `set_cwd` answer read,
/// where Move To offers to go, what may not move, and the row, the notes and a scratch directory
/// following the session once the engine says it moved (`WorkspaceWindowController.relocate`).
final class MoveSessionTests: XCTestCase {
  private var root: URL!
  private var made: [URL] = []

  override func setUpWithError() throws {
    root = FileManager.default.temporaryDirectory
      .appendingPathComponent("hukan-move-\(UUID().uuidString)").resolvingSymlinksInPath()
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
  }

  override func tearDownWithError() throws {
    try? FileManager.default.removeItem(at: root)
    for url in made { try? FileManager.default.removeItem(at: url) }
  }

  private func folder(_ name: String) throws -> URL {
    let url = root.appendingPathComponent(name)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
  }

  private func window() throws -> (WorkspaceWindowController, NSWindow) {
    let controller = WorkspaceWindowController(workspace: Workspace())
    return (controller, try XCTUnwrap(controller.window))
  }

  func testTheEnginesAnswersAreRead() {
    XCTAssertEqual(
      ClaudeSession.workingDirectoryChange([
        "status": "ok", "cwd": "/p", "changed": true, "transcript_relocated": false,
      ]),
      .moved(path: "/p", changed: true, transcriptRelocated: false))
    XCTAssertEqual(
      ClaudeSession.workingDirectoryChange(["status": "needs_trust", "directory": "/p"]),
      .needsTrust(directory: "/p"))
    XCTAssertEqual(
      ClaudeSession.workingDirectoryChange([
        "status": "rejected", "reason": "not_found", "message": "Directory not found",
      ]),
      .rejected(reason: "not_found", message: "Directory not found"))
    XCTAssertNil(ClaudeSession.workingDirectoryChange(["status": "ok"]))
    XCTAssertNil(ClaudeSession.workingDirectoryChange([:]))
  }

  /// Every repository open in any window, this window's first, less scratch and less the checkout
  /// the session is in — only what is open, since opening is Open's act.
  func testMoveToOffersTheOpenRepositories() throws {
    let (controller, controllerWindow) = try window()
    defer { controllerWindow.close() }
    let (other, otherWindow) = try window()
    defer { otherWindow.close() }
    let workspace = controller.workspace
    let session = AgentSession(worktreeID: workspace.addWorktree(try folder("here")).id)
    workspace.sessions.append(session)
    workspace.addWorktree(try folder("near"))
    made.append(try workspace.makeScratch().url)
    other.workspace.addWorktree(try folder("far"))

    // Only this test's: another test's window may still be open, with its own repositories.
    let ours: Set = ["here", "near", "far", "Scratch"]
    let destinations = controller.moveDestinations(for: session).filter { ours.contains($0.title) }

    XCTAssertEqual(destinations.map(\.title), ["near", "far"])
    XCTAssertEqual(destinations.map { $0.checkouts.count }, [1, 1])
    XCTAssertTrue(destinations.allSatisfy { $0.refusal == nil })
    XCTAssertEqual(
      controller.moveDestinations(for: session).first?.title, "near", "this window's first")
  }

  /// A family reports and wakes within one window, so a session nested under another, or with one
  /// nested under it, may move within the window but not to another; detached, it may.
  func testAFamilyStaysInItsWindow() throws {
    let (controller, controllerWindow) = try window()
    defer { controllerWindow.close() }
    let (other, otherWindow) = try window()
    defer { otherWindow.close() }
    let workspace = controller.workspace
    let worktree = workspace.addWorktree(try folder("here"))
    let parent = AgentSession(worktreeID: worktree.id)
    let child = AgentSession(worktreeID: worktree.id)
    child.origin = SessionOrigin(parentID: parent.id, name: "probe")
    workspace.sessions += [parent, child]
    workspace.addWorktree(try folder("near"))
    other.workspace.addWorktree(try folder("far"))

    for session in [parent, child] {
      let destinations = controller.moveDestinations(for: session)
      XCTAssertNil(destinations.first { $0.title == "near" }?.refusal)
      XCTAssertNotNil(destinations.first { $0.title == "far" }?.refusal)
    }
    child.origin?.detached = true
    XCTAssertNil(controller.moveDestinations(for: child).first { $0.title == "far" }?.refusal)
  }

  /// Within the window: the session stands in the other repository's checkout, and its note leaves
  /// the old repository's file for the new one's.
  func testTheRowFollowsTheSessionWithinTheWindow() throws {
    let (controller, controllerWindow) = try window()
    defer { controllerWindow.close() }
    let from = try folder("from")
    let to = try folder("to")
    let workspace = controller.workspace
    let session = AgentSession(worktreeID: workspace.addWorktree(from).id)
    XCTAssertTrue(session.setTags(["kept"]))
    workspace.sessions.append(session)
    workspace.addWorktree(to)
    workspace.saveNotes()
    XCTAssertNotNil(workspace.notes.note(for: session.id, inRepository: from.path))

    controller.relocate(session, to: to)

    XCTAssertEqual(workspace.worktree(id: session.worktreeID)?.url.path, to.path)
    XCTAssertTrue(workspace.session(id: session.id) === session)
    XCTAssertEqual(workspace.selectedSessionID, session.id)
    XCTAssertNil(workspace.notes.note(for: session.id, inRepository: from.path))
    XCTAssertEqual(workspace.notes.note(for: session.id, inRepository: to.path)?.tags, ["kept"])
    XCTAssertTrue(session.transcript.string.contains("Moved to \(to.path)."))
    workspace.notes.remove(session.id, inRepository: to.path)
  }

  /// To a repository another window holds: that window takes the session.
  func testTheWindowHoldingTheRepositoryTakesTheSession() throws {
    let (source, sourceWindow) = try window()
    defer { sourceWindow.close() }
    let (holder, holderWindow) = try window()
    defer { holderWindow.close() }
    let to = try folder("to")
    let session = AgentSession(worktreeID: source.workspace.addWorktree(try folder("from")).id)
    source.workspace.sessions.append(session)
    holder.workspace.addWorktree(to)

    source.relocate(session, to: to)

    XCTAssertNil(source.workspace.session(id: session.id))
    XCTAssertTrue(holder.workspace.session(id: session.id) === session)
    XCTAssertEqual(holder.workspace.worktree(id: session.worktreeID)?.url.path, to.path)
    XCTAssertFalse(source.workspace.repositories.contains { $0.id == to.path })
  }

  /// The engine's registry record names the new checkout before its answer arrives, so the window
  /// taking the session can read it first. It puts up no row for a session on its way, and one it
  /// did put up gives way to the session itself.
  func testTheHolderKeepsOneRowForAnArrivingSession() throws {
    let (source, sourceWindow) = try window()
    defer { sourceWindow.close() }
    let (holder, holderWindow) = try window()
    defer { holderWindow.close() }
    let to = try folder("to")
    let session = AgentSession(worktreeID: source.workspace.addWorktree(try folder("from")).id)
    source.workspace.sessions.append(session)
    holder.workspace.addWorktree(to)
    let owners = [session.id: ClaudeSessionStore.SessionOwner(pid: getpid(), cwd: to)]

    holder.workspace.incomingSessions.insert(session.id)
    holder.workspace.adoptRegisteredSessions(owners)
    XCTAssertNil(holder.workspace.session(id: session.id))

    holder.workspace.incomingSessions.remove(session.id)
    holder.workspace.adoptRegisteredSessions(owners)
    XCTAssertNotNil(holder.workspace.session(id: session.id))
    source.relocate(session, to: to)

    XCTAssertEqual(holder.workspace.sessions.filter { $0.id == session.id }.count, 1)
    XCTAssertTrue(holder.workspace.selectedSession === session)
  }

  /// A file outside every checkout is the same buffer wherever its session stands: its tab goes to
  /// the other window with the session, and so does whoever waits on it to close — and nobody
  /// waiting on the tab another session has on the same file.
  func testAnOutsideFilesTabGoesToTheOtherWindow() throws {
    let (source, sourceWindow) = try window()
    defer { sourceWindow.close() }
    let (holder, holderWindow) = try window()
    defer { holderWindow.close() }
    let to = try folder("to")
    let outside = root.appendingPathComponent("message.txt")
    try "message\n".write(to: outside, atomically: true, encoding: .utf8)
    let from = source.workspace.addWorktree(try folder("from"))
    let staying = AgentSession(worktreeID: from.id)
    let moving = AgentSession(worktreeID: from.id)
    source.workspace.sessions += [staying, moving]
    source.workspace.selectedWorktreeID = from.id
    var closed: [String] = []
    for (name, session) in [("staying", staying), ("moving", moving)] {
      source.workspace.selectedSessionID = session.id
      source.reload()
      let tab = try XCTUnwrap(
        source.files.desk.openFile(worktree: from, path: outside.path, preview: false))
      EditWaiters.wait(tabID: tab) { closed.append(name) }
    }
    holder.workspace.addWorktree(to)

    source.relocate(moving, to: to)

    XCTAssertTrue(
      holder.files.desk.tabStripReport.contains("message.txt"), holder.files.desk.tabStripReport)
    XCTAssertEqual(closed, [])
    holder.files.closeActiveTab()
    XCTAssertEqual(closed, ["moving"])
    source.workspace.selectedSessionID = staying.id
    source.reload()
    source.files.closeActiveTab()
    XCTAssertEqual(closed, ["moving", "staying"])
  }

  /// A session moved under a folded heading, in a folded group, opens both.
  func testAMoveOpensTheHeadingItLandsUnder() throws {
    let (source, sourceWindow) = try window()
    defer { sourceWindow.close() }
    let (holder, holderWindow) = try window()
    defer { holderWindow.close() }
    let to = try folder("to")
    let session = AgentSession(worktreeID: source.workspace.addWorktree(try folder("from")).id)
    source.workspace.sessions.append(session)
    let repository = holder.workspace.addWorktree(to).repositoryID
    let group = holder.workspace.createGroup()
    XCTAssertTrue(holder.workspace.moveRailRepository(repository, to: group, at: 0))
    holder.workspace.collapsedRepositories.insert(repository)
    holder.workspace.collapsedGroups.insert(group)

    source.relocate(session, to: to)

    XCTAssertFalse(holder.workspace.collapsedRepositories.contains(repository))
    XCTAssertFalse(holder.workspace.collapsedGroups.contains(group))
  }

  /// Out of scratch: the scratch directory leaves the window with its last session, and goes from
  /// disk when nothing is left in it.
  func testMovingOutOfScratchRetiresItsDirectory() throws {
    let (controller, controllerWindow) = try window()
    defer { controllerWindow.close() }
    let workspace = controller.workspace
    let scratch = try workspace.makeScratch()
    made.append(scratch.url)
    let session = AgentSession(worktreeID: scratch.id)
    workspace.sessions.append(session)
    let project = try folder("project")
    workspace.addWorktree(project)

    controller.relocate(session, to: project)

    XCTAssertFalse(workspace.repositories.contains { $0.isScratch })
    XCTAssertFalse(FileManager.default.fileExists(atPath: scratch.url.path))
    XCTAssertEqual(workspace.worktree(id: session.worktreeID)?.url.path, project.path)
  }

  /// A scratch directory with files made in it stays on disk; only the window lets go of it.
  func testFilesMadeInScratchStay() throws {
    let (controller, controllerWindow) = try window()
    defer { controllerWindow.close() }
    let workspace = controller.workspace
    let scratch = try workspace.makeScratch()
    made.append(scratch.url)
    try "idea\n".write(
      to: scratch.url.appendingPathComponent("notes.md"), atomically: true, encoding: .utf8)
    let session = AgentSession(worktreeID: scratch.id)
    workspace.sessions.append(session)
    let project = try folder("project")
    workspace.addWorktree(project)

    controller.relocate(session, to: project)

    XCTAssertFalse(workspace.repositories.contains { $0.isScratch })
    XCTAssertTrue(FileManager.default.fileExists(atPath: scratch.url.path))
  }

  /// Into scratch: the session stands in the new directory, and the repository it left stays open.
  func testMovingIntoScratchLeavesTheRepositoryOpen() throws {
    let (controller, controllerWindow) = try window()
    defer { controllerWindow.close() }
    let workspace = controller.workspace
    let project = try folder("project")
    let session = AgentSession(worktreeID: workspace.addWorktree(project).id)
    workspace.sessions.append(session)
    let scratch = try workspace.makeScratch()
    made.append(scratch.url)

    controller.relocate(session, to: scratch.url)

    XCTAssertEqual(workspace.worktree(id: session.worktreeID)?.id, scratch.id)
    XCTAssertTrue(workspace.repositories.contains { $0.id == project.path })
    XCTAssertTrue(session.transcript.string.contains("Moved to \(scratch.url.path)."))
  }

  /// Move to Scratch refuses what Move To does, and makes no directory for a move it refuses.
  func testMoveToScratchRefusesWhatMoveToDoes() throws {
    let (controller, controllerWindow) = try window()
    defer { controllerWindow.close() }
    let workspace = controller.workspace
    let session = AgentSession(worktreeID: workspace.addWorktree(try folder("from")).id)
    workspace.sessions.append(session)

    XCTAssertEqual(controller.scratchMoveRefusal(session), "Start the session to move it.")
    controller.moveToScratch(session)
    XCTAssertFalse(workspace.repositories.contains { $0.isScratch })
    session.markHeldElsewhere(by: getpid())
    XCTAssertEqual(
      controller.scratchMoveRefusal(session), "Another process has this session open.")
  }

  /// A scratch directory made for a move that does not happen leaves the window and the disk.
  func testAScratchMadeForARefusedMoveIsDiscarded() throws {
    let (controller, controllerWindow) = try window()
    defer { controllerWindow.close() }
    let workspace = controller.workspace
    let session = AgentSession(worktreeID: workspace.addWorktree(try folder("from")).id)
    workspace.sessions.append(session)
    let scratch = try workspace.makeScratch()
    made.append(scratch.url)

    controller.moveFolder(session, to: scratch.url)

    XCTAssertFalse(workspace.repositories.contains { $0.isScratch })
    XCTAssertFalse(FileManager.default.fileExists(atPath: scratch.url.path))
    XCTAssertEqual(workspace.worktree(id: session.worktreeID)?.url.lastPathComponent, "from")
  }

  /// The move is the engine's, and nothing but a send and Start brings one up: a session whose
  /// engine is down says to start it, as Rename does; one another process has says so first.
  func testWhatMayNotMove() throws {
    let (controller, controllerWindow) = try window()
    defer { controllerWindow.close() }
    let workspace = controller.workspace
    let session = AgentSession(worktreeID: workspace.addWorktree(try folder("from")).id)
    workspace.sessions.append(session)

    XCTAssertEqual(controller.moveRefusal(session), "Start the session to move it.")
    session.markHeldElsewhere(by: getpid())
    XCTAssertEqual(controller.moveRefusal(session), "Another process has this session open.")
  }
}
