import XCTest

@testable import Hukan

/// The session notes (`SessionNotesStore`): what a session's row says about it outlives the
/// repository closing, the window, and a launch that restores nothing — and what older window
/// state held is carried over once.
final class SessionNotesTests: XCTestCase {
  private var directory: URL!

  /// Set `notes` outright, as a caller that had seen nothing before would.
  private func put(_ notes: [UUID: SessionNote], _ repository: String, in store: SessionNotesStore)
  {
    store.update(notes.mapValues { (SessionNote(), $0) }, inRepository: repository)
  }

  override func setUpWithError() throws {
    directory = FileManager.default.temporaryDirectory
      .appendingPathComponent("hukan-notes-\(UUID().uuidString)")
  }

  override func tearDownWithError() throws {
    try? FileManager.default.removeItem(at: directory)
  }

  /// A workspace holding one repository at `path`, with its notes in `store`.
  private func workspace(_ path: String = "/repo/main", store: SessionNotesStore) -> (
    Workspace, Worktree
  ) {
    let repository = Repository(id: path)
    let main = Worktree(url: URL(fileURLWithPath: path), branch: "main", repository: repository)
    repository.worktrees = [main]
    let workspace = Workspace()
    workspace.notes = store
    workspace.transcriptExists = { _ in true }
    workspace.repositories = [repository]
    return (workspace, main)
  }

  /// A session rebuilt by discovery in another process: a fresh store reading the same directory.
  private func rediscover(_ id: UUID, path: String = "/repo/main", mtime: Date = .distantPast)
    -> (Workspace, AgentSession)
  {
    let (workspace, main) = workspace(path, store: SessionNotesStore(directory: directory))
    let session = AgentSession(id: id, worktreeID: main.id, isDetached: true)
    workspace.applyNote(to: session, inRepository: path, fallback: mtime)
    workspace.sessions = [session]
    return (workspace, session)
  }

  func testEverythingANoteHoldsComesBackInANewProcessWithNoWindowState() {
    let (workspace, main) = workspace(store: SessionNotesStore(directory: directory))
    let parent = AgentSession(worktreeID: main.id)
    let session = AgentSession(worktreeID: main.id)
    session.setTags(["JIRA: ABC-1", "PR: #2"])
    session.lastInstructedAt = Date(timeIntervalSinceReferenceDate: 800_000.25)
    session.origin = SessionOrigin(parentID: parent.id, name: "probe", detached: true)
    session.permissionMode = .bypassPermissions
    session.effort = "high"
    workspace.sessions = [parent, session]
    XCTAssertTrue(workspace.setArchived(true, for: [session]))
    workspace.saveNotes()

    let (restored, revived) = rediscover(session.id)
    XCTAssertEqual(revived.tags, ["JIRA: ABC-1", "PR: #2"])
    XCTAssertEqual(revived.lastInstructedAt, session.lastInstructedAt)
    XCTAssertEqual(
      revived.origin, SessionOrigin(parentID: parent.id, name: "probe", detached: true))
    XCTAssertEqual(revived.permissionMode, .bypassPermissions)
    XCTAssertEqual(revived.effort, "high")
    XCTAssertTrue(restored.archivedSessionIDs.contains(session.id))
  }

  func testAStoredStampOutranksTheTranscriptMtime() {
    let (workspace, main) = workspace(store: SessionNotesStore(directory: directory))
    let instructed = AgentSession(worktreeID: main.id)
    instructed.lastInstructedAt = Date(timeIntervalSinceReferenceDate: 800_000)
    workspace.sessions = [instructed]
    workspace.saveNotes()

    // Later than the real instruction, the way a quitting engine's `last-prompt` line leaves it.
    let mtime = Date(timeIntervalSinceReferenceDate: 900_000)
    XCTAssertEqual(
      rediscover(instructed.id, mtime: mtime).1.lastInstructedAt,
      Date(timeIntervalSinceReferenceDate: 800_000))
    // A session no window has seen — started in a terminal — seeds from its mtime.
    XCTAssertEqual(rediscover(UUID(), mtime: mtime).1.lastInstructedAt, mtime)
  }

  /// The bug this store exists for: the window could only write the sessions it held, so closing
  /// a repository dropped its tags and archive from the next save.
  func testClosingTheRepositoryKeepsItsNotesThroughAChangeStillWaitingToSave() {
    let (workspace, main) = workspace(store: SessionNotesStore(directory: directory))
    let session = AgentSession(worktreeID: main.id)
    workspace.sessions = [session]
    session.setTags(["PR: #9"])
    XCTAssertTrue(workspace.setArchived(true, for: [session]))
    // No explicit save: the change is queued for the next turn of the run loop, and the close
    // takes the sessions away before it runs.
    workspace.closeRepository("/repo/main")
    XCTAssertTrue(workspace.sessions.isEmpty)

    let (restored, revived) = rediscover(session.id)
    XCTAssertEqual(revived.tags, ["PR: #9"])
    XCTAssertTrue(restored.archivedSessionIDs.contains(session.id))
  }

  func testAChangeSavesOnItsOwnAtTheEndOfTheRunLoopTurn() {
    let (workspace, main) = workspace(store: SessionNotesStore(directory: directory))
    let session = AgentSession(worktreeID: main.id)
    workspace.sessions = [session]
    session.setTags(["JIRA: X-1"])
    RunLoop.main.run(until: Date().addingTimeInterval(0.05))
    XCTAssertEqual(rediscover(session.id).1.tags, ["JIRA: X-1"])

    // Taking the tags off is a change too, and an empty note drops the entry rather than keeping
    // a husk.
    session.setTags([])
    RunLoop.main.run(until: Date().addingTimeInterval(0.05))
    XCTAssertEqual(rediscover(session.id).1.tags, [])
  }

  func testEachRepositoryHasItsOwnFileAndLeavesTheOthersAlone() throws {
    let store = SessionNotesStore(directory: directory)
    let a = UUID()
    let b = UUID()
    put([a: SessionNote(tags: ["A: 1"])], "/repo/a", in: store)
    put([b: SessionNote(tags: ["B: 1"])], "/repo/b", in: store)
    // A window naming only `b` again leaves `a` where it was.
    put([b: SessionNote(tags: ["B: 2"])], "/repo/b", in: store)

    let files = try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted()
    XCTAssertEqual(files.count, 2)
    let reread = SessionNotesStore(directory: directory)
    XCTAssertEqual(reread.note(for: a, inRepository: "/repo/a")?.tags, ["A: 1"])
    XCTAssertEqual(reread.note(for: b, inRepository: "/repo/b")?.tags, ["B: 2"])
    XCTAssertNil(reread.note(for: a, inRepository: "/repo/b"))
  }

  func testDeletingASessionDropsItsNote() {
    let store = SessionNotesStore(directory: directory)
    let (workspace, main) = workspace(store: store)
    let session = AgentSession(worktreeID: main.id)
    session.setTags(["PR: #1"])
    workspace.sessions = [session]
    workspace.saveNotes()
    XCTAssertTrue(workspace.deleteSession(session))
    XCTAssertNil(
      SessionNotesStore(directory: directory).note(for: session.id, inRepository: "/repo/main"))
  }

  func testAPruneDropsOnlyWhatClaudeCodeNoLongerHasAndRunsOncePerRepository() {
    let store = SessionNotesStore(directory: directory)
    let live = UUID()
    let elsewhere = UUID()
    let gone = UUID()
    let note = SessionNote(tags: ["A: 1"])
    put([live: note, elsewhere: note, gone: note], "/repo/main", in: store)

    // `elsewhere` is not live — git failed to list its worktree, say — but its transcript is
    // still on disk, so its note stays.
    store.prune(repository: "/repo/main", keeping: [live]) { $0 == elsewhere }
    let reread = SessionNotesStore(directory: directory)
    XCTAssertNotNil(reread.note(for: live, inRepository: "/repo/main"))
    XCTAssertNotNil(reread.note(for: elsewhere, inRepository: "/repo/main"))
    XCTAssertNil(reread.note(for: gone, inRepository: "/repo/main"))

    store.prune(repository: "/repo/main", keeping: []) { _ in false }
    XCTAssertNotNil(
      SessionNotesStore(directory: directory).note(for: live, inRepository: "/repo/main"),
      "a second prune in the same run does nothing")
  }

  func testTheWindowStateNoLongerCarriesTheNotes() throws {
    let (workspace, main) = workspace(store: SessionNotesStore(directory: directory))
    let session = AgentSession(worktreeID: main.id)
    session.setTags(["PR: #1"])
    session.lastInstructedAt = Date()
    workspace.sessions = [session]
    XCTAssertTrue(workspace.setArchived(true, for: [session]))

    let archiver = NSKeyedArchiver(requiringSecureCoding: true)
    workspace.encodeState(to: archiver)
    archiver.finishEncoding()
    let state = try NSKeyedUnarchiver(forReadingFrom: archiver.encodedData)
    for key in [
      "rail.archivedSessions", "sessionPrefs.ids", "tags.ids", "origin.ids", "instructed.ids",
    ] {
      XCTAssertFalse(state.containsValue(forKey: key), key)
    }
  }

  /// A window state written before the store: its notes are imported once, wait unclaimed since
  /// the state never said which repository a session is from, and land in the right repository's
  /// file as discovery finds each session. The raw keys are pinned — renaming one would silently
  /// drop what the last version stored.
  func testAnOlderWindowStatesNotesAreImportedAndClaimedByDiscovery() throws {
    let tagged = UUID()
    let archived = UUID()
    let gone = UUID()
    let parent = UUID()
    let archiver = NSKeyedArchiver(requiringSecureCoding: true)
    archiver.encode(
      [archived, gone].map(\.uuidString) as NSArray, forKey: "rail.archivedSessions")
    archiver.encode([tagged.uuidString] as NSArray, forKey: "tags.ids")
    archiver.encode([["JIRA: OLD-1"] as NSArray] as NSArray, forKey: "tags.values")
    archiver.encode([tagged.uuidString] as NSArray, forKey: "instructed.ids")
    archiver.encode([NSNumber(value: 700_000.0)] as NSArray, forKey: "instructed.dates")
    archiver.encode([tagged.uuidString] as NSArray, forKey: "sessionPrefs.ids")
    archiver.encode(["bypassPermissions"] as NSArray, forKey: "sessionPrefs.modes")
    archiver.encode(["high"] as NSArray, forKey: "sessionPrefs.efforts")
    archiver.encode([""] as NSArray, forKey: "sessionPrefs.models")
    archiver.encode([tagged.uuidString] as NSArray, forKey: "origin.ids")
    archiver.encode([parent.uuidString] as NSArray, forKey: "origin.parents")
    archiver.encode(["probe"] as NSArray, forKey: "origin.names")
    archiver.encode(["1"] as NSArray, forKey: "origin.detached")
    archiver.encode([parent.uuidString] as NSArray, forKey: "origin.families")
    archiver.finishEncoding()

    let restoring = Workspace()
    restoring.notes = SessionNotesStore(directory: directory)
    // `gone`'s conversation is no longer on disk, so it is not worth importing.
    restoring.transcriptExists = { $0 != gone }
    restoring.decodeState(from: try NSKeyedUnarchiver(forReadingFrom: archiver.encodedData))

    // Another process, as the next launch would be: everything comes off disk.
    let (workspace, revived) = rediscover(tagged)
    XCTAssertEqual(revived.tags, ["JIRA: OLD-1"])
    XCTAssertEqual(revived.lastInstructedAt, Date(timeIntervalSinceReferenceDate: 700_000))
    XCTAssertEqual(revived.permissionMode, .bypassPermissions)
    XCTAssertEqual(revived.effort, "high")
    XCTAssertEqual(revived.origin, SessionOrigin(parentID: parent, name: "probe", detached: true))
    XCTAssertFalse(workspace.archivedSessionIDs.contains(tagged))
    XCTAssertTrue(rediscover(archived).0.archivedSessionIDs.contains(archived))

    // Claimed, so the notes are the repository's now and no longer wait in the unclaimed file.
    let store = SessionNotesStore(directory: directory)
    XCTAssertEqual(store.note(for: tagged, inRepository: "/repo/main")?.tags, ["JIRA: OLD-1"])
    XCTAssertNil(store.note(for: tagged, inRepository: "/repo/other"))
    XCTAssertNil(store.note(for: gone, inRepository: "/repo/main"))
  }

  func testAnImportNeverOverwritesWhatTheStoreAlreadySays() {
    let store = SessionNotesStore(directory: directory)
    let id = UUID()
    put([id: SessionNote(tags: ["NEW: 1"])], "/repo/main", in: store)
    store.importLegacy(
      [id: SessionNote(tags: ["OLD: 1"], archived: true)], exists: { _ in true })
    let note = SessionNotesStore(directory: directory).note(for: id, inRepository: "/repo/main")
    XCTAssertEqual(note?.tags, ["NEW: 1"])
    XCTAssertEqual(note?.archived, true, "a field the store lacked is filled from the import")
  }

  /// Claude Code's directory name folds every non-alphanumeric into a dash, so these two would
  /// share a file without the digest after it.
  func testRepositoriesWhoseNamesFoldTogetherKeepSeparateFiles() {
    let store = SessionNotesStore(directory: directory)
    let id = UUID()
    put([id: SessionNote(tags: ["A: 1"])], "/code/team/tools", in: store)
    put([id: SessionNote(tags: ["B: 1"])], "/code/team-tools", in: store)
    let reread = SessionNotesStore(directory: directory)
    XCTAssertEqual(reread.note(for: id, inRepository: "/code/team/tools")?.tags, ["A: 1"])
    XCTAssertEqual(reread.note(for: id, inRepository: "/code/team-tools")?.tags, ["B: 1"])
  }

  /// The same repository open in two windows: each holds its own sessions, and a save from one
  /// must not put back what the other just changed.
  func testTwoWindowsOnOneRepositoryEachWriteOnlyWhatTheyChanged() {
    let store = SessionNotesStore(directory: directory)
    let id = UUID()
    put(
      [id: SessionNote(instructedAt: Date(timeIntervalSinceReferenceDate: 1))], "/repo/main",
      in: store)
    func window() -> (Workspace, AgentSession) {
      let (workspace, main) = workspace(store: store)
      let session = AgentSession(id: id, worktreeID: main.id, isDetached: true)
      workspace.applyNote(to: session, inRepository: "/repo/main", fallback: .distantPast)
      workspace.sessions = [session]
      workspace.saveNotes()
      return (workspace, session)
    }
    let (first, inFirst) = window()
    let (second, inSecond) = window()

    inFirst.setTags(["PR: #1"])
    first.saveNotes()
    XCTAssertTrue(second.setArchived(true, for: [inSecond]))
    second.saveNotes()

    let note = SessionNotesStore(directory: directory).note(for: id, inRepository: "/repo/main")
    XCTAssertEqual(
      note?.tags, ["PR: #1"], "the second window's stale copy of the tags is not written")
    XCTAssertEqual(note?.archived, true)
  }

  /// A model picked for a session that has not run yet in this launch is still worth keeping.
  func testAPickedModelIsKeptBeforeTheEngineReportsOne() {
    let (workspace, main) = workspace(store: SessionNotesStore(directory: directory))
    let session = AgentSession(worktreeID: main.id)
    session.model = "opus"
    workspace.sessions = [session]
    workspace.saveNotes()
    XCTAssertNil(session.reportedModel)
    XCTAssertEqual(rediscover(session.id).1.model, "opus")
  }

  /// A repository moved to another window brings what was last saved for its sessions, so the
  /// window it lands in does not write every field it holds as an edit of its own.
  func testAMovedRepositoryCarriesWhatWasLastSaved() throws {
    let store = SessionNotesStore(directory: directory)
    let id = UUID()
    put([id: SessionNote(tags: ["OLD: 1"])], "/repo/main", in: store)
    let (source, main) = workspace(store: store)
    let session = AgentSession(id: id, worktreeID: main.id, isDetached: true)
    source.applyNote(to: session, inRepository: "/repo/main", fallback: .distantPast)
    source.sessions = [session]
    source.saveNotes()
    // Another window changes the tags behind this one's back.
    put([id: SessionNote(tags: ["NEW: 1"])], "/repo/main", in: store)

    let destination = Workspace()
    destination.notes = store
    XCTAssertTrue(destination.adoptRepository(try XCTUnwrap(source.detachRepository("/repo/main"))))
    destination.saveNotes()
    XCTAssertEqual(
      SessionNotesStore(directory: directory).note(for: id, inRepository: "/repo/main")?.tags,
      ["NEW: 1"])
  }
}
