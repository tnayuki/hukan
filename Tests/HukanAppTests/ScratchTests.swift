import XCTest

@testable import Hukan

/// Sessions started with no folder: each in a directory hukan makes (`Scratch`), listed under one
/// Scratch heading in every window — less what another window is showing — taken over by the
/// window that selects one, and removed with the last conversation in it.
final class ScratchTests: XCTestCase {
  private var made: [URL] = []

  override func tearDownWithError() throws {
    // A window closing hands its scratch to any window still open — another test's, left open,
    // included — so what these made is taken back out of every window, not only their own.
    let paths = Set(made.map(\.path))
    for controller in WorkspaceWindowController.all {
      for repository in controller.workspace.repositories where paths.contains(repository.id) {
        controller.workspace.dropRepository(repository)
      }
    }
    for url in made {
      try? FileManager.default.removeItem(at: url)
      try? FileManager.default.removeItem(at: ClaudeSessionStore.directory(for: url))
    }
  }

  private func scratch() throws -> URL {
    let url = try Scratch.make()
    made.append(url)
    return url
  }

  @discardableResult
  private func writeTranscript(in directory: URL) throws -> UUID {
    let id = UUID()
    try FileManager.default.createDirectory(
      at: ClaudeSessionStore.directory(for: directory), withIntermediateDirectories: true)
    try #"{"type":"user","message":{"role":"user","content":"hi"}}"#.write(
      to: ClaudeSessionStore.transcriptURL(id: id, worktree: directory),
      atomically: true, encoding: .utf8)
    return id
  }

  private func window() throws -> (WorkspaceWindowController, NSWindow) {
    let controller = WorkspaceWindowController(workspace: Workspace())
    return (controller, try XCTUnwrap(controller.window))
  }

  /// A scratch session in a new directory of `workspace`'s, as New Scratch Session leaves one.
  private func scratchSession(in workspace: Workspace) throws -> AgentSession {
    let worktree = try workspace.makeScratch()
    made.append(worktree.url)
    let session = AgentSession(worktreeID: worktree.id)
    workspace.sessions.append(session)
    return session
  }

  func testOnlyItsOwnDirectoriesAreScratch() throws {
    let date = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-12-06T12:00:00Z"))
    let name = Scratch.name(on: date)
    XCTAssertTrue(Scratch.isName(name))
    XCTAssertTrue(name.hasPrefix("scratch-2026-12-0"), name)
    XCTAssertFalse(Scratch.isName("scratch-2026-12-06"))
    XCTAssertFalse(Scratch.isName("scratch-2026-12-06-ABCDEF"))
    XCTAssertFalse(Scratch.isName("notes"))

    XCTAssertTrue(Scratch.contains(Scratch.root.appendingPathComponent(name).path))
    // The right name in the wrong place, and the wrong name in the right place, are both not ours.
    XCTAssertFalse(Scratch.contains("/tmp/" + name))
    XCTAssertFalse(Scratch.contains(Scratch.root.appendingPathComponent("notes").path))
    XCTAssertFalse(Scratch.contains(Scratch.root.path))
  }

  func testEachSessionGetsANewEmptyDirectory() throws {
    let first = try scratch()
    let second = try scratch()
    XCTAssertNotEqual(first, second)
    XCTAssertTrue(Scratch.isEmpty(first))
    XCTAssertTrue(Scratch.contains(first.path))
    XCTAssertTrue(Set(Scratch.directories().map(\.path)).isSuperset(of: [first.path, second.path]))
  }

  /// No heading of its own, no group, no Open Recent: the directory is Scratch's.
  func testAScratchDirectoryIsNoRepositoryOfTheRails() throws {
    let workspace = Workspace()
    let worktree = try workspace.makeScratch()
    made.append(worktree.url)

    XCTAssertTrue(worktree.repository.isScratch)
    XCTAssertEqual(worktree.repositoryName, "Scratch")
    XCTAssertTrue(workspace.topLevelOrder.isEmpty)
    let id = worktree.repositoryID
    XCTAssertFalse(workspace.moveRailRepository(id, to: nil, at: 0))
    workspace.closeRepository(id)
    XCTAssertFalse(RecentRepositories.shared.paths.contains(id))
  }

  /// Every window lists every window's scratch sessions, except the one another window is showing
  /// — a session is on screen in one window at most.
  func testAnotherWindowsScratchIsListedLessTheOneItIsShowing() throws {
    let (holder, holderWindow) = try window()
    defer { holderWindow.close() }
    let (other, otherWindow) = try window()
    defer { otherWindow.close() }
    let shown = try scratchSession(in: holder.workspace)
    let resting = try scratchSession(in: holder.workspace)
    // The first directory added is selected, and with it the newest session there is shown.
    holder.workspace.selectedWorktreeID = nil

    XCTAssertEqual(
      Set(other.scratchElsewhere().map(\.entry.session.id)), [shown.id, resting.id])

    // Shown with no session picked: the window shows the newest in the selected checkout.
    holder.workspace.selectedWorktreeID = shown.worktreeID
    holder.workspace.selectedSessionID = nil
    XCTAssertEqual(other.scratchElsewhere().map(\.entry.session.id), [resting.id])

    holder.workspace.selectedSessionID = shown.id
    XCTAssertEqual(other.scratchElsewhere().map(\.entry.session.id), [resting.id])
    // A window does not list its own as another's.
    XCTAssertTrue(holder.scratchElsewhere().isEmpty)
  }

  /// Selecting another window's scratch session takes it over, directory and all.
  func testTakingAScratchSessionMovesItHere() throws {
    let (holder, holderWindow) = try window()
    defer { holderWindow.close() }
    let (taker, takerWindow) = try window()
    defer { takerWindow.close() }
    let session = try scratchSession(in: holder.workspace)
    let directory = try XCTUnwrap(holder.workspace.worktree(id: session.worktreeID)?.repositoryID)

    XCTAssertTrue(taker.takeScratchSession(session))

    XCTAssertTrue(taker.workspace.session(id: session.id) === session)
    XCTAssertNil(holder.workspace.session(id: session.id))
    XCTAssertTrue(taker.workspace.repositories.contains { $0.id == directory })
    XCTAssertFalse(holder.workspace.repositories.contains { $0.id == directory })
    XCTAssertTrue(taker.scratchElsewhere().isEmpty)
    XCTAssertEqual(holder.scratchElsewhere().map(\.entry.session.id), [session.id])
  }

  /// Deleting the last conversation in a scratch directory takes the directory, files and all.
  func testDeletingTheLastSessionRemovesItsDirectory() throws {
    let workspace = Workspace()
    let worktree = try workspace.makeScratch()
    made.append(worktree.url)
    try "draft\n".write(
      to: worktree.url.appendingPathComponent("notes.md"), atomically: true, encoding: .utf8)
    let session = AgentSession(id: try writeTranscript(in: worktree.url), worktreeID: worktree.id)
    workspace.sessions = [session]

    XCTAssertTrue(workspace.deleteSession(session))

    XCTAssertFalse(FileManager.default.fileExists(atPath: worktree.url.path))
    XCTAssertTrue(workspace.repositories.isEmpty)
  }

  /// A directory another conversation is still filed under stays on disk, for the next window to
  /// pick up, though the window had no row for that conversation.
  func testDeletingKeepsADirectoryAnotherConversationIsIn() throws {
    let workspace = Workspace()
    let worktree = try workspace.makeScratch()
    let url = worktree.url
    made.append(url)
    let session = AgentSession(id: try writeTranscript(in: url), worktreeID: worktree.id)
    try writeTranscript(in: url)
    workspace.sessions = [session]

    XCTAssertTrue(workspace.deleteSession(session))

    XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
  }

  /// The directory leaves the window with the row, not when the engine is gone: a window closed in
  /// between would otherwise hand it to another window, where nothing would remove it.
  func testTheDirectoryLeavesTheWindowWithTheRow() throws {
    let workspace = Workspace()
    let worktree = try workspace.makeScratch()
    made.append(worktree.url)
    let session = AgentSession(worktreeID: worktree.id)
    workspace.sessions = [session]

    XCTAssertTrue(workspace.deleteSession(session))

    XCTAssertTrue(workspace.repositories.isEmpty)
  }

  /// A fork stands in its source's directory, and a directory changes windows whole — so while
  /// one of them is on screen in a window, neither is offered to another.
  func testASessionSharingTheShownDirectoryIsNotOfferedElsewhere() throws {
    let (holder, holderWindow) = try window()
    defer { holderWindow.close() }
    let (other, otherWindow) = try window()
    defer { otherWindow.close() }
    let shown = try scratchSession(in: holder.workspace)
    let fork = AgentSession(worktreeID: shown.worktreeID)
    holder.workspace.sessions.append(fork)

    holder.workspace.selectedWorktreeID = shown.worktreeID
    holder.workspace.selectedSessionID = shown.id

    XCTAssertTrue(other.scratchElsewhere().isEmpty)
  }

  /// A directory a window holds with no conversation in it — restored after a session that was
  /// never sent — leaves the window, but its files stay on disk: only an empty one is removed.
  func testAHeldDirectoryWithFilesButNoConversationIsKeptOnDisk() throws {
    let (controller, controllerWindow) = try window()
    defer { controllerWindow.close() }
    let withFiles = try scratch()
    try "draft\n".write(
      to: withFiles.appendingPathComponent("notes.md"), atomically: true, encoding: .utf8)
    let empty = try scratch()
    controller.workspace.addWorktree(withFiles)
    controller.workspace.addWorktree(empty)

    WorkspaceWindowController.adoptUnheldScratch(into: controller)

    XCTAssertTrue(FileManager.default.fileExists(atPath: withFiles.path))
    XCTAssertFalse(FileManager.default.fileExists(atPath: empty.path))
    XCTAssertTrue(controller.workspace.repositories.isEmpty)
  }

  /// A directory no window holds comes back on one when a conversation is in it, goes when it is
  /// empty, and is left alone when it holds files but no conversation.
  func testUnheldScratchIsPickedUpOrCleared() throws {
    let (controller, controllerWindow) = try window()
    defer { controllerWindow.close() }
    let kept = try scratch()
    let id = try writeTranscript(in: kept)
    let empty = try scratch()
    let filesOnly = try scratch()
    try "draft\n".write(
      to: filesOnly.appendingPathComponent("notes.md"), atomically: true, encoding: .utf8)

    WorkspaceWindowController.adoptUnheldScratch(into: controller)

    XCTAssertTrue(controller.workspace.repositories.contains { $0.id == kept.path })
    XCTAssertNotNil(controller.workspace.session(id: id))
    XCTAssertFalse(FileManager.default.fileExists(atPath: empty.path))
    XCTAssertTrue(FileManager.default.fileExists(atPath: filesOnly.path))
    XCTAssertFalse(controller.workspace.repositories.contains { $0.id == filesOnly.path })
  }

  /// Whichever deleted session's engine leaves a directory last removes it — not the one whose row
  /// went last, whose engine may be out first, leaving the other's transcript behind it.
  func testTheLastEngineOutRemovesTheDirectory() throws {
    let workspace = Workspace()
    let worktree = try workspace.makeScratch()
    let url = worktree.url
    made.append(url)
    try "draft\n".write(
      to: url.appendingPathComponent("notes.md"), atomically: true, encoding: .utf8)
    let slow = try writeTranscript(in: url)
    let session = AgentSession(id: try writeTranscript(in: url), worktreeID: worktree.id)
    workspace.sessions = [session]
    // A session deleted earlier whose engine has not exited yet.
    Scratch.beginDeletion(in: url)

    XCTAssertTrue(workspace.deleteSession(session))
    XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))

    XCTAssertTrue(ClaudeSessionStore.delete(id: slow, worktree: url))
    Workspace.finishScratchDeletion(in: url, heldBy: workspace)
    XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
  }

  /// A transcript store that cannot be read keeps the directory: a failed listing is no proof that
  /// no conversation is left, and what it decides is a removal, files and all.
  func testAnUnreadableStoreCountsAsHoldingAConversation() throws {
    let url = try scratch()
    let store = ClaudeSessionStore.directory(for: url)
    XCTAssertFalse(Scratch.hasTranscripts(url))
    try FileManager.default.createDirectory(at: store, withIntermediateDirectories: true)
    XCTAssertFalse(Scratch.hasTranscripts(url))
    try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: store.path)
    defer {
      try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: store.path)
    }

    XCTAssertTrue(Scratch.hasTranscripts(url))
  }

  /// A window opening while a deleted session's engine is still leaving its directory does not
  /// take the directory for one nobody holds: its transcript is on the way out.
  func testADirectoryBeingDeletedIsNotPickedUp() throws {
    let (controller, controllerWindow) = try window()
    defer { controllerWindow.close() }
    let url = try scratch()
    try writeTranscript(in: url)
    Scratch.beginDeletion(in: url)
    defer { _ = Scratch.endDeletion(in: url) }

    WorkspaceWindowController.adoptUnheldScratch(into: controller)

    XCTAssertFalse(controller.workspace.repositories.contains { $0.id == url.path })
  }

  /// Another window's row is copied from as one of this window's is: copying only reads.
  func testAnotherWindowsScratchRowCopiesItsTranscriptPath() throws {
    let (holder, holderWindow) = try window()
    defer { holderWindow.close() }
    let (other, otherWindow) = try window()
    defer { otherWindow.close() }
    let session = try scratchSession(in: holder.workspace)
    let url = try XCTUnwrap(holder.workspace.worktree(id: session.worktreeID)?.url)
    // Not the one the holder is showing, which is on no other rail.
    holder.workspace.selectedWorktreeID = nil

    XCTAssertEqual(
      other.railForTesting.transcriptPaths(of: [session]),
      [ClaudeSessionStore.transcriptURL(id: session.id, worktree: url).path])
    XCTAssertNil(other.workspace.session(id: session.id))
  }

  /// The one a closing window was showing is on no other rail, so the heir draws it on taking it.
  func testAHandedOverSessionIsOnTheHeirsRail() throws {
    let (closing, closingWindow) = try window()
    let (_, otherWindow) = try window()
    defer { otherWindow.close() }
    let session = try scratchSession(in: closing.workspace)
    closing.workspace.selectedWorktreeID = session.worktreeID
    closing.workspace.selectedSessionID = session.id

    closingWindow.close()

    let heir = try XCTUnwrap(holder(of: session))
    XCTAssertTrue(heir.railForTesting.showsScratch)
  }

  /// The window a session is in now. The heir is whichever window is still open, and another
  /// test's may be — so the tests ask which one took it rather than assuming their own did.
  private func holder(of session: AgentSession) -> WorkspaceWindowController? {
    WorkspaceWindowController.all.first { $0.workspace.session(id: session.id) === session }
  }

  /// A closing window's scratch sessions go on, in another window.
  func testAClosingWindowHandsItsScratchOn() throws {
    let (closing, closingWindow) = try window()
    let (_, otherWindow) = try window()
    defer { otherWindow.close() }
    let session = try scratchSession(in: closing.workspace)

    closingWindow.close()

    let heir = holder(of: session)
    XCTAssertNotNil(heir)
    XCTAssertFalse(heir === closing)
  }
}
