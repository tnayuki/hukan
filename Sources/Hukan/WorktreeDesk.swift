import AppKit
import WebKit

/// The tab strip's clip. A trackpad already scrolls it sideways, but a wheel reports only a
/// vertical delta and would leave the strip reachable by ⌃⇥ and ⌘1…⌘9 and by nothing a hand does
/// — so a vertical scroll with no horizontal component of its own is spent horizontally here.
/// A wheel notch is a line count rather than a distance, hence the step.
private final class TabStripScrollView: NSScrollView {
  override func scrollWheel(with event: NSEvent) {
    guard event.scrollingDeltaX == 0, event.scrollingDeltaY != 0, let document = documentView
    else { return super.scrollWheel(with: event) }
    let overflow = document.frame.width - contentView.bounds.width
    guard overflow > 0 else { return }
    let step = event.hasPreciseScrollingDeltas ? event.scrollingDeltaY : event.scrollingDeltaY * 16
    var origin = contentView.bounds.origin
    origin.x = min(max(0, origin.x - step), overflow)
    contentView.setBoundsOrigin(origin)
    reflectScrolledClipView(contentView)
  }
}

/// The strip's row of tabs, and where a dragged one is dropped. The stack lays the tabs out; this
/// adds the half of a reorder that happens over the row — reading the gap the pointer is over,
/// marking it, and scrolling the strip when the pointer reaches an edge, since a strip that
/// overflows is walked and a drop past its edge has to be reachable too. What a drop *means* is
/// the desk's (`onMove`): the strip counts gaps, the desk owns the order.
final class TabStrip: NSStackView {
  /// The one type a tab drags as: its index in the strip. Nothing outside this window reads it,
  /// and the drag is refused outside the app (see `TabLabelButton`).
  static let tabType = NSPasteboard.PasteboardType("dev.tnayuki.hukan.desk-tab")

  /// The tab views in strip order — the arranged views less the rules between them and the
  /// spacer after — handed over with each rebuild.
  var tabViews: [NSView] = []
  /// A tab at `from` was dropped into the gap at `to`, counted in tabs from the leading edge.
  var onMove: ((_ from: Int, _ to: Int) -> Void)?

  /// The mark in the gap a drop would land in: a bar the accent colour, the height of a tab.
  private let indicator = LayerSurface()

  init() {
    super.init(frame: .zero)
    registerForDraggedTypes([Self.tabType])
    indicator.wantsLayer = true
    indicator.paintLayer = { $0.backgroundColor = NSColor.controlAccentColor.cgColor }
    indicator.layer?.cornerRadius = 1
    // Over the tabs, which are re-added above it on every rebuild.
    indicator.layer?.zPosition = 1
    indicator.isHidden = true
    addSubview(indicator)
  }

  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  /// The gap a drop at `point` (in the strip's coordinates) lands in: after every tab whose
  /// middle the pointer has passed, so a tab is displaced once the pointer is over its far half.
  func dropIndex(at point: NSPoint) -> Int {
    tabViews.filter { $0.frame.midX < point.x }.count
  }

  private func sourceIndex(_ info: NSDraggingInfo) -> Int? {
    info.draggingPasteboard.string(forType: Self.tabType).flatMap(Int.init)
  }

  override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
    draggingUpdated(sender)
  }

  override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
    guard let from = sourceIndex(sender) else { return [] }
    let point = convert(sender.draggingLocation, from: nil)
    scrollTowardEdge(point)
    let to = dropIndex(at: point)
    // A tab held over its own gap moves nothing, and the strip says so by marking nothing.
    guard to != from, to != from + 1, !tabViews.isEmpty else {
      indicator.isHidden = true
      return .move
    }
    let x =
      to < tabViews.count
      ? tabViews[to].frame.minX - 3 : tabViews[tabViews.count - 1].frame.maxX + 1
    let reference = tabViews[min(to, tabViews.count - 1)].frame
    indicator.frame = NSRect(x: x, y: reference.minY, width: 2, height: reference.height)
    indicator.isHidden = false
    return .move
  }

  override func draggingExited(_ sender: NSDraggingInfo?) {
    indicator.isHidden = true
  }

  override func draggingEnded(_ sender: NSDraggingInfo) {
    indicator.isHidden = true
  }

  override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
    indicator.isHidden = true
    guard let from = sourceIndex(sender) else { return false }
    let to = dropIndex(at: convert(sender.draggingLocation, from: nil))
    if to != from, to != from + 1 { onMove?(from, to) }
    return true
  }

  /// Nudge the strip along when the pointer is held near either end of the clip — AppKit sends
  /// `draggingUpdated` periodically while the pointer rests, so holding a tab at the edge walks
  /// the strip rather than needing the pointer to keep moving.
  private func scrollTowardEdge(_ point: NSPoint) {
    guard let scroll = enclosingScrollView else { return }
    let clip = scroll.contentView
    let visible = clip.bounds
    var origin = visible.origin
    if point.x < visible.minX + 24 {
      origin.x = max(0, origin.x - 8)
    } else if point.x > visible.maxX - 24 {
      origin.x = min(max(0, frame.width - visible.width), origin.x + 8)
    }
    guard origin != visible.origin else { return }
    clip.setBoundsOrigin(origin)
    scroll.reflectScrolledClipView(clip)
  }
}

/// A tab's label, and the handle a tab is dragged by. An `NSButton` tracks its own click from
/// the press to the release, so to be dragged as well it has to be handed the mouse first: a
/// press that moves is a drag of the tab, and one that does not is the click it always was —
/// delivered on the release, where `NSApp.currentEvent` still carries the click count the
/// double-click rule reads. The ✕ beside it keeps its own click and is not a handle.
private final class TabLabelButton: NSButton, NSDraggingSource {
  /// The whole tab, which is what the drag image shows — the label alone, lifted off, would
  /// leave the ✕ and the background behind.
  weak var tabView: NSView?

  override func mouseDown(with event: NSEvent) {
    guard let window else { return }
    var dragged = false
    window.trackEvents(
      matching: [.leftMouseDragged, .leftMouseUp], timeout: NSEvent.foreverDuration,
      mode: .eventTracking
    ) { next, stop in
      guard let next else {
        stop.pointee = true
        return
      }
      switch next.type {
      case .leftMouseUp:
        stop.pointee = true
      case .leftMouseDragged:
        let travel =
          abs(next.locationInWindow.x - event.locationInWindow.x)
          + abs(next.locationInWindow.y - event.locationInWindow.y)
        if travel > 4 {
          dragged = true
          stop.pointee = true
        }
      default:
        break
      }
    }
    if dragged {
      beginDrag(with: event)
    } else {
      performClick(nil)
    }
  }

  private func beginDrag(with event: NSEvent) {
    guard let tabView else { return }
    let item = NSPasteboardItem()
    item.setString(String(tag), forType: TabStrip.tabType)
    let dragging = NSDraggingItem(pasteboardWriter: item)
    dragging.setDraggingFrame(
      convert(tabView.bounds, from: tabView), contents: snapshot(of: tabView))
    let session = beginDraggingSession(with: [dragging], event: event, source: self)
    session.animatesToStartingPositionsOnCancelOrFail = true
  }

  private func snapshot(of view: NSView) -> NSImage? {
    guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return nil }
    view.cacheDisplay(in: view.bounds, to: rep)
    let image = NSImage(size: view.bounds.size)
    image.addRepresentation(rep)
    return image
  }

  /// A move, and only inside the app: a tab dropped on the desktop is not a file, so outside
  /// the window the drag has nothing to be and snaps back.
  func draggingSession(
    _ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext
  ) -> NSDragOperation {
    context == .withinApplication ? .move : []
  }

  func ignoreModifierKeys(for session: NSDraggingSession) -> Bool { true }
}

/// What a file tab keeps across a relaunch: the desk it stands on, then its worktree and the path
/// relative to it. That pair *is* a buffer's identity, so with the desk it is the whole of the
/// tab. Nothing of the text rides along — an unsaved edit is answered for before the window goes
/// (see `confirmClosingWindow`), so the tab comes back on the file as it stands on disk.
struct FileTabState: Equatable {
  var deskID: UUID
  var worktreeID: UUID
  var path: String
  /// The file's preview rather than its source — a second tab on the same buffer, so it is part
  /// of what the tab is and comes back as what it was.
  var rendered = false
}

/// What a commit tab keeps: the oid, and the desk it stands on. The oid is the tab's identity — a
/// commit belongs to the repository, not the worktree — so it is read through whichever worktree
/// the desk's session is in.
struct CommitTabState: Equatable {
  var deskID: UUID
  var oid: String
}

/// The right column's content area: one session's open files, web tabs and terminals, side by side
/// as tabs. Each navigates inside itself — a file by its find bar, a browser by its address bar, a
/// terminal by its prompt; getting *to* a file is the files panel beside this, and getting to
/// another task is the rail. Browsers and terminals arrive by ⌘T / ⌃⌘T or the strip's `+`. The
/// strip shows only when there is something to switch between.
///
/// A desk is a session's, not a worktree's: an agent moves its session between worktrees
/// (`EnterWorktree`), and a desk keyed by worktree left the tabs behind and swapped the desk out
/// from under a selection that had not moved. So a file tab remembers its path and the worktree
/// whose buffer it shows, and follows its session into the next checkout (`sessionMoved`). Open
/// files and browsers are the desk's own state, kept per session so switching sessions swaps the
/// whole set; terminals it only renders — the window controller owns their creation and removal
/// over `Workspace.terminals`. The strip's order is the desk's too, whatever kind a tab is: a new
/// tab takes the end, a drag puts it wherever it was dropped, and closing the active one lands on
/// the neighbour to its right.

final class WorktreeDeskViewController: NSViewController {
  var workspace: Workspace?
  /// ⌃⌘T or the strip's `+` asks the controller to make a terminal in the selected worktree; it
  /// appends the model, then calls `open(terminalID:)` back.
  var onNewTerminal: (() -> Void)?
  /// ⌘T or the strip's `+` asked for a web tab in the selected worktree.
  var onNewBrowser: (() -> Void)?
  /// A file tab wrote itself back to disk, naming its worktree and the path in it — the column
  /// re-asks git about that file so the change shows in the diffstat.
  var onFileSaved: ((UUID, String) -> Void)?
  /// A file tab left the desk — closed, or its file deleted under it. What the `edit … waiting`
  /// verb listens for: the path is the tab's identity, so a waiter keyed on it can resume.
  var onFileTabClosed: ((UUID, String) -> Void)?
  /// A file tab's identity moved with a rename, so a waiter keyed on the old path follows it.
  var onFileTabRenamed: ((_ worktreeID: UUID, _ from: String, _ to: String) -> Void)?
  /// Ask the window for the whole width, or to put the other columns back. The desk is a column
  /// and the columns are the window's, so maximizing is asked for here, never done here.
  var onSetMaximized: ((Bool) -> Void)?
  /// The strip was rebuilt, which every act that opens or closes a tab — and every switch of
  /// worktree — ends in. The window reads `tabCount` off it, since an empty desk gives its width
  /// to the conversation.
  var onTabsChanged: (() -> Void)?

  /// Whether the window is showing the desk alone right now. The window controller sets it once
  /// the columns have moved, and the strip reads it back: the tab menu says Maximize or Restore,
  /// and a double-click knows which way it is toggling.
  var isMaximized = false {
    didSet {
      guard isMaximized != oldValue, isViewLoaded else { return }
      rebuildTabBar()
    }
  }

  /// One open file: its own content view controller, so each tab keeps its scroll, mode and
  /// unsaved edit. Identity is the worktree and the relative path — the buffer's.
  private final class FileTab {
    let id = UUID()
    /// The worktree whose buffer the tab shows. Its session's, nearly always, and moved along with
    /// it; another worktree's only for a file handed in from outside while no session stood there,
    /// or an unsaved edit its session walked away from (see `sessionMoved`).
    var worktreeID: UUID
    /// Mutable so a preview tab can be repointed at another file in place, reusing the one slot
    /// rather than spawning a tab per click.
    var path: String
    /// A preview tab — opened by a single click, shown in italic, and replaced by the next
    /// single-clicked file. Cleared (pinned) by a double-click or the first edit, after which it
    /// stays like any other tab. Mirrors VS Code's preview tab.
    var isPreview: Bool
    /// A restored tab nobody has looked at yet: the path is known, but the file is unread and the
    /// pane unbuilt until the tab is shown. See `realize`.
    var isPending = false
    /// A Markdown file's preview: read-only, drawn as a document, following the source tab's
    /// buffer while one is open. Same path, different tab — so a tab is found by the pair.
    let isRendered: Bool
    let content: FileContentViewController
    init(worktreeID: UUID, path: String, isPreview: Bool, rendered: Bool = false) {
      self.worktreeID = worktreeID
      self.path = path
      self.isPreview = isPreview
      self.isRendered = rendered
      content = FileContentViewController(rendered: rendered)
    }
  }

  /// Whether a path is Markdown — what decides that a file tab offers a preview at all.
  static func isMarkdown(_ path: String) -> Bool {
    ["md", "markdown", "mdown", "mkd"].contains((path as NSString).pathExtension.lowercased())
  }

  /// One web tab: its own pane (web view + chrome). Like files, browsers are the desk's state,
  /// kept per session — the task's browser travels with its session.
  private final class BrowserTab {
    let id: UUID
    let pane: BrowserPaneViewController
    init(pane: BrowserPaneViewController, id: UUID = UUID()) {
      self.pane = pane
      self.id = id
    }
  }

  /// A machine on the desk: the session's own copy of a template, run in this process. It is saved
  /// when hukan quits and resumed after — only closing the tab deletes it.
  private final class MachineTab {
    let id: UUID
    let pane: MachinePaneViewController
    init(pane: MachinePaneViewController, id: UUID = UUID()) {
      self.pane = pane
      self.id = id
    }
  }

  /// A pane a mod opened in the session's engine (`ModSurface`): the engine's, not the desk's —
  /// it comes and goes with the roster the engine pushes, and is never saved, since the engine
  /// that drew it is what brings it back.
  private final class ModTab {
    let id = UUID()
    let pane: ModPaneViewController
    init(pane: ModPaneViewController) { self.pane = pane }
  }

  /// A side chat on the session's desk (`AgentSession.sideChatOf`): its own engine, drawn by the
  /// column the session's conversation is. Never saved, since it writes nothing down to come back
  /// to, and closing the tab stops its engine — the conversation goes with it.
  private final class SideChatTab {
    let id = UUID()
    let session: AgentSession
    // A Codex row can switch conversations without changing desks. Keep the
    // source even after the engine consumes the pending fork on startup.
    let sourceThreadID: String?
    let pane: RunningColumnViewController
    init(session: AgentSession) {
      self.session = session
      sourceThreadID = session.codexFork?.threadID
      pane = RunningColumnViewController(sideChat: session)
    }
  }

  /// One open commit: its own read-only pane, kept per session like the rest of the desk. The
  /// oid is the identity — a commit is an object of the repository, not of the worktree, so the
  /// same one opened from two worktrees is the same text; what is per-session is which commits
  /// this task has been reading.
  private final class CommitTab {
    let id = UUID()
    /// The worktree the commit is read through — any of the repository's would do, and this is the
    /// one the session was in when it was opened or last moved to.
    var worktreeID: UUID
    var oid: String
    /// The preview slot, single-clicked from the History section — the file tabs' rule, kept.
    var isPreview: Bool
    /// Unread until looked at, like a restored file tab's — and the tab is where a commit git no
    /// longer has says so, since nothing cheap answers that without reading it.
    var isPending = false
    let content = CommitContentViewController()
    init(worktreeID: UUID, oid: String, isPreview: Bool) {
      self.worktreeID = worktreeID
      self.oid = oid
      self.isPreview = isPreview
    }
  }

  /// Opaque live tabs: their panes and editor buffers are never serialized or closed.
  struct DetachedTabs {
    fileprivate var install: (WorktreeDeskViewController) -> Void
  }

  /// `renaming` installs a desk under another session id than the one it was detached from — a
  /// session whose conversation, and so whose id, changed (`rekeyDesk`).
  func detachTabs(in deskIDs: Set<UUID>, renaming: [UUID: UUID] = [:]) -> DetachedTabs {
    if let deskID, deskIDs.contains(deskID) {
      currentSurfaceView?.removeFromSuperview()
      currentSurfaceView = nil
    }
    var installs: [(WorktreeDeskViewController) -> Void] = []
    for id in deskIDs {
      let files = fileTabsByDesk.removeValue(forKey: id) ?? []
      let browsers = browserTabsByDesk.removeValue(forKey: id) ?? []
      let commits = commitTabsByDesk.removeValue(forKey: id) ?? []
      let machines = machineTabsByDesk.removeValue(forKey: id) ?? []
      let mods = modTabsByDesk.removeValue(forKey: id) ?? []
      let sideChats = sideChatTabsByDesk.removeValue(forKey: id) ?? []
      let order = tabOrderByDesk.removeValue(forKey: id)
      let selected = surfaceByDesk.removeValue(forKey: id)
      let panes: [NSViewController] =
        files.map { $0.content } + browsers.map { $0.pane }
        + commits.map { $0.content } + machines.map { $0.pane } + mods.map { $0.pane }
        + sideChats.map { $0.pane }
      for pane in panes {
        if pane.isViewLoaded { pane.view.removeFromSuperview() }
        pane.removeFromParent()
      }
      let from = id
      let id = renaming[from] ?? from
      // The copy a machine makes records whose it is; a pane renamed keeps saying so.
      for tab in machines { tab.pane.sessionID = id }
      installs.append { desk in
        desk.fileTabsByDesk[id] = files
        desk.browserTabsByDesk[id] = browsers
        desk.commitTabsByDesk[id] = commits
        desk.machineTabsByDesk[id] = machines
        desk.modTabsByDesk[id] = mods
        for tab in mods { desk.wire(tab, in: id) }
        desk.sideChatTabsByDesk[id] = sideChats
        for tab in sideChats { desk.wire(tab, in: id) }
        desk.tabOrderByDesk[id] = order
        desk.surfaceByDesk[id] = selected
        for tab in files { desk.wire(tab, in: id) }
        for tab in browsers { desk.wire(tab, in: id) }
        for tab in commits { desk.addChild(tab.content) }
        for tab in machines { desk.wire(tab, in: id) }
      }
    }
    return DetachedTabs { desk in
      for install in installs { install(desk) }
    }
  }

  func adoptTabs(_ tabs: DetachedTabs) {
    tabs.install(self)
  }

  /// The desk's session is called `new` now, not `old` — a reset gave it another conversation, or
  /// it went back to one (`AgentSession.onConversationChange`). The same tabs, the same order and
  /// the same tab showing, under the new id; every closure that named the desk is wired again,
  /// which is what detaching and installing does. The machines it made are told too, on disk, so
  /// they come back to this desk after a relaunch.
  func rekeyDesk(from old: UUID, to new: UUID) {
    guard old != new else { return }
    let showing = deskID == old
    adoptTabs(detachTabs(in: [old], renaming: [old: new]))
    MachineStore.reassignSessions(from: old, to: new)
    if showing { reload(deskID: new) }
    view.window?.invalidateRestorableState()
  }

  private let tabBar = TabStrip()
  /// The strip's clip. Tabs keep their natural width and run off the edge rather than being
  /// squeezed into slivers, so a desk with a dozen of them is walked rather than read at a
  /// glance — which is what the strip was before: past a handful of tabs every label was
  /// truncated to nothing at once, and the whole row said the same thing about none of them.
  private let tabScroll = TabStripScrollView()
  private let hairline = LayerSurface()
  private let plusButton = NSButton()
  private let container = NSView()
  private let placeholder = NSView()
  private lazy var tabBarHeight = tabScroll.heightAnchor.constraint(equalToConstant: 0)
  /// The session whose desk is on screen — nil when none is selected, and the desk is empty.
  private(set) var deskID: UUID?
  private var fileTabsByDesk: [UUID: [FileTab]] = [:]
  private var browserTabsByDesk: [UUID: [BrowserTab]] = [:]
  private var commitTabsByDesk: [UUID: [CommitTab]] = [:]
  private var machineTabsByDesk: [UUID: [MachineTab]] = [:]
  private var modTabsByDesk: [UUID: [ModTab]] = [:]
  private var sideChatTabsByDesk: [UUID: [SideChatTab]] = [:]
  private var terminals: [TerminalSession] = []
  /// The worktree the desk's session is in now — what a file tab follows to.
  private var deskWorktreeID: UUID? {
    deskID.flatMap { workspace?.session(id: $0)?.worktreeID }
  }
  /// The strip's order per desk: the order the tabs were opened in, then whatever dragging
  /// has made of it. Written back on every rebuild, so a tab it has not met — one just opened —
  /// takes the end of the strip, which is where a browser puts a new tab, and one that has since
  /// closed drops out. Only the web tabs outlive the window, so only their part of it is saved,
  /// and as their relative order (see `restorableBrowserTabs`).
  private var tabOrderByDesk: [UUID: [Surface]] = [:]

  private enum Surface: Hashable {
    case none
    case file(UUID)
    case browser(UUID)
    case terminal(UUID)
    case commit(UUID)
    case machine(UUID)
    case mod(UUID)
    case sideChat(UUID)
  }
  /// Which tab is showing, per desk — so the rail's selection moving away and coming back lands on
  /// the tab that was being read. The view holds every session's tabs at once and only shows one
  /// desk, so a single showing tab was a fact about the view standing in for a fact about each
  /// strip: switching away left `reconcileSurface` nothing to land on, and it fell to the end of
  /// the new strip — which then became what the old one came back to as well. Keyed rather than
  /// saved and restored at the switch, because a desk's tab is also chosen while another is on
  /// screen (a restored selection read before the reload, an agent's tab), and those writes have
  /// to reach the strip they belong to.
  private var surfaceByDesk: [UUID: Surface] = [:]
  private var surface: Surface {
    get { deskID.flatMap { surfaceByDesk[$0] } ?? .none }
    set { if let deskID { surfaceByDesk[deskID] = newValue } }
  }
  /// The strip's label per surface, so a title that changes on its own — a page loading — can be
  /// relabelled without rebuilding the strip.
  private var tabButtons: [Surface: NSButton] = [:]
  /// The selected tab's view in the strip, so it can be scrolled back into sight after a rebuild.
  private weak var selectedTabView: NSView?

  private var fileTabs: [FileTab] { deskID.flatMap { fileTabsByDesk[$0] } ?? [] }
  /// The showing desk's file tabs by path, in strip order — what a test reads to check that a tab
  /// followed a rename or left with a delete. The strip itself is views, and a tab's identity is
  /// its path, so this is the whole of what there is to assert.
  var openFilePaths: [String] { fileTabs.filter { !$0.isRendered }.map(\.path) }
  private var browserTabs: [BrowserTab] { deskID.flatMap { browserTabsByDesk[$0] } ?? [] }
  private var commitTabs: [CommitTab] { deskID.flatMap { commitTabsByDesk[$0] } ?? [] }
  private var machineTabs: [MachineTab] { deskID.flatMap { machineTabsByDesk[$0] } ?? [] }
  private var modTabs: [ModTab] { deskID.flatMap { modTabsByDesk[$0] } ?? [] }
  private var sideChatTabs: [SideChatTab] { deskID.flatMap { sideChatTabsByDesk[$0] } ?? [] }

  /// The commit tab showing right now, when the desk is on one. The scripting surface's handle on
  /// it: a commit tab has no specifier of its own, and checking one by clicking at coordinates is
  /// exactly what the dictionary exists to avoid.
  var selectedCommitTab: CommitContentViewController? {
    guard case .commit(let id) = surface else { return nil }
    return commitTabs.first { $0.id == id }?.content
  }

  /// The file content of the active tab, or nil when a terminal (or nothing) is showing. The
  /// column drives save / diff-toggle / refresh through this.
  var activeFileContent: FileContentViewController? {
    guard case .file(let id) = surface, let tab = fileTabs.first(where: { $0.id == id }) else {
      return nil
    }
    return tab.content
  }

  /// Whether ⌘W has a tab to close — any file or terminal is the active surface.
  var hasClosableTab: Bool { surface != .none }

  /// The terminal showing right now, if the active tab is one — what ⌘K clears.
  var activeTerminal: TerminalSession? {
    guard case .terminal(let id) = surface else { return nil }
    return terminals.first { $0.id == id }
  }

  /// Whether ⌘F has a surface to search in — anything but an empty desk, and anything but an
  /// image, which is the one surface here with no text in it for a find bar to reach.
  var canFind: Bool {
    guard surface != .none else { return false }
    // A machine's screen is pixels from another computer: nothing here can search it.
    if case .machine = surface { return false }
    if case .mod = surface { return false }
    return activeFileContent?.isShowingImage != true
  }

  /// The web tab showing right now, for the browser's own menu items (back / forward). Nil when
  /// the active surface is anything else, which is what disables them.
  private var activeBrowserPane: BrowserPaneViewController? {
    guard case .browser(let id) = surface else { return nil }
    return browserTabs.first { $0.id == id }?.pane
  }

  var canBrowserGoBack: Bool { activeBrowserPane?.webView.canGoBack ?? false }
  var canBrowserGoForward: Bool { activeBrowserPane?.webView.canGoForward ?? false }
  func browserGoBack() { activeBrowserPane?.webView.goBack() }
  func browserGoForward() { activeBrowserPane?.webView.goForward() }

  /// Reload and Open Location ask only that a web tab is showing, where back and forward also
  /// want somewhere to go: the page worth reloading most is the one that failed to load, and the
  /// tab worth typing an address into is the blank one.
  var isShowingWebTab: Bool { activeBrowserPane != nil }
  func browserReload() { activeBrowserPane?.reloadPage() }
  func browserFocusAddress() { activeBrowserPane?.focusAddress() }

  /// The image showing right now, if the active tab is a file and that file is one.
  private var activeImageContent: FileContentViewController? {
    guard let content = activeFileContent, content.isShowingImage else { return nil }
    return content
  }

  /// Zoom is aimed by the showing tab, the way the find is, and means "closer" on every surface
  /// that has a size: a web tab's page zoom and an image's magnification, each the tab's own, and
  /// the text size of a source tab or a terminal, each one size for every tab of its kind (see
  /// `TextSizes`). A Markdown preview is the transcript's renderer and keeps the transcript's
  /// size; a file that is not text, a commit, a machine's screen, a mod pane and a side chat have
  /// none to change.
  var canZoom: Bool { zoomTarget != nil }

  private enum ZoomTarget {
    case image(FileContentViewController)
    case page(BrowserPaneViewController)
    case text(TextSizes.Kind)
  }

  private var zoomTarget: ZoomTarget? {
    if let image = activeImageContent { return .image(image) }
    if let page = activeBrowserPane { return .page(page) }
    if activeTerminal != nil { return .text(.terminal) }
    if activeFileContent?.isShowingSource == true { return .text(.editor) }
    return nil
  }

  func zoom(by delta: Int) {
    switch zoomTarget {
    case .image(let image): image.zoomImage(by: delta)
    case .page(let page): page.zoomPage(by: delta)
    case .text(let kind): TextSizes.shared.step(kind, by: delta)
    case nil: break
    }
  }

  func resetZoom() {
    switch zoomTarget {
    case .image(let image): image.resetImageZoom()
    case .page(let page): page.resetZoom()
    case .text(let kind): TextSizes.shared.reset(kind)
    case nil: break
    }
  }

  /// ⌘F: find within the active surface. A terminal's bar is SwiftTerm's, a file's the text
  /// view's; both read their action tag off the menu item passed through as `sender`.
  func performFind(_ sender: Any?) {
    switch surface {
    case .terminal(let id):
      guard let terminal = terminals.first(where: { $0.id == id }) else { return }
      view.window?.makeFirstResponder(terminal.view)
      terminal.view.performFindPanelAction(sender)
    case .file(let id):
      fileTabs.first { $0.id == id }?.content.performFind(sender)
    case .commit(let id):
      commitTabs.first { $0.id == id }?.content.performFind(sender)
    case .browser(let id):
      browserTabs.first { $0.id == id }?.pane.performFind(sender)
    case .sideChat(let id):
      sideChatTabs.first { $0.id == id }?.pane.performFind(sender)
    case .machine, .mod, .none:
      break
    }
  }

  /// How many tabs the desk holds — ⌃⇥ tab-cycling validates on more than one.
  var tabCount: Int {
    fileTabs.count + browserTabs.count + commitTabs.count + terminals.count + machineTabs.count
      + modTabs.count + sideChatTabs.count
  }

  /// The tabs in strip order, so ⌃⇥ / ⌃⇧⇥ walk them the way they read: the order kept in
  /// `tabOrderByDesk`, then any tab it does not know yet.
  private var orderedSurfaces: [Surface] {
    deskID.map { orderedSurfaces(in: $0, terminals: terminals) } ?? []
  }

  /// The same for any desk, given its terminals — the view caches only the on-screen desk's, and
  /// the window's state is saved for every desk at once.
  private func orderedSurfaces(in deskID: UUID, terminals: [TerminalSession]) -> [Surface] {
    let present =
      (fileTabsByDesk[deskID] ?? []).map { Surface.file($0.id) }
      + (commitTabsByDesk[deskID] ?? []).map { .commit($0.id) }
      + (browserTabsByDesk[deskID] ?? []).map { .browser($0.id) }
      + terminals.map { .terminal($0.id) }
      + (machineTabsByDesk[deskID] ?? []).map { .machine($0.id) }
      + (modTabsByDesk[deskID] ?? []).map { .mod($0.id) }
      + (sideChatTabsByDesk[deskID] ?? []).map { .sideChat($0.id) }
    let known = (tabOrderByDesk[deskID] ?? []).filter(present.contains)
    return known + present.filter { !known.contains($0) }
  }

  /// The strip order of the tabs that come back after a relaunch, as one row per tab across every
  /// desk, in strip order. The desk's contribution to the window's restorable state beside the
  /// tabs themselves: the four saved lists are written in this order too (see
  /// `restorableBrowserTabs`, `restorableFileTabs`, `restorableCommitTabs`, and the window for the
  /// terminals), so a row need only say which kind it is for `restoreTabOrder` to know which tab
  /// it names.
  var restorableTabOrder: [Workspace.RestoredTabOrder] {
    guard let workspace else { return [] }
    return workspace.sessions.flatMap { session in
      orderedSurfaces(in: session.id, terminals: workspace.terminals(inDesk: session.id))
        .compactMap { surface -> Workspace.RestoredTabOrder? in
          switch surface {
          case .browser: return .init(deskID: session.id, kind: .browser)
          case .terminal: return .init(deskID: session.id, kind: .terminal)
          case .file: return .init(deskID: session.id, kind: .file)
          case .commit: return .init(deskID: session.id, kind: .commit)
          case .machine(let id):
            // A copy still being made has nothing to find again, so it is not saved.
            guard
              self.machineTabsByDesk[session.id]?.first(where: { $0.id == id })?.pane.machineID
                != nil
            else { return nil }
            return .init(deskID: session.id, kind: .machine)
          case .mod, .sideChat, .none: return nil
          }
        }
    }
  }

  /// Where each strip was standing: the showing tab's place in its desk's strip, one entry per
  /// desk that had one. Every desk's and not only the one on screen, because coming back to a
  /// session is the same act whether the window was relaunched in between or not — saving the
  /// showing desk's alone would put the one you were looking at right and land every other on the
  /// end of its strip, which is the bug this remembers its way out of one selection at a time. A
  /// tab named here by position, the way the order's rows are, so nothing identifies a tab twice.
  var restorableSelectedTabIndexes: [UUID: Int] {
    guard let workspace else { return [:] }
    var indexes: [UUID: Int] = [:]
    for session in workspace.sessions {
      guard let showing = surfaceByDesk[session.id], showing != .none else { continue }
      // Counted without the machines that are not saved, so the index names the same tab in the
      // strip that comes back.
      let order = orderedSurfaces(
        in: session.id, terminals: workspace.terminals(inDesk: session.id)
      ).filter { surface in
        if case .mod = surface { return false }
        if case .sideChat = surface { return false }
        guard case .machine(let id) = surface else { return true }
        return machineTabsByDesk[session.id]?.first(where: { $0.id == id })?.pane.machineID != nil
      }
      guard let index = order.firstIndex(of: showing) else { continue }
      indexes[session.id] = index
    }
    return indexes
  }

  /// Every file tab, across every desk, in strip order — the order `restoreFileTabs` puts them
  /// back in. A preview tab is here like any other: it is on the strip, and it is very often the
  /// one being read.
  var restorableFileTabs: [FileTabState] {
    fileTabsByDesk.flatMap { deskID, tabs in
      inStripOrder(tabs, in: deskID, surface: { .file($0.id) }).map {
        FileTabState(
          deskID: deskID, worktreeID: $0.worktreeID, path: $0.path, rendered: $0.isRendered)
      }
    }
  }

  /// Every machine tab whose copy exists, across every desk, in strip order.
  var restorableMachineTabs: [MachineTabState] {
    machineTabsByDesk.flatMap { deskID, tabs in
      inStripOrder(tabs, in: deskID, surface: { .machine($0.id) }).compactMap { tab in
        tab.pane.machineID.map {
          MachineTabState(
            tabID: tab.id, deskID: deskID, machineID: $0, name: tab.pane.name,
            title: tab.pane.machineTitle,
            stopped: tab.pane.isStopped)
        }
      }
    }
  }

  /// The machines this window's tabs are showing — what quitting saves first.
  var machinePanes: [MachinePaneViewController] {
    machineTabsByDesk.values.flatMap { $0.map(\.pane) }
  }

  /// Put last run's machine tabs back. Not started until looked at, like a file is not read: the
  /// machine is saved beside its disk, so the tab only has to find it again.
  func restoreMachineTabs(_ states: [MachineTabState]) {
    loadViewIfNeeded()
    // Not one whose copy is gone, which would only be a tab saying so. Nothing is on a desk yet to
    // collide with: a copy is adopted from the disk only once launching, and this, is over.
    for state in states where workspace?.session(id: state.deskID) != nil {
      guard UUID(uuidString: state.machineID).flatMap(MachineStore.session(id:)) != nil
      else { continue }
      adoptedMachineIDs.insert(state.machineID)
      let tab = MachineTab(
        pane: MachinePaneViewController(restoring: state), id: state.tabID)
      wire(tab, in: state.deskID)
      machineTabsByDesk[state.deskID, default: []].append(tab)
    }
  }

  /// A session's machine with no tab — the window's saved state did not bring it back — gets its
  /// tab again from the disk: the copy records whose it is, and as long as it is there, so is its
  /// tab. Checked whenever the desk reloads; cheap, since `Sessions` holds a handful of
  /// directories, and a machine is adopted only once per launch so closing its tab's view of it
  /// cannot be undone by the next reload.
  func adoptSessionMachines() {
    // Not before the app has finished launching: window restoration, which runs before that,
    // brings a machine's tab back under the id its agent was given, and a reload that adopted the
    // copy first gave it a new tab under a new id, which the restored one then deferred to.
    guard Self.launched, let workspace else { return }
    let shown = Set(machineTabsByDesk.values.flatMap { $0.compactMap(\.pane.machineID) })
    for machine in MachineStore.sessions() {
      let id = machine.id.uuidString
      guard let session = machine.manifest.session, workspace.session(id: session) != nil,
        !shown.contains(id), !adoptedMachineIDs.contains(id)
      else { continue }
      adoptedMachineIDs.insert(id)
      let state = MachineTabState(
        tabID: UUID(), deskID: session, machineID: id, name: id, title: machine.manifest.title)
      let tab = MachineTab(pane: MachinePaneViewController(restoring: state), id: state.tabID)
      wire(tab, in: session)
      machineTabsByDesk[session, default: []].append(tab)
    }
  }

  private var adoptedMachineIDs: Set<String> = []

  /// Whether the app has finished launching, and so window restoration with it
  /// (`adoptSessionMachines`). Set once, by the app delegate, which then reloads every window so
  /// that its desk takes up the session machines it did not get back.
  static var launched = false

  /// Every commit tab, across every desk, in strip order.
  var restorableCommitTabs: [CommitTabState] {
    commitTabsByDesk.flatMap { deskID, tabs in
      inStripOrder(tabs, in: deskID, surface: { .commit($0.id) })
        .map { CommitTabState(deskID: deskID, oid: $0.oid) }
    }
  }

  /// One desk's tabs of a kind, in strip order rather than the order they were opened — a dragged
  /// tab must not spring back on relaunch. A tab the order has not met (there is always one,
  /// briefly) keeps its opened position, at the end.
  private func inStripOrder<Tab: AnyObject>(
    _ tabs: [Tab], in deskID: UUID, surface: (Tab) -> Surface
  ) -> [Tab] {
    let order = tabOrderByDesk[deskID] ?? []
    return tabs.enumerated().sorted { a, b in
      (order.firstIndex(of: surface(a.element)) ?? .max, a.offset)
        < (order.firstIndex(of: surface(b.element)) ?? .max, b.offset)
    }.map(\.element)
  }

  /// Put last run's file tabs back on their desks. Like the web tabs, none is read until its tab
  /// is looked at (see `realize`): a restored desk costs the one file on screen, not every file
  /// that was open. A tab whose session or worktree is gone stays gone, and so does one whose file
  /// is — an agent's `git worktree remove`, or a rebase, and the tab would have nothing to show.
  /// Restored tabs are lasting, never previews: a preview is what the last click made of a tab,
  /// and a relaunch is not a click.
  func restoreFileTabs(_ states: [FileTabState]) {
    loadViewIfNeeded()
    for state in states {
      guard workspace?.session(id: state.deskID) != nil,
        let worktree = workspace?.worktree(id: state.worktreeID)
      else { continue }
      let url = worktree.url.appendingPathComponent(state.path)
      guard FileManager.default.fileExists(atPath: url.path) else { continue }
      let tab = FileTab(
        worktreeID: worktree.id, path: state.path, isPreview: false, rendered: state.rendered)
      tab.isPending = true
      wire(tab, in: state.deskID)
      fileTabsByDesk[state.deskID, default: []].append(tab)
    }
  }

  /// Put last run's commit tabs back. Unread until looked at, like the files — and unchecked:
  /// nothing answers "is this oid still here" more cheaply than reading the commit, so a commit a
  /// rebase has dropped says so in the tab when it is opened.
  func restoreCommitTabs(_ states: [CommitTabState]) {
    loadViewIfNeeded()
    for state in states {
      guard let session = workspace?.session(id: state.deskID) else { continue }
      let tab = CommitTab(worktreeID: session.worktreeID, oid: state.oid, isPreview: false)
      tab.isPending = true
      addChild(tab.content)
      commitTabsByDesk[state.deskID, default: []].append(tab)
    }
  }

  /// Land each strip on the tab it was left on. Called once every kind is back and in order, and
  /// before the view is reloaded onto its desk: a tab is named by its place in its desk's strip,
  /// and the reload's own reconcile then finds the surface already on the strip and leaves it
  /// alone. Doing it the other way round — letting the reload pick — is what put a restored window
  /// on the end of its strip, and taking the index inside the reload was worse still: the
  /// terminals arrive on a reload of their own, so the index was spent against a strip that was
  /// still half of one. An index past the end is a tab that did not come back, and the desk is
  /// left to the reconcile, which is where every other strip that saved nothing lands too.
  func restoreSelectedTabs(_ indexes: [UUID: Int]) {
    guard let workspace else { return }
    for (deskID, index) in indexes {
      guard workspace.session(id: deskID) != nil else { continue }
      let order = orderedSurfaces(in: deskID, terminals: workspace.terminals(inDesk: deskID))
      guard order.indices.contains(index) else { continue }
      surfaceByDesk[deskID] = order[index]
    }
  }

  /// How many restored tabs are still unread. The laziness a restored desk rests on is the one
  /// thing about it the strip does not show — a tab that has not been opened looks exactly like
  /// one that has — so this is what a test asserts it on.
  var unreadRestoredTabCount: Int {
    fileTabsByDesk.values.flatMap { $0 }.count { $0.isPending }
      + commitTabsByDesk.values.flatMap { $0 }.count { $0.isPending }
  }

  /// Read a restored tab, the first time it is shown. Everything a fresh open does except
  /// choosing the tab — which the caller has already done by landing on it.
  private func realize(_ tab: FileTab) {
    guard tab.isPending, let worktree = workspace?.worktree(id: tab.worktreeID) else { return }
    tab.isPending = false
    tab.content.show(worktree: worktree, path: tab.path)
    if tab.isRendered, let deskID { followBuffer(of: tab, in: deskID) }
  }

  /// A preview drawn from the source tab's buffer when one is open and holds an edit — what is
  /// being typed is what the preview is for checking — and from the file otherwise, which the
  /// read in `show` already did.
  private func followBuffer(of preview: FileTab, in deskID: UUID) {
    guard
      let source = (fileTabsByDesk[deskID] ?? []).first(where: {
        !$0.isRendered && $0.path == preview.path && $0.worktreeID == preview.worktreeID
          && !$0.isPending
      }), source.content.hasUnsavedEdit, let text = source.content.currentText
    else { return }
    preview.content.showPreview(of: text)
  }

  private func realize(_ tab: CommitTab) {
    guard tab.isPending, let worktree = workspace?.worktree(id: tab.worktreeID) else { return }
    tab.isPending = false
    tab.content.show(worktree: worktree, oid: tab.oid)
  }

  /// The terminals in strip order, for saving — so that they come back in it.
  func restorableTerminals(_ terminals: [TerminalSession]) -> [TerminalSession] {
    var rank: [UUID: Int] = [:]
    for deskID in Set(terminals.map(\.deskID)) {
      let order = orderedSurfaces(
        in: deskID, terminals: terminals.filter { $0.deskID == deskID })
      for (index, surface) in order.enumerated() {
        if case .terminal(let id) = surface { rank[id] = index }
      }
    }
    return terminals.enumerated().sorted { a, b in
      (rank[a.element.id] ?? .max, a.offset) < (rank[b.element.id] ?? .max, b.offset)
    }.map(\.element)
  }

  /// Lay last run's tabs out in the order they were saved in. Called once every kind is back on
  /// its desk, each list in the order it was saved — which is the strip's — so walking the rows
  /// and taking the next tab of each row's kind rebuilds the strip. A row past the end of its list
  /// is skipped: that is a tab that did not come back (a file that is gone), and the tabs after it
  /// on the strip close up over the gap.
  func restoreTabOrder(_ rows: [Workspace.RestoredTabOrder]) {
    guard let workspace else { return }
    var next: [Workspace.RestoredTabOrder: Int] = [:]
    var order: [UUID: [Surface]] = [:]
    for row in rows {
      let index = next[row, default: 0]
      next[row] = index + 1
      switch row.kind {
      case .browser:
        let tabs = browserTabsByDesk[row.deskID] ?? []
        guard index < tabs.count else { continue }
        order[row.deskID, default: []].append(.browser(tabs[index].id))
      case .terminal:
        let tabs = workspace.terminals(inDesk: row.deskID)
        guard index < tabs.count else { continue }
        order[row.deskID, default: []].append(.terminal(tabs[index].id))
      case .file:
        let tabs = fileTabsByDesk[row.deskID] ?? []
        guard index < tabs.count else { continue }
        order[row.deskID, default: []].append(.file(tabs[index].id))
      case .commit:
        let tabs = commitTabsByDesk[row.deskID] ?? []
        guard index < tabs.count else { continue }
        order[row.deskID, default: []].append(.commit(tabs[index].id))
      case .machine:
        let tabs = machineTabsByDesk[row.deskID] ?? []
        guard index < tabs.count else { continue }
        order[row.deskID, default: []].append(.machine(tabs[index].id))
      }
    }
    for (deskID, surfaces) in order { tabOrderByDesk[deskID] = surfaces }
    if isViewLoaded { rebuildTabBar() }
  }

  /// The hooks every file tab carries, wherever it came from: what a save tells the window, what
  /// the first edit does to a preview slot, and the dot the strip puts up for an unsaved edit.
  private func wire(_ tab: FileTab, in deskID: UUID) {
    // Asked at every edit, so a tab opened or adopted while a delete is pending is held too.
    tab.content.isEditingHeld = { [weak self] in
      self?.workspace?.session(id: deskID)?.isDeleting == true
    }
    tab.content.onSaved = { [weak self] worktreeID, path in
      self?.onFileSaved?(worktreeID, path)
    }
    // The source's buffer reaches every preview of it, the moment it moves.
    tab.content.onTextChanged = { [weak self, weak tab] text in
      guard let self, let tab else { return }
      for preview in self.fileTabsByDesk[deskID] ?? []
      where preview.isRendered && preview.path == tab.path && preview.worktreeID == tab.worktreeID
        && !preview.isPending
      {
        preview.content.showPreview(of: text)
      }
    }
    tab.content.onOpenURL = { [weak self, weak tab] url in
      guard let self, let tab else { return }
      self.followLink(url, from: tab.path, in: tab.worktreeID)
    }
    // The first edit pins the tab: you must not lose what you just started typing to the next
    // single click reusing the slot.
    let id = tab.id
    tab.content.onEdited = { [weak self] in
      _ = self?.pinIfPreview(.file(id))
    }
    // The dot goes up and comes down on the tab; the pin above rides the same first edit, so
    // one rebuild here covers both.
    tab.content.onDirtyChanged = { [weak self] in self?.rebuildTabBar() }
    // And the mark for a file that moved on disk under that edit, which the dot cannot carry:
    // they are two facts about one tab and only one of them is "there is something unsaved".
    tab.content.onDiskChangeChanged = { [weak self] in self?.rebuildTabBar() }
    addChild(tab.content)
  }

  /// A tab dragged from `from` into the gap at `to` — gaps counted in tabs from the strip's
  /// leading edge, so the gap after the last tab is `tabCount`. The strip's own gesture, and the
  /// scripting surface's way of doing it without a pointer.
  func moveTab(at from: Int, to: Int) {
    guard let deskID else { return }
    var order = orderedSurfaces
    guard order.indices.contains(from), (0...order.count).contains(to) else { return }
    let moved = order.remove(at: from)
    order.insert(moved, at: to > from ? to - 1 : to)
    tabOrderByDesk[deskID] = order
    rebuildTabBar()
  }

  /// ⌃⇥ (+1) / ⌃⇧⇥ (−1): move to the next or previous tab, wrapping, and hand it focus.
  func cycleTab(by delta: Int) {
    let order = orderedSurfaces
    guard order.count > 1 else { return }
    let current = order.firstIndex(of: surface) ?? 0
    let count = order.count
    surface = order[((current + delta) % count + count) % count]
    rebuildTabBar()
    applySurface()
    focusActiveSurface()
  }

  private func focusActiveSurface() {
    switch surface {
    case .terminal(let id):
      view.window?.makeFirstResponder(terminals.first { $0.id == id }?.view)
    case .browser(let id):
      view.window?.makeFirstResponder(browserTabs.first { $0.id == id }?.pane.webView)
    case .machine(let id):
      if let key = machineTabs.first(where: { $0.id == id })?.pane.keyView {
        view.window?.makeFirstResponder(key)
      }
    case .sideChat(let id):
      if let pane = sideChatTabs.first(where: { $0.id == id })?.pane {
        view.window?.makeFirstResponder(pane.inputField)
      }
    case .file, .commit, .mod, .none:
      break
    }
  }

  override func loadView() {
    view = NSView()

    tabBar.orientation = .horizontal
    tabBar.alignment = .centerY
    tabBar.spacing = 4
    // Fill the width deterministically: the tabs keep their natural size, and a trailing spacer
    // (added last in rebuildTabBar) soaks up the slack. Left to its default the stack has
    // to park leftover width on some arranged view and chooses inconsistently, which is what made
    // a tab's width jump on a resize or a tab open/close.
    tabBar.distribution = .fill
    tabBar.translatesAutoresizingMaskIntoConstraints = false
    tabBar.onMove = { [weak self] from, to in self?.moveTab(at: from, to: to) }
    tabScroll.documentView = tabBar
    tabScroll.drawsBackground = false
    tabScroll.hasHorizontalScroller = false
    tabScroll.hasVerticalScroller = false
    tabScroll.verticalScrollElasticity = .none
    tabScroll.automaticallyAdjustsContentInsets = false
    tabScroll.translatesAutoresizingMaskIntoConstraints = false
    // The stack is the document: as tall as the clip, and at least as wide — so a strip that fits
    // still stretches into its spacer, and one that does not scrolls instead of compressing.
    let clip = tabScroll.contentView
    NSLayoutConstraint.activate([
      tabBar.leadingAnchor.constraint(equalTo: clip.leadingAnchor),
      tabBar.topAnchor.constraint(equalTo: clip.topAnchor),
      tabBar.heightAnchor.constraint(equalTo: clip.heightAnchor),
      tabBar.widthAnchor.constraint(greaterThanOrEqualTo: clip.widthAnchor),
    ])

    // `+` offers what can be added to a desk — a web tab or a terminal — as a menu, in the File
    // menu's order (⌘T / ⌃⌘T). It sits outside the scrolling strip, at the trailing edge: inside
    // it, the one control that makes a tab would be the first thing to scroll away exactly when
    // there are enough tabs to have to scroll.
    plusButton.image = NSImage(systemSymbolName: "plus", accessibilityDescription: "Add Tab")
    plusButton.imagePosition = .imageOnly
    plusButton.isBordered = false
    plusButton.bezelStyle = .accessoryBarAction
    plusButton.contentTintColor = .secondaryLabelColor
    plusButton.toolTip = "New Browser, Terminal or Virtual Machine"
    plusButton.target = self
    plusButton.action = #selector(showAddMenu(_:))
    plusButton.translatesAutoresizingMaskIntoConstraints = false
    // A hairline under the strip, so the tab row reads as a header the way the other columns' do.
    hairline.wantsLayer = true
    hairline.paintLayer = { $0.backgroundColor = NSColor.separatorColor.cgColor }
    hairline.translatesAutoresizingMaskIntoConstraints = false
    container.translatesAutoresizingMaskIntoConstraints = false
    view.addSubview(tabScroll)
    view.addSubview(plusButton)
    view.addSubview(hairline)
    view.addSubview(container)
    NSLayoutConstraint.activate([
      // The desk already hangs below the toolbar (`ToolbarInsetViewController`), so this is the
      // same as the top — kept as the safe area for the cases AppKit adds one anyway.
      tabScroll.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
      tabScroll.leadingAnchor.constraint(equalTo: view.leadingAnchor),
      tabScroll.trailingAnchor.constraint(equalTo: plusButton.leadingAnchor),
      tabBarHeight,
      plusButton.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -8),
      plusButton.centerYAnchor.constraint(equalTo: tabScroll.centerYAnchor),
      hairline.topAnchor.constraint(equalTo: tabScroll.bottomAnchor),
      hairline.leadingAnchor.constraint(equalTo: view.leadingAnchor),
      hairline.trailingAnchor.constraint(equalTo: view.trailingAnchor),
      hairline.heightAnchor.constraint(equalToConstant: 1),
      container.topAnchor.constraint(equalTo: hairline.bottomAnchor),
      container.leadingAnchor.constraint(equalTo: view.leadingAnchor),
      container.trailingAnchor.constraint(equalTo: view.trailingAnchor),
      container.bottomAnchor.constraint(equalTo: view.bottomAnchor),
    ])
    setSurfaceView(placeholder)
  }

  /// Re-render for the given session's desk: show its open files and terminals, dropping any
  /// surface whose tab is gone (a terminal closed, or the session switched out from under it).
  /// Nil is no session selected, which is an empty desk — there is nobody whose tabs these are.
  func reload(deskID: UUID?) {
    loadViewIfNeeded()
    self.deskID = deskID
    terminals = deskID.flatMap { workspace?.terminals(inDesk: $0) } ?? []
    catchUpWithDisk()
    pruneClosedDesks()
    adoptSessionMachines()
    // A session a window brought back unstarted is wired only once it is used, so the panes it
    // remembers are put up here, the first time its desk is shown.
    if let deskID, modTabsByDesk[deskID] == nil, let session = workspace?.session(id: deskID),
      session.showsModMemory
    {
      syncModPanes(for: session)
    }
    reconcileSurface()
    rebuildTabBar()
    applySurface()
  }

  /// A session moved to another worktree — its agent's `EnterWorktree` or `ExitWorktree`. Its desk
  /// goes with it, and a file tab remembers only its path, so each tab on the checkout it left
  /// opens the same file in the one it is in now: the task carrying on in another place. A tab on
  /// a file the new checkout does not have closes. One holding an unsaved edit stays on the buffer
  /// it was typed into, since the edit is that worktree's, until it is saved or thrown away. A tab
  /// that was on some other worktree already, or on an outside file keyed by its absolute path,
  /// was never following the session and stays put.
  func sessionMoved(_ session: AgentSession, from previous: UUID) {
    guard previous != session.worktreeID,
      let worktree = workspace?.worktree(id: session.worktreeID)
    else { return }
    // Its machine's share goes with it, the guest running or not.
    for tab in machineTabsByDesk[session.id] ?? [] { tab.pane.shareChanged() }
    let showing = session.id == deskID
    let before = showing ? orderedSurfaces : []
    var tabs = fileTabsByDesk[session.id] ?? []
    var gone: [FileTab] = []
    for tab in tabs where tab.worktreeID == previous && !tab.path.hasPrefix("/") {
      if !tab.isPending, tab.content.hasUnsavedEdit { continue }
      let url = worktree.url.appendingPathComponent(tab.path)
      guard FileManager.default.fileExists(atPath: url.path) else {
        gone.append(tab)
        continue
      }
      // Read again on the new checkout the next time it is looked at — the one showing at once,
      // below — which is the lazy read a restored tab already takes.
      tab.worktreeID = worktree.id
      tab.isPending = true
    }
    let goneIDs = Set(gone.map(\.id))
    for tab in gone {
      tab.content.removeFromParent()
      if !tab.isRendered { onFileTabClosed?(previous, tab.path) }
    }
    tabs.removeAll { goneIDs.contains($0.id) }
    fileTabsByDesk[session.id] = tabs
    for tab in commitTabsByDesk[session.id] ?? [] where tab.worktreeID == previous {
      tab.worktreeID = worktree.id
    }
    view.window?.invalidateRestorableState()
    guard showing else { return }
    reconcileSurface(previous: before)
    rebuildTabBar()
    applySurface()
  }

  /// Open the file at `path` in a tab, or focus the tab already showing it. `preview` (a single
  /// click) opens it in the reused preview slot; a non-preview open (a double-click) makes a
  /// lasting tab — and pins the preview one if that is what was already showing this file.
  /// `reveal` lands the view on a line, selecting `term` there — the files panel's hand-off for
  /// a content hit, so stepping down its lines steps the preview tab through the occurrences.
  ///
  /// `rendered` opens the file's preview instead — a Markdown file read as a document, in a tab
  /// of its own beside the source. Never in the preview slot: it is asked for by name, from a
  /// menu, which is the deliberate open.
  ///
  /// The tab goes on the desk on screen, whose session is nearly always in `worktree`; a desk is
  /// a session's, so with none on screen there is nowhere for it to go.
  func openFile(
    worktree: Worktree, path: String, preview: Bool, reveal: (line: Int, term: String?)? = nil,
    rendered: Bool = false
  ) {
    loadViewIfNeeded()
    guard let deskID else { return }
    var tabs = fileTabsByDesk[deskID] ?? []
    let preview = preview && !rendered
    let tab: FileTab
    if let existing = tabs.first(where: {
      $0.path == path && $0.isRendered == rendered && $0.worktreeID == worktree.id
    }) {
      // Already open: focus it, and a deliberate (non-preview) open pins a tab that was a preview.
      tab = existing
      if !preview { tab.isPreview = false }
    } else if preview, let slot = tabs.first(where: { $0.isPreview && !$0.isRendered }) {
      // Reuse the single preview slot rather than piling up tabs: repoint it at the new file.
      tab = slot
      tab.worktreeID = worktree.id
      tab.path = path
      tab.isPending = false
      tab.content.show(worktree: worktree, path: path)
    } else {
      let fresh = FileTab(
        worktreeID: worktree.id, path: path, isPreview: preview, rendered: rendered)
      wire(fresh, in: deskID)
      tabs.append(fresh)
      fileTabsByDesk[deskID] = tabs
      fresh.content.show(worktree: worktree, path: path)
      if rendered { followBuffer(of: fresh, in: deskID) }
      tab = fresh
    }
    surface = .file(tab.id)
    terminals = workspace?.terminals(inDesk: deskID) ?? []
    rebuildTabBar()
    applySurface()
    if let reveal { tab.content.reveal(line: reveal.line, term: reveal.term) }
  }

  // MARK: Mod panes

  /// Bring the session's mod tabs in step with the panes its engine has open: a tab for each new
  /// pane at the end of the strip, a retitle for one renamed, and the tab of a pane gone closed.
  /// A pane the mod asked to have the keyboard, or the engine names as shown when it first
  /// appears, is brought forward — but only a new one: the roster moving must not take the desk
  /// away from what the person is reading.
  /// A link pressed in a mod pane, with the desk (session) it is on: the window opens it there.
  var onOpenModURL: ((UUID, URL) -> Void)?

  /// Hang a mod tab on this desk: its controller a child here, its links opening through this
  /// window — a tab moved in from another window brings its pane, not that window's wiring.
  private func wire(_ tab: ModTab, in deskID: UUID) {
    addChild(tab.pane)
    tab.pane.onOpenURL = { [weak self] url in self?.onOpenModURL?(deskID, url) }
    tab.pane.onReleaseKeyboard = { [weak self] in self?.onModPaneReleasesKeyboard?() }
    tab.pane.onStartSession = { [weak self] in self?.onStartModSession?(deskID) }
  }

  /// Hang a side chat's column on this desk, its links opening the way the conversation's do.
  private func wire(_ tab: SideChatTab, in deskID: UUID) {
    addChild(tab.pane)
    tab.pane.workspace = workspace
    tab.pane.onOpenURL = { [weak self] url in self?.onSideChatOpenURL?(url) ?? false }
    tab.pane.onOpenFile = { [weak self] url in self?.onSideChatOpenFile?(url) }
    tab.session.onStateChange = { [weak self, weak tab] in
      guard let self, let tab else { return }
      if tab.pane.isViewLoaded { tab.pane.reload() }
      // The label follows the first question, the way a session's row follows its first message.
      self.tabButtons[.sideChat(tab.id)]?.title = Self.sideChatLabel(tab.session)
    }
  }

  /// Stop a side chat's engine and take its column down. Nothing is asked: it holds nothing that
  /// would be lost but the conversation itself, which is what closing it means.
  private func retire(_ tab: SideChatTab) {
    let session = tab.session
    session.onStateChange = nil
    // On the quit list until the engine is actually gone: a stop only asks, and escalates after a
    // grace period that a quit right after the close would otherwise cut short.
    retiringSideChats.append(session)
    session.stop { [weak self] in self?.retiringSideChats.removeAll { $0 === session } }
    tab.pane.removeFromParent()
  }

  /// Side chats whose tab is gone and whose engine is still on its way out (`retire`).
  private var retiringSideChats: [AgentSession] = []

  private static func sideChatLabel(_ session: AgentSession) -> String {
    session.title.flatMap { $0.isEmpty ? nil : $0 } ?? "Side chat"
  }

  /// A side chat's transcript asked to open a link or a file — the window's, as the conversation's.
  var onSideChatOpenURL: ((URL) -> Bool)?
  var onSideChatOpenFile: ((URL) -> Void)?

  /// Open a side chat of `parent` on its desk and show it: the parent's conversation as it stands,
  /// branched into an engine that only reads and writes nothing down (`AgentSession.sideChatOf`).
  /// `question` is asked at once when there is one; otherwise `draft` waits in its composer.
  ///
  /// Refused — false, nothing opened — while the parent has no transcript: a session that has not
  /// been spoken to has no conversation to branch, and the engine would start an empty one.
  ///
  /// The transcript is looked for where it was filed and the engine runs in the checkout the
  /// session stands in now — the two differ for a session whose worktree git stopped listing, the
  /// way a session's own resume does (`Workspace.transcriptHome`).
  @discardableResult
  func openSideChat(
    of parent: AgentSession, asking question: String, attachments: [Attachment] = [],
    draft: String = ""
  ) -> Bool {
    loadViewIfNeeded()
    guard !parent.isSideChat, !parent.isDeleting, let workspace,
      let home = workspace.transcriptHome(of: parent),
      let checkout = workspace.worktree(id: parent.worktreeID)?.url
    else { return false }
    let session = AgentSession(
      worktreeID: parent.worktreeID, sideChatOf: parent.id, engine: parent.engine)
    if parent.engine == .codex {
      guard let thread = parent.codexThread, parent.engine.unavailableReason == nil else {
        return false
      }
      session.codexSandbox = .readOnly
      session.codexFork = CodexSession.Fork(threadID: thread.id)
    } else if !ClaudeSessionStore.isResumable(id: parent.id, worktree: home) {
      return false
    }
    session.model = parent.model
    session.effort = parent.effort
    session.draft = draft
    session.onNeedsStart = { [weak session] in session?.start(at: checkout, holdIdle: true) }
    let tab = SideChatTab(session: session)
    wire(tab, in: parent.id)
    sideChatTabsByDesk[parent.id, default: []].append(tab)
    // Up at once rather than at the first send: the branch reads the whole conversation in, and
    // that is better spent while the question is being typed.
    session.start(at: checkout, holdIdle: true)
    if !question.isEmpty || !attachments.isEmpty {
      session.send(question, attachments: attachments)
    }
    guard parent.id == deskID else { return true }
    let previous = orderedSurfaces
    surface = .sideChat(tab.id)
    reconcileSurface(previous: previous)
    rebuildTabBar()
    applySurface()
    view.window?.makeFirstResponder(tab.pane.inputField)
    return true
  }

  /// Ask in Side Chat on a selection in `parent`'s conversation: the quote goes to a side chat
  /// already open on its desk — the one showing, else the newest — and only when there is none does
  /// a new one open, as the desktop app does (18.35363.2). An aside is usually one line of thought,
  /// and a tab per selection would scatter it. False only where `openSideChat` refuses.
  @discardableResult
  func askInSideChat(of parent: AgentSession, quoting draft: String) -> Bool {
    loadViewIfNeeded()
    let tabs = (sideChatTabsByDesk[parent.id] ?? []).filter {
      !$0.session.hasSideChatEnded && $0.sourceThreadID == parent.codexThread?.id
    }
    var showing: SideChatTab?
    if parent.id == deskID, case .sideChat(let id) = surface {
      showing = tabs.first { $0.id == id }
    }
    guard let tab = showing ?? tabs.last else {
      return openSideChat(of: parent, asking: "", draft: draft)
    }
    tab.pane.appendToDraft(draft)
    guard parent.id == deskID else { return true }
    let previous = orderedSurfaces
    surface = .sideChat(tab.id)
    reconcileSurface(previous: previous)
    rebuildTabBar()
    applySurface()
    view.window?.makeFirstResponder(tab.pane.inputField)
    return true
  }

  /// Every side chat on every desk — what quitting stops along with the sessions.
  var sideChatSessions: [AgentSession] {
    sideChatTabsByDesk.values.flatMap { $0.map(\.session) } + retiringSideChats
  }

  /// Stop every side chat and take its tab: the window is closing, and with it the only way to
  /// reach them.
  func retireSideChats() {
    for tabs in sideChatTabsByDesk.values { tabs.forEach(retire) }
    sideChatTabsByDesk = [:]
  }

  /// The notice over a remembered pane asked for its session (the desk) to be started.
  var onStartModSession: ((UUID) -> Void)?

  /// A pane let go of the keyboard (Escape): the window puts it in the composer.
  var onModPaneReleasesKeyboard: (() -> Void)?

  /// The pane a session's mod draws under `id`, on whichever desk carries it.
  func modPane(_ id: String, in deskID: UUID) -> ModPaneViewController? {
    modTabsByDesk[deskID]?.first { $0.pane.pane.id == id }?.pane
  }

  func syncModPanes(for session: AgentSession) {
    loadViewIfNeeded()
    let deskID = session.id
    // While the session shows what its mods last drew, the tabs are the remembered panes and the
    // roster's requests — to be shown, to have the keyboard — are not this desk's to act on.
    let remembered = session.showsModMemory
    let roster = remembered ? ModSurface.Roster() : session.modRoster
    let panes = session.modPanes
    let previous = deskID == self.deskID ? orderedSurfaces : []
    var tabs = modTabsByDesk[deskID] ?? []
    let wanted = Set(panes.map(\.id))
    for tab in tabs where !wanted.contains(tab.pane.pane.id) { tab.pane.removeFromParent() }
    tabs.removeAll { !wanted.contains($0.pane.pane.id) }
    var opened: ModTab?
    for pane in panes {
      if let tab = tabs.first(where: { $0.pane.pane.id == pane.id }) {
        tab.pane.update(pane)
        // The engine went, or a new one came: what the tab shows changes source.
        if tab.pane.drawnFromMemory != remembered { tab.pane.setNeedsRender() }
        continue
      }
      let tab = ModTab(pane: ModPaneViewController(session: session, pane: pane))
      wire(tab, in: deskID)
      tabs.append(tab)
      if pane.id == roster.focusRequestedID || pane.id == roster.shownID { opened = tab }
    }
    modTabsByDesk[deskID] = tabs
    // A pane that asked for the keyboard has it only on the desk on screen and while nothing of
    // the person's is under way there (`canGrantModFocus`); otherwise it is refused, once.
    let requested = roster.focusRequestedID.flatMap { id in tabs.first { $0.pane.pane.id == id } }
    if let requested, deskID != self.deskID || !session.canGrantModFocus {
      session.refuseModFocusRequest(requested.pane.pane.id)
    }
    guard deskID == self.deskID else { return }
    if let opened { surface = .mod(opened.id) }
    if let requested, session.canGrantModFocus { surface = .mod(requested.id) }
    reconcileSurface(previous: previous)
    rebuildTabBar()
    applySurface()
    if let requested, session.canGrantModFocus { requested.pane.takeKeyboard() }
  }

  /// The engine said what its panes draw has changed: each of the session's panes asks again —
  /// the one showing now, the rest when next shown.
  func invalidateModPanes(in deskID: UUID) {
    for tab in modTabsByDesk[deskID] ?? [] { tab.pane.setNeedsRender() }
  }

  /// A machine on the session's desk: a copy of `template` made for this session, started and
  /// shown in the tab.
  @discardableResult
  func openMachine(template: Machine, in session: UUID? = nil) -> UUID? {
    loadViewIfNeeded()
    guard let deskID = session ?? self.deskID, let workspace else { return nil }
    let pane = MachinePaneViewController(template: template)
    pane.sessionID = deskID
    let tab = MachineTab(pane: pane)
    wire(tab, in: deskID)
    machineTabsByDesk[deskID, default: []].append(tab)
    pane.start()
    // Shown when it is the desk on screen; another session's desk carries it until it is looked at.
    if deskID == self.deskID {
      surface = .machine(tab.id)
      terminals = workspace.terminals(inDesk: deskID)
      rebuildTabBar()
      applySurface()
      focusActiveSurface()
    }
    view.window?.invalidateRestorableState()
    return tab.id
  }

  /// A machine was deleted from the Virtual Machines window: its tab has nothing left to show.
  func closeTab(ofMachine machineID: String) {
    for (deskID, tabs) in machineTabsByDesk {
      for tab in tabs where tab.pane.machineID == machineID {
        removeMachineTab(tab.id, in: deskID)
      }
    }
  }

  /// The session is being deleted, and its machines go with it — asked already, by the delete's
  /// own alert. A session that is gone never comes back to adopt a copy, so a copy left on disk
  /// would only ever be found in the Virtual Machines window. A copy with no tab yet (one the
  /// saved state did not bring back and no reload has adopted) is not running, and goes at once.
  func deleteMachines(ofSession session: UUID) {
    // Read before the tabs go: a copy that had one is deleted by its pane once it has stopped, and
    // counted after, it read as a copy with no tab and went from under the running guest.
    let shown = Set(machinePanes.compactMap(\.machineID))
    for tab in machineTabsByDesk[session] ?? [] { removeMachineTab(tab.id, in: session) }
    for machine in MachineStore.sessions(of: session) where !shown.contains(machine.id.uuidString) {
      try? MachineStore.delete(machine)
    }
  }

  /// The window is closing without having asked to delete its machines — a close the person did
  /// not make. They are saved, as a quit saves them, and come back when their repository does.
  func suspendMachines() {
    for tab in machineTabsByDesk.values.flatMap({ $0 }) {
      tab.pane.retire(deleting: false)
      tab.pane.removeFromParent()
    }
    machineTabsByDesk = [:]
  }

  /// The machine tab goes and its machine is deleted — asked already, by an alert or a card.
  private func removeMachineTab(_ id: UUID, in deskID: UUID) {
    guard var tabs = machineTabsByDesk[deskID], let index = tabs.firstIndex(where: { $0.id == id })
    else { return }
    let pane = tabs[index].pane
    // Its directory goes a moment later, after the machine stops; until then the next reload
    // must not take it for a machine whose tab went missing.
    if let machineID = pane.machineID { adoptedMachineIDs.insert(machineID) }
    pane.retire(deleting: true)
    pane.removeFromParent()
    tabs.remove(at: index)
    machineTabsByDesk[deskID] = tabs
    if deskID == self.deskID {
      if surface == .machine(id) { surface = .none }
      rebuildTabBar()
      applySurface()
    }
    view.window?.invalidateRestorableState()
  }

  private func wire(_ tab: MachineTab, in deskID: UUID) {
    addChild(tab.pane)
    // The guest sees the checkout its session is standing in, and is moved when the session is.
    tab.pane.sharedDirectory = { [weak self] in
      guard let workspace = self?.workspace, let session = workspace.session(id: deskID) else {
        return nil
      }
      return workspace.worktree(id: session.worktreeID)?.url
    }
    // The id, not the tab: the tab owns the pane that owns these closures.
    let id = tab.id
    var power = (tab.pane.isRunning, tab.pane.isStopped)
    tab.pane.onStateChange = { [weak self, weak pane = tab.pane] in
      guard let self else { return }
      // The strip's menu offers Suspend to a running machine and Start to a stopped one, and it is
      // built with the strip — so the strip is rebuilt when either flips, not on every status line.
      if let pane, (pane.isRunning, pane.isStopped) != power {
        power = (pane.isRunning, pane.isStopped)
        self.rebuildTabBar()
      }
      // The screen takes the keyboard once it is up, if its tab is the one showing.
      guard self.surface == .machine(id) else { return }
      self.focusActiveSurface()
    }
    tab.pane.onIdentified = { [weak self] in self?.view.window?.invalidateRestorableState() }
    // The strip's menus are built with the strip, so a tick moves only when it is rebuilt.
    tab.pane.onResolutionChange = { [weak self] in self?.rebuildTabBar() }
  }

  /// Pin a preview tab so it stops behaving like one — what a double-click's first step does,
  /// and what the first edit does to the file it lands in. Returns whether there was a preview
  /// to pin, which is what tells a double-click to maximize instead; repainting is the caller's,
  /// since both callers redraw the strip for their own reasons anyway.
  @discardableResult
  private func pinIfPreview(_ target: Surface) -> Bool {
    switch target {
    case .file(let id):
      guard let tab = fileTabs.first(where: { $0.id == id }), tab.isPreview else { return false }
      tab.isPreview = false
      return true
    case .commit(let id):
      guard let tab = commitTabs.first(where: { $0.id == id }), tab.isPreview else { return false }
      tab.isPreview = false
      return true
    case .browser, .terminal, .machine, .mod, .sideChat, .none:
      return false
    }
  }

  /// Open `oid` in a tab, or focus the tab already showing it. Single-clicking the History
  /// section previews (one reused slot); a double-click or Return pins — the files panel's
  /// gesture, since it is the same kind of move: an index picking what the desk shows.
  func openCommit(worktree: Worktree, oid: String, preview: Bool) {
    loadViewIfNeeded()
    guard let deskID else { return }
    var tabs = commitTabsByDesk[deskID] ?? []
    let tab: CommitTab
    if let existing = tabs.first(where: { $0.oid == oid }) {
      tab = existing
      if !preview { tab.isPreview = false }
    } else if preview, let slot = tabs.first(where: { $0.isPreview }) {
      tab = slot
      tab.worktreeID = worktree.id
      tab.oid = oid
      tab.isPending = false
      tab.content.show(worktree: worktree, oid: oid)
    } else {
      let fresh = CommitTab(worktreeID: worktree.id, oid: oid, isPreview: preview)
      addChild(fresh.content)
      fresh.content.show(worktree: worktree, oid: oid)
      tabs.append(fresh)
      commitTabsByDesk[deskID] = tabs
      tab = fresh
    }
    surface = .commit(tab.id)
    terminals = workspace?.terminals(inDesk: deskID) ?? []
    rebuildTabBar()
    applySurface()
  }

  /// Open a new web tab on a desk — the one on screen unless `desk` names another — address field
  /// focused and ready to type. A popup opens the same way but arrives with its web view already
  /// built (see `wire`); `url` opens a known address instead — a link followed from the
  /// transcript, or ⌘-clicked in a page — and lands on the tab already showing it rather than
  /// stacking a second copy, which is the rule a file tab follows.
  ///
  /// A web tab has no preview slot, unlike a file or a commit: the two or three pages an agent
  /// hands you are context you want side by side, so they are lasting from the first click, and
  /// the reuse above is what keeps that from piling up.
  ///
  /// `inBackground` is the ⌘-click's half of that gesture: the tab joins the strip and starts
  /// loading at once — it was asked for, and being ready by the time you reach it is the point —
  /// while the desk stays on the page being read. An address already open is not switched to
  /// either, since the reuse rule has already put it on the strip and not moving is what the
  /// gesture is for.
  func openBrowser(
    desk: UUID? = nil, webView: WKWebView? = nil, url: URL? = nil, inBackground: Bool = false
  ) {
    loadViewIfNeeded()
    guard let target = desk ?? deskID else { return }
    // A popup belongs to the desk of the page that opened it, which is not necessarily the one on
    // screen: a sign-in finishing in a background session's tab must not swap the desk out from
    // under the rail's selection. It joins that desk's tabs and waits there.
    let popupInBackground = webView != nil && deskID != nil && deskID != target
    let opensBehind = popupInBackground || inBackground
    if !opensBehind { deskID = target }
    if let url,
      let existing = (browserTabsByDesk[target] ?? []).first(where: { $0.pane.currentURL == url })
    {
      if !opensBehind { surface = .browser(existing.id) }
      terminals = workspace?.terminals(inDesk: deskID ?? target) ?? []
      rebuildTabBar()
      applySurface()
      return
    }
    let tab = BrowserTab(pane: BrowserPaneViewController(webView: webView))
    wire(tab, in: target)
    var tabs = browserTabsByDesk[target] ?? []
    tabs.append(tab)
    browserTabsByDesk[target] = tabs
    view.window?.invalidateRestorableState()
    if let url { tab.pane.load(url) }
    guard !popupInBackground else { return }
    if !opensBehind { surface = .browser(tab.id) }
    terminals = workspace?.terminals(inDesk: deskID ?? target) ?? []
    rebuildTabBar()
    applySurface()
    if !opensBehind, url == nil, webView == nil { tab.pane.focusAddress() }
  }

  /// Every web tab worth saving, across every desk — a blank one is one keystroke to make again,
  /// so it has no slot.
  var restorableBrowserTabs: [BrowserTabState] {
    browserTabsByDesk.flatMap { deskID, tabs in
      inStripOrder(tabs, in: deskID, surface: { .browser($0.id) })
        .compactMap { tab -> BrowserTabState? in
          guard var state = tab.pane.restorableState else { return nil }
          state.deskID = deskID
          state.tabID = tab.id
          return state
        }
    }
  }

  /// Put last run's web tabs back on their desks. None loads until its tab is shown — see the
  /// pane — so a window with a dozen of them comes back as fast as one with none. A tab whose
  /// session is gone stays gone, the way a terminal's does.
  func restoreBrowserTabs(_ states: [BrowserTabState]) {
    loadViewIfNeeded()
    for state in states {
      guard workspace?.session(id: state.deskID) != nil else { continue }
      let tab = BrowserTab(
        pane: BrowserPaneViewController(restoring: state), id: state.tabID ?? UUID())
      wire(tab, in: state.deskID)
      browserTabsByDesk[state.deskID, default: []].append(tab)
    }
  }

  /// The showing desk's strip, one line per tab: its place, `●` for the one showing, its kind,
  /// and what it is of — with a restored tab nobody has opened yet marked unread. The scripting
  /// surface's handle on the desk as a whole, added for the same reason the commit tab and the
  /// files panel have theirs: the strip is buttons, so what a relaunch put back on it, in what
  /// order and open at which tab, is otherwise only checkable by clicking at coordinates.
  var tabStripReport: String {
    let order = orderedSurfaces
    // The machines on other desks, too: a machine runs whether or not its desk is the one on
    // screen, and one whose tab stood on the wrong desk was the bug this line is here to show.
    let elsewhere = machineTabsByDesk.filter { $0.key != deskID }.flatMap { desk, tabs in
      tabs.map {
        "- machine on desk \(desk.uuidString): \($0.pane.machineTitle)  \($0.pane.name)"
          + "  (\($0.pane.stateDescription))"
      }
    }
    guard !order.isEmpty else {
      return (["(no tabs)"] + elsewhere).joined(separator: "\n")
    }
    return
      (order.enumerated().map { index, item in
        let marker = item == surface ? "●" : " "
        return "\(index + 1) \(marker) \(describe(item))"
      } + elsewhere).joined(separator: "\n")
  }

  /// The right-click menu a tab carries, read off the tab itself rather than built afresh: the
  /// menu is made with the strip, so what the strip is holding is the thing to check — a menu
  /// built for the question would have hidden a Suspend left greyed by a machine that started.
  func tabMenuForScripting(place: Int) -> String? {
    let tabs = tabBar.arrangedSubviews.filter { $0.menu != nil }
    guard tabs.indices.contains(place - 1), let menu = tabs[place - 1].menu else { return nil }
    return menu.items.map { item in
      if item.isSeparatorItem { return "--" }
      let title = item.isEnabled ? item.title : "\(item.title) (disabled)"
      guard let submenu = item.submenu else { return title }
      return
        ([title]
        + submenu.items.filter { !$0.isSeparatorItem && !$0.isHidden }.map {
          "  \($0.state == .on ? "✓ " : "")\($0.title)"
        }).joined(separator: "\n")
    }.joined(separator: "\n")
  }

  private func describe(_ item: Surface) -> String {
    switch item {
    case .file(let id):
      guard let tab = fileTabs.first(where: { $0.id == id }) else { return "file" }
      // An image pane has no text to read back at all, so whether the file is one — and whether
      // it decoded — is said here or nowhere. Every built tab answers, not only the one showing:
      // a tab that has not been read yet says `(unread)` instead, which is the honest answer for
      // it, and a restored strip is exactly what this is read to check.
      let kind = tab.content.isShowingImage ? "  (image)" : ""
      let label = tab.isRendered ? "preview   " : "file      "
      let elsewhere = otherWorktreeName(of: tab).map { "  (in \($0))" } ?? ""
      return "\(label)\(tab.path)\(tab.isPending ? "  (unread)" : "")\(kind)\(elsewhere)"
    case .commit(let id):
      guard let tab = commitTabs.first(where: { $0.id == id }) else { return "commit" }
      return "commit    \(tab.oid.prefix(7))\(tab.isPending ? "  (unread)" : "")"
    case .browser(let id):
      guard let tab = browserTabs.first(where: { $0.id == id }) else { return "browser" }
      return "browser   \(tab.pane.pageTitle)"
    case .terminal(let id):
      guard let terminal = terminals.first(where: { $0.id == id }) else { return "terminal" }
      return "terminal  \(terminal.title)"
    case .mod(let id):
      guard let tab = modTabs.first(where: { $0.id == id }) else { return "mod" }
      // What it shows, one part a line, so a script can read a pane without pixels.
      let outline = tab.pane.outline.split(separator: "\n").map { "\n          \($0)" }.joined()
      return
        "mod       \(tab.pane.pane.title)  (\(tab.pane.pane.plugin))  (\(tab.pane.stateDescription))"
        + outline
    case .sideChat(let id):
      guard let tab = sideChatTabs.first(where: { $0.id == id }) else { return "side chat" }
      // Its state, then what it said last — the transcript's tail, which is what a script reads
      // to see that a question was answered.
      let said = tab.session.transcript.string.trimmingCharacters(in: .whitespacesAndNewlines)
      let tail = said.split(separator: "\n").suffix(3).map { "\n          \($0)" }.joined()
      return "side chat \(tab.session.title ?? "")  (\(tab.session.state))" + tail
    case .machine(let id):
      guard let tab = machineTabs.first(where: { $0.id == id }) else { return "machine" }
      let pending = tab.pane.isPending ? "  (unread)" : ""
      return
        "machine   \(tab.pane.machineTitle)  \(tab.pane.name)  (\(tab.pane.stateDescription))"
        + pending
    case .none:
      return "none"
    }
  }

  /// The worktree a file tab is on when that is not its session's — the name the strip puts beside
  /// the file, since the same path two checkouts apart is two different buffers. Nil for a tab on
  /// its session's worktree, and for an outside file, which belongs to no checkout at all.
  private func otherWorktreeName(of tab: FileTab) -> String? {
    guard !tab.path.hasPrefix("/"), let deskWorktreeID, tab.worktreeID != deskWorktreeID else {
      return nil
    }
    return workspace?.worktree(id: tab.worktreeID)?.displayName
  }

  /// The web tabs of the desk on screen, as text — one line each, `●` marking the one
  /// showing. The scripting surface's handle on the browser: a web tab has no text of its own to
  /// read back, and its whole job is to end up at a URL, so what the dictionary needs is the
  /// title and that URL. Without it the only way to check where a click landed is to click at
  /// coordinates, which is what the dictionary exists to avoid.
  var browserTabsReport: String {
    let tabs = browserTabs
    guard !tabs.isEmpty else { return "(no web tabs)" }
    return tabs.enumerated().map { index, tab in
      let marker = surface == .browser(tab.id) ? "●" : " "
      let shared = tab.pane.grant.map { "  (shared: \($0.level.label))" } ?? ""
      return
        "\(index + 1) \(marker) \(tab.pane.pageTitle)  \(tab.pane.currentURL?.absoluteString ?? "")\(shared)"
    }.joined(separator: "\n")
  }

  // MARK: The agent's tools

  /// A `vm_*` call from the session's agent: the machines on that session's own desk, never the
  /// one on screen, each asked about once — the same card a web tab gets, with one answer, since a
  /// command run in a machine is never only a read.
  func performMachineTool(
    _ call: HukanMCP.Call, for session: AgentSession,
    completion: @escaping (HukanMCP.Outcome) -> Void
  ) {
    let deskID = session.id
    let tabs = inStripOrder(
      machineTabsByDesk[deskID] ?? [], in: deskID, surface: { .machine($0.id) })
    if call.name == "vm_create" {
      createMachineForAgent(call, for: session, completion: completion)
      return
    }
    if call.name == "vm_list" {
      guard !tabs.isEmpty else {
        completion(
          .text("No virtual machines are open on this session's desk — vm_create makes one."))
        return
      }
      let lines = tabs.map { tab in
        let pane = tab.pane
        return [
          tab.id.uuidString, pane.machineTitle, pane.isRunning ? "running" : pane.stateDescription,
          pane.resolutionDescription, pane.agentAllowed ? "allowed" : "not allowed",
        ].joined(separator: "\t")
      }
      completion(
        .text((["id\ttemplate\tstate\tresolution\tuse"] + lines).joined(separator: "\n")))
      return
    }
    guard let id = call.string("machine").flatMap({ UUID(uuidString: $0) }),
      let tab = tabs.first(where: { $0.id == id })
    else {
      completion(.error("No such machine on this session's desk — vm_list lists the ids."))
      return
    }
    let pane = tab.pane
    if call.name == "vm_start" {
      startMachineForAgent(tab, for: session, completion: completion)
      return
    }
    // Suspending is asked every time too: someone may be working in the machine.
    if call.name == "vm_suspend" {
      guard pane.isRunning else {
        completion(.text("\(pane.machineTitle) is not running."))
        return
      }
      session.requestGrant(
        tabID: id, title: pane.machineTitle, url: "", level: .drive, machine: true, stopping: true
      ) { granted in
        guard granted != nil else {
          completion(.error("The user declined to suspend the machine."))
          return
        }
        pane.stopMachine { completion(.text("suspended — vm_start carries on from here")) }
      }
      return
    }
    // Deleting is asked every time, whatever else the agent was allowed.
    if call.name == "vm_delete" {
      session.requestGrant(
        tabID: id, title: pane.machineTitle, url: "", level: .drive, machine: true, closing: true
      ) { [weak self] granted in
        guard let self, granted != nil else {
          completion(.error("The user declined to delete the machine."))
          return
        }
        self.removeMachineTab(id, in: deskID)
        completion(.text("deleted \(id.uuidString)"))
      }
      return
    }
    if call.name == "vm_save_template" {
      guard let name = call.string("name")?.trimmingCharacters(in: .whitespaces), !name.isEmpty
      else {
        completion(.error("vm_save_template needs a name."))
        return
      }
      session.requestGrant(
        tabID: id, title: pane.machineTitle, url: name, level: .drive, machine: true, saving: true
      ) { granted in
        guard granted != nil else {
          completion(.error("The user declined to save the machine as a template."))
          return
        }
        pane.saveAsTemplate(title: name) { result in
          switch result {
          case .failure(let error):
            completion(.error(VirtualizationMachine.explain(error)))
          case .success(let template):
            Self.waitForAgent(tab) { outcome in
              if case .error = outcome { return completion(outcome) }
              completion(.text("template \(template.id.uuidString)\t\(name)"))
            }
          }
        }
      }
      return
    }
    if pane.agentAllowed {
      Self.runMachineTool(call, on: pane, completion: completion)
      return
    }
    session.requestGrant(
      tabID: id, title: pane.machineTitle, url: "", level: .drive, machine: true
    ) { [weak pane] granted in
      guard let pane, granted != nil else {
        completion(.error("The user declined to let you use this machine."))
        return
      }
      pane.agentAllowed = true
      Self.runMachineTool(call, on: pane, completion: completion)
    }
  }

  /// What each call does once the machine is the agent's to use.
  private static func runMachineTool(
    _ call: HukanMCP.Call, on pane: MachinePaneViewController,
    completion: @escaping (HukanMCP.Outcome) -> Void
  ) {
    guard let vm = pane.guestLink else {
      completion(.error("The machine is not running — vm_start starts it."))
      return
    }
    if pane.runsOnQEMU {
      if call.name == "vm_set_resolution", (call.arguments["width"] as? Int ?? 0) <= 0 {
        completion(
          .error("A Windows machine's screen cannot follow its tab; give a width and height."))
        return
      }
      if call.name == "guest_screenshot", call.arguments["window"] == nil,
        let qemu = pane.qemuMachine
      {
        qemu.screenshot { result in
          switch result {
          case .failure(let error): completion(.error(error.localizedDescription))
          case .success(let png): completion(.image(png, mimeType: "image/png"))
          }
        }
        return
      }
    }
    // The resolution is the host's to set, not the guest agent's, so it needs no agent at all.
    if call.name == "vm_set_resolution" {
      let width = (call.arguments["width"] as? Int) ?? 0
      let height = (call.arguments["height"] as? Int) ?? 0
      let size = width > 0 && height > 0 ? (width: width, height: height) : nil
      // Answered once the guest has taken it, so the screenshot that follows is the new size.
      var answered = false
      let answer: (String) -> Void = { report in
        guard !answered else { return }
        answered = true
        completion(
          .text(
            "resolution: \(pane.resolutionDescription) — \(report)"))
      }
      do {
        if size == nil {
          try pane.setResolution(nil)
          answer("the guest follows the tab")
        } else {
          try pane.setResolution(size, settled: answer)
          DispatchQueue.main.asyncAfter(deadline: .now() + 30) {
            answer("still settling after thirty seconds")
          }
        }
      } catch {
        completion(.error(error.localizedDescription))
      }
      return
    }
    if pane.isServer, Self.screenTools.contains(call.name) {
      completion(
        .error(
          "This machine was made from Ubuntu's server ISO and has no desktop — use guest_exec,"
            + " guest_read_file and guest_write_file."))
      return
    }
    let admin = call.arguments["admin"] as? Bool ?? false
    // Never dial a half that has not said hello: a connection to a port nobody listens on has
    // crashed Virtualization.framework.
    if let absence = pane.agentAbsence(admin ? "root" : "user") {
      completion(.error(absence))
      return
    }
    // A Linux guest's agent takes every screenshot itself, through its GNOME Shell extension; a
    // Windows one takes a window's, the whole screen being QEMU's to give.
    if call.name == "guest_screenshot",
      pane.kind == .linux || (pane.runsOnQEMU && call.arguments["window"] != nil)
    {
      var request: [String: Any] = ["op": "screenshot"]
      if let window = call.arguments["window"] as? Int { request["window"] = window }
      GuestAgent.request(request, to: vm) { result in
        switch result {
        case .failure(let error): completion(.error(error.localizedDescription))
        case .success(let reply):
          guard let png = (reply["data"] as? String).flatMap({ Data(base64Encoded: $0) }) else {
            completion(.error("The guest sent no picture."))
            return
          }
          completion(.image(png, mimeType: "image/png"))
        }
      }
      return
    }
    if pane.kind == .linux, call.name.hasPrefix("guest_ui_") {
      completion(
        .error(
          "A Linux guest has no accessibility tree to read here — use guest_screenshot and"
            + " guest_click."))
      return
    }
    if let request = Self.interfaceRequest(for: call) {
      GuestAgent.request(request, to: vm) { result in
        switch result {
        case .failure(let error): completion(.error(error.localizedDescription))
        case .success(let reply):
          completion(.text((reply["text"] as? String).map(clip) ?? "done"))
        }
      }
      return
    }
    switch call.name {
    case "guest_exec":
      guard let command = call.string("command") else {
        completion(.error("guest_exec needs a command."))
        return
      }
      let timeout = (call.arguments["timeout"] as? Double) ?? 600
      GuestAgent.exec(
        Self.guestCommand(command, kind: pane.kind),
        on: vm, admin: admin, cwd: call.string("cwd"),
        timeout: timeout
      ) { result in
        switch result {
        case .failure(let error): completion(.error(error.localizedDescription))
        case .success(let run):
          var text = "exit \(run.exit)\(run.timedOut ? " (timed out)" : "")"
          let out = String(decoding: run.stdout, as: UTF8.self)
          let err = String(decoding: run.stderr, as: UTF8.self)
          if !out.isEmpty { text += "\n--- stdout\n" + clip(out) }
          if !err.isEmpty { text += "\n--- stderr\n" + clip(err) }
          completion(.text(text))
        }
      }
    case "guest_read_file":
      guard let path = call.string("path") else {
        completion(.error("guest_read_file needs a path."))
        return
      }
      GuestAgent.read(path, on: vm, admin: admin) { result in
        switch result {
        case .failure(let error): completion(.error(error.localizedDescription))
        case .success(let data):
          guard !data.contains(0), let text = String(data: data, encoding: .utf8) else {
            completion(.error("\(path) is not text."))
            return
          }
          completion(.text(clip(text)))
        }
      }
    case "guest_write_file":
      guard let path = call.string("path"), let content = call.arguments["content"] as? String
      else {
        completion(.error("guest_write_file needs a path and content."))
        return
      }
      GuestAgent.write(Data(content.utf8), to: path, on: vm, admin: admin) { result in
        switch result {
        case .failure(let error): completion(.error(error.localizedDescription))
        case .success: completion(.text("wrote \(path)"))
        }
      }
    case "guest_screenshot":
      // Taken in the guest, by the agent in the user's session: what the person sees in the tab.
      let path = "/tmp/hukan-screenshot.png"
      // `-o` leaves the window's shadow out, or a picture of it would be larger than the window
      // and a position read off it would not be a position in the window.
      let scope = (call.arguments["window"] as? Int).map { ["-o", "-l\($0)"] } ?? []
      GuestAgent.exec(["screencapture", "-x"] + scope + ["-t", "png", path], on: vm) { result in
        guard case .success(let run) = result, run.exit == 0 else {
          completion(
            .error(
              "The guest could not take a screenshot. Its login window may be up, or"
                + " hukan-guest-agent may not have Screen Recording — the user can see which in"
                + " the machine's tab."))
          return
        }
        GuestAgent.read(path, on: vm) { result in
          switch result {
          case .failure(let error): completion(.error(error.localizedDescription))
          case .success(let png): completion(.image(png, mimeType: "image/png"))
          }
        }
      }
    default:
      completion(.error("Unknown tool \(call.name)."))
    }
  }

  // Internal so shell selection can be tested without a running guest.
  static func guestCommand(_ command: String, kind: MachineKind) -> [String] {
    switch kind {
    case .windows:
      return [
        "powershell.exe", "-NoProfile", "-Command",
        // Its output is otherwise in the system's code page, which is not what is read back.
        "[Console]::OutputEncoding = [Text.Encoding]::UTF8; " + command,
      ]
    // A login shell, so what the profile adds to PATH — ~/.local/bin, a toolchain's — is there.
    case .linux: return ["/bin/bash", "-lc", command]
    case .macOS: return ["/bin/zsh", "-c", command]
    }
  }

  /// The tools that read or drive a guest's screen, which a machine with no desktop answers with
  /// a refusal rather than a failure from inside the guest.
  static let screenTools: Set<String> = [
    "guest_screenshot", "guest_list_windows", "guest_click", "guest_type", "guest_key",
    "guest_ui_tree", "guest_ui_press", "guest_ui_set_value",
  ]

  /// The guest agent's request for a tool that reads or drives the interface — each is a call's
  /// arguments under the agent's own names, and nil for the tools that are not one of these.
  // Internal so tests can verify tool requests without booting a guest.
  static func interfaceRequest(for call: HukanMCP.Call) -> [String: Any]? {
    let ops = [
      "guest_list_windows": "windows", "guest_ui_tree": "ui_tree", "guest_ui_press": "ui_press",
      "guest_ui_set_value": "ui_set",
      "guest_click": "click", "guest_type": "type", "guest_key": "key",
    ]
    guard let op = ops[call.name] else { return nil }
    var request = call.arguments.filter { $0.key != "machine" }
    request["op"] = op
    // The Windows channel spends `id` on telling replies apart, so the element travels again
    // under a name of its own.
    if let element = call.arguments["id"] { request["element"] = element }
    return request
  }

  /// `vm_start`: a machine already on the desk, started and answering. Starting one runs whatever
  /// it holds, so a machine the agent has not been given is asked about first, as using it would be.
  private func startMachineForAgent(
    _ tab: MachineTab, for session: AgentSession,
    completion: @escaping (HukanMCP.Outcome) -> Void
  ) {
    let pane = tab.pane
    // A tab whose copy is gone has nothing to start: it goes, rather than standing there.
    if let machineID = pane.machineID,
      UUID(uuidString: machineID).flatMap(MachineStore.session(id:)) == nil
    {
      removeMachineTab(tab.id, in: session.id)
      completion(
        .error("That machine's copy is gone, so its tab was closed — vm_create makes one."))
      return
    }
    let start = {
      if !pane.isRunning { pane.start() }
      Self.waitForAgent(tab, completion: completion)
    }
    guard pane.agentAllowed else {
      session.requestGrant(
        tabID: tab.id, title: pane.machineTitle, url: "", level: .drive, machine: true
      ) { granted in
        guard granted != nil else {
          completion(.error("The user declined to let you use this machine."))
          return
        }
        pane.agentAllowed = true
        start()
      }
      return
    }
    start()
  }

  /// `vm_create`: a new copy of a template on the desk, started and answering. Asked about every
  /// time, since a copy made is disk spent and a guest the agent then runs.
  private func createMachineForAgent(
    _ call: HukanMCP.Call, for session: AgentSession,
    completion: @escaping (HukanMCP.Outcome) -> Void
  ) {
    let templates = MachineStore.templates()
    let wanted = call.string("template")
    let template: Machine
    if let wanted {
      guard
        let found = templates.first(where: {
          $0.id.uuidString.caseInsensitiveCompare(wanted) == .orderedSame
            || $0.manifest.title == wanted
        })
      else {
        completion(.error("No template \(wanted).\n" + Self.templateList(templates)))
        return
      }
      template = found
    } else if templates.count == 1 {
      template = templates[0]
    } else if templates.isEmpty {
      completion(
        .error(
          "There are no templates. The user makes one in Window ▸ Virtual Machines, which"
            + " takes about ten minutes."))
      return
    } else {
      completion(.error("Say which template.\n" + Self.templateList(templates)))
      return
    }
    let deskID = session.id
    session.requestGrant(
      tabID: UUID(), title: template.manifest.title, url: "", level: .drive, opening: true,
      machine: true
    ) { [weak self] granted in
      guard let self, granted != nil else {
        completion(.error("The user declined to open a virtual machine."))
        return
      }
      guard let id = self.openMachine(template: template, in: deskID),
        let tab = self.machineTabsByDesk[deskID]?.first(where: { $0.id == id })
      else {
        completion(.error("The machine could not be opened."))
        return
      }
      // The yes was to a machine the agent asked for in order to use it.
      tab.pane.agentAllowed = true
      Self.waitForAgent(tab, completion: completion)
    }
  }

  private static func templateList(_ templates: [Machine]) -> String {
    (["id\tname"] + templates.map { "\($0.id.uuidString)\t\($0.manifest.title)" })
      .joined(separator: "\n")
  }

  /// Wait until both halves of the guest agent have said hello, so the call that follows can use
  /// them at once; a machine that fails or stops on the way says why instead.
  private static func waitForAgent(
    _ tab: MachineTab, completion: @escaping (HukanMCP.Outcome) -> Void
  ) {
    let deadline = Date().addingTimeInterval(600)
    func check() {
      let pane = tab.pane
      let answer = "\(tab.id.uuidString)\t\(pane.machineTitle)\trunning"
      if pane.agentsHeard.contains("user"), pane.agentsHeard.contains("root") {
        completion(.text(answer))
      } else if pane.stateDescription.hasPrefix("failed") {
        completion(.error("\(pane.machineTitle) \(pane.stateDescription)"))
      } else if pane.stateDescription == "stopped" {
        completion(.error("\(pane.machineTitle) stopped before its agent answered."))
      } else if Date() > deadline {
        completion(
          .text(
            answer + "\n(the guest agent has not answered in ten minutes — try guest_exec later)"))
      } else {
        DispatchQueue.main.asyncAfter(deadline: .now() + 1, execute: check)
      }
    }
    check()
  }

  /// Output past this is cut, with a line saying so: a command that prints a megabyte would
  /// otherwise be a megabyte in the conversation.
  private static func clip(_ text: String) -> String {
    let limit = 100_000
    guard text.count > limit else { return text }
    return String(text.prefix(limit)) + "\n… (\(text.count - limit) more characters cut)"
  }

  /// A browser tool call from `session`, against the tabs of its own desk — not the desk on
  /// screen, which is whichever the rail has selected and may be another task's. `browser_tabs`
  /// answers from here; anything else names a tab and needs its grant, and a tab without one puts
  /// the card up on the session and holds the call until it is answered.
  func performBrowserTool(
    _ call: HukanMCP.Call, for session: AgentSession,
    completion: @escaping (HukanMCP.Outcome) -> Void
  ) {
    let deskID = session.id
    let tabs = browserTabsByDesk[deskID] ?? []
    if call.name == "browser_tabs" {
      guard !tabs.isEmpty else {
        completion(.text("No web tabs are open on this session's desk."))
        return
      }
      let lines = inStripOrder(tabs, in: deskID, surface: { .browser($0.id) }).map { tab in
        let shared = tab.pane.grant.map { "shared: \($0.level.label)" } ?? "not shared"
        let url = tab.pane.currentURL?.absoluteString ?? ""
        return "\(tab.id.uuidString)\t\(tab.pane.pageTitle)\t\(url)\t\(shared)"
      }
      completion(.text(("id\ttitle\taddress\tsharing\n" + lines.joined(separator: "\n"))))
      return
    }
    if call.name == "browser_open" {
      guard let url = call.string("url").flatMap({ URL(string: $0) }),
        BrowserEnvironment.opensAsWebTab(url)
      else {
        completion(.error("url has to be an http(s) address."))
        return
      }
      // The tab is made only once the card is answered: a tab opened and then declined would be
      // a tab nobody asked for, sitting on the strip unshared.
      session.requestGrant(
        tabID: UUID(), title: url.host ?? url.absoluteString, url: url.absoluteString,
        level: .read, opening: true
      ) { [weak self] granted in
        guard
          let self = WorkspaceWindowController.desk(for: deskID)
            ?? self.flatMap({ $0.workspace?.session(id: deskID) != nil ? $0 : nil })
        else {
          completion(.error("The desk is gone."))
          return
        }
        guard let granted else {
          completion(
            .error("The user declined to open this address. Do not try again unless they say to."))
          return
        }
        let tab = self.openBrowserTabForAgent(desk: deskID, url: url)
        tab.pane.grant = BrowserGrant(level: granted, at: url)
        tab.pane.whenSettled {
          if let failure = tab.pane.lastFailure {
            completion(
              .error("Opened tab \(tab.id.uuidString), but the page did not load: \(failure)"))
          } else {
            completion(
              .text(
                "\(tab.id.uuidString)\n\(tab.pane.pageTitle)\n\(tab.pane.currentURL?.absoluteString ?? "")"
              ))
          }
        }
      }
      return
    }
    guard let id = call.string("tab").flatMap({ UUID(uuidString: $0) }),
      let tab = tabs.first(where: { $0.id == id })
    else {
      completion(.error("No such tab on this session's desk — browser_tabs lists the ids."))
      return
    }
    let pane = tab.pane
    let needed: BrowserGrant.Level = call.name == "browser_run" ? .drive : .read
    if let grant = pane.grant, grant.allows(needed) {
      run(call, on: pane, completion: completion)
      return
    }
    // The site the card names, which is the one the answer is a grant on.
    let asked = pane.currentURL
    session.requestGrant(
      tabID: id, title: pane.pageTitle, url: asked?.absoluteString ?? "",
      level: needed
    ) { [weak self, weak pane] granted in
      guard
        let self = WorkspaceWindowController.desk(for: deskID)
          ?? self.flatMap({ $0.workspace?.session(id: deskID) != nil ? $0 : nil }),
        let pane
      else {
        completion(.error("The tab is gone."))
        return
      }
      guard let granted else {
        completion(
          .error(
            "The user declined to share this tab. Do not ask for it again unless the user says to."
          ))
        return
      }
      // Raise, never lower: a read asked for on a tab already shared for driving keeps the drive.
      if pane.grant?.allows(granted) != true { pane.share(granted, askedAt: asked) }
      guard pane.grant?.allows(needed) == true else {
        completion(
          .error(
            granted >= needed
              ? "The tab left the site the user was shown before they answered, so driving it was not allowed. Ask again."
              : "The user shared this tab for reading only; driving it was not allowed."))
        return
      }
      self.run(call, on: pane, completion: completion)
    }
  }

  /// A tab the agent asked for, on its session's desk. It is shown, when that desk is the one on
  /// screen: the card was just answered yes, so the tab appearing is the person's answer being
  /// carried out and not the agent taking the desk — opened behind, it sat on the strip unread
  /// until clicked, which read as the open not having happened. On a desk that is not on screen it
  /// is added the way a restored tab is, and waits there: which desk is showing is the rail's
  /// selection, and that is not the agent's to move. An address already open is that tab, not a
  /// second one.
  private func openBrowserTabForAgent(desk: UUID, url: URL) -> BrowserTab {
    loadViewIfNeeded()
    let tab: BrowserTab
    if let existing = (browserTabsByDesk[desk] ?? []).first(where: { $0.pane.currentURL == url }) {
      tab = existing
    } else {
      tab = BrowserTab(pane: BrowserPaneViewController())
      wire(tab, in: desk)
      browserTabsByDesk[desk, default: []].append(tab)
      view.window?.invalidateRestorableState()
      tab.pane.load(url)
    }
    if desk == deskID {
      surface = .browser(tab.id)
      rebuildTabBar()
      applySurface()
    }
    return tab
  }

  /// A call whose grant is settled. Reads wait for the page to be there — a restored tab may be
  /// loading for the first time — and a navigation waits for what it loaded, and reports the
  /// error page's reason rather than the error page.
  private func run(
    _ call: HukanMCP.Call, on pane: BrowserPaneViewController,
    completion: @escaping (HukanMCP.Outcome) -> Void
  ) {
    func heading() -> String {
      "\(pane.pageTitle)\n\(pane.currentURL?.absoluteString ?? "")"
    }
    switch call.name {
    case "browser_read":
      pane.whenSettled {
        pane.readText(selector: call.string("selector")) { result in
          switch result {
          case .success(let text):
            completion(.text(heading() + "\n\n" + Self.capped(text, at: 60_000)))
          case .failure(let error):
            completion(.error(error.localizedDescription))
          }
        }
      }
    case "browser_navigate":
      guard let url = call.string("url").flatMap({ URL(string: $0) }),
        BrowserEnvironment.opensAsWebTab(url)
      else {
        completion(.error("url has to be an http(s) address."))
        return
      }
      pane.load(url)
      pane.whenSettled {
        if let failure = pane.lastFailure {
          completion(.error("The page did not load: \(failure)"))
        } else {
          completion(.text(heading()))
        }
      }
    case "browser_screenshot":
      pane.whenSettled {
        pane.snapshot { result in
          switch result {
          case .success(let png): completion(.image(png, mimeType: "image/png"))
          case .failure(let error): completion(.error(error.localizedDescription))
          }
        }
      }
    case "browser_run":
      guard let code = call.string("javascript") else {
        completion(.error("javascript is required."))
        return
      }
      pane.runScript(code) { result in
        switch result {
        case .success(let value): completion(.text(Self.capped(value, at: 20_000)))
        case .failure(let error): completion(.error(error.localizedDescription))
        }
      }
    default:
      completion(.error("No such tool: \(call.name)"))
    }
  }

  /// A page is longer than a context window wants to be handed at once — hukan measures that
  /// window in the session header — so a read is cut, and says so, the way the commit tab caps
  /// a file.
  private static func capped(_ text: String, at limit: Int) -> String {
    guard text.count > limit else { return text }
    return String(text.prefix(limit))
      + "\n\n[cut at \(limit) characters — narrow the read with a selector]"
  }

  /// The web tab showing right now — what a script loads an address into.
  var selectedBrowserPane: BrowserPaneViewController? {
    guard case .browser(let id) = surface else { return nil }
    return browserTabs.first { $0.id == id }?.pane
  }

  private func wire(_ tab: BrowserTab, in deskID: UUID) {
    addChild(tab.pane)
    let id = tab.id
    // A page retitles itself several times while it loads. That relabels one tab in place
    // rather than rebuilding the strip — the commit tab's stance, that what is on screen is
    // what gets built — and marks the window's state stale, since the address moved too.
    tab.pane.onTitleChange = { [weak self] in
      guard let self else { return }
      if let button = self.tabButtons[.browser(id)] {
        button.title = tab.pane.pageTitle
        button.toolTip = tab.pane.currentURL?.absoluteString
      }
      self.view.window?.invalidateRestorableState()
    }
    tab.pane.onOpenPopup = { [weak self] popup in
      guard let self, self.workspace?.session(id: deskID) != nil else { return false }
      self.openBrowser(desk: deskID, webView: popup)
      return true
    }
    // A link ⌘-clicked in the page becomes a tab of the desk the page belongs to — behind the one
    // being read, or in front when ⇧ was held with it.
    tab.pane.onOpenInNewTab = { [weak self] url, background in
      guard let self, self.workspace?.session(id: deskID) != nil else { return }
      self.openBrowser(desk: deskID, url: url, inBackground: background)
    }
    tab.pane.onGrantChange = { [weak self] in
      guard let self, deskID == self.deskID else { return }
      self.rebuildTabBar()
    }
    tab.pane.onClose = { [weak self] in
      guard let self else { return }
      // The tab may be on a desk not on screen (a background popup closing itself), so it is
      // removed from its own bucket rather than through the strip's close.
      var tabs = self.browserTabsByDesk[deskID] ?? []
      guard let index = tabs.firstIndex(where: { $0.id == id }) else { return }
      let previous = self.orderedSurfaces
      tabs[index].pane.close()
      tabs.remove(at: index)
      self.browserTabsByDesk[deskID] = tabs
      self.view.window?.invalidateRestorableState()
      guard deskID == self.deskID else { return }
      self.reconcileSurface(previous: previous)
      self.rebuildTabBar()
      self.applySurface()
    }
  }

  /// Show a just-created terminal and hand it the keyboard.
  func open(terminalID: UUID) {
    surface = .terminal(terminalID)
    reload(deskID: deskID)
    if let terminal = terminals.first(where: { $0.id == terminalID }) {
      view.window?.makeFirstResponder(terminal.view)
    }
  }

  /// ⌘W: close the active tab — a file (after the unsaved-edit prompt) or a terminal. Returns
  /// whether there was one to close, so the menu action is a no-op on an empty desk.
  @discardableResult
  /// Every unsaved edit on the desk, asked about before the window goes — the same Save / Don't
  /// Save / Cancel a closing tab gets, since closing the window closes every tab. False when one
  /// of them was cancelled, which the window and the app both read as "do not close after all".
  ///
  /// It is what makes restoring file tabs honest: hukan keeps no copy of an unsaved buffer, so
  /// without this a quit dropped the edit and put the tab back on the file as it had been left on
  /// disk. Across every desk, not only the one showing — the alert names the file, and the tab is
  /// selected first when it is on the desk in front of you, so a Cancel lands on it.
  func confirmClosingWindow() -> Bool {
    confirmClosingFileTabs { _, _ in true }
  }

  /// The same questions, asked only of what is about to go without its tabs being closed one by
  /// one: a deleted session's desk, or a closing repository's — every desk of the sessions in it,
  /// and any other desk's tab on one of its worktrees. Both used to drop the edit unasked.
  func confirmClosing(desks: Set<UUID>, worktrees: Set<UUID> = []) -> Bool {
    confirmClosingFileTabs { deskID, worktreeID in
      desks.contains(deskID) || worktrees.contains(worktreeID)
    }
  }

  /// Whether a session's desk holds a file tab with an unsaved edit — asked, without asking
  /// anyone, by an agent's `delete_session`, which skips such a session rather than putting the
  /// save question up modally over the window.
  func hasUnsavedEdit(inDesk deskID: UUID) -> Bool {
    (fileTabsByDesk[deskID] ?? []).contains { $0.content.hasUnsavedEdit }
  }

  /// Whether any desk's tab holds an unsaved edit to a file of one of `worktreeIDs`.
  func hasUnsavedEdit(inWorktrees worktreeIDs: Set<UUID>) -> Bool {
    fileTabsByDesk.values.joined().contains {
      worktreeIDs.contains($0.worktreeID) && $0.content.hasUnsavedEdit
    }
  }

  private func confirmClosingFileTabs(where closing: (UUID, UUID) -> Bool) -> Bool {
    let previous = surface
    for (deskID, tabs) in fileTabsByDesk {
      for tab in tabs where tab.content.hasUnsavedEdit && closing(deskID, tab.worktreeID) {
        if deskID == self.deskID {
          surface = .file(tab.id)
          rebuildTabBar()
          applySurface()
        }
        guard tab.content.confirmLeavingCurrentFile() else { return false }
      }
    }
    guard surface != previous else { return true }
    surface = previous
    rebuildTabBar()
    applySurface()
    return true
  }

  func closeActiveTab() -> Bool {
    guard surface != .none else { return false }
    closeTabs([surface])
    return true
  }

  /// Close every tab in `targets`, in strip order — one tab for ⌘W and the ✕, a sweep for the
  /// tab menu's Close Others / to the Right / All. A cancelled unsaved-edit prompt stops the
  /// sweep where it stands rather than rolling on: the Cancel answered for the gesture, not for
  /// that one file.
  private func closeTabs(_ targets: [Surface]) {
    let previous = orderedSurfaces
    for target in targets {
      if !close(target) { break }
    }
    reconcileSurface(previous: previous)
    rebuildTabBar()
    applySurface()
    // The last tab gone, the desk has nothing left to be given the window for.
    if isMaximized, surface == .none { onSetMaximized?(false) }
  }

  /// Remove one tab, whichever kind, leaving the selection to the caller. Returns false only
  /// when a file's unsaved edit was kept by Cancel — the one thing that can refuse.
  private func close(_ target: Surface) -> Bool {
    switch target {
    case .none:
      return true
    case .terminal(let id):
      workspace?.removeTerminal(id: id)
      terminals = deskID.flatMap { workspace?.terminals(inDesk: $0) } ?? []
      return true
    case .file(let id):
      guard let deskID, var tabs = fileTabsByDesk[deskID],
        let index = tabs.firstIndex(where: { $0.id == id })
      else { return true }
      // A pending edit gets Save / Don't Save / Cancel before the tab goes.
      guard tabs[index].content.confirmLeavingCurrentFile() else { return false }
      let closed = tabs[index]
      closed.content.removeFromParent()
      tabs.remove(at: index)
      fileTabsByDesk[deskID] = tabs
      // A preview closing is not the editor exiting: an `edit … waiting` is waiting on the source.
      if !closed.isRendered { onFileTabClosed?(closed.worktreeID, closed.path) }
      return true
    case .machine(let id):
      guard let deskID, var tabs = machineTabsByDesk[deskID],
        let index = tabs.firstIndex(where: { $0.id == id })
      else { return true }
      // Closing the tab is deleting the machine — the copy is the tab's and nothing else holds
      // it — so it is asked, the way a file's unsaved edit is.
      let pane = tabs[index].pane
      if pane.machineID != nil {
        let alert = NSAlert()
        alert.messageText = "Delete the virtual machine “\(pane.machineTitle)”?"
        alert.informativeText =
          "This session's copy is stopped and deleted from this Mac, with everything"
          + " done inside it. The template is not touched."
        alert.addButton(withTitle: "Delete")
        alert.addButton(withTitle: "Cancel")
        alert.buttons.first?.hasDestructiveAction = true
        guard alert.runModal() == .alertFirstButtonReturn else { return false }
      }
      removeMachineTab(id, in: deskID)
      return true
    case .sideChat(let id):
      guard let deskID, var tabs = sideChatTabsByDesk[deskID],
        let index = tabs.firstIndex(where: { $0.id == id })
      else { return true }
      retire(tabs[index])
      tabs.remove(at: index)
      sideChatTabsByDesk[deskID] = tabs
      return true
    case .mod(let id):
      // The pane is the engine's: closing the tab asks it to close the pane, and the tab goes now
      // rather than when the roster comes back. A mod that refuses has its pane put back by the
      // roster the engine pushes.
      guard let deskID, var tabs = modTabsByDesk[deskID],
        let index = tabs.firstIndex(where: { $0.id == id })
      else { return true }
      let pane = tabs[index].pane
      pane.removeFromParent()
      tabs.remove(at: index)
      modTabsByDesk[deskID] = tabs
      workspace?.session(id: deskID)?.closeModPane(pane.pane.id)
      return true
    case .commit(let id):
      guard let deskID, var tabs = commitTabsByDesk[deskID],
        let index = tabs.firstIndex(where: { $0.id == id })
      else { return true }
      // Nothing to save: a commit is finished, so it just goes.
      tabs[index].content.removeFromParent()
      tabs.remove(at: index)
      commitTabsByDesk[deskID] = tabs
      return true
    case .browser(let id):
      guard let deskID, var tabs = browserTabsByDesk[deskID],
        let index = tabs.firstIndex(where: { $0.id == id })
      else { return true }
      tabs[index].pane.close()
      tabs.remove(at: index)
      browserTabsByDesk[deskID] = tabs
      view.window?.invalidateRestorableState()
      return true
    }
  }

  /// An agent edited the worktree on disk: refresh the open files that moved, in place, keeping
  /// each where it was scrolled (a dirty buffer is left alone — see the content pane).
  ///
  /// `changed` is nil when what moved could not be placed — a commit, a staging — and every tab
  /// has to be re-read. Otherwise only the tabs named: re-reading a file is a whole-file parse
  /// and a highlight, and it drops the selection with it, so a tab nobody wrote to must not pay
  /// for a tab somebody did.
  ///
  /// `worktreeID` is the worktree that moved: the desk on screen may hold a tab on another one,
  /// and a path relative to this worktree says nothing about that tab.
  ///
  /// Every desk's tabs on that worktree are told, and only the showing desk's read: a pane off
  /// screen notes the change and spends it when its desk comes up (`catchUpWithDisk`), which is
  /// what keeps the parse where somebody is looking while leaving no tab stale. Telling only the
  /// showing desk was the bug — a desk is a session's, so two sessions in one checkout each hold
  /// their own tab on the file an agent just wrote, and the one not on screen kept the text it
  /// was opened with for as long as the window lived.
  func refreshOpenFiles(worktreeID: UUID, changed: Set<String>? = nil) {
    let showing = Set((deskID.flatMap { fileTabsByDesk[$0] } ?? []).map(\.id))
    // A restored tab nobody has opened has nothing read to refresh; it reads the file when it is
    // looked at, which is later than this and so newer.
    for tab in fileTabs(onWorktree: worktreeID)
    where !tab.isPending && (changed == nil || changed?.contains(tab.path) == true) {
      tab.content.noteDiskChange()
      guard showing.contains(tab.id) else { continue }
      tab.content.catchUpWithDisk()
      if tab.isRendered, let deskID { followBuffer(of: tab, in: deskID) }
    }
  }

  /// A desk coming on screen takes whatever moved on disk while it was away: a clean buffer
  /// re-reads where it was scrolled, a dirty one keeps its edit and its mark. A no-op per tab
  /// with nothing noted, which is nearly always, so it costs the walk and no more.
  private func catchUpWithDisk() {
    for tab in fileTabs where !tab.isPending { tab.content.catchUpWithDisk() }
  }

  /// Every file tab on a worktree, whichever desk it stands on — what a write to that worktree's
  /// files reaches.
  private func fileTabs(onWorktree worktreeID: UUID) -> [FileTab] {
    fileTabsByDesk.values.flatMap { $0 }.filter { $0.worktreeID == worktreeID }
  }

  /// The files panel renamed something. A tab is keyed by its path, so every tab on the renamed
  /// file — or under the renamed directory — follows it, on every desk; nothing is closed, since
  /// the text is exactly where it was, one name along.
  func fileRenamed(worktreeID: UUID, from: String, to: String) {
    var moved = false
    for tab in fileTabs(onWorktree: worktreeID) {
      guard let path = Self.repath(tab.path, from: from, to: to) else { continue }
      let previous = tab.path
      tab.path = path
      // A restored tab that has not been read yet only needs the new name: it opens on it.
      if !tab.isPending { tab.content.renamed(to: path) }
      if !tab.isRendered { onFileTabRenamed?(worktreeID, previous, path) }
      moved = true
    }
    guard moved else { return }
    rebuildTabBar()
  }

  /// The files panel deleted something. A tab showing a file that no longer exists has nothing
  /// left to show, so it goes — without the unsaved-edit prompt `close` would put in front of
  /// it, which would be offering to save an edit back to a path the person has just removed.
  func fileDeleted(worktreeID: UUID, path: String) {
    let previous = orderedSurfaces
    let doomed = fileTabs(onWorktree: worktreeID).filter {
      Self.repath($0.path, from: path, to: path) != nil
    }
    guard !doomed.isEmpty else { return }
    for tab in doomed { tab.content.removeFromParent() }
    let gone = Set(doomed.map(\.id))
    for deskID in fileTabsByDesk.keys { fileTabsByDesk[deskID]?.removeAll { gone.contains($0.id) } }
    for tab in doomed where !tab.isRendered { onFileTabClosed?(worktreeID, tab.path) }
    reconcileSurface(previous: previous)
    rebuildTabBar()
    applySurface()
    if isMaximized, surface == .none { onSetMaximized?(false) }
  }

  /// `path` rewritten if it is `from` or sits under it, nil if the rename does not reach it.
  /// The directory test is on the separator, so renaming `Sources` does not claim `Sources.md`.
  private static func repath(_ path: String, from: String, to: String) -> String? {
    if path == from { return to }
    guard path.hasPrefix(from + "/") else { return nil }
    return to + path.dropFirst(from.count)
  }

  // MARK: Surface bookkeeping

  /// Drop the current surface if its tab no longer exists, then land on its neighbour: the tab
  /// that stood to its right in the strip as it was — a browser's rule, and the one that reads
  /// right whatever order dragging has made — else the one to its left. `previous` is the strip
  /// before the change; without it (the worktree switched out from under the desk) the landing
  /// is the last tab, and with nothing left it is nothing.
  private func reconcileSurface(previous: [Surface] = []) {
    let order = orderedSurfaces
    guard !order.contains(surface) else { return }
    if let index = previous.firstIndex(of: surface),
      let neighbour = previous[index...].first(where: order.contains)
        ?? previous[..<index].last(where: order.contains)
    {
      surface = neighbour
    } else {
      surface = order.last ?? .none
    }
  }

  /// Drop the desks of sessions that are gone — deleted, or taken with their repository — and,
  /// on the desks left, the file tabs on a worktree git no longer lists, which have no file left
  /// to show.
  private func pruneClosedDesks() {
    guard let workspace else { return }
    let live = Set(workspace.sessions.map(\.id))
    let worktrees = Set(workspace.worktrees.map(\.id))
    for key in fileTabsByDesk.keys where !live.contains(key) {
      for tab in fileTabsByDesk[key] ?? [] { tab.content.removeFromParent() }
      fileTabsByDesk[key] = nil
    }
    for key in fileTabsByDesk.keys {
      let orphaned = (fileTabsByDesk[key] ?? []).filter { !worktrees.contains($0.worktreeID) }
      guard !orphaned.isEmpty else { continue }
      for tab in orphaned { tab.content.removeFromParent() }
      let gone = Set(orphaned.map(\.id))
      fileTabsByDesk[key]?.removeAll { gone.contains($0.id) }
    }
    for key in browserTabsByDesk.keys where !live.contains(key) {
      for tab in browserTabsByDesk[key] ?? [] { tab.pane.close() }
      browserTabsByDesk[key] = nil
    }
    for key in commitTabsByDesk.keys where !live.contains(key) {
      for tab in commitTabsByDesk[key] ?? [] { tab.content.removeFromParent() }
      commitTabsByDesk[key] = nil
    }
    // A session gone takes its tabs, but not its machines: closing a repository is not a decision
    // to delete what ran in it, so the machines are saved and kept on disk. Deleting the session
    // is, and has already taken them (`deleteMachines(ofSession:)`) before this runs.
    for key in modTabsByDesk.keys where !live.contains(key) {
      for tab in modTabsByDesk[key] ?? [] { tab.pane.removeFromParent() }
      modTabsByDesk[key] = nil
    }
    for key in sideChatTabsByDesk.keys where !live.contains(key) {
      for tab in sideChatTabsByDesk[key] ?? [] { retire(tab) }
      sideChatTabsByDesk[key] = nil
    }
    for key in machineTabsByDesk.keys where !live.contains(key) {
      for tab in machineTabsByDesk[key] ?? [] {
        tab.pane.retire(deleting: false)
        tab.pane.removeFromParent()
      }
      machineTabsByDesk[key] = nil
    }
    for key in tabOrderByDesk.keys where !live.contains(key) { tabOrderByDesk[key] = nil }
    for key in surfaceByDesk.keys where !live.contains(key) { surfaceByDesk[key] = nil }
  }

  // MARK: Tab strip

  private func rebuildTabBar() {
    // What is on the strip, and which of it is showing, is what comes back after a relaunch — and
    // every act that moves either rebuilds the strip, so one call here covers the lot. A tab
    // renaming itself as its page loads does not, which is why the browser marks it too.
    view.window?.invalidateRestorableState()
    for arranged in tabBar.arrangedSubviews {
      tabBar.removeArrangedSubview(arranged)
      arranged.removeFromSuperview()
    }
    tabButtons = [:]
    selectedTabView = nil
    let files = fileTabs
    let commits = commitTabs
    let browsers = browserTabs
    // Show the strip whenever anything is open, a lone file included — making a single tab the one
    // case that hides its own tab (and the `+` with it) was the odd exception. Only nothing open
    // collapses it.
    let machines = machineTabs
    let mods = modTabs
    let sideChats = sideChatTabs
    let total = tabCount
    defer { onTabsChanged?() }
    guard total > 0 else {
      tabScroll.isHidden = true
      plusButton.isHidden = true
      hairline.isHidden = true
      // Empty stacks still reserve their vertical insets. Drop the padding
      // before collapsing the last tab, including a temporary side chat.
      tabBar.edgeInsets = NSEdgeInsets()
      tabBarHeight.constant = 0
      return
    }
    tabScroll.isHidden = false
    plusButton.isHidden = false
    hairline.isHidden = false
    tabBarHeight.constant = 30
    tabBar.edgeInsets = NSEdgeInsets(top: 3, left: 6, bottom: 3, right: 6)

    var tabs: [NSView] = []
    // One running index across the four kinds. A tab's identity in the strip is its position in
    // `orderedSurfaces`, which is what ⌃⇥, ⌘1…⌘9, a drag and the tab menu's "Close to the Right"
    // all count in — so every control on a tab carries that number and nothing else.
    let order = orderedSurfaces
    if let deskID { tabOrderByDesk[deskID] = order }
    for (index, item) in order.enumerated() {
      switch item {
      case .file(let id):
        guard let file = files.first(where: { $0.id == id }) else { continue }
        // The dot for an unsaved edit rides in front of the name. It is the whole of what the
        // editor's own header used to say that the tab did not, and it belongs here, next to the
        // ✕ that would discard it. A tab on another worktree than its session's says which after
        // it, since the same name two checkouts apart is a different buffer.
        let elsewhere = otherWorktreeName(of: file)
        let name =
          (file.path as NSString).lastPathComponent + (elsewhere.map { " — \($0)" } ?? "")
        // A preview wears the glyph for rendered text, which is what tells it from the source tab
        // of the same name beside it; it has no edit of its own to put a dot up for. A source tab
        // whose file moved on disk under the edit it is holding wears the warning instead — the
        // state ⌘S is about to ask about, said where the dot and the ✕ already are.
        let stale = file.content.hasDiskChangeUnderEdit
        let symbol = file.isRendered ? "doc.richtext" : stale ? "exclamationmark.triangle" : nil
        let tab = makeTab(
          index: index, title: (file.content.hasUnsavedEdit ? "• " : "") + name,
          image: symbol.flatMap {
            NSImage(
              systemSymbolName: $0,
              accessibilityDescription: file.isRendered ? "Preview" : "Changed on disk")
          },
          selected: surface == item, preview: file.isPreview)
        tab.toolTip =
          (file.isRendered ? "Preview of \(file.path)" : file.path)
          + (elsewhere.map { " in \($0)" } ?? "")
          + (stale ? " — changed on disk since this edit" : "")
        tabs.append(tab)
      case .commit(let id):
        guard let commit = commits.first(where: { $0.id == id }) else { continue }
        let tab = makeTab(
          index: index, title: commit.content.tabTitle,
          image: NSImage(
            systemSymbolName: "point.3.filled.connected.trianglepath.dotted",
            accessibilityDescription: nil),
          selected: surface == item, preview: commit.isPreview)
        tab.toolTip = commit.oid
        tabs.append(tab)
      case .browser(let id):
        guard let browser = browsers.first(where: { $0.id == id }) else { continue }
        // Every web tab wears the same globe, so the address is what tells three GitHub tabs
        // apart — on the tooltip, where a file tab keeps its path. A tab the agent has been
        // given wears the pane's own glyph instead — the sparkles, or the wand once it may act —
        // so which tabs it can see reads off the strip whichever one is showing.
        let symbol =
          browser.pane.grant.map { $0.level == .drive ? "wand.and.sparkles" : "sparkles" }
          ?? "globe"
        let tab = makeTab(
          index: index, title: browser.pane.pageTitle,
          image: NSImage(systemSymbolName: symbol, accessibilityDescription: nil),
          selected: surface == item, surface: item)
        tab.toolTip = browser.pane.currentURL?.absoluteString
        tabs.append(tab)
      case .terminal(let id):
        guard let terminal = terminals.first(where: { $0.id == id }) else { continue }
        tabs.append(
          makeTab(
            index: index, title: terminal.title,
            image: NSImage(systemSymbolName: "terminal", accessibilityDescription: nil),
            selected: surface == item))
      case .mod(let id):
        guard let mod = mods.first(where: { $0.id == id }) else { continue }
        let tab = makeTab(
          index: index, title: mod.pane.pane.title,
          image: NSImage(systemSymbolName: "puzzlepiece.extension", accessibilityDescription: nil),
          selected: surface == item)
        tab.toolTip = "\(mod.pane.pane.title) — \(mod.pane.pane.plugin)"
        tabs.append(tab)
      case .sideChat(let id):
        guard let chat = sideChats.first(where: { $0.id == id }) else { continue }
        let tab = makeTab(
          index: index, title: Self.sideChatLabel(chat.session),
          image: NSImage(
            systemSymbolName: "bubble.left.and.bubble.right", accessibilityDescription: nil),
          selected: surface == item, surface: item)
        tab.toolTip = "Side chat — reads only, and is gone once closed"
        tabs.append(tab)
      case .machine(let id):
        guard let machine = machines.first(where: { $0.id == id }) else { continue }
        let tab = makeTab(
          index: index, title: machine.pane.tabTitle,
          image: NSImage(systemSymbolName: "desktopcomputer", accessibilityDescription: nil),
          selected: surface == item)
        tab.toolTip = machine.pane.machineTitle
        tabs.append(tab)
      case .none:
        continue
      }
    }
    // A thin rule between adjacent tabs so the boundaries read even when none is selected.
    for (i, tab) in tabs.enumerated() {
      if i > 0 { tabBar.addArrangedSubview(tabSeparator()) }
      tabBar.addArrangedSubview(tab)
    }
    tabBar.tabViews = tabs

    // The flexible tail the `.fill` distribution stretches into, so leftover width lands here
    // rather than on a tab. It hugs and resists compression at the floor priority, so it is both
    // the first thing to grow when there is room and the first to collapse when there is not —
    // past which the strip scrolls rather than the labels giving way.
    let spacer = NSView()
    spacer.setContentHuggingPriority(NSLayoutConstraint.Priority(1), for: .horizontal)
    spacer.setContentCompressionResistancePriority(NSLayoutConstraint.Priority(1), for: .horizontal)
    tabBar.addArrangedSubview(spacer)
    revealSelectedTab()
  }

  /// Scroll the selected tab back into sight. The strip scrolls now, so the tab ⌃⇥ or ⌘1…⌘9 just
  /// moved to can be off the end of the column — and a selection that cannot be seen is the same
  /// as no selection at all. Only the strip is laid out, not the desk under it: the surface being
  /// swapped in is far more expensive than the row naming it.
  private func revealSelectedTab() {
    guard let tab = selectedTabView, !tabScroll.isHidden else { return }
    tabScroll.layoutSubtreeIfNeeded()
    // A tab's own bounds stop at its edge; widened, the scroll leaves a hair of the neighbour
    // showing, which is what says there is more of the strip in that direction.
    tab.scrollToVisible(tab.bounds.insetBy(dx: -12, dy: 0))
  }

  /// One tab: a clickable label (icon + title) and a close ✕, wrapped so the selected one can wear
  /// a rounded background — the boundary and the selection both read at a glance. `index` is the
  /// tab's place in the strip, and every control built here carries it: what a click, a ✕ or a
  /// menu item acts on is read back out of `orderedSurfaces`, which is rebuilt with the strip.
  private func makeTab(
    index: Int, title: String, image: NSImage?, selected: Bool, preview: Bool = false,
    surface: Surface? = nil
  ) -> NSView {
    let button = TabLabelButton()
    if let surface { tabButtons[surface] = button }
    button.title = title
    button.image = image
    button.imagePosition = image == nil ? .noImage : .imageLeading
    button.isBordered = false
    button.bezelStyle = .accessoryBarAction
    // A preview tab reads in italic, the way an editor marks the not-yet-committed one.
    let base = NSFont.systemFont(ofSize: 11, weight: selected ? .semibold : .regular)
    button.font =
      preview ? NSFontManager.shared.convert(base, toHaveTrait: .italicFontMask) : base
    button.contentTintColor = selected ? .labelColor : .secondaryLabelColor
    button.lineBreakMode = .byTruncatingMiddle
    button.tag = index
    button.target = self
    button.action = #selector(selectTab(_:))
    button.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    // Cap the title so one long filename cannot eat the strip while others are pushed to a sliver;
    // `.byTruncatingMiddle` keeps the extension visible past the cap.
    button.widthAnchor.constraint(lessThanOrEqualToConstant: 220).isActive = true

    let closeButton = NSButton()
    closeButton.image = NSImage(systemSymbolName: "xmark", accessibilityDescription: "Close")
    closeButton.imagePosition = .imageOnly
    closeButton.isBordered = false
    closeButton.bezelStyle = .accessoryBarAction
    closeButton.symbolConfiguration = .init(pointSize: 8, weight: .semibold)
    closeButton.contentTintColor = .tertiaryLabelColor
    closeButton.toolTip = "Close"
    closeButton.tag = index
    closeButton.target = self
    closeButton.action = #selector(closeTabFromStrip(_:))
    closeButton.setContentHuggingPriority(.required, for: .horizontal)

    let row = NSStackView(views: [button, closeButton])
    row.orientation = .horizontal
    row.alignment = .centerY
    row.spacing = 3
    row.translatesAutoresizingMaskIntoConstraints = false

    let tab = LayerSurface()
    tab.wantsLayer = true
    if selected {
      tab.paintLayer = {
        $0.backgroundColor = NSColor.unemphasizedSelectedContentBackgroundColor.cgColor
      }
      tab.layer?.cornerRadius = 5
    }
    tab.addSubview(row)
    button.tabView = tab
    tab.setContentHuggingPriority(.defaultHigh, for: .horizontal)
    NSLayoutConstraint.activate([
      row.leadingAnchor.constraint(equalTo: tab.leadingAnchor, constant: 7),
      row.trailingAnchor.constraint(equalTo: tab.trailingAnchor, constant: -6),
      row.topAnchor.constraint(equalTo: tab.topAnchor, constant: 2),
      row.bottomAnchor.constraint(equalTo: tab.bottomAnchor, constant: -2),
    ])
    // The same menu on all three: AppKit pops the menu of the view the right-click landed on,
    // and that is as often the label or the ✕ as the tab's own padding around them.
    let menu = tabMenu(index: index, preview: preview)
    tab.menu = menu
    button.menu = menu
    closeButton.menu = menu
    if selected { selectedTabView = tab }
    return tab
  }

  /// A tab's right-click menu: the four ways to close from here, "Keep Open" while the tab is
  /// still a preview, and the maximize toggle a double-click also reaches. Built with the strip
  /// — which is rebuilt whenever anything moves, the maximized state included — so an item can
  /// state plainly whether it applies rather than being greyed from a validator somewhere else.
  private func tabMenu(index: Int, preview: Bool) -> NSMenu {
    let menu = NSMenu()
    menu.autoenablesItems = false
    let count = tabCount
    func add(_ title: String, _ action: Selector, enabled: Bool = true) {
      let item = menu.addItem(withTitle: title, action: action, keyEquivalent: "")
      item.target = self
      item.tag = index
      item.isEnabled = enabled
    }
    add("Close", #selector(closeTabFromMenu(_:)))
    add("Close Others", #selector(closeOtherTabs(_:)), enabled: count > 1)
    add("Close to the Right", #selector(closeTabsToTheRight(_:)), enabled: index < count - 1)
    add("Close All", #selector(closeAllTabs(_:)))
    menu.addItem(.separator())
    // Only a preview tab has anything to keep open; the rest already are.
    if preview { add("Keep Open", #selector(keepTabOpen(_:))) }
    add(isMaximized ? "Restore Layout" : "Maximize Tab", #selector(toggleMaximized(_:)))
    // A machine's screen: follow the tab, or hold the guest at a size and scale it into the tab.
    if orderedSurfaces.indices.contains(index), case .machine(let id) = orderedSurfaces[index],
      let pane = machineTabs.first(where: { $0.id == id })?.pane
    {
      menu.addItem(.separator())
      let resolution = NSMenu()
      let fit = resolution.addItem(
        withTitle: "Fit to Tab", action: #selector(setMachineResolution(_:)), keyEquivalent: "")
      fit.target = self
      fit.representedObject = id
      fit.state = pane.fixedResolution == nil ? .on : .off
      fit.isHidden = pane.runsOnQEMU
      resolution.addItem(.separator())
      for (width, height) in MachinePaneViewController.fixedResolutions {
        let item = resolution.addItem(
          withTitle: "\(width) × \(height)", action: #selector(setMachineResolution(_:)),
          keyEquivalent: "")
        item.target = self
        item.representedObject = id
        item.tag = width << 16 | height
        item.state = pane.fixedResolution.map { $0 == (width, height) } == true ? .on : .off
      }
      menu.addItem(withTitle: "Resolution", action: nil, keyEquivalent: "").submenu = resolution
      // Suspend saves it where it is and stops it, which gives its slot back: macOS runs two macOS
      // guests at once, and closing the tab would delete the copy rather than set it aside. A
      // stopped machine offers Start in the same place instead; one on its way up or down offers
      // nothing it could take yet. A machine with a GPU has no state to save, so it cannot be
      // suspended: the item stays, off, rather than doing something else under the same place.
      let stopped = pane.isStopped && !pane.isRunning
      let power = menu.addItem(
        withTitle: stopped ? "Start" : "Suspend",
        action: stopped
          ? #selector(startMachineFromMenu(_:)) : #selector(suspendMachineFromMenu(_:)),
        keyEquivalent: "")
      power.target = self
      power.representedObject = id
      power.isEnabled = stopped || pane.isRunning
      let save = menu.addItem(
        withTitle: "Save as Template…", action: #selector(saveMachineAsTemplate(_:)),
        keyEquivalent: "")
      save.target = self
      save.representedObject = id
    }
    // A Markdown file's two faces, each offering the other: the source opens its preview, and
    // the preview opens the source where it is being read.
    let order = orderedSurfaces
    if order.indices.contains(index), case .file(let id) = order[index],
      let file = fileTabs.first(where: { $0.id == id }), Self.isMarkdown(file.path)
    {
      menu.addItem(.separator())
      if file.isRendered {
        add("Open Source", #selector(openSourceFromMenu(_:)))
      } else {
        add("Open Preview", #selector(openPreviewFromMenu(_:)))
      }
    }
    // A web tab's share with the agent, spelled out: the glyph on its bar is the read and the
    // withdrawal, and driving is otherwise only offered by the card that asks for it.
    if order.indices.contains(index), case .browser(let id) = order[index],
      let tab = browserTabs.first(where: { $0.id == id })
    {
      menu.addItem(.separator())
      let level = tab.pane.grant?.level
      add("Let the Agent Read", #selector(shareTabForReading(_:)), enabled: level == nil)
      add("Let the Agent Drive", #selector(shareTabForDriving(_:)), enabled: level != .drive)
      add("Stop Sharing with the Agent", #selector(stopSharingTab(_:)), enabled: level != nil)
    }
    return menu
  }

  @objc private func openPreviewFromMenu(_ sender: NSMenuItem) {
    guard let (tab, worktree) = fileTab(at: sender.tag) else { return }
    openFile(worktree: worktree, path: tab.path, preview: false, rendered: true)
  }

  @objc private func openSourceFromMenu(_ sender: NSMenuItem) {
    guard let (tab, worktree) = fileTab(at: sender.tag) else { return }
    let line = tab.content.previewTopSourceLine
    openFile(
      worktree: worktree, path: tab.path, preview: false, reveal: line.map { ($0, nil) })
    activeFileContent?.focus()
  }

  private func fileTab(at index: Int) -> (FileTab, Worktree)? {
    let order = orderedSurfaces
    guard order.indices.contains(index), case .file(let id) = order[index],
      let tab = fileTabs.first(where: { $0.id == id }),
      let worktree = workspace?.worktree(id: tab.worktreeID)
    else { return nil }
    return (tab, worktree)
  }

  /// A link clicked in a preview. An address is a web tab on this desk, the transcript's rule; a
  /// path is read against the file it was written in, and a file of this worktree opens in the
  /// preview slot — following a document's links is reading, not deciding to edit. A `#heading`
  /// on its own, or anything that leaves the worktree, goes nowhere rather than somewhere wrong.
  private func followLink(_ url: URL, from path: String, in worktreeID: UUID) {
    guard let worktree = workspace?.worktree(id: worktreeID) else { return }
    if let scheme = url.scheme?.lowercased() {
      if scheme == "http" || scheme == "https" {
        openBrowser(url: url)
      } else {
        NSWorkspace.shared.open(url)
      }
      return
    }
    let target = url.path.removingPercentEncoding ?? url.path
    guard !target.isEmpty else { return }
    let directory = (path as NSString).deletingLastPathComponent
    let joined =
      target.hasPrefix("/")
      ? String(target.dropFirst()) : (directory as NSString).appendingPathComponent(target)
    let resolved = (joined as NSString).standardizingPath
    guard !resolved.hasPrefix(".."), !resolved.hasPrefix("/"),
      FileManager.default.fileExists(atPath: worktree.url.appendingPathComponent(resolved).path)
    else {
      NSSound.beep()
      return
    }
    openFile(worktree: worktree, path: resolved, preview: true)
  }

  @objc private func shareTabForReading(_ sender: NSMenuItem) { share(.read, at: sender.tag) }
  @objc private func shareTabForDriving(_ sender: NSMenuItem) { share(.drive, at: sender.tag) }
  @objc private func stopSharingTab(_ sender: NSMenuItem) { share(nil, at: sender.tag) }

  private func share(_ level: BrowserGrant.Level?, at index: Int) {
    let order = orderedSurfaces
    guard order.indices.contains(index), case .browser(let id) = order[index] else { return }
    browserTabs.first { $0.id == id }?.pane.share(level)
  }

  private func tabSeparator() -> NSView {
    let line = LayerSurface()
    line.wantsLayer = true
    line.paintLayer = { $0.backgroundColor = NSColor.separatorColor.cgColor }
    line.translatesAutoresizingMaskIntoConstraints = false
    line.widthAnchor.constraint(equalToConstant: 1).isActive = true
    line.heightAnchor.constraint(equalToConstant: 14).isActive = true
    return line
  }

  /// A click on a tab's label: show it. A double-click promotes the tab as far as it will go —
  /// a preview becomes a lasting tab, and a tab that is already lasting takes the whole window.
  /// So the gesture that pins keeps pinning wherever pinning is what is left to do (the files
  /// panel's rule and the rail's, unchanged), and on a browser or a terminal — which have no
  /// preview state to leave — the first double-click is already the maximize.
  @objc private func selectTab(_ sender: NSButton) {
    let order = orderedSurfaces
    guard order.indices.contains(sender.tag) else { return }
    let target = order[sender.tag]
    surface = target
    if NSApp.currentEvent?.clickCount == 2, !pinIfPreview(target) {
      onSetMaximized?(!isMaximized)
    }
    rebuildTabBar()
    applySurface()
    // A terminal wants the keyboard as soon as it is showing; the rest are picked to be read.
    switch target {
    case .terminal, .machine: focusActiveSurface()
    default: break
    }
  }

  /// ⌘1…⌘9: the Nth tab of the strip, if the strip is that long.
  func selectTab(at index: Int) {
    let order = orderedSurfaces
    guard order.indices.contains(index) else { return }
    surface = order[index]
    rebuildTabBar()
    applySurface()
    focusActiveSurface()
  }

  // A tab's ✕ and the menu's Close are the same act on the same tab.
  @objc private func closeTabFromStrip(_ sender: NSButton) {
    closeTab(at: sender.tag)
  }

  @objc private func closeTabFromMenu(_ sender: NSMenuItem) {
    closeTab(at: sender.tag)
  }

  func closeTab(at index: Int) {
    let order = orderedSurfaces
    guard order.indices.contains(index) else { return }
    closeTabs([order[index]])
  }

  @objc private func closeOtherTabs(_ sender: NSMenuItem) {
    let order = orderedSurfaces
    guard order.indices.contains(sender.tag) else { return }
    // Clearing everything around a tab is a way of saying this is the one being worked in, so it
    // becomes the active one — it is also the tab that has to survive the sweep.
    surface = order[sender.tag]
    closeTabs(order.enumerated().filter { $0.offset != sender.tag }.map(\.element))
  }

  @objc private func closeTabsToTheRight(_ sender: NSMenuItem) {
    let order = orderedSurfaces
    guard order.indices.contains(sender.tag) else { return }
    closeTabs(Array(order[(sender.tag + 1)...]))
  }

  @objc private func closeAllTabs(_ sender: NSMenuItem) {
    closeTabs(orderedSurfaces)
  }

  @objc private func keepTabOpen(_ sender: NSMenuItem) {
    let order = orderedSurfaces
    guard order.indices.contains(sender.tag) else { return }
    pinIfPreview(order[sender.tag])
    rebuildTabBar()
  }

  @objc private func suspendMachineFromMenu(_ sender: NSMenuItem) {
    guard let id = sender.representedObject as? UUID,
      let pane = machineTabs.first(where: { $0.id == id })?.pane, pane.isRunning
    else { return }
    pane.stopMachine {}
  }

  @objc private func startMachineFromMenu(_ sender: NSMenuItem) {
    guard let id = sender.representedObject as? UUID,
      let pane = machineTabs.first(where: { $0.id == id })?.pane, !pane.isRunning
    else { return }
    pane.start()
  }

  @objc private func saveMachineAsTemplate(_ sender: NSMenuItem) {
    guard let id = sender.representedObject as? UUID,
      let pane = machineTabs.first(where: { $0.id == id })?.pane, let window = view.window
    else { return }
    let alert = NSAlert()
    alert.messageText = "Save “\(pane.machineTitle)” as a template?"
    alert.informativeText =
      "The machine shuts down, is copied and starts again. What is in it, sign-ins included, is"
      + " what every copy starts from."
    let field = NSTextField(string: "\(pane.machineTitle) copy")
    field.frame = NSRect(x: 0, y: 0, width: 260, height: 24)
    alert.accessoryView = field
    alert.addButton(withTitle: "Save")
    alert.addButton(withTitle: "Cancel")
    alert.window.initialFirstResponder = field
    alert.beginSheetModal(for: window) { response in
      let name = field.stringValue.trimmingCharacters(in: .whitespaces)
      guard response == .alertFirstButtonReturn, !name.isEmpty else { return }
      pane.saveAsTemplate(title: name) { result in
        if case .failure(let error) = result { NSAlert(error: error).runModal() }
      }
    }
  }

  @objc private func setMachineResolution(_ sender: NSMenuItem) {
    guard let id = sender.representedObject as? UUID,
      let pane = machineTabs.first(where: { $0.id == id })?.pane
    else { return }
    let size = sender.tag == 0 ? nil : (width: sender.tag >> 16, height: sender.tag & 0xFFFF)
    do {
      try pane.setResolution(size)
    } catch {
      NSAlert(error: error).runModal()
    }
  }

  @objc private func toggleMaximized(_ sender: Any?) {
    onSetMaximized?(!isMaximized)
  }

  @objc private func showAddMenu(_ sender: NSButton) {
    let menu = NSMenu()
    menu.addItem(withTitle: "New Browser", action: #selector(addBrowserTab), keyEquivalent: "")
      .target = self
    menu.addItem(withTitle: "New Terminal", action: #selector(addTerminalTab), keyEquivalent: "")
      .target = self
    // The same list File ▸ New Virtual Machine shows; its items go up the responder chain to the
    // window, which opens the machine on this desk.
    menu.addItem(withTitle: "New Virtual Machine", action: nil, keyEquivalent: "").submenu =
      VirtualMachinesMenu(title: "New Virtual Machine")
    menu.popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.height + 4), in: sender)
  }

  @objc private func addTerminalTab() {
    onNewTerminal?()
  }

  @objc private func addBrowserTab() {
    onNewBrowser?()
  }

  // MARK: Surface swap

  private var currentSurfaceView: NSView?

  private func applySurface() {
    switch surface {
    case .none:
      setSurfaceView(placeholder)
    case .sideChat(let id):
      if let tab = sideChatTabs.first(where: { $0.id == id }) {
        tab.pane.reload()
        setSurfaceView(tab.pane.view)
      } else {
        setSurfaceView(placeholder)
      }
    case .mod(let id):
      if let tab = modTabs.first(where: { $0.id == id }) {
        setSurfaceView(tab.pane.view)
        if let deskID { workspace?.session(id: deskID)?.showModPane(tab.pane.pane.id) }
      } else {
        setSurfaceView(placeholder)
      }
    case .file(let id):
      if let tab = fileTabs.first(where: { $0.id == id }) {
        realize(tab)
        setSurfaceView(tab.content.view)
      } else {
        setSurfaceView(placeholder)
      }
    case .browser(let id):
      if let tab = browserTabs.first(where: { $0.id == id }) {
        setSurfaceView(tab.pane.view)
      } else {
        setSurfaceView(placeholder)
      }
    case .commit(let id):
      if let tab = commitTabs.first(where: { $0.id == id }) {
        realize(tab)
        setSurfaceView(tab.content.view)
      } else {
        setSurfaceView(placeholder)
      }
    case .terminal(let id):
      if let terminal = terminals.first(where: { $0.id == id }) {
        setSurfaceView(terminal.view)
      } else {
        setSurfaceView(placeholder)
      }
    case .machine(let id):
      if let tab = machineTabs.first(where: { $0.id == id }) {
        // A restored tab connects the first time it is looked at.
        if tab.pane.isPending { tab.pane.startIfLeftRunning() }
        setSurfaceView(tab.pane.view)
      } else {
        setSurfaceView(placeholder)
      }
    }
  }

  private func setSurfaceView(_ surfaceView: NSView) {
    guard currentSurfaceView !== surfaceView else { return }
    currentSurfaceView?.removeFromSuperview()
    container.addSubview(surfaceView)
    surfaceView.pin(to: container)
    currentSurfaceView = surfaceView
  }
}
