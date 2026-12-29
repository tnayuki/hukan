import AppKit
import Foundation

/// `ccd_session_mgmt`'s tools (`SessionManagementMCP`), answered for the session calling them in
/// this window: the rail's rows read out, and the rail's own acts — archive, unarchive, delete,
/// stop, rename, detach — with the composer's model, mode and effort and Remote Control beside
/// them.
///
/// Every act is one the person can already take by hand, and none goes further than the hand
/// version does: archiving stops an engine and folds a row, deleting removes a conversation, and
/// neither touches a worktree, which hukan observes and never removes (`docs/model.md`). What the
/// person did not ask for waits on them: the acts that are theirs to agree to put a card on the
/// calling session — the same card the browser grant and `start_session`'s proposal ride, never
/// modal, answered only by the person (`PendingGrant.consent`). Which act is carded in which
/// permission mode is the desktop app's rule, carried over per tool; two hold in every mode —
/// deleting, and a move to a more permissive mode, since no mode answers whether an agent may give
/// itself or another session more room. A decision already put to the person is never cut from
/// here either: a session waiting on a card is not stopped, archived or deleted.
///
/// The scope is this window — the rows its rail shows. Groups are the rail's grouping of
/// repositories, so a session's group is its repository's.
extension WorkspaceWindowController {
  /// Why a session-management call was refused, in words the model reads.
  struct SessionToolRefusal: Error {
    let message: String
  }

  func performSessionTool(
    _ call: HukanMCP.Call, from caller: AgentSession,
    done: @escaping (HukanMCP.Outcome) -> Void
  ) {
    typealias Tool = SessionManagementMCP
    if caller.engine == .codex {
      guard CodexTools.allowed(call, sandbox: caller.codexTurnSandbox) else {
        return done(.error("This action is unavailable in the read-only sandbox."))
      }
      switch call.name {
      case Tool.setModelTool, Tool.setPermissionModeTool, Tool.setEffortTool:
        return changeCodexSetting(call, from: caller, done: done)
      case Tool.setRemoteControlTool: return done(.error("Remote Control requires Claude Code."))
      default: break
      }
    }
    switch call.name {
    case Tool.listSessionsTool: done(listSessions(call, from: caller))
    case Tool.getSessionTool: done(getSession(call, from: caller))
    case Tool.listEventsTool: listEvents(call, from: caller, done: done)
    case Tool.searchTranscriptsTool: searchTranscripts(call, from: caller, done: done)
    case Tool.archiveSessionTool: archiveSession(call, from: caller, done: done)
    case Tool.unarchiveSessionTool: unarchiveSession(call, from: caller, done: done)
    case Tool.deleteSessionTool: deleteSessions(call, from: caller, done: done)
    case Tool.stopSessionTool: stopSession(call, from: caller, done: done)
    case Tool.setTitleTool: setSessionTitle(call, from: caller, done: done)
    case Tool.setModelTool: setSessionModel(call, from: caller, done: done)
    case Tool.setPermissionModeTool: setSessionPermissionMode(call, from: caller, done: done)
    case Tool.setEffortTool: setSessionEffort(call, from: caller, done: done)
    case Tool.setRemoteControlTool: setSessionRemoteControl(call, from: caller, done: done)
    case Tool.getUsageTool: getUsage(call, from: caller, done: done)
    case Tool.detachSessionTool: done(detachSession(call, from: caller))
    default: done(.error("Unknown tool: \(call.name)"))
    }
  }

  // MARK: - Reading

  private func listSessions(_ call: HukanMCP.Call, from caller: AgentSession) -> HukanMCP.Outcome {
    let includeArchived = call.arguments["include_archived"] as? Bool ?? false
    let linkedOnly = call.arguments["linked"] as? Bool ?? false
    var limit = SessionManagementMCP.defaultLimit
    if let asked = call.arguments["limit"] {
      guard let number = asked as? NSNumber, number.intValue >= 1 else {
        return .error("`limit` must be a number of rows, 1 or more")
      }
      limit = number.intValue
    }
    var repositories: Set<String>?
    if let wanted = call.string("group")?.trimmingCharacters(in: .whitespacesAndNewlines) {
      guard let group = workspace.groups.first(where: { $0.id == wanted || $0.name == wanted })
      else {
        let names = workspace.orderedGroups.map { "\u{201C}\($0.name)\u{201D} (\($0.id))" }
        return .error(
          "No group is called \(wanted) in this window. "
            + (names.isEmpty
              ? "There are no groups: repositories stand on their own here."
              : "Groups: " + names.joined(separator: ", ") + "."))
      }
      repositories = Set(group.repositoryIDs)
    }
    let family = linkedFamily(of: caller)
    let owners =
      caller.engine == .codex ? [:] : ClaudeSessionStore.liveProcessOwners(in: agentRegistry)
    let rows = workspace.sessions
      .filter { session in
        guard session !== caller, session.engine == caller.engine else { return false }
        if !includeArchived, workspace.isArchived(session) { return false }
        if linkedOnly, !family.contains(where: { $0 === session }) { return false }
        if let repositories {
          guard let repository = workspace.worktree(id: session.worktreeID)?.repositoryID,
            repositories.contains(repository)
          else { return false }
        }
        return true
      }
      .sorted { lastActivity(of: $0) > lastActivity(of: $1) }
      .prefix(limit)
      .map { sessionRow($0, for: caller, family: family, owners: owners) }
    return .text(Self.json(Array(rows)))
  }

  private func getSession(_ call: HukanMCP.Call, from caller: AgentSession) -> HukanMCP.Outcome {
    let target: AgentSession
    switch sessionTarget(call, for: caller) {
    case .success(let session): target = session
    case .failure(let refusal): return .error(refusal.message)
    }
    var row = sessionRow(
      target, for: caller, family: linkedFamily(of: caller),
      owners: caller.engine == .codex
        ? [:] : ClaudeSessionStore.liveProcessOwners(in: agentRegistry))
    let path =
      target.engine == .codex
      ? target.codexThread?.path
      : workspace.transcriptHome(of: target).map {
        ClaudeSessionStore.transcriptURL(id: target.id, worktree: $0).path
      }
    if let path,
      let created = try? FileManager.default.attributesOfItem(atPath: path)[
        .creationDate] as? Date
    {
      row["createdAt"] = Self.stamp(created)
    }
    row["model"] = target.currentModel
    row["effort"] = target.effort
    if target === caller {
      row["permissionMode"] =
        target.engine == .codex ? target.codexSandbox.rawValue : target.permissionMode.rawValue
    }
    var worktree: [String: Any] = [:]
    if let gone = target.goneWorktree {
      worktree["path"] = gone.url.path
      worktree["branch"] = gone.branch ?? NSNull()
      worktree["removed"] = true
    } else if let place = workspace.worktree(id: target.worktreeID) {
      worktree["path"] = place.url.path
      worktree["branch"] = place.branch ?? NSNull()
      worktree["isMain"] = place.isMain
      worktree["removed"] = false
    }
    row["worktree"] = worktree
    if let origin = target.origin {
      row["parentSessionId"] = ClaudeSessionStore.name(origin.parentID)
      row["detached"] = origin.detached
    }
    row["previousConversationIds"] =
      target.engine == .codex
      ? target.previousCodexThreads.map(\.id)
      : target.previousConversationIDs.map(ClaudeSessionStore.name)
    return .text(Self.json(row))
  }

  private func getUsage(
    _ call: HukanMCP.Call, from caller: AgentSession, done: @escaping (HukanMCP.Outcome) -> Void
  ) {
    let target: AgentSession
    if call.arguments["session_id"] == nil {
      target = caller
    } else {
      switch sessionTarget(call, for: caller) {
      case .success(let session): target = session
      case .failure(let refusal): return done(.error(refusal.message))
      }
    }
    var context: Any = NSNull()
    if let usage = target.contextUsage {
      context = [
        "sessionId": ClaudeSessionStore.name(target.id), "percent": usage.percentage,
        "totalTokens": usage.totalTokens, "maxTokens": usage.maxTokens,
      ]
    }
    if caller.engine == .codex {
      let pools = caller.codexUsage.pools.values.sorted { $0.id < $1.id }
      let windows = pools.flatMap { pool -> [[String: Any]] in
        [pool.primary, pool.secondary].compactMap { window -> [String: Any]? in
          guard let window else { return nil }
          var row: [String: Any] = ["label": pool.name ?? pool.id, "percent": window.percent]
          row["minutes"] = window.minutes
          row["resetsAt"] = window.resetsAt.map(Self.stamp)
          return row
        }
      }
      var answer: [String: Any] = ["context": context, "plan": NSNull()]
      if !windows.isEmpty { answer["plan"] = ["windows": windows] }
      answer["threadTotalTokens"] = target.codexTotalTokens
      caller.refreshCodexUsage()
      return done(.text(Self.json(answer)))
    }
    // The figure moves only when a turn ends, so a reading taken now is the next answer's.
    target.refreshContextUsage()
    // The plan's figures are the account's, so whichever engine is up answers for all of them —
    // the caller's own, which is running since it is calling.
    let asker =
      caller.isRunning
      ? caller : workspace.sessions.first { $0.engine == caller.engine && $0.isRunning }
    guard let asker else {
      return done(.text(Self.json(["plan": NSNull(), "context": context])))
    }
    asker.requestUsage { snapshot in
      var plan: Any = NSNull()
      if let snapshot {
        func limit(_ limit: ClaudeUsage.Limit) -> [String: Any] {
          [
            "label": limit.label, "percent": limit.percent,
            "resetsAt": limit.resetsAt.map(Self.stamp) ?? NSNull(),
          ]
        }
        plan = [
          "session": snapshot.session.map(limit) ?? NSNull(),
          "weekly": snapshot.weekly.map(limit),
        ]
      }
      done(.text(Self.json(["plan": plan, "context": context])))
    }
  }

  /// One session as `list_sessions` and `get_session` describe it.
  ///
  /// `agentName` is not the desktop app's: it is the name `ListAgents` lists and `SendMessage`
  /// takes, read off `owners` (Claude Code's registry) because it is the running process's.
  /// Claude Code makes it the title once there is one; for a session still going by a name made
  /// from its directory, it is what lets an agent find the title the person knows it by. A session with no engine up has none.
  private func sessionRow(
    _ session: AgentSession, for caller: AgentSession, family: [AgentSession],
    owners: [UUID: ClaudeSessionStore.SessionOwner]
  ) -> [String: Any] {
    var row: [String: Any] = [
      "sessionId": ClaudeSessionStore.name(session.id),
      "title": session.title ?? "New session",
      "isArchived": workspace.archivedSessionIDs.contains(session.id),
      "isRunning": session.isWorking,
      "live": session.isRunning || session.isHeldElsewhere,
      "heldElsewhere": session.isHeldElsewhere,
      "tags": session.tags,
      "pullRequests": session.pullRequests,
    ]
    if let state = Self.state(of: session) { row["state"] = state }
    if let name = owners[session.id]?.name { row["agentName"] = name }
    if let gone = session.goneWorktree {
      row["cwd"] = gone.url.path
      row["branch"] = gone.branch ?? NSNull()
    } else if let worktree = workspace.worktree(id: session.worktreeID) {
      row["cwd"] = worktree.url.path
      row["branch"] = worktree.branch ?? NSNull()
    }
    if let worktree = workspace.worktree(id: session.worktreeID) {
      row["repository"] = worktree.repositoryName
      if let groupID = workspace.groupID(for: worktree.repositoryID),
        let group = workspace.groups.first(where: { $0.id == groupID })
      {
        row["group"] = ["id": group.id, "name": group.name]
      }
    }
    if let origin = session.origin, !origin.detached {
      row["nestedUnder"] = ClaudeSessionStore.name(origin.parentID)
    }
    let active = lastActivity(of: session)
    if active != .distantPast { row["lastActivityAt"] = Self.stamp(active) }
    if let newest = session.pullRequests.last.flatMap(PullRequestLink.parse) {
      row["prNumber"] = newest.number
    }
    if isStarted(session, by: caller) {
      row["permissionMode"] =
        session.engine == .codex ? session.codexSandbox.rawValue : session.permissionMode.rawValue
    }
    if let origin = session.origin, family.contains(where: { $0 === session }) {
      row["startedBy"] = ClaudeSessionStore.name(origin.parentID)
      if let name = origin.name { row["name"] = name }
    }
    return row
  }

  /// The row's state in the desktop app's words, or nil where hukan cannot say — a session another
  /// process holds, whose turns this window does not hear. The app's `unread` has no counterpart:
  /// hukan keeps no record of which turns have been read.
  static func state(of session: AgentSession) -> String? {
    guard !session.isHeldElsewhere else { return nil }
    switch session.railState {
    case .needsAttention, .signedOut: return "needs_input"
    case .failed: return session.isWorking ? "working" : "failed"
    case .running: return "working"
    case .idle: return session.isWorking ? "working" : "idle"
    }
  }

  /// When anything last happened in it — the later of an instruction and its own output.
  func lastActivity(of session: AgentSession) -> Date {
    max(session.updatedAt, session.lastInstructedAt)
  }

  /// Every session linked to `caller` through `start_session` — its family, top included — other
  /// than `caller` itself. A detached session is its own and links nothing.
  private func linkedFamily(of caller: AgentSession) -> [AgentSession] {
    let top: UUID
    if let origin = caller.origin, !origin.detached {
      top = origin.familyID
    } else {
      top = familyID(ofTop: caller)
    }
    return workspace.sessions.filter { session in
      guard session !== caller, session.engine == caller.engine else { return false }
      if let origin = session.origin, !origin.detached, origin.familyID == top { return true }
      return session.answers(to: top)
    }
  }

  // MARK: - Acting

  private func archiveSession(
    _ call: HukanMCP.Call, from caller: AgentSession, done: @escaping (HukanMCP.Outcome) -> Void
  ) {
    let target: AgentSession
    switch sessionTarget(call, for: caller) {
    case .success(let session): target = session
    case .failure(let refusal): return done(.error(refusal.message))
    }
    let isSelf = target === caller
    if !isSelf, let busy = busyRefusal(target, caller: caller) { return done(.error(busy)) }
    if workspace.archivedSessionIDs.contains(target.id) {
      return done(.text("\(Self.capitalized(name(target, caller))) is already archived."))
    }
    let consent = SessionConsent(
      act: "archive \(name(target, caller))",
      detail: Self.withReason(
        call,
        "Stops it and moves its row under Archived. The conversation and its worktree stay, and "
          + "a message brings it back."),
      confirm: "Archive")
    ask(
      caller, consent, card: !Self.decidesUnasked(caller.permissionMode), about: target, done: done
    ) {
      [weak self, weak target] finish in
      guard let self, let target else { return finish(.error("the session is gone")) }
      if !isSelf, let busy = self.busyRefusal(target, caller: caller) {
        return finish(.error(busy))
      }
      if isSelf {
        // The result goes back first: archiving stops this very engine, and an engine stopped
        // before it had the answer would end the turn on a call left open.
        finish(.text("Archived this session. This conversation ends here."))
        DispatchQueue.main.async { [weak self] in self?.setArchived([target]) }
        return
      }
      self.setArchived([target])
      finish(
        .text(
          "Archived \(self.name(target, caller)). Its worktree is untouched; a message to it "
            + "resumes it."))
    }
  }

  private func unarchiveSession(
    _ call: HukanMCP.Call, from caller: AgentSession, done: @escaping (HukanMCP.Outcome) -> Void
  ) {
    let target: AgentSession
    switch sessionTarget(call, for: caller) {
    case .success(let session): target = session
    case .failure(let refusal): return done(.error(refusal.message))
    }
    if target.isHeldElsewhere { return done(.error(Self.heldRefusal(name(target, caller)))) }
    guard workspace.archivedSessionIDs.contains(target.id) else {
      return done(.text("\(Self.capitalized(name(target, caller))) is not archived."))
    }
    let card =
      !isStarted(target, by: caller) && !Self.decidesUnasked(caller.permissionMode)
    let consent = SessionConsent(
      act: "unarchive \(name(target, caller))",
      detail: "Its row comes back out of Archived. Nothing is started.", confirm: "Unarchive")
    ask(caller, consent, card: card, about: target, done: done) { [weak self, weak target] finish in
      guard let self, let target else { return finish(.error("the session is gone")) }
      if target.isHeldElsewhere {
        return finish(.error(Self.heldRefusal(self.name(target, caller))))
      }
      guard self.workspace.setArchived(false, for: [target]) else {
        return finish(.text("\(Self.capitalized(self.name(target, caller))) is not archived."))
      }
      self.reload()
      self.window?.invalidateRestorableState()
      finish(.text("Unarchived \(self.name(target, caller))."))
    }
  }

  private func deleteSessions(
    _ call: HukanMCP.Call, from caller: AgentSession, done: @escaping (HukanMCP.Outcome) -> Void
  ) {
    guard let ids = call.strings("session_ids"), !ids.isEmpty else {
      return done(.error("session_ids is required: a list of session_ids from list_sessions"))
    }
    guard ids.count <= SessionManagementMCP.deleteLimit else {
      return done(
        .error("At most \(SessionManagementMCP.deleteLimit) sessions per call; nothing deleted."))
    }
    var targets: [AgentSession] = []
    var skipped: [String] = []
    for id in ids {
      switch sessionTarget(id, for: caller) {
      case .failure(let refusal):
        skipped.append("\(id): \(refusal.message)")
      case .success(let session):
        if let reason = deleteRefusal(session, caller: caller) {
          skipped.append("\(ClaudeSessionStore.name(session.id)): \(reason)")
        } else if !targets.contains(where: { $0 === session }) {
          targets.append(session)
        }
      }
    }
    guard !targets.isEmpty else {
      return done(.error("Nothing deleted. Skipped:\n" + skipped.joined(separator: "\n")))
    }
    let machines = targets.reduce(0) { $0 + MachineStore.sessions(of: $1.id).count }
    // The conversations a reset left behind go with the session (`Workspace.deleteSession`), so
    // the card counts them: they are what Resume Previous Conversation would have brought back.
    let previous = targets.reduce(0) { $0 + $1.previousConversationIDs.count }
    let names = targets.map { name($0, caller) }
    var parts = [targets.count == 1 ? "Its conversation" : "Their conversations"]
    if previous > 0 {
      parts.append(previous == 1 ? "1 earlier conversation" : "\(previous) earlier conversations")
    }
    if machines > 0 {
      parts.append(machines == 1 ? "1 virtual machine" : "\(machines) virtual machines")
    }
    let listed =
      parts.count == 1
      ? parts[0] : parts.dropLast().joined(separator: ", ") + " and " + parts[parts.count - 1]
    var detail =
      listed + " will be deleted for good — this cannot be undone. Worktrees and branches stay."
    if targets.contains(where: { !$0.previousCodexThreads.isEmpty }) {
      detail += " Earlier Codex conversations are kept."
    }
    if targets.count > 1 { detail += " " + names.joined(separator: ", ") + "." }
    let consent = SessionConsent(
      act: targets.count == 1 ? "delete \(names[0])" : "delete \(targets.count) sessions",
      detail: Self.withReason(call, detail), confirm: "Delete", destructive: true)
    // The conversations the card names, as they are now: one a reset moves on while the card is
    // open is a conversation the person was never shown, so it is left alone.
    let agreed = targets.map { ($0, $0.id, $0.codexThread?.id) }
    // Asked in every mode: no permission mode answers whether a conversation may go for good.
    ask(caller, consent, card: true, about: nil, done: done) { [weak self] finish in
      guard let self else { return finish(.error("the window is gone")) }
      var deleted: [String] = []
      // The loop itself, and then one per transcript on its way out; the answer goes at zero.
      var pending = 1
      func settle() {
        pending -= 1
        guard pending == 0 else { return }
        var lines = [
          deleted.isEmpty
            ? "Nothing deleted." : "Deleted: " + deleted.joined(separator: ", ") + "."
        ]
        if !deleted.isEmpty { lines.append("Their worktrees and branches are untouched.") }
        if !skipped.isEmpty { lines.append("Skipped:\n" + skipped.joined(separator: "\n")) }
        finish(
          deleted.isEmpty
            ? .error(lines.joined(separator: "\n")) : .text(lines.joined(separator: "\n")))
      }
      for (target, agreedID, threadID) in agreed {
        let id = ClaudeSessionStore.name(agreedID)
        guard self.workspace.sessions.contains(where: { $0 === target }) else {
          skipped.append("\(id): already gone")
          continue
        }
        guard target.id == agreedID, target.codexThread?.id == threadID else {
          skipped.append(
            "\(id): it moved on to a new conversation (\(ClaudeSessionStore.name(target.id))) "
              + "while the user was being asked, so neither was deleted")
          continue
        }
        if let reason = self.deleteRefusal(target, caller: caller) {
          skipped.append("\(id): \(reason)")
          continue
        }
        pending += 1
        // The row goes now and the transcript once the engine has exited; only that second step
        // is the conversation gone, so the answer waits for it.
        let accepted = self.workspace.deleteSession(target) { unlinked in
          if unlinked {
            if target.engine == .codex { self.files.desk.deleteMachines(ofSession: agreedID) }
            deleted.append(id)
          } else {
            skipped.append(
              "\(id): its transcript could not be removed, so it comes back at the next scan")
          }
          settle()
        }
        guard accepted else {
          skipped.append("\(id): could not be deleted")
          settle()
          continue
        }
        if target.engine == .claude { self.files.desk.deleteMachines(ofSession: target.id) }
      }
      self.reload()
      settle()
    }
  }

  private func stopSession(
    _ call: HukanMCP.Call, from caller: AgentSession, done: @escaping (HukanMCP.Outcome) -> Void
  ) {
    let target: AgentSession
    switch sessionTarget(call, for: caller, allowSelf: false) {
    case .success(let session): target = session
    case .failure(let refusal): return done(.error(refusal.message))
    }
    if let refusal = stopRefusal(target, caller: caller) { return done(refusal) }
    let card = !isStarted(target, by: caller) && !Self.decidesUnasked(caller.permissionMode)
    let consent = SessionConsent(
      act: "stop \(name(target, caller))",
      detail: "Interrupts its current turn, as Stop there does. Its next message resumes it.",
      confirm: "Stop")
    ask(caller, consent, card: card, about: target, done: done) { [weak self, weak target] finish in
      guard let self, let target else { return finish(.error("the session is gone")) }
      if let refusal = self.stopRefusal(target, caller: caller) { return finish(refusal) }
      target.interrupt()
      self.reload()
      finish(
        .text(
          "Stopped \(self.name(target, caller))'s turn. Its next message resumes it; anything "
            + "typed ahead there waits for the user."))
    }
  }

  private func setSessionTitle(
    _ call: HukanMCP.Call, from caller: AgentSession, done: @escaping (HukanMCP.Outcome) -> Void
  ) {
    let target: AgentSession
    switch sessionTarget(call, for: caller) {
    case .success(let session): target = session
    case .failure(let refusal): return done(.error(refusal.message))
    }
    let asked = (call.string("title") ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    guard (1...SessionManagementMCP.titleLimit).contains(asked.count) else {
      return done(.error("title must be 1 to \(SessionManagementMCP.titleLimit) characters"))
    }
    if target.isHeldElsewhere { return done(.error(Self.heldRefusal(name(target, caller)))) }
    guard target.hasLiveEngine else {
      return done(
        .error(
          "\(Self.capitalized(name(target, caller))) has no engine running, and its name is the "
            + "engine's to write; it can be renamed once it is running again (a message to it "
            + "starts it)."))
    }
    let title = ClaudeSessionStore.titleLine(from: asked)
    if title == target.title {
      return done(.text("\(Self.capitalized(name(target, caller))) is already named that."))
    }
    // A name someone chose is theirs; one the engine drew up is replaced without asking.
    let chosen =
      target.engine == .codex
      ? target.title
      : workspace.transcriptHome(of: target).flatMap {
        ClaudeSessionStore.chosenTitle(id: target.id, worktree: $0)
      }
    let consent = SessionConsent(
      act: "rename \(name(target, caller)) to \u{201C}\(title)\u{201D}",
      detail: target.engine == .codex
        ? "Updates the saved Codex thread name." : "Replaces a name that was chosen by hand.",
      confirm: "Rename")
    let card = chosen != nil && caller.permissionMode != .bypassPermissions
    ask(caller, consent, card: card, about: target, done: done) { [weak self, weak target] finish in
      guard let self, let target else { return finish(.error("the session is gone")) }
      target.rename(to: title) { [weak self] taken in
        self?.reload()
        finish(
          taken
            ? .text(
              "Renamed to \u{201C}\(title)\u{201D}."
                + (title == asked ? "" : " (Cut to one line of at most 60 characters.)"))
            : .error("The session's engine did not take the new name."))
      }
    }
  }

  /// The three Codex pickers take effect at the next turn. Check the actual
  /// model roster and ask on every change, even for a nested session.
  private func changeCodexSetting(
    _ call: HukanMCP.Call, from caller: AgentSession, done: @escaping (HukanMCP.Outcome) -> Void
  ) {
    let target: AgentSession
    switch sessionTarget(call, for: caller, allowSelf: false) {
    case .success(let session): target = session
    case .failure(let refusal): return done(.error(refusal.message))
    }
    if let refusal = settingsRefusal(target, caller: caller) { return done(.error(refusal)) }
    let name: String
    let value: String
    let apply: (AgentSession) -> Void
    switch call.name {
    case SessionManagementMCP.setModelTool:
      let roster = target.availableModels.isEmpty ? caller.availableModels : target.availableModels
      guard let model = call.string("model"),
        model == "default" || roster.contains(where: { $0.value == model })
      else {
        return done(.error("Choose a model from the Codex model picker."))
      }
      name = "model"
      value = model
      apply = { $0.setModel(model) }
    case SessionManagementMCP.setEffortTool:
      let model = target.currentModel
      let supported =
        target.supportedEfforts(for: model) ?? caller.supportedEfforts(for: model) ?? []
      guard let effort = call.string("effort"), effort == "default" || supported.contains(effort)
      else {
        return done(.error("Choose an effort supported by the current Codex model."))
      }
      name = "reasoning effort"
      value = effort
      apply = { $0.setEffort(effort) }
    default:
      guard let raw = call.string("mode"), let mode = CodexSandbox(rawValue: raw) else {
        return done(.error("Choose read-only or workspace-write."))
      }
      name = "sandbox"
      value = mode.label
      apply = { $0.codexSandbox = mode }
    }
    let consent = SessionConsent(
      act: "change \(self.name(target, caller))'s \(name) to \(value)",
      detail: "Applies to its next Codex turn. Escalations still need approval.", confirm: "Change")
    let model = target.currentModel
    ask(caller, consent, card: true, about: target, done: done) { [weak self, weak target] finish in
      guard let self, let target, target.currentModel == model
      else {
        return finish(.error("The conversation or model changed while waiting."))
      }
      if let refusal = self.settingsRefusal(target, caller: caller) {
        return finish(.error(refusal))
      }
      apply(target)
      self.reload()
      finish(.text("Changed \(name) to \(value) for the next Codex turn."))
    }
  }

  private func setSessionModel(
    _ call: HukanMCP.Call, from caller: AgentSession, done: @escaping (HukanMCP.Outcome) -> Void
  ) {
    let target: AgentSession
    switch sessionTarget(call, for: caller, allowSelf: false) {
    case .success(let session): target = session
    case .failure(let refusal): return done(.error(refusal.message))
    }
    guard let model = call.string("model")?.trimmingCharacters(in: .whitespacesAndNewlines),
      !model.isEmpty
    else { return done(.error("model is required: a model id or alias")) }
    if target.isHeldElsewhere { return done(.error(Self.heldRefusal(name(target, caller)))) }
    if model == target.model, target.reportedModel == nil {
      return done(.text("\(Self.capitalized(name(target, caller))) is already on \(model)."))
    }
    let card =
      !isStarted(target, by: caller)
      || !Self.isSameOrCheaper(model, than: target.currentModel, in: target)
    let consent = SessionConsent(
      act: "switch \(name(target, caller)) to \(model)",
      detail: "Its model picker changes, live if it is running, and its next start keeps it.",
      confirm: "Switch")
    ask(caller, consent, card: card, about: target, done: done) { [weak self, weak target] finish in
      guard let self, let target else { return finish(.error("the session is gone")) }
      // Again at the yes, as unarchive does: another process may have opened it meanwhile.
      if target.isHeldElsewhere {
        return finish(.error(Self.heldRefusal(self.name(target, caller))))
      }
      target.setModel(model)
      self.reload()
      finish(
        .text(
          target.hasLiveEngine
            ? "Switched \(self.name(target, caller)) to \(model)."
            : "Set \(self.name(target, caller)) to \(model); it takes effect when its engine "
              + "next starts."))
    }
  }

  private func setSessionPermissionMode(
    _ call: HukanMCP.Call, from caller: AgentSession, done: @escaping (HukanMCP.Outcome) -> Void
  ) {
    let target: AgentSession
    switch sessionTarget(call, for: caller) {
    case .success(let session): target = session
    case .failure(let refusal): return done(.error(refusal.message))
    }
    guard let raw = call.string("mode"), let mode = PermissionMode(rawValue: raw) else {
      return done(
        .error(
          "mode must be one of "
            + SessionManagementMCP.permissionModes.joined(separator: ", ")))
    }
    let isSelf = target === caller
    if let refusal = settingsRefusal(target, caller: caller) { return done(.error(refusal)) }
    if mode == target.permissionMode {
      return done(
        .text("\(Self.capitalized(name(target, caller))) is already in \(mode.rawValue) mode."))
    }
    let wider = Self.permissionRank(mode) > Self.permissionRank(target.permissionMode)
    // A wider mode is asked in every mode: an agent giving itself or another session more room is
    // what no permission mode can have agreed to in advance.
    let card = wider || !(isSelf || isStarted(target, by: caller))
    let consent = SessionConsent(
      act: "set \(name(target, caller)) to \(mode.label) mode",
      detail: wider
        ? "From \(target.permissionMode.label) to \(mode.label): it will ask you less before it "
          + "acts."
        : "From \(target.permissionMode.label) to \(mode.label).",
      confirm: "Allow")
    ask(caller, consent, card: card, about: target, done: done) { [weak self, weak target] finish in
      guard let self, let target else { return finish(.error("the session is gone")) }
      // The card can stand a while, and the session may have started waiting on the person, or
      // been taken by another process or out of the window, while it did.
      if let refusal = self.settingsRefusal(target, caller: caller) {
        return finish(.error(refusal))
      }
      target.setPermissionMode(mode)
      self.reload()
      finish(.text("Set \(self.name(target, caller)) to \(mode.rawValue) mode."))
    }
  }

  private func setSessionEffort(
    _ call: HukanMCP.Call, from caller: AgentSession, done: @escaping (HukanMCP.Outcome) -> Void
  ) {
    let target: AgentSession
    switch sessionTarget(call, for: caller, allowSelf: false) {
    case .success(let session): target = session
    case .failure(let refusal): return done(.error(refusal.message))
    }
    guard let effort = call.string("effort"), let rank = SideSessionReports.effortRank(effort)
    else {
      return done(
        .error("effort must be one of " + SessionManagementMCP.efforts.joined(separator: ", ")))
    }
    // Effort is launch-only, so changing it restarts the engine, and a restart would drop a card
    // the session is waiting on: a session waiting on the person is refused, as it is for a mode.
    if let refusal = settingsRefusal(target, caller: caller) { return done(.error(refusal)) }
    if effort == target.effort {
      return done(.text("\(Self.capitalized(name(target, caller)))'s effort is already \(effort)."))
    }
    // A caller on the model's own default has no level to compare with, so it is asked.
    let withinCaller = SideSessionReports.effortRank(caller.effort).map { rank <= $0 } ?? false
    let card = !(isStarted(target, by: caller) && withinCaller)
    let consent = SessionConsent(
      act: "set \(name(target, caller))'s effort to \(effort)",
      detail: "Effort is fixed when its engine starts; an idle session is restarted for it.",
      confirm: "Allow")
    ask(caller, consent, card: card, about: target, done: done) { [weak self, weak target] finish in
      guard let self, let target else { return finish(.error("the session is gone")) }
      if let refusal = self.settingsRefusal(target, caller: caller) {
        return finish(.error(refusal))
      }
      let hadSent = target.hasSent
      let wasLive = target.hasLiveEngine
      target.setEffort(effort)
      let subject = self.name(target, caller)
      let when: String
      if !wasLive {
        when = "it takes effect when its engine next starts."
      } else if !hadSent {
        // `setEffort` already let go of an engine that had not been sent anything.
        when = "its engine restarts with it at its next message."
      } else if target.isWorking {
        when = "it is working now, so it was not restarted; it takes effect at its next start."
      } else {
        target.restart()
        when = "its engine was restarted for it, resuming the conversation."
      }
      self.reload()
      finish(.text("Set \(subject)'s effort to \(effort); \(when)"))
    }
  }

  private func setSessionRemoteControl(
    _ call: HukanMCP.Call, from caller: AgentSession, done: @escaping (HukanMCP.Outcome) -> Void
  ) {
    let target: AgentSession
    switch sessionTarget(call, for: caller) {
    case .success(let session): target = session
    case .failure(let refusal): return done(.error(refusal.message))
    }
    guard let enabled = call.arguments["enabled"] as? Bool else {
      return done(.error("enabled is required: true or false"))
    }
    if let refusal = remoteControlRefusal(target, caller: caller, enabled: enabled) {
      return done(refusal)
    }
    let consent = SessionConsent(
      act: "turn Remote Control \(enabled ? "on" : "off") for \(name(target, caller))",
      detail: enabled
        ? "Its conversation can then be continued from claude.ai or your phone."
        : "Its conversation is local again.",
      confirm: enabled ? "Turn On" : "Turn Off")
    ask(
      caller, consent, card: !Self.decidesUnasked(caller.permissionMode), about: target, done: done
    ) {
      [weak self, weak target] finish in
      guard let self, let target else { return finish(.error("the session is gone")) }
      if let refusal = self.remoteControlRefusal(target, caller: caller, enabled: enabled) {
        return finish(refusal)
      }
      target.setRemoteControl(enabled)
      self.reload()
      finish(
        .text(
          enabled
            ? "Remote Control is turning on for \(self.name(target, caller)); its address is "
              + "shown to the user there."
            : "Remote Control is turning off for \(self.name(target, caller))."))
    }
  }

  // MARK: - Pieces

  /// Put `consent` on `caller`'s card stack when `card` says so, and run `act` once the person
  /// agrees — or straight away when no card is due. A refusal says the user declined.
  ///
  /// The card can stand a while, and `target` — the session it names — may have left this window
  /// under it: closed with its repository, or gone with it to another window. Then nothing is done,
  /// since a yes given here is not one to act on in a window the card was never in. Nil for a
  /// delete, which checks each session it names itself.
  private func ask(
    _ caller: AgentSession, _ consent: SessionConsent, card: Bool, about target: AgentSession?,
    done: @escaping (HukanMCP.Outcome) -> Void,
    act: @escaping (@escaping (HukanMCP.Outcome) -> Void) -> Void
  ) {
    // A Codex sandbox has no Claude Auto / Bypass mode.
    guard card || caller.engine == .codex else { return act(done) }
    let threadID = target?.codexThread?.id
    caller.requestGrant(
      tabID: UUID(), title: consent.act, url: "", level: .drive, consent: consent
    ) { [weak self, weak target] level in
      guard level != nil else {
        return done(
          .text(
            "The user declined: they did not let you \(consent.act), so nothing was done. Do not "
              + "ask again unless they bring it up."))
      }
      if caller.engine == .codex {
        // Clearing or rolling back retains the row. Consent was for the thread
        // named on the card, and only while the caller may still act.
        guard caller.codexTurnSandbox == .workspaceWrite else {
          return done(.error("This action is unavailable in the read-only sandbox."))
        }
        guard target?.codexThread?.id == threadID, target?.changingCodexConversation != true else {
          return done(.error("The Codex conversation changed while waiting."))
        }
      }
      if let self, let target, !self.workspace.sessions.contains(where: { $0 === target }) {
        return done(
          .error(
            "\(Self.capitalized(self.name(target, caller))) is no longer in this window; nothing "
              + "was done."))
      }
      act(done)
    }
  }

  /// `session_id` as the tools read it: "self", or the id of a session in this window — the one it
  /// has now or one a reset replaced under it.
  func sessionTarget(
    _ call: HukanMCP.Call, for caller: AgentSession, allowSelf: Bool = true
  ) -> Result<AgentSession, SessionToolRefusal> {
    sessionTarget(call.arguments["session_id"] as? String, for: caller, allowSelf: allowSelf)
  }

  func sessionTarget(
    _ raw: String?, for caller: AgentSession, allowSelf: Bool = true
  ) -> Result<AgentSession, SessionToolRefusal> {
    let text = (raw ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    guard !text.isEmpty, text.count <= WindowMCP.sessionIDLength else {
      return .failure(
        .init(message: "session_id is required: a session_id from list_sessions, or \"self\"."))
    }
    let session: AgentSession
    if text == "self" {
      session = caller
    } else {
      guard let id = UUID(uuidString: text),
        let found = workspace.sessions.first(answering: id), found.engine == caller.engine
      else {
        return .failure(
          .init(message: "No session \(text) in this window; list_sessions gives the ids."))
      }
      session = found
    }
    if session === caller, !allowSelf {
      return .failure(.init(message: "Not for this session itself (\"self\")."))
    }
    return .success(session)
  }

  /// How a result or a card names a session: `this session`, or its title in quotes.
  private func name(_ session: AgentSession, _ caller: AgentSession) -> String {
    session === caller
      ? "this session" : "\u{201C}\(session.title ?? "New session")\u{201D}"
  }

  /// Why `session` may not be stopped, archived or deleted from here now: another process has
  /// it, it waits on the person, or it is at work.
  private func busyRefusal(_ session: AgentSession, caller: AgentSession) -> String? {
    let subject = name(session, caller)
    if session.isHeldElsewhere { return Self.heldRefusal(subject) }
    // The rail's state, not the engine's: a turn that ended blocked on the person's answer
    // (`wrap_up`) leaves the engine idle, and archiving or deleting would take the question away.
    if session.railState == .needsAttention { return Self.waitingRefusal(subject) }
    if session.isWorking {
      return "\(Self.capitalized(subject)) is working; stop it first, or wait for its turn to end."
    }
    return nil
  }

  /// Why `session`'s mode or effort may not be changed from here now: it left this window, another
  /// process has it, or it waits on the person — the caller's own card aside, which is this call's.
  private func settingsRefusal(_ session: AgentSession, caller: AgentSession) -> String? {
    let subject = name(session, caller)
    guard workspace.sessions.contains(where: { $0 === session }) else {
      return "\(Self.capitalized(subject)) is no longer in this window."
    }
    if session.isHeldElsewhere { return Self.heldRefusal(subject) }
    if session !== caller, session.state == .needsAttention { return Self.waitingRefusal(subject) }
    return nil
  }

  private func deleteRefusal(_ session: AgentSession, caller: AgentSession) -> String? {
    if session === caller { return "this session cannot delete itself" }
    if let busy = busyRefusal(session, caller: caller) { return busy }
    if files.desk.hasUnsavedEdit(inDesk: session.id) {
      return "its desk holds an unsaved edit, which only the user can decide about"
    }
    return nil
  }

  private func stopRefusal(_ session: AgentSession, caller: AgentSession) -> HukanMCP.Outcome? {
    let subject = name(session, caller)
    if session.isHeldElsewhere { return .error(Self.heldRefusal(subject)) }
    if session.state == .needsAttention { return .error(Self.waitingRefusal(subject)) }
    guard session.isWorking else {
      let archived = workspace.archivedSessionIDs.contains(session.id) ? "archived" : "idle"
      return .text("\(Self.capitalized(subject)) is \(archived), so it was left alone.")
    }
    return nil
  }

  private func remoteControlRefusal(
    _ session: AgentSession, caller: AgentSession, enabled: Bool
  ) -> HukanMCP.Outcome? {
    let subject = name(session, caller)
    if session.isHeldElsewhere { return .error(Self.heldRefusal(subject)) }
    guard session.hasLiveEngine else {
      return .error(
        "\(Self.capitalized(subject)) has no engine running, and Remote Control is the engine's; "
          + "a message to it starts it.")
    }
    guard session.remoteControl?.isAvailable == true else {
      return .error("Remote Control is not offered by this Claude Code install or account.")
    }
    if session.isSettingRemoteControl {
      return .error("A Remote Control change for \(subject) is already under way.")
    }
    if session.bridgeState.isOn == enabled {
      return .text("Remote Control is already \(enabled ? "on" : "off") for \(subject).")
    }
    return nil
  }

  private func setArchived(_ sessions: [AgentSession]) {
    guard workspace.setArchived(true, for: sessions) else { return }
    reload()
    window?.invalidateRestorableState()
  }

  /// Whether the caller's mode lets the act go ahead without a card where the desktop app's does.
  static func decidesUnasked(_ mode: PermissionMode) -> Bool {
    mode == .auto || mode == .bypassPermissions
  }

  /// Whether `model` is of the same family as `current` or a cheaper one, both read through the
  /// session's roster when it knows them. Nil ranks — an id this cannot place — are not.
  static func isSameOrCheaper(_ model: String, than current: String, in session: AgentSession)
    -> Bool
  {
    func resolved(_ value: String) -> String {
      session.availableModels.first { $0.value == value }?.resolvedModel ?? value
    }
    guard let asked = SideSessionReports.modelRank(resolved(model)),
      let own = SideSessionReports.modelRank(resolved(current))
    else { return false }
    return asked <= own
  }

  private static func heldRefusal(_ subject: String) -> String {
    "\(capitalized(subject)) is open in another process, which hukan reads but does not act on."
  }

  private static func waitingRefusal(_ subject: String) -> String {
    "\(capitalized(subject)) is waiting on the user's answer, which is theirs to give; nothing "
      + "was done."
  }

  private static func withReason(_ call: HukanMCP.Call, _ detail: String) -> String {
    guard let reason = call.string("reason")?.trimmingCharacters(in: .whitespacesAndNewlines),
      !reason.isEmpty
    else { return detail }
    return "\(detail) Why: \(reason)"
  }

  private static func capitalized(_ subject: String) -> String {
    subject.prefix(1).uppercased() + subject.dropFirst()
  }

  static func stamp(_ date: Date) -> String {
    ISO8601DateFormatter().string(from: date)
  }

  static func json(_ object: Any) -> String {
    guard
      let data = try? JSONSerialization.data(
        withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])
    else { return "null" }
    return String(decoding: data, as: UTF8.self)
  }
}
