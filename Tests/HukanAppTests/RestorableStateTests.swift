import XCTest

@testable import Hukan

/// Round-trips `Workspace.encodeState`/`decodeState` through a real keyed archiver, the way
/// AppKit's restorable state machinery drives them. The per-session model roster is the fragile
/// part. Pin both the current round trip and the parallel arrays older windows stored.
final class RestorableStateTests: XCTestCase {
  private func roundTrip(_ workspace: Workspace) throws -> Workspace {
    let archiver = NSKeyedArchiver(requiringSecureCoding: true)
    workspace.encodeState(to: archiver)
    archiver.finishEncoding()
    let restored = Workspace()
    restored.decodeState(from: try NSKeyedUnarchiver(forReadingFrom: archiver.encodedData))
    return restored
  }

  func testGroupsMembershipOrderAndFoldsRoundTrip() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let firstURL = directory.appendingPathComponent("first")
    let secondURL = directory.appendingPathComponent("second")
    try FileManager.default.createDirectory(at: firstURL, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: secondURL, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let workspace = Workspace()
    // Ids rather than worktrees: a worktree's repository is unowned, and closing frees it.
    let first = workspace.addWorktree(firstURL).repositoryID
    let second = workspace.addWorktree(secondURL).repositoryID
    let group = workspace.createGroup(name: "Customer")
    let empty = workspace.createGroup(name: "Empty")
    workspace.moveRailRepository(first, to: group, at: 0)
    workspace.moveRailRepository(second, to: group, at: 1)
    workspace.closeRepository(first)
    workspace.moveRailGroup(empty, at: 0)
    workspace.collapsedGroups = [group, empty]
    let loose = workspace.addWorktree(directory).repositoryID
    let restored = try roundTrip(workspace)
    XCTAssertEqual(restored.groups, workspace.groups)
    XCTAssertEqual(restored.collapsedGroups, [group, empty])
    XCTAssertEqual(restored.topLevelOrder, ["g:" + empty, "g:" + group, "r:" + loose])
    XCTAssertEqual(restored.groupID(for: first), group)
    XCTAssertEqual(restored.groups[0].repositoryIDs, [first, second])
    XCTAssertEqual(try roundTrip(restored).groups, workspace.groups)
    restored.addWorktree(firstURL)
    XCTAssertEqual(restored.groupID(for: first), group)
    for path in workspace.repositories.map(\.id) { workspace.closeRepository(path) }
    for path in restored.repositories.map(\.id) { restored.closeRepository(path) }
  }

  /// A stand-in for what discovery rebuilds after decode: a fresh session carrying only its id,
  /// handed to `applyRestoredPrefs` the way `discoverSessions` hands every rebuilt one.
  private func revived(_ id: UUID, by workspace: Workspace) -> AgentSession {
    let session = AgentSession(id: id, worktreeID: UUID(), isDetached: true)
    workspace.applyRestoredPrefs(to: session)
    return session
  }

  private func model(_ value: String, name: String? = nil, resolved: String? = nil) -> AgentModel {
    AgentModel(value: value, displayName: name ?? value, resolvedModel: resolved ?? value)
  }

  /// Archiving is a decision of yours with no owner on disk, so it is the one piece of the rail's
  /// state that has to survive a restart intact — and the one that must not quietly grow forever.
  /// The hand folds are the window's like the widths, and an absent key — a window saved before
  /// they were — reads as nothing folded, which is how every column starts.
  func testColumnFoldsRoundTripAndDefaultToOpen() throws {
    let workspace = Workspace()
    XCTAssertEqual(try roundTrip(workspace).columnFolds, Workspace.ColumnFolds())
    workspace.columnFolds = .init(rail: true, filesPanel: false, history: true)
    XCTAssertEqual(try roundTrip(workspace).columnFolds, workspace.columnFolds)
  }

  func testRosterRoundTripsPerSession() throws {
    let workspace = Workspace()
    let first = AgentSession(worktreeID: UUID())
    first.seedModels([
      model("default", name: "Default (recommended)", resolved: "claude-sonnet-5"),
      model("claude-fable-5[1m]", name: "Fable 1M"),
    ])
    let second = AgentSession(worktreeID: UUID())
    second.seedModels([model("opus", name: "Opus", resolved: "claude-opus-4-8")])
    let blank = AgentSession(worktreeID: UUID())
    workspace.sessions = [first, second, blank]

    let restored = try roundTrip(workspace)

    // Each session gets its own list back, not a shared or borrowed one.
    XCTAssertEqual(
      revived(first.id, by: restored).availableModels.map(\.value),
      ["default", "claude-fable-5[1m]"])
    let secondModels = revived(second.id, by: restored).availableModels
    XCTAssertEqual(secondModels.map(\.displayName), ["Opus"])
    XCTAssertEqual(secondModels.map(\.resolvedModel), ["claude-opus-4-8"])
    // A session that never connected stored nothing, and seeds nothing back.
    XCTAssertTrue(revived(blank.id, by: restored).availableModels.isEmpty)
    // A stale id — a session gone from disk between runs — is simply ignored.
    XCTAssertTrue(revived(UUID(), by: restored).availableModels.isEmpty)
  }

  func testRestoredEffortsBelongToOneSessionAndOneModel() throws {
    let workspace = Workspace()
    let first = AgentSession(worktreeID: UUID(), engine: .codex)
    let second = AgentSession(worktreeID: UUID(), engine: .codex)
    func entry(_ value: String, _ efforts: [String]) -> AgentModel {
      AgentModel(value: value, displayName: value, resolvedModel: value, supportedEfforts: efforts)
    }
    first.seedModels([
      entry("one", ["medium", "high"]), entry("two", ["low", "high"]),
      entry("three", ["low"]), entry("fixed", []),
    ])
    first.reportedModel = "one"
    second.seedModels([entry("one", ["low"])])
    second.reportedModel = "one"
    workspace.sessions = [first, second]
    let restored = try roundTrip(workspace)

    func row(_ source: AgentSession, model: String = "default") -> AgentSession {
      let session = AgentSession(
        id: source.id, worktreeID: source.worktreeID, isDetached: true, engine: .codex)
      session.model = model
      restored.applyRestoredPrefs(to: session)
      return session
    }
    let session = row(first)
    XCTAssertEqual(session.availableModels, first.availableModels)
    XCTAssertEqual(session.model, "default")
    XCTAssertEqual(session.currentModel, "one")
    XCTAssertEqual(session.codexEffortChoices, ["medium", "high"])
    XCTAssertEqual(row(second).codexEffortChoices, ["low"])
    // The note may be newer than the window's last snapshot.
    XCTAssertEqual(row(first, model: "two").codexEffortChoices, ["low", "high"])
    session.setEffort("high")
    session.setModel("two")
    XCTAssertEqual(session.effort, "high")
    // A resume reply for the earlier selection can arrive after the pick.
    session.reportedModel = "three"
    XCTAssertEqual(session.currentModel, "two")
    XCTAssertEqual(session.codexEffortChoices, ["low", "high"])
    session.setModel("three")
    XCTAssertEqual(session.effort, "default")
    session.setEffort("low")
    session.setModel("fixed")
    XCTAssertEqual(session.effort, "default")
    XCTAssertFalse(CodexCommand.effort.available(in: session))
  }

  func testLegacyRosterKeepsAnExplicitEffortUntilSupportIsKnown() throws {
    let row = AgentSession(worktreeID: UUID(), isDetached: true, engine: .codex)
    row.model = "one"
    row.effort = "high"
    let archiver = NSKeyedArchiver(requiringSecureCoding: true)
    archiver.encode([row.id.uuidString] as NSArray, forKey: "roster.ids")
    archiver.encode([["one", "two"] as NSArray] as NSArray, forKey: "roster.values")
    archiver.finishEncoding()
    let workspace = Workspace()
    workspace.decodeState(from: try NSKeyedUnarchiver(forReadingFrom: archiver.encodedData))
    workspace.applyRestoredPrefs(to: row)
    XCTAssertEqual(row.availableModels.map(\.value), ["one", "two"])
    XCTAssertNil(row.supportedEfforts(for: "one"))
    XCTAssertEqual(row.codexEffortChoices, ["high"])
    XCTAssertTrue(CodexCommand.effort.available(in: row))
    row.setModel("two")
    XCTAssertEqual(row.effort, "high")
    row.setEffort("default")
    XCTAssertFalse(CodexCommand.effort.available(in: row))
  }

  func testBrowserTabsRoundTripWithTheirState() throws {
    let worktree = UUID()
    let tabs = [
      BrowserTabState(
        deskID: worktree, url: "https://github.com/tnayuki/hukan/pull/12",
        title: "Pull Request #12", interactionState: Data([0, 255, 7]), tabID: UUID()),
      BrowserTabState(
        deskID: worktree, url: "https://example.com", title: "", interactionState: nil),
    ]
    let archiver = NSKeyedArchiver(requiringSecureCoding: true)
    Workspace().encodeState(to: archiver, browserTabs: tabs)
    archiver.finishEncoding()
    let restored = Workspace()
    restored.decodeState(from: try NSKeyedUnarchiver(forReadingFrom: archiver.encodedData))
    XCTAssertEqual(restored.takeRestoredBrowserTabs(), tabs)
    XCTAssertTrue(restored.takeRestoredBrowserTabs().isEmpty, "taken once")
  }

  func testMachineTabsRoundTripWithTheirIDAndWhetherTheyWereStopped() throws {
    let desk = UUID()
    let tabs = [
      MachineTabState(
        tabID: UUID(), deskID: desk, machineID: UUID().uuidString, name: "a", title: "macOS",
        stopped: true),
      MachineTabState(
        tabID: UUID(), deskID: desk, machineID: UUID().uuidString, name: "b", title: "Windows"),
    ]
    let archiver = NSKeyedArchiver(requiringSecureCoding: true)
    Workspace().encodeState(to: archiver, machineTabs: tabs)
    archiver.finishEncoding()
    let restored = Workspace()
    restored.decodeState(from: try NSKeyedUnarchiver(forReadingFrom: archiver.encodedData))
    XCTAssertEqual(restored.takeRestoredMachineTabs(), tabs)
  }

  func testTerminalsRoundTripByWorktreeWithDirectoryAndSession() throws {
    let workspace = Workspace()
    let worktreeA = UUID()
    let worktreeB = UUID()
    let tmp = URL(fileURLWithPath: NSTemporaryDirectory())
    // An unspawned terminal carrying restored scrollback stands in for one saved and not yet
    // re-shown: `scrollbackText()` passes its text straight through, no live shell needed.
    let first = TerminalSession(
      deskID: worktreeA, cwd: tmp, restoredScrollback: "line one\nline two")
    let second = TerminalSession(deskID: worktreeB, cwd: tmp)
    workspace.terminals = [first, second]

    let restored = try roundTrip(workspace)
    let pending = restored.takeRestoredTerminals()

    XCTAssertEqual(pending.count, 2)
    XCTAssertEqual(pending[0].deskID, worktreeA)
    // Directory and session id round-trip, so a restored terminal reopens where it was and picks
    // its history back up.
    XCTAssertEqual(pending[0].directory, tmp.path)
    XCTAssertEqual(pending[0].sessionID, first.sessionID)
    XCTAssertEqual(pending[0].scrollback, "line one\nline two")
    XCTAssertEqual(pending[1].deskID, worktreeB)
    XCTAssertEqual(pending[1].sessionID, second.sessionID)
    XCTAssertEqual(pending[1].scrollback, "", "an empty terminal saves no scrollback")
    // Taking the list empties it — the controller materializes once.
    XCTAssertTrue(restored.takeRestoredTerminals().isEmpty)
  }

  /// The strip's order rides with the tabs: the terminals are saved in the order handed in —
  /// the desk's, not the model's — and the rows naming each restorable tab's kind come back as
  /// they went, so a dragged terminal or web tab does not spring back on relaunch.
  func testTheStripOrderRoundTripsWithTheTerminalsInIt() throws {
    let workspace = Workspace()
    let worktree = UUID()
    let tmp = URL(fileURLWithPath: NSTemporaryDirectory())
    let first = TerminalSession(deskID: worktree, cwd: tmp)
    let second = TerminalSession(deskID: worktree, cwd: tmp)
    workspace.terminals = [first, second]
    let order: [Workspace.RestoredTabOrder] = [
      .init(deskID: worktree, kind: .terminal), .init(deskID: worktree, kind: .browser),
      .init(deskID: worktree, kind: .terminal),
    ]

    let archiver = NSKeyedArchiver(requiringSecureCoding: true)
    workspace.encodeState(to: archiver, terminals: [second, first], tabOrder: order)
    archiver.finishEncoding()
    let restored = Workspace()
    restored.decodeState(from: try NSKeyedUnarchiver(forReadingFrom: archiver.encodedData))

    XCTAssertEqual(
      restored.takeRestoredTerminals().map(\.sessionID), [second.sessionID, first.sessionID],
      "the terminals are saved in the order given, which is the strip's")
    XCTAssertEqual(restored.takeRestoredTabOrder(), order)
    XCTAssertTrue(restored.takeRestoredTabOrder().isEmpty, "taken once")
  }

  /// File and commit tabs ride across as what identifies them — a worktree and a path, an oid —
  /// and nothing else: there is no copy of a buffer's text here, which is what the unsaved-edit
  /// prompt at close is for.
  func testFileAndCommitTabsRoundTripByWorktree() throws {
    let worktree = UUID()
    let other = UUID()
    let files = [
      FileTabState(deskID: worktree, worktreeID: worktree, path: "Sources/Model.swift"),
      FileTabState(deskID: other, worktreeID: other, path: "README.md"),
    ]
    let commits = [CommitTabState(deskID: worktree, oid: String(repeating: "a", count: 40))]

    let archiver = NSKeyedArchiver(requiringSecureCoding: true)
    Workspace().encodeState(to: archiver, fileTabs: files, commitTabs: commits)
    archiver.finishEncoding()
    let restored = Workspace()
    restored.decodeState(from: try NSKeyedUnarchiver(forReadingFrom: archiver.encodedData))

    XCTAssertEqual(restored.takeRestoredFileTabs(), files)
    XCTAssertTrue(restored.takeRestoredFileTabs().isEmpty, "taken once")
    XCTAssertEqual(restored.takeRestoredCommitTabs(), commits)
  }

  /// The strip order spans all four kinds now, and the tab that was showing is a place in it —
  /// carried with the worktree it is a place in, since that is the one strip it means anything
  /// against. One per worktree, not one per window: the desk shows a tab per strip, and a
  /// worktree the window does not open on is exactly the one nothing else would put right.
  func testEveryWorktreesSelectedTabRoundTripsAsAPlaceInItsStrip() throws {
    let workspace = Workspace()
    let worktree = UUID()
    let other = UUID()
    workspace.selectedWorktreeID = worktree
    let order: [Workspace.RestoredTabOrder] = [
      .init(deskID: worktree, kind: .file), .init(deskID: worktree, kind: .commit),
      .init(deskID: worktree, kind: .browser),
    ]

    let archiver = NSKeyedArchiver(requiringSecureCoding: true)
    workspace.encodeState(
      to: archiver, tabOrder: order, selectedTabIndexes: [worktree: 1, other: 0])
    archiver.finishEncoding()
    let restored = Workspace()
    restored.decodeState(from: try NSKeyedUnarchiver(forReadingFrom: archiver.encodedData))

    XCTAssertEqual(restored.takeRestoredTabOrder(), order)
    XCTAssertEqual(restored.takeRestoredTabSelection(), [worktree: 1, other: 0])
    XCTAssertTrue(restored.takeRestoredTabSelection().isEmpty, "taken once")
  }

  /// An empty desk saves no selection, and a restored one must not be handed a place in a strip
  /// that has no tabs on it.
  func testAnEmptyDeskRestoresNoSelection() throws {
    let workspace = Workspace()
    workspace.selectedWorktreeID = UUID()
    let archiver = NSKeyedArchiver(requiringSecureCoding: true)
    workspace.encodeState(to: archiver)
    archiver.finishEncoding()
    let restored = Workspace()
    restored.decodeState(from: try NSKeyedUnarchiver(forReadingFrom: archiver.encodedData))

    XCTAssertTrue(restored.pendingRestoredTabSelection.isEmpty)
  }

  func testRosterShortFieldsFallBackToValue() throws {
    // Hand-built archive with the display-name and resolved arrays truncated, the way a partial
    // or older archive would read. The raw keys here are the on-disk format, pinned on purpose.
    let id = UUID()
    let archiver = NSKeyedArchiver(requiringSecureCoding: true)
    archiver.encode([id.uuidString] as NSArray, forKey: "roster.ids")
    archiver.encode([["default", "opus"] as NSArray] as NSArray, forKey: "roster.values")
    archiver.encode([["Default"] as NSArray] as NSArray, forKey: "roster.names")
    archiver.encode([[] as NSArray] as NSArray, forKey: "roster.resolved")
    archiver.finishEncoding()

    let workspace = Workspace()
    workspace.decodeState(from: try NSKeyedUnarchiver(forReadingFrom: archiver.encodedData))

    let models = revived(id, by: workspace).availableModels
    XCTAssertEqual(models.map(\.value), ["default", "opus"])
    // Missing tail entries fall back to the value string rather than misaligning the rest.
    XCTAssertEqual(models.map(\.displayName), ["Default", "opus"])
    XCTAssertEqual(models.map(\.resolvedModel), ["default", "opus"])
  }

  func testRosterIDWithoutValueListIsSkipped() throws {
    let kept = UUID()
    let orphan = UUID()
    let archiver = NSKeyedArchiver(requiringSecureCoding: true)
    archiver.encode([kept.uuidString, orphan.uuidString] as NSArray, forKey: "roster.ids")
    archiver.encode([["default"] as NSArray] as NSArray, forKey: "roster.values")
    archiver.finishEncoding()

    let workspace = Workspace()
    workspace.decodeState(from: try NSKeyedUnarchiver(forReadingFrom: archiver.encodedData))

    // Only the first id brought a value list; the orphan decodes to nothing, not a crash and
    // not its neighbour's list.
    XCTAssertEqual(revived(kept, by: workspace).availableModels.map(\.value), ["default"])
    XCTAssertTrue(revived(orphan, by: workspace).availableModels.isEmpty)
  }

  func testSeedModelsNeverOverwritesAnExistingRoster() {
    let session = AgentSession(worktreeID: UUID())
    session.seedModels([model("opus")])
    session.seedModels([model("haiku")])
    XCTAssertEqual(session.availableModels.map(\.value), ["opus"])
  }
}
