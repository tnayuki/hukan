import AppKit

extension NSToolbarItem.Identifier {
  static let sessionFilter = NSToolbarItem.Identifier("sessionFilter")
  static let sessionSort = NSToolbarItem.Identifier("sessionSort")
  static let status = NSToolbarItem.Identifier("status")
  static let systemUsage = NSToolbarItem.Identifier("systemUsage")
  static let codexUsage = NSToolbarItem.Identifier("codexUsage")
  static let claudeUsage = NSToolbarItem.Identifier("claudeUsage")
  static let appUpdate = NSToolbarItem.Identifier("appUpdate")
  static let toggleFiles = NSToolbarItem.Identifier("toggleFiles")
  static let toggleHistory = NSToolbarItem.Identifier("toggleHistory")
  static let filesFilter = NSToolbarItem.Identifier("filesFilter")
  static let filesScope = NSToolbarItem.Identifier("filesScope")
  static let filesSeparator = NSToolbarItem.Identifier("filesSeparator")
  static let sessionHistory = NSToolbarItem.Identifier("sessionHistory")
}

/// Hangs its content below the titlebar inside a window whose content view runs full size.
///
/// The rail is full height, which means `.fullSizeContentView`, which means every view in the
/// window's split reaches the window's top edge — including the split's own divider views, which
/// then show through the toolbar's glass. Putting the transcript/desk split inside this keeps
/// its divider out of the titlebar: what spans the toolbar here is a plain view with nothing
/// drawn in it.
private final class ToolbarInsetViewController: NSViewController {
  private let content: NSViewController

  init(content: NSViewController) {
    self.content = content
    super.init(nibName: nil, bundle: nil)
  }

  required init?(coder: NSCoder) { fatalError("interface builder is not used") }

  override func loadView() { view = NSView() }

  override func viewDidLoad() {
    super.viewDidLoad()
    addChild(content)
    content.view.translatesAutoresizingMaskIntoConstraints = false
    view.addSubview(content.view)
    NSLayoutConstraint.activate([
      content.view.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
      content.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
      content.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
      content.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
    ])
  }
}

final class WorkspaceWindowController: NSWindowController, NSWindowDelegate, NSWindowRestoration,
  NSToolbarDelegate, NSToolbarItemValidation, NSMenuItemValidation
{
  static let windowIdentifier = NSUserInterfaceItemIdentifier("dev.tnayuki.hukan.workspace")
  static private(set) var all: [WorkspaceWindowController] = []

  /// The window an act with no window of its own lands in — the key one when it is a workspace
  /// window, else the first. The same rule the scripting surface applies to a command that names
  /// no window; what needs it here is the Open Recent menu, which has to know what the window it
  /// would add to already holds.
  static var front: WorkspaceWindowController? {
    if let key = NSApp.keyWindow?.windowController as? WorkspaceWindowController { return key }
    return all.first
  }

  /// The window that has `url` open — a path inside one of its worktrees, or of a repository it
  /// holds. A repository is open in one window at most: two would hold two unrelated buffers of
  /// one file, and two sessions objects for one conversation of which only one can run, so every
  /// route in asks this first and goes where the repository already is.
  ///
  /// The repository's own window wins over one whose checkout merely encloses the path, so a
  /// repository nested inside another's directory is found where it is open.
  /// Failing that, the window with the deepest checkout around the path, as `worktreeContaining`
  /// picks within one window.
  static func holding(_ url: URL) -> WorkspaceWindowController? {
    let url = url.standardizedFileURL.resolvingSymlinksInPath()
    if let window = holdingRepository(url) { return window }
    // Deepest is the shortest path left over inside the checkout.
    return all.compactMap { window in
      window.workspace.worktreeContaining(url.path).map { (window, $0.relativePath.count) }
    }.min { $0.1 < $1.1 }?.0
  }

  /// The window holding the repository `url` is in, by identity alone — what the open panel asks,
  /// since a repository picked there is meant to open even when another window's checkout
  /// encloses it (a submodule, say).
  static func holdingRepository(_ url: URL) -> WorkspaceWindowController? {
    let url = url.standardizedFileURL.resolvingSymlinksInPath()
    let repository = Git.discoverRepository(containing: url) ?? url.path
    return all.first { $0.workspace.repositories.contains { $0.id == repository } }
  }

  /// Under a `.git` directory: a commit message, a rebase todo — what a terminal's `$EDITOR` is
  /// handed by git, which belongs on that terminal's desk whichever window holds the repository.
  static func isGitMetadata(_ url: URL) -> Bool {
    url.standardizedFileURL.resolvingSymlinksInPath().pathComponents.contains(".git")
  }

  /// The app-wide cascade point, threaded through successive New Windows the way
  /// NSDocumentController does its own: the first window centres and seeds this, and each
  /// window after steps down-right from the last instead of landing on top of it. `nil`
  /// means no run has started — reset there when the last window closes, so the next window
  /// centres again rather than marching off a staircase no window is standing on anymore.
  private static var cascadePoint: NSPoint?

  /// Whether AppKit built this window to restore into. Set by `restoreWindow` on the controller
  /// it has just constructed, which is early enough for `applyDefaultFrame` to read — see there
  /// for why the geometry cannot answer the question itself.
  private var isRestored = false

  let workspace: Workspace

  private let rail = SessionRailViewController()
  let running = RunningColumnViewController()
  let files = FileColumns()

  /// The stack behind everything in the window that types into the shared field editor — the two
  /// filters, the address bar, a name typed on a row. One between them, which is what the window
  /// vended for the whole window before the places that own a stack started answering for
  /// themselves (see `windowWillReturnUndoManager`).
  private let fieldEditorUndoManager = UndoManager()

  /// The files panel, for the scripting surface — the panel is rows, which the object model does
  /// not address.
  var filesPanelForScripting: FilesPanelViewController { files.panel }
  /// The desk, for the scripting surface — `browser` and `commit` both drive a tab the object
  /// model does not address.
  var deskForScripting: WorktreeDeskViewController { files.desk }
  /// The composer, for the scripting surface — the completion list is rows over a floating
  /// panel, so `completions` is the only way to read one back without clicking at coordinates.
  var composerForScripting: ComposerInput { running.composerForScripting }
  /// The rail, for tests — what it drew and what its row actions read.
  var railForTesting: SessionRailViewController { rail }
  /// Where `list_sessions` and `get_session` read each running session's agent name from —
  /// Claude Code's registry, or a test's stand-in for it.
  var agentRegistry = ClaudeSessionStore.registryDirectory
  /// The panel's own column, owned here because it is a top-level item now.
  private var filesPanelItem: NSSplitViewItem!
  /// The other three columns, held for the same reason: whichever column is being given the
  /// window, the rest are what it has to fold away.
  private var railItem: NSSplitViewItem!
  private var runningItem: NSSplitViewItem!
  private var deskItem: NSSplitViewItem!
  /// The window's split: the rail, then everything else. Two items, not three, because only the
  /// rail is meant to rise through the titlebar — see `columnsController`.
  private let splitController = WindowSplitViewController()
  /// The transcript/desk split, one level down and hung below the toolbar. Its dividers are the
  /// reason it is nested: a divider view is as tall as the split view holding it, and the outer
  /// one spans the titlebar (`.fullSizeContentView`, which the full-height rail needs), so a
  /// transcript/desk divider up there drew a line straight through the toolbar's glass — cutting
  /// the worktree's name off from the load figures beside it. The rail's own boundary has no such
  /// view to leak: a sidebar item's divider is zero-width, drawn by the sidebar's edge and the
  /// toolbar's tracking separator instead.
  private let columnsController = NSSplitViewController()

  /// The rail's full-text filter, surfaced for scripting. Getting returns the current query;
  /// setting applies it and narrows the rail at once (synchronously, so a script can read the
  /// result immediately). `filteredSessionIDs` is what the filter currently shows — every
  /// session when no query is set — surfaced to scripting as the window's `session` element so an
  /// automated check can assert the filter without a screenshot.
  var sessionFilter: String {
    get { rail.searchQuery }
    set { rail.applyScriptedSearch(newValue) }
  }
  var filteredSessionIDs: [UUID] { rail.filteredSessionIDs }
  var selectedSessionIDs: [UUID] { rail.selectedSessionIDs }
  func selectSessions(_ ids: [UUID]) { rail.selectSessions(ids) }
  /// What the open transcript's search-highlight painted for the current filter: the number of
  /// occurrences and the offset of the first (which the view scrolled to), or -1 for none. Lets a
  /// script confirm the highlight landed without needing a screenshot.
  var transcriptMatchCount: Int { running.transcriptMatchCount }
  var transcriptFirstMatchOffset: Int { running.transcriptFirstMatchOffset }

  /// A session whose `/login` (or `/logout`) is running in an external terminal. Consumed the
  /// next time the window becomes key — coming back is the signal the flow is done, so a fresh
  /// `claude` is started to pick up the new credentials. Mirrors Unterm's reconnect-on-refocus.
  private var reconnectAfterLoginSessionID: UUID?

  init(workspace: Workspace) {
    self.workspace = workspace

    // .fullSizeContentView is what lets the rail rise through the titlebar (see the toolbar
    // note at the identifiers). Everything that is *not* the rail is held below the bar by
    // `ToolbarInsetViewController` rather than by each column minding the safe area itself.
    let window = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 1400, height: 880),
      styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
      backing: .buffered,
      defer: false)
    super.init(window: window)

    // Installed on the first window and shared by the rest: the monitor picks its controller out
    // of the event, so one is enough however many windows are open.
    _ = Self.tabCyclingMonitor

    window.delegate = self
    // The columns' own minimums added up — narrower than this and the split view starts taking
    // it out of one of them, and both edge columns carry a toolbar row that stops fitting. Two
    // of the three terms are the display mode's, so this is re-read whenever it moves
    // (`applyToolbarDisplayMode`) rather than being a number written down once.
    window.minSize = NSSize(
      width: Self.railMinimumWidth(labelled: false) + Self.columnsMinimumWidth
        + Self.filesPanelMinimumWidth(labelled: false),
      height: Self.windowMinimumHeight)
    window.title = "Hukan"

    // The three pieces that hand window creation to AppKit's restoration machinery — what
    // makes this a restored window rather than a new one. The Space it is restored onto is a
    // fourth thing, the default AppDelegate registers before any of this runs.
    window.isRestorable = true
    window.restorationClass = WorkspaceWindowController.self
    window.identifier = WorkspaceWindowController.windowIdentifier

    // Left: overview. Middle: what is running. Right: files.
    // Columns with a lower holdingPriority resize first, and extra width should go to
    // the file column, so that one gets the lowest.
    railItem = NSSplitViewItem(sidebarWithViewController: rail)
    // Full height — the Mail arrangement: the rail runs to the window's top edge, the traffic
    // lights and the sidebar toggle sit over it, and the toolbar proper begins at its divider.
    // The rail is the window's top-level navigation, which is the case that arrangement exists
    // for; a full-width bar over it read as tools acting on the whole window, which nothing on
    // this bar is.
    railItem.allowsFullHeightLayout = true
    // Wide enough to keep the toolbar's session filter: the traffic lights and the sidebar
    // toggle spend the section's first ~160pt, and an item that no longer fits is not shrunk but
    // moved to the overflow menu — the field vanishes and a ≫ appears at the far end of the bar.
    // Measured: the filter survives from 280pt down to 272, and drops below that. The number
    // is the display mode's — see `railMinimumWidth`.
    railItem.minimumThickness = Self.railMinimumWidth(labelled: false)
    // The rail carries session titles, which run long — cap it high enough to read one at a
    // glance without truncation, not just to hold the dot and a few characters.
    railItem.maximumThickness = 480
    railItem.canCollapse = true
    railItem.holdingPriority = .init(262)

    runningItem = NSSplitViewItem(viewController: running)
    runningItem.minimumThickness = 320
    // Folded away only by a maximized desk (⌃⌘M, or a double-click on a tab), which sets
    // `isCollapsed` and needs nothing from this flag: `canCollapse` governs the drag alone. It is
    // off because a divider dragged shut is a fold with no way back — this column has no toggle
    // of its own, and ⌃⌘M is not the way back it reads as: the memento takes whatever is folded
    // when the mode is entered and puts it straight back on the way out. So the drag stops at
    // the minimum instead, and the only fold either middle column has is the one that undoes
    // itself. See `deskItem` below, which is the half that survived a relaunch.
    runningItem.canCollapse = false
    runningItem.holdingPriority = .init(261)

    deskItem = NSSplitViewItem(viewController: files.desk)
    // The desk alone now — the panel used to be inside it, and its 420 covered the pair.
    deskItem.minimumThickness = Self.deskMinimumWidth
    // Off for the same reason the transcript beside it is, and this is the column that showed
    // why: dragged shut, the desk stayed shut across a relaunch. `recordColumnWidths` measures
    // the transcript, which a folded desk leaves standing at the whole width of the pair — a
    // number no guard there can tell from a deliberate one — and `arrangeColumnsIfNeeded` hands
    // it back to `setPosition`, which answers a position past the minimum by collapsing. With
    // the drag refused, that same replay clamps at `deskMinimumWidth` and the column is simply
    // there. A maximized session still folds it, by `isCollapsed`, which this flag does not
    // govern — and so does a desk with no tabs, see `updateDeskFold`.
    deskItem.canCollapse = false
    deskItem.holdingPriority = Self.deskHoldingPriority

    columnsController.addSplitViewItem(runningItem)
    columnsController.addSplitViewItem(deskItem)

    let columnsItem = NSSplitViewItem(
      viewController: ToolbarInsetViewController(content: columnsController))
    // What the two columns inside it need between them, so the outer split will not squeeze the
    // pair below what the inner one can honour.
    columnsItem.minimumThickness = 640
    columnsItem.holdingPriority = .init(261)

    // The panel is a column of the window, not of the desk: a sidebar item on the trailing edge,
    // full height, carrying its own filter and ± the way the rail carries its own search. Being
    // a sidebar item is also what keeps the desk/panel boundary clean — that divider is
    // zero-width, so nothing of it leaks up through the toolbar's glass (measured; a plain item's
    // divider view is as tall as the window).
    filesPanelItem = NSSplitViewItem(sidebarWithViewController: files.panel)
    filesPanelItem.allowsFullHeightLayout = true
    // Wide enough to hold its own row of the toolbar — the filter, the ±, the History fold and the
    // toggle. Narrower and the filter runs out past the panel's leading edge into the content
    // section, which reads as a field belonging to nothing. Measured with the field at 130: the
    // row clears at 280pt and spills by 7 at 271, where the three-item row cleared at 242. So the
    // number moves whenever an item joins the row, and `ToolbarRowFitsTests` is what says so —
    // the next button to arrive fails there rather than quietly pushing the field out.
    filesPanelItem.minimumThickness = Self.filesPanelMinimumWidth(labelled: false)
    filesPanelItem.canCollapse = true
    filesPanelItem.holdingPriority = .init(270)

    splitController.addSplitViewItem(railItem)
    splitController.addSplitViewItem(columnsItem)
    splitController.addSplitViewItem(filesPanelItem)
    window.contentViewController = splitController
    splitController.onToggleSidebar = { [weak self] sender in self?.toggleRail(sender) }

    // The toolbar attaches only after the split view is in the window: the files separator
    // below tracks the desk/panel divider, and a tracking item built before its split view has
    // a window asserts.

    let toolbar = NSToolbar(identifier: "dev.tnayuki.hukan.toolbar")
    toolbar.delegate = self
    toolbar.displayMode = .iconOnly
    // A separate title row wastes a whole row. Collapse it into the toolbar; the status capsule
    // carrying "which worktree am I looking at" opens the content section, over the session it
    // titles. .unified, not .unifiedCompact: the compact bar silently opts the sidebar out of
    // full-height layout (measured — the rail dropped a titlebar's height the moment the style
    // switched), so the taller bar is part of the Mail arrangement's price.
    window.toolbarStyle = .unified
    window.titleVisibility = .hidden
    window.titlebarSeparatorStyle = .line
    window.toolbar = toolbar
    // Every window's bar carries the same answer, so the checker is app-wide and the bars listen
    // to it rather than each asking for itself.
    AppUpdate.shared.observe(self) { [weak self] in self?.updateAppUpdateToolbarItem() }
    // `.iconOnly` above is where the bar starts, not where it stays: the toolbar's own
    // right-click menu offers `Icon and Text`, there is no supported way to decline it, and the
    // captions it adds are wider than the columns the sections were measured against. So the
    // mode is followed rather than fought — the property is documented key-value observable,
    // and every floor the row sets is re-read from it.
    displayModeObservation = toolbar.observe(\.displayMode, options: [.initial]) {
      [weak self] _, _ in
      MainActor.assumeIsolated { self?.applyToolbarDisplayMode() }
    }

    rail.workspace = workspace
    running.workspace = workspace
    running.exchangeItem = { [weak self] source, text in
      self?.exchangeItem(from: source, excerpt: text, selection: true)
    }
    rail.exchangeItem = { [weak self] source, text in
      self?.exchangeItem(from: source, excerpt: text, selection: false)
    }
    files.workspace = workspace
    running.onNewCodexSession = { [weak self] in self?.newCodexSession(nil) }
    running.onForkSession = { [weak self] source, anchor, range in
      self?.forkSession(source, at: anchor, keeping: range.location)
    }
    running.onRollBackSession = { [weak self] session, anchor, range in
      self?.rollBackSession(session, to: anchor, keeping: range.location)
    }
    running.onOpenURL = { [weak self] url in self?.openFromTranscript(url) ?? false }
    running.onOpenFile = { [weak self] url in self?.openPath(url) }
    running.onAskInSideChat = { [weak self] session, text in
      guard let self else { return }
      let draft = AgentSession.sideChatDraft(quoting: text)
      guard self.files.desk.askInSideChat(of: session, quoting: draft) else {
        return session.note(Self.noSideChatYet)
      }
    }
    // A link in a mod pane opens on its session's desk, by the transcript's rule.
    files.desk.onModPaneReleasesKeyboard = { [weak self] in self?.focusComposer() }
    files.desk.onStartModSession = { [weak self] deskID in
      guard let self, let session = self.workspace.session(id: deskID) else { return }
      self.startSessionFromRail(session)
    }
    running.onStartSession = { [weak self] session in self?.startSessionFromRail(session) }
    running.onArchive = { [weak self] session in
      self?.rail.archive([session])
      self?.reload()
    }
    files.desk.onOpenModURL = { [weak self] deskID, url in
      guard let self, let session = self.workspace.session(id: deskID) else { return }
      self.openTag(url, of: session)
    }
    files.desk.onSideChatOpenURL = { [weak self] url in self?.openFromTranscript(url) ?? false }
    files.desk.onSideChatOpenFile = { [weak self] url in self?.openPath(url) }
    workspace.onCodexAccountUsage = { [weak self] usage in self?.applyCodexUsage(usage) }
    workspace.onSessionsChanged = { [weak self] in
      guard let self else { return }
      if let row = self.workspace.selectedSession, row.engine == .codex, row.onStateChange == nil {
        self.reattachIfNeeded(row)
      }
      self.reload()
    }
    rail.onSelectWorktree = { [weak self] worktreeID in
      guard let self else { return }
      self.workspace.selectedWorktreeID = worktreeID
      self.workspace.selectedSessionID = nil
      self.resumeSelectedSessionIfNeeded()
      self.reload()
    }
    rail.onAdoptRepository = { [weak self] source, id, destination in
      self?.adoptRepository(id, from: source, at: destination) ?? false
    }
    rail.onCloseRepository = { [weak self] repositoryID in self?.closeRepository(id: repositoryID) }
    // The workspace has already been rearranged by the drop; reload redraws the rail and records
    // the new order, which rides the worktree paths it was already saving.
    rail.onReorderRepositories = { [weak self] in self?.reload() }
    rail.onNewSession = { [weak self] repositoryID, engine in
      self?.newSession(inRepository: repositoryID, engine: engine)
    }
    rail.fillSortMenu = { [weak self] menu in self?.fillRailSortMenu(menu) }
    rail.onNewSessionInWorktree = { [weak self] worktreeID, engine in
      guard let self, let worktree = self.workspace.worktree(id: worktreeID) else { return }
      self.makeSession(in: worktree, engine: engine)
    }
    rail.onStartSession = { [weak self] session in self?.startSessionFromRail(session) }
    rail.onDetachSession = { [weak self] session in self?.detach(session) }
    rail.onNestSession = { [weak self] session, parent in self?.nest(session, under: parent) }
    rail.mayNest = { [weak self] session, parent in
      self?.mayNest(session, under: parent) ?? false
    }
    rail.mayDetach = { [weak self] session in self?.mayDetach(session) ?? false }
    rail.moveRefusal = { [weak self] session in self?.moveRefusal(session) }
    rail.moveDestinations = { [weak self] session in self?.moveDestinations(for: session) ?? [] }
    rail.onMoveSession = { [weak self] session, url in self?.moveFolder(session, to: url) }
    rail.scratchMoveRefusal = { [weak self] session in self?.scratchMoveRefusal(session) }
    rail.onMoveToScratch = { [weak self] session in self?.moveToScratch(session) }
    rail.onResumePreviousConversation = { [weak self] session in
      self?.resumePreviousConversation(of: session)
    }
    // The rail has already confirmed — deleting unlinks the transcript, so there is no undo.
    rail.onSetTags = { [weak self] session, tags in self?.setTags(tags, for: session) }
    rail.onRename = { [weak self] session, name in self?.rename(session, to: name) }
    rail.onSuggestTitle = { [weak self] session, done in
      guard let self else { return done(nil) }
      self.suggestTitle(for: session, done: done)
    }
    rail.onOpenTag = { [weak self] url, session in self?.openTag(url, of: session) }
    rail.onDeleteSession = { [weak self] session in
      // The desk goes with the session, so an unsaved edit on it is asked about first; a Cancel
      // keeps the session.
      guard let self, self.files.desk.confirmClosing(desks: [session.id]) else { return }
      if session.engine == .codex {
        // The desk takes no edit while the delete is pending (`isEditingHeld`).
        _ = self.workspace.deleteSession(session) { [weak self] deleted in
          if deleted { self?.files.desk.deleteMachines(ofSession: session.id) }
          self?.reload()
        }
      } else if self.workspace.deleteSession(session) {
        self.files.desk.deleteMachines(ofSession: session.id)
      }
      self.reload()
    }
    // Refining the query while a session is already open does not reload the window, so bridge
    // the new terms straight to the transcript and re-mark where it matches.
    rail.onSearchChanged = { [weak self] in
      guard let self else { return }
      self.running.highlightTerms = self.rail.searchTerms
      self.running.refreshHighlight()
    }
    rail.scratchElsewhere = { [weak self] in self?.scratchElsewhere() ?? [] }
    rail.onSelectSession = { [weak self] session in
      // Another window's scratch session is taken over first: it is shown in one window at most.
      guard let self, self.takeScratchSession(session) else { return }
      self.workspace.selectedWorktreeID = session.worktreeID
      self.workspace.selectedSessionID = session.id
      self.resumeSelectedSessionIfNeeded()
      self.reload()
    }
    // Return or a double-click on a session row is the master-detail dive: the selection has
    // already moved via onSelectSession, so this only carries focus into the composer. Arrowing
    // through the rail deliberately does not fire it — surveying sessions should not keep yanking
    // focus out of the list.
    rail.onActivateSession = { [weak self] in self?.focusComposer() }
    // A search hit was clicked: open its session, then jump the transcript to that occurrence.
    // The jump is set after reload so it lands on the freshly-attached transcript (and waits for
    // an async history load when the session was detached).
    rail.onSelectMatch = { [weak self] session, offset, length in
      guard let self, self.takeScratchSession(session) else { return }
      self.workspace.selectedWorktreeID = session.worktreeID
      self.workspace.selectedSessionID = session.id
      self.resumeSelectedSessionIfNeeded()
      self.reload()
      self.running.jumpToOffset(offset, length: length)
    }
    // Redraw once the git query comes back.
    files.onNeedsReload = { [weak self] in self?.reload() }
    files.onSetMaximized = { [weak self] maximized in
      self?.setMaximized(maximized ? .desk : nil)
    }
    files.desk.onTabsChanged = { [weak self] in self?.updateDeskFold() }
    running.onSetMaximized = { [weak self] maximized in
      self?.setMaximized(maximized ? .session : nil)
    }
    // The ± is drawn by the toolbar, so a refresh dropping a scope that went empty has to reach
    // the item that draws it.
    files.panel.onScopeChanged = { [weak self] in self?.updateFilesToolbarItem() }
    // The desk's + button opens a terminal in the selected worktree, same as ⌃⌘T.
    files.onNewTerminal = { [weak self] cwd in self?.newTerminal(at: cwd) }
    // The `edit … waiting true` verbs behind the terminals' $EDITOR suspend until the tab they
    // opened closes; the desk says when.
    files.desk.onFileTabClosed = { tabID, _ in EditWaiters.tabClosed(tabID) }
    // A watched worktree's files moved: refresh in place, no full reload.
    workspace.onWorktreeFilesChanged = { [weak self] id, changed in
      self?.worktreeFilesChanged(id, changed: changed)
    }
    // Something moved on disk in the worktree on screen: the files panel lists again the
    // directories it touched. Nothing else moves on this — the rail, the diffstat and the tabs
    // are measured against git, and wait for its answer above.
    workspace.onWorktreePathsMoved = { [weak self] id, paths in
      guard let self, id == self.workspace.selectedWorktreeID else { return }
      self.files.panel.pathsMoved(paths)
    }

    WorkspaceWindowController.all.append(self)
    reload()
    applyDefaultFrame()

    // Not during launch: restoration runs between willFinishLaunching and
    // didFinishLaunching, so anything queued here fires *before* the saved widths have
    // been decoded — it would lay out the defaults and then record them over the top.
    // The app delegate arranges the restored windows; this covers ones opened later.
    DispatchQueue.main.async { [weak self] in
      guard WorkspaceWindowController.hasFinishedLaunching else { return }
      self?.arrangeColumnsIfNeeded()
      // The scratch sessions the last window to close took off every rail come back here.
      if let self { Self.adoptUnheldScratch(into: self) }
    }

    for splitView in [
      splitController.splitView, columnsController.splitView, files.panel.splitView,
    ] {
      observers.append(
        NotificationCenter.default.addObserver(
          forName: NSSplitView.didResizeSubviewsNotification,
          object: splitView, queue: .main
        ) { [weak self] _ in
          self?.files.panel.dividerMoved()
          self?.recordColumnWidths()
          // A fold dragged shut is heard only here. The toggles note theirs as they are made,
          // since a slide's last resize lands after the act that asked for it.
          self?.recordColumnFolds()
          // The panel also collapses without the toggle — dragged shut, or squeezed out when the
          // column runs short — so the button's state follows the divider, not just the click.
          self?.updateFilesToolbarItem()
          // Both toolbar-hosted filters are sized from the column they sit over, so they are
          // re-fit wherever a divider lands.
          self?.updateRailToolbarItem()
          self?.fitStatusBesideUsage()
        })
    }

    // The rail's time buckets are derived at reload time, and every reload is event-driven — a
    // file event, a streamed fragment, a selection. Nothing of the sort happens at midnight, so
    // last night's rows would keep claiming "Today" until something unrelated refreshed them.
    // The day-change notification also arrives after a wake that crossed midnight, which covers
    // the window left open overnight.
    observers.append(
      NotificationCenter.default.addObserver(
        forName: .NSCalendarDayChanged, object: nil, queue: .main
      ) { [weak self] _ in
        self?.rail.reload()
      })

    observers.append(
      NotificationCenter.default.addObserver(
        forName: CodexAvailability.didChange, object: nil, queue: .main
      ) { [weak self] _ in
        guard let self else { return }
        self.workspace.syncCodexDiscovery()
        if let session = self.workspace.selectedSession, session.engine == .codex,
          let home = self.workspace.worktree(id: session.worktreeID)?.url
        {
          session.loadHistoryIfNeeded(at: home)
        }
        self.reload()
      })
    startSystemUsageTimer()
  }

  private var observers: [NSObjectProtocol] = []

  deinit {
    AppUpdate.shared.stopObserving(self)
    observers.forEach(NotificationCenter.default.removeObserver)
    systemUsageTimer?.invalidate()
    terminalTitleTimer?.invalidate()
  }

  required init?(coder: NSCoder) { fatalError("interface builder is not used") }

  /// Size and place a *fresh* window. Assigning contentViewController shrinks the window to its
  /// content's fitting size — the sum of the columns' minimum widths — so without this a new
  /// window opens at its own floor, in whatever corner the last one left.
  ///
  /// A restored window is exempt, and it has to be *told* it is one: the geometry cannot answer
  /// the question. This used to run only when `frame.width <= contentView.fittingSize.width + 8`,
  /// on the reading that a window still at its fitting size is a window with no saved frame to
  /// restore — but the split view's fitting width *is* the window's current width (measured:
  /// 1650 inside a 1650pt window), so the test was true of every window, and every restored
  /// frame was overwritten with the default size and re-centred. AppKit applies the saved frame
  /// once more after this runs, which is why the window usually still came back where it was
  /// left; which of the two landed last was a race, and a lost one is saved by the next quit, so
  /// the window kept the default frame from then on.
  private func applyDefaultFrame() {
    // AppKit re-fits the window later in the same run loop, so this has to wait one
    // turn to take effect. That turn is also what makes `isRestored` readable here: the
    // restoration path sets it on the controller as soon as init returns.
    DispatchQueue.main.async { [weak self] in
      guard let self, let window = self.window,
        let screen = window.screen ?? NSScreen.main
      else { return }
      // A restored window has its saved frame by this turn — AppKit applies it while
      // `restoreWindow` is still returning. One still standing at its floor is one restoration
      // had no frame to give (state discarded because the machine's "close windows when
      // quitting" was on, state written before there was a window to save), and it takes the
      // default like a fresh window rather than opening at the columns' minimums.
      let atFloor =
        window.frame.width <= window.minSize.width && window.frame.height <= window.minSize.height
      guard !self.isRestored || atFloor else { return }
      let size = NSSize(
        width: min(1400, screen.visibleFrame.width - 80),
        height: min(900, screen.visibleFrame.height - 80))
      window.setFrame(NSRect(origin: window.frame.origin, size: size), display: true)
      // The first fresh window centres and seeds the cascade point; each one after steps
      // off it. cascadeTopLeft *places* the window at the point it is given and *returns*
      // the next point down-right — so the return value is what threads forward. Passing a
      // window's own top-left (the old bug) just drops the newcomer exactly on top of it.
      if let point = WorkspaceWindowController.cascadePoint {
        WorkspaceWindowController.cascadePoint = window.cascadeTopLeft(from: point)
      } else if let previous = WorkspaceWindowController.all.last(where: { $0 !== self })?.window {
        // Windows are already up (restored, say) but no run has been seeded yet — start
        // the staircase from the most recent one. `from: .zero` is a no-op move that still
        // returns that window's offset next point, so it seeds without shoving it.
        let seed = previous.cascadeTopLeft(from: .zero)
        WorkspaceWindowController.cascadePoint = window.cascadeTopLeft(from: seed)
      } else {
        window.center()
        WorkspaceWindowController.cascadePoint = window.cascadeTopLeft(from: .zero)
      }
    }
  }

  /// Put the columns back where they were left, or lay them out for the first time.
  ///
  /// Recording is suppressed until this has run: the split views resize several times while
  /// the window is being built, and each of those would otherwise overwrite the widths being
  /// restored with whatever the half-built layout happened to be.
  func arrangeColumnsIfNeeded() {
    guard !hasArrangedColumns else { return }
    let splitView = splitController.splitView
    guard splitView.bounds.width > 0 else { return }
    hasArrangedColumns = true
    // Record whatever this leaves behind, so the very first arrangement is saved too —
    // otherwise nothing is written until something happens to resize a column.
    defer {
      // After the widths, so a column folded here reopens at the width it was left at.
      applyColumnFolds()
      isArrangingColumns = false
      recordColumnWidths()
      // After the record, so what is saved is the arrangement with the desk in it — and without
      // an animation, since the window is only now being laid out at all.
      updateDeskFold(animated: false)
    }

    // Two dividers, one per split now that the columns are nested: the rail's is the outer
    // split's, the transcript/desk one the inner split's — and the inner one is measured from
    // the columns' own leading edge, not the window's, so the rail's width is not added in.
    if workspace.historyHeight > 0 {
      files.panel.historyHeight = CGFloat(workspace.historyHeight)
    }
    let widths = workspace.columnWidths
    if widths.count == 3, widths[0] > 0, widths[1] > 0 {
      splitView.setPosition(widths[0], ofDividerAt: 0)
      if widths[2] > 0 {
        splitView.setPosition(splitView.bounds.width - widths[2], ofDividerAt: 1)
      }
      columnsController.splitView.setPosition(widths[1], ofDividerAt: 0)
      return
    }

    // Give the desk — the review surface — the most width, but start the rail wide enough to
    // read a session title, not just its first few characters.
    let rail: CGFloat = 300
    // Both defaults give way before the desk and the transcript are squeezed below what they
    // need: ask for all three on a narrow screen and the split view honours the minimums by
    // taking it out of the rail, which lands it on 200 with its filter dropped from the toolbar.
    let available = splitView.bounds.width
    let panel = filesPanelItem.minimumThickness
    let running = max(420, (available - rail - panel) * 0.42)
    splitView.setPosition(rail, ofDividerAt: 0)
    splitView.setPosition(available - panel, ofDividerAt: 1)
    columnsController.splitView.setPosition(running, ofDividerAt: 0)
  }

  /// The transcript and the desk together, as their own items ask for them.
  private static let columnsMinimumWidth: CGFloat = 640

  /// Two rows of the transcript, a composer and a tab strip — the height below which the window
  /// is no longer a window anyone works in. Unlike the widths, nothing in the toolbar moves it.
  private static let windowMinimumHeight: CGFloat = 520

  /// What the panel's row of the toolbar needs — see where it is set for the measurement. The
  /// panel opens at this too: the row defines both, so there is one number rather than a default
  /// that can drift below the floor it is clamped to.
  ///
  /// Two numbers, because the row's width is the display mode's. `Icon and Text` — which the
  /// bar's own right-click menu offers, and which nothing here can refuse — writes a caption
  /// under every glyph, and the ± alone goes from 44pt to the width of "Changed Files Only".
  /// The floor follows the row rather than the row being forbidden its captions: the panel is
  /// pushed as wide as the mode needs, and the desk pays for a choice its owner made. Measured
  /// the way the 280 was, and by the same test: the captioned row clears at 366, so 372 carries
  /// the few points of slack the other number does. `ToolbarRowFitsTests` measures both.
  static func filesPanelMinimumWidth(labelled: Bool) -> CGFloat { labelled ? 372 : 280 }

  /// The rail's floor, on the same rule. What the captions cost here is the sidebar toggle
  /// AppKit itself draws — 44pt becomes 58 with "Sidebar" under it — and the section's own
  /// filter is what runs out of room: a toolbar item that no longer fits is not shrunk but
  /// moved to the overflow menu, so the field does not narrow, it vanishes.
  ///
  /// Re-measured for the macOS 27 SDK, whose toolbar seats each item on a glass platter and
  /// spaces them wider: the same row now drops its filter below a 292pt rail uncaptioned and a
  /// 308pt one captioned, twelve points more in both, where it had cleared 280 and 296. The
  /// floors carry four points of slack over that, as the panel's do. The panel's own row was
  /// re-measured on the same run and still clears its 280 and 372 — measured with the rail held
  /// wide, since an item the rail drops reflows the whole bar and reads as the panel's failure.
  ///
  /// The sort pull-down then cost the row its width plus the bar's spacing: it is clipped below a
  /// 336pt rail uncaptioned and a 352pt one captioned, so the floors moved by 44 to the same four
  /// points of slack. What a clipped item costs is not only itself — the overflow chevron it
  /// raises sits at the bar's far end and shifts the panel's row along with it, which is how it
  /// was found, as the panel's test failing.
  static func railMinimumWidth(labelled: Bool) -> CGFloat { labelled ? 356 : 340 }

  /// What the desk is allowed to ask for, and how hard it holds it. A tab whose content resists
  /// compression harder than this does not get a wider desk — it wins the argument, moves the
  /// divider and takes the width out of the transcript column beside it, which is what opening a
  /// commit tab used to do. `CommitTabTests` sets the two against each other and is where the next
  /// stubborn label fails.
  static let deskMinimumWidth: CGFloat = 320
  static let deskHoldingPriority = NSLayoutConstraint.Priority(260)

  /// Held for as long as the window is: dropping it stops the floors following the mode.
  private var displayModeObservation: NSKeyValueObservation?

  /// The floors the toolbar's row imposes on the columns under it, re-read whenever the display
  /// mode moves. Captions make every section wider, and a section that outgrows its column is
  /// what puts the panel's filter out over the desk and drops the rail's into the overflow menu.
  ///
  /// The window's own minimum goes up with them, or the split view is asked to honour floors
  /// that do not fit inside it and takes the difference out of one of the columns — which is
  /// the spill this exists to prevent, arrived at by another route.
  /// Whether the captions' floors are what the columns are sitting on — see `recordColumnWidths`.
  private var isDisplayModeHoldingTheColumns: Bool {
    filesPanelItem.minimumThickness > Self.filesPanelMinimumWidth(labelled: false)
  }

  func applyToolbarDisplayMode() {
    let labelled = window?.toolbar?.displayMode != .iconOnly
    let panel = Self.filesPanelMinimumWidth(labelled: labelled)
    let rail = Self.railMinimumWidth(labelled: labelled)
    guard filesPanelItem.minimumThickness != panel || railItem.minimumThickness != rail else {
      return
    }
    filesPanelItem.minimumThickness = panel
    railItem.minimumThickness = rail
    window?.minSize = NSSize(
      width: rail + Self.columnsMinimumWidth + panel, height: Self.windowMinimumHeight)
  }

  private var isArrangingColumns = true
  private var hasArrangedColumns = false

  /// Set once AppKit has finished restoring, so a window built during launch does not
  /// arrange itself before its saved widths arrive.
  static var hasFinishedLaunching = false

  private func recordColumnWidths() {
    guard !isArrangingColumns else { return }
    // Nothing measured under the captions is saved, because the captions are not: a restored
    // window's bar starts at icons, and `Icon and Text` pushes the panel out to a width nobody
    // dragged it to — which the transcript beside it pays for, so the drift is not the panel's
    // alone. The whole arrangement belongs to a mode that will not be there next time, and the
    // widths from before it are the ones that will still mean something.
    guard !isDisplayModeHoldingTheColumns else { return }
    // Nor anything measured while one column has the window: those widths belong to a mode that
    // is not saved either, and the arrangement to go back to is the one it was entered from. The
    // zero guard below does not cover it — a maximized desk folds both of the columns this
    // reads, so they measure nothing and it catches them, but a maximized session leaves the
    // transcript standing at the full width of the window.
    guard maximized == nil else { return }
    // Nor while an empty desk has given the conversation its width: the transcript stands at
    // the width of the pair, and replayed after a relaunch that is a desk squeezed to its
    // minimum the moment a tab opens. The width it had beside the desk is the one to keep.
    guard !deskItem.isCollapsed else { return }
    // The wrapper each split view puts around an item's view, not the item's view itself: a
    // sidebar item insets its content, so recording the inner width and feeding it back to
    // setPosition loses that inset on every launch — the rail shrank 8pt each time. Reached
    // through the view rather than by indexing `splitView.subviews`, which holds the wrappers
    // and the divider views in no particular order.
    guard let railWidth = rail.view.superview?.frame.width,
      let runningWidth = running.view.superview?.frame.width,
      let panelWidth = files.panel.view.superview?.frame.width,
      railWidth > 0, runningWidth > 0
    else { return }
    // A collapsed panel measures zero, which would overwrite the width it will reopen at, so it
    // keeps whatever was last recorded.
    let panel =
      filesPanelItem.isCollapsed
      ? (workspace.columnWidths.count == 3 ? workspace.columnWidths[2] : 0) : Double(panelWidth)
    let widths = [Double(railWidth), Double(runningWidth), panel]
    // Zero while the section is folded, which the same rule covers: keep the height it will
    // reopen at rather than recording the fold as a height of nothing.
    let history = files.panel.historyHeight > 0 ? Double(files.panel.historyHeight) : nil
    let historyChanged = history.map { $0 != workspace.historyHeight } ?? false
    if let history, historyChanged { workspace.historyHeight = history }
    guard widths.allSatisfy({ $0 > 0 }) else { return }
    guard widths != workspace.columnWidths || historyChanged else { return }
    workspace.columnWidths = widths
    window?.invalidateRestorableState()
  }

  /// The folds saved with the window, put back without a slide: the window is only now being
  /// laid out. Nothing to undo for a column left open — every column starts that way.
  private func applyColumnFolds() {
    let folds = workspace.columnFolds
    if folds.rail { railItem.isCollapsed = true }
    if folds.filesPanel { filesPanelItem.isCollapsed = true }
    files.panel.restoreHistoryFold(folds.history)
    updateRailToolbarItem()
    updateFilesToolbarItem()
  }

  /// Note which columns are folded by hand, so the window comes back that way. While a column has
  /// the window, what is noted is the arrangement the mode was entered from — the one leaving it
  /// leads back to — since the mode itself is never saved. Unlike the widths this is recorded
  /// under the toolbar's captions too: they push a column wider, but fold nothing.
  private func recordColumnFolds() {
    guard hasArrangedColumns, !isArrangingColumns else { return }
    let folds = Workspace.ColumnFolds(
      rail: maximized?.rail ?? railItem.isCollapsed,
      filesPanel: maximized?.panel ?? filesPanelItem.isCollapsed,
      history: files.panel.isHistoryFolded)
    guard folds != workspace.columnFolds else { return }
    workspace.columnFolds = folds
    window?.invalidateRestorableState()
  }

  // MARK: - Toolbar

  // Interrupt and New Session used to sit here; they moved to where the hands already are —
  // stop into the composer, new-session into the rail — leaving the bar to carry only the
  // worktree name and diffstat, plus the two panel toggles. The sidebar toggle is built by
  // AppKit itself — the delegate is never asked for it — and acts through the responder chain,
  // landing on the split view controller like View ▸ Hide Sidebar does.
  //
  // Two tracking separators cut the bar into sections that follow the dividers below, so each
  // collapsible edge's toggle sits over the panel it collapses: the sidebar toggle rides the
  // full-height rail's section beside the traffic lights, and the files toggle heads the
  // section over the files panel. The worktree name opens the content section — a title
  // belongs over the thing it names, not over the rail. This reverses an earlier no-separator
  // decision: in a full-width bar the separator only made collapsing drag the toggle across a
  // bar that was meant to be left-aligned, but with the rail full height the sections are the
  // arrangement, and a toggle sliding home when its panel closes is the system's own motion.
  func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
    // Usage rides the content section's trailing edge (after a flexible space): an account-wide
    // figure, not tied to the worktree the status names, so it sits at the content's far end —
    // the app's own CPU/memory footprint after it, the plan's consumption first, the machine
    // cost second. The files section is the panel's one row of chrome: its filter spanning the
    // panel, then the ± scope and the toggle keeping the window's corner — three separate items,
    // so each draws in its own capsule instead of the neighbours reading as though they were
    // inside the field's bezel.
    // Each section carries its own column's chrome: the rail's session filter beside the sidebar
    // toggle, the worktree's name and the machine's load over the session it names, the panel's
    // filter and scope over the panel. The rail's toggle sits at its section's trailing edge —
    // against the divider it moves, mirroring the files toggle at the window's far corner — and
    // it takes a flexible space to keep it there: the section is packed from the leading edge,
    // and its leading edge is not fixed. The traffic lights spend the first ~70pt of it in a
    // window and none of it in full screen, where they are gone, so without the space the row
    // slid left by that much and the toggle stood in the middle of the rail.
    [
      .sessionFilter, .flexibleSpace, .sessionSort, .toggleSidebar, .sidebarTrackingSeparator,
      .sessionHistory, .status,
      .flexibleSpace, .appUpdate, .codexUsage, .claudeUsage, .systemUsage,
      .filesSeparator, .filesFilter,
      .flexibleSpace, .filesScope, .toggleHistory, .toggleFiles,
    ]
  }

  func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
    toolbarDefaultItemIdentifiers(toolbar)
  }

  func toolbar(
    _ toolbar: NSToolbar, itemForItemIdentifier identifier: NSToolbarItem.Identifier,
    willBeInsertedIntoToolbar flag: Bool
  ) -> NSToolbarItem? {
    switch identifier {
    case .status:
      let item = NSToolbarItem(itemIdentifier: identifier)
      item.view = statusView
      // The toolbar builds its items on its own schedule (lazily, before the window is
      // visible), so the item may be born after visibility was last decided — apply the
      // current answer rather than assuming the default.
      item.isHidden = !isStatusToolbarItemVisible
      statusToolbarItem = item
      return item
    case .systemUsage:
      let item = NSToolbarItem(itemIdentifier: identifier)
      item.view = systemUsageLabel
      return item
    case .sessionHistory:
      // The content section's leading edge, not the rail's: the rail's row is spent to the
      // point on its filter, and two buttons there would take its floor up by their width.
      // Over the conversation is also where Finder and Xcode put theirs — first in the column
      // whose contents they change.
      //
      // One item hosting both, not an image item each: the bar gives every image item a 44pt
      // slot whatever its glyph, and two chevrons 12pt wide came out 88pt — wider than the
      // worktree name beside them. A view item is as wide as its view. It is also not
      // autovalidated, so whether there is anywhere to go is written in `reload`.
      let item = NSToolbarItem(itemIdentifier: identifier)
      item.label = "Back/Forward"
      item.view = sessionHistoryControl
      return item
    case .sessionFilter:
      // A plain view item, unlike the files filter's `NSSearchToolbarItem`: a search item placed
      // in the sidebar section renders as its collapsed magnifier button no matter how much room
      // it is given (measured — the field stayed 31pt wide at every preferred width). Hosting the
      // field directly keeps it a field. The capsule that swallowed the files panel's controls is
      // not a risk here: nothing else shares this item.
      let item = NSToolbarItem(itemIdentifier: identifier)
      item.label = "Filter Sessions"
      // The width constraint is made once and kept (`sessionFilterWidth`): the toolbar asks for
      // its items more than once over a window's life, and a second constraint on the same field
      // fights the first — the field froze at whatever width was current when it was built.
      _ = sessionFilterWidth
      item.view = rail.filterSearchField
      sessionFilterToolbarItem = item
      updateRailToolbarItem()
      return item
    case .sessionSort:
      // The rail's order, beside the rail's filter: both say how the column under them reads.
      // A glyph that pulls down a menu rather than a pop-up naming the order — a name costs the
      // row its width, and the row is what the rail's floor is measured from (see
      // `railMinimumWidth`). The checkmark in the menu says which order is on.
      //
      // A view item hosting its own pull-down, the way the history chevrons are one: the bar gives
      // an image item — `NSMenuToolbarItem` included — a 44pt slot whatever its glyph, and on the
      // rail's row that slot is what decides whether the filter stays in the bar.
      let item = NSToolbarItem(itemIdentifier: identifier)
      item.label = "Sort"
      item.toolTip = "Sort Sessions"
      item.view = sessionSortButton
      sessionSortToolbarItem = item
      updateRailToolbarItem()
      return item
    case .filesFilter:
      // The field hosted directly, as the rail's is: `NSSearchToolbarItem` renders as its
      // collapsed magnifier button here whatever width it is offered. Its own item, never packed
      // with the ± — two controls in one item and the toolbar draws them inside one capsule, so
      // the ± and the toggle read as though they were inside the field's bezel.
      let item = NSToolbarItem(itemIdentifier: identifier)
      item.label = "Filter Files"
      _ = filesFilterWidth
      item.view = files.panel.filterSearchField
      filesFilterToolbarItem = item
      updateFilesToolbarItem()
      return item
    case .filesScope:
      let item = NSToolbarItem(itemIdentifier: identifier)
      item.label = "Changed Files Only"
      // Left to the toolbar's own sizing, like the toggle it sits beside — the glyph carried a
      // 10pt symbol configuration when it lived in the panel, which read visibly smaller than
      // its neighbours up here. Unbordered, like the sidebar toggle across the window: the bar
      // carries glyphs, not a row of capsules, so the ± says it is on by taking the accent
      // colour (`scopeImage`) rather than by filling a pill.
      item.image = Self.scopeImage(on: false)
      item.isBordered = false
      item.target = self
      item.action = #selector(toggleFilesScope(_:))
      filesScopeToolbarItem = item
      updateFilesToolbarItem()
      return item
    case .toggleHistory:
      let item = NSToolbarItem(itemIdentifier: identifier)
      item.label = "History"
      // The panel's other half, folded from the same row as the ± beside it — and accented the
      // same way while it is open, rather than filling a pill.
      item.image = Self.historyImage(on: false)
      item.isBordered = false
      item.target = self
      item.action = #selector(toggleHistorySection(_:))
      historyToolbarItem = item
      updateFilesToolbarItem()
      return item
    case .filesSeparator:
      // Divider 1 of the window's own split: the desk/panel boundary, now that the panel is a
      // column of the window rather than of the desk.
      return NSTrackingSeparatorToolbarItem(
        identifier: identifier, splitView: splitController.splitView, dividerIndex: 1)
    case .toggleFiles:
      let item = NSToolbarItem(itemIdentifier: identifier)
      item.label = "Files"
      item.image = Self.barGlyph("sidebar.trailing", description: "Files", accented: false)
      item.isBordered = false
      item.target = self
      item.action = #selector(toggleFilesPanel(_:))
      filesToolbarItem = item
      updateFilesToolbarItem()
      return item
    case .appUpdate:
      let item = NSToolbarItem(itemIdentifier: identifier)
      item.label = "Update hukan"
      // Accented rather than bordered, the way the ± says it is on: the bar carries glyphs, not a
      // row of capsules. It is the one item here that acts rather than reads, which is what the
      // accent is doing — the two figures beside it are secondary-tinted and stay that way.
      item.image = Self.updateImage()
      item.isBordered = false
      item.target = self
      item.action = #selector(upgradeApp(_:))
      // Born hidden and revealed only by a check that came back ahead of this build, like the
      // usage item beside it: on a build that is current there is nothing here at all.
      item.isHidden = AppUpdate.shared.available == nil
      appUpdateToolbarItem = item
      updateAppUpdateToolbarItem()
      return item
    case .codexUsage: return codexUsageItem
    case .claudeUsage: return claudeUsageItem
    default:
      return nil
    }
  }

  private weak var appUpdateToolbarItem: NSToolbarItem?

  /// The glyph for "there is a newer hukan than this one", in the accent colour. A downward arrow
  /// into a tray is what every installer on this machine draws for the same sentence.
  private static func updateImage() -> NSImage? {
    let configuration = NSImage.SymbolConfiguration(pointSize: 12, weight: .medium)
      .applying(NSImage.SymbolConfiguration(paletteColors: [.controlAccentColor]))
    return NSImage(
      systemSymbolName: "arrow.down.circle", accessibilityDescription: "Update hukan")?
      .withSymbolConfiguration(configuration)
  }

  /// Show the item exactly while a newer version is being distributed, and say which in the
  /// tooltip — the bar has no room for two version numbers, and the only thing the glyph has to
  /// carry on its own is that there is something to do.
  private func updateAppUpdateToolbarItem() {
    guard let item = appUpdateToolbarItem else { return }
    defer { fitStatusBesideUsage() }
    guard let available = AppUpdate.shared.available else {
      item.isHidden = true
      item.toolTip = nil
      return
    }
    item.isHidden = false
    item.toolTip =
      "hukan \(AppUpdate.shared.runningVersion) → \(available)\n"
      + "Upgrades with Homebrew in a terminal. Restart hukan afterwards."
  }

  /// Hand the upgrade to a terminal and get out of the way. No confirmation: nothing is destroyed
  /// and nothing is quit — the terminal window shows the whole of it and is interruptible there,
  /// which is more than an alert would have said.
  @objc func upgradeApp(_ sender: Any?) {
    AppUpdate.shared.upgrade()
  }

  private weak var sessionFilterToolbarItem: NSToolbarItem?
  /// A constant, not sized from the rail it filters. Sizing a toolbar field from the column
  /// under it is a loop: the wider field widens the section, the section's tracking separator
  /// moves the divider it tracks, the column narrows, and the next pass asks for less again
  /// (measured on the files side before its filter moved into the panel: 279 → 258 → 180pt).
  /// It also has to finish inside the rail — the traffic lights and the toggle spend the
  /// section's first ~160pt, and an item asking for more than its section holds is dropped
  /// outright rather than shrunk, which is how this one vanished the first time it was tried.
  ///
  /// 144 rather than the 130 it was built at, because the placeholder outgrew it: the two fields
  /// took a verb and a noun each so that the keys aiming at them could be told apart from the
  /// field rather than from a toolbar label icon mode never draws, and `Filter Sessions` needs
  /// 87.9pt of text where 130 leaves 75.5 — it read `Filter Sessio`. A search field spends 54.5
  /// of its width on the magnifier and its insets, so the number is that plus the string, and it
  /// is measured rather than derived: what a bare field answers about its own chrome is not what
  /// one in the bar does. `ToolbarRowFitsTests` measures the placeholder against the field, so
  /// the next string to outgrow this fails there instead of being clipped in silence.
  ///
  /// 144 is also the last width the uncaptioned floor absorbs: measured, the item survives at a
  /// 280pt rail at 144 and is dropped at 148, so the ordinary window keeps its minimum and only
  /// `Icon and Text` pays — see `railMinimumWidth`.
  private lazy var sessionFilterWidth: NSLayoutConstraint = {
    let constraint = rail.filterSearchField.widthAnchor.constraint(equalToConstant: 144)
    constraint.isActive = true
    return constraint
  }()

  /// The rail's filter belongs to the rail, so it goes with it — hidden while the rail is
  /// collapsed.
  func updateRailToolbarItem() {
    let collapsed = splitController.splitViewItems.first?.isCollapsed == true
    sessionSortToolbarItem?.isHidden = collapsed
    guard let sessionFilterToolbarItem else { return }
    _ = sessionFilterWidth
    sessionFilterToolbarItem.isHidden = collapsed
  }

  private weak var sessionSortToolbarItem: NSToolbarItem?
  /// Fills the toolbar's sort menu each time it opens, so the tag kinds offered are the ones the
  /// window's sessions carry now.
  private lazy var railSortMenuDelegate = RailSortMenuDelegate(pullDown: true) { [weak self] in
    self
  }
  /// The glyph the rail's order is pulled down from. A pull-down shows its menu's first item as
  /// its face, so the delegate keeps one there holding the glyph.
  private lazy var sessionSortButton: NSPopUpButton = {
    let button = NSPopUpButton(frame: .zero, pullsDown: true)
    button.isBordered = false
    button.imagePosition = .imageOnly
    (button.cell as? NSPopUpButtonCell)?.arrowPosition = .noArrow
    button.toolTip = "Sort Sessions"
    button.setAccessibilityLabel("Sort Sessions")
    let menu = NSMenu(title: "Sort Sessions")
    menu.delegate = railSortMenuDelegate
    menu.addItem(Self.sortFaceItem())
    button.menu = menu
    // The glyph's own size. A pull-down left to its intrinsic width keeps room for a title and an
    // arrow it does not draw, and an item the bar thinks is that wide is clipped into the
    // overflow menu — whose chevron then shoves every row after it along.
    button.translatesAutoresizingMaskIntoConstraints = false
    NSLayoutConstraint.activate([
      button.widthAnchor.constraint(equalToConstant: 24),
      button.heightAnchor.constraint(equalToConstant: 24),
    ])
    return button
  }()

  /// The pull-down's face: the glyph, and nothing a click can choose.
  static func sortFaceItem() -> NSMenuItem {
    let face = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    face.image = barGlyph("arrow.up.arrow.down", description: "Sort Sessions", accented: false)
    return face
  }

  /// The rail's orders as menu items, the one that is on checked — what the toolbar's glyph pulls
  /// down, View ▸ Sort Sessions By lists and the rail's own right-click offers, so the three can
  /// never disagree. A tag order is offered per kind the window's sessions carry, and the kind is
  /// a submenu since there may be several.
  func fillRailSortMenu(_ menu: NSMenu) {
    menu.removeAllItems()
    func item(_ title: String, _ value: String, on: Bool) -> NSMenuItem {
      let item = NSMenuItem(title: title, action: #selector(setRailSort(_:)), keyEquivalent: "")
      item.target = self
      item.representedObject = value
      item.state = on ? .on : .off
      return item
    }
    let sort = workspace.railSort
    menu.addItem(item("Last Instructed", "instructed", on: sort == .lastInstructed))
    menu.addItem(item("Branch", "branch", on: sort == .branch))
    let kinds = workspace.tagKinds
    let tag = NSMenuItem(title: "Tag", action: nil, keyEquivalent: "")
    if case .tag = sort { tag.state = .on }
    if kinds.isEmpty {
      tag.isEnabled = false
      tag.toolTip = "No session has a tag yet"
    } else {
      let submenu = NSMenu(title: "Tag")
      for kind in kinds {
        submenu.addItem(item(kind, "tag:" + kind, on: isSortedBy(kind: kind, sort)))
      }
      tag.submenu = submenu
    }
    menu.addItem(tag)
  }

  /// Whether `sort` is by tags of `kind`, whatever case either was written in.
  private func isSortedBy(kind: String, _ sort: Workspace.RailSort) -> Bool {
    guard case .tag(let current) = sort else { return false }
    return current.caseInsensitiveCompare(kind) == .orderedSame
  }

  @objc func setRailSort(_ sender: NSMenuItem) {
    guard let value = sender.representedObject as? String else { return }
    switch value {
    case "branch": workspace.railSort = .branch
    case _ where value.hasPrefix("tag:"): workspace.railSort = .tag(String(value.dropFirst(4)))
    default: workspace.railSort = .lastInstructed
    }
    rail.reload()
    window?.invalidateRestorableState()
  }

  private weak var filesToolbarItem: NSToolbarItem?
  private weak var filesFilterToolbarItem: NSToolbarItem?
  private weak var filesScopeToolbarItem: NSToolbarItem?
  /// A constant, for the reason the rail's filter is one — see `sessionFilterWidth`. It stays at
  /// the 130 both were built at: `Filter Files` is 61.9pt of text against the 75.5 this leaves,
  /// so the placeholder that clipped on the rail fits here with room to spare, and a wider field
  /// would only take the panel's floor up for nothing. Sized to leave the ± and the toggle their
  /// room inside the panel's own section.
  private lazy var filesFilterWidth: NSLayoutConstraint = {
    let constraint = files.panel.filterSearchField.widthAnchor.constraint(equalToConstant: 130)
    constraint.isActive = true
    return constraint
  }()

  /// The toggle reads as pressed while the panel is open, the way a trailing-inspector button
  /// does, so the bar says which state the window is in rather than only what the click will do.
  /// The filter and the ± beside it belong to the panel, so they go with it when it collapses.
  func updateFilesToolbarItem() {
    // Not simply `isCollapsed`: that flips the moment the toggle is clicked — and so does the
    // column's frame, with only the presentation animated — so the field and the ± appeared over
    // an empty strip and waited for the column to slide in under them. While a reveal is in
    // flight the row stays away and `setFilesPanelCollapsed` brings it back at the end. Closing
    // needs no such care: the row leaves as the column starts going.
    let shown = isFilesPanelVisible && !isRevealingFilesPanel
    filesFilterToolbarItem?.isHidden = !shown
    // Whether these two are *enabled* is deliberately not written here — see
    // `validateToolbarItem`, which the bar asks and which overwrites anything set from outside.
    if let filesScopeToolbarItem {
      filesScopeToolbarItem.isHidden = !shown
      filesScopeToolbarItem.toolTip = files.panel.scopeToolTip
      // The image, not the button's state: an image item's view is AppKit's own and is not
      // handed back through `view`, so the scope says it is on by wearing the accent colour.
      filesScopeToolbarItem.image = Self.scopeImage(on: files.panel.isChangedOnlyScope)
    }
    if let historyToolbarItem {
      historyToolbarItem.isHidden = !shown
      historyToolbarItem.toolTip =
        files.hasHistory
        ? (files.isHistoryVisible ? "Hide History" : "Show History")
        : "Nothing committed in this worktree"
      historyToolbarItem.image = Self.historyImage(on: files.isHistoryVisible)
    }
    guard let filesToolbarItem else { return }
    filesToolbarItem.toolTip = shown ? "Hide Files" : "Show Files"
  }

  /// Whether an item in the bar can be pressed — asked for rather than set, which is the one
  /// difference between this and the menu's validation below.
  ///
  /// A toolbar autovalidates its visible items on every pass of the run loop, and an image item
  /// with a target answers that by enabling itself whenever the target merely responds to the
  /// action. So an `isEnabled` written in `updateFilesToolbarItem` was true again before the
  /// click that followed it: the ± and the History glyph drew plain and stayed pressable with
  /// nothing to scope to and nothing to fold. The `isHidden` beside them went on working, being a
  /// property the validation does not touch, which is what made the two look alike. The items
  /// hosting a view — the two filters, the readouts — never arrive here at all: AppKit leaves a
  /// custom view's item exactly as it was set.
  ///
  /// Nothing changed in this worktree is nothing to scope to, and nothing committed is nothing to
  /// fold; the glyph goes grey rather than toggling a section that is not drawn. What is grey
  /// here is never accented — a scope whose changed set has emptied lets go of itself in
  /// `refresh`, and a section with nothing to show is collapsed — so the two states cannot
  /// disagree in the one direction the palette-coloured symbol could not draw.
  func validateToolbarItem(_ item: NSToolbarItem) -> Bool {
    switch item.action {
    case #selector(toggleFilesScope(_:)):
      return files.panel.canScopeToChanged
    case #selector(toggleHistorySection(_:)):
      return files.hasHistory
    default:
      return true
    }
  }

  /// The History glyph, accented while the section is open — the ± convention, next to it.
  ///
  /// A region, not a clock: the button shows and hides the bottom band of this column, which is
  /// what the glyph draws, and it rhymes with the `sidebar.trailing` of the panel toggle beside
  /// it. A clock read as the heaviest thing in the bar next to the ±'s thin strokes, and the word
  /// "History" is already carried by the tooltip and the View menu.
  private static func historyImage(on: Bool) -> NSImage? {
    barGlyph("rectangle.bottomthird.inset.filled", description: "History", accented: on)
  }

  /// A glyph for the panel's row, sized to sit beside the sidebar toggle AppKit draws at the
  /// other end of the bar. Left unconfigured a symbol comes out a size larger than that one, and
  /// a bar whose two ends disagree about how big a glyph is reads as an accident.
  private static func barGlyph(_ name: String, description: String, accented: Bool) -> NSImage? {
    var configuration = NSImage.SymbolConfiguration(scale: .small)
    if accented {
      configuration = configuration.applying(
        NSImage.SymbolConfiguration(paletteColors: [.controlAccentColor]))
    }
    return NSImage(systemSymbolName: name, accessibilityDescription: description)?
      .withSymbolConfiguration(configuration)
  }

  /// The ± glyph, accented while the scope is on. Plain otherwise, so it reads as one of the
  /// bar's glyphs rather than a pressed control.
  private static func scopeImage(on: Bool) -> NSImage? {
    barGlyph("plus.forwardslash.minus", description: "Changed files only", accented: on)
  }

  private weak var historyToolbarItem: NSToolbarItem?
  private weak var statusToolbarItem: NSToolbarItem?
  private var isStatusToolbarItemVisible = true

  /// Usage for both agents belongs to the window. The selected session's
  /// context and cost belong to the header below it.
  private let codexUsageItem = PlanUsageItem(itemIdentifier: .codexUsage)
  private let claudeUsageItem = PlanUsageItem(itemIdentifier: .claudeUsage)

  /// The slash commands the last engine to start reported. See `attach` for why it is one list
  /// per window and why it is never saved.
  private var commandRoster: [ClaudeCommand] = []
  /// The window's answer about Remote Control, from the last engine to give one. Same scope and
  /// same lifetime as `commandRoster` — one install, one answer, never saved.
  private var remoteControlRoster: ClaudeRemoteControl?
  /// The login every session in this window shares, for the QR panel to name.
  private var accountEmail: String?

  private var displayedCodexUsage = CodexUsage()
  private var claudeUsage: ClaudeUsage.Snapshot?
  private var claudeUsageInFlight = false
  private var lastClaudeRead: Date?
  private var lastClaudeProbe: Date?

  /// Two independent account readings. A change of selection neither clears one
  /// nor makes a late reply for the other agent irrelevant.
  func refreshUsage(force: Bool = false) {
    if let session = workspace.sessions.first(where: { $0.engine == .codex && $0.isRunning }) {
      session.refreshCodexUsage(force: force)
    } else {
      workspace.codexDiscovery?.refreshUsage(force: force)
    }

    guard !claudeUsageInFlight else { return }
    if let session = workspace.sessions.first(where: { $0.engine == .claude && $0.isRunning }) {
      if !force, let lastClaudeRead, Date().timeIntervalSince(lastClaudeRead) < 5 { return }
      lastClaudeRead = Date()
      claudeUsageInFlight = true
      session.requestUsage { [weak self] snapshot in
        guard let self else { return }
        self.claudeUsageInFlight = false
        if let snapshot { self.applyUsage(snapshot) }
      }
    } else if !workspace.worktrees.isEmpty,
      ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil
    {
      // Reopening a Claude row is not required to see its account. Do not launch
      // another CLI on every rail redraw, or overwrite a newer live answer.
      if let last = lastClaudeRead, Date().timeIntervalSince(last) < 300 { return }
      if let last = lastClaudeProbe, Date().timeIntervalSince(last) < 300 { return }
      let issued = Date()
      lastClaudeProbe = issued
      ClaudeUsage.Probe.shared.read { [weak self] snapshot in
        guard let self, let snapshot, (self.lastClaudeRead ?? .distantPast) < issued else { return }
        self.applyUsage(snapshot)
      }
    }
  }

  private func applyCodexUsage(_ usage: CodexUsage) {
    guard displayedCodexUsage != usage else { return }
    displayedCodexUsage = usage
    codexUsageItem.display(PlanUsage(codex: usage))
    fitStatusBesideUsage()
  }

  func applyUsage(_ snapshot: ClaudeUsage.Snapshot) {
    guard claudeUsage != snapshot else { return }
    claudeUsage = snapshot
    claudeUsageItem.display(PlanUsage(claude: snapshot))
    fitStatusBesideUsage()
  }

  /// A toolbar-sized, secondary-tinted SF Symbol for the usage cluster.
  private static func usageIcon(_ name: String) -> NSImage? {
    let configuration = NSImage.SymbolConfiguration(pointSize: 11, weight: .medium)
      .applying(NSImage.SymbolConfiguration(paletteColors: [.secondaryLabelColor]))
    return NSImage(systemSymbolName: name, accessibilityDescription: nil)?
      .withSymbolConfiguration(configuration)
  }

  /// Hukan's footprint (`cpu NN% · memorychip N.N GB`) — the app and its subprocess tree — at the
  /// toolbar's far end, after the plan usage. Unlike plan usage this is always shown (every process
  /// has a memory figure) and it is driven by a local timer (`systemUsageTimer`) rather than the
  /// `/usage` probe's slow, throttled cadence.
  private lazy var systemUsageLabel: NSTextField = {
    let field = NSTextField(labelWithString: "")
    field.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
    field.textColor = .secondaryLabelColor
    field.lineBreakMode = .byTruncatingTail
    field.alignment = .left
    // A fixed width, so the plan-usage item to its left holds still instead of being shoved
    // sideways every tick as this reading gains or loses a digit (a 3-digit percent, MB↔GB).
    // It is the toolbar's last item, so its right edge is pinned anyway; fixing the width pins the
    // left edge too. Wide enough for the worst realistic reading; content is leading-aligned, so a
    // short one simply leaves the slack at the trailing edge.
    field.translatesAutoresizingMaskIntoConstraints = false
    field.widthAnchor.constraint(equalToConstant: Self.systemUsageWidth).isActive = true
    return field
  }()

  private var systemUsageSampler = SystemUsageSampler()
  private var systemUsageTimer: Timer?
  /// A footprint gauge wants to feel live without churning: often enough to catch a busy agent,
  /// calm enough not to flicker. CPU is a delta over this interval, so it also sets the smoothing.
  private static let systemUsageInterval: TimeInterval = 3

  /// Start (or restart) the footprint timer and take an immediate reading so the toolbar is not
  /// blank until the first tick. Sampling is light enough to stay on the main thread.
  private func startSystemUsageTimer() {
    systemUsageTimer?.invalidate()
    refreshSystemUsage()
    let timer = Timer(timeInterval: Self.systemUsageInterval, repeats: true) { [weak self] _ in
      self?.refreshSystemUsage()
    }
    // Common modes so the reading keeps ticking through a live resize or a menu tracking loop,
    // rather than freezing whenever the run loop leaves the default mode.
    RunLoop.main.add(timer, forMode: .common)
    systemUsageTimer = timer
  }

  /// A terminal tab is named for the command holding its pty (see `TerminalSession.title`), and
  /// nothing announces one starting, so the set is polled. Quick enough that a command's name is
  /// there by the time you look at the tab, and each tick is two syscalls per terminal.
  private static let terminalTitleInterval: TimeInterval = 0.5
  private var terminalTitleTimer: Timer?

  /// Poll only while terminals exist: the first one starts the timer and the tick that finds none
  /// left stops it, which covers every way a terminal can go — ⌘W, `exit`, a closed repository —
  /// without each of those having to remember.
  private func startTerminalTitleTimerIfNeeded() {
    guard terminalTitleTimer == nil else { return }
    let timer = Timer(timeInterval: Self.terminalTitleInterval, repeats: true) {
      [weak self] timer in
      guard let self, !self.workspace.terminals.isEmpty else {
        timer.invalidate()
        self?.terminalTitleTimer = nil
        return
      }
      for terminal in self.workspace.terminals { terminal.refreshForegroundProcess() }
    }
    RunLoop.main.add(timer, forMode: .common)
    terminalTitleTimer = timer
  }

  private func refreshSystemUsage() {
    applySystemUsage(
      systemUsageSampler.sample(
        engines: Set(workspace.sessions.compactMap(\.enginePID)),
        shells: Set(workspace.terminals.compactMap(\.shellPID))))
  }

  private func applySystemUsage(_ snapshot: SystemUsageSampler.Snapshot) {
    let line = NSMutableAttributedString()
    func text(_ string: String) -> NSAttributedString {
      NSAttributedString(
        string: string,
        attributes: [
          .font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium),
          .foregroundColor: NSColor.secondaryLabelColor,
        ])
    }
    func segment(symbol: String, value: String) {
      if line.length > 0 { line.append(NSAttributedString(string: "   ")) }
      if let icon = Self.usageIcon(symbol) {
        let attachment = NSTextAttachment()
        attachment.image = icon
        let font = systemUsageLabel.font ?? .systemFont(ofSize: 11)
        attachment.bounds = CGRect(
          x: 0, y: (font.capHeight - icon.size.height) / 2,
          width: icon.size.width, height: icon.size.height)
        line.append(NSAttributedString(attachment: attachment))
      }
      line.append(text(" \(value)"))
    }
    // Figure spaces (U+2007 — a digit's width in this monospaced-digit font) left-pad the percent
    // to a three-digit field, so the memory segment after it does not shuffle sideways as the
    // number crosses 10% or 100%.
    let cpuNumber = Int(snapshot.cpuPercent.rounded())
    let cpu =
      String(repeating: "\u{2007}", count: max(0, 3 - String(cpuNumber).count)) + "\(cpuNumber)%"
    let memory = Self.memoryFormatter.string(fromByteCount: Int64(snapshot.memoryBytes))
    segment(symbol: "cpu", value: cpu)
    segment(symbol: "memorychip", value: memory)
    systemUsageLabel.attributedStringValue = line
    // The label carries this window's total, so the tooltip is the split behind it: our own pid
    // (Hukan), the engines, what the engines spawned, and the terminals — the last only while
    // there is one, since a line saying none is noise on a desk with no terminal. Each share but
    // Hukan's says how many processes it is. No total line — it is already on screen above.
    func percent(_ value: Double) -> String { "\(Int(value.rounded()))%" }
    func bytes(_ value: UInt64) -> String {
      Self.memoryFormatter.string(fromByteCount: Int64(value))
    }
    func share(_ name: String, _ bucket: SystemUsageSampler.Bucket, counted: Bool = true) -> String
    {
      let title = counted ? "\(name) (\(bucket.processes))" : name
      return "\(title) — CPU \(percent(bucket.cpuPercent)), Mem \(bytes(bucket.memoryBytes))"
    }
    var lines = [
      share("Hukan", snapshot[.hukan], counted: false),
      share("Coding agents", snapshot[.engine]),
      share("Spawned by coding agents", snapshot[.spawned]),
    ]
    if snapshot[.terminal].processes > 0 { lines.append(share("Terminals", snapshot[.terminal])) }
    if snapshot[.machine].processes > 0 {
      lines.append(share("Virtual Machines", snapshot[.machine]))
    }
    systemUsageLabel.toolTip = lines.joined(separator: "\n")
  }

  private static let memoryFormatter: ByteCountFormatter = {
    let formatter = ByteCountFormatter()
    formatter.countStyle = .memory
    formatter.allowedUnits = [.useMB, .useGB]
    return formatter
  }()

  private lazy var worktreeLabel: NSTextField = {
    let field = NSTextField(labelWithString: "")
    field.font = .systemFont(ofSize: 13, weight: .semibold)
    field.lineBreakMode = .byTruncatingMiddle
    field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    return field
  }()

  private static let systemUsageWidth: CGFloat = 140
  private lazy var statusWidthLimit = statusView.widthAnchor.constraint(
    lessThanOrEqualToConstant: 0)

  /// AppKit can move a whole account to the overflow menu before it shortens
  /// a long repository/branch name. Give the status capsule the space left
  /// after the history buttons, toolbar margins and visible readings.
  private func fitStatusBesideUsage() {
    guard statusToolbarItem != nil else { return }
    let accounts = [codexUsageItem, claudeUsageItem].filter { !$0.isHidden }
    guard !accounts.isEmpty else {
      if statusWidthLimit.isActive {
        statusWidthLimit.isActive = false
        statusView.invalidateIntrinsicContentSize()
      }
      return
    }
    let readings = accounts.reduce(Self.systemUsageWidth) {
      $0 + ($1.view?.intrinsicContentSize.width ?? 0)
    }
    let center = max(Self.columnsMinimumWidth, columnsController.splitView.bounds.width)
    let update: CGFloat = appUpdateToolbarItem?.isHidden == false ? 44 : 0
    let margins: CGFloat = 88
    let history = sessionHistoryControl.fittingSize.width
    let width = max(100, floor(center - readings - update - history - margins))
    guard !statusWidthLimit.isActive || statusWidthLimit.constant != width else { return }
    statusWidthLimit.constant = width
    statusWidthLimit.isActive = true
    statusView.invalidateIntrinsicContentSize()
  }

  /// Match the diff view's colors. Monochrome digits are far harder to read at a glance.
  private lazy var diffLabel: NSTextField = {
    let field = NSTextField(labelWithString: "")
    field.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
    return field
  }()

  private lazy var statusView: NSStackView = {
    // State (thinking / needs you / done) lives in the rail dot and the composer's stop
    // cluster ("Thinking" beside the stop glyph), so it is not duplicated up here — this bar
    // carries the worktree name and diffstat.
    let stack = NSStackView(views: [worktreeLabel, diffLabel])
    stack.orientation = .horizontal
    stack.alignment = .centerY
    stack.spacing = 8
    // A right inset too: without it the diffstat sits flush against the trailing edge and,
    // inside Tahoe's toolbar-item capsule, its last digits are clipped by the rounded end.
    // Uneven because the capsule does not honour them evenly: 8/8 put the text 10pt from the
    // capsule's left end and 14pt from its right, which reads as off-centre. 10/6 is 12 and 12.
    stack.edgeInsets = NSEdgeInsets(top: 0, left: 10, bottom: 0, right: 6)
    stack.setCustomSpacing(12, after: worktreeLabel)
    return stack
  }()

  private func setDiffStat(added: Int?, removed: Int?) {
    // Hidden rather than emptied: an empty label still takes its width and the spacing before
    // it, which left the capsule's name sitting well left of centre on a clean worktree.
    let stat = added.flatMap { added in removed.map { (added, $0) } }
    let hidden = stat.map { $0.0 + $0.1 == 0 } ?? true
    if diffLabel.isHidden != hidden {
      diffLabel.isHidden = hidden
      statusView.invalidateIntrinsicContentSize()
    }
    guard let (added, removed) = stat, !hidden else {
      diffLabel.stringValue = ""
      return
    }
    let text = NSMutableAttributedString()
    text.append(
      NSAttributedString(string: "+\(added)", attributes: [.foregroundColor: NSColor.systemGreen]))
    text.append(
      NSAttributedString(string: "  −\(removed)", attributes: [.foregroundColor: NSColor.systemRed])
    )
    text.addAttribute(
      .font, value: diffLabel.font as Any, range: NSRange(location: 0, length: text.length))
    diffLabel.attributedStringValue = text
  }

  // MARK: - Restoration

  static func restoreWindow(
    withIdentifier identifier: NSUserInterfaceItemIdentifier,
    state: NSCoder,
    completionHandler: @escaping (NSWindow?, Error?) -> Void
  ) {
    // Return a window carrying an empty Workspace here; the contents are filled in by
    // window(_:didDecodeRestorableState:).
    let controller = WorkspaceWindowController(workspace: Workspace())
    // The frame is AppKit's to put back from here on — see `applyDefaultFrame`.
    controller.isRestored = true
    completionHandler(controller.window, nil)
  }

  func window(_ window: NSWindow, willEncodeRestorableState state: NSCoder) {
    // The tabs in strip order, and the order itself — the desk's, since the strip is.
    workspace.encodeState(
      to: state, browserTabs: files.desk.restorableBrowserTabs,
      terminals: files.desk.restorableTerminals(workspace.terminals),
      fileTabs: files.desk.restorableFileTabs, commitTabs: files.desk.restorableCommitTabs,
      machineTabs: files.desk.restorableMachineTabs,
      tabOrder: files.desk.restorableTabOrder,
      selectedTabIndexes: files.desk.restorableSelectedTabIndexes)
  }

  /// ⌘Z is aimed by the focus, the way ⌘F is — and this is the whole of what aims it. A menu
  /// item with a nil target resolves `undo:` against the key window's responder chain, where
  /// nothing between a text view and the window answers, so the window is the target and the
  /// manager it vends here is the stack the key reaches. Its own is one stack for the whole
  /// window: a prompt typed after a file edit put the composer on top of it, and ⌘Z in the
  /// editor emptied the composer while the source sat unchanged — the same collision the other
  /// way round let ⌘Z in the composer revert a file nobody was looking at. So the focused view
  /// answers for itself when it owns a stack. Everything else shares the one below, which is
  /// what the window would have handed out anyway: the field editors behind the rail's filter,
  /// the panel's, the address bar and a name being typed on a row.
  func windowWillReturnUndoManager(_ window: NSWindow) -> UndoManager? {
    // An editor held while its session is deleted gets an empty stack: Undo and Redo go dim
    // rather than changing text that would then go with the desk unasked.
    if let editor = window.firstResponder as? EditorTextView, editor.isEditingHeld() {
      return heldUndoManager
    }
    return (window.firstResponder as? UndoStackOwner)?.ownUndoManager ?? fieldEditorUndoManager
  }
  private let heldUndoManager = UndoManager()

  /// Closing the window closes every tab in it, so it owes each unsaved edit the prompt a closing
  /// tab gets. A Cancel keeps the window — and the app's own quit asks every window this same
  /// question first (see the delegate).
  func windowShouldClose(_ sender: NSWindow) -> Bool {
    guard confirmClosingWindow(), confirmDeletingMachines() else { return false }
    deletesMachinesOnClose = true
    return true
  }

  /// Set once the person closing the window has agreed to its machines going with it. A window
  /// closed some other way — never by the person, so never asked — saves them instead.
  private var deletesMachinesOnClose = false

  /// Closing the window is closing every session's desk for good, the machines included: one saved
  /// and left behind is out of sight until its repository is opened again, which is how a copy of
  /// tens of gigabytes is forgotten. Not part of `confirmClosingWindow`, which a quit asks too —
  /// a quit saves the machines, and a relaunch resumes them.
  private func confirmDeletingMachines() -> Bool {
    // A scratch session another window takes over keeps its machines (`handOverScratch`).
    let leaving = workspace.sessions.filter { session in
      !(handsOverScratch
        && workspace.worktree(id: session.worktreeID)?.repository.isScratch == true)
    }
    let machines = leaving.reduce(0) { $0 + MachineStore.sessions(of: $1.id).count }
    guard machines > 0 else { return true }
    let alert = NSAlert()
    alert.messageText =
      machines == 1
      ? "Delete the virtual machine in this window?"
      : "Delete the \(machines) virtual machines in this window?"
    alert.informativeText =
      (machines == 1 ? "It is" : "They are")
      + " stopped and deleted from this Mac, with everything done inside. The templates are not"
      + " touched."
    alert.addButton(withTitle: "Delete").hasDestructiveAction = true
    alert.addButton(withTitle: "Cancel").keyEquivalent = "\u{1b}"
    return alert.runModal() == .alertFirstButtonReturn
  }

  /// The unsaved-edit prompt for everything this window holds. Its own method so the app's quit
  /// can ask each window the same question before any of them starts closing.
  func confirmClosingWindow() -> Bool {
    files.desk.confirmClosingWindow()
  }

  func window(_ window: NSWindow, didDecodeRestorableState state: NSCoder) {
    workspace.decodeState(from: state)
    // A state saved while one repository could be open in two windows: the window restored first
    // keeps it.
    for repository in workspace.repositories
    where Self.all.contains(where: { other in
      other !== self && other.workspace.repositories.contains { $0.id == repository.id }
    }) {
      workspace.dropRepository(repository)
    }
    materializeRestoredTerminals()
    files.desk.restoreBrowserTabs(workspace.takeRestoredBrowserTabs())
    files.desk.restoreFileTabs(workspace.takeRestoredFileTabs())
    files.desk.restoreCommitTabs(workspace.takeRestoredCommitTabs())
    files.desk.restoreMachineTabs(workspace.takeRestoredMachineTabs())
    // Only once every kind is back, since the order names them by position.
    files.desk.restoreTabOrder(workspace.takeRestoredTabOrder())
    // And the tab each strip was showing only once it is in its order, since that is what a
    // place is a place in.
    files.desk.restoreSelectedTabs(workspace.takeRestoredTabSelection())
    reload()
    // The column widths only exist now. Arranging from init instead would run before this
    // and lay out the defaults — and then record them, destroying what was saved.
    DispatchQueue.main.async { [weak self] in
      self?.arrangeColumnsIfNeeded()
      // Reattach the restored session's engine explicitly. It used to ride on the rail's
      // selection restore firing onSelectSession, but that path is deliberately suppressed
      // as programmatic (and fires a runloop late besides), so whether it reached `--resume`
      // was a race — the "process didn't start after restore, sometimes" symptom. Restore is
      // a selection; resume it like one.
      self?.resumeSelectedSessionIfNeeded()
    }
  }

  func windowWillClose(_ notification: Notification) {
    // While this window is still one of `all`, which the transfer finds its source among.
    handOverScratch()
    WorkspaceWindowController.all.removeAll { $0 === self }
    // While the tabs that run the machines are still on their desks: the teardown below lets go
    // of the sessions, and a desk with no session forgets its tabs.
    if deletesMachinesOnClose {
      for session in workspace.sessions { files.desk.deleteMachines(ofSession: session.id) }
    } else {
      files.desk.suspendMachines()
    }
    // The window is the only way to anything running in it, so closing it has to take the
    // processes with it: the engines and the terminals' shells are hukan's own children, and the
    // app outlives its last window (`applicationShouldTerminateAfterLastWindowClosed`), so
    // without this they are left alive and unreachable until it quits. Releasing the workspace
    // does not do it — an engine's waiter and a shell's pty are held by the process, not by the
    // view, and SwiftTerm's own deinit says outright that it closes its I/O and sends no signal.
    // It is the teardown closing a repository does, run over the lot; nothing on disk is touched,
    // so every one of these sessions resumes where it stopped.
    workspace.dropWorktrees(workspace.worktrees)
    // The side chats are engines too, and on no list the teardown above walks: they are the desk's.
    files.desk.retireSideChats()
    // Nothing left to march off — start the next window centred, not partway down a staircase.
    if WorkspaceWindowController.all.isEmpty { WorkspaceWindowController.cascadePoint = nil }
  }

  /// Coming back to the window is the moment to notice git moves made elsewhere — a branch
  /// switched or a commit made in a terminal while the app sat in the background. Only redraw
  /// if something actually changed, so an ordinary focus-in costs one cheap query and no reload.
  func windowDidBecomeKey(_ notification: Notification) {
    reconnectAfterLogin()
    workspace.syncCodexDiscovery(refresh: true)
    // Returning to the window picks up usage spent on other machines.
    refreshUsage()
    workspace.refreshGitState { [weak self] changed in
      if changed { self?.reload() }
    }
  }

  /// A worktree's files moved while the app watched it — from an agent editing in it, a
  /// terminal command, an external editor. Every worktree is watched so a parallel agent's
  /// work keeps that worktree's rail badge live even off-screen (the whole point of the
  /// bird's-eye view). The rail always refreshes, and so does every open tab on that worktree,
  /// wherever it stands — a write lands in a checkout, and the tab holding it may be on a desk
  /// nobody is looking at. Only the top-bar diffstat is the showing worktree's, that being the
  /// one thing in the bar measuring it.
  private func worktreeFilesChanged(_ worktreeID: UUID, changed: Set<String>?) {
    rail.reload()
    files.filesChangedOnDisk(worktreeID: worktreeID, changed: changed)
    guard worktreeID == workspace.selectedWorktreeID,
      let worktree = workspace.worktree(id: worktreeID)
    else { return }
    let stat = worktree.diffstat
    setDiffStat(added: stat.added, removed: stat.removed)
  }

  /// Coming back after a `/login` terminal is the cue to restart that session, so a fresh
  /// `claude` initializes with the new credentials. One-shot: only fires when a login was
  /// actually launched, and only restarts a session that is idle (not one already re-running).
  private func reconnectAfterLogin() {
    guard let id = reconnectAfterLoginSessionID else { return }
    reconnectAfterLoginSessionID = nil
    guard let session = workspace.sessions.first(where: { $0.id == id }),
      let worktree = workspace.worktree(id: session.worktreeID)
    else { return }
    // A swap, not a stop: the dot records nothing, and the box waiting on the person stays.
    session.swapEngine()
    // stop() is graceful now (stdin EOF, escalating up to ~3s), so the engine goes down on
    // its own clock. Start the replacement only once it is actually gone: `start` no-ops
    // while `runner` is still set, and two engines on one session id would write one
    // transcript. Poll rather than guess a delay; give up past the escalation window.
    var attempts = 40
    func startWhenGone() {
      guard self.workspace.sessions.contains(where: { $0.id == id }) else { return }
      if session.isRunning, attempts > 0 {
        attempts -= 1
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { startWhenGone() }
        return
      }
      self.attach(session)
      session.start(at: worktree.url)
      self.reload()
    }
    startWhenGone()
  }

  // MARK: - Refresh

  func reload() {
    // Every change of selection ends here, whichever of the dozen routes made it, so this is the
    // one place the history has to listen.
    recordSelection()
    sessionBackButton.isEnabled = selectionTarget(-1) != nil
    sessionForwardButton.isEnabled = selectionTarget(1) != nil
    rail.reload()
    // This window's scratch sessions are on the others' rails too, as is which one it is showing —
    // and a rail still showing a heading has to hear that the last of them left.
    if workspace.repositories.contains(where: \.isScratch)
      || Self.all.contains(where: { $0 !== self && $0.rail.showsScratch })
    {
      redrawScratchElsewhere()
    }
    // Opening a session under an active filter should land on the first match — hand the running
    // column the terms before it attaches so its own highlight pass has them.
    running.highlightTerms = rail.searchTerms
    running.reload()
    files.reload()
    // Both a change of session and the end of a turn arrive here.
    refreshUsage()

    if let worktreeID = workspace.selectedWorktreeID,
      let worktree = workspace.worktree(id: worktreeID)
    {
      // A scratch directory's name is a date and a suffix; the place is just Scratch.
      let place =
        worktree.repository.isScratch
        ? worktree.repositoryName : "\(worktree.repositoryName)/\(worktree.displayName)"
      window?.title = place
      worktreeLabel.stringValue = place
      worktreeLabel.toolTip = place
      let stat = worktree.diffstat
      setDiffStat(added: stat.added, removed: stat.removed)
      setStatusToolbarItemVisible(true)
    } else {
      window?.title = "Hukan"
      setDiffStat(added: nil, removed: nil)
      setStatusToolbarItemVisible(false)
    }

    // The transcript's counterpart to the desk's last tab closing (`WorktreeDesk.closeTabs`):
    // the session deleted, or its worktree gone with the repository, leaves the column with
    // nothing it was given the window for.
    if isSessionMaximized, workspace.selectedSession == nil { setMaximized(nil) }

    invalidateRestorableState()
  }

  /// The status cluster's toolbar capsule suits a live worktree name and diffstat, but it is the
  /// wrong dress for a bare app name — with nothing open the capsule frames nothing. So the
  /// empty state hides the item and the bar carries only the sidebar toggle: the rail's own
  /// "No repositories yet" placeholder already says what this window is. (Showing the window
  /// title instead was tried and looked worse — a leading title shoves the sidebar toggle off
  /// the traffic lights into the middle of the bar.) Hidden via `isHidden`, not removed:
  /// removal indexes into `toolbar.items`, which is empty until the toolbar lazily builds —
  /// an early reload() missed and left an empty capsule behind.
  ///
  /// A hidden item keeps the width it was last measured at, and showing it again does not
  /// measure it: a window born with the item up and its label still empty (the label is only
  /// filled once a worktree is selected) hid it at the empty capsule's width, and the name that
  /// arrived later sat clipped inside a bare circle. So showing it asks for the size again.
  private func setStatusToolbarItemVisible(_ visible: Bool) {
    isStatusToolbarItemVisible = visible
    statusToolbarItem?.isHidden = !visible
    if visible { statusView.invalidateIntrinsicContentSize() }
  }

  // MARK: - Selection history

  private var selectionHistory = SelectionHistory()

  private lazy var sessionBackButton = sessionHistoryButton(
    "chevron.backward", "Back", "Back to the previous session", #selector(goBackInSessions(_:)))
  private lazy var sessionForwardButton = sessionHistoryButton(
    "chevron.forward", "Forward", "Forward to the next session",
    #selector(goForwardInSessions(_:)))

  private lazy var sessionHistoryControl: NSView = {
    let stack = NSStackView(views: [sessionBackButton, sessionForwardButton])
    stack.spacing = 0
    return stack
  }()

  /// A bare glyph with a hit area of its own, the size the panel's row draws its glyphs at.
  private func sessionHistoryButton(
    _ symbol: String, _ description: String, _ toolTip: String, _ action: Selector
  ) -> NSButton {
    let button = NSButton(
      image: Self.barGlyph(symbol, description: description, accented: false) ?? NSImage(),
      target: self, action: action)
    button.isBordered = false
    button.toolTip = toolTip
    button.isEnabled = false
    button.widthAnchor.constraint(equalToConstant: 24).isActive = true
    return button
  }

  /// What the rail is showing, as a place: the session when one was named and is in the
  /// selected worktree, the heading otherwise.
  private var currentPlace: SelectionHistory.Place? {
    if let session = workspace.selectedSession, session.id == workspace.selectedSessionID {
      return .session(session.id)
    }
    return workspace.selectedWorktreeID.map { .worktree($0) }
  }

  private func recordSelection() {
    guard let place = currentPlace else { return }
    selectionHistory.visit(place)
  }

  private func selectionTarget(_ direction: Int) -> Int? {
    selectionHistory.target(direction) { [workspace] place in
      switch place {
      case .session(let id): workspace.sessions.contains { $0.id == id }
      case .worktree(let id): workspace.worktree(id: id) != nil
      }
    }
  }

  /// Session ▸ Back / Forward, and the two chevrons over the conversation. Being sent to a
  /// session ends the maximized mode, as a tapped notification does: where you were going back
  /// to is on the rail and in the transcript.
  @objc func goBackInSessions(_ sender: Any?) { stepSelection(-1) }
  @objc func goForwardInSessions(_ sender: Any?) { stepSelection(1) }

  private func stepSelection(_ direction: Int) {
    guard let target = selectionTarget(direction) else { return }
    selectionHistory.move(to: target)
    setMaximized(nil)
    switch selectionHistory.places[target] {
    case .session(let id):
      guard let session = workspace.sessions.first(where: { $0.id == id }) else { return }
      workspace.selectedWorktreeID = session.worktreeID
      workspace.selectedSessionID = id
    case .worktree(let id):
      workspace.selectedWorktreeID = id
      workspace.selectedSessionID = nil
    }
    resumeSelectedSessionIfNeeded()
    reload()
  }

  // MARK: - Actions

  @objc func newSession(_ sender: Any?) { newSession(sender, engine: .claude) }

  @objc func newCodexSession(_ sender: Any?) { newSession(sender, engine: .codex) }

  private func newSession(_ sender: Any?, engine: SessionEngine) {
    guard engine.unavailableReason == nil else { return }
    guard let worktreeID = workspace.selectedWorktreeID,
      let worktree = workspace.worktree(id: worktreeID)
    else {
      openRepository(sender)
      return
    }
    // Standing in scratch, a new session is a new scratch session: one directory each.
    if worktree.repository.isScratch { return newScratchSession(engine: engine) }
    makeSession(in: worktree, engine: engine)
  }

  /// The heading's `+`: a new session in that repository. Prefer the selected worktree when it
  /// belongs to the repository (land where the work already is), otherwise its first worktree —
  /// the main checkout, which is added before any feature worktree.
  private func newSession(inRepository repositoryID: String, engine: SessionEngine) {
    // The Scratch heading's `+`, or New Session on one of its rows: a scratch session is in a
    // directory of its own, never in another's.
    if repositoryID == Scratch.railID
      || workspace.repositories.contains(where: { $0.id == repositoryID && $0.isScratch })
    {
      return newScratchSession(engine: engine)
    }
    // The repository heading *is* main, so its `+` means main — never "wherever you happen to be
    // standing". It used to prefer the selected worktree, which was right when the heading
    // carried the only `+` in the group; now every linked worktree has one of its own, and
    // preferring the selection made the two buttons do the same thing whenever a linked
    // worktree's session was selected.
    let worktrees = workspace.worktrees.filter { $0.repositoryID == repositoryID }
    if let target = worktrees.first(where: \.isMain) ?? worktrees.first {
      makeSession(in: target, engine: engine)
    }
  }

  /// `selecting` is off for a session made from outside the window (`ExternalMCP`): the person may
  /// be typing into another session right now, and taking the selection — and with it the
  /// composer's focus — would send what they type next somewhere they did not aim it.
  @discardableResult
  func makeSession(in worktree: Worktree, selecting: Bool = true, engine: SessionEngine = .claude)
    -> AgentSession?
  {
    guard engine.unavailableReason == nil else { return nil }
    let session = AgentSession(worktreeID: worktree.id, engine: engine)
    // Creating a session is an explicit act, not merely looking at one, so seed its sort key to
    // now — otherwise it sorts as never-instructed (`.distantPast`) and the freshest row sinks
    // to the bottom until its first send.
    session.lastInstructedAt = Date()
    attach(session)
    workspace.sessions.append(session)
    if selecting {
      workspace.selectedWorktreeID = worktree.id
      workspace.selectedSessionID = session.id
    }
    // Unlike a merely-restored session, a New Session spawns `claude` now rather than on the first
    // send: this is the one path that eager-starts, so the model picker fills from the engine's own
    // roster before you type — a fresh session has none remembered to seed, it learns its own.
    // `holdIdle` keeps the row idle (no turn exists) instead of the optimistic "thinking" a send-
    // driven start shows. The cost is that an abandoned New Session now holds one message-less
    // process (it exits with the window; a pre-send effort change respawns it clean).
    session.start(at: worktree.url, holdIdle: true)
    reload()
    // So you can start typing the moment you press it.
    if selecting { window?.makeFirstResponder(running.inputField) }
    return session
  }

  /// Branch a conversation: a new session in the same worktree holding everything the source
  /// said up to `anchor`, with the message that followed — and everything after it — left behind.
  ///
  /// A sibling of the source, not a child of it: the model says a Session belongs to a Worktree,
  /// and a branch is another process working in the same worktree, so it takes an ordinary rail
  /// row rather than nesting under the conversation it came from. The source is untouched — it
  /// keeps running, keeps its transcript, and can be returned to by selecting it — which is the
  /// whole point over rewinding in place: the road not taken stays on the rail.
  ///
  /// The composer's choices come along because the engine does not remember them for a session it
  /// has never seen (the charter's one session-side exception); the conversation comes from the
  /// engine itself at launch (`ForkPoint`), and `keeping` is only how much of the source's
  /// already-rendered transcript to show in the meantime.
  @discardableResult
  func forkSession(_ source: AgentSession, at anchor: String, keeping prefixLength: Int)
    -> AgentSession?
  {
    guard let worktree = workspace.worktree(id: source.worktreeID),
      source.engine.unavailableReason == nil,
      source.engine == .claude || source.codexThread != nil
    else { return nil }
    let inherited = source.transcript.attributedSubstring(
      from: NSRange(location: 0, length: min(max(prefixLength, 0), source.transcript.length)))
    let session = AgentSession(worktreeID: worktree.id, engine: source.engine)
    session.lastInstructedAt = Date()
    session.model = source.model
    session.permissionMode = source.permissionMode
    session.effort = source.effort
    if let thread = source.codexThread {
      session.codexSandbox = source.codexSandbox
      session.codexFork = CodexSession.Fork(threadID: thread.id, through: anchor)
    } else {
      session.forkOrigin = ClaudeSession.ForkPoint(source: source.id, anchor: anchor)
    }
    attach(session)
    workspace.sessions.append(session)
    workspace.selectedWorktreeID = worktree.id
    workspace.selectedSessionID = session.id
    session.seedForkedConversation(inherited, anchor: anchor)
    session.inheritPendingPrefix(from: source)
    if source.engine == .claude {
      session.inheritPlan(
        fromConversation: source.id, in: source.lastKnownWorktree ?? worktree.url, through: anchor)
    }
    // Eager, like the `+` button and for the same reason plus one: the branch's transcript does
    // not exist until the engine writes it, so nothing is on disk to resume until this runs.
    session.start(at: worktree.url, holdIdle: true)
    reload()
    window?.makeFirstResponder(running.inputField)
    return session
  }

  /// Cut a conversation back to before one of its messages, in place.
  ///
  /// The sibling of `forkSession`, for when the attempt being undone is worth nothing: a branch
  /// would leave it on the rail as a row to ignore, and the transcript is the thing being kept
  /// readable. It asks first, because from inside hukan there is no way back — though on disk
  /// there is: the abandoned messages stay in the jsonl, unreachable rather than deleted, so a
  /// rollback destroys nothing that a transcript reader could not still find.
  func rollBackSession(_ session: AgentSession, to anchor: String, keeping prefixLength: Int) {
    let dropped = session.transcript.length - min(max(prefixLength, 0), session.transcript.length)
    guard dropped > 0 else { return }
    // The menu greys this out for a held session; a scripted caller reaches the verb's own
    // refusal. Both funnel here, so say it plainly rather than failing silently.
    guard session.canRollBack else {
      let held = NSAlert()
      held.messageText = "Cannot roll this conversation back"
      if session.engine == .codex {
        held.informativeText =
          session.engine.unavailableReason
          ?? "Wait for Codex to finish, empty the send queue and close any other writer first."
      } else {
        held.informativeText =
          "Another live process has this session open (pid \(session.heldByPID.map(Int.init) ?? 0)), "
          + "so hukan cannot reload its engine at an earlier point. Close it there and try again, "
          + "or fork instead — a fork only reads this conversation."
      }
      held.addButton(withTitle: "OK")
      held.runModal()
      return
    }
    let alert = NSAlert()
    alert.messageText = "Roll back this conversation?"
    if session.engine == .codex {
      alert.informativeText =
        "Codex will continue in this row from before this message. "
        + "Resume Previous Conversation brings back the original thread. Files stay as they are."
    } else {
      alert.informativeText =
        "This message and everything after it leave the conversation, and the agent forgets them. "
        + "They stay in the transcript file on disk. Fork instead to keep them as their own session."
    }
    alert.addButton(withTitle: "Roll Back")
    alert.addButton(withTitle: "Cancel")
    let thread = session.codexThread?.id
    guard alert.runModal() == .alertFirstButtonReturn, thread == session.codexThread?.id else {
      return
    }
    session.rollBack(to: anchor, keeping: prefixLength)
    reload()
    window?.makeFirstResponder(running.inputField)
  }

  /// Wire a merely-restored session to the window the first time it is selected — but do NOT
  /// spawn `claude`. Attaching everything at launch would wire N sessions nobody is looking at;
  /// starting one just for being selected would spawn a process nobody is talking to. Viewing
  /// needs only the transcript (loaded from disk); the process comes up on the first send.
  func resumeSelectedSessionIfNeeded() {
    guard let session = workspace.selectedSession else { return }
    reattachIfNeeded(session)
  }

  /// What the window last saved of each session's dot (`Workspace.encodeState`), so a state change
  /// asks for a save only when what a relaunch would show has moved — a turn opening or ending, an
  /// engine going down — and not on every token.
  private var savedDots: [UUID: DotFacts] = [:]

  private func saveDotIfChanged(_ session: AgentSession) {
    let facts = session.dotFacts
    guard savedDots[session.id] != facts else { return }
    savedDots[session.id] = facts
    window?.invalidateRestorableState()
  }

  /// Wire a specific detached session to the window (callbacks only, no process). Scripting can
  /// `send` to a session that is not the selected one, so this has to be addressable rather than
  /// tied to the selection — and the send it precedes is what actually starts the process.
  func reattachIfNeeded(_ session: AgentSession) {
    guard session.isDetached, !session.isRunning else { return }
    attach(session)
  }

  /// Subscribe to a session's notifications in one place.
  private func attach(_ session: AgentSession) {
    session.onStateChange = { [weak self] in
      guard let self else { return }
      self.reload()
      // A session can move worktrees mid-run, so resolve the name at fire time, not here.
      let name = self.workspace.worktree(id: session.worktreeID)?.displayName
      SessionNotifier.shared.observe(session, worktreeName: name)
      // Hold the machine awake while any agent is mid-turn (dropped when none are).
      SleepGuard.shared.refresh()
      self.sideSessionStateChanged(session)
      self.saveDotIfChanged(session)
      // A band that shows progress reads whether a turn is running.
      session.refreshModBandIfWorkingChanged()
    }
    // Held changes must reach the rail even for a session created before any discovery pass wires
    // it (`discoverSessions` wires the rest). Reload is enough — the row's grey rides on `heldByPID`.
    // One list for the window. The commands are the engine's, and every session in a window is
    // talking to the same install of it, so the first engine up answers for the rest — which is
    // what makes a `/` typed into a session that has never started complete anything at all.
    // Not saved with the window: a list read at launch would be a stale answer for as long as the
    // window lived, and a completion offering a skill that has since been removed is worse than
    // no completion. It costs one session's initialize to be right again.
    session.onCommands = { [weak self] commands in
      guard let self else { return }
      self.commandRoster = commands
      for other in self.workspace.sessions { other.seedCommands(commands) }
    }
    session.seedCommands(commandRoster)
    // Remote Control's availability travels the same way and for the same reason: whether the
    // bridge is offered is a fact about the install, so the first engine up answers for every
    // session in the window — which is what puts the control on the header of a conversation
    // that has not started, where otherwise the feature could not be found at all. Not saved
    // either; a managed setting can withdraw it, and one initialize is enough to be right again.
    session.onRemoteControl = { [weak self] availability in
      guard let self else { return }
      self.remoteControlRoster = availability
      for other in self.workspace.sessions { other.seedRemoteControl(availability) }
    }
    session.seedRemoteControl(remoteControlRoster)
    session.onAccountEmail = { [weak self] email in
      guard let self else { return }
      self.accountEmail = email
      for other in self.workspace.sessions where other.accountEmail == nil {
        other.accountEmail = email
      }
    }
    if session.accountEmail == nil { session.accountEmail = accountEmail }
    session.onHeldChange = { [weak self] in self?.reload() }
    session.onEnterWorktree = { [weak self] url in self?.moveSession(session, to: url) }
    session.onExitWorktree = { [weak self] url in self?.returnSession(session, to: url) }
    session.onRecencyChange = { [weak self] in self?.scheduleRailReload() }
    session.onTagsChange = { [weak self, weak session] in
      guard let self, let session else { return }
      self.tagsChanged(session)
    }
    session.onLoginRequested = { [weak self] verb in self?.runLogin(verb, for: session) }
    session.onSideChatRequested = { [weak self, weak session] question, attachments in
      guard let self, let session else { return }
      self.openSideChat(of: session, asking: question, attachments: attachments)
    }
    // The tools hukan hosts for the engine act on the desk, which holds every worktree's tabs;
    // the session says which worktree.
    session.onBrowserTool = { [weak self, weak session] call, done in
      guard let self, let session else {
        done(.error("the session is gone"))
        return
      }
      if call.server == WindowMCP.serverName {
        done(self.performWindowTool(call, from: session))
      } else if call.server == PullRequestMCP.serverName {
        done(self.performPullRequestTool(call, from: session))
      } else if call.server == SessionManagementMCP.serverName {
        self.performSessionTool(call, from: session, done: done)
      } else if call.name == HukanMCP.startSessionTool {
        self.startSideSession(call, from: session, done: done)
      } else if call.name == HukanMCP.handOffTool {
        self.handOff(call, from: session, done: done)
      } else if call.name == HukanMCP.detachSessionTool {
        done(self.detachSession(call, from: session))
      } else if call.name.hasPrefix("vm_") || call.name.hasPrefix("guest_") {
        self.files.desk.performMachineTool(call, for: session, completion: done)
      } else {
        self.files.desk.performBrowserTool(call, for: session, completion: done)
      }
    }
    // A mod's panes are tabs on the session's desk, opened and closed as its engine lists them.
    session.onModPanesChange = { [weak self, weak session] in
      guard let self, let session else { return }
      self.files.desk.syncModPanes(for: session)
    }
    session.onModInvalidate = { [weak self, weak session] in
      guard let self, let session else { return }
      self.files.desk.invalidateModPanes(in: session.id)
    }
    // A plugin's own scroll and focus moves land on the pane they name.
    // The band's land on the column, when it is this session's band on screen.
    session.onModScroll = { [weak self, weak session] move in
      guard let self, let session else { return }
      if move.site == .band {
        if self.workspace.selectedSession === session { self.running.takeModBand(move) }
      } else {
        self.files.desk.modPane(move.site.instance, in: session.id)?.take(move)
      }
    }
    session.onModFocus = { [weak self, weak session] move in
      guard let self, let session else { return }
      if move.site == .band {
        if self.workspace.selectedSession === session { self.running.takeModBand(move) }
      } else {
        self.files.desk.modPane(move.site.instance, in: session.id)?.take(move)
      }
    }
    // The band and the status lines sit over the composer, so only the session on screen redraws.
    session.onModBandChange = { [weak self, weak session] in
      guard let self, let session, self.workspace.selectedSession === session else { return }
      self.running.reload()
    }
    session.onNeedsStart = { [weak self] in self?.startSession(session) }
    // Which of a next-step box's app actions hold: read in the checkout the session stands in.
    session.nextStepAvailability = { [weak self, weak session] answer in
      guard let self, let session,
        let url = self.workspace.worktree(id: session.worktreeID)?.url
      else { return answer(AgentSession.defaultAvailability) }
      DispatchQueue.global(qos: .userInitiated).async {
        let facts = Git.nextStepFacts(at: url)
        var available = AgentSession.defaultAvailability
        if facts.changes { available.insert("commit") }
        if facts.unpublished { available.insert("create_pr") }
        DispatchQueue.main.async { answer(available) }
      }
    }
    // What the mods last drew is kept in the window's state, so a newer picture marks it dirty.
    session.onModMemoryChange = { [weak self] in self?.window?.invalidateRestorableState() }
    session.onInstructed = { [weak self] in self?.unarchiveOnInstruction(session) }
    session.onTurnEnded = { [weak self, weak session] report, failed in
      guard let self, let session else { return }
      self.turnEnded(session, report: report, failed: failed)
    }
    session.onSubagentsSettled = { [weak self, weak session] in
      guard let self, let session else { return }
      self.wakeIfSettled(session)
      self.wakeAncestors(of: session)
    }
    session.onReportsCarried = { [weak self] notes in self?.placementsTold(by: notes) }
    session.onEngineFailed = { [weak self, weak session] message in
      guard let self, let session else { return }
      self.engineFailed(session, message: message)
    }
    if session.engine == .codex {
      session.onCodexUsageChange = { [weak self, weak session] in
        guard let self, let session, self.workspace.session(id: session.id) === session else {
          return
        }
        self.applyCodexUsage(session.codexUsage)
      }
      session.onCodexMissing = { [weak self, weak session] in
        guard let self, let session, !self.files.desk.hasUnsavedEdit(inDesk: session.id),
          self.workspace.selectedSession !== session || !self.running.hasAttachments
        else { return }
        self.workspace.discardUnstartedCodex(session)
      }
    }
    session.onConversationChange = { [weak self, weak session] previous in
      guard let self, let session else { return }
      self.conversationChanged(session, from: previous)
    }
  }

  /// A session holds another conversation now, and so another id — a reset replaced its own, or
  /// it went back to a previous one. The row is the same session to the person, so everything
  /// keyed by the id follows it: the workspace's records and the notes, the desk and its
  /// machines, the rail's selection, and the window's saved state, which is written again.
  private func conversationChanged(_ session: AgentSession, from previous: UUID) {
    workspace.conversationChanged(session, from: previous)
    files.desk.rekeyDesk(from: previous, to: session.id)
    rail.sessionRekeyed(from: previous, to: session.id)
    running.sessionRekeyed(from: previous)
    if reconnectAfterLoginSessionID == previous { reconnectAfterLoginSessionID = session.id }
    // Back and Forward reach the row by its id too; left on the old one, they step over it.
    selectionHistory.rekey(previous, to: session.id)
    window?.invalidateRestorableState()
    reload()
  }

  /// Resume Previous Conversation, from the rail. The session is wired first — a row restored at
  /// launch and not opened since has nobody listening for its id to change, and the swap would
  /// leave its note, desk and archive under the id it left — and the swap is refused when the
  /// conversation gone back to is held by something else (`Workspace.previousConversationIsFree`).
  func resumePreviousConversation(of session: AgentSession) {
    guard session.canResumePreviousConversation,
      workspace.previousConversationIsFree(for: session)
    else { return }
    reattachIfNeeded(session)
    session.resumePreviousConversation()
  }

  /// `start_session`, called by `caller`'s agent: a side session, nested under the caller on the
  /// rail and reporting to it (see `SessionOrigin`). Shaped as the desktop app's tool of the same
  /// name. "offer" and "own_initiative" are held on a card on the caller in every permission mode
  /// — the first asking whether to do the task here or in a session of its own, the second
  /// whether to do it at all — and a start on a turn the person did not open is refused
  /// (`TurnInput.mayStartSessions`). Answers once the session is started, or once the person has
  /// answered.
  private func startSideSession(
    _ call: HukanMCP.Call, from caller: AgentSession,
    done: @escaping (HukanMCP.Outcome) -> Void
  ) {
    let initiations = ["user_asked", "offer", "own_initiative"]
    guard let initiation = call.string("initiation"), initiations.contains(initiation) else {
      return done(.error("`initiation` must be \"user_asked\", \"offer\" or \"own_initiative\""))
    }
    guard let title = call.string("title").map({ String($0.prefix(80)) }) else {
      return done(.error("a title is required"))
    }
    guard let prompt = call.string("prompt") else { return done(.error("a prompt is required")) }
    if let context = call.string("context"), context != "fork", context != "fresh" {
      return done(.error("`context` must be \"fresh\" or \"fork\""))
    }
    let fork = call.string("context") == "fork"
    let background = call.string("background")
    if !fork, background == nil {
      return done(
        .error(
          "`background` is required with \"fresh\": the goal, decisions and constraints so far, "
            + "for someone who has not seen this conversation"))
    }
    if fork, call.arguments["use_worktree"] != nil || call.string("cwd") != nil {
      return done(
        .error("use_worktree and cwd are \"fresh\" only; a \"fork\" goes where this session is"))
    }
    if initiation != "own_initiative", !caller.turnInput.mayStartSessions {
      return done(
        .error(
          "Not started: this turn was opened by another session's message or by your side "
            + "sessions' reports, not by the user. Propose it instead (initiation "
            + "\"own_initiative\"), and the user decides."))
    }
    let brief =
      fork
      ? prompt
      : "Background (from the session that started this one):\n\(background ?? "")\n\nTask:\n"
        + prompt
    let request = SideSessionRequest(
      title: title, brief: brief, fork: fork, name: call.string("name"),
      useWorktree: call.arguments["use_worktree"] as? Bool, cwd: call.string("cwd"),
      sourceBranch: call.string("source_branch"), branchName: call.string("branch_name"),
      model: fork ? nil : call.string("model"), effort: fork ? nil : call.string("effort"),
      permissionMode: call.string("permission_mode"),
      wakeParent: call.arguments["wake_when_done"] as? Bool ?? false)
    // What the call can be refused for is checked before the card goes up, so a yes is never
    // followed by a no.
    if case .failure(let error) = settings(for: request, from: caller) {
      return done(.error(error.message))
    }
    let start = { [weak self, weak caller] in
      guard let self, let caller else { return done(.error("the session is gone")) }
      done(self.startSideSession(request, from: caller))
    }
    // The same on either agent: what the person asked for starts, what the agent proposes waits
    // on their yes.
    let confirmStart = initiation == "own_initiative"
    if initiation == "offer" {
      caller.requestGrant(
        tabID: UUID(), title: title, url: prompt, level: .drive, proposal: true, offer: true
      ) { level in
        guard level != nil else {
          return done(
            .text(
              "The user chose to do \u{201C}\(title)\u{201D} here: carry on with it in this "
                + "session."))
        }
        start()
      }
    } else if confirmStart {
      caller.requestGrant(
        tabID: UUID(), title: title, url: prompt, level: .drive, proposal: true
      ) { level in
        guard level != nil else {
          return done(
            .text("The user did not start \u{201C}\(title)\u{201D}. Do not propose it again."))
        }
        start()
      }
    } else {
      start()
    }
  }

  /// `hand_off_to_session`: the task this session is in the middle of moves to a session of its
  /// own, carrying this conversation (a fork) and what is left of the plan. The desktop app's
  /// tool. The person asked for it or it is not done, as with any start.
  private func handOff(
    _ call: HukanMCP.Call, from caller: AgentSession, done: @escaping (HukanMCP.Outcome) -> Void
  ) {
    guard let title = call.string("title").map({ String($0.prefix(80)) }) else {
      return done(.error("a title is required"))
    }
    guard let plan = call.string("remaining_plan") else {
      return done(.error("remaining_plan is required: what is left, and what done looks like"))
    }
    guard caller.turnInput.mayStartSessions else {
      return done(
        .error(
          "Not handed off: this turn was not opened by the user. Ask them first, or propose a "
            + "session with start_session (initiation \"own_initiative\")."))
    }
    let request = SideSessionRequest(
      title: title,
      brief: "You are taking over this task from the session it started in, which stops working "
        + "on it now. What is left:\n\(plan)",
      fork: true)
    finishHandOff(request, from: caller, done: done)
  }

  private func finishHandOff(
    _ request: SideSessionRequest, from caller: AgentSession,
    done: @escaping (HukanMCP.Outcome) -> Void
  ) {
    switch startSideSession(request, from: caller) {
    case .text(let text):
      done(
        .text(
          text.components(separatedBy: " It runs on its own").first! + ". It carries this "
            + "conversation and the plan. Stop working on this task here: tell the user in one "
            + "line where it went, then end your turn."))
    case let other:
      done(other)
    }
  }

  /// Everything a call says about the session it would start, in one place for the two tools.
  private struct SideSessionRequest {
    var title: String
    var brief: String
    var fork: Bool
    var name: String? = nil
    var useWorktree: Bool? = nil
    var cwd: String? = nil
    var sourceBranch: String? = nil
    var branchName: String? = nil
    var model: String? = nil
    var effort: String? = nil
    var permissionMode: String? = nil
    var wakeParent = false
  }

  /// What a side session is given of the caller's composer choices: its mode or a lower one, and
  /// a model and effort no higher than its own — the desktop app's rule, so a session cannot buy
  /// more than the one that started it was given. A higher model or effort is ignored rather than
  /// refused, as the desktop app ignores it; a higher mode is refused, since a session that
  /// starts asking less is a decision the person makes on its own menu. The reason for anything
  /// ignored rides along, for the result to say.
  private func settings(for request: SideSessionRequest, from caller: AgentSession)
    -> Result<
      (mode: PermissionMode, model: String, effort: String, ignored: [String]), Git.WorktreeError
    >
  {
    let mode: PermissionMode
    if caller.engine == .codex {
      guard caller.codexTurnSandbox != .readOnly, caller.canStart else {
        return .failure(.init("This Codex session cannot start another session."))
      }
      guard !request.fork || caller.codexSideFork != nil else {
        return .failure(.init("No current Codex turn to fork from."))
      }
      if let raw = request.permissionMode, CodexSandbox(agentChoice: raw) == nil {
        return .failure(.init("Choose read-only or workspace-write."))
      }
      mode = .default
    } else if let raw = request.permissionMode {
      guard let asked = PermissionMode(rawValue: raw) else {
        return .failure(.init("no permission mode named \(raw)"))
      }
      guard Self.permissionRank(asked) <= Self.permissionRank(caller.permissionMode) else {
        return .failure(
          .init(
            "\(raw) is above this session's own mode (\(caller.permissionMode.rawValue)); a side "
              + "session starts in this session's mode or a lower one"))
      }
      mode = asked
    } else {
      mode = caller.permissionMode
    }
    var ignored: [String] = []
    var model = caller.model
    if caller.engine == .claude, let asked = request.model {
      let own = SideSessionReports.modelRank(caller.currentModel)
      if let rank = SideSessionReports.modelRank(asked), let own, rank <= own {
        model = asked
      } else {
        ignored.append("model \(asked)")
      }
    }
    var effort = caller.effort
    if let asked = request.effort {
      // A caller on the model's own default has no level to compare with, so it is not raised.
      if caller.engine == .codex,
        caller.supportedEfforts(for: caller.currentModel)?.contains(asked) != true
      {
        ignored.append("effort \(asked)")
      } else if let rank = SideSessionReports.effortRank(asked),
        SideSessionReports.effortRank(caller.effort).map({ rank <= $0 }) ?? false
      {
        effort = asked
      } else {
        ignored.append("effort \(asked)")
      }
    }
    return .success((mode, model, effort, ignored))
  }

  /// Start the side session a request describes, now. The family's cap is checked here rather
  /// than before a card, since what is at work may have changed while the person decided.
  private func startSideSession(_ request: SideSessionRequest, from caller: AgentSession)
    -> HukanMCP.Outcome
  {
    guard let home = workspace.worktree(id: caller.worktreeID) else {
      return .error("this session's worktree is not open in hukan")
    }
    let family: UUID
    if let origin = caller.origin, !origin.detached {
      family = origin.familyID
    } else {
      family = familyID(ofTop: caller)
    }
    let working = workspace.sessions.filter {
      ($0.answers(to: family) || ($0.origin?.familyID == family && $0.origin?.detached == false))
        && $0.isWorking
    }
    if working.count >= SideSessionReports.workingCap {
      return .error(
        "Not started: \(working.count) sessions of this family are at work already, the most "
          + "there may be. Propose it instead (initiation \"own_initiative\"), or wait for one "
          + "to finish.")
    }
    let chosen: (mode: PermissionMode, model: String, effort: String, ignored: [String])
    switch settings(for: request, from: caller) {
    case .success(let value): chosen = value
    case .failure(let error): return .error(error.message)
    }
    let name = request.name.map(SideSessionReports.slug).flatMap { $0.isEmpty ? nil : $0 }
    let place: Worktree
    switch sideSessionPlace(request, home: home, name: name) {
    case .success(let worktree): place = worktree
    case .failure(let error): return .error(error.message)
    }
    let session = AgentSession(worktreeID: place.id, engine: caller.engine)
    session.lastInstructedAt = Date()
    session.origin = SessionOrigin(
      parentID: caller.id, name: name, familyID: family, wakeParent: request.wakeParent)
    session.title = request.title
    session.model = chosen.model
    session.effort = chosen.effort
    session.permissionMode = chosen.mode
    if caller.engine == .codex {
      session.codexSandbox =
        request.permissionMode.flatMap(CodexSandbox.init(agentChoice:))?
        .narrower(caller.codexInheritedSandbox) ?? caller.codexInheritedSandbox
      session.codexInitialTitle = request.title
      if request.fork { session.codexFork = caller.codexSideFork }
    } else if request.fork, let anchor = caller.lastRecordUUID {
      session.forkOrigin = ClaudeSession.ForkPoint(source: caller.id, anchor: anchor)
    }
    if caller.engine == .claude {
      try? FileManager.default.createDirectory(
        at: SideSessionReports.notesFolder(family: family), withIntermediateDirectories: true)
    }
    attach(session)
    workspace.sessions.append(session)
    session.note("Started from session \u{201C}\(caller.title ?? "New session")\u{201D}.")
    session.start(at: place.url, holdIdle: true)
    guard session.isRunning else {
      reload()
      return .error(
        "The session was made but its engine did not start; it says why in its own transcript.")
    }
    // The title the call gave is the row's from the start; written to the engine too, so a
    // restored window reads it back rather than the brief's first line.
    if caller.engine == .claude { session.rename(to: request.title) { _ in } }
    session.send(request.brief, from: .peer)
    reload()
    window?.invalidateRestorableState()
    let moved = place.id == home.id ? "" : " in \(place.url.path)"
    let ignored =
      chosen.ignored.isEmpty
      ? ""
      : " Ignored, being above this session's own: \(chosen.ignored.joined(separator: ", "))."
    return .text(
      "Started session \u{201C}\(request.title)\u{201D} (session_id: \(session.id.uuidString))"
        + "\(moved).\(ignored) It runs on its own; you get a note here when its turn ends. Don't "
        + "repeat the introduction: at most one line on how you'll report back, then end your "
        + "turn — do not wait for it.")
  }

  /// Where a side session works: a worktree named by `cwd`, the caller's own checkout, or a new
  /// worktree made for it — `use_worktree`, the default when the caller is in a linked worktree,
  /// and always for a fork from one, which the desktop app cuts from the starter's branch tip so
  /// the two do not write one checkout. A new one goes where Claude Code's `EnterWorktree` puts
  /// its own — `.claude/worktrees/<name>` in the main checkout — so the two read alike on the
  /// rail and in `git worktree list`, on a branch of the same name: no prefix, which would be a
  /// house style nobody chose.
  private func sideSessionPlace(_ request: SideSessionRequest, home: Worktree, name: String?)
    -> Result<Worktree, Git.WorktreeError>
  {
    if let cwd = request.cwd {
      let path = URL(fileURLWithPath: (cwd as NSString).expandingTildeInPath).standardizedFileURL
      guard
        let named = workspace.worktrees.first(where: {
          $0.repositoryID == home.repositoryID
            && ($0.url.standardizedFileURL == path || $0.url.lastPathComponent == cwd)
        })
      else { return .failure(.init("\(home.repositoryName) has no worktree at \(cwd)")) }
      return .success(named)
    }
    let useWorktree = request.fork ? !home.isMain : request.useWorktree ?? !home.isMain
    guard useWorktree else { return .success(home) }
    guard
      let main = workspace.worktrees.first(where: {
        $0.repositoryID == home.repositoryID && $0.isMain
      })
    else { return .failure(.init("\(home.repositoryName) has no main checkout open")) }
    let wanted = request.branchName.map(SideSessionReports.slug).flatMap { $0.isEmpty ? nil : $0 }
    let base = wanted ?? name ?? SideSessionReports.slug(request.title)
    let stem = base.isEmpty ? "session" : base
    let existing = Set(Git.worktrees(at: main.url).map(\.lastPathComponent))
    var slug = stem
    var counter = 2
    while existing.contains(slug) || Git.branchExists(slug, at: main.url)
      || FileManager.default.fileExists(
        atPath: main.url.appendingPathComponent(".claude/worktrees/\(slug)").path)
    {
      slug = "\(stem)-\(counter)"
      counter += 1
    }
    // A fork carries the conversation as it stands, so its checkout is cut from where the
    // starter's is — its branch tip — and not from a branch the call named.
    let made = Git.addWorktree(
      from: home.url, path: main.url.appendingPathComponent(".claude/worktrees/\(slug)"),
      name: slug, branch: slug, base: request.fork ? nil : request.sourceBranch)
    return made.map { workspace.addWorktree($0) }
  }

  /// The modes from least to most the agent may do unasked, for "this mode or a lower one".
  static func permissionRank(_ mode: PermissionMode) -> Int {
    switch mode {
    case .plan: return 0
    case .default: return 1
    case .acceptEdits: return 2
    case .auto: return 3
    case .bypassPermissions: return 4
    }
  }

  /// `detach_session`: `caller` lets go of a side session it started, or of itself.
  func detachSession(_ call: HukanMCP.Call, from caller: AgentSession) -> HukanMCP.Outcome {
    guard let id = call.string("session_id") else { return .error("a session_id is required") }
    let target: AgentSession?
    if id == "self" {
      target = caller.origin == nil ? nil : caller
    } else {
      target = workspace.sessions.first {
        $0.id.uuidString.caseInsensitiveCompare(id) == .orderedSame
          && $0.origin?.parentID == caller.id
      }
    }
    guard let target, target.engine == caller.engine, target.origin?.detached == false else {
      return .error("\(id) is not a side session this session started, nor one still nested")
    }
    // Another process's session is read here, never acted on.
    if target.isHeldElsewhere {
      return .error("\(id) is open in another process, which hukan reads but does not act on.")
    }
    detach(target)
    return .text("Session \(target.id.uuidString) is at top level now.")
  }

  // MARK: - The desktop app's window-layout tools

  /// `ccd_window`'s tools (`WindowMCP`), answered for `caller` in this window. The desktop app's
  /// rules hold as it states them — only the caller and the sessions it started are arranged, and
  /// only while the caller is on screen — so a mod or an agent written against that app gets the
  /// same answers here. What differs is the window: one main pane, no split view and no pop-out,
  /// so every `open_session_in` is a sidebar click, and there is never a split to close.
  func performWindowTool(_ call: HukanMCP.Call, from caller: AgentSession)
    -> HukanMCP.Outcome
  {
    switch call.name {
    case WindowMCP.openSessionInTool:
      return openSession(call, from: caller)
    case WindowMCP.closeSplitTool:
      if call.arguments["session_id"] != nil,
        WindowMCP.target(call, caller: caller.id.uuidString) == nil
      {
        return .error(WindowMCP.badSessionID)
      }
      return .text("No change: \(WindowMCP.noSplitToClose)")
    case WindowMCP.setSidebarCollapsedTool:
      guard let collapsed = call.arguments["collapsed"] as? Bool else {
        return .error("collapsed must be true or false.")
      }
      if let refusal = layoutRefusal(for: caller) { return .error("Refused: \(refusal)") }
      // A maximized column is the person's mode, and the rail's toggle ends it — the right thing
      // for their own click, not for an agent's. The rail is the mode's while it lasts.
      if maximized != nil { return .error("Refused: \(WindowMCP.sidebarLocked)") }
      guard railItem.isCollapsed != collapsed else {
        return .text("No change: the sidebar is already \(collapsed ? "collapsed" : "expanded").")
      }
      toggleRail(nil)
      return .text(
        collapsed
          ? "Collapsed the sidebar. Expand it again with collapsed=false when the wide content is "
            + "done, unless the user has since changed it."
          : "Expanded the sidebar.")
    case WindowMCP.getWindowLayoutTool:
      return .text(windowLayout(for: caller))
    default:
      return .error("Unknown tool: \(call.name)")
    }
  }

  /// `open_session_in`: show the caller, or a session it started, where a click on its row would.
  private func openSession(_ call: HukanMCP.Call, from caller: AgentSession) -> HukanMCP.Outcome {
    let callerID = caller.id.uuidString
    guard let target = call.string("target"), ["split", "window", "focus"].contains(target) else {
      return .error("target must be \"split\", \"window\", or \"focus\".")
    }
    guard let named = WindowMCP.target(call, caller: callerID) else {
      return .error(WindowMCP.badSessionID)
    }
    let session: AgentSession
    switch named {
    case .caller:
      if target == "split" {
        return .error(
          "A session can't be split beside itself. Use \"window\" to also show this session in "
            + "its own window, or name another session.")
      }
      session = caller
    case .session(let id):
      guard
        let found = workspace.sessions.first(where: {
          $0.id.uuidString.caseInsensitiveCompare(id) == .orderedSame
        })
      else {
        return .error(
          "No session with id \(id). Use the session_id from start_session's result or "
            + "list_sessions (cloud-session requests have no id until the app starts them).")
      }
      guard isStarted(found, by: caller) else {
        return .error(
          "Refused: session \(id) was not started from this session, and this tool only arranges "
            + "this session and the sessions it started. Ask the user to open it from the sidebar.")
      }
      session = found
    }
    if let refusal = layoutRefusal(for: caller) { return .error("Refused: \(refusal)") }
    let subject = WindowMCP.subject(session.id.uuidString, caller: callerID)
    if workspace.selectedSession === session {
      return .text("No change: \(subject) is already showing in this window's main pane.")
    }
    // Every target is a change of the main pane here, so each is refused where the desktop app
    // refuses "focus": the composer about to change under the user's keystrokes is the same
    // hazard whichever word asked for it.
    if isUserTyping { return .error("Refused: \(WindowMCP.userTyping)") }
    workspace.selectedWorktreeID = session.worktreeID
    workspace.selectedSessionID = session.id
    resumeSelectedSessionIfNeeded()
    reload()
    let instead =
      target == "focus"
      ? ""
      : "; this app has no \(target == "split" ? "split view" : "pop-out windows"), so it is in "
        + "the main pane instead"
    return .text(
      "Showing \(subject) in this window's main pane now (it took this session's place on screen; "
        + "the user can come back via the sidebar)\(instead).")
  }

  /// The family a session at the top of one is the head of. Its id, unless a reset has given it
  /// another since it started a family: the family keeps the id it was started under, which names
  /// the notes folder its side sessions were told of (`SessionOrigin.familyID`).
  func familyID(ofTop caller: AgentSession) -> UUID {
    caller.previousConversationIDs.first { id in
      workspace.sessions.contains { $0.origin?.familyID == id && $0.origin?.detached == false }
    } ?? caller.id
  }

  /// `session` is one `caller` started and still holds — the desktop app's "own child".
  func isStarted(_ session: AgentSession, by caller: AgentSession) -> Bool {
    session.engine == caller.engine && session.origin?.parentID == caller.id
      && session.origin?.detached == false
  }

  /// Why the layout is to be left alone for `caller`, or nil when it is on screen to be seen.
  private func layoutRefusal(for caller: AgentSession) -> String? {
    guard workspace.selectedSession === caller else { return WindowMCP.callerNotVisible }
    guard let window, window.isVisible, !window.isMiniaturized, !NSApp.isHidden else {
      return WindowMCP.windowHidden
    }
    return nil
  }

  /// The keyboard is somewhere a changed pane would redirect it: an editable text view — the
  /// composer, a file, a field's editor — or a terminal.
  private var isUserTyping: Bool {
    guard let responder = window?.firstResponder else { return false }
    if let text = responder as? NSTextView { return text.isEditable }
    return responder is HukanTerminalView
  }

  /// `get_window_layout`, in the desktop app's shape: one main pane holding the session the rail
  /// has selected, no split panes and no pop-out windows. A session the caller has no reach to is
  /// shown without its id, as there.
  private func windowLayout(for caller: AgentSession) -> String {
    let shown = workspace.selectedSession
    var pane: [String: Any] = [
      "index": 0, "col": 0, "row": 0, "kind": shown == nil ? "page" : "session",
      "focused": window?.isKeyWindow == true,
    ]
    if let shown, shown === caller || isStarted(shown, by: caller) {
      pane["session_id"] = shown.id.uuidString
    }
    if shown === caller { pane["is_this_session"] = true }
    let onScreen = layoutRefusal(for: caller) == nil
    let layout: [String: Any] = [
      "main_window": [
        "tab": "code", "sidebar_collapsed": railItem.isCollapsed, "panes": [pane],
      ],
      "popout_windows": ["sessions": [Any](), "other_windows": 0],
      "this_session": [
        "session_id": caller.id.uuidString, "on_screen": onScreen,
        "shown_in": onScreen ? "the main pane" : "not on screen",
      ],
    ]
    guard let data = try? JSONSerialization.data(withJSONObject: layout, options: [.sortedKeys])
    else { return "{}" }
    return String(decoding: data, as: UTF8.self)
  }

  /// Whether `session` is a side session this window holds that may be moved to top level — not
  /// one another process holds, as `detach_session` refuses it.
  func mayDetach(_ session: AgentSession) -> Bool {
    session.origin?.detached == false && !session.isHeldElsewhere
      && workspace.session(id: session.id) === session
  }

  /// Move a side session to top level: the rail stops nesting it, and its turns stop reporting.
  func detach(_ session: AgentSession) {
    guard var origin = session.origin, !origin.detached else { return }
    // Read before the flag is set: `parent(of:)` answers nil for a detached session.
    let parent = parent(of: session)
    origin.detached = true
    session.origin = origin
    if let parent { letGo(of: session, from: parent) }
    reload()
    window?.invalidateRestorableState()
  }

  /// Clear the note `parent` holds from `session`, which a new one is about to replace, and say
  /// whether the new one is to tell `parent` the person placed `session` there. The flag stays
  /// until a note carrying it is delivered (`placementsTold`): a queued note is not saved, and one
  /// lost to a quit has told nobody.
  private func takePlacement(of session: AgentSession, from parent: AgentSession) -> Bool {
    parent.sideNotes.removeAll { $0.sessionID == session.id }
    return session.origin?.placed == true
  }

  /// Put `session` under `parent` by hand — its row dragged onto `parent`'s. It then is a side
  /// session of `parent` in every way one `parent` started is: nested under it, reporting to it,
  /// archived with it, in its family — its own side sessions coming along into that family — and
  /// reachable by `parent`'s agent as one of its own. What `parent` never had is the brief, so its
  /// first report says the person placed it there (`SessionOrigin.placed`) — not an attach of
  /// its own, which would be a turn the person did not ask `parent` for. What the engine was told
  /// at launch about being a side session holds until it next starts, as after a detach.
  func nest(_ session: AgentSession, under parent: AgentSession) {
    guard mayNest(session, under: parent) else { return }
    let previous = self.parent(of: session)
    let family: UUID
    if let origin = parent.origin, !origin.detached {
      family = origin.familyID
    } else {
      family = familyID(ofTop: parent)
    }
    let below = descendants(of: session)
    // Back under the session that started it, nothing needs saying: that one wrote the brief.
    let starter = session.origin.map { parent.answers(to: $0.parentID) } ?? false
    session.origin = SessionOrigin(
      parentID: parent.id, name: starter ? session.origin?.name : nil, familyID: family,
      placed: starter ? session.origin?.placed ?? false : true)
    for child in below { child.origin?.familyID = family }
    if let previous { letGo(of: session, from: previous) }
    reload()
    window?.invalidateRestorableState()
  }

  /// Whether `session` may be put under `parent` (`nest`): two sessions this window holds, in the
  /// same block of the rail — one repository, or Scratch — neither archived nor another process's,
  /// and `parent` not already above it as its starter nor below it, which would make a loop.
  func mayNest(_ session: AgentSession, under parent: AgentSession) -> Bool {
    guard session !== parent, session.engine == parent.engine,
      workspace.session(id: session.id) === session, workspace.session(id: parent.id) === parent,
      !session.isHeldElsewhere, !parent.isHeldElsewhere,
      !workspace.isArchived(session), !workspace.isArchived(parent),
      let block = railBlock(of: session), block == railBlock(of: parent),
      self.parent(of: session) !== parent
    else { return false }
    return !descendants(of: session).contains { $0 === parent }
  }

  /// Which heading of the rail `session`'s row stands under: its repository's, or Scratch's for
  /// every scratch session, each of which is a repository of its own.
  private func railBlock(of session: AgentSession) -> String? {
    guard let worktree = workspace.worktree(id: session.worktreeID) else { return nil }
    return worktree.repository.isScratch ? Scratch.railID : worktree.repositoryID
  }

  /// `parent` no longer has `session` under it: a note it held from it goes, and it — or one
  /// above it — may have been waiting on nothing but `session` to be continued.
  private func letGo(of session: AgentSession, from parent: AgentSession) {
    parent.forgetNotes(from: session.id)
    wakeIfSettled(parent)
    wakeAncestors(of: parent)
  }

  /// The session that started `session`, while it is still nested under it.
  private func parent(of session: AgentSession) -> AgentSession? {
    guard let origin = session.origin, !origin.detached else { return nil }
    return workspace.sessions.first { $0.id == origin.parentID }
  }

  /// Every session nested under `session`, however deep.
  private func descendants(of session: AgentSession) -> [AgentSession] {
    var found: [AgentSession] = []
    var seen: Set<UUID> = [session.id]
    var frontier = [session.id]
    while let id = frontier.popLast() {
      for child in workspace.sessions
      where child.origin?.parentID == id && child.origin?.detached == false
        && !seen.contains(child.id)
      {
        seen.insert(child.id)
        found.append(child)
        frontier.append(child.id)
      }
    }
    return found
  }

  /// A turn ended. A side session's report goes to the session that started it; then every
  /// session up the tree is looked at, since this may have been the last of a subtree at work.
  func turnEnded(_ session: AgentSession, report: String?, failed: Bool) {
    if let parent = parent(of: session) {
      // A turn the parent waits on may have ended while it was busy. The person's own turn since
      // replaces that report, and must not take the parent's reason to go on with it.
      let owed = parent.sideNotes.contains { $0.sessionID == session.id && !$0.quiet }
      let placed = takePlacement(of: session, from: parent)
      parent.sideNotes.append(
        SideNote(
          sessionID: session.id, title: session.title ?? "New session",
          report: SideSessionReports.report(report), failed: failed, placed: placed,
          quiet: !owed
            && (session.endedTurnInput == .person || session.lastTurnEnd == .cutByYou)))
    }
    wakeIfSettled(session)
    wakeAncestors(of: session)
  }

  /// A side session's engine went away before any turn of it ended: its starter is owed that,
  /// since no report will ever come — the desktop app's "fails to start".
  private func engineFailed(_ session: AgentSession, message: String) {
    guard !session.hasEndedTurn, let parent = parent(of: session) else { return }
    let placed = takePlacement(of: session, from: parent)
    parent.sideNotes.append(
      SideNote(
        sessionID: session.id, title: session.title ?? "New session",
        report: SideSessionReports.report("It never started: \(message)"), failed: true,
        placed: placed))
    wakeAncestors(of: session)
  }

  /// A side session changed state: one that has just stopped on a card no longer holds back the
  /// reports the sessions above it have from others.
  /// Looked at again after a while, as the desktop app waits for a card to have settled: an
  /// approval answered in a moment is not worth continuing anyone over.
  private func sideSessionStateChanged(_ session: AgentSession) {
    guard session.origin?.detached == false, session.railState == .needsAttention else { return }
    DispatchQueue.main.asyncAfter(deadline: .now() + 10) { [weak self, weak session] in
      guard let self, let session, session.railState == .needsAttention else { return }
      self.wakeAncestors(of: session)
    }
  }

  private func wakeAncestors(of session: AgentSession) {
    var current = session
    for _ in 0..<32 {
      guard let parent = parent(of: current) else { return }
      wakeIfSettled(parent)
      current = parent
    }
  }

  /// Continue `parent` with its side sessions' reports once it is free and nothing under it is
  /// still at work, however deep — the desktop app's rule, so a session that sent three pieces off
  /// hears once, when the last comes back, rather than three times over its own next turn, and
  /// does not hear of a side session going idle while that one's own side session works on. One
  /// waiting on the person counts as settled and is named, since only the person can move it — but
  /// is no reason to continue anyone by itself, and neither is a quiet note (`SideNote.quiet`):
  /// the person is already there, and the parent could do nothing about it. An archived parent is
  /// done with, and its reports are dropped with it. Past `wakeCap` continuations without the
  /// person, the reports go to the transcript for the person instead.
  private func wakeIfSettled(_ parent: AgentSession) {
    if workspace.archivedSessionIDs.contains(parent.id) {
      parent.sideNotes = []
      return
    }
    guard SideSessionReports.mayContinue(parent),
      parent.engine != .codex || (parent.canStart && parent.queuedMessages.isEmpty)
    else { return }
    let below = descendants(of: parent)
    guard !below.contains(where: { $0.isWorking && $0.railState != .needsAttention }) else {
      return
    }
    let waiting = below.filter { $0.railState == .needsAttention }
    guard parent.sideNotes.contains(where: { !$0.quiet }) else { return }
    let notes = parent.sideNotes
    parent.sideNotes = []
    let shown = SideSessionReports.shown(notes: notes, waiting: waiting.count)
    guard parent.wakesSincePerson < SideSessionReports.wakeCap else {
      parent.note(
        shown + " — not continued: \(SideSessionReports.wakeCap) continuations in a row without "
          + "you")
      return
    }
    parent.wakesSincePerson += 1
    placementsTold(by: notes)
    reattachIfNeeded(parent)
    parent.deliverReports(
      SideSessionReports.message(
        notes: notes, waiting: waiting.map { ($0.id, $0.title ?? "New session") }),
      shown: shown)
  }

  /// `notes` reached the session above, so what they said of a placement is said.
  private func placementsTold(by notes: [SideNote]) {
    for note in notes where note.placed {
      workspace.session(id: note.sessionID)?.origin?.placed = false
    }
  }

  /// `ccd_pr`'s tools (`PullRequestMCP`), answered for `caller`. A binding is checked against the
  /// checkout the session stands in now — its origin remote, read through libgit2 — and against the
  /// hosts `gh` is signed in to, both off local files: nothing here reaches GitHub. They ask nobody,
  /// as `set_tags` does not: a binding only labels the session's row.
  func performPullRequestTool(_ call: HukanMCP.Call, from caller: AgentSession)
    -> HukanMCP.Outcome
  {
    let url = call.string("url")?.trimmingCharacters(in: .whitespacesAndNewlines)
    switch call.name {
    case PullRequestMCP.getStatusTool:
      return PullRequestBinding.status(of: caller.pullRequests, asking: url)
    case PullRequestMCP.bindTool:
      guard let url else { return .error(PullRequestBinding.notAPullRequest("")) }
      let checkout = workspace.worktree(id: caller.worktreeID)?.url
      if let refusal = PullRequestBinding.refusal(
        of: url, knownHosts: GitHubHosts.known(), origin: checkout.flatMap(Git.originURL))
      {
        return .error(refusal)
      }
      guard let link = PullRequestLink.parse(url) else {
        return .error(PullRequestBinding.notAPullRequest(url))
      }
      if let held = caller.pullRequests.compactMap(PullRequestLink.parse)
        .first(where: { $0.isSame(as: link) })
      {
        return .text("Already bound: \(held.url)")
      }
      caller.pullRequests.append(link.url)
      reload()
      return .text("Bound \(link.url) to this session.")
    case PullRequestMCP.unbindTool:
      guard let url, let link = PullRequestLink.parse(url) else {
        return .error(PullRequestBinding.notAPullRequest(url ?? ""))
      }
      guard
        let index = caller.pullRequests.firstIndex(where: {
          PullRequestLink.parse($0)?.isSame(as: link) == true
        })
      else {
        return .error("\(link.url) is not bound to this session.")
      }
      let held = caller.pullRequests.remove(at: index)
      reload()
      return .text("Unbound \(held) from this session.")
    default:
      return .error("Unknown tool: \(call.name)")
    }
  }

  /// Replace a session's tags by hand — the rail's editor, or a script.
  func setTags(_ tags: [String], for session: AgentSession) {
    if session.setTags(tags) { tagsChanged(session) }
  }

  /// Name a session from the rail. The name is the engine's to write (see `AgentSession.rename`),
  /// so only a session whose engine is running can be renamed — the menu item is off otherwise,
  /// rather than an engine being started for the length of a rename.
  func rename(_ session: AgentSession, to name: String) {
    session.rename(to: name) { [weak self, weak session] taken in
      if !taken { session?.note("The engine did not take the new name.") }
      self?.reload()
    }
  }

  /// A name for the rename sheet to start from, drawn up from the conversation by the session's
  /// running engine.
  func suggestTitle(for session: AgentSession, done: @escaping (String?) -> Void) {
    session.suggestTitle(done: done)
  }

  /// A session's tags moved — the agent's `set_tags`, or an edit from the rail. The row redraws;
  /// the session's note saves itself (`Workspace.notesChanged`).
  private func tagsChanged(_ session: AgentSession) {
    reload()
  }

  /// A send takes a session out of the archive (see `Workspace.noteInstruction`), which the rail
  /// has to be told about: the row moves out of the folded section. So does a start by hand
  /// (`startSessionFromRail`, a scripted `restart`): archiving stops the
  /// engine, so bringing one back up is the archiving decided the other way, as a send is —
  /// left in, the engine ran under the fold, where nobody watches it.
  func unarchiveOnInstruction(_ session: AgentSession) {
    guard workspace.noteInstruction(from: session) else { return }
    reload()
  }

  /// Spawn `claude` for a session that has none yet — the deferred start, reached from the first
  /// send (`onNeedsStart`). Resolves the worktree and starts; `start` itself refuses if another
  /// process already owns the session, and passes `--resume` for a restored one.
  private func startSession(_ session: AgentSession) {
    guard !session.isRunning, let worktree = workspace.worktree(id: session.worktreeID) else {
      return
    }
    session.start(at: worktree.url)
  }

  /// Start Session from the rail — the one place besides New Session that spawns without a send.
  /// Selects it so the composer and the model roster the eager start fills are usable, wires its
  /// callbacks (`reattachIfNeeded`), then spawns — resuming from the transcript when there is one.
  func startSessionFromRail(_ session: AgentSession) {
    guard !session.isRunning, session.canStart else { return }
    workspace.selectedWorktreeID = session.worktreeID
    workspace.selectedSessionID = session.id
    reattachIfNeeded(session)
    startSession(session)
    // Unless another process turned the start away: nothing came up, so nothing was decided.
    if !session.isHeldElsewhere { unarchiveOnInstruction(session) }
    reload()
    window?.makeFirstResponder(running.inputField)
  }

  /// Run `claude auth login` / `claude auth logout` in a real terminal. The stream-json session
  /// can't do the OAuth/browser flow (it needs a TTY), so shell out to Terminal.app and reconnect
  /// the session when the window comes back. `verb` is the bare word ("login").
  ///
  /// It is `claude auth <verb>`, not `claude <verb>`: current Claude Code keeps auth under the
  /// `auth` subcommand, and a bare `claude login` treats "login" as a *prompt* — it opens an
  /// ordinary chat instead of signing in, so the sign-in silently never happens.
  /// Open a side chat of `session` on its desk (`WorktreeDeskViewController.openSideChat`), or say
  /// in its conversation why not.
  func openSideChat(
    of session: AgentSession, asking question: String, attachments: [Attachment] = [],
    draft: String = ""
  ) {
    if let reason = session.engine.unavailableReason { return session.note(reason) }
    guard
      files.desk.openSideChat(
        of: session, asking: question, attachments: attachments, draft: draft)
    else { return session.note(Self.noSideChatYet) }
  }

  private static let noSideChatYet =
    "A side chat branches this conversation, and there is none yet: send a message first."

  private func runLogin(_ verb: String, for session: AgentSession) {
    // The verb is a fixed literal, never user input. Handed over by `ExternalTerminal`, which is
    // the one way out to a real shell — the upgrade takes the same road for the opposite reason.
    do {
      try ExternalTerminal.run(session.engine == .codex ? "codex \(verb)" : "claude auth \(verb)")
      reconnectAfterLoginSessionID = session.id
      session.note("Opening a terminal to \(verb). Come back once it finishes to reconnect.")
    } catch {
      session.note("Could not open a terminal to \(verb): \(error.localizedDescription)")
    }
  }

  /// Recency moves per streamed fragment, so mid-turn the rail's order goes stale — a session
  /// speaking now can sit below one quiet for minutes, and nothing reorders until a state
  /// change. Coalesce the storm into one rail-only reload, cheap enough to run mid-turn.
  private var railReloadPending = false
  private func scheduleRailReload() {
    guard !railReloadPending else { return }
    railReloadPending = true
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
      guard let self else { return }
      self.railReloadPending = false
      self.rail.reload()
    }
  }

  /// The agent created a worktree, so make it a Worktree and move the session there.
  /// Being a git worktree, its repositoryName matches the parent, which groups the two
  /// rows under one heading in the rail.
  private func moveSession(_ session: AgentSession, to url: URL) {
    let worktree = workspace.addWorktree(url)
    let previous = session.worktreeID
    session.worktreeID = worktree.id
    session.goneWorktree = nil
    files.desk.sessionMoved(session, from: previous)
    workspace.selectedWorktreeID = worktree.id
    workspace.selectedSessionID = session.id
    reload()
  }

  /// The agent left its worktree, so the session goes back to the one it was started from and
  /// the window follows it there, the way it followed it in. The model decides whether there is
  /// anywhere to go (`Workspace.returnSession`); a result naming no open worktree changes nothing.
  private func returnSession(_ session: AgentSession, to url: URL) {
    let previous = session.worktreeID
    guard workspace.returnSession(session, to: url) else { return }
    files.desk.sessionMoved(session, from: previous)
    workspace.selectedWorktreeID = session.worktreeID
    workspace.selectedSessionID = session.id
    reload()
  }

  // MARK: Move To

  /// Why `session` may not be moved now, or nil — said on its greyed Move To item, as Rename says
  /// why it is greyed, and the reason a drag of its row lands nowhere. The move is the engine's,
  /// and nothing but a send and Start brings an engine up, so a session whose engine
  /// is down is started by the person first. The rest are the desktop app's refusals: not under a
  /// turn or a decision, not archived, not a session another process has.
  func moveRefusal(_ session: AgentSession) -> String? {
    if session.isHeldElsewhere { return "Another process has this session open." }
    if session.isDeleting { return "This session is being deleted." }
    if !session.isRunning { return "Start the session to move it." }
    if session.isWorking || session.isTurnActive {
      return "The session is working; move it once its turn ends."
    }
    if session.pendingApproval != nil || session.pendingQuestion != nil
      || session.pendingGrant != nil
    {
      return "The session is waiting on you; answer it, then move it."
    }
    if workspace.archivedSessionIDs.contains(session.id) {
      return "Unarchive the session to move it."
    }
    if !session.engineReadyToMove {
      return "Wait for Codex to finish opening or moving the thread."
    }
    return nil
  }

  /// A repository a session can be moved into: its checkouts, less the one the session is in, and
  /// why none of them may be chosen, if that is so.
  struct MoveDestination {
    let title: String
    let checkouts: [(title: String, url: URL)]
    let refusal: String?
  }

  /// Where Move To offers to take `session`: every repository open in any window — this window's
  /// first — and never scratch, which a session starts in and does not move into. Only what is
  /// open: opening a repository is Open's act, not a side effect of a move. A repository another
  /// window holds takes the session over with its desk, so it is refused while the desk holds an
  /// unsaved edit, which is this window's buffer.
  func moveDestinations(for session: AgentSession) -> [MoveDestination] {
    let here = workspace.worktree(id: session.worktreeID)?.url.standardizedFileURL
    let windows = [self] + Self.all.filter { $0 !== self }
    // What keeps it in this window. A family reports and wakes within the window it is in
    // (`parent(of:)`, `descendants(of:)`), so a session nested under another, or with sessions
    // nested under it, would stop hearing from them in another — detached first, it may go.
    let elsewhere: String? =
      files.desk.hasUnsavedEdit(inDesk: session.id)
      ? "Save or discard the unsaved edit on its desk to move it to another window."
      : parent(of: session) != nil || !descendants(of: session).isEmpty
        ? "A session nested under another, or with sessions under it, stays in this window."
        : nil
    return windows.flatMap { window in
      window.workspace.repositories.filter { !$0.isScratch }.compactMap { repository in
        let checkouts = repository.worktrees
          .filter { $0.url.standardizedFileURL != here }
          .map { (title: $0.displayName, url: $0.url) }
        guard !checkouts.isEmpty else { return nil }
        return MoveDestination(
          title: repository.name, checkouts: checkouts,
          refusal: window !== self ? elsewhere : nil)
      }
    }
  }

  /// Why `session` may not go to a new scratch directory now, or nil — said on its greyed Move to
  /// Scratch item. Move To's refusals, and the two that keep a session in one window: scratch is on
  /// every window's rail, and another window showing a scratch session takes it over with its desk.
  func scratchMoveRefusal(_ session: AgentSession) -> String? {
    if let refusal = moveRefusal(session) { return refusal }
    if files.desk.hasUnsavedEdit(inDesk: session.id) {
      return "Save or discard the unsaved edit on its desk to move it to scratch."
    }
    if parent(of: session) != nil || !descendants(of: session).isEmpty {
      return "A session nested under another, or with sessions under it, does not move to scratch."
    }
    return nil
  }

  /// Move `session` out of its repository into a new, empty scratch directory — Move To's move
  /// (`moveFolder`), to a directory made for it as New Scratch Session makes one. Always a new one:
  /// a scratch directory a session left is gone once nothing was left in it, and one still standing
  /// is another conversation's. The repository's files stay where they are.
  func moveToScratch(_ session: AgentSession) {
    guard workspace.worktree(id: session.worktreeID)?.repository.isScratch == false,
      scratchMoveRefusal(session) == nil
    else { return NSSound.beep() }
    let worktree: Worktree
    do {
      worktree = try workspace.makeScratch()
    } catch {
      return session.note(
        "The session was not moved: a scratch directory could not be made. "
          + error.localizedDescription)
    }
    // Moved from the menu, it must not land under a folded heading.
    workspace.collapsedRepositories.remove(Scratch.railID)
    moveFolder(session, to: worktree.url)
  }

  /// A scratch directory made for a move that did not happen leaves again, empty as it was made.
  private func discardUnusedScratch(_ target: URL) {
    guard let worktree = workspace.worktree(atPath: target.standardizedFileURL.path),
      worktree.repository.isScratch
    else { return }
    retireScratch(worktree.repository)
  }

  /// Whether `session` may go to `target` now — what the menu offered, asked again where time has
  /// passed since: the trust card may have stood while the repository closed or the desk changed.
  /// A scratch target is one `moveToScratch` made for it, still empty of sessions.
  private func mayMove(_ session: AgentSession, to target: URL) -> Bool {
    guard moveRefusal(session) == nil else { return false }
    let url = target.standardizedFileURL
    if let scratch = workspace.worktree(atPath: url.path), scratch.repository.isScratch {
      return scratchMoveRefusal(session) == nil
        && workspace.sessions(inWorktree: scratch.id).isEmpty
    }
    return moveDestinations(for: session).contains { destination in
      destination.refusal == nil
        && destination.checkouts.contains { $0.url.standardizedFileURL == url }
    }
  }

  /// Move `session` to `target`, a checkout open in some window: the engine moves
  /// (`AgentSession.moveFolder`), and once it says it did, the row, the desk and the notes follow
  /// (`relocate`). A folder Claude Code has not been told to trust is asked about on a card above
  /// the composer, as a decision put to the person, and the move asked again with the answer.
  func moveFolder(_ session: AgentSession, to target: URL, trustedDirectory: String? = nil) {
    guard mayMove(session, to: target) else {
      discardUnusedScratch(target)
      return NSSound.beep()
    }
    // The receiving window can see the move on disk before the engine's reply: Codex's index, or
    // Claude Code's registry record and transcript. Keep its readers from creating another row
    // for the session arriving.
    let sessionID = session.id
    let threadID = session.codexListingID
    let destination = Self.holdingRepository(target)?.workspace
    destination?.incomingSessions.insert(sessionID)
    if let threadID { destination?.incomingCodexThreads.insert(threadID) }
    session.moveFolder(to: target.path, trustedDirectory: trustedDirectory) {
      [weak self, weak session, weak destination] change in
      destination?.incomingSessions.remove(sessionID)
      if let threadID { destination?.incomingCodexThreads.remove(threadID) }
      guard let self, let session else { return }
      // A scratch directory made for this move is kept only by the move, or by the card asking.
      switch change {
      case .moved(_, true, _), .needsTrust: break
      default: self.discardUnusedScratch(target)
      }
      switch change {
      case nil:
        session.note(
          "The session could not be moved to \(target.path): \(session.engine.name) did not take the "
            + "request. It may need updating.")
      case .rejected(_, let message):
        session.note("The session was not moved: \(message)")
      case .needsTrust(let directory):
        self.askToTrust(directory, for: session, target: target)
      case .moved(_, let changed, let relocated):
        guard changed else { return }
        self.relocate(session, to: target)
        if !relocated {
          session.note(
            "Claude Code moved the session but could not move its transcript, which stays in "
              + "the old folder; a later resume may not find it.")
        }
      }
    }
  }

  private func askToTrust(_ directory: String, for session: AgentSession, target: URL) {
    let consent = SessionConsent(
      act: "work in \u{201C}\(directory)\u{201D}",
      detail:
        "Claude Code has not been told to trust this folder. Trusting it lets sessions there use "
        + "its own settings, hooks and MCP servers, as the trust prompt in a terminal does. The "
        + "session then moves there.",
      confirm: "Trust and Move")
    session.requestGrant(
      tabID: UUID(), title: consent.act, url: "", level: .drive, consent: consent
    ) { [weak self, weak session] level in
      guard let self, let session else { return }
      // The card's answer resumes a turn (`resolveGrant`), which this one, raised between
      // turns, never held: the row goes back to idle rather than reading as working.
      if !session.isTurnActive {
        session.state = .idle
        session.onStateChange?()
      }
      guard level != nil else {
        self.discardUnusedScratch(target)
        return session.note("The session was not moved: the folder was not trusted.")
      }
      guard self.mayMove(session, to: target) else {
        self.discardUnusedScratch(target)
        return session.note(
          "The session was not moved: \(target.path) can no longer take it — its repository "
            + "closed, or the session changed while the card stood.")
      }
      self.moveFolder(session, to: target, trustedDirectory: directory)
    }
  }

  /// The engine has moved `session` to `url`: the row follows it there. Into a checkout of a
  /// repository this window holds, the way an `EnterWorktree` is followed; into one another window
  /// holds, to that window, which takes the session over (`adoptMovedSession`).
  /// Its desk's file tabs follow as they do between worktrees (`WorktreeDeskViewController
  /// .sessionMoved`), its note moves to the new repository's file, and a scratch directory it was
  /// the last session in leaves the window, removed when nothing is left in it.
  func relocate(_ session: AgentSession, to url: URL) {
    let previous = session.worktreeID
    let from = workspace.worktree(id: previous)?.repository
    session.note("Moved to \(url.path).")
    if let holder = Self.holdingRepository(url), holder !== self {
      holder.adoptMovedSession(session, from: self, to: url)
    } else {
      place(session, at: url)
      reload()
    }
    if let from, from.id != workspace.worktree(id: session.worktreeID)?.repositoryID {
      workspace.notes.remove(session.id, inRepository: from.id)
      retireScratch(from)
    }
    workspace.saveNotes()
    window?.invalidateRestorableState()
  }

  /// Stand `session` at `url`, a checkout of a repository this window holds.
  private func place(_ session: AgentSession, at url: URL) {
    let previous = session.worktreeID
    let worktree = workspace.addWorktree(url)
    session.worktreeID = worktree.id
    session.goneWorktree = nil
    files.desk.sessionMoved(session, from: previous)
    workspace.selectedWorktreeID = worktree.id
    workspace.selectedSessionID = session.id
    // Moved here by hand, it must not land out of sight under a folded heading or group.
    workspace.collapsedRepositories.remove(worktree.repositoryID)
    if let group = workspace.groupID(for: worktree.repositoryID) {
      workspace.collapsedGroups.remove(group)
    }
    // A selected row can stay attached throughout a move. Refresh its checkout's skills too.
    if session.engine == .codex { workspace.codexDiscovery?.prepare(session) }
  }

  /// A session another window moved to a folder of a repository this one holds: it comes here
  /// with its desk and terminals, and lands at `url`.
  fileprivate func adoptMovedSession(
    _ session: AgentSession, from source: WorkspaceWindowController, to url: URL
  ) {
    if session.engine == .codex { source.workspace.codexDiscovery?.invalidateListing() }
    source.running.detach(session)
    let tabs = source.files.desk.detachTabs(in: [session.id])
    guard let detached = source.workspace.detachSession(session) else { return }
    workspace.adoptSession(detached)
    files.desk.adoptTabs(tabs)
    attach(session)
    for terminal in detached.terminals { wireTerminal(terminal) }
    place(session, at: url)
    workspace.saveNotes()
    source.reload()
    reload()
    window?.invalidateRestorableState()
    window?.makeKeyAndOrderFront(nil)
  }

  /// A scratch directory whose last session moved out leaves the window, as one whose last session
  /// was deleted does, and goes from disk when nothing is left in it: the transcript went with the
  /// session, and files made there stay until someone removes them.
  private func retireScratch(_ repository: Repository) {
    guard repository.isScratch, workspace.repositories.contains(where: { $0 === repository })
    else { return }
    let worktreeIDs = Set(repository.worktrees.map(\.id))
    guard !workspace.sessions.contains(where: { worktreeIDs.contains($0.worktreeID) }) else {
      return
    }
    // A tab holding an unsaved edit stayed on the scratch buffer it was typed into; taking the
    // directory out of the window now would drop it unasked. It goes at the next launch's pass
    // (`adoptUnheldScratch`), once that edit is saved or thrown away.
    guard !files.desk.hasUnsavedEdit(inWorktrees: worktreeIDs) else { return }
    let urls = repository.worktrees.map(\.url)
    workspace.dropRepository(repository)
    for url in urls where Scratch.isEmpty(url) { Scratch.remove(url) }
    reload()
  }

  /// The unsaved edits a closing repository would take with it: on the desks of its sessions, and
  /// on any other desk's tab showing one of its worktrees' files. False on a Cancel.
  private func confirmClosingEdits(inRepository repositoryID: String) -> Bool {
    let worktrees = workspace.worktrees.filter { $0.repositoryID == repositoryID }
    let desks = worktrees.flatMap { workspace.sessions(inWorktree: $0.id) }.map(\.id)
    return files.desk.confirmClosing(desks: Set(desks), worktrees: Set(worktrees.map(\.id)))
  }

  /// Closing is per repository, never per worktree. Worktrees are enumerated from git, so
  /// hiding one individually would leave a state git disagrees with; they come and go with
  /// the repository, or with landing the work.
  @objc func closeRepository(_ sender: Any?) {
    guard let worktreeID = workspace.selectedWorktreeID,
      let worktree = workspace.worktree(id: worktreeID)
    else { return }
    closeRepository(id: worktree.repositoryID)
  }

  /// The File menu's close and the rail's, one path: what it stops, what it deletes and what
  /// it leaves unsaved are asked the same way from either.
  private func closeRepository(id repository: String) {
    // Every route here — the menu, the rail, a script — refuses scratch: closing it would take its
    // sessions off every window's rail while leaving the directory on disk.
    guard
      let worktree = workspace.worktrees.first(where: { $0.repositoryID == repository }),
      !worktree.repository.isScratch
    else { return }
    let name = worktree.repositoryName
    let sessions = workspace.worktrees
      .filter { $0.repositoryID == repository }
      .flatMap { workspace.sessions(inWorktree: $0.id) }
    let running = sessions.filter(\.isRunning).count
    // The machines go with an explicit close: one saved and left behind is out of sight until the
    // repository is opened again, which is how a copy of tens of gigabytes is forgotten.
    let machines = sessions.reduce(0) { $0 + MachineStore.sessions(of: $1.id).count }
    if running > 0 || machines > 0 {
      let alert = NSAlert()
      alert.messageText = "Close \(name)?"
      let stopped =
        switch running {
        case 0: ""
        case 1: "One agent is still running and will be stopped. "
        default: "\(running) agents are still running and will be stopped. "
        }
      let deleted =
        switch machines {
        case 0: "Nothing on disk is removed."
        case 1: "Its virtual machine is deleted from this Mac, with everything done inside it."
        default:
          "Its \(machines) virtual machines are deleted from this Mac, with everything done"
            + " inside them."
        }
      alert.informativeText = stopped + deleted
      alert.addButton(withTitle: "Close").hasDestructiveAction = machines > 0
      alert.addButton(withTitle: "Cancel").keyEquivalent = "\u{1b}"
      guard alert.runModal() == .alertFirstButtonReturn else { return }
    }
    guard confirmClosingEdits(inRepository: repository) else { return }

    // Before the close, while the tabs that run them are still on their desks.
    for session in sessions { files.desk.deleteMachines(ofSession: session.id) }
    workspace.closeRepository(repository)
    reload()
  }

  @objc func interruptSession(_ sender: Any?) {
    guard let session = workspace.selectedSession else { return }
    // With an approval on screen the thing to escape from is the approval, not the turn.
    // A second Escape then stops the turn as usual.
    if session.pendingApproval != nil {
      session.resolveApproval(allow: false)
      return
    }
    session.interrupt()
  }

  /// The approval card's two buttons, as commands, so a decision can be made without leaving
  /// the keyboard (Session ▸ Allow ⇧⌘⏎ / Deny ⌘.).
  @objc func allowPendingApproval(_ sender: Any?) {
    workspace.selectedSession?.resolveApproval(allow: true)
  }

  @objc func denyPendingApproval(_ sender: Any?) {
    workspace.selectedSession?.resolveApproval(allow: false)
  }

  /// View ▸ Show/Hide Sidebar, and the toolbar's sidebar button, which the split controller
  /// hands here (`WindowSplitViewController`) — its own toggle would skip ending the mode below,
  /// and fold outside `foldColumns`.
  @objc func toggleRail(_ sender: Any?) {
    // Arranging a column by hand ends the maximized mode: the memento would otherwise put this
    // column back the next time the layout is restored, undoing what was just asked for. The
    // rail is left to the toggle below — it is the thing being asked for, and the menu item
    // reads "Show Sidebar" while the mode has it folded. Maximizing again re-reads whatever is
    // showing then.
    forgetMaximizedLayout()
    foldColumns { railItem.animator().isCollapsed = !railItem.isCollapsed }
    recordColumnFolds()
    // The collapse animates, so the item's fate is read once it has landed rather than from the
    // state the click started in.
    DispatchQueue.main.async { [weak self] in self?.updateRailToolbarItem() }
  }

  /// Several at once: the panel is one trip, and a morning that starts with three repositories
  /// open is three trips through it otherwise. They land in the order the panel hands them over
  /// and the first one is selected, which is where a single pick already left the window.
  @objc func openRepository(_ sender: Any?) {
    let panel = NSOpenPanel()
    panel.canChooseDirectories = true
    panel.canChooseFiles = false
    panel.allowsMultipleSelection = true
    panel.prompt = "Open Repository"
    guard panel.runModal() == .OK, !panel.urls.isEmpty else { return }
    var opened: [Worktree] = []
    for url in panel.urls {
      if let holder = Self.holdingRepository(url), holder !== self {
        holder.window?.makeKeyAndOrderFront(nil)
        _ = holder.openPath(url)
      } else {
        opened.append(workspace.openRepository(url))
      }
    }
    guard let first = opened.first else { return }
    workspace.selectedWorktreeID = first.id
    reload()
  }

  /// File ▸ Open Recent, the rail's submenu and the empty state's pull-down, all one act: open a
  /// repository this app has had open before, in this window. It goes through `openPath` — the
  /// resolution every outside hand-off shares — so a directory git has since stopped knowing about
  /// opens as the degenerate repository the model already has rather than being refused.
  @objc func openRecentRepository(_ sender: Any?) {
    guard let path = (sender as? NSMenuItem)?.representedObject as? String else { return }
    guard openPath(URL(fileURLWithPath: path)) != nil else {
      // Gone between the menu opening and the click — the list prunes what is missing when it is
      // built, so this is a race and not a stale list. Drop it and say nothing more than a beep.
      RecentRepositories.shared.forget(path)
      NSSound.beep()
      return
    }
  }

  /// Where every outside hand-off lands — a Finder drop, the command line, a terminal's
  /// `$EDITOR` file, the `edit` verb behind both. One resolution for all of them.
  enum OpenedPath {
    /// A directory: the worktree now showing it.
    case worktree(UUID)
    /// A file: the tab's identity — the worktree whose desk holds it, and the path the tab is
    /// keyed by (relative inside the checkout, absolute for a file no worktree may claim) — and
    /// the tab itself, which is what a caller waits on.
    case file(worktreeID: UUID, tabPath: String, tabID: UUID)
  }

  /// Open `raw` — a directory or a file — against the open worktrees, opening its repository
  /// first when none contains it. nil only when the path does not exist, which is reported
  /// rather than swallowed: a file handed to `open -a hukan` used to exit 0 with nothing on
  /// screen, which read as "nothing happened" — the failure the browser's error page fixed.
  ///
  /// `terminalID` is who asked, when a terminal did: a file that belongs to no worktree — a
  /// COMMIT_EDITMSG under `.git`, a `crontab -e` scratch file — opens on the desk of the
  /// worktree the request came from, not on whichever one happened to be selected.
  ///
  /// A path whose repository another window holds is that window's to open, and it comes to the
  /// front with it; the result is then about that window's worktrees, which a caller that reads it
  /// avoids by asking `holding` first (see the `edit` verb).
  @discardableResult
  func openPath(_ raw: URL, terminalID: UUID? = nil) -> OpenedPath? {
    let url = raw.standardizedFileURL.resolvingSymlinksInPath()
    var isDirectory: ObjCBool = false
    guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else {
      return nil
    }
    if let holder = Self.holding(url), holder !== self {
      // git waiting on a terminal's editor: the file is the asker's, not the holder's.
      if terminalID != nil, Self.isGitMetadata(url) {
        return openOutsideFile(url, terminalID: terminalID)
      }
      holder.window?.makeKeyAndOrderFront(nil)
      return holder.openPath(url)
    }
    return isDirectory.boolValue ? openDirectory(url) : openFile(url, terminalID: terminalID)
  }

  private func openDirectory(_ url: URL) -> OpenedPath? {
    // Inside an open worktree: select it, and hand the directory itself to the panel — the
    // sub-worktree part of the path is what was pointed at, not just the checkout around it.
    func showContaining() -> OpenedPath? {
      guard let (worktree, relative) = workspace.worktreeContaining(url.path) else { return nil }
      workspace.selectedWorktreeID = worktree.id
      reload()
      if !relative.isEmpty, !Workspace.isRepositoryInternal(relative) {
        files.panel.reveal(path: relative)
      }
      return .worktree(worktree.id)
    }
    if let shown = showContaining() { return shown }
    // Its repository, not the directory that was typed: `hukan src/foo` from a subdirectory
    // must not register `foo` as a worktree of its own — which is exactly what it did. A
    // directory git does not know opens as itself, the degenerate non-git repository the model
    // already has.
    workspace.openRepository(
      Git.discoverRepository(containing: url).map { URL(fileURLWithPath: $0) } ?? url)
    reload()
    return showContaining()
  }

  private func openFile(_ url: URL, terminalID: UUID?) -> OpenedPath? {
    // Inside a checkout: the containing worktree's desk, keyed by the relative path — buffer
    // identity, the model's first rule. Under a worktree's `.git` instead, the file is the
    // repository's, not the checkout's — a commit message, a rebase todo — and for a linked
    // worktree those live under *main's* `.git/worktrees/<name>/`, so the checkout containing
    // the bytes is not the task being committed. Those open as outside files, on the desk of
    // whoever asked.
    func attempt() -> OpenedPath? {
      guard let (worktree, relative) = workspace.worktreeContaining(url.path) else { return nil }
      if Workspace.isRepositoryInternal(relative) {
        return openOutsideFile(url, terminalID: terminalID)
      }
      return show(file: relative, in: worktree)
    }
    if let opened = attempt() { return opened }
    if let root = Git.discoverRepository(containing: url.deletingLastPathComponent()) {
      // A file of a repository that is not open yet: open the repository, then resolve again —
      // the second pass also lands gitdir files, the main checkout having arrived with it.
      workspace.openRepository(URL(fileURLWithPath: root))
      reload()
      return attempt() ?? openOutsideFile(url, terminalID: terminalID)
    }
    // No git anywhere near it (`crontab -e`): the caller's desk, as an outside file — unless
    // the window is empty, where there is no desk to put it on and the parent directory opens
    // as the degenerate repository instead.
    if workspace.worktrees.isEmpty {
      workspace.openRepository(url.deletingLastPathComponent())
      reload()
      return attempt()
    }
    return openOutsideFile(url, terminalID: terminalID)
  }

  /// A file no worktree may claim, on the desk of whoever asked for it — the requesting
  /// terminal's session, or the selected one. Keyed by its absolute path: it has no relative one,
  /// and no twin in another worktree for the `(Worktree, relative path)` rule to guard against.
  private func openOutsideFile(_ url: URL, terminalID: UUID?) -> OpenedPath? {
    let asker = terminalID.flatMap { id in workspace.terminals.first { $0.id == id } }
      .flatMap { workspace.session(id: $0.deskID) }
    guard
      let session = asker ?? workspace.selectedSession
        ?? workspace.sessions.max(by: { $0.lastInstructedAt < $1.lastInstructedAt }),
      let home = workspace.worktree(id: session.worktreeID)
    else { return nil }
    workspace.selectedWorktreeID = home.id
    workspace.selectedSessionID = session.id
    return show(file: url.path, in: home)
  }

  /// Put the tab up. Never the preview slot: a path handed in from outside is an act, not a
  /// browse, and a preview would be discarded by the panel's next single click. A tab already
  /// showing the file re-reads it — the second `git commit`'s message must not arrive under
  /// the first one's text.
  ///
  /// A desk is a session's, so the file goes to one: a session already standing in its worktree —
  /// the selected one if it is there, else the one instructed there last — which is selected, so
  /// the file shows beside the conversation it belongs with. With none there, the selected
  /// session's desk takes it as a tab on that other worktree, and says so on the strip. With no
  /// session at all there is no desk, and the open is refused rather than swallowed.
  private func show(file path: String, in worktree: Worktree) -> OpenedPath? {
    let selected = workspace.selectedSession
    guard
      let session = selected.flatMap({ $0.worktreeID == worktree.id ? $0 : nil })
        ?? workspace.latestSession(inWorktree: worktree.id) ?? selected
    else { return nil }
    workspace.selectedWorktreeID = session.worktreeID
    workspace.selectedSessionID = session.id
    reload()
    let existing = files.desk.openFilePaths.contains(path)
    guard let tabID = files.desk.openFile(worktree: worktree, path: path, preview: false)
    else { return nil }
    if existing { files.desk.activeFileContent?.refreshCurrent() }
    files.desk.activeFileContent?.focus()
    return .file(worktreeID: worktree.id, tabPath: path, tabID: tabID)
  }

  /// A Markdown file's preview, beside the source tab `show(file:in:)` just opened — the `edit`
  /// verb's `rendered`, which is how a script reaches what is otherwise a menu item.
  func openPreview(worktreeID: UUID, path: String) {
    guard let worktree = workspace.worktree(id: worktreeID) else { return }
    files.desk.openFile(worktree: worktree, path: path, preview: false, rendered: true)
  }

  /// File ▸ Save (Cmd+S). Writes the open source file back to disk; a no-op with nothing edited.
  @objc func saveFile(_ sender: Any?) {
    files.saveCurrent()
  }

  /// File ▸ New Terminal (⌃⌘T). A shell in the selected worktree, shown as a tab on its desk.
  @objc func newTerminal(_ sender: Any?) {
    newTerminal(at: nil)
  }

  /// The same terminal, started somewhere other than the worktree's root — the files panel's
  /// Open in Terminal, which names the directory the row is in.
  private func newTerminal(at cwd: URL?) {
    guard let session = workspace.selectedSession else { return }
    createTerminal(on: session, cwd: cwd)
  }

  /// The scripting seam (`make new terminal`), mirroring `makeSession`. A terminal is a tab on a
  /// session's desk, so it goes on the worktree's most recently instructed session — nil when no
  /// session stands there to hold it.
  func makeTerminal(in worktree: Worktree) -> TerminalSession? {
    let session =
      workspace.selectedSession.flatMap { $0.worktreeID == worktree.id ? $0 : nil }
      ?? workspace.latestSession(inWorktree: worktree.id)
    return session.map { createTerminal(on: $0) }
  }

  /// A link pressed in the transcript. It opens on this worktree's desk rather than in the
  /// default browser, because the address an agent writes is the task's — the PR it just opened,
  /// the issue it is working from — and that is what the desk's web tab is for. Only http(s):
  /// anything else is the system's, on the same table the web view's own navigation policy uses.
  ///
  /// ⌘ sends it out instead, which is the way out for a page hukan cannot sign into — passkeys
  /// and iCloud Keychain autofill need browser-vendor entitlements and are measured not to work
  /// here.
  ///
  /// Never automatic: a link is opened because a person pressed it. hukan following an address
  /// out of the transcript on its own would be the agent driving the browser, which is the same
  /// line the scripting surface draws around `approve`.
  @discardableResult
  private func openFromTranscript(_ url: URL) -> Bool {
    guard !NSEvent.modifierFlags.contains(.command), BrowserEnvironment.opensAsWebTab(url) else {
      NSWorkspace.shared.open(url)
      return true
    }
    files.openBrowser(url: url)
    return true
  }

  /// A tag's page, opened from its chip: on the desk of the session's worktree, by the same rule a
  /// link pressed in the transcript follows — ⌘, or an address a web tab will not take, goes out to
  /// the default browser instead.
  private func openTag(_ url: URL, of session: AgentSession) {
    guard !NSEvent.modifierFlags.contains(.command), BrowserEnvironment.opensAsWebTab(url) else {
      NSWorkspace.shared.open(url)
      return
    }
    // The desk on screen is the selected session's, so the session is selected first and the tab
    // goes on its desk — which is where it would be had the link been pressed in its transcript.
    if workspace.selectedSession?.id != session.id {
      workspace.selectedWorktreeID = session.worktreeID
      workspace.selectedSessionID = session.id
      reload()
    }
    files.openBrowser(url: url)
  }

  /// File ▸ New Browser (⌘T). A web tab in the selected worktree's desk, over the shared
  /// cookie store, address field focused.
  @objc func newBrowserTab(_ sender: Any?) {
    files.openBrowser()
  }

  /// File ▸ New Virtual Machine ▸ <template>: a copy of the template the item names, made for the
  /// selected session and shown on its desk.
  @objc func newVirtualMachine(_ sender: NSMenuItem) {
    guard let templateID = sender.representedObject as? String,
      let id = UUID(uuidString: templateID), let template = MachineStore.template(id: id)
    else { return }
    files.desk.openMachine(template: template)
  }

  /// A shell on a session's desk, started in the worktree the session is in unless `cwd` says
  /// otherwise.
  @discardableResult
  private func createTerminal(on session: AgentSession, cwd: URL? = nil) -> TerminalSession {
    let root = workspace.worktree(id: session.worktreeID)?.url
    let terminal = TerminalSession(
      deskID: session.id, cwd: cwd ?? root ?? FileManager.default.homeDirectoryForCurrentUser)
    registerTerminal(terminal)
    // Show it now only if its desk is the one on screen; otherwise it waits, unspawned, for that
    // session to be selected (scripting can make a terminal on any worktree's session).
    if files.desk.deskID == session.id {
      files.openTerminal(id: terminal.id)
    }
    return terminal
  }

  /// The current owner of a desk, resolved when a pending browser grant is answered after a move.
  static func desk(for deskID: UUID) -> WorktreeDeskViewController? {
    all.first { $0.workspace.session(id: deskID) != nil }?.files.desk
  }

  /// Take a repository from another window with everything in it still running — sessions on
  /// their engines, terminals on their shells, tabs with their pages and unsaved edits — rather
  /// than closing it there and opening it here, which would stop all of it. The tabs leave the
  /// source desk before the source reloads, since that reload closes what has no worktree.
  ///
  /// `selecting` off leaves this window's selection where it is — for a scratch directory handed
  /// over by a window closing, which nobody here asked for.
  @discardableResult
  func adoptRepository(
    _ id: String, from sourceWorkspace: Workspace,
    at destination: SessionRailViewController.DropDestination, selecting: Bool = true
  ) -> Bool {
    guard !workspace.repositories.contains(where: { $0.id == id }),
      let source = Self.all.first(where: {
        $0 !== self && $0.workspace === sourceWorkspace
      }),
      let repository = source.workspace.repositories.first(where: { $0.id == id })
    else { return false }
    if case .group(let groupID, _) = destination,
      !workspace.groups.contains(where: { $0.id == groupID })
    {
      return false
    }
    source.setMaximized(nil)
    setMaximized(nil)
    let worktreeIDs = Set(repository.worktrees.map(\.id))
    let deskIDs = Set(
      source.workspace.sessions.filter { worktreeIDs.contains($0.worktreeID) }.map(\.id))
    source.running.detachSessions(in: worktreeIDs)
    let tabs = source.files.desk.detachTabs(in: deskIDs)
    guard let detached = source.workspace.detachRepository(id) else { return false }
    workspace.adoptRepository(detached)
    files.desk.adoptTabs(tabs)
    // The adopting workspace has already pointed every session's held changes at itself; what is
    // left is the window's own wiring, which only the sessions the source had attached carry.
    for session in detached.sessions where session.onStateChange != nil { attach(session) }
    for terminal in detached.terminals { wireTerminal(terminal) }
    switch destination {
    case .group(let groupID, let index):
      workspace.moveRailRepository(id, to: groupID, at: index)
    case .topLevel(let index):
      workspace.moveRailRepository(id, to: nil, at: index)
    }
    if selecting {
      let main = repository.worktrees.first { $0.isMain } ?? repository.worktrees.first
      workspace.selectedWorktreeID = main?.id
      workspace.selectedSessionID = main.flatMap { worktree in
        detached.sessions.filter { $0.worktreeID == worktree.id }
          .max { $0.lastInstructedAt < $1.lastInstructedAt }?.id
      }
    }
    source.reload()
    source.window?.invalidateRestorableState()
    window?.invalidateRestorableState()
    return true
  }

  /// Wire a terminal's callbacks and add it to the workspace — shared by live creation and
  /// restore. Invalidates restorable state so the terminal set (and its scrollback) is saved.
  private func registerTerminal(_ terminal: TerminalSession) {
    wireTerminal(terminal)
    workspace.terminals.append(terminal)
    window?.invalidateRestorableState()
  }

  private func wireTerminal(_ terminal: TerminalSession) {
    // Capture the id, not the terminal — the terminal owns these closures, so holding it back
    // would be a cycle that outlives its removal.
    let id = terminal.id
    terminal.onTitleChange = { [weak self] in self?.files.refreshTerminalTabs() }
    startTerminalTitleTimerIfNeeded()
    terminal.onExit = { [weak self] in
      self?.workspace.removeTerminal(id: id)
      self?.files.reload()
      self?.window?.invalidateRestorableState()
    }
  }

  /// Turn the terminals decoded from restoration state into live sessions — the scrollback is
  /// carried on the model and replayed above a fresh shell when the desk first shows it.
  private func materializeRestoredTerminals() {
    for pending in workspace.takeRestoredTerminals() {
      guard let session = workspace.session(id: pending.deskID),
        let worktree = workspace.worktree(id: session.worktreeID)
      else { continue }
      // Reopen where the shell was, unless that directory is gone — then fall back to the worktree.
      var isDirectory: ObjCBool = false
      let exists =
        !pending.directory.isEmpty
        && FileManager.default.fileExists(atPath: pending.directory, isDirectory: &isDirectory)
        && isDirectory.boolValue
      let directory = exists ? URL(fileURLWithPath: pending.directory) : nil
      // The history id saved with it is the tab's own id for a terminal made in this window, so
      // the tab comes back under the id it had; an older one's carries on as its history id.
      registerTerminal(
        TerminalSession(
          id: UUID(uuidString: pending.sessionID) ?? UUID(),
          deskID: session.id, cwd: worktree.url, restoredDirectory: directory,
          sessionID: pending.sessionID.isEmpty ? nil : pending.sessionID,
          restoredScrollback: pending.scrollback))
    }
    // No reload here: the restore that calls this reloads once every kind of tab is back, and a
    // reload in the middle adopts each session machine from the disk before its saved tab is in.
  }

  /// File ▸ Close Tab (⌘W). Closes the active tab — an open file (after the unsaved-edit prompt)
  /// or a terminal — and is validated off when the desk is empty.
  @objc func closeTab(_ sender: Any?) {
    files.closeActiveTab()
  }

  /// Edit ▸ Clear Terminal (⌘K). Drops the active terminal's scrollback, as in Terminal.app.
  @objc func clearTerminal(_ sender: Any?) {
    files.clearActiveTerminal()
  }

  /// Edit ▸ Find (⌘F), and Find Next / Previous / Use Selection, which ride the same selector
  /// with the action in the item's tag. Which column it means is where the focus is — the rule
  /// ⌃⌘M already follows for the column it maximizes — so ⌘F finds in whatever is being read
  /// rather than always in the desk, which is what left the conversation with no find at all.
  @objc func find(_ sender: Any?) {
    switch findTargetForFocus {
    case .session: running.performFind(sender)
    case .desk: files.findInActiveSurface(sender)
    }
  }

  /// Which column ⌘F means. The focus decides, through `maximizeTargetForFocus` — but where that
  /// column has nothing to search and the other one has, the other one takes it: with only one
  /// searchable column there is no ambiguity for the focus to settle, and a dead key beside a
  /// readable conversation is the worse answer.
  private var findTargetForFocus: MaximizedColumn {
    let preferred = maximizeTargetForFocus
    if preferred == .session, canFindInSession { return .session }
    if preferred == .desk, files.canFind { return .desk }
    return canFindInSession ? .session : .desk
  }

  /// Whether there is a conversation on screen to search.
  private var canFindInSession: Bool { workspace.selectedSession != nil }

  /// View ▸ Back / Forward (⌘[ / ⌘]). The web tab's history, the keys Safari and Apple's own
  /// shortcut list use — not ⌘←/→, which Safari leaves to the responder chain so a text field on
  /// the page keeps them as caret motion; a menu key would take them first and break that. Both
  /// validate off unless a web tab is showing with somewhere to go.
  @objc func browserGoBack(_ sender: Any?) {
    files.browserGoBack()
  }

  @objc func browserGoForward(_ sender: Any?) {
    files.browserGoForward()
  }

  /// View ▸ Reload (⌘R) and Open Location (⌘L), aimed the same way: at the web tab the desk is
  /// showing. Reload is the one manual re-read on the desk — a file tab, the tree and the history
  /// are re-read by the batch FSEvents hands them — and Open Location is the address field under
  /// a key, which a tab opened from the transcript rather than typed into has no other way to.
  @objc func browserReload(_ sender: Any?) {
    files.browserReload()
  }

  @objc func browserFocusAddress(_ sender: Any?) {
    files.browserFocusAddress()
  }

  /// View ▸ Zoom In / Zoom Out / Actual Size (⌘+ / ⌘− / ⌘0), the keys this menu has been holding
  /// since the desk's plain ⌘T became a browser tab. Never the window's zoom. Which surface they
  /// mean is the tab the desk is showing — a web tab's page, an image's magnification (for which
  /// Actual Size is not a figure of speech but the rung where one image pixel covers one device
  /// pixel), or the text size of the source or the terminal, one for every tab of its kind.
  @objc func zoomIn(_ sender: Any?) {
    files.zoom(by: 1)
  }

  @objc func zoomOut(_ sender: Any?) {
    files.zoom(by: -1)
  }

  @objc func actualSize(_ sender: Any?) {
    files.resetZoom()
  }

  /// Edit ▸ Go to File… (⌘P). The files panel, shown if hidden, its filter focused.
  @objc func goToFile(_ sender: Any?) {
    revealFilesPanel()
    files.focusFilter()
  }

  /// Edit ▸ Go to Session… (⌘⇧P). The rail, shown if hidden, its filter focused — the pair of
  /// ⌘P, and the same bargain: each item names what typing in the field does, and what ⏎
  /// escalates to is the field's own gesture, said by the hint under it.
  @objc func goToSession(_ sender: Any?) {
    revealRail()
    rail.focusFilter()
  }

  /// View ▸ Files (⌘⇧E), and the toolbar's trailing toggle. Show or hide the files panel on the
  /// desk's trailing edge.
  @objc func toggleFilesPanel(_ sender: Any?) {
    forgetMaximizedLayout()
    setFilesPanelCollapsed(!filesPanelItem.isCollapsed)
  }

  /// View ▸ History (⌘⇧L). Fold the panel's History section away, or bring it back — revealing
  /// the panel first if it is hidden, since a fold inside a hidden column would do nothing
  /// visible.
  @objc func toggleHistorySection(_ sender: Any?) {
    // Asked for from a hidden panel, this is a request to see the history — reveal the column and
    // unfold the section, rather than folding something nobody can see.
    if filesPanelItem.isCollapsed {
      files.expandHistorySection()
      setFilesPanelCollapsed(false)
    } else {
      files.toggleHistorySection()
    }
    recordColumnFolds()
    updateFilesToolbarItem()
  }

  /// Collapse or reveal the panel, repainting its toolbar row as the column settles rather than
  /// as the click lands (see `updateFilesToolbarItem`). The completion handler is the backstop:
  /// the divider notifications that drive the row stop arriving once the slide ends, and the
  /// last one can land a fraction short of the final width.
  private func setFilesPanelCollapsed(_ collapsed: Bool) {
    isRevealingFilesPanel = !collapsed
    foldColumns {
      filesPanelItem.animator().isCollapsed = collapsed
    } completion: { [weak self] in
      guard let self else { return }
      self.isRevealingFilesPanel = false
      self.updateFilesToolbarItem()
    }
    recordColumnFolds()
    updateFilesToolbarItem()
  }

  /// Set while the panel is sliding open, so its toolbar row waits for the column. See
  /// `updateFilesToolbarItem`.
  private var isRevealingFilesPanel = false

  /// Which column the window has given itself to. The desk's tab and the rail's conversation are
  /// the same act — one column takes the window, everything that can fold does — so they share
  /// the memento, the menu item and the rules that end the mode.
  enum MaximizedColumn { case session, desk }

  /// The column being shown alone and what was collapsed when it took the window, so leaving the
  /// mode puts back exactly what was showing — a rail already hidden stays hidden. Nil means not
  /// maximized. Deliberately not saved with the window: a restored window opening with no rail
  /// and no transcript reads as a broken one, and the mode is a thing you are doing, not a thing
  /// the workspace is.
  ///
  /// The desk is not in it. Nothing folds the desk by hand, so what it was before the mode is
  /// only whether it had tabs, and that is asked again on the way out rather than remembered —
  /// a tab that arrived while the conversation had the window (an agent's `browser_open`, a
  /// terminal's `$EDITOR`) would otherwise come back folded inside a desk with no way to it.
  private var maximized: (column: MaximizedColumn, rail: Bool, running: Bool, panel: Bool)?

  /// Whether the selected worktree's strip is empty — the one thing outside the mode that folds
  /// the desk.
  private var isDeskEmpty: Bool { files.tabCount == 0 }

  /// An empty desk gives its width to the conversation; the first tab takes it back. Derived,
  /// never stored: the fold is whatever the mode and the strip say it is right now, so nothing
  /// remembered can disagree with the tabs. While a column has the window the mode decides
  /// alone, and leaving it asks this same question. Not before the columns are arranged, either
  /// — the saved widths are set against an unfolded desk, and the arrangement folds it after.
  private func updateDeskFold(animated: Bool = true) {
    guard hasArrangedColumns, maximized == nil else { return }
    let collapsed = isDeskEmpty
    guard deskItem.isCollapsed != collapsed else { return }
    if animated {
      foldColumns { deskItem.animator().isCollapsed = collapsed }
    } else {
      deskItem.isCollapsed = collapsed
    }
  }

  /// Which columns are on screen, read off the split items rather than off the screen: a fold
  /// is what this mode is made of, and asserting one otherwise means measuring pixels.
  var showingColumns: (rail: Bool, session: Bool, desk: Bool, panel: Bool) {
    (
      !railItem.isCollapsed, !runningItem.isCollapsed, !deskItem.isCollapsed,
      !filesPanelItem.isCollapsed
    )
  }

  var maximizedColumn: MaximizedColumn? { maximized?.column }
  var isDeskMaximized: Bool { maximized?.column == .desk }
  var isSessionMaximized: Bool { maximized?.column == .session }

  /// Put the keyboard in the conversation — the dive a session's rail row makes on Return or a
  /// double-click, and what says "the focus is in this column" to anything that reads it
  /// (⌃⌘M does).
  func focusComposer() {
    running.focusInput()
  }

  /// View ▸ Maximize Tab / Maximize Session (⌃⌘M), the tab menu's item, and the double-click
  /// each column carries on the strip that names what it is showing: give that column the whole
  /// window, or put the others back.
  @objc func toggleMaximize(_ sender: Any?) {
    setMaximized(maximized == nil ? maximizeTargetForFocus : nil)
  }

  /// Which column ⌃⌘M means, read off where the focus is: an edge column maximizes the column
  /// it feeds — the rail's detail is the conversation, the files panel's is a tab — and the two
  /// middle columns maximize themselves. Focus nowhere in the columns (the toolbar's fields, or
  /// a window nobody has clicked in yet) falls to the desk, which is where the key started —
  /// unless the desk is empty and folded, when the conversation is the column on screen.
  private var maximizeTargetForFocus: MaximizedColumn {
    var view = window?.firstResponder as? NSView
    while let current = view {
      if current === running.view || current === rail.view { return .session }
      if current === files.desk.view || current === files.panel.view { return .desk }
      view = current.superview
    }
    return isDeskEmpty ? .session : .desk
  }

  /// Fold everything but one column away, or unfold it. Everything that can collapse does —
  /// because what is being asked for is the one tab, or the one conversation, and nothing else;
  /// what stays is that column's own header strip, since it is the way back. Asking for the other
  /// column while one is already showing alone keeps the layout the first one was entered from,
  /// which is the arrangement the way back has to lead to.
  private func setMaximized(_ column: MaximizedColumn?) {
    guard maximized?.column != column else { return }
    // An empty desk has nothing to give the window to — the menu item already says so.
    if column == .desk, isDeskEmpty { return }
    let before =
      maximized.map { ($0.rail, $0.running, $0.panel) }
      ?? (railItem.isCollapsed, runningItem.isCollapsed, filesPanelItem.isCollapsed)
    if let column {
      maximized = (column, before.0, before.1, before.2)
      setColumnsCollapsed(
        rail: true, running: column != .session, desk: column != .desk, panel: true)
    } else {
      maximized = nil
      setColumnsCollapsed(
        rail: before.0, running: before.1, desk: hasArrangedColumns && isDeskEmpty,
        panel: before.2)
    }
    files.isDeskMaximized = isDeskMaximized
    running.isMaximized = isSessionMaximized
  }

  /// End the mode because a column is being arranged by hand. The column the act is about to
  /// move is the caller's and is left alone — putting it back is exactly what the memento must
  /// not do here. What is put back is the pair the mode folded that nothing else can unfold: the
  /// transcript and the desk have no toggle of their own, so a mode dropped in place would leave
  /// whichever of them it had folded with no way back. The transcript returns to what it was
  /// before the mode; the desk to what its strip says now.
  private func forgetMaximizedLayout() {
    guard let before = maximized else { return }
    maximized = nil
    files.isDeskMaximized = false
    running.isMaximized = false
    let desk = hasArrangedColumns && isDeskEmpty
    guard runningItem.isCollapsed != before.running || deskItem.isCollapsed != desk
    else { return }
    foldColumns {
      runningItem.animator().isCollapsed = before.running
      deskItem.animator().isCollapsed = desk
    }
  }

  /// The four columns in one animation, so the maximized one grows and shrinks as a single move
  /// rather than as several that happen to overlap. The toolbar rows are repainted as the columns
  /// settle, for the reason `setFilesPanelCollapsed` gives.
  private func setColumnsCollapsed(rail: Bool, running: Bool, desk: Bool, panel: Bool) {
    isRevealingFilesPanel = !panel
    foldColumns {
      railItem.animator().isCollapsed = rail
      runningItem.animator().isCollapsed = running
      deskItem.animator().isCollapsed = desk
      filesPanelItem.animator().isCollapsed = panel
    } completion: { [weak self] in
      guard let self else { return }
      self.isRevealingFilesPanel = false
      self.updateRailToolbarItem()
      self.updateFilesToolbarItem()
    }
    updateRailToolbarItem()
    updateFilesToolbarItem()
  }

  /// Every fold of the window's columns, so they all run alike: AppKit's slide, or none under
  /// Reduce Motion (`runLayoutChange`). The transcript's wrap is held for the length of the slide
  /// and re-wrapped once where it lands (`ReadingView.holdWrap`) — whichever column is moving,
  /// since the outer split hands the rail's width to the pair holding the transcript too. With
  /// no slide there is no in-between to skip, so nothing is held.
  private func foldColumns(_ changes: () -> Void, completion: (() -> Void)? = nil) {
    let holds = !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    if holds { running.holdTranscriptWrap() }
    NSAnimationContext.runLayoutChange(changes) { [weak self] in
      if holds { self?.running.releaseTranscriptWrap() }
      completion?()
    }
  }

  /// The toolbar's ± — scope the panel's tree and its content search to the worktree's changed
  /// files. The panel keeps the state; this only asks it to flip and repaints the item.
  @objc func toggleFilesScope(_ sender: Any?) {
    files.panel.toggleChangedOnlyScope()
    updateFilesToolbarItem()
  }

  /// Whether the panel's column is showing — the toggle's state, and what ⌘P has to fix before
  /// it can put the focus in a field nobody can see.
  var isFilesPanelVisible: Bool { !filesPanelItem.isCollapsed }

  /// Unfold the rail if it is folded, so ⌘⇧P has a field to land in — the pair of
  /// `revealFilesPanel`, and it ends the maximized mode for the same reason.
  private func revealRail() {
    forgetMaximizedLayout()
    guard railItem.isCollapsed else { return }
    foldColumns { railItem.animator().isCollapsed = false }
    recordColumnFolds()
    DispatchQueue.main.async { [weak self] in self?.updateRailToolbarItem() }
  }

  private func revealFilesPanel() {
    // Asking for a column by name is arranging one by hand, the same as the toggle — so the mode
    // ends here too, or restoring would close the panel ⌘P had just opened.
    forgetMaximizedLayout()
    if filesPanelItem.isCollapsed { setFilesPanelCollapsed(false) }
  }

  /// Window ▸ Select Next/Previous Tab (⌃⇥ / ⌃⇧⇥). Cycles the desk's file, browser and
  /// terminal tabs.
  @objc func selectNextTab(_ sender: Any?) {
    files.selectNextTab()
  }

  @objc func selectPreviousTab(_ sender: Any?) {
    files.selectPreviousTab()
  }

  /// ⌃⇥ / ⌃⇧⇥ from wherever the focus is. The Window menu carries both items — that is where a
  /// person looks a shortcut up — but the menu is not what matches the keystroke, because it
  /// never gets the chance: AppKit walks the key window's *views* with `performKeyEquivalent`
  /// before it offers the event to the main menu, and WKWebView answers yes to a key event while
  /// it is first responder (Tab is the web's own focus key), so ⌃⇥ was dead in exactly the tab a
  /// browser tab is. ⌃⇧⇥ was dead in all of them: macOS delivers Shift-Tab as NSBackTabCharacter
  /// (0x19), which a `"\t"` key equivalent cannot match — and AppKit compares the *next* item's
  /// mask loosely enough that a ⌃⇧⇥ arriving as a plain tab would have gone forward instead.
  /// So the keystroke is claimed by a local key-down monitor, the one hook ahead of both the view
  /// walk and the menu — the same reason the terminal's ⌥←/→ uses one. The items keep their key
  /// equivalents; what those are for now is the label.
  private static let tabCyclingMonitor: Any? = NSEvent.addLocalMonitorForEvents(matching: .keyDown)
  { event in
    guard let controller = event.window?.windowController as? WorkspaceWindowController,
      let delta = tabCycleDelta(for: event), controller.files.hasMultipleTabs
    else { return event }
    // With one tab there is nowhere to go, and the event is handed back rather than swallowed —
    // a page that binds ⌃⇥ itself keeps it until the desk has a second tab to switch to.
    if delta > 0 { controller.selectNextTab(nil) } else { controller.selectPreviousTab(nil) }
    return nil
  }

  /// +1 for ⌃⇥, −1 for ⌃⇧⇥, nil for anything else. Matched on the Tab key's code rather than on
  /// the characters the event carries, since those are the whole reason the menu could not do it:
  /// Shift-Tab arrives as 0x19, not as a shifted `"\t"`. Split out so it can be tested without a
  /// window, the way the terminal's word jump is.
  static func tabCycleDelta(for event: NSEvent) -> Int? {
    guard event.keyCode == 48 else { return nil }  // kVK_Tab
    switch event.modifierFlags.intersection([.command, .control, .option, .shift]) {
    case [.control]: return 1
    case [.control, .shift]: return -1
    default: return nil
    }
  }

  /// Window ▸ Select Tab ▸ Tab N (⌘1…⌘9). The item's tag is N; the strip counts from zero.
  @objc func selectTabAtIndex(_ sender: NSMenuItem) {
    files.selectTab(at: sender.tag - 1)
  }

  /// Bring a session into view across every open window — the target of a tapped notification.
  /// It selects the session and fronts the window that holds it. Activation is the caller's job.
  static func focusSession(id: UUID) {
    for controller in all where controller.workspace.sessions.contains(where: { $0.id == id }) {
      // A maximized column has the rail folded away whichever one it is, and being sent to a
      // session is being sent to the rail as much as to the transcript. The mode ends where the
      // reason for it does.
      controller.setMaximized(nil)
      controller.workspace.selectedWorktreeID =
        controller.workspace.sessions.first { $0.id == id }?.worktreeID
      controller.workspace.selectedSessionID = id
      controller.reload()
      controller.window?.makeKeyAndOrderFront(nil)
      // What the banner was about may be a question, and a question is answered in its card now.
      controller.running.focusPendingQuestion()
      return
    }
  }

  // MARK: - Menu validation

  /// Enablement, plus the state-reflecting titles: a toggle's menu item names the action it
  /// would perform ("Hide Sidebar" while it shows), not both states at once.
  func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
    switch menuItem.action {
    case #selector(newCodexSession(_:)), #selector(newCodexScratchSession(_:)):
      menuItem.toolTip = SessionEngine.codex.unavailableReason
      return menuItem.toolTip == nil
    case #selector(allowPendingApproval(_:)), #selector(denyPendingApproval(_:)):
      return workspace.selectedSession?.pendingApproval != nil
    case #selector(interruptSession(_:)):
      return workspace.selectedSession?.isRunning == true
    case #selector(closeRepository(_:)):
      // A scratch directory is not closed but deleted, with its last session.
      return workspace.selectedWorktreeID.flatMap(workspace.worktree(id:))
        .map { !$0.repository.isScratch } == true
    case #selector(saveFile(_:)):
      return files.hasUnsavedEdit
    case #selector(newTerminal(_:)), #selector(newBrowserTab(_:)),
      #selector(newVirtualMachine(_:)):
      return files.hasDesk
    case #selector(closeTab(_:)):
      return files.hasClosableTab
    case #selector(clearTerminal(_:)):
      return files.hasActiveTerminal
    case #selector(find(_:)):
      return canFindInSession || files.canFind
    case #selector(goBackInSessions(_:)):
      return selectionTarget(-1) != nil
    case #selector(goForwardInSessions(_:)):
      return selectionTarget(1) != nil
    case #selector(browserGoBack(_:)):
      return files.canBrowserGoBack
    case #selector(browserGoForward(_:)):
      return files.canBrowserGoForward
    case #selector(browserReload(_:)), #selector(browserFocusAddress(_:)):
      return files.isShowingWebTab
    case #selector(zoomIn(_:)), #selector(zoomOut(_:)), #selector(actualSize(_:)):
      return files.canZoom
    case #selector(goToFile(_:)):
      return workspace.selectedWorktreeID != nil
    case #selector(goToSession(_:)):
      return true
    case #selector(selectNextTab(_:)), #selector(selectPreviousTab(_:)):
      return files.hasMultipleTabs
    case #selector(selectTabAtIndex(_:)):
      return files.tabCount >= menuItem.tag
    case #selector(toggleMaximize(_:)):
      // Restoring stays available whatever the columns hold, so the way back never disappears.
      // Maximizing names the column the focus says it would take, and an empty one is refused:
      // giving the window to no tab, or to no conversation, shows nothing.
      guard maximized == nil else {
        menuItem.title = "Restore Layout"
        return true
      }
      switch maximizeTargetForFocus {
      case .session:
        menuItem.title = "Maximize Session"
        return workspace.selectedSession != nil
      case .desk:
        menuItem.title = "Maximize Tab"
        return files.hasClosableTab
      }
    case #selector(toggleRail(_:)):
      let collapsed = splitController.splitViewItems.first?.isCollapsed == true
      menuItem.title = collapsed ? "Show Sidebar" : "Hide Sidebar"
      return true
    case #selector(toggleFilesPanel(_:)):
      menuItem.title = isFilesPanelVisible ? "Hide Files" : "Show Files"
      return true
    case #selector(toggleHistorySection(_:)):
      menuItem.title = files.isHistoryVisible ? "Hide History" : "Show History"
      return files.hasHistory
    default:
      return true
    }
  }
}

/// The window's outer split, which is the content view controller and so the first to answer
/// the toolbar's sidebar button (`toggleSidebar:` travels the responder chain). It hands the
/// toggle to the window, which ends the maximized mode and folds the rail the way every other
/// column folds; without one it toggles as AppKit would.
final class WindowSplitViewController: NSSplitViewController {
  var onToggleSidebar: ((Any?) -> Void)?

  override func toggleSidebar(_ sender: Any?) {
    guard let onToggleSidebar else { return super.toggleSidebar(sender) }
    onToggleSidebar(sender)
  }
}

/// Fills a Sort Sessions menu from a window's own state each time it opens — the toolbar's, whose
/// window is fixed, and View ▸ Sort Sessions By, whose window is whichever is in front.
final class RailSortMenuDelegate: NSObject, NSMenuDelegate {
  private let controller: () -> WorkspaceWindowController?
  /// The menu is a pull-down's, whose first item is its face rather than a choice.
  private let pullDown: Bool

  init(pullDown: Bool = false, controller: @escaping () -> WorkspaceWindowController?) {
    self.pullDown = pullDown
    self.controller = controller
  }

  /// The View menu's: the key window's controller, else the front one.
  static let front = RailSortMenuDelegate {
    NSApp.keyWindow?.windowController as? WorkspaceWindowController
      ?? WorkspaceWindowController.all.first
  }

  func menuNeedsUpdate(_ menu: NSMenu) {
    guard let controller = controller() else {
      menu.removeAllItems()
      return
    }
    controller.fillRailSortMenu(menu)
    if pullDown { menu.insertItem(WorkspaceWindowController.sortFaceItem(), at: 0) }
  }
}

// MARK: - Scratch

/// Sessions started with no folder (`Scratch`). Each stands in a directory of its own, held — like
/// any repository — by one window at a time; what makes them Scratch rather than a repository each
/// is that every window lists all of them under one heading. A window lists its own, and the other
/// windows' except the one each of those is showing: a session is on screen in one window at most,
/// since its desk — a page, a machine, a terminal's size — can be drawn in only one. Selecting a
/// row of another window's takes it over, by the transfer a repository dragged between windows
/// takes, so its engine and its tabs come along running.
extension WorkspaceWindowController {
  /// The other windows' scratch sessions for this window's Scratch heading, less what taking one
  /// would pull out from under the window showing it, and whether each is archived — a fact its
  /// own window's notes hold.
  ///
  /// What goes with the session on screen there: every session in its directory — a fork, a side
  /// session started in the starter's checkout — since a directory changes windows whole, and the
  /// side sessions under it, which the rail draws under it. Both, until neither adds any.
  func scratchElsewhere() -> [(entry: Workspace.RailEntry, archived: Bool)] {
    Self.all.filter { $0 !== self }.flatMap { other -> [(Workspace.RailEntry, Bool)] in
      let workspace = other.workspace
      let entries = workspace.scratchEntries
      // What the window shows, not only what was picked: with no session picked in the selected
      // checkout it shows the newest there (`Workspace.selectedSession`).
      let selected = workspace.selectedSession.flatMap { session in
        entries.first { $0.session === session }
      }
      var shown = Set(selected.map { [$0.session.id] } ?? [])
      var directories = Set(selected.map { [$0.worktree.id] } ?? [])
      var grew = !shown.isEmpty
      while grew {
        grew = false
        for entry in entries where !shown.contains(entry.session.id) {
          let sharesDirectory = directories.contains(entry.worktree.id)
          let isUnder =
            entry.session.origin.map { !$0.detached && shown.contains($0.parentID) } == true
          guard sharesDirectory || isUnder else { continue }
          shown.insert(entry.session.id)
          directories.insert(entry.worktree.id)
          grew = true
        }
      }
      return entries.filter { !shown.contains($0.session.id) }
        .map { ($0, workspace.isArchived($0.session)) }
    }
  }

  /// The window holding a session, when it is not this one.
  private func windowHolding(_ session: AgentSession) -> WorkspaceWindowController? {
    Self.all.first { $0 !== self && $0.workspace.session(id: session.id) === session }
  }

  /// Bring another window's scratch session here, with its engine, its terminals and its tabs, and
  /// say whether it is here now.
  @discardableResult
  func takeScratchSession(_ session: AgentSession) -> Bool {
    guard workspace.session(id: session.id) == nil else { return true }
    guard let holder = windowHolding(session),
      let repository = holder.workspace.worktree(id: session.worktreeID)?.repository,
      repository.isScratch
    else { return false }
    return adoptRepository(
      repository.id, from: holder.workspace, at: .topLevel(0), selecting: false)
  }

  /// File ▸ New Scratch Session, and the Scratch heading's `+`: a session in a new, empty
  /// directory of its own.
  @objc func newScratchSession(_ sender: Any?) { newScratchSession(engine: .claude) }

  @objc func newCodexScratchSession(_ sender: Any?) { newScratchSession(engine: .codex) }

  private func newScratchSession(engine: SessionEngine) {
    guard engine.unavailableReason == nil else { return }
    let worktree: Worktree
    do {
      worktree = try workspace.makeScratch()
    } catch {
      let alert = NSAlert()
      alert.messageText = "A scratch session could not be started"
      alert.informativeText = error.localizedDescription
      alert.runModal()
      return
    }
    // Made from the menu, it must not land under a folded heading.
    workspace.collapsedRepositories.remove(Scratch.railID)
    makeSession(in: worktree, engine: engine)
  }

  /// Every window's rail lists every window's scratch sessions, so a change in one window's — a
  /// row's state, which one it is showing, one leaving it — is redrawn in the others. Only their
  /// rails: nothing else of theirs moved.
  func redrawScratchElsewhere() {
    for other in Self.all where other !== self { other.rail.reload() }
  }

  /// A window closing hands its scratch sessions to another window still open, running, rather
  /// than stopping them: they were on every window's rail, not this one's alone. With no window
  /// left they stop with it, and the next window to open picks them up (`adoptUnheldScratch`).
  fileprivate func handOverScratch() {
    guard let heir = Self.all.first(where: { $0 !== self }) else { return }
    var handed = false
    for repository in workspace.repositories where repository.isScratch {
      handed =
        heir.adoptRepository(repository.id, from: workspace, at: .topLevel(0), selecting: false)
        || handed
    }
    // The transfer redraws only the window it left. One this window was showing was not on the
    // heir's rail, and with nothing else there under Scratch, nothing else would draw it.
    if handed { heir.reload() }
  }

  /// Whether another window will take this one's scratch sessions when it closes.
  fileprivate var handsOverScratch: Bool { Self.all.contains { $0 !== self } }

  /// Put every scratch directory with a conversation in it on some window, and remove the ones left
  /// with nothing in them at all. Run at launch, once restoration is over, and when a window opens
  /// later: a window that closed last, or failed to come back, took its scratch sessions off every
  /// rail with it, and they are still on disk. A directory a window holds with nothing in it — a
  /// session made and never sent, restored without one — leaves that window too.
  static func adoptUnheldScratch(into window: WorkspaceWindowController? = nil) {
    guard let target = window ?? (NSApp.keyWindow?.windowController as? Self) ?? all.first else {
      return
    }
    for controller in all {
      let empty = controller.workspace.repositories.filter { repository in
        repository.isScratch
          && !controller.workspace.sessions.contains { session in
            repository.worktrees.contains { $0.id == session.worktreeID }
          }
      }
      for repository in empty {
        // Not while a tab holds an unsaved edit to one of its files — left there when its last
        // session moved out — since taking the directory out would drop the edit unasked.
        if controller.files.desk.hasUnsavedEdit(inWorktrees: Set(repository.worktrees.map(\.id))) {
          continue
        }
        // Removed only when there is nothing in it; files made before a first message stay on
        // disk, out of the window — the rule for a directory nobody holds, below.
        if repository.worktrees.allSatisfy({ Scratch.isEmpty($0.url) }) {
          controller.workspace.retireScratch(repository)
        } else if !repository.worktrees.contains(where: { Scratch.hasTranscripts($0.url) }) {
          controller.workspace.dropRepository(repository)
        } else {
          continue
        }
        controller.reload()
      }
    }
    var adopted = false
    // Not one a deleted session's engine is still leaving: that transcript is on its way out, and
    // the directory with it (`Workspace.finishScratchDeletion`).
    for url in Scratch.directories()
    where !Scratch.isBeingDeleted(url)
      && !all.contains(where: { controller in
        controller.workspace.repositories.contains { $0.id == url.standardizedFileURL.path }
      })
    {
      if Scratch.hasTranscripts(url) {
        target.workspace.addWorktree(url)
        adopted = true
      } else if Scratch.isEmpty(url) {
        Scratch.remove(url)
      }
    }
    guard adopted else { return }
    target.workspace.discoverSessions()
    target.reload()
  }

  /// The `scratch` verb's reading and driving, for automated checks: nothing reports the Scratch
  /// heading as drawn (`SessionRailViewController.scratchRowsForScripting`); `new` starts a scratch
  /// session here and answers its id; `select <id>` picks a row as a click on it does, taking it
  /// over when another window holds it.
  func scratchForScripting(_ request: String) -> Result<String, ScratchScriptingError> {
    let words = request.split(separator: " ", maxSplits: 1).map(String.init)
    switch words.first {
    case nil:
      return .success(rail.scratchRowsForScripting.joined(separator: "\n"))
    case "new":
      guard let engine = SessionEngine(rawValue: words.count > 1 ? words[1] : "claude") else {
        return .failure(.init("Expected claude or codex."))
      }
      if let reason = engine.unavailableReason { return .failure(.init(reason)) }
      newScratchSession(engine: engine)
      guard let session = workspace.selectedSession,
        workspace.worktree(id: session.worktreeID)?.repository.isScratch == true
      else { return .failure(.init("no scratch session was made")) }
      return .success(session.id.uuidString)
    case "select":
      guard words.count == 2, let id = UUID(uuidString: words[1]) else {
        return .failure(.init("select takes a session id"))
      }
      let session =
        workspace.session(id: id)
        ?? scratchElsewhere().map(\.entry.session).first { $0.id == id }
      guard let session else { return .failure(.init("no scratch row for \(id)")) }
      guard takeScratchSession(session) else { return .failure(.init("could not take it")) }
      // What the rail's click does next (`onSelectSession`), resuming a detached one included.
      workspace.selectedWorktreeID = session.worktreeID
      workspace.selectedSessionID = session.id
      resumeSelectedSessionIfNeeded()
      reload()
      return .success(session.id.uuidString)
    default:
      return .failure(.init("unknown request \(request)"))
    }
  }

  struct ScratchScriptingError: Error {
    let message: String
    init(_ message: String) { self.message = message }
  }
}
