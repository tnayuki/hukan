import AppKit

/// A person chooses one excerpt and its destination. Both sessions keep their own history.
/// This is a composer draft, so the person can inspect the context and add a request before
/// anything crosses providers. No automatic replies or implicit parent/child relationship.
struct SessionExchange {
  let source: UUID
  let destination: UUID?
  let excerpt: String

  static func draft(from session: AgentSession, excerpt: String) -> String {
    let id = session.nativeID ?? session.id.uuidString.lowercased()
    let lines = excerpt.components(separatedBy: .newlines).map { "> " + $0 }.joined(separator: "\n")
    return
      "Quoted context from \(session.engine.name) session \(id) in this checkout:\n\(lines)\n\n"
  }

  static func accepts(_ target: AgentSession, from source: AgentSession) -> Bool {
    target.engine == source.engine.other && target.worktreeID == source.worktreeID
      && target.canStart && !target.isHeldElsewhere && target.state != .signedOut
      && target.pendingApproval == nil && target.pendingGrant == nil
      && target.pendingQuestion == nil
  }
}

extension WorkspaceWindowController {
  func exchangeItem(from source: AgentSession, excerpt: String, selection: Bool) -> NSMenuItem {
    let engine = source.engine.other
    let title =
      selection ? "Quote Selection in \(engine.name)" : "Quote Last Answer in \(engine.name)"
    let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
    let menu = NSMenu(title: title)
    func add(_ title: String, _ id: UUID?) {
      let entry = menu.addItem(
        withTitle: title, action: #selector(stageExchange(_:)), keyEquivalent: "")
      entry.target = self
      entry.representedObject = SessionExchange(
        source: source.id, destination: id, excerpt: excerpt)
      entry.toolTip = "Add the quote to the composer. Nothing is sent until you send the message."
    }
    if engine.unavailableReason == nil { add("New \(engine.name) Session", nil) }
    let targets = workspace.sessions.filter {
      SessionExchange.accepts($0, from: source) && !workspace.isArchived($0)
    }.sorted { $0.lastInstructedAt > $1.lastInstructedAt }
    if !targets.isEmpty && !menu.items.isEmpty { menu.addItem(.separator()) }
    for target in targets {
      let suffix = String((target.nativeID ?? target.id.uuidString).suffix(6))
      add("\(target.title ?? "New session") · \(suffix)", target.id)
    }
    if menu.items.isEmpty {
      item.toolTip = engine.unavailableReason
      item.isEnabled = false
    } else {
      item.submenu = menu
    }
    return item
  }

  @objc private func stageExchange(_ sender: NSMenuItem) {
    guard let exchange = sender.representedObject as? SessionExchange else { return }
    _ = stage(exchange)
  }

  @discardableResult
  func stage(_ exchange: SessionExchange) -> AgentSession? {
    guard let source = workspace.session(id: exchange.source),
      let worktree = workspace.worktree(id: source.worktreeID),
      !exchange.excerpt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    else { return nil }
    let target: AgentSession
    if let id = exchange.destination {
      guard let existing = workspace.session(id: id), !workspace.isArchived(existing),
        SessionExchange.accepts(existing, from: source)
      else { return nil }
      target = existing
    } else {
      guard let created = makeSession(in: worktree, engine: source.engine.other) else { return nil }
      target = created
    }
    workspace.selectedWorktreeID = worktree.id
    workspace.selectedSessionID = target.id
    reattachIfNeeded(target)
    reload()
    running.appendToDraft(SessionExchange.draft(from: source, excerpt: exchange.excerpt))
    window?.invalidateRestorableState()
    running.focusInput()
    return target
  }
}
