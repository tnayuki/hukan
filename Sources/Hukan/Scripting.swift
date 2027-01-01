import AppKit

/// Drive hukan from AppleScript.
///
/// If System Events is the only way in, a window moving behind another breaks coordinate clicking —
/// useless for automated checks and for personal automation. Being scriptable means state and
/// actions are both reachable from osascript.
///
/// The surface is an object model, not flat verbs: commands act on objects named by specifier
/// (`session "x" of worktree "y" of repository 1 of window 1`), and the objects themselves live in
/// `SDScripting.swift`. This file is only the commands.

/// The front workspace window — the default when a command names no window. Mirrors the old
/// `frontController()`: the key window if it is a workspace window, else the first one.
private func frontWorkspaceWindow() -> NSWindow? {
  if let key = NSApp.keyWindow, key.windowController is WorkspaceWindowController { return key }
  return WorkspaceWindowController.all.first?.window
}

/// The controller behind the front workspace window. The object model addresses everything by
/// specifier, but the two whole-window convenience commands kept for verification — `hukan status`
/// and `fold` — report on or drive the current window as a whole, so they take it directly.
private func frontController() -> WorkspaceWindowController? {
  frontWorkspaceWindow()?.windowController as? WorkspaceWindowController
}

/// Resolve a command argument to a proxy. The value may already be the proxy, an array of them
/// (an `evaluatedReceivers` list), or an unevaluated object specifier — handle all three.
private func resolve<T>(_ value: Any?, as type: T.Type) -> T? {
  if let object = value as? T { return object }
  if let array = value as? [Any] { return array.lazy.compactMap { resolve($0, as: T.self) }.first }
  if let specifier = value as? NSScriptObjectSpecifier {
    return resolve(specifier.objectsByEvaluatingSpecifier, as: T.self)
  }
  return nil
}

/// The object a command's by-name parameter names — used by the app-level utility commands that
/// still take a target by name (a bare `restart` has none). The
/// object-scoped session verbs went the other way: the session is the command's receiver, handled
/// by `responds-to` methods on `SDSession` (see `SDScripting.swift`), the same way `close` reaches a
/// repository. That is why an object *can* be a receiver after all — the earlier -1708 was a custom
/// command implemented as an `NSScriptCommand` subclass with an object direct-parameter; a
/// `responds-to` method on the object's class is the route Cocoa actually dispatches to.
extension NSScriptCommand {
  func argument<T>(_ key: String, as type: T.Type) -> T? {
    resolve(evaluatedArguments?[key], as: T.self)
  }

  /// Report failure as a real script error, the way any scriptable app does — the caller's
  /// `try` block sees it, and a command whose result is an object (`type="specifier"`) has no
  /// string to smuggle an "error:" through anyway.
  @discardableResult
  func fail(_ message: String) -> Any? {
    scriptErrorNumber = 1
    scriptErrorString = message
    return nil
  }

  /// The process that sent the event this command is running for. Read while the event is still
  /// the current one — it is not once execution is suspended.
  var senderPID: pid_t? {
    NSAppleEventManager.shared().currentAppleEvent?
      .attributeDescriptor(forKeyword: keySenderPIDAttr)?.int32Value
  }
}

/// A handful of verbs stand in for a decision the human is meant to make: an approval keeps a human
/// in the tool-call loop, landing confirms first because it is unrecoverable. Their scripted forms
/// remove that guard. A session's own agent was the first worry — it could approve its own calls or
/// discard a worktree unattended — and `AppleEventGate` now refuses it every event; but a script
/// from outside is no person answering a card either. Keep them out of the shipping scripting
/// surface and only honour them when a test harness opts in through the environment.
func guardedScriptingEnabled() -> Bool {
  ProcessInfo.processInfo.environment["HUKAN_SCRIPTING_GUARDED"] == "1"
}

// The object-scoped session verbs — stop, start, interrupt, approve, deny — are handled as
// `responds-to` methods on `SDSession` (the session is the receiver), not as commands here. See
// `SDScripting.swift`. `guardedScriptingEnabled()` above still gates approve/deny there.

/// `send "…" to session X` — the one session verb that stays a by-name command. Its natural direct
/// parameter is the message, so the session cannot also be the direct-parameter receiver; and a
/// verb whose direct parameter is not a specifier does not dispatch to a `responds-to` method (it
/// comes back `missing value`, verified). So send keeps naming its target with `to`.
@objc(SendCommand)
final class SendCommand: NSScriptCommand {
  override func performDefaultImplementation() -> Any? {
    guard let text = directParameter as? String else { return fail("a message is required") }
    guard let proxy = argument("toSession", as: SDSession.self), let session = proxy.agentSession
    else { return fail("no such session") }
    // The outside client's road, so the two cannot disagree: a session waiting on the person is
    // refused, and the transcript says where the message came from.
    let client = senderPID.flatMap(ExternalMCP.client(sending:))
    switch ExternalMCP.send(
      text, to: session, from: client.map { "a script in \($0)" } ?? "a script",
      reattaching: proxy.controller?.reattachIfNeeded)
    {
    case .error(let message): return fail(message)
    default: return "ok"
    }
  }
}

@objc(RestartCommand)
final class RestartCommand: NSScriptCommand {
  override func performDefaultImplementation() -> Any? {
    // Switch on the target: `restart session X` cycles that one session's engine (resuming its
    // conversation); a bare `restart` — no session — relaunches the whole app, the dev-loop verb.
    if let proxy = argument("onSession", as: SDSession.self) {
      guard let session = proxy.agentSession else { return fail("no such session") }
      if session.isHeldElsewhere { return fail("session is held by another process") }
      guard session.canRestart else {
        return fail(session.engine.unavailableReason ?? "The session is being deleted.")
      }
      proxy.controller?.reattachIfNeeded(session)
      session.restart()
      // Brings an engine up either way — a stopped session's is started, and one still exiting
      // from an archiving comes back once it has gone — so it is a start by hand, unless another
      // process turned the start away.
      if !session.isHeldElsewhere { proxy.controller?.unarchiveOnInstruction(session) }
      return "ok"
    }
    // Relaunch the same bundle: a detached helper waits for us to exit, then reopens the .app
    // (so a fresh `make bundle` is picked up), and AppKit restores the window, its Space and
    // the open repositories. Live sessions reattach from their on-disk transcripts on select.
    //
    // This is what makes the dev loop bearable: build, then
    // `osascript -e 'tell application "Hukan Dev" to restart'` — no manual quit-and-reopen — from
    // anywhere but the app being restarted, which takes no Apple event from its own processes.
    //
    // The helper polls `kill -0 <our pid>` until we are actually gone, rather than sleeping a
    // fixed guess: `open` on a bundle whose instance is still alive only reactivates the dying
    // process instead of launching a fresh one, and our own quit now takes as long as the
    // slowest engine's EOF→SIGTERM→SIGKILL shutdown — a fixed `sleep 1` lost that race and
    // left the app down. (The helper is our child, so it survives our exit to run the `open`.)
    let path = Bundle.main.bundlePath
    let pid = ProcessInfo.processInfo.processIdentifier
    let task = Process()
    task.executableURL = URL(fileURLWithPath: "/bin/sh")
    task.arguments = [
      "-c", "while kill -0 \(pid) 2>/dev/null; do sleep 0.1; done; open \"\(path)\"",
    ]
    do {
      try task.run()
    } catch {
      return fail(error.localizedDescription)
    }
    // Terminate after the reply is on its way, or osascript sees the connection drop instead
    // of the result.
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { NSApp.terminate(nil) }
    return "restarting \((path as NSString).lastPathComponent)"
  }
}

/// Drive and observe the tool-call fold from a script, because a mouse cannot be scripted onto a
/// moving window (see the file comment). `fold status` counts each state in the on-screen storage;
/// `fold expand` and `fold collapse` run exactly the click delegate's link path on the last folded
/// line / first opened header, which is all a real click does.
@objc(FoldCommand)
final class FoldCommand: NSScriptCommand {
  override func performDefaultImplementation() -> Any? {
    let action = (directParameter as? String) ?? "status"
    guard let contentView = frontController()?.window?.contentView,
      let textView = Self.transcriptView(in: contentView)
    else { return fail("no transcript view") }

    func states() -> (folded: [Int], expanded: [Int]) { textView.foldStates() }

    func click(at index: Int) -> Any? {
      textView.scrollRangeToVisible(NSRange(location: index, length: 1))
      return textView.toggleFold(at: index)
        ? "toggled at \(index)" : fail("click not handled at \(index)")
    }

    switch action {
    case "expand":
      guard let index = states().folded.last else { return fail("no folded line") }
      return click(at: index)
    case "collapse":
      guard let index = states().expanded.first else { return fail("no expanded block") }
      return click(at: index)
    default:
      let (folded, expanded) = states()
      return "folded:\(folded.count) expanded:\(expanded.count)"
    }
  }

  private static func transcriptView(in view: NSView) -> ReadingView? {
    if let found = view as? ReadingView { return found }
    for subview in view.subviews {
      if let found = transcriptView(in: subview) { return found }
    }
    return nil
  }
}

/// `files` reports the panel — what the field holds, which of its two gestures is showing, and
/// what it is waiting on — and `filtering`/`searching` run the two gestures. Hidden, like `fold`:
/// the panel is a tree of rows with no text to read back, and the states worth checking (the tree
/// budgeted open under a filter, the note while a read is out) are exactly the ones a screenshot
/// cannot assert. `menu` reads back the right-click menu a row would carry, for the same reason;
/// `creating`/`folder`/`renaming`/`deleting` run what that menu does, and are guarded, since each
/// of them stands in for a human's answer — a name typed on the row, or the alert before a
/// delete. `previewing` is Space on a row — Quick Look, whose panel is the system's and has
/// nothing to read back, so what it did is reported through `files`'s own `preview:`.
/// `dropping … into …` is the drop, guarded for both halves of the same reason: the
/// collision alert is a human's answer, and which of the two acts a drag is — `moving` — is
/// otherwise only reachable by holding a modifier over a drag at coordinates.
@objc(FilesPanelCommand)
final class FilesPanelCommand: NSScriptCommand {
  override func performDefaultImplementation() -> Any? {
    guard let controller = frontController() else { return fail("no window") }
    let panel = controller.filesPanelForScripting
    if let query = argument("filtering", as: String.self) {
      panel.filterForScripting(query)
      return panel.report
    }
    if let query = argument("searching", as: String.self) {
      panel.searchForScripting(query)
      return panel.report
    }
    if let path = argument("menu", as: String.self) {
      return panel.menuForScripting(path: path)
    }
    if let path = argument("previewing", as: String.self) {
      return panel.previewForScripting(path: path)
    }
    // The writes the menu makes. Guarded, like `approve`: each stands in for a human's answer, so
    // a scripted one is hukan acting on a worktree with nobody having said yes.
    if let path = argument("creating", as: String.self) {
      guard guardedScriptingEnabled() else { return fail("guarded") }
      return panel.writeForScripting(create: path)
    }
    if let path = argument("renaming", as: String.self) {
      guard guardedScriptingEnabled() else { return fail("guarded") }
      guard let name = argument("toName", as: String.self) else {
        return fail("a name is required")
      }
      return panel.writeForScripting(rename: path, to: name)
    }
    if let path = argument("folder", as: String.self) {
      guard guardedScriptingEnabled() else { return fail("guarded") }
      return panel.writeForScripting(createFolder: path)
    }
    if let path = argument("deleting", as: String.self) {
      guard guardedScriptingEnabled() else { return fail("guarded") }
      return panel.writeForScripting(delete: path)
    }
    if let paths = argument("dropping", as: [String].self) {
      guard guardedScriptingEnabled() else { return fail("guarded") }
      guard let directory = argument("into", as: String.self) else {
        return fail("a directory is required")
      }
      let answer: FilesPanelViewController.DropAnswer
      switch argument("answering", as: String.self) ?? "stop" {
      case "keep both": answer = .keepBoth
      case "replace": answer = .replace
      case "stop": answer = .stop
      default: return fail("answering is “keep both”, “replace” or “stop”")
      }
      return panel.writeForScripting(
        drop: paths, into: directory, moving: argument("moving", as: Bool.self) ?? false,
        answering: answer)
    }
    return panel.report
  }
}

/// `completions` reports whichever list the composer has open — the engine's slash commands, or
/// the past prompts a romaji query found — and `typing`/`moving`/`accepting`/`completing` drive
/// it. The last two are Return and Tab, which differ on a prompt list: it opens with no row
/// selected, so Return is still the send and Tab is what takes the best row. Hidden,
/// like `files` and `commit`, and for the same reason: the list is rows on a floating panel, so
/// checking that a `/` opened it — and that Return took the right row — would otherwise mean
/// clicking at coordinates. `typing` goes through the text view's own edit path, which is what
/// makes the prompt list reachable at all: it is opened by ordinary ASCII rather than by a
/// trigger character, so a shortcut only a script could take would be exercising nothing.
@objc(CompletionsCommand)
final class CompletionsCommand: NSScriptCommand {
  override func performDefaultImplementation() -> Any? {
    guard let controller = frontController() else { return fail("no window") }
    let composer = controller.composerForScripting
    if let text = argument("typing", as: String.self) {
      composer.typeForScripting(text)
      return composer.completionReportForScripting
    }
    if let delta = argument("moving", as: Int.self) {
      for _ in 0..<abs(delta) {
        composer.completionKeyForScripting(delta < 0 ? .up : .down)
      }
      return composer.completionReportForScripting
    }
    if argument("accepting", as: Bool.self) == true {
      guard composer.completionKeyForScripting(.accept) else {
        return fail("no list open, or no row selected")
      }
      return composer.stringValue
    }
    if argument("completing", as: Bool.self) == true {
      guard composer.completionKeyForScripting(.complete) else { return fail("no list open") }
      return composer.stringValue
    }
    return composer.completionReportForScripting
  }
}

/// `tabs` reports the selected worktree's tab strip, one line per tab. Hidden, like the rest of
/// the checking verbs: the strip is a row of buttons with nothing to read back, and what it holds
/// after a relaunch — which tabs came back, in what order, and which of them is showing — is the
/// whole of what restoring the desk means.
@objc(TabsCommand)
final class TabsCommand: NSScriptCommand {
  override func performDefaultImplementation() -> Any? {
    guard let controller = frontController() else { return fail("no window") }
    if let index = argument("menu", as: Int.self) {
      return controller.deskForScripting.tabMenuForScripting(place: index)
        ?? fail("no tab \(index)")
    }
    return controller.deskForScripting.tabStripReport
  }
}

/// `recents` reports what Open Recent would offer this window, one line per entry — the title the
/// row would carry and the path it would open. Hidden, like the rest of the checking verbs, and for
/// the same reason `files menu` is: two of the three places it hangs are context menus, which
/// cannot be opened at all without a right-click at coordinates. `opening "<path>"` takes one, the
/// way clicking the row would.
/// `machines` reports what the Virtual Machines window lists, and where a template build has got
/// to; `machines building "<name>"` starts one, the way the window's `+` and its sheet do. Hidden:
/// a build is a sheet, a window and minutes of a guest booting, and checking it any other way is
/// clicking at coordinates and watching.
@objc(MachinesCommand)
final class MachinesCommand: NSScriptCommand {
  override func performDefaultImplementation() -> Any? {
    let window = VirtualMachinesWindowController.shared
    if let title = evaluatedArguments?["building"] as? String, !title.isEmpty {
      // A session's agent could reach osascript, and a build is minutes of a guest and a template
      // nobody asked for — the window's `+` is a person's, so this stands in for one.
      guard guardedScriptingEnabled() else {
        return fail("building is honoured only under HUKAN_SCRIPTING_GUARDED=1")
      }
      let linux = evaluatedArguments?["linux"] as? Bool ?? false
      if let problem = window.buildForScripting(title: title, linux: linux) { return fail(problem) }
      return "building \(title)"
    }
    return window.scriptingReport
  }
}

@objc(RecentsCommand)
final class RecentsCommand: NSScriptCommand {
  override func performDefaultImplementation() -> Any? {
    guard let controller = frontController() else { return fail("no window") }
    if let path = evaluatedArguments?["opening"] as? String, !path.isEmpty {
      let item = NSMenuItem()
      item.representedObject = path
      controller.openRecentRepository(item)
      return nil
    }
    let open = Set(controller.workspace.repositories.map(\.id))
    let entries = RecentRepositories.shared.entries(excluding: open)
    guard !entries.isEmpty else { return "(no recent repositories)" }
    return entries.map { "\($0.title)  \($0.path)" }.joined(separator: "\n")
  }
}

/// `scratch` reads the front window's Scratch heading as drawn — a row a line, `here` or
/// `elsewhere`, the id and the title — and drives it: `scratch "new"` starts a scratch session,
/// `scratch "window"` opens a fresh window to look from, and `scratch "select <id>"` picks a row the
/// way a click does, taking over a session another window holds; `@n` after any of them names the
/// n-th window opened instead of the front one. Hidden, like `transfer`: what it
/// checks spans windows, and the rail has no other way to say which rows it drew.
@objc(ScratchCommand)
final class ScratchCommand: NSScriptCommand {
  override func performDefaultImplementation() -> Any? {
    var request = (directParameter as? String ?? "").trimmingCharacters(in: .whitespaces)
    if request == "window" {
      let fresh = WorkspaceWindowController(workspace: Workspace())
      fresh.showWindow(nil)
      fresh.reload()
      return "@\(WorkspaceWindowController.all.count)"
    }
    // `@2` at the end names the second window opened rather than the front one — a window opened
    // behind the app's back is never key, and activating the app to look would take the focus
    // from whoever is working.
    var controller = frontController()
    if let at = request.lastIndex(of: "@"), let index = Int(request[request.index(after: at)...]) {
      let all = WorkspaceWindowController.all
      guard index >= 1, index <= all.count else { return fail("no window @\(index)") }
      controller = all[index - 1]
      request = request[..<at].trimmingCharacters(in: .whitespaces)
    }
    guard let controller else { return fail("no window") }
    switch controller.scratchForScripting(request) {
    case .success(let answer): return answer
    case .failure(let error): return fail(error.message)
    }
  }
}

/// `transfer "<path>"` moves an open repository from whichever window holds it into the front one,
/// loose at the end of its rail — the same transfer a drop between two rails makes. When the front
/// window is the one holding it, a new window is opened to take it, which is the only way a script
/// can have a second window to move into. Hidden, like `recents`: the drag crosses two windows and
/// is a gesture no script can make without coordinates.
@objc(TransferCommand)
final class TransferCommand: NSScriptCommand {
  override func performDefaultImplementation() -> Any? {
    guard var controller = frontController() else { return fail("no window") }
    guard let path = directParameter as? String, !path.isEmpty else { return fail("no path") }
    if controller.workspace.repositories.contains(where: { $0.id == path }) {
      let fresh = WorkspaceWindowController(workspace: Workspace())
      fresh.showWindow(nil)
      controller = fresh
    }
    let destination = controller
    guard
      let source = WorkspaceWindowController.all.first(where: {
        $0 !== destination && $0.workspace.repositories.contains { $0.id == path }
      })
    else { return fail("no other window holds \(path)") }
    let moved = controller.adoptRepository(
      path, from: source.workspace, at: .topLevel(controller.workspace.topLevelOrder.count))
    guard moved else { return fail("refused") }
    controller.reload()
    return nil
  }
}

/// `browser "<address>"` opens or focuses a web tab on the selected worktree's desk, taking the
/// address bar's own reading of the text — so a script exercises the same address-or-search rule a
/// person does. With nothing to open it reports the worktree's web tabs, one line each. Hidden,
/// like `commit`, `fold` and `files`, and for the same reason: a web tab has no text to read back, so
/// checking where a click or a typed line landed would otherwise mean clicking at coordinates.
///
/// Opening is guarded, where reporting is not. The web tabs carry the person's own logins — one
/// cookie store, passing as Safari, through the SSO and device trust a bare fetch cannot — and a
/// session's agent reached `osascript` with no prompt in the way (the engine is hukan's child, so
/// the event was self-addressed — `AppleEventGate` refuses it now). Left open, this verb was a way for an agent to steer a logged-in
/// tab that no card had ever asked about; the way an agent is meant to reach a tab is the tools
/// hukan hosts for it, which ask first.
@objc(BrowserCommand)
final class BrowserCommand: NSScriptCommand {
  override func performDefaultImplementation() -> Any? {
    guard let controller = frontController() else { return fail("no window") }
    let desk = controller.deskForScripting
    // `sharing` stands in for the click on the tab's glyph or the answer on its card, so it is
    // guarded like them.
    if let level = argument("sharing", as: String.self) {
      guard guardedScriptingEnabled() else { return fail("sharing a tab is not scriptable") }
      guard let pane = desk.selectedBrowserPane else { return fail("no web tab is showing") }
      switch level {
      case "read": pane.share(.read)
      case "drive": pane.share(.drive)
      case "none", "": pane.share(nil)
      default: return fail("sharing takes read, drive or none")
      }
      return desk.browserTabsReport
    }
    guard let text = (directParameter as? String), !text.isEmpty else {
      return desk.browserTabsReport
    }
    guard guardedScriptingEnabled() else { return fail("opening an address is not scriptable") }
    guard desk.deskID != nil else { return fail("no selected session") }
    // An address bar takes text, not a URL: sending it through the pane's own `load` is what
    // makes the search fallback and the refusals scriptable at all.
    if let pane = desk.selectedBrowserPane {
      pane.load(text)
    } else {
      desk.openBrowser()
      desk.selectedBrowserPane?.load(text)
    }
    return "loading \(text)"
  }
}

/// `commit "<oid>"` opens one on the selected worktree's desk; with no oid it reports the tab
/// already showing, and `toggling`/`finding` drive its cards. Hidden, like `fold`: it exists so
/// the tab can be checked without System Events clicking at coordinates.
@objc(CommitTabCommand)
final class CommitTabCommand: NSScriptCommand {
  override func performDefaultImplementation() -> Any? {
    guard let controller = frontController() else { return fail("no window") }
    let desk = controller.deskForScripting
    if let oid = directParameter as? String, !oid.isEmpty {
      let workspace = controller.workspace
      guard let worktree = workspace.selectedWorktreeID.flatMap({ workspace.worktree(id: $0) })
      else { return fail("no selected worktree") }
      guard desk.deskID != nil else { return fail("no selected session") }
      desk.openCommit(worktree: worktree, oid: oid, preview: false)
      return "opened \(oid)"
    }
    guard let tab = desk.selectedCommitTab else { return fail("no commit tab is showing") }
    if let index = argument("toggling", as: NSNumber.self) {
      tab.toggleSection(at: index.intValue - 1)
      return "toggled card \(index.intValue)"
    }
    if let term = argument("finding", as: String.self) {
      tab.find(term)
      return "\(tab.findState.count) matches"
    }
    return tab.report
  }
}

@objc(StatusCommand)
final class StatusCommand: NSScriptCommand {
  override func performDefaultImplementation() -> Any? {
    guard let controller = frontController() else { return fail("no window") }
    let workspace = controller.workspace
    let repositories = workspace.railRepositories
    guard !repositories.isEmpty || !workspace.groups.isEmpty else { return "(no worktrees)" }
    // The rail's own tree, flattened: repository, then its worktrees — main first, the way the
    // rail orders them — then that worktree's sessions in the rail's order, last-instructed first.
    // Derived from `railRepositories` so there is one grouping to keep right rather than two that
    // can disagree. The Archived section is not folded away here — it exists to keep a long tail
    // off the rail, and a dump has nothing to fold — but its rows say so, since "what is on the
    // rail right now" is exactly what a script checking the rail wants to be able to tell. The
    // diffstat sits on the worktree line because that is what it measures — a worktree's
    // uncommitted work, not a session's. The "… ago" is last activity (`updatedAt`), not the sort
    // key, so a row can read fresher than the ones above it.
    let now = Date()
    let selected = workspace.selectedSession?.id
    let blocksByID = Dictionary(
      uniqueKeysWithValues: repositories.map { repository -> (String, String) in
        let blocks = repository.worktrees.map { railWorktree -> String in
          let worktree = railWorktree.worktree
          let stat = worktree.diffstat
          func row(_ entry: Workspace.RailEntry, archived: Bool) -> String {
            let session = entry.session
            let marker = session.id == selected ? "*" : " "
            let title = session.title ?? "New session"
            let state = Self.state(of: session)
            let ago = Self.ago(from: session.updatedAt, to: now)
            return "    \(marker) \(title)  [\(state)]  \(ago)" + (archived ? "  (archived)" : "")
          }
          let rows =
            railWorktree.sessions.map { row($0, archived: false) }
            + railWorktree.archived.map { row($0, archived: true) }
          let heading = "  \(worktree.displayName)  +\(stat.added) -\(stat.removed)"
          return ([heading] + rows).joined(separator: "\n")
        }
        return (
          repository.repositoryID, ([repository.repositoryName] + blocks).joined(separator: "\n")
        )
      })
    return workspace.topLevelOrder.compactMap { key -> String? in
      let id = String(key.dropFirst(2))
      if key.hasPrefix("r:") { return blocksByID[id] }
      guard let group = workspace.groups.first(where: { $0.id == id }) else { return nil }
      return
        ([group.name.uppercased()]
        + group.repositoryIDs.compactMap { blocksByID[$0] }.map {
          $0.split(separator: "\n").map { "  " + $0 }.joined(separator: "\n")
        }).joined(separator: "\n")
    }.joined(separator: "\n")
  }

  /// How a row reads its session. A hold by another process and a detached engine both outrank
  /// the run state: neither is something this window can act on, so saying "idle" would mislead.
  private static func state(of session: AgentSession) -> String {
    if let pid = session.heldByPID { return "held(pid \(pid))" }
    if session.isHeldElsewhere { return "held" }
    if session.isDetached { return "detached" }
    if session.isRunning { return session.state.rawValue }
    return "\(session.state.rawValue)(stopped)"
  }

  /// A compact "how long ago" for the rail's sort key. `.distantPast` (never active) reads as "—".
  private static func ago(from date: Date, to now: Date) -> String {
    AgentSession.age(since: date, at: now) ?? "—"
  }
}

/// `edit "<path>"` — the verb behind the CLI helper outside a hukan terminal, where it waits; inside
/// one the helper takes `EditSocket`, since this app takes no Apple event from a process it started
/// (`AppleEventGate`). Both run `EditRequest`. What only the waiting form adds is that the reply is
/// held until the tab closes — the whole of what makes `git commit` work, since git's editor is
/// done when it exits.
///
/// Unguarded deliberately: it opens tabs, the same reach `commit` and `browser` already have. The
/// guarded verbs stand in for human decisions, and showing a file is not one.
@objc(EditCommand)
final class EditCommand: NSScriptCommand {
  override func performDefaultImplementation() -> Any? {
    let outcome = EditRequest.open(
      directParameter as? String ?? "", fromTerminal: argument("fromTerminal", as: String.self),
      rendered: argument("rendered", as: Bool.self) == true,
      waiting: argument("waiting", as: Bool.self) == true)
    switch outcome {
    case .failed(let message): return fail(message)
    case .opened: return "opened"
    case .waiting(let worktreeID, let path):
      // Held, not blocked: the reply is suspended and the run loop goes on. The desk resumes it
      // when the tab closes (`onFileTabClosed`); the caller's own timeout is the only clock.
      suspendExecution()
      EditWaiters.wait(worktreeID: worktreeID, path: path) { [self] in
        resumeExecution(withResult: "closed")
      }
      return nil
    }
  }
}

/// Open a path the way the `edit` verb does, for whichever road the helper came by.
enum EditRequest {
  enum Outcome {
    case opened
    case failed(String)
    /// Open, and to be answered when this tab closes.
    case waiting(worktreeID: UUID, path: String)
  }

  /// `terminal` is the TERM_SESSION_ID the asking terminal was spawned with, when a hukan terminal
  /// asked: it also names the window — the front one is only the fallback.
  static func open(_ text: String, fromTerminal key: String?, rendered: Bool, waiting: Bool)
    -> Outcome
  {
    guard text.hasPrefix("/") else { return .failed("an absolute path is required") }
    var terminalID: UUID?
    var controller: WorkspaceWindowController?
    if let key, !key.isEmpty {
      for candidate in WorkspaceWindowController.all {
        guard let terminal = candidate.workspace.terminals.first(where: { $0.sessionID == key })
        else { continue }
        terminalID = terminal.id
        controller = candidate
        break
      }
    }
    // The window holding the path's repository opens it, whoever asked: the result is read back
    // against that window's worktrees. The terminal's desk is only a fallback inside its own —
    // save for git's own files, which stay with the terminal that is waiting on them.
    let url = URL(fileURLWithPath: text)
    if let holder = WorkspaceWindowController.holding(url), holder !== controller,
      terminalID == nil || !WorkspaceWindowController.isGitMetadata(url)
    {
      controller = holder
      terminalID = nil
      holder.window?.makeKeyAndOrderFront(nil)
    }
    guard let controller = controller ?? frontController() else { return .failed("no window") }
    guard let opened = controller.openPath(URL(fileURLWithPath: text), terminalID: terminalID)
    else {
      // A file opens on a session's desk, so a path that is there can still have nowhere to go.
      guard FileManager.default.fileExists(atPath: text) else {
        return .failed("no such path: \(text)")
      }
      return .failed("no session to open it on: \(text)")
    }
    if rendered, case .file(let worktreeID, let tabPath) = opened,
      WorktreeDeskViewController.isMarkdown(tabPath)
    {
      controller.openPreview(worktreeID: worktreeID, path: tabPath)
    }
    guard case .file(let worktreeID, let tabPath) = opened, waiting else { return .opened }
    return .waiting(worktreeID: worktreeID, path: tabPath)
  }
}

/// The edits waiting on a tab to close, keyed by the tab identity the desk closes with — an Apple
/// event's suspended reply, or a socket's. Each closure keeps what it answers alive (the one
/// requirement `suspendExecution` documents), and a rename moves a key with its tab, so a
/// waited-on file that is renamed still resumes.
enum EditWaiters {
  private static var pending: [(worktreeID: UUID, path: String, resume: () -> Void)] = []

  static func wait(worktreeID: UUID, path: String, resume: @escaping () -> Void) {
    pending.append((worktreeID, path, resume))
  }

  static func fileClosed(worktreeID: UUID, path: String) {
    let done = pending.filter { $0.worktreeID == worktreeID && $0.path == path }
    guard !done.isEmpty else { return }
    pending.removeAll { $0.worktreeID == worktreeID && $0.path == path }
    for waiter in done { waiter.resume() }
  }

  static func fileRenamed(worktreeID: UUID, from: String, to: String) {
    pending = pending.map {
      $0.worktreeID == worktreeID && $0.path == from ? (worktreeID, to, $0.resume) : $0
    }
  }
}
