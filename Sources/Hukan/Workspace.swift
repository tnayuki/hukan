import AppKit
import Foundation

/// A worktree git no longer lists, as a session that stood in it remembers it: where it was, and
/// the branch it had.
struct GoneWorktree: Equatable {
  let url: URL
  let branch: String?
}

/// One window is one Workspace, holding several worktrees.
final class Workspace {
  /// The open repositories, each owning the worktrees git enumerates for it. This is the one
  /// list; `worktrees` is a flattening of it, so the two can never fall out of step.
  var repositories: [Repository] = []
  var worktrees: [Worktree] { repositories.flatMap(\.worktrees) }
  var sessions: [AgentSession] = [] {
    didSet {
      // Rewired on every change rather than once per session, so a session adopted from another
      // window reports here from then on, not to the workspace it left.
      for session in sessions {
        session.onNoteChange = { [weak self] in self?.notesChanged() }
        session.isArchivedHere = { [weak self, weak session] in
          guard let self, let session else { return false }
          return self.archivedSessionIDs.contains(session.id)
        }
        session.onCodexThreadSwitched = { [weak self, weak session] in
          if let session { self?.fileArchive(session) }
        }
      }
      notesChanged()
    }
  }
  /// Where each session's notes are kept (`SessionNotesStore`). A property so a test can give a
  /// workspace a store of its own.
  var notes = SessionNotesStore.shared
  /// A save is queued for the end of this turn of the run loop (see `notesChanged`).
  var notesSavePending = false
  /// Whether Claude Code still has a conversation, which is what lets a note go. A property so a
  /// test's made-up sessions can say yes.
  var transcriptExists: (UUID) -> Bool = ClaudeSessionStore.transcriptExists
  var deleteCodexThread = CodexHistory.delete
  /// This window's terminals, each a tab on one session's desk. A desk shows
  /// `terminals(inDesk:)`; the array is the one store, so a terminal outlives tab switches.
  var terminals: [TerminalSession] = []

  /// Something arrived that the rail is showing — a session title read in the background,
  /// for instance. Set by the window that owns this workspace.
  var onSessionsChanged: (() -> Void)?

  /// A worktree's files moved on disk (an agent edit, a terminal command, an external editor)
  /// and the working set actually changed. Carries the worktree id so the window can refresh
  /// just that one's rail badge, and the file column too when it is the one on screen. Set by
  /// the window that owns this workspace.
  /// The worktree-relative paths the refresh observed moving, or nil when what open files are
  /// measured against moved — HEAD, the index — and everything a reader has open has to be
  /// re-read. An observation, not an echo of the FSEvents batch: see `refreshFiles`.
  var onWorktreeFilesChanged: ((UUID, Set<String>?) -> Void)?
  /// The worktree's index read again the directories an FSEvents batch touched, and these are
  /// they — nil for all of them, which is a batch that could not be placed or the index's first
  /// full walk landing. The files panel's tree reads the index, so this is what tells it which
  /// rows to draw again; everything else waits for git's answer on the hook above.
  var onWorktreePathsMoved: ((UUID, Set<String>?) -> Void)?

  // The four properties below are the class's own bookkeeping, but `private` is
  // file-scoped and their only other user is `WorkspaceSync.swift` — the extension that
  // does the watching and refreshing. Internal is the cost of that split, not an
  // invitation: nothing outside those two files should touch them.
  /// The filesystem watchers of one open worktree, keyed by worktree id — usually one over the
  /// worktree itself, and for a linked worktree a second over its git directory, which lives
  /// outside it (see `syncWatchers()`). Reconciled against the worktree list by `syncWatchers()`
  /// rather than started at each call site, so however a worktree arrives — opened, restored, or
  /// enumerated on focus — it ends up watched exactly once, the same way `worktrees` is just a
  /// flattening of `repositories`.
  var watchers: [UUID: [DirectoryWatcher]] = [:]

  /// The one watcher over Claude Code's own per-process registry (`~/.claude/sessions/`, a
  /// `<pid>.json` per live engine). A file appearing there for one of our session ids means
  /// another process took it — the acquire edge the per-holder exit watch cannot see, because we
  /// do not yet know the pid. The matching release edge is that pid's own `.exit`, watched by the
  /// session (see `AgentSession.markHeldElsewhere`): a crash leaves the file behind and fires no
  /// delete here, so the directory watch cannot be trusted for release.
  var sessionsRegistryWatcher: DirectoryWatcher?
  var codexDiscovery: CodexDiscovery?
  var incomingCodexThreads = Set<String>()
  /// Claude sessions another window is moving into a checkout of this one. The engine writes its
  /// registry record, and files the transcript, under the new directory some 10 ms before it
  /// answers the move, so this window can read either first — and would put up a second row for
  /// the session about to arrive, held by what is hukan's own engine.
  var incomingSessions = Set<UUID>()
  private var forkLifts: NSObjectProtocol?
  var onCodexAccountUsage: ((CodexUsage) -> Void)?
  /// XCTest supplies its own CLI fixture when exercising discovery.
  var codexReaderProcess: (() -> Process)? =
    ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil ? { Process() } : nil

  /// The watcher over Claude Code's transcript store, up only while a row taken off the registry
  /// is still nameless — see `syncTranscriptWatcher()`. Nothing else would ever name one: reading
  /// titles is discovery's job and discovery has already run, and a session hukan runs names
  /// itself from what you sent.
  var transcriptsWatcher: DirectoryWatcher?

  /// Worktrees with a `refreshFiles` git query in flight, and those that changed again while one
  /// was running. Together they collapse a storm of FSEvents into at most one query plus one
  /// queued rerun per worktree — see `refreshFiles`. Touched only on the main thread.
  var refreshInFlight: Set<UUID> = []
  var refreshPending: Set<UUID> = []
  /// The same pair for `loadFiles`, which had none — see the note there. And a third for the
  /// history's own paging, which reads nothing else and so needs no queued rerun: a page asked
  /// for while one is in flight is simply the next scroll's page.
  /// Handed out to each read as it starts, so a worktree can tell the older answer from the
  /// newer when two overlap — see `Worktree.readStamp`.
  var readSequence = 0
  var loadInFlight: Set<UUID> = []
  var loadPending: Set<UUID> = []
  var historyInFlight: Set<UUID> = []
  /// What moved while a query was in flight, so the rerun reports the union rather than only
  /// the batch that happened to arrive last. nil for a worktree whose changes could not be
  /// placed — the wholesale case, which cannot be narrowed by anything arriving after it.
  var pendingPaths: [UUID: Set<String>?] = [:]

  /// The paths FSEvents named, as paths within the worktree — and nil when any of them is not
  /// one at all, the batch that can be placed nowhere and so narrows nothing. Empty is a third
  /// answer and not the second: nothing to do.
  ///
  /// Git's own directory is dropped rather than reported. This is the worktree's stream, which
  /// is asked not to carry it (`syncWatchers`) — the repository has a stream of its own, and it
  /// is the only thing that speaks for it. What survives here is a guard, for the linked
  /// worktree's `.git` pointer file, which is a file and so cannot be excluded.
  static func relativePaths(_ paths: [String], under root: String) -> Set<String>? {
    // Both spellings of the worktree: the one we were handed, and the one the filesystem calls
    // canonical. FSEvents answers in canonical paths — `/private/var/…` where a URL built from
    // the worktree says `/var/…` — so a test against the given form alone matches nothing under
    // a temporary directory, and every event there reads as "could not be placed".
    let roots = Set([root, canonicalPath(root)].compactMap { $0 })
    var relative: Set<String> = []
    for path in paths {
      let standardized = URL(fileURLWithPath: path).standardizedFileURL.path
      guard let root = roots.first(where: { standardized.hasPrefix($0 + "/") }) else { return nil }
      let suffix = String(standardized.dropFirst(root.count + 1))
      guard !suffix.hasPrefix(".git/"), suffix != ".git" else { continue }
      relative.insert(suffix)
    }
    return relative
  }

  /// Whether a batch on the *repository's* stream is one the worktree has to be read again for.
  /// Conservative: a path that cannot be placed counts, since a batch nobody can read is not one
  /// to dismiss.
  static func gitDirectoryMoved(_ paths: [String], under gitDirectory: String) -> Bool {
    let roots = Set([gitDirectory, canonicalPath(gitDirectory)].compactMap { $0 })
    return paths.contains { path in
      let standardized = URL(fileURLWithPath: path).standardizedFileURL.path
      guard let root = roots.first(where: { standardized.hasPrefix($0 + "/") }) else { return true }
      return Git.movesTheWorkingSet(gitPath: String(standardized.dropFirst(root.count + 1)))
    }
  }

  /// Whether a batch on the *repository's* stream moved git's worktree registry — see
  /// `Git.movesTheWorktreeList`, which is the narrow question this asks of every path the one
  /// above dismissed as churn.
  ///
  /// A path that cannot be placed counts for nothing here, where it counts for the read above:
  /// that one is deciding whether something on screen has gone stale, and this one is deciding
  /// whether git has a different set of worktrees, which only git's own answer establishes.
  static func gitWorktreeListMoved(_ paths: [String], under gitDirectory: String) -> Bool {
    let roots = Set([gitDirectory, canonicalPath(gitDirectory)].compactMap { $0 })
    return paths.contains { path in
      let standardized = URL(fileURLWithPath: path).standardizedFileURL.path
      guard let root = roots.first(where: { standardized.hasPrefix($0 + "/") }) else {
        return false
      }
      return Git.movesTheWorktreeList(gitPath: String(standardized.dropFirst(root.count + 1)))
    }
  }

  /// What the filesystem calls this path, or nil if there is nothing there to ask about.
  ///
  /// `realpath` rather than `resolvingSymlinksInPath`, which answers a different question: it
  /// *strips* `/private` rather than following the link, so it hands back the very spelling that
  /// does not match what FSEvents said. Only ask for directories that still exist.
  static func canonicalPath(_ path: String) -> String? {
    var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
    guard realpath(path, &buffer) != nil else { return nil }
    return String(cString: buffer)
  }

  /// Two batches of changes, folded. Either being the wholesale case makes the pair wholesale:
  /// nothing arriving later can narrow "everything moved".
  static func union(_ first: Set<String>?, _ second: Set<String>?) -> Set<String>? {
    guard let first, let second else { return nil }
    return first.union(second)
  }

  var selectedWorktreeID: UUID?
  var selectedSessionID: UUID?

  /// Window-owned names and membership. Paths stay in a group when a repository closes; the
  /// rail resolves only the open ones, so reopening restores both membership and position.
  struct RailGroup: Equatable {
    let id: String
    var name: String
    var repositoryIDs: [String] = []
  }

  var groups: [RailGroup] = []
  /// The mixed top level, with `g:` group ids and `r:` repository paths. Old windows without
  /// this key inherit their repository order; newly opened loose repositories append to it.
  var railOrder: [String] = []
  var collapsedGroups: Set<String> = []
  /// The sessions whose side sessions the rail shows folded under them, by session id — folded by
  /// hand and only by hand, like every fold on the rail. View state, saved with the window.
  var collapsedFamilies: Set<String> = []

  /// A scratch directory is no heading of its own — its sessions are listed under the one Scratch
  /// heading (`scratchRail`) — so it has no place in this order and joins no group.
  var topLevelOrder: [String] {
    let loose = repositories.filter { !$0.isScratch && groupID(for: $0.id) == nil }
      .map { "r:" + $0.id }
    let valid = Set(groups.map { "g:" + $0.id } + loose)
    var seen = Set<String>()
    return (railOrder + loose + groups.map { "g:" + $0.id }).filter {
      valid.contains($0) && seen.insert($0).inserted
    }
  }

  var orderedGroups: [RailGroup] {
    topLevelOrder.compactMap { key in
      guard key.hasPrefix("g:") else { return nil }
      return groups.first { $0.id == String(key.dropFirst(2)) }
    }
  }

  func groupID(for repositoryID: String) -> String? {
    groups.first { $0.repositoryIDs.contains(repositoryID) }?.id
  }

  @discardableResult
  func createGroup(name: String = "Untitled Group") -> String {
    railOrder = topLevelOrder
    let id = UUID().uuidString
    let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
    groups.append(RailGroup(id: id, name: trimmed.isEmpty ? "Untitled Group" : trimmed))
    railOrder.append("g:" + id)
    return id
  }

  func renameGroup(_ id: String, name: String) {
    guard let index = groups.firstIndex(where: { $0.id == id }) else { return }
    let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
    if !trimmed.isEmpty { groups[index].name = trimmed }
  }

  func ungroup(_ id: String) {
    guard let group = groups.first(where: { $0.id == id }) else { return }
    railOrder = topLevelOrder
    let index = railOrder.firstIndex(of: "g:" + id) ?? railOrder.count
    railOrder.removeAll { $0 == "g:" + id }
    let open = Set(repositories.map(\.id))
    railOrder.insert(
      contentsOf: group.repositoryIDs.filter { open.contains($0) }.map { "r:" + $0 }, at: index)
    groups.removeAll { $0.id == id }
    collapsedGroups.remove(id)
  }

  @discardableResult
  func moveRailRepository(_ id: String, to groupID: String?, at index: Int) -> Bool {
    guard repositories.contains(where: { $0.id == id && !$0.isScratch }),
      groupID == nil || groups.contains(where: { $0.id == groupID })
    else { return false }
    let oldGroups = groups
    let oldOrder = topLevelOrder
    railOrder = oldOrder
    if let groupID, let target = groups.firstIndex(where: { $0.id == groupID }) {
      let oldIndex = groups[target].repositoryIDs.firstIndex(of: id)
      for i in groups.indices { groups[i].repositoryIDs.removeAll { $0 == id } }
      let destination = index - ((oldIndex.map { $0 < index } ?? false) ? 1 : 0)
      groups[target].repositoryIDs.insert(
        id, at: min(max(0, destination), groups[target].repositoryIDs.count))
      railOrder.removeAll { $0 == "r:" + id }
    } else {
      let oldIndex = railOrder.firstIndex(of: "r:" + id)
      for i in groups.indices { groups[i].repositoryIDs.removeAll { $0 == id } }
      railOrder.removeAll { $0 == "r:" + id }
      let destination = index - ((oldIndex.map { $0 < index } ?? false) ? 1 : 0)
      railOrder.insert("r:" + id, at: min(max(0, destination), railOrder.count))
    }
    return groups != oldGroups || railOrder != oldOrder
  }

  @discardableResult
  func moveRailGroup(_ id: String, at index: Int) -> Bool {
    railOrder = topLevelOrder
    guard let from = railOrder.firstIndex(of: "g:" + id) else { return false }
    let to = min(max(0, index - (from < index ? 1 : 0)), railOrder.count - 1)
    guard from != to else { return false }
    railOrder.insert(railOrder.remove(at: from), at: to)
    return true
  }

  /// The rail's disclosure state, held here (not on the rail view) so it survives a restart the
  /// same way the column widths and selection do — it is display state a reload rebuilds, so the
  /// choices have to outlive both the reload and the process. Each set is an exception to one
  /// default, which is what a single default buys: a repository stands open unless listed, its
  /// Archived section stays folded unless listed. Both keyed by repository id.
  var collapsedRepositories: Set<String> = []
  var expandedArchives: Set<String> = []

  /// The sessions you archived — put below the fold because you are done with them. The engine
  /// keeps the mark, where its other clients read it (`fileArchive`), and it is read back into
  /// this set as discovery builds each session.
  ///
  /// Archiving is not deleting: the transcript stays exactly where Claude Code wrote it, and the
  /// session comes back the moment you unarchive it. Compare `deleteSession`, which unlinks the
  /// file and cannot be undone.
  var archivedSessionIDs: Set<UUID> = [] {
    didSet { notesChanged() }
  }

  /// Whether this session sits below the fold *right now*. Being archived is your decision and it
  /// sticks; being *shown* archived is that decision minus one rule — a session that is working or
  /// waiting on you comes back out. The rail's whole job is to find what is waiting on you, so a
  /// pulsing row must never be behind a fold, and an archive that could hide one would be the same
  /// mistake the time buckets made when "Older" swallowed a session that was still running.
  func isArchived(_ session: AgentSession) -> Bool {
    guard canArchive(session), archivedSessionIDs.contains(session.id) else { return false }
    return !session.isWorking && session.state != .needsAttention
  }

  /// Any session can be archived. It was main's alone while the rail was arranged by worktree,
  /// on the grounds that a linked worktree *is* the task and its `git worktree remove` took the
  /// sessions off the rail with it; now that a worktree going leaves its conversations standing
  /// (see `strandSessions`), the long tail grows wherever the work was, and the fold has to be
  /// able to reach all of it.
  func canArchive(_ session: AgentSession) -> Bool { true }

  /// Archive or unarchive, and say whether anything moved. Unarchiving a session that only *looks*
  /// unarchived because it is awake still clears the flag, which is why this reads the set rather
  /// than `isArchived`.
  ///
  /// Archiving stops the engine. Archived means done with, and a process kept alive for a row
  /// below the fold is a process nobody is watching; what a stop costs is nothing, since the
  /// transcript stays and the next send resumes it — the same act as Stop Session, which is why
  /// the two differ only in where the row goes. It is also what makes the act definite: without
  /// it a working session took the flag and stayed on the rail until its turn ended, so archiving
  /// it looked like nothing had happened. The rail confirms first when a turn is under way (see
  /// `confirmBusyTeardown`); the scripted verb does not, the way `roll back` does not.
  func setArchived(_ archived: Bool, for sessions: [AgentSession]) -> Bool {
    var moved = false
    for session in archived ? withSettledSideSessions(sessions) : sessions {
      if archived {
        guard canArchive(session) else { continue }
        moved = archivedSessionIDs.insert(session.id).inserted || moved
        // Recorded now, so a quit before the engine is gone keeps it, and again once it is: the
        // engine writes on its way out, and Codex archives no thread that still has a writer.
        fileArchive(session)
        if session.hasLiveEngine {
          session.stop { [weak self, weak session] in
            guard let self, let session, self.archivedSessionIDs.contains(session.id) else {
              return
            }
            self.fileArchive(session, restamp: true)
          }
        } else {
          session.stop()
        }
        // Put away is answered: its next-step box, and any question it stopped on, go with it.
        session.dismissNextStep()
      } else if archivedSessionIDs.remove(session.id) != nil {
        moved = true
        fileArchive(session)
      }
    }
    return moved
  }

  /// Hand the engine's own store whether `session` is archived. What it does not take stays with
  /// the session's note (`AgentSession.pendingArchive`) and is offered again: Claude Code's when
  /// discovery next builds the row, Codex's with each list its reader brings back.
  func fileArchive(_ session: AgentSession, restamp: Bool = false) {
    let archived = archivedSessionIDs.contains(session.id)
    switch session.engine {
    case .claude:
      let filed =
        transcriptHome(of: session).map {
          ClaudeSessionStore.setArchived(archived, id: session.id, worktree: $0, restamp: restamp)
        } ?? false
      session.pendingArchive = filed ? nil : archived
    case .codex:
      session.pendingArchive = archived
      codexDiscovery?.fileArchive(session)
    }
  }

  /// What `session`'s task card lists (`AgentSession.listedTasks`), a step handed to a side
  /// session saying what that session is doing — looked up by the short name the step gives,
  /// among the sessions this one started. A name no such session answers to is shown as given.
  func cardTasks(of session: AgentSession) -> [AgentTask] {
    session.listedTasks.map { task in
      guard let name = task.note else { return task }
      let side = sessions.first { $0.origin?.parentID == session.id && $0.origin?.name == name }
      var noted = task
      noted.note = TaskCard.sessionNote(name: name, state: side.map(TaskCard.stepState(of:)))
      return noted
    }
  }

  /// `sessions` and, for archiving, the side sessions they started that have nothing left to do —
  /// the desktop app archives those with the session that started them, since they were that
  /// session's work. One still working, or waiting on you, stays: archiving stops the engine, and
  /// a turn nobody asked to stop is not the starter's to end — nor is a question a side session's
  /// last turn ended blocked on (`railState`) the starter's to put away. So does one another process holds,
  /// whose turns this window does not hear and which hukan does not act on. A side session moved
  /// to top level is its own (`SessionOrigin.detached`).
  private func withSettledSideSessions(_ sessions: [AgentSession]) -> [AgentSession] {
    var result = sessions
    var ids = Set(sessions.map(\.id))
    var frontier = sessions.map(\.id)
    while let parent = frontier.popLast() {
      for child in self.sessions
      where child.origin?.parentID == parent && child.origin?.detached == false
        && !ids.contains(child.id) && !child.isWorking && child.railState != .needsAttention
        && !child.isHeldElsewhere
      {
        ids.insert(child.id)
        result.append(child)
        frontier.append(child.id)
      }
    }
    return result
  }

  /// You instructed a session, so it is not one you are done with: an archive flag comes off.
  /// Archiving stops the engine and the next send resumes it, which makes a send the same decision
  /// reversed — and the only way to reverse it that is not the menu item. Without this the
  /// working-or-waiting rule above brought the row out for the length of the turn and dropped it
  /// back under the fold the moment the agent answered: the conversation you are in being put away
  /// while you watch it, with the flag still set to do the same thing on the next send.
  ///
  /// Says whether anything moved, the way `setArchived` does, so a caller knows whether the rail
  /// has anything to redraw.
  @discardableResult
  func noteInstruction(from session: AgentSession) -> Bool {
    setArchived(false, for: [session])
  }

  /// How wide each column was left: rail, running agent, and the file column's own sidebar.
  /// Empty until the layout has been arranged once.
  ///
  /// This rides in the window's restorable state rather than a split view `autosaveName`,
  /// for the same reason the open repositories do: an autosave name is one global setting,
  /// so a second window could not hold a different arrangement, and the widths would drift
  /// away from the frame and Space that AppKit restores alongside them.
  var columnWidths: [Double] = []

  /// How tall the files panel's History section was left. Stored beside the widths, and for the
  /// same reason: it is the arrangement of one window, not a global setting.
  var historyHeight: Double = 0

  /// Which of the window's foldable columns were left folded by hand: the rail, the files panel,
  /// and the panel's History section. Stored beside the widths, and for the same reason — it is
  /// how this one window was arranged. Never what the maximized mode or an empty desk folded:
  /// those are a mode and a derived state, and the window reads them off the arrangement it was
  /// entered from rather than off the screen. History is the hand fold alone, since a worktree
  /// with nothing committed folds the section by itself and must not keep it shut elsewhere.
  struct ColumnFolds: Equatable {
    var rail = false
    var filesPanel = false
    var history = false
  }
  var columnFolds = ColumnFolds()

  /// Type-ahead restored from disk, keyed by session id, applied as discovery rebuilds the
  /// sessions. A map, never the session list — sessions stay disk-derived — so it cannot corrupt
  /// what git and Claude Code own, and a stale entry for a gone session is simply ignored.
  private var restoredQueues: [String: [String]] = [:]
  /// Unsent composer drafts restored from disk, keyed by session id. Same philosophy.
  private var restoredDrafts: [String: String] = [:]
  /// What each session's mods last drew (`ModMemory`), as JSON keyed by session id: shown on a
  /// session brought back unstarted, until its engine draws again.
  private var restoredModMemories: [String: String] = [:]
  /// What the window saved of each session's dot (`DotFacts`), keyed by session id — and what a
  /// repository closed this run left of its sessions', carried for when it opens again.
  private var restoredDots: [String: DotFacts] = [:]
  /// A snapshot for the picker while the session is detached. The actual
  /// model and effort choices belong to the session's note.
  private struct SavedRoster: Codable {
    let sessionID: String
    let models: [AgentModel]
    let resolvedDefault: String?
  }
  private var restoredRosters: [String: SavedRoster] = [:]

  private func roster(for session: AgentSession) -> SavedRoster? {
    guard !session.availableModels.isEmpty else { return nil }
    return SavedRoster(
      sessionID: session.id.uuidString, models: session.availableModels,
      resolvedDefault: session.engine == .codex && session.model == "default"
        ? session.reportedModel : nil)
  }

  /// Terminals decoded from restoration state, waiting for the window controller to turn them into
  /// live `TerminalSession`s (it owns the callback wiring). Each carries the desk to reopen on
  /// and the scrollback to replay. Unlike sessions, a terminal has no disk source to rediscover —
  /// the model is the state — so it is rebuilt from here, then this is emptied by `takeRestoredTerminals`.
  private var pendingRestoredTerminals:
    [(deskID: UUID, directory: String, sessionID: String, scrollback: String)] = []

  func takeRestoredTerminals()
    -> [(deskID: UUID, directory: String, sessionID: String, scrollback: String)]
  {
    defer { pendingRestoredTerminals = [] }
    return pendingRestoredTerminals
  }

  /// Web tabs decoded from restoration state, waiting for the desk to put them back on their
  /// sessions — the terminals' arrangement, for the same reason: the tabs are the desk's and it
  /// wires them, so the model only carries them across.
  private var pendingRestoredBrowserTabs: [BrowserTabState] = []

  func takeRestoredBrowserTabs() -> [BrowserTabState] {
    defer { pendingRestoredBrowserTabs = [] }
    return pendingRestoredBrowserTabs
  }

  /// File tabs decoded from restoration state, carried across to the desk like the web tabs.
  private var pendingRestoredFileTabs: [FileTabState] = []

  func takeRestoredFileTabs() -> [FileTabState] {
    defer { pendingRestoredFileTabs = [] }
    return pendingRestoredFileTabs
  }

  /// Commit tabs decoded from restoration state, carried across to the desk like the rest.
  private var pendingRestoredCommitTabs: [CommitTabState] = []

  func takeRestoredCommitTabs() -> [CommitTabState] {
    defer { pendingRestoredCommitTabs = [] }
    return pendingRestoredCommitTabs
  }

  /// Machine tabs decoded from restoration state: the session machine each was showing.
  private var pendingRestoredMachineTabs: [MachineTabState] = []

  func takeRestoredMachineTabs() -> [MachineTabState] {
    defer { pendingRestoredMachineTabs = [] }
    return pendingRestoredMachineTabs
  }

  /// A tab is named by its position among its own kind in the saved lists, so an order is one
  /// row per tab: which desk, which kind — nothing else.
  struct RestoredTabOrder: Hashable {
    enum Kind: String {
      case browser, terminal, file, commit, machine
    }
    let deskID: UUID
    let kind: Kind
  }

  /// The strip order decoded from restoration state, waiting for the desk to lay its restored
  /// tabs out in it once every kind is back.
  private var pendingRestoredTabOrder: [RestoredTabOrder] = []

  func takeRestoredTabOrder() -> [RestoredTabOrder] {
    defer { pendingRestoredTabOrder = [] }
    return pendingRestoredTabOrder
  }

  /// Which tab was showing on each desk's strip, as a place in it.
  private(set) var pendingRestoredTabSelection: [UUID: Int] = [:]

  func takeRestoredTabSelection() -> [UUID: Int] {
    defer { pendingRestoredTabSelection = [:] }
    return pendingRestoredTabSelection
  }

  /// Give a session discovery just built what the window state holds for it: restored type-ahead,
  /// put back as drafts and never re-sent on its own, what its mods last drew, and its last-seen
  /// roster. Its notes come from `applyNote`.
  func applyRestoredPrefs(to session: AgentSession) {
    if let queue = restoredQueues[session.id.uuidString] {
      session.restoreQueue(queue)
    }
    if let draft = restoredDrafts[session.id.uuidString] {
      session.draft = draft
    }
    if let json = restoredModMemories[session.id.uuidString], let memory = ModMemory(json: json) {
      session.restoreModMemory(memory)
    }
    // Once: a repository closed and opened again in this window gets what its sessions left when
    // it closed (`dropWorktrees`), not the launch's word back over what they did since.
    if let facts = restoredDots.removeValue(forKey: session.id.uuidString) {
      session.restoreDown(facts)
    }
    // Show this session's own last-seen roster until it connects and reports a fresh one (a
    // restored session stays lazy, so without this its picker would flash the fallback until the
    // first send).
    if let roster = restoredRosters[session.id.uuidString] {
      session.seedModels(roster.models, resolvedDefault: roster.resolvedDefault)
    }
  }

  init() {
    forkLifts = NotificationCenter.default.addObserver(
      forName: CodexSession.forkLiftChanged, object: nil, queue: nil
    ) { [weak self] in
      if let lift = $0.object as? CodexSession.ForkLift { self?.forkLiftChanged(lift) }
    }
  }

  deinit {
    if let forkLifts { NotificationCenter.default.removeObserver(forkLifts) }
  }

  func worktree(id: UUID) -> Worktree? { worktrees.first { $0.id == id } }
  func sessions(inWorktree worktreeID: UUID) -> [AgentSession] {
    sessions.filter { $0.worktreeID == worktreeID }
  }

  /// A worktree can carry several sessions, including restored detached ones. With no explicit
  /// selection (the restored one may be gone), fall back to the most recently active — after a
  /// restart the array runs newest-to-oldest, so `.last` here would resurrect the worktree's
  /// oldest husk. Explicit selection still wins: creating a session sets `selectedSessionID`
  /// before its first activity, so a just-created session never loses to an older one.
  var selectedSession: AgentSession? {
    guard let worktreeID = selectedWorktreeID else { return nil }
    let candidates = sessions(inWorktree: worktreeID)
    if let id = selectedSessionID, let session = candidates.first(where: { $0.id == id }) {
      return session
    }
    // Never one that was put away: the heading would open what archiving it just closed.
    return candidates.filter { !archivedSessionIDs.contains($0.id) }
      .max { $0.updatedAt < $1.updatedAt }
  }

  func session(id: UUID) -> AgentSession? { sessions.first { $0.id == id } }

  /// The checkout a session's transcript is filed under in Claude Code's store — its worktree's,
  /// or, for a session whose worktree git stopped listing, that worktree's still: `EnterWorktree`
  /// moved the transcript there and nothing moves it back. Every read of a transcript asks this,
  /// so a stranded session's conversation reads, searches and names itself like any other.
  func transcriptHome(of session: AgentSession) -> URL? {
    session.goneWorktree?.url ?? worktree(id: session.worktreeID)?.url
  }

  /// A Codex history reader runs in the surviving checkout. It addresses the old thread
  /// by id and needs a working directory that still exists after a worktree disappears.
  func historyDirectory(of session: AgentSession) -> URL? {
    session.engine == .codex ? worktree(id: session.worktreeID)?.url : transcriptHome(of: session)
  }

  /// A stranded session's mark as the restorable state carries it across a relaunch: the
  /// worktree that went, the checkout the session was put on, and that checkout's repository for
  /// when the id has not come back.
  struct Stranding {
    let worktree: GoneWorktree
    let home: UUID
    let repositoryID: String
  }
  /// The strandings decoded from restorable state, keyed by session id. Discovery reads them every
  /// rebuild — a stranded session's transcript is in no listed worktree, so this is the only way
  /// it is found — and the encoder writes back only those whose session is still here.
  var restoredStrandings: [UUID: Stranding] = [:]

  /// The repository's main checkout — where a session whose worktree is gone carries on.
  func mainWorktree(ofRepository repositoryID: String) -> Worktree? {
    worktrees.first { $0.repositoryID == repositoryID && $0.isMain }
  }

  /// git stopped listing `worktree` while sessions stood in it — the `git worktree remove` a task
  /// ends with, run from a shell rather than through `ExitWorktree`. The conversations are not over
  /// because the checkout is, so they do not leave with it: each is put on the main checkout, where
  /// a resumed engine carries on (it says the worktree is gone and clears its binding), and keeps
  /// the worktree as a mark on its row. An engine still running there is stopped, its directory
  /// being gone. Nothing is stranded where there is no main checkout to stand on.
  func strandSessions(in worktree: Worktree) {
    guard let main = mainWorktree(ofRepository: worktree.repositoryID), main.id != worktree.id
    else { return }
    for session in sessions(inWorktree: worktree.id) {
      if session.isRunning { session.stop(as: .takenDown) }
      session.goneWorktree = GoneWorktree(url: worktree.url, branch: worktree.branch)
      session.worktreeID = main.id
    }
  }

  /// A desk is a session's: its tabs go where the session goes, which is what lets the worktree
  /// stop being the thing the window is arranged under.
  func terminals(inDesk deskID: UUID) -> [TerminalSession] {
    terminals.filter { $0.deskID == deskID }
  }

  /// The session whose desk a worktree's work lands on when nothing more specific says — the one
  /// instructed most recently there, the rail's own order.
  func latestSession(inWorktree worktreeID: UUID) -> AgentSession? {
    sessions(inWorktree: worktreeID).max { $0.lastInstructedAt < $1.lastInstructedAt }
  }

  /// Drop a terminal, killing its shell first so closing a tab never orphans a running process.
  func removeTerminal(id: UUID) {
    guard let index = terminals.firstIndex(where: { $0.id == id }) else { return }
    terminals[index].terminate()
    terminals.remove(at: index)
  }

  /// One session row. It carries the worktree it sits in as well as the session, so a row can
  /// read that worktree's own state — its name, its diffstat — without a second lookup. The
  /// worktree is the level above (see `RailWorktree`), not a key to resolve.
  struct RailEntry {
    let session: AgentSession
    let worktree: Worktree
  }

  /// One worktree for the worktree-first rail: the sessions standing plainly, and the ones you
  /// archived. A worktree with no session at all is kept (both lists empty) — it is a selectable
  /// container, so its file tree stays reachable — which is why this is worktree-first, not
  /// one-row-per-session.
  struct RailWorktree {
    let worktree: Worktree
    /// Newest instruction first.
    let sessions: [RailEntry]
    /// Behind the fold, and only ever because you put it there. A count-based backstop was built
    /// and taken out: the fold is a place for what you are *done with*, and a rule that puts the
    /// ninth session there is guessing at that from a number — it would bury a session you are
    /// still using the moment you started one more, which is the same "the clock decided" mistake
    /// the time buckets made, one variable further along.
    let archived: [RailEntry]
  }

  /// A repository for the rail: its sessions, whichever worktree each stands in, and the ones you
  /// archived — and, for the readers that report on worktrees (`hukan status`, the outside
  /// client's session list), the same sessions split by worktree, main first.
  struct RailRepository {
    let repositoryID: String
    let repositoryName: String
    let main: RailWorktree?
    let linked: [RailWorktree]
    /// Main first, then the linked ones — for the readers that want the worktrees without caring
    /// which is which (`hukan status`, and anything counting).
    var worktrees: [RailWorktree] { (main.map { [$0] } ?? []) + linked }
    /// What the rail lists under the heading: every session of the repository, in the rail's
    /// order (`railSort`). The worktree is no level of the rail's — it is where a session stands
    /// now, which an agent's `EnterWorktree` changes without anyone choosing anything — so it
    /// rides on the row.
    let sessions: [RailEntry]
    let archived: [RailEntry]

    static func ordered(_ entries: [RailEntry]) -> [RailEntry] {
      entries.sorted { lhs, rhs in
        if lhs.session.lastInstructedAt != rhs.session.lastInstructedAt {
          return lhs.session.lastInstructedAt > rhs.session.lastInstructedAt
        }
        return lhs.session.id.uuidString < rhs.session.id.uuidString
      }
    }
  }

  /// How the rail orders a repository's sessions — the window's choice, saved with it. Only an
  /// order: the heading and the Archived section stand where they do whichever it is, and each
  /// order falls back to the instruction one where it has nothing to say.
  enum RailSort: Equatable {
    /// When you last instructed it, newest first — the default, and the one the ages read in.
    case lastInstructed
    /// By the branch the session stands on.
    case branch
    /// By the value of the session's tag of this kind (`JIRA`, `PR`); a session with none after.
    case tag(String)
  }
  var railSort: RailSort = .lastInstructed

  /// The tag kinds the window's sessions carry, as the Sort menu offers them: each once whatever
  /// its case, in the order a person reads a list.
  var tagKinds: [String] {
    var seen: [String: String] = [:]
    for tag in sessions.flatMap(\.tags) {
      guard let kind = SessionTags.split(tag).kind else { continue }
      if seen[kind.lowercased()] == nil { seen[kind.lowercased()] = kind }
    }
    return seen.values.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
  }

  /// The branch a session's row names — the one it stood on, for a session whose worktree is gone.
  func branchName(of session: AgentSession) -> String {
    if let gone = session.goneWorktree { return gone.branch ?? gone.url.lastPathComponent }
    return worktree(id: session.worktreeID)?.displayName ?? ""
  }

  /// `entries` in the rail's order.
  func railOrdered(_ entries: [RailEntry]) -> [RailEntry] {
    let byInstruction = RailRepository.ordered(entries)
    switch railSort {
    case .lastInstructed:
      return byInstruction
    case .branch:
      // Stable over the instruction order, so a branch's sessions stay newest first.
      return byInstruction.enumerated().sorted { a, b in
        let order = branchName(of: a.element.session).localizedStandardCompare(
          branchName(of: b.element.session))
        return order == .orderedSame ? a.offset < b.offset : order == .orderedAscending
      }.map(\.element)
    case .tag(let kind):
      func value(_ entry: RailEntry) -> String? {
        entry.session.tags.lazy.map(SessionTags.split)
          .first { $0.kind?.caseInsensitiveCompare(kind) == .orderedSame }?.value
      }
      return byInstruction.enumerated().sorted { a, b in
        switch (value(a.element), value(b.element)) {
        case (let x?, let y?):
          let order = x.localizedStandardCompare(y)
          return order == .orderedSame ? a.offset < b.offset : order == .orderedAscending
        case (.some, nil): return true
        case (nil, .some): return false
        case (nil, nil): return a.offset < b.offset
        }
      }.map(\.element)
    }
  }

  var railRepositories: [RailRepository] {
    func railWorktree(_ worktree: Worktree) -> RailWorktree {
      let entries = RailRepository.ordered(
        sessions(inWorktree: worktree.id).map { RailEntry(session: $0, worktree: worktree) })
      let archived = entries.filter { isArchived($0.session) }
      let plain = entries.filter { !isArchived($0.session) }
      return RailWorktree(worktree: worktree, sessions: plain, archived: archived)
    }

    var order: [String] = []
    var byRepository: [String: [Worktree]] = [:]
    for worktree in worktrees {
      let key = worktree.repositoryID
      if byRepository[key] == nil { order.append(key) }
      byRepository[key, default: []].append(worktree)
    }
    return order.map { key in
      let group = byRepository[key] ?? []
      let main = group.first { $0.isMain }.map(railWorktree)
      let linked = group.filter { !$0.isMain }.map(railWorktree)
      let all = (main.map { [$0] } ?? []) + linked
      return RailRepository(
        repositoryID: key,
        repositoryName: group.first?.repositoryName ?? key,
        main: main, linked: linked,
        sessions: railOrdered(all.flatMap(\.sessions)),
        archived: railOrdered(all.flatMap(\.archived)))
    }
  }

  /// This window's scratch sessions, the ones the rail's Scratch heading lists as its own: every
  /// session standing in a scratch directory this window holds. The heading adds the other
  /// windows' (see `WorkspaceWindowController.scratchElsewhere`).
  var scratchEntries: [RailEntry] {
    worktrees.filter { $0.repository.isScratch }.flatMap { worktree in
      sessions(inWorktree: worktree.id).map { RailEntry(session: $0, worktree: worktree) }
    }
  }

  /// Make a new scratch directory and register it here, ready for a session to start in. Not
  /// `openRepository`: nothing is noted in Open Recent, and there is nothing on disk to discover.
  func makeScratch() throws -> Worktree {
    addWorktree(try Scratch.make())
  }

  /// The login shell in a particular checkout may no longer find a CLI the probe found.
  /// Remove only an untouched creation. In particular neither a failed resume nor a draft
  /// carrying an unsent message is disposable.
  func discardUnstartedCodex(_ session: AgentSession) {
    guard session.engine == .codex, session.codexThread == nil, !session.hasLiveEngine,
      session.previousCodexThreads.isEmpty,
      !session.hasSent, session.draft.isEmpty, session.draftAttachments.isEmpty,
      session.queuedMessages.isEmpty, session.tags.isEmpty, session.pullRequests.isEmpty,
      session.origin == nil, session.title == nil, terminals(inDesk: session.id).isEmpty,
      MachineStore.sessions(of: session.id).isEmpty, self.session(id: session.id) === session,
      let tree = worktree(id: session.worktreeID)
    else { return }
    sessions.removeAll { $0 === session }
    if selectedSessionID == session.id { selectedSessionID = nil }
    notes.remove(session.id, inRepository: tree.repositoryID)
    if tree.repository.isScratch, Scratch.isEmpty(tree.url) { retireScratch(tree.repository) }
    onSessionsChanged?()
  }

  /// A scratch directory leaves once nothing is left in it to come back to: no session of this
  /// window stands in it and no conversation is filed under it. It goes from the window and from
  /// the disk, whatever files it holds — it was made for the session, and deleting the session is
  /// what the person agreed to (the rail's Delete says the files go with it).
  @discardableResult
  func retireScratch(_ repository: Repository) -> Bool {
    guard repository.isScratch, repositories.contains(where: { $0 === repository }) else {
      return false
    }
    let worktreeIDs = Set(repository.worktrees.map(\.id))
    guard !sessions.contains(where: { worktreeIDs.contains($0.worktreeID) }),
      !repository.worktrees.contains(where: { Scratch.hasTranscripts($0.url) })
    else { return false }
    let urls = repository.worktrees.map(\.url)
    dropRepository(repository)
    for url in urls { Scratch.remove(url) }
    return true
  }

  /// The live contents of a repository, carried between workspaces without closing anything.
  struct DetachedRepository {
    let repository: Repository
    let sessions: [AgentSession]
    let terminals: [TerminalSession]
    let archivedSessionIDs: Set<UUID>
    let collapsedRepositories: Set<String>
    let expandedArchives: Set<String>
  }

  func detachRepository(_ id: String) -> DetachedRepository? {
    guard let repository = repositories.first(where: { $0.id == id }) else { return nil }
    saveNotes()
    let worktreeIDs = Set(repository.worktrees.map(\.id))
    let movingSessions = sessions.filter { worktreeIDs.contains($0.worktreeID) }
    let sessionIDs = Set(movingSessions.map(\.id))
    let detached = DetachedRepository(
      repository: repository, sessions: movingSessions,
      terminals: terminals.filter { sessionIDs.contains($0.deskID) },
      archivedSessionIDs: archivedSessionIDs.intersection(sessionIDs),
      collapsedRepositories: collapsedRepositories.intersection([id]),
      expandedArchives: expandedArchives.intersection([id]))
    repositories.removeAll { $0.id == id }
    sessions.removeAll { worktreeIDs.contains($0.worktreeID) }
    terminals.removeAll { sessionIDs.contains($0.deskID) }
    archivedSessionIDs.subtract(sessionIDs)
    collapsedRepositories.remove(id)
    expandedArchives.remove(id)
    for i in groups.indices { groups[i].repositoryIDs.removeAll { $0 == id } }
    railOrder.removeAll { $0 == "r:" + id }
    if selectedWorktreeID.map({ worktreeIDs.contains($0) }) == true {
      selectedWorktreeID = worktrees.first?.id
      selectedSessionID = nil
    } else if selectedSessionID.map({ sessionIDs.contains($0) }) == true {
      selectedSessionID = nil
    }
    syncWatchers()
    syncTranscriptWatcher()
    return detached
  }

  @discardableResult
  func adoptRepository(_ detached: DetachedRepository) -> Bool {
    guard !repositories.contains(where: { $0.id == detached.repository.id }) else { return false }
    repositories.append(detached.repository)
    sessions.append(contentsOf: detached.sessions)
    terminals.append(contentsOf: detached.terminals)
    archivedSessionIDs.formUnion(detached.archivedSessionIDs)
    collapsedRepositories.formUnion(detached.collapsedRepositories)
    expandedArchives.formUnion(detached.expandedArchives)
    for session in detached.sessions {
      session.onHeldChange = { [weak self] in self?.onSessionsChanged?() }
    }
    syncWatchers()
    startSessionsRegistryWatcher()
    syncTranscriptWatcher()
    return true
  }

  /// One session on its way to another window, with what is its: the terminals on its desk and
  /// whether it is archived. Its worktree stays — the session is leaving it, for a checkout of a
  /// repository the other window holds (`WorkspaceWindowController.moveFolder`).
  struct DetachedSession {
    let session: AgentSession
    let terminals: [TerminalSession]
    let archived: Bool
  }

  func detachSession(_ session: AgentSession) -> DetachedSession? {
    guard sessions.contains(where: { $0 === session }) else { return nil }
    let detached = DetachedSession(
      session: session, terminals: terminals.filter { $0.deskID == session.id },
      archived: archivedSessionIDs.contains(session.id))
    sessions.removeAll { $0 === session }
    terminals.removeAll { $0.deskID == session.id }
    archivedSessionIDs.remove(session.id)
    if selectedSessionID == session.id { selectedSessionID = nil }
    syncTranscriptWatcher()
    return detached
  }

  func adoptSession(_ detached: DetachedSession) {
    let session = detached.session
    guard !sessions.contains(where: { $0 === session }) else { return }
    // One row per conversation: whatever this window read off the disk for it gives way to the
    // session itself, which is the one with the engine.
    sessions.removeAll { $0.id == session.id }
    sessions.append(session)
    terminals.append(contentsOf: detached.terminals)
    if detached.archived { archivedSessionIDs.insert(session.id) }
    session.onHeldChange = { [weak self] in self?.onSessionsChanged?() }
    syncTranscriptWatcher()
  }

  /// Close a repository: drop it and every worktree of it from the window, stopping any
  /// agent still attached. Nothing on disk is touched — the worktrees stay in git and the
  /// transcripts stay where Claude Code put them, so reopening brings it all back.
  func closeRepository(_ repositoryID: String) {
    guard let repo = repositories.first(where: { $0.id == repositoryID }) else { return }
    // Closing is what usually puts a repository in Open Recent, and it goes to the head of that
    // list: the one you just closed is the one you are likeliest to want back.
    RecentRepositories.shared.note(repositoryID)
    dropRepository(repo)
  }

  /// Take a repository out of the window, stopping what runs in it — closing without the note in
  /// Open Recent, for a repository that is not being closed so much as found open elsewhere.
  func dropRepository(_ repo: Repository) {
    // Before the sessions go: a change still waiting for the coalesced save would find none.
    saveNotes()
    dropWorktrees(repo.worktrees)
    repositories.removeAll { $0.id == repo.id }
    railOrder.removeAll { $0 == "r:" + repo.id }
  }

  /// Move a repository in the rail's order, landing it before `otherID` — or last, when that is
  /// nil. The worktrees come with it without anything having to carry them: the repository owns
  /// them (`Repository.worktrees`) and `worktrees` is a flattening of this list, so moving the
  /// element moves the whole block.
  ///
  /// Nothing new is stored for this. `encodeState` writes the worktree paths in flattening order
  /// and `decodeState` interns repositories in the order they first appear, so the order rides a
  /// list that is already saved. The worktrees' own order is not stored at all, for the opposite
  /// reason — it is not a choice anyone makes but a rule the list is kept in (`Repository.add`),
  /// so it comes back from the paths themselves.
  @discardableResult
  func moveRepository(_ repositoryID: String, before otherID: String?) -> Bool {
    guard repositoryID != otherID,
      let from = repositories.firstIndex(where: { $0.id == repositoryID })
    else { return false }
    let destination: Int
    if let otherID {
      // A destination that is no longer open is not "the end", it is a stale drop — nothing moves.
      guard let index = repositories.firstIndex(where: { $0.id == otherID }) else { return false }
      destination = index
    } else {
      destination = repositories.count
    }
    // Where it lands once it is out of the list: a destination past it shifts down by one. Equal
    // to where it already is means the drop asked for the order it already has.
    let to = destination > from ? destination - 1 : destination
    guard to != from else { return false }
    repositories.insert(repositories.remove(at: from), at: to)
    return true
  }

  /// Drop worktrees from the window, stopping whatever was running in them: the teardown closing
  /// a repository does, minus the repository itself — which is what lets a single worktree leave
  /// on its own once git stops listing it (see `reconcileWorktrees`). Nothing on disk is touched;
  /// the transcripts stay where Claude Code put them, so a path that comes back brings them back.
  func dropWorktrees(_ leaving: [Worktree]) {
    saveNotes()
    let doomed = Set(leaving.map(\.id))
    let desks = Set(sessions.filter { doomed.contains($0.worktreeID) }.map(\.id))
    for session in sessions where doomed.contains(session.worktreeID) {
      // Only an engine up is stopped: one already down keeps why it went down — closing the
      // repository is no stop of a session that was not running.
      if session.isRunning { session.stop() }
      // The dot's facts, kept for the repository opening again (`applyRestoredPrefs`).
      restoredDots[session.id.uuidString] = session.dotFacts
      restoredRosters[session.id.uuidString] = roster(for: session)
    }
    sessions.removeAll { doomed.contains($0.worktreeID) }
    // A terminal is a tab on its session's desk, so it leaves with the session.
    for terminal in terminals where desks.contains(terminal.deskID) { terminal.terminate() }
    terminals.removeAll { desks.contains($0.deskID) }
    for repository in repositories { repository.worktrees.removeAll { doomed.contains($0.id) } }
    syncWatchers()
    if let selected = selectedWorktreeID, doomed.contains(selected) {
      // A session stranded out of the worktree is still the one being looked at: the selection
      // follows it onto the checkout it now stands in, rather than letting go of it.
      if let session = selectedSessionID.flatMap(session(id:)),
        !doomed.contains(session.worktreeID)
      {
        selectedWorktreeID = session.worktreeID
      } else {
        selectedWorktreeID = worktrees.first?.id
        selectedSessionID = nil
      }
    }
  }

  /// Put a session back on the worktree it left by `ExitWorktree`. Only a worktree already open
  /// qualifies — never `addWorktree`: the engine's original directory is where `start(at:)` put
  /// it, a worktree root this window holds, and registering anything else would make a Worktree
  /// git does not list, which the next reconcile would drop — taking this session, the one that
  /// just came home, with it. False when nothing matched, and the session stays where it was.
  /// Paths are compared resolved, because the engine reports its directory through `realpath`
  /// (see `worktree(atRoot:)`, which the registry read asks the same question of).
  @discardableResult
  func returnSession(_ session: AgentSession, to url: URL) -> Bool {
    guard let home = worktree(atRoot: url) else { return false }
    session.worktreeID = home.id
    session.goneWorktree = nil
    return true
  }

  /// Delete a session for good: stop its engine, drop it from the list, and unlink its
  /// transcript — and those of the conversations a reset replaced under it. The list is derived
  /// from the transcripts on disk, so nothing less than removing the file would stick — a
  /// forgotten session reappears on the next scan. Irreversible, and it is Claude Code's data, not
  /// ours: the caller asks first (see the rail's Delete Session).
  /// Refuses a session held by another process — that engine is still writing the transcript we
  /// would be deleting, and we do not act on what we do not own.
  ///
  /// **The row goes now and the file goes once the engine has actually exited**, which is not the
  /// same moment: stopping an engine only asks it to go, and the clean exit it then takes is
  /// where it writes its transcript back to disk. Unlinking at the ask was therefore undone a
  /// moment later by the engine recreating the file, and the deleted session came back on the
  /// next launch (see `AgentSession.stop(then:)`). Returns whether the delete was accepted —
  /// the unlink itself is out of reach by then, and a failure at that point is logged and told
  /// to `unlinked`, which runs once the transcript is gone or could not be removed (never when
  /// the delete was refused).
  @discardableResult
  func deleteSession(_ session: AgentSession, unlinked: ((Bool) -> Void)? = nil) -> Bool {
    guard !session.isHeldElsewhere, session.canDelete else { return false }
    guard let home = transcriptHome(of: session) else { return false }
    if session.engine == .codex {
      session.isDeleting = true
      session.stop { [weak self] in
        guard let self else {
          unlinked?(false)
          return
        }
        func finish(_ deleted: Bool) {
          session.isDeleting = false
          guard deleted, self.session(id: session.id) === session else {
            session.note("Codex could not delete this thread. Its session and files were kept.")
            self.onSessionsChanged?()
            unlinked?(false)
            return
          }
          self.codexDiscovery?.invalidateListing()
          self.removeSession(session, home: home, unlinked: unlinked)
        }
        if let thread = session.codexThread, let url = self.worktree(id: session.worktreeID)?.url {
          self.deleteCodexThread(thread, url, finish)
        } else {
          finish(session.codexThread == nil)
        }
      }
    } else {
      removeSession(session, home: home, unlinked: unlinked)
    }
    return true
  }

  private func removeSession(_ session: AgentSession, home: URL, unlinked: ((Bool) -> Void)?) {
    let owner = worktree(id: session.worktreeID)?.repository
    let repository = owner?.id
    sessions.removeAll { $0 === session }
    // A terminal is a tab on its session's desk, so it leaves with the session — as it does in
    // `dropWorktrees`. Left in the store, its shell ran on with no tab to reach it until the app
    // quit, along with whatever had been started in it.
    for terminal in terminals where terminal.deskID == session.id { terminal.terminate() }
    terminals.removeAll { $0.deskID == session.id }
    // The archive flag goes with it; the note waits for the transcript to be gone (below).
    archivedSessionIDs.remove(session.id)
    // Leave the worktree selected — only the session goes. The rail lands on the worktree
    // heading, which is where a deleted session's row was hanging.
    if selectedSessionID == session.id { selectedSessionID = nil }
    // The scratch directory was the session's, so it goes with the last one in it: out of the
    // window now, with the row — so a window closing before the engine is gone has nothing to hand
    // over — and off the disk below, once the transcript is.
    let scratchHome = owner?.isScratch == true ? home : nil
    if let owner, let scratchHome {
      Scratch.beginDeletion(in: scratchHome)
      let worktreeIDs = Set(owner.worktrees.map(\.id))
      if !sessions.contains(where: { worktreeIDs.contains($0.worktreeID) }) {
        dropRepository(owner)
      }
    }
    // Held off `sessions` but held: the wait below is the app-quit teardown's business too.
    closingSessions.append(session)
    session.stop { [weak self] in
      // The conversations a reset replaced go too: they are the row's past, listed as no row of
      // their own only because its note says so, and the note goes below — left behind, each
      // would come back on the next scan as a session nobody kept. One another process has
      // resumed, or a row of this window has taken, is that holder's now and stays.
      let owners = session.engine == .claude ? ClaudeSessionStore.liveProcessOwners() : [:]
      let previous = session.previousConversationIDs.filter { id in
        owners[id] == nil && self?.sessions.contains { $0.id == id } != true
      }
      // Only once the transcripts are gone: a delete that fails brings the session back on the
      // next discovery, and it should come back as it was.
      let gone =
        session.engine == .codex
        || ([session.id] + previous).reduce(true) { gone, id in
          ClaudeSessionStore.delete(id: id, worktree: home) && gone
        }
      if gone, let repository {
        self?.notes.remove(session.id, inRepository: repository)
      }
      self?.closingSessions.removeAll { $0 === session }
      // Even with the window closed and its workspace gone by now: the directory is still marked
      // as being deleted, and nothing else would remove it.
      if let scratchHome { Self.finishScratchDeletion(in: scratchHome, heldBy: self) }
      unlinked?(gone)
    }
    onSessionsChanged?()
  }

  /// One deleted session's engine is gone from a scratch directory. The last one out removes the
  /// directory, whichever row was deleted last, once the window no longer holds it. A directory
  /// another conversation is still filed under stays, and the next window to open picks it up
  /// (`adoptUnheldScratch`). `workspace` is the one the session was deleted from, nil once its
  /// window has closed.
  static func finishScratchDeletion(in url: URL, heldBy workspace: Workspace?) {
    guard Scratch.endDeletion(in: url) else { return }
    let path = url.standardizedFileURL.path
    let held = (workspace?.repositories ?? []).contains { repository in
      repository.worktrees.contains { $0.url.standardizedFileURL.path == path }
    }
    if !held, !Scratch.hasTranscripts(url) { Scratch.remove(url) }
  }

  /// Sessions that have been deleted and whose engines are still on their way out. Off
  /// `sessions`, so the act takes the row at once — but reachable, because the app-quit teardown
  /// has to close their stdin like any other (an engine nobody closes is orphaned to launchd)
  /// and has to let the unlink they are waiting for land before the app goes.
  private(set) var closingSessions: [AgentSession] = []

  // MARK: - Prompt history

  /// The prompts typed in this worktree's repository, for the composer's completion list.
  ///
  /// Asked at the keystroke rather than pushed at every refresh, so it cannot go stale and costs
  /// an array reference to answer. The first ask is also what starts the read: it is a second's
  /// work over hundreds of megabytes of transcript (see `PromptHistory.read`), so it runs on a
  /// background queue and the list is simply empty until it lands — which is long before anyone
  /// has typed at a window they have just opened.
  func promptHistory(forWorktree id: UUID) -> [PromptCompletion.Indexed] {
    guard let repository = worktree(id: id)?.repository else { return [] }
    if let history = repository.promptHistory { return history }
    guard !repository.isReadingPromptHistory else { return [] }
    repository.isReadingPromptHistory = true
    let worktrees = repository.worktrees.map(\.url)
    let threads = sessions.compactMap { session in
      repository.worktrees.contains(where: { $0.id == session.worktreeID })
        ? session.codexThread : nil
    }
    DispatchQueue.global(qos: .utility).async {
      let history = PromptCompletion.index(
        PromptHistory.read(worktrees: worktrees, codexThreads: threads))
      DispatchQueue.main.async {
        repository.promptHistory = history
        repository.isReadingPromptHistory = false
      }
    }
    return []
  }

  /// A prompt just sent joins the head of its repository's list.
  ///
  /// The transcripts are still where the history lives — this writes nothing and stores nothing
  /// new. It is what keeps the one read from being a snapshot of the moment the window opened:
  /// without it, the prompt you typed a minute ago is the one thing the list cannot offer.
  func notePrompt(_ text: String, forWorktree id: UUID) {
    let prompt = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !prompt.isEmpty, prompt.count <= PromptHistory.lengthLimit,
      let repository = worktree(id: id)?.repository, var history = repository.promptHistory
    else { return }
    history.removeAll { $0.text == prompt }
    repository.promptHistory = PromptCompletion.index([prompt]) + history
  }

  /// The repository with this id, created and registered if it is the first worktree of it to
  /// arrive. Worktrees intern their repository through here, so every worktree of one
  /// repository shares a single object and the id/name are computed in exactly one place.
  private func repository(forID id: String) -> Repository {
    if let existing = repositories.first(where: { $0.id == id }) { return existing }
    let repository = Repository(id: id)
    repositories.append(repository)
    return repository
  }

  /// Open a repository: register its checkout and pull in whatever git and Claude Code
  /// already know about it. Adding is the only moment worth paying for the git queries —
  /// doing it on every redraw would spawn processes constantly.
  ///
  /// Noting it as recent happens here rather than at the menu items, so every route in — the open
  /// panel, a Finder drop, the command line, the `edit` verb, Open Recent itself — lands in the
  /// list without each of them having to remember to. Restoration is pointedly not one of them:
  /// `decodeState` builds its worktrees inline, and a repository coming back is the same one
  /// carrying on rather than a repository being opened.
  @discardableResult
  func openRepository(_ url: URL) -> Worktree {
    let worktree = addWorktree(url)
    RecentRepositories.shared.note(worktree.repositoryID)
    discoverSessions()
    return worktree
  }

  /// Never add the same path twice. Appending command-line worktrees to restored ones grew the
  /// list on every launch (which is exactly what happened). Also covers picking the same
  /// folder twice from the open panel.
  @discardableResult
  func addWorktree(_ url: URL) -> Worktree {
    // However the return is reached — a fresh worktree or one already open — leave the watcher
    // set matching the worktree set. Idempotent, so the already-open branch is a no-op.
    defer { syncWatchers() }
    let path = url.standardizedFileURL.path
    if let existing = worktrees.first(where: { $0.url.standardizedFileURL.path == path }) {
      if selectedWorktreeID == nil { selectedWorktreeID = existing.id }
      return existing
    }
    let repo = repository(forID: Git.repository(at: url) ?? path)
    let worktree = Worktree(url: url, branch: Git.currentBranch(at: url), repository: repo)
    repo.add(worktree)
    if selectedWorktreeID == nil { selectedWorktreeID = worktree.id }
    return worktree
  }

  /// The deepest open worktree whose checkout contains `path`, with the path read relative to
  /// it — the one resolution every outside hand-off shares (a Finder drop, the CLI helper, a
  /// `$EDITOR` file). Deepest, because a linked worktree may sit inside another checkout's
  /// subtree and the nearer root is the one whose desk the path belongs to. `path` must arrive
  /// standardized and symlink-resolved; the roots are resolved the same way here, since /tmp is
  /// a symlink and the engine's realpath answers taught `returnSession` the same lesson.
  ///
  /// Containment is a string question, not a git one: whether the path is *interesting* to git
  /// is the caller's next question (`isRepositoryInternal`), and asking git per candidate would
  /// put a repository open on every keystroke of every caller.
  func worktreeContaining(_ path: String) -> (worktree: Worktree, relativePath: String)? {
    var best: (worktree: Worktree, root: String)?
    for worktree in worktrees {
      let root = worktree.url.standardizedFileURL.resolvingSymlinksInPath().path
      guard path == root || path.hasPrefix(root + "/") else { continue }
      if best == nil || root.count > best!.root.count { best = (worktree, root) }
    }
    guard let best else { return nil }
    let relative = path == best.root ? "" : String(path.dropFirst(best.root.count + 1))
    return (best.worktree, relative)
  }

  /// Whether a path relative to a worktree names the repository rather than the checkout's
  /// contents. Everything under `.git` is the repository — the line the files panel and the
  /// watchers already draw — so a COMMIT_EDITMSG there must not become a phantom row of the
  /// checkout it configures: it opens as an outside file instead (see
  /// `WorkspaceWindowController.openPath`). For a linked worktree the same files live under the
  /// *main* checkout's `.git/worktrees/<name>/`, which this rule reaches through main's root.
  static func isRepositoryInternal(_ relativePath: String) -> Bool {
    relativePath == ".git" || relativePath.hasPrefix(".git/")
  }

  // MARK: - Restoration

  /// Only "which worktrees are open" and a little UI state are ours to keep. Worktrees belong
  /// to git and sessions belong to Claude Code; storing either here would create a second
  /// copy that can disagree with the real one — and storing sessions is exactly what let a
  /// failed restore write an empty list back over the good one.
  ///
  /// What is left is paths and strings, which is what AppKit's restorable state handles
  /// well. Keeping it here rather than in our own file means window geometry, Space
  /// assignment and contents all restore together, and a second window can hold a
  /// different set of worktrees without any of them fighting over one global file.
  private enum Key {
    static let worktreePaths = "worktrees.paths"
    static let worktreeIDs = "worktrees.ids"
    static let selectedWorktreeID = "selectedWorktreeID"
    static let selectedSessionID = "selectedSessionID"
    static let columnWidths = "columnWidths"
    static let historyHeight = "historyHeight"
    static let railFolded = "folds.rail"
    static let filesPanelFolded = "folds.filesPanel"
    static let historyFolded = "folds.history"
    static let groupIDs = "rail.groupIDs"
    static let groupNames = "rail.groupNames"
    static let membershipPaths = "rail.membershipPaths"
    static let membershipGroups = "rail.membershipGroups"
    static let railOrder = "rail.order"
    static let collapsedGroups = "rail.collapsedGroups"
    static let collapsedFamilies = "rail.collapsedFamilies"
    static let collapsedRepositories = "rail.collapsedRepositories"
    // How the rail orders sessions: "instructed", "branch" or "tag", and the tag's kind beside it.
    static let railSort = "rail.sort"
    static let railSortKind = "rail.sortKind"
    // Keyed by repository id since the rail lists sessions under the repository alone; a key
    // saved by worktree id names nothing now and leaves its Archived folded, which is its default.
    static let expandedArchives = "rail.expandedArchives"
    static let queueSessionIDs = "queue.ids"
    static let queueMessages = "queue.messages"
    static let draftSessionIDs = "draft.ids"
    static let draftTexts = "draft.texts"
    static let modMemorySessionIDs = "modMemory.sessionIDs"
    static let modMemories = "modMemory.json"
    // The rail's dot (`DotFacts`): whether each session's engine was up, why not, how its last
    // turn ended.
    static let dotSessionIDs = "dot.ids"
    static let dotUp = "dot.up"
    static let dotDown = "dot.down"
    static let dotTurnEnd = "dot.turnEnd"
    // Sessions whose worktree git stopped listing: the worktree, for the row's mark and for where
    // the transcript is filed, and the checkout the session was put on.
    static let strandedIDs = "stranded.ids"
    static let strandedPaths = "stranded.paths"
    static let strandedBranches = "stranded.branches"
    static let strandedHomes = "stranded.homes"
    static let strandedRepositories = "stranded.repositories"
    // Each model stays with its own capabilities in a per-session JSON string.
    static let rosters = "roster.json"
    // Earlier windows used parallel arrays without effort choices.
    static let rosterSessionIDs = "roster.ids"
    static let rosterValues = "roster.values"
    static let rosterNames = "roster.names"
    static let rosterResolved = "roster.resolved"
    // Terminals: the shell process is volatile, but enough rides restoration to bring one back on
    // the same desk (keyed by its session, whose id is Claude Code's), in the same directory,
    // with its scrollback replayed and its history session picked up. The label is derived from
    // the directory, not stored. Bounded scrollback; the fresh shell starts below it on display.
    static let terminalDeskIDs = "terminals.deskIDs"
    static let terminalDirectories = "terminals.directories"
    static let terminalSessionIDs = "terminals.sessionIDs"
    static let terminalScrollbacks = "terminals.scrollbacks"
    // Web tabs: keyed by desk like the terminals, the address and title so the tab can be named
    // and found before it loads, and WebKit's own interaction state — the back/forward list and
    // scroll — carried opaque, base64 so it rides as a string like everything else.
    static let browserDeskIDs = "browsers.deskIDs"
    static let browserURLs = "browsers.urls"
    static let browserTitles = "browsers.titles"
    static let browserStates = "browsers.states"
    /// Each tab's own id, so one the agent was given still names it after a relaunch.
    static let browserTabIDs = "browsers.tabIDs"
    // File tabs: the desk they stand on, then the worktree and the path relative to it, which is
    // the whole of a buffer's identity. Nothing of the text rides along — an unsaved edit is
    // answered for before the window goes, so what comes back is the file as it stands on disk.
    static let fileDeskIDs = "files.deskIDs"
    static let fileWorktreeIDs = "files.worktreeIDs"
    static let filePaths = "files.paths"
    /// "1" where the tab is a Markdown file's preview rather than its source. A list of its own
    /// beside the paths rather than a mark inside them, so a state saved before previews existed
    /// reads as every tab being the source, which is what it was.
    static let fileRendered = "files.rendered"
    // Commit tabs: the desk they stand on and the oid, which is the tab's identity.
    static let commitDeskIDs = "commits.deskIDs"
    static let commitOids = "commits.oids"
    // Machine tabs: the tab's own id (the one the agent was given), the desk, the session
    // machine's id and name, and the template's name the tab shows. The machine is saved beside
    // its disk, so this is all it takes to find it again.
    static let machineTabIDs = "machines.tabIDs"
    static let machineDeskIDs = "machines.deskIDs"
    static let machineIDs = "machines.ids"
    static let machineNames = "machines.names"
    static let machineTitles = "machines.titles"
    static let machinesStopped = "machines.stopped"
    // The strip's order across every kind, so a dragged tab does not spring back on relaunch:
    // one row per restorable tab, in strip order — the four lists above are saved in that same
    // order, which is what makes a row's kind enough to name its tab.
    static let tabOrderDeskIDs = "tabs.orderDeskIDs"
    static let tabOrderKinds = "tabs.orderKinds"
    // Which tab was showing on each desk's strip, as its place in that strip — one row per desk
    // that had one, since coming back to a session is the same act whether the window was
    // restarted in between or not.
    static let tabSelectedDeskIDs = "tabs.selectedDeskIDs"
    static let tabSelectedIndexes = "tabs.selectedIndexes"
    // A window saved before desks were sessions' keyed every tab by its worktree instead. Read
    // once, on the first launch after, and handed to the sessions there (see `adoptLegacyDesks`).
    enum Legacy {
      static let terminalWorktreeIDs = "terminals.worktreeIDs"
      static let browserWorktreeIDs = "browsers.worktreeIDs"
      static let commitWorktreeIDs = "commits.worktreeIDs"
      static let tabOrderWorktreeIDs = "tabs.orderWorktreeIDs"
      static let tabSelectedWorktreeIDs = "tabs.selectedWorktreeIDs"
      // What is now each session's note (`SessionNotesStore`) rode here, keyed by session id in
      // parallel arrays. Read once, on the first launch after, and handed to the store
      // (see `importLegacyNotes`).
      static let archivedSessionIDs = "rail.archivedSessions"
      static let prefSessionIDs = "sessionPrefs.ids"
      static let prefModes = "sessionPrefs.modes"
      static let prefEfforts = "sessionPrefs.efforts"
      static let prefModels = "sessionPrefs.models"
      static let tagSessionIDs = "tags.ids"
      static let tagValues = "tags.values"
      static let originSessionIDs = "origin.ids"
      static let originParents = "origin.parents"
      static let originNames = "origin.names"
      static let originDetached = "origin.detached"
      static let originFamilies = "origin.families"
      static let instructedSessionIDs = "instructed.ids"
      static let instructedDates = "instructed.dates"
    }
  }

  /// The tabs come from the desk, which owns them; they are passed in rather than read off the
  /// model because the model has no view to read them from. `terminals` too, when given: the
  /// model's list is in the order they were opened, and the desk's is the order they stand in,
  /// which is the one to come back in. `tabOrder` is the strip order the four lists are in, and
  /// `selectedTabIndexes` is the place in it that was showing, per desk.
  func encodeState(
    to coder: NSCoder, browserTabs: [BrowserTabState] = [], terminals: [TerminalSession]? = nil,
    fileTabs: [FileTabState] = [], commitTabs: [CommitTabState] = [],
    machineTabs: [MachineTabState] = [],
    tabOrder: [RestoredTabOrder] = [], selectedTabIndexes: [UUID: Int] = [:]
  ) {
    coder.encode(groups.map(\.id) as NSArray, forKey: Key.groupIDs)
    coder.encode(groups.map(\.name) as NSArray, forKey: Key.groupNames)
    coder.encode(groups.flatMap(\.repositoryIDs) as NSArray, forKey: Key.membershipPaths)
    coder.encode(
      groups.flatMap { group in group.repositoryIDs.map { _ in group.id } } as NSArray,
      forKey: Key.membershipGroups)
    coder.encode(topLevelOrder as NSArray, forKey: Key.railOrder)
    coder.encode(Array(collapsedGroups) as NSArray, forKey: Key.collapsedGroups)
    coder.encode(Array(collapsedFamilies) as NSArray, forKey: Key.collapsedFamilies)
    let terminals = terminals ?? self.terminals
    coder.encode(worktrees.map(\.url.path) as NSArray, forKey: Key.worktreePaths)
    coder.encode(worktrees.map(\.id.uuidString) as NSArray, forKey: Key.worktreeIDs)
    coder.encode(selectedWorktreeID?.uuidString ?? "", forKey: Key.selectedWorktreeID)
    // The session being looked at is as much "where you were" as the worktree it sits in.
    // The session itself stays disk-derived; only the pointer is stored, and one that no
    // longer resolves after a restart falls back to the most recently active session.
    coder.encode(selectedSessionID?.uuidString ?? "", forKey: Key.selectedSessionID)
    coder.encode(columnWidths.map(NSNumber.init(value:)) as NSArray, forKey: Key.columnWidths)
    coder.encode(historyHeight, forKey: Key.historyHeight)
    coder.encode(columnFolds.rail, forKey: Key.railFolded)
    coder.encode(columnFolds.filesPanel, forKey: Key.filesPanelFolded)
    coder.encode(columnFolds.history, forKey: Key.historyFolded)
    coder.encode(Array(collapsedRepositories) as NSArray, forKey: Key.collapsedRepositories)
    coder.encode(Array(expandedArchives) as NSArray, forKey: Key.expandedArchives)
    switch railSort {
    case .lastInstructed: coder.encode("instructed" as NSString, forKey: Key.railSort)
    case .branch: coder.encode("branch" as NSString, forKey: Key.railSort)
    case .tag(let kind):
      coder.encode("tag" as NSString, forKey: Key.railSort)
      coder.encode(kind as NSString, forKey: Key.railSortKind)
    }
    // Type-ahead the agent has not consumed yet: kept per session so a restart does not throw
    // away lines you queued while it was working. Restored as drafts, not re-sent (see
    // applyRestoredPrefs) — nested arrays because a queued line can itself contain newlines.
    // This is where a queued line flattens: restorable state holds strings, so its attachments
    // ride as paths rather than being dropped (see `QueuedMessage.flattened`).
    let withQueue = sessions.filter { !$0.queuedMessages.isEmpty }
    coder.encode(withQueue.map(\.id.uuidString) as NSArray, forKey: Key.queueSessionIDs)
    coder.encode(
      withQueue.map { $0.queuedMessages.map(\.flattened) as NSArray } as NSArray,
      forKey: Key.queueMessages)

    // The composer draft you were part-way through typing, kept per session so a restart does
    // not lose it. Parallel string arrays, a map rather than a list like the queue above.
    let withDraft = sessions.filter { !$0.draft.isEmpty }
    coder.encode(withDraft.map(\.id.uuidString) as NSArray, forKey: Key.draftSessionIDs)
    coder.encode(withDraft.map(\.draft) as NSArray, forKey: Key.draftTexts)

    // What the mods last drew, per session, so a relaunch shows it marked as old rather than
    // nothing until the session is started. The drafts' map-not-list rule.
    let memories = sessions.compactMap { session in session.modMemory.json.map { (session.id, $0) }
    }
    coder.encode(memories.map(\.0.uuidString) as NSArray, forKey: Key.modMemorySessionIDs)
    coder.encode(memories.map(\.1) as NSArray, forKey: Key.modMemories)

    // The dot's facts as they stand (`DotFacts`); what reading them back makes of an engine that
    // was up is `AgentSession.restoreDown`'s. What a repository closed this run left is carried
    // forward, so opening it again — this run or a later one — finds it.
    let here = Set(sessions.map(\.id.uuidString))
    let dots =
      sessions.map { ($0.id.uuidString, $0.dotFacts) }
      + restoredDots.filter { !here.contains($0.key) }.sorted { $0.key < $1.key }
      .map { ($0.key, $0.value) }
    coder.encode(dots.map(\.0) as NSArray, forKey: Key.dotSessionIDs)
    coder.encode(dots.map { $0.1.up ? "1" : "" } as NSArray, forKey: Key.dotUp)
    coder.encode(dots.map { $0.1.down?.rawValue ?? "" } as NSArray, forKey: Key.dotDown)
    coder.encode(dots.map { $0.1.turnEnd?.rawValue ?? "" } as NSArray, forKey: Key.dotTurnEnd)

    // A stranding is kept while its session is here, and carried forward untouched while its
    // repository is not open in this window, so opening it again finds the session.
    var strandings: [UUID: Stranding] = [:]
    let openRepositories = Set(repositories.map(\.id))
    for (id, mark) in restoredStrandings where !openRepositories.contains(mark.repositoryID) {
      strandings[id] = mark
    }
    for session in sessions {
      guard let mark = session.goneWorktree else { continue }
      strandings[session.id] = Stranding(
        worktree: mark, home: session.worktreeID,
        repositoryID: worktree(id: session.worktreeID)?.repositoryID ?? "")
    }
    let stranded = strandings.sorted { $0.key.uuidString < $1.key.uuidString }
    coder.encode(stranded.map(\.key.uuidString) as NSArray, forKey: Key.strandedIDs)
    coder.encode(
      stranded.map(\.value.worktree.url.path) as NSArray, forKey: Key.strandedPaths)
    coder.encode(
      stranded.map { $0.value.worktree.branch ?? "" } as NSArray, forKey: Key.strandedBranches)
    coder.encode(stranded.map(\.value.home.uuidString) as NSArray, forKey: Key.strandedHomes)
    coder.encode(
      stranded.map(\.value.repositoryID) as NSArray, forKey: Key.strandedRepositories)

    let encoder = JSONEncoder()
    let rosters = sessions.compactMap { session -> String? in
      guard let roster = roster(for: session), let data = try? encoder.encode(roster) else {
        return nil
      }
      return String(decoding: data, as: UTF8.self)
    }
    coder.encode(rosters as NSArray, forKey: Key.rosters)

    coder.encode(terminals.map(\.deskID.uuidString) as NSArray, forKey: Key.terminalDeskIDs)
    coder.encode(terminals.map(\.currentDirectoryPath) as NSArray, forKey: Key.terminalDirectories)
    coder.encode(terminals.map(\.sessionID) as NSArray, forKey: Key.terminalSessionIDs)
    coder.encode(terminals.map { $0.scrollbackText() } as NSArray, forKey: Key.terminalScrollbacks)

    coder.encode(browserTabs.map(\.deskID.uuidString) as NSArray, forKey: Key.browserDeskIDs)
    coder.encode(browserTabs.map(\.url) as NSArray, forKey: Key.browserURLs)
    coder.encode(browserTabs.map(\.title) as NSArray, forKey: Key.browserTitles)
    coder.encode(
      browserTabs.map { $0.interactionState?.base64EncodedString() ?? "" } as NSArray,
      forKey: Key.browserStates)
    coder.encode(
      browserTabs.map { $0.tabID?.uuidString ?? "" } as NSArray, forKey: Key.browserTabIDs)

    coder.encode(fileTabs.map(\.deskID.uuidString) as NSArray, forKey: Key.fileDeskIDs)
    coder.encode(fileTabs.map(\.worktreeID.uuidString) as NSArray, forKey: Key.fileWorktreeIDs)
    coder.encode(fileTabs.map(\.path) as NSArray, forKey: Key.filePaths)
    coder.encode(fileTabs.map { $0.rendered ? "1" : "" } as NSArray, forKey: Key.fileRendered)

    coder.encode(commitTabs.map(\.deskID.uuidString) as NSArray, forKey: Key.commitDeskIDs)
    coder.encode(commitTabs.map(\.oid) as NSArray, forKey: Key.commitOids)

    coder.encode(
      machineTabs.map(\.tabID.uuidString) as NSArray, forKey: Key.machineTabIDs)
    coder.encode(machineTabs.map(\.deskID.uuidString) as NSArray, forKey: Key.machineDeskIDs)
    coder.encode(machineTabs.map(\.machineID) as NSArray, forKey: Key.machineIDs)
    coder.encode(machineTabs.map(\.name) as NSArray, forKey: Key.machineNames)
    coder.encode(machineTabs.map(\.title) as NSArray, forKey: Key.machineTitles)
    coder.encode(machineTabs.map { $0.stopped ? "1" : "0" } as NSArray, forKey: Key.machinesStopped)

    coder.encode(tabOrder.map(\.deskID.uuidString) as NSArray, forKey: Key.tabOrderDeskIDs)
    coder.encode(tabOrder.map(\.kind.rawValue) as NSArray, forKey: Key.tabOrderKinds)
    // Sorted, because a dictionary has no order and two runs of the same desk should write the
    // same state.
    let selected = selectedTabIndexes.sorted { $0.key.uuidString < $1.key.uuidString }
    coder.encode(selected.map(\.key.uuidString) as NSArray, forKey: Key.tabSelectedDeskIDs)
    coder.encode(
      selected.map { NSNumber(value: $0.value) } as NSArray, forKey: Key.tabSelectedIndexes)
  }

  func decodeState(from coder: NSCoder) {
    groups = zip(strings(coder, Key.groupIDs), strings(coder, Key.groupNames)).map {
      RailGroup(id: $0.0, name: $0.1)
    }
    var memberships = Set<String>()
    for (path, groupID) in zip(
      strings(coder, Key.membershipPaths), strings(coder, Key.membershipGroups))
    {
      if let index = groups.firstIndex(where: { $0.id == groupID }),
        memberships.insert(path).inserted
      {
        groups[index].repositoryIDs.append(path)
      }
    }
    railOrder = strings(coder, Key.railOrder)
    collapsedGroups = Set(strings(coder, Key.collapsedGroups))
    collapsedFamilies = Set(strings(coder, Key.collapsedFamilies))
    let paths = strings(coder, Key.worktreePaths)
    let ids = strings(coder, Key.worktreeIDs)
    var seen = Set<String>()
    repositories = []
    for (path, idString) in zip(paths, ids) {
      guard let id = UUID(uuidString: idString) else { continue }
      let url = URL(fileURLWithPath: path)
      var isDirectory: ObjCBool = false
      guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory),
        isDirectory.boolValue,
        seen.insert(url.standardizedFileURL.path).inserted
      else { continue }
      let repo = repository(forID: Git.repository(at: url) ?? url.standardizedFileURL.path)
      repo.add(Worktree(id: id, url: url, branch: Git.currentBranch(at: url), repository: repo))
    }

    // Restored worktrees are built inline above rather than through addWorktree, so reconcile
    // watchers here too — otherwise the set opened last session would come back unwatched.
    syncWatchers()

    if let selected = coder.decodeObject(of: NSString.self, forKey: Key.selectedWorktreeID)
      as String?,
      let id = UUID(uuidString: selected)
    {
      selectedWorktreeID = id
    }
    // Sessions do not exist yet at this point — discovery builds them later. The pointer is
    // held anyway; `selectedSession` matches it once the session list is rebuilt.
    if let selected = coder.decodeObject(of: NSString.self, forKey: Key.selectedSessionID)
      as String?,
      let id = UUID(uuidString: selected)
    {
      selectedSessionID = id
    }
    historyHeight = coder.decodeDouble(forKey: Key.historyHeight)
    columnFolds = ColumnFolds(
      rail: coder.decodeBool(forKey: Key.railFolded),
      filesPanel: coder.decodeBool(forKey: Key.filesPanelFolded),
      history: coder.decodeBool(forKey: Key.historyFolded))
    columnWidths =
      (coder.decodeArrayOfObjects(ofClass: NSNumber.self, forKey: Key.columnWidths) ?? [])
      .map(\.doubleValue)
    collapsedRepositories = Set(strings(coder, Key.collapsedRepositories))
    expandedArchives = Set(strings(coder, Key.expandedArchives))
    let sort = coder.decodeObject(of: NSString.self, forKey: Key.railSort) as String?
    let sortKind = coder.decodeObject(of: NSString.self, forKey: Key.railSortKind) as String?
    switch sort {
    case "branch": railSort = .branch
    case "tag": railSort = sortKind.map { .tag($0) } ?? .lastInstructed
    default: railSort = .lastInstructed
    }
    importLegacyNotes(from: coder)

    let queueIDs = strings(coder, Key.queueSessionIDs)
    let queueBlocks =
      (coder.decodeObject(of: [NSArray.self, NSString.self], forKey: Key.queueMessages)
        as? [[String]]) ?? []
    restoredQueues = [:]
    for (index, idString) in queueIDs.enumerated() where index < queueBlocks.count {
      restoredQueues[idString] = queueBlocks[index]
    }

    let draftIDs = strings(coder, Key.draftSessionIDs)
    let draftTexts = strings(coder, Key.draftTexts)
    restoredDrafts = [:]
    for (index, idString) in draftIDs.enumerated() where index < draftTexts.count {
      restoredDrafts[idString] = draftTexts[index]
    }

    let memoryIDs = strings(coder, Key.modMemorySessionIDs)
    let memoryTexts = strings(coder, Key.modMemories)
    restoredModMemories = [:]
    for (index, idString) in memoryIDs.enumerated() where index < memoryTexts.count {
      restoredModMemories[idString] = memoryTexts[index]
    }

    let dotIDs = strings(coder, Key.dotSessionIDs)
    let dotUp = strings(coder, Key.dotUp)
    let dotDown = strings(coder, Key.dotDown)
    let dotTurnEnd = strings(coder, Key.dotTurnEnd)
    restoredDots = [:]
    for (index, idString) in dotIDs.enumerated()
    where index < dotUp.count && index < dotDown.count && index < dotTurnEnd.count {
      restoredDots[idString] = DotFacts(
        up: dotUp[index] == "1", down: DownReason(rawValue: dotDown[index]),
        turnEnd: TurnEnd(rawValue: dotTurnEnd[index]))
    }

    // Before discovery, which is what reads them: a stranded session is found nowhere else.
    let strandedIDs = strings(coder, Key.strandedIDs)
    let strandedPaths = strings(coder, Key.strandedPaths)
    let strandedBranches = strings(coder, Key.strandedBranches)
    let strandedHomes = strings(coder, Key.strandedHomes)
    let strandedRepositories = strings(coder, Key.strandedRepositories)
    restoredStrandings = [:]
    for (index, idString) in strandedIDs.enumerated()
    where index < strandedPaths.count && index < strandedHomes.count
      && index < strandedRepositories.count
    {
      guard let id = UUID(uuidString: idString), let home = UUID(uuidString: strandedHomes[index])
      else { continue }
      let branch = index < strandedBranches.count ? strandedBranches[index] : ""
      restoredStrandings[id] = Stranding(
        worktree: GoneWorktree(
          url: URL(fileURLWithPath: strandedPaths[index]), branch: branch.isEmpty ? nil : branch),
        home: home, repositoryID: strandedRepositories[index])
    }

    restoreRosters(from: coder)

    // The tabs, each keyed by the desk it stands on. A state saved before desks were sessions'
    // names a worktree in that slot instead; it is read the same way and handed over below, once
    // discovery has built the sessions there is to hand it to.
    let legacy =
      !coder.containsValue(forKey: Key.tabOrderDeskIDs)
      && coder.containsValue(forKey: Key.Legacy.tabOrderWorktreeIDs)
    func desks(_ key: String, legacy legacyKey: String) -> [String] {
      strings(coder, legacy ? legacyKey : key)
    }

    // Terminals: rebuild the pending list keyed by desk. The live TerminalSessions are made by the
    // controller (it wires the callbacks) once this returns — see materializeRestoredTerminals.
    let terminalDesks = desks(Key.terminalDeskIDs, legacy: Key.Legacy.terminalWorktreeIDs)
    let terminalDirectories = strings(coder, Key.terminalDirectories)
    let terminalSessionIDs = strings(coder, Key.terminalSessionIDs)
    let terminalScrollbacks = strings(coder, Key.terminalScrollbacks)
    pendingRestoredTerminals = []
    for (index, idString) in terminalDesks.enumerated() {
      guard let deskID = UUID(uuidString: idString) else { continue }
      let directory = index < terminalDirectories.count ? terminalDirectories[index] : ""
      let sessionID = index < terminalSessionIDs.count ? terminalSessionIDs[index] : ""
      let scrollback = index < terminalScrollbacks.count ? terminalScrollbacks[index] : ""
      pendingRestoredTerminals.append((deskID, directory, sessionID, scrollback))
    }

    let browserDesks = desks(Key.browserDeskIDs, legacy: Key.Legacy.browserWorktreeIDs)
    let browserURLs = strings(coder, Key.browserURLs)
    let browserTitles = strings(coder, Key.browserTitles)
    let browserStates = strings(coder, Key.browserStates)
    let browserTabIDs = strings(coder, Key.browserTabIDs)
    pendingRestoredBrowserTabs = []
    for (index, idString) in browserDesks.enumerated() {
      guard let deskID = UUID(uuidString: idString), index < browserURLs.count else { continue }
      let state = index < browserStates.count ? browserStates[index] : ""
      pendingRestoredBrowserTabs.append(
        BrowserTabState(
          deskID: deskID, url: browserURLs[index],
          title: index < browserTitles.count ? browserTitles[index] : "",
          interactionState: state.isEmpty ? nil : Data(base64Encoded: state),
          tabID: index < browserTabIDs.count ? UUID(uuidString: browserTabIDs[index]) : nil))
    }

    // A file tab's worktree is its buffer's, so it is in both shapes; only the desk is new.
    let fileWorktrees = strings(coder, Key.fileWorktreeIDs)
    let fileDesks = legacy ? fileWorktrees : strings(coder, Key.fileDeskIDs)
    let filePaths = strings(coder, Key.filePaths)
    let fileRendered = strings(coder, Key.fileRendered)
    pendingRestoredFileTabs = []
    for (index, idString) in fileDesks.enumerated()
    where index < filePaths.count && index < fileWorktrees.count {
      guard let deskID = UUID(uuidString: idString),
        let worktreeID = UUID(uuidString: fileWorktrees[index]), !filePaths[index].isEmpty
      else { continue }
      pendingRestoredFileTabs.append(
        FileTabState(
          deskID: deskID, worktreeID: worktreeID, path: filePaths[index],
          rendered: index < fileRendered.count && fileRendered[index] == "1"))
    }

    let commitDesks = desks(Key.commitDeskIDs, legacy: Key.Legacy.commitWorktreeIDs)
    let commitOids = strings(coder, Key.commitOids)
    pendingRestoredCommitTabs = []
    for (index, idString) in commitDesks.enumerated() where index < commitOids.count {
      guard let deskID = UUID(uuidString: idString), !commitOids[index].isEmpty else { continue }
      pendingRestoredCommitTabs.append(CommitTabState(deskID: deskID, oid: commitOids[index]))
    }

    let machineTabIDs = strings(coder, Key.machineTabIDs)
    let machineDesks = strings(coder, Key.machineDeskIDs)
    let machineIDs = strings(coder, Key.machineIDs)
    let machineNames = strings(coder, Key.machineNames)
    let machineTitles = strings(coder, Key.machineTitles)
    let machinesStopped = strings(coder, Key.machinesStopped)
    pendingRestoredMachineTabs = []
    for (index, idString) in machineDesks.enumerated()
    where index < machineIDs.count && index < machineNames.count && index < machineTitles.count
      && index < machineTabIDs.count
    {
      guard let deskID = UUID(uuidString: idString), !machineIDs[index].isEmpty,
        let tabID = UUID(uuidString: machineTabIDs[index])
      else { continue }
      pendingRestoredMachineTabs.append(
        MachineTabState(
          tabID: tabID, deskID: deskID, machineID: machineIDs[index], name: machineNames[index],
          title: machineTitles[index],
          stopped: index < machinesStopped.count && machinesStopped[index] == "1"))
    }

    let orderDesks = desks(Key.tabOrderDeskIDs, legacy: Key.Legacy.tabOrderWorktreeIDs)
    let orderKinds = strings(coder, Key.tabOrderKinds)
    pendingRestoredTabOrder = []
    for (index, idString) in orderDesks.enumerated() where index < orderKinds.count {
      guard let deskID = UUID(uuidString: idString),
        let kind = RestoredTabOrder.Kind(rawValue: orderKinds[index])
      else { continue }
      pendingRestoredTabOrder.append(RestoredTabOrder(deskID: deskID, kind: kind))
    }

    // The place in each strip that was showing. Kept for the desk to consume rather than applied
    // here: the tabs are not on it yet, and the reload that puts them there is what would
    // otherwise choose for it.
    let selectedDesks = desks(Key.tabSelectedDeskIDs, legacy: Key.Legacy.tabSelectedWorktreeIDs)
    let selectedIndexes =
      (coder.decodeArrayOfObjects(ofClass: NSNumber.self, forKey: Key.tabSelectedIndexes) ?? [])
      .map(\.intValue)
    pendingRestoredTabSelection = [:]
    for (index, idString) in selectedDesks.enumerated() where index < selectedIndexes.count {
      guard let deskID = UUID(uuidString: idString), selectedIndexes[index] >= 0 else { continue }
      pendingRestoredTabSelection[deskID] = selectedIndexes[index]
    }

    // The session list is never stored — it is read back off disk every time.
    discoverSessions()
    if legacy { adoptLegacyDesks() }
  }

  /// Hand a state saved per worktree to the sessions, once — on the first launch after desks
  /// became sessions'. A worktree's tabs go to the session instructed most recently there. One
  /// with no session keeps only its web tabs, which go to the repository's most recent session:
  /// a page is the one tab that costs something to find again, where a file is a click in the
  /// files panel and a terminal is a fresh shell either way. A desk handed tabs from a worktree
  /// other than its own drops their saved order and showing tab, since those name places in a
  /// strip that is not the one the desk now has.
  private func adoptLegacyDesks() {
    var owner: [UUID: UUID] = [:]
    var webOwner: [UUID: UUID] = [:]
    for worktree in worktrees {
      if let session = latestSession(inWorktree: worktree.id) {
        owner[worktree.id] = session.id
        webOwner[worktree.id] = session.id
      } else if let session = sessions.filter({
        self.worktree(id: $0.worktreeID)?.repositoryID == worktree.repositoryID
      }).max(by: { $0.lastInstructedAt < $1.lastInstructedAt }) {
        webOwner[worktree.id] = session.id
      }
    }
    let rearranged = Set(
      pendingRestoredBrowserTabs.compactMap { tab -> UUID? in
        guard owner[tab.deskID] == nil else { return nil }
        return webOwner[tab.deskID]
      })

    pendingRestoredTerminals = pendingRestoredTerminals.compactMap { terminal in
      owner[terminal.deskID].map {
        (deskID: $0, terminal.directory, terminal.sessionID, terminal.scrollback)
      }
    }
    pendingRestoredBrowserTabs = pendingRestoredBrowserTabs.compactMap { tab in
      guard let deskID = webOwner[tab.deskID] else { return nil }
      var tab = tab
      tab.deskID = deskID
      return tab
    }
    pendingRestoredFileTabs = pendingRestoredFileTabs.compactMap { tab in
      guard let deskID = owner[tab.deskID] else { return nil }
      var tab = tab
      tab.deskID = deskID
      return tab
    }
    pendingRestoredCommitTabs = pendingRestoredCommitTabs.compactMap { tab in
      guard let deskID = owner[tab.deskID] else { return nil }
      var tab = tab
      tab.deskID = deskID
      return tab
    }
    pendingRestoredTabOrder = pendingRestoredTabOrder.compactMap { row in
      guard let deskID = owner[row.deskID], !rearranged.contains(deskID) else { return nil }
      return RestoredTabOrder(deskID: deskID, kind: row.kind)
    }
    var selection: [UUID: Int] = [:]
    for (worktreeID, index) in pendingRestoredTabSelection {
      guard let deskID = owner[worktreeID], !rearranged.contains(deskID) else { continue }
      selection[deskID] = index
    }
    pendingRestoredTabSelection = selection
  }

  private func restoreRosters(from coder: NSCoder) {
    restoredRosters = [:]
    if coder.containsValue(forKey: Key.rosters) {
      let decoder = JSONDecoder()
      for json in strings(coder, Key.rosters) {
        guard let roster = try? decoder.decode(SavedRoster.self, from: Data(json.utf8)) else {
          continue
        }
        restoredRosters[roster.sessionID] = roster
      }
      return
    }
    // Legacy archives can have short name or resolved-id arrays.
    let rosterIDs = strings(coder, Key.rosterSessionIDs)
    let rosterValues = nestedStrings(coder, Key.rosterValues)
    let rosterNames = nestedStrings(coder, Key.rosterNames)
    let rosterResolved = nestedStrings(coder, Key.rosterResolved)
    for (index, idString) in rosterIDs.enumerated() where index < rosterValues.count {
      let values = rosterValues[index]
      let names = index < rosterNames.count ? rosterNames[index] : []
      let resolved = index < rosterResolved.count ? rosterResolved[index] : []
      let models = values.enumerated().map { i, value in
        AgentModel(
          value: value,
          displayName: i < names.count ? names[i] : value,
          resolvedModel: i < resolved.count ? resolved[i] : value)
      }
      restoredRosters[idString] = SavedRoster(
        sessionID: idString, models: models, resolvedDefault: nil)
    }
  }

  private func strings(_ coder: NSCoder, _ key: String) -> [String] {
    (coder.decodeArrayOfObjects(ofClass: NSString.self, forKey: key) ?? []).map { $0 as String }
  }

  /// An array of string arrays — the shape used for per-session nested values (queued lines, each
  /// session's roster fields). Decoding the outer and inner `NSArray`/`NSString` in one call.
  private func nestedStrings(_ coder: NSCoder, _ key: String) -> [[String]] {
    (coder.decodeObject(of: [NSArray.self, NSString.self], forKey: key) as? [[String]]) ?? []
  }
}

// MARK: - Session notes

extension Workspace {
  /// Something a session's note is made of changed; save at the end of this turn of the run loop,
  /// once however many changes it carries.
  func notesChanged() {
    guard !notesSavePending else { return }
    notesSavePending = true
    DispatchQueue.main.async { [weak self] in self?.saveNotes() }
  }

  /// Write every live session's note to its repository's file. Only the live sessions: a session
  /// of a repository this window does not hold is not this window's to speak for.
  func saveNotes() {
    notesSavePending = false
    var byRepository: [String: [UUID: SessionNote]] = [:]
    for session in sessions {
      guard let repository = worktree(id: session.worktreeID)?.repositoryID else { continue }
      byRepository[repository, default: [:]][session.id] = note(for: session)
    }
    for (repository, notes) in byRepository { self.notes.update(notes, inRepository: repository) }
  }

  /// What `session` would be written down as.
  func note(for session: AgentSession) -> SessionNote {
    var codex: SessionNote.Codex?
    if session.engine == .codex,
      let directory = transcriptHome(of: session)?.standardizedFileURL.path
    {
      guard
        session.codexThread != nil || !session.previousCodexThreads.isEmpty
          || !session.draft.isEmpty || !session.queuedMessages.isEmpty
      else {
        return SessionNote()
      }
      codex = SessionNote.Codex(
        directory: directory, thread: session.codexThread,
        sandbox: session.codexSandbox.rawValue,
        previous: session.previousCodexThreads.isEmpty ? nil : session.previousCodexThreads,
        archived: session.pendingArchive == nil && archivedSessionIDs.contains(session.id)
          ? true : nil)
    }
    return SessionNote(
      tags: session.tags.isEmpty ? nil : session.tags,
      pullRequests: session.pullRequests.isEmpty ? nil : session.pullRequests,
      pendingArchive: session.pendingArchive,
      instructedAt: session.lastInstructedAt == .distantPast ? nil : session.lastInstructedAt,
      origin: session.origin.map {
        SessionNote.Origin(
          parentID: $0.parentID, name: $0.name, detached: $0.detached ? true : nil,
          familyID: $0.familyID, placed: $0.placed ? true : nil)
      },
      permissionMode: session.permissionMode == AgentSession.defaultPermissionMode
        ? nil : session.permissionMode.rawValue,
      effort: session.effort == "default" ? nil : session.effort,
      // Claude remembers its own model on resume. A Codex turn carries the explicit choice.
      model: session.model == "default" ? nil : session.model,
      previousConversations: session.previousConversationIDs.isEmpty
        ? nil : session.previousConversationIDs, codex: codex)
  }

  /// Give a session discovery just built its note. `fallback` is the rail's sort key when the note
  /// has none — the transcript's mtime, which answers "when did this last emit" rather than "when
  /// did you last instruct it", so a stored stamp always wins and mtime only seeds a session no
  /// window has seen. It used to be the key outright, and it moves for reasons that are not
  /// instructions: the agent's own output, and the `last-prompt` line a quitting engine appends,
  /// which re-stamps every attached session within the same second and so reshuffled the day's
  /// rows on every restart. `transcripts` is the checkout a Claude Code session's transcript is
  /// filed under, where its archive mark is.
  func applyNote(
    to session: AgentSession, inRepository repository: String?, fallback: Date,
    transcripts: URL? = nil
  ) {
    let note = repository.flatMap { notes.note(for: session.id, inRepository: $0) } ?? SessionNote()
    if session.engine == .codex { session.previousCodexThreads = note.codex?.previous ?? [] }
    if let sandbox = note.codex?.sandbox.flatMap(CodexSandbox.init(rawValue:)) {
      session.codexSandbox = sandbox
    }
    if let mode = note.permissionMode.flatMap(PermissionMode.init(rawValue:)) {
      session.permissionMode = mode
    }
    if let effort = note.effort { session.effort = effort }
    if let model = note.model, !model.isEmpty { session.model = model }
    if let tags = note.tags { session.setTags(tags) }
    if let pullRequests = note.pullRequests { session.pullRequests = pullRequests }
    if let origin = note.origin {
      session.origin = SessionOrigin(
        parentID: origin.parentID, name: origin.name, detached: origin.detached ?? false,
        familyID: origin.familyID, placed: origin.placed ?? false)
    }
    session.previousConversationIDs = note.previousConversations ?? []
    session.lastInstructedAt = note.instructedAt ?? fallback
    session.pendingArchive = note.pendingArchive ?? note.archived
    if session.engine == .codex {
      showArchived(session.pendingArchive ?? note.codex?.archived ?? false, session)
    } else if let transcripts {
      // A mark already there was made since an earlier version's note, and stands.
      if note.pendingArchive == nil,
        ClaudeSessionStore.isArchived(id: session.id, worktree: transcripts) != nil
      {
        session.pendingArchive = nil
      }
      readArchive(of: session, transcripts: transcripts)
    } else {
      showArchived(session.pendingArchive ?? false, session)
    }
  }

  /// Take a Claude Code session's archive from its mark, which the person may have changed in
  /// another client. A decision still waiting to be filed is offered again and stands meanwhile.
  func readArchive(of session: AgentSession, transcripts: URL) {
    guard let pending = session.pendingArchive else {
      let filed = ClaudeSessionStore.isArchived(id: session.id, worktree: transcripts)
      return showArchived(filed ?? false, session)
    }
    showArchived(pending, session)
    if ClaudeSessionStore.setArchived(pending, id: session.id, worktree: transcripts) {
      session.pendingArchive = nil
    }
  }

  func showArchived(_ archived: Bool, _ session: AgentSession) {
    guard archivedSessionIDs.contains(session.id) != archived else { return }
    if archived {
      archivedSessionIDs.insert(session.id)
    } else {
      archivedSessionIDs.remove(session.id)
    }
  }

  /// `session` holds another conversation now — a reset replaced its own, or it went back to a
  /// previous one — and so another id: everything this workspace keys by the id it had moves to
  /// the one it has, so the row stays the same session. Its note moves whole, recording the old
  /// conversation among its previous ones; the side sessions it started still answer to it; its
  /// terminals stay on its desk; and its archive, its family's fold and the selection stay where
  /// they were. The family's own id (`SessionOrigin.familyID`) is left alone: it names the notes
  /// folder already handed to the family's side sessions, which would lose it.
  func conversationChanged(_ session: AgentSession, from old: UUID) {
    let new = session.id
    guard new != old else { return }
    if let repository = worktree(id: session.worktreeID)?.repositoryID {
      notes.moveNote(from: old, to: new, inRepository: repository)
    }
    if selectedSessionID == old { selectedSessionID = new }
    if archivedSessionIDs.remove(old) != nil { archivedSessionIDs.insert(new) }
    // The conversation gone to may carry a mark from when it was last the row's.
    fileArchive(session)
    if collapsedFamilies.remove(old.uuidString) != nil {
      collapsedFamilies.insert(new.uuidString)
    }
    if let stranding = restoredStrandings.removeValue(forKey: old) {
      restoredStrandings[new] = stranding
    }
    for other in sessions {
      if other.origin?.parentID == old { other.origin?.parentID = new }
      for index in other.sideNotes.indices where other.sideNotes[index].sessionID == old {
        other.sideNotes[index].sessionID = new
      }
      for index in other.carriedNotes.indices where other.carriedNotes[index].sessionID == old {
        other.carriedNotes[index].sessionID = new
      }
    }
    for terminal in terminals where terminal.deskID == old { terminal.deskID = new }
    notesChanged()
  }

  /// Whether `session` can go back to its newest previous conversation without taking an id
  /// something else has: a process the registry names as its holder — a `claude --resume` of the
  /// old conversation in a terminal, which the session's own hold never sees, since the registry
  /// keys the two ids apart — or another row here, the one such a process was adopted as. Either
  /// way the swap would put a second engine on one transcript, or two rows under one id.
  func previousConversationIsFree(
    for session: AgentSession,
    owners: [UUID: ClaudeSessionStore.SessionOwner] = ClaudeSessionStore.liveProcessOwners()
  ) -> Bool {
    if session.engine == .codex {
      guard let target = session.previousCodexThreads.last,
        codexDiscovery?.hasWriter(target.id) != true
      else { return false }
      return !sessions.contains { $0 !== session && $0.codexListingID == target.id }
    }
    guard let target = session.previousConversationIDs.last else { return false }
    if let owner = owners[target], owner.pid != session.enginePID { return false }
    return !sessions.contains { $0 !== session && $0.id == target }
  }

  /// Drop the notes of sessions Claude Code no longer has, once per repository per run — after
  /// the first discovery, which is the first moment the live sessions are known.
  func pruneNotes() {
    for repository in repositories {
      let worktreeIDs = Set(repository.worktrees.map(\.id))
      let live = Set(sessions.filter { worktreeIDs.contains($0.worktreeID) }.map(\.id))
      notes.prune(
        repository: repository.id, keeping: live, exists: transcriptExists)
    }
  }

  /// Hand what an older window state kept per session to the store, once: the keys are not
  /// written any more, so the next save drops them from the state.
  func importLegacyNotes(from coder: NSCoder) {
    typealias Legacy = Key.Legacy
    var imported: [UUID: SessionNote] = [:]
    func edit(_ idString: String, _ change: (inout SessionNote) -> Void) {
      guard let id = UUID(uuidString: idString) else { return }
      change(&imported[id, default: SessionNote()])
    }
    for idString in strings(coder, Legacy.archivedSessionIDs) {
      edit(idString) { $0.archived = true }
    }
    let modes = strings(coder, Legacy.prefModes)
    let efforts = strings(coder, Legacy.prefEfforts)
    let models = strings(coder, Legacy.prefModels)
    for (index, idString) in strings(coder, Legacy.prefSessionIDs).enumerated() {
      edit(idString) {
        $0.permissionMode = index < modes.count ? modes[index] : nil
        $0.effort = index < efforts.count ? efforts[index] : nil
        $0.model = index < models.count && !models[index].isEmpty ? models[index] : nil
      }
    }
    let tagValues = nestedStrings(coder, Legacy.tagValues)
    for (index, idString) in strings(coder, Legacy.tagSessionIDs).enumerated()
    where index < tagValues.count && !tagValues[index].isEmpty {
      edit(idString) { $0.tags = tagValues[index] }
    }
    let parents = strings(coder, Legacy.originParents)
    let names = strings(coder, Legacy.originNames)
    let detached = strings(coder, Legacy.originDetached)
    let families = strings(coder, Legacy.originFamilies)
    for (index, idString) in strings(coder, Legacy.originSessionIDs).enumerated()
    where index < parents.count {
      guard let parent = UUID(uuidString: parents[index]) else { continue }
      let name = index < names.count ? names[index] : ""
      edit(idString) {
        $0.origin = SessionNote.Origin(
          parentID: parent, name: name.isEmpty ? nil : name,
          detached: index < detached.count && detached[index] == "1" ? true : nil,
          familyID: index < families.count ? UUID(uuidString: families[index]) ?? parent : parent)
      }
    }
    let dates =
      (coder.decodeArrayOfObjects(ofClass: NSNumber.self, forKey: Legacy.instructedDates) ?? [])
      .map(\.doubleValue)
    for (index, idString) in strings(coder, Legacy.instructedSessionIDs).enumerated()
    where index < dates.count {
      edit(idString) { $0.instructedAt = Date(timeIntervalSinceReferenceDate: dates[index]) }
    }
    notes.importLegacy(imported, exists: transcriptExists)
  }
}
