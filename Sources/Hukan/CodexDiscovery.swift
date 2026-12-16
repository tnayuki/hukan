import Foundation

extension Workspace {
  /// The index and FSEvents can use the POSIX spelling even when the checkout
  /// was opened through a symlink. Foundation can strip the /private prefix.
  fileprivate var codexRoots: [String: Worktree] {
    var roots: [String: Worktree] = [:]
    for tree in worktrees {
      let path = tree.url.standardizedFileURL.path
      roots[path] = tree
      if let resolved = Self.canonicalPath(path) { roots[resolved] = tree }
    }
    return roots
  }

  /// One reader per window, independent of the processes that own active conversations.
  func syncCodexDiscovery(refresh: Bool = false) {
    guard CodexAvailability.shared.status == .available, !worktrees.isEmpty,
      let makeProcess = codexReaderProcess
    else {
      codexDiscovery = nil
      return
    }
    if let codexDiscovery {
      codexDiscovery.refresh(force: refresh)
    } else {
      let reader = CodexDiscovery(workspace: self, process: makeProcess())
      codexDiscovery = reader
      reader.start()
    }
  }

  /// Match by native thread ID. A local row already owns its desk, draft and notes before
  /// Codex assigns the ID, and two different forks can have the same sessionId.
  @discardableResult
  func mergeCodexThreads(_ entries: [CodexCatalog.Entry]) -> Bool {
    var known: [String: AgentSession] = [:]
    var previous = Set<String>()
    for session in sessions {
      if let id = session.codexListingID { known[id] = session }
      previous.formUnion(session.previousCodexThreads.map(\.id))
    }
    let roots = codexRoots
    // A newly instructed row can become the implicit selection even without
    // inserting a row. Keep the current draft in front in either case.
    let selected = selectedSession
    var newRows: [AgentSession] = []
    var changed = false
    for entry in entries where !incomingCodexThreads.contains(entry.thread.id) {
      if previous.contains(entry.thread.id) && known[entry.thread.id] == nil { continue }
      var thread = entry.thread
      guard let tree = roots[thread.cwd] else { continue }
      if let row = known[thread.id] {
        guard !row.hasLiveEngine, !row.isDeleting, !row.changingCodexConversation,
          row.worktreeID == tree.id
        else { continue }
        thread.path = thread.path ?? row.codexThread?.path
        if !entry.hasName { thread.title = row.title ?? thread.title }
        if row.updatedAt < entry.updated || thread.path != row.codexThread?.path {
          row.updatedAt = max(row.updatedAt, entry.updated)
          row.codexHistoryChanged()
        }
        if let instructed = entry.instructed, row.lastInstructedAt < instructed {
          row.lastInstructedAt = instructed
          changed = true
        }
        if row.codexThread != thread {
          row.codexThread = thread
          row.title = thread.title
          changed = true
        }
      } else {
        let row = AgentSession(worktreeID: tree.id, isDetached: true, engine: .codex)
        row.codexThread = thread
        row.title = thread.title
        row.updatedAt = entry.updated
        applyNote(
          to: row, inRepository: tree.repositoryID, fallback: entry.instructed ?? entry.updated)
        row.onHeldChange = { [weak self] in self?.onSessionsChanged?() }
        known[thread.id] = row
        newRows.append(row)
      }
    }
    if selectedSessionID == nil && (changed || !newRows.isEmpty) {
      selectedSessionID = selected?.id
    }
    if !newRows.isEmpty {
      sessions.append(contentsOf: newRows)
      if selected == nil, let selectedSession { selectedSessionID = selectedSession.id }
    }
    loadWrapUps()
    return changed || !newRows.isEmpty
  }
}

/// The server owns the index. File events are invalidations, never a source of prompts,
/// working directories, or permission to start a writer.
final class CodexDiscovery {
  private weak var workspace: Workspace?
  private let server: CodexServer
  private var home: URL?
  private var watcher: DirectoryWatcher?
  private var roots = Set<String>()
  private var listing = false
  private var repeatList = false
  private var discardList = false
  private var scheduled = false
  private var previewScheduled = false
  private var checkingWriters = false
  private var lastUsageRead: Date?
  private var usageRequest: UUID?
  private var skills: [String: [CodexSkill]] = [:]
  private var readingSkills = Set<String>()
  private var skillsGeneration = 0
  private var modelSources: [String: CodexCatalog.ModelSource] = [:]
  private var modelReads: [String: UUID] = [:]

  init(workspace: Workspace, process: Process) {
    self.workspace = workspace
    server = CodexServer(
      directory: FileManager.default.homeDirectoryForCurrentUser, process: process)
  }

  deinit { server.terminate() }

  func start() {
    server.onExit = { [weak self] _ in self?.disconnect() }
    server.onMessage = { [weak self] method, params, id in
      guard let self else { return }
      if let id { return self.server.reject(id, reason: "This client only reads Codex history.") }
      if method == "skills/changed" { self.invalidateSkills() }
      if method == "account/updated", params["threadId"] == nil {
        self.usageRequest = nil
        self.lastUsageRead = nil
        if params["reason"] as? String != "workspaceRoutingReady" {
          self.invalidateListing()
          self.modelSources.removeAll()
          self.modelReads.removeAll()
          self.workspace?.onCodexAccountUsage?(CodexUsage())
        }
        self.refreshUsage()
        self.listSoon()
      }
    }
    do {
      try server.start { [weak self] result in
        guard let self else { return }
        guard case .success(let response) = result, let path = response["codexHome"] as? String,
          path.hasPrefix("/")
        else { return self.disconnect() }
        let home = URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath()
        self.home = home
        self.watcher = DirectoryWatcher(url: home) { [weak self] in self?.changed($0) }
        self.refresh(force: true)
        self.refreshUsage()
      }
    } catch { disconnect() }
  }

  private func disconnect() {
    guard let workspace, workspace.codexDiscovery === self else { return }
    workspace.codexDiscovery = nil
  }

  /// If no turn server is running, the catalogue's account connection is enough.
  /// A live writer can deliver a newer notification before this reply arrives.
  func refreshUsage(force: Bool = false) {
    guard home != nil, usageRequest == nil, let workspace,
      workspace.onCodexAccountUsage != nil,
      !workspace.sessions.contains(where: { $0.engine == .codex && $0.hasLiveEngine })
    else { return }
    if !force, let lastUsageRead, Date().timeIntervalSince(lastUsageRead) < 60 { return }
    let request = UUID()
    usageRequest = request
    lastUsageRead = Date()
    CodexUsage.read(from: server) { [weak self] usage in
      guard let self, self.usageRequest == request else { return }
      self.usageRequest = nil
      guard let usage, let workspace = self.workspace,
        !workspace.sessions.contains(where: { $0.engine == .codex && $0.hasLiveEngine })
      else { return }
      workspace.onCodexAccountUsage?(usage)
    }
  }

  func refresh(force: Bool) {
    guard let workspace, home != nil else { return }
    let paths = Set(workspace.codexRoots.keys)
    guard force || paths != roots else { return }
    roots = paths
    if let selected = workspace.selectedSession { prepare(selected) }
    listSoon()
  }

  private func listSoon() {
    guard !scheduled else { return }
    scheduled = true
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
      guard let self else { return }
      self.scheduled = false
      self.list()
    }
  }

  /// A delayed page must not recreate a row deleted or moved to another window.
  func invalidateListing() {
    if listing { discardList = true }
  }

  func hasWriter(_ id: String) -> Bool {
    guard let home else { return false }
    return CodexCatalog.writers(in: home.appendingPathComponent("thread-writer-locks")).contains(id)
  }

  private func list() {
    guard !listing else {
      repeatList = true
      return
    }
    listing = true
    let requested = roots
    CodexCatalog.list(server: server, roots: requested) { [weak self] entries in
      guard let self, let workspace = self.workspace else { return }
      self.listing = false
      // Writes during a slow page should schedule another list, without
      // indefinitely suppressing this one while an agent keeps working.
      // A rollback creates its replacement thread before releasing the original
      // writer. Let the row adopt the new id before discovering that thread.
      let discard =
        self.discardList || requested != self.roots
        || workspace.sessions.contains(where: { $0.changingCodexConversation })
      if self.repeatList || discard { self.listSoon() }
      self.repeatList = false
      self.discardList = false
      if discard { return }
      let selectedID = workspace.selectedSession?.codexThread?.id
      var sourceChanged = false
      if let entries {
        let sources = Dictionary(
          uniqueKeysWithValues: entries.compactMap { entry in
            entry.modelSource.map { (entry.thread.id, $0) }
          })
        if let selectedID { sourceChanged = self.modelSources[selectedID] != sources[selectedID] }
        self.modelReads = self.modelReads.filter { self.modelSources[$0.key] == sources[$0.key] }
        self.modelSources = sources
      }
      let changed = entries.map(workspace.mergeCodexThreads) ?? false
      let holdsChanged = self.updateWriters()
      if changed || sourceChanged, let selected = workspace.selectedSession {
        self.prepare(selected)
      }
      if changed || holdsChanged { workspace.onSessionsChanged?() }
    }
  }

  /// Called on selection and when the reader comes up after restoration. Ask for the current
  /// checkout only, including when viewing a stopped session. No thread has to be started.
  func prepare(_ session: AgentSession) {
    guard session.engine == .codex, home != nil,
      let directory = workspace?.worktree(id: session.worktreeID)?.url
    else { return }
    session.codexReader = server
    prepareModels(session)
    let path = directory.standardizedFileURL.resolvingSymlinksInPath().path
    if let list = skills[path] {
      session.codexSkills = list
      return
    }
    guard readingSkills.insert(path).inserted else { return }
    let generation = skillsGeneration
    server.request("skills/list", ["cwds": [path], "forceReload": generation > 0]) {
      [weak self] result in
      guard let self, let workspace = self.workspace, generation == self.skillsGeneration else {
        return
      }
      self.readingSkills.remove(path)
      guard case .success(let response) = result,
        let list = CodexSkill.list(response, at: directory),
        let tree = workspace.worktree(atRoot: directory)
      else { return }
      self.skills[path] = list
      for row in workspace.sessions where row.engine == .codex && row.worktreeID == tree.id {
        row.codexSkills = list
      }
      if workspace.selectedSession?.worktreeID == tree.id { workspace.onSessionsChanged?() }
    }
  }

  /// A window saved before effort choices were recorded can still offer
  /// them before the first send. Only query the selected thread's provider.
  private func prepareModels(_ session: AgentSession) {
    guard let id = session.codexThread?.id, session.needsCodexEfforts,
      let source = modelSources[id], !source.provider.isEmpty, modelReads[id] == nil,
      session.model != "default" || source.model != nil
    else { return }
    let request = UUID()
    modelReads[id] = request
    CodexCatalog.models(server: server, provider: source.provider) {
      [weak self, weak session] models in
      guard let self, self.modelReads[id] == request else { return }
      self.modelReads[id] = nil
      guard let session, let workspace = self.workspace, self.modelSources[id] == source,
        session.codexThread?.id == id, workspace.session(id: session.id) === session,
        session.needsCodexEfforts, let models
      else { return }
      let current = session.model == "default" ? source.model : session.model
      guard let levels = models.first(where: { $0.value == current })?.supportedEfforts,
        session.effort == "default" || levels.contains(session.effort)
      else { return }
      session.seedModels(models, resolvedDefault: source.model)
      if workspace.selectedSession === session { workspace.onSessionsChanged?() }
    }
  }

  private func invalidateSkills() {
    skillsGeneration += 1
    skills.removeAll()
    readingSkills.removeAll()
    guard let workspace else { return }
    for row in workspace.sessions where row.engine == .codex { row.codexSkills = [] }
    if let selected = workspace.selectedSession, selected.engine == .codex {
      prepare(selected)
      workspace.onSessionsChanged?()
    }
  }

  func changed(_ paths: [String]) {
    guard let home, let workspace else { return }
    guard let relative = Workspace.relativePaths(paths, under: home.path) else { return listSoon() }
    let logs = relative.filter { $0.hasPrefix("sessions/") && $0.hasSuffix(".jsonl") }
    let locks = relative.contains { $0.hasPrefix("thread-writer-locks/") && $0.hasSuffix(".lock") }
    let titles = relative.contains("session_index.jsonl")
    guard locks || titles || !logs.isEmpty else { return }
    let changed = Set(logs.map { ($0 as NSString).lastPathComponent })
    var unknown = changed
    for row in workspace.sessions where row.engine == .codex {
      guard let path = row.codexThread?.path,
        unknown.remove((path as NSString).lastPathComponent) != nil
      else { continue }
      guard !row.hasLiveEngine else { continue }
      row.codexReader = server
      row.codexHistoryChanged()
    }
    if locks || !changed.isEmpty {
      if updateWriters() { workspace.onSessionsChanged?() }
      if !previewScheduled && workspace.sessions.contains(where: { $0.needsCodexPreview }) {
        previewScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
          self?.previewScheduled = false
          self?.workspace?.loadWrapUps()
        }
      }
    }
    if titles || !unknown.isEmpty || locks { listSoon() }
  }

  /// Recheck only while another writer holds a listed thread. A clean close removes the
  /// file, but a crash releases its lock without producing any directory event.
  private func updateWriters() -> Bool {
    guard let workspace, let home else { return false }
    let active = CodexCatalog.writers(in: home.appendingPathComponent("thread-writer-locks"))
    var changed = false
    var watching = false
    for row in workspace.sessions where row.engine == .codex {
      let held = !row.hasLiveEngine && row.codexThread.map { active.contains($0.id) } == true
      watching = watching || held
      guard row.codexWriterPresent != held else { continue }
      row.codexWriterPresent = held
      row.codexReader = server
      row.codexHistoryChanged()
      changed = true
    }
    if watching && !checkingWriters {
      checkingWriters = true
      DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
        guard let self else { return }
        self.checkingWriters = false
        if self.updateWriters() { self.workspace?.onSessionsChanged?() }
      }
    }
    return changed
  }
}
