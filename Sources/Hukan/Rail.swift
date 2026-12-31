import AppKit

// MARK: - Left: SESSIONS (the overview)

extension NSPasteboard.PasteboardType {
  /// The rail's reorder drag, carrying the dragged repository's id. Its own type rather than
  /// `.fileURL`, which is the obvious thing to write for a row that stands for a checkout and the
  /// wrong one: it would offer that checkout to Finder and to every app that takes a folder, when
  /// the only thing this drag means is "put this repository here".
  static let hukanGroupRow = NSPasteboard.PasteboardType("dev.tnayuki.hukan.group-row")
  static let hukanRepositoryRow = NSPasteboard.PasteboardType("dev.tnayuki.hukan.repository-row")
  /// A session row dragged onto a repository's heading — Move To by hand — or onto another session's
  /// row, to put it under that one; carrying the session's id.
  static let hukanSessionRow = NSPasteboard.PasteboardType("dev.tnayuki.hukan.session-row")
}

/// A row in the rail. Sessions are what the rail lists; the worktree a session currently
/// works in rides along as a subtitle rather than a level of its own.
final class RailNode: NSObject {
  // What a row shows is mutable, so a reload that changed nothing structural can pour the fresh
  // state into the instance the outline already holds (see `adopt`) instead of handing it a new
  // one. What a row *is* — its session, worktree, keys — stays fixed, since that is its identity.
  let groupID: String?
  var isGroupHeading: Bool { groupID != nil }
  var title: String
  var subtitle: String?
  var state: RunState?
  /// A session row's dot (`SessionDot`): drawn from the session when the row is built, and
  /// replaced by the roll-up when a folded family speaks for what is inside it.
  var dot: SessionDot?
  /// Another live process owns this session (see `AgentSession.isHeldElsewhere`): the row greys and
  /// cannot be started, but stays selectable so its transcript still reads and searches.
  var heldElsewhere: Bool
  /// A folded family's row stands for a side session under it that is working (see `families`),
  /// so it pulses though its own session is not.
  var workingInside = false
  private(set) var worktree: Worktree?
  private(set) var session: AgentSession?
  var children: [RailNode]
  /// The sub-heading a repository's rows can carry: a label over a run of rows rather than a
  /// destination — selecting it selects nothing — that stays folded unless its repository is in
  /// `expandedArchives`.
  enum Section {
    case archived
  }
  let section: Section?
  /// What the section's fold is remembered under: its repository's id.
  let sectionKey: String?

  /// Take `other`'s state, keeping this instance. `other` was built for the same row — the same
  /// identity key, the same children in the same order — so only what is shown moves across;
  /// the session and worktree come too, because discovery can hand back a fresh object for the
  /// same id. Recurses, since a reload that left the tree's shape alone left every subtree's.
  func adopt(_ other: RailNode) {
    title = other.title
    subtitle = other.subtitle
    state = other.state
    dot = other.dot
    heldElsewhere = other.heldElsewhere
    workingInside = other.workingInside
    worktree = other.worktree
    session = other.session
    for (mine, theirs) in zip(children, other.children) { mine.adopt(theirs) }
  }

  /// Set on a search-hit row: the character offset (and length) in the session's rendered
  /// transcript to jump to when the row is clicked. The title carries the snippet. A hit belongs
  /// to a session like a header does, so `matchOffset` is what tells a hit row from its header.
  let matchOffset: Int?
  let matchLength: Int
  var isHit: Bool { matchOffset != nil }

  var isSectionHeading: Bool { section != nil }
  /// The repository heading. It still carries main (selecting it selects main, so the row is a
  /// destination and not a bare label — an unselectable row here is what the selection restore's
  /// fallback used to land on and stick to). Told apart by `groupRepositoryID`.
  var isRepositoryHeading: Bool { groupRepositoryID != nil && session == nil }

  /// A stable identity for this row across reloads — a session by its id, a group by its
  /// repository, an empty worktree by its own id. The rail compares these before and after a
  /// reload to tell a pure reorder (worth a little animation) from a content-only change.
  var identityKey: String {
    if let groupID { return "group:" + groupID }
    if let session, let matchOffset { return "h:" + session.id.uuidString + ":\(matchOffset)" }
    if let session { return "s:" + session.id.uuidString }
    if let section, let sectionKey { return "\(section):" + sectionKey }
    if isRepositoryHeading { return "g:" + (repositoryID ?? title) }
    if let worktree { return "w:" + worktree.id.uuidString }
    return title
  }

  /// Which repository this row belongs to. Group headers carry it directly; every other row
  /// gets it from its worktree, so a right-click anywhere in the rail knows what to close.
  var repositoryID: String? { groupRepositoryID ?? worktree?.repositoryID }
  private let groupRepositoryID: String?

  /// Whether this row is the one to land on when the prior selection is gone: the workspace's
  /// session if it has one, else the selected worktree's repository heading. Both
  /// pointers are unwrapped before anything is compared, because `worktree?.id == worktreeID`
  /// matched nil against nil and so picked the first row carrying no worktree, which is a time
  /// section heading: a label `shouldSelectItem` refuses, that a programmatic `selectRowIndexes`
  /// never asks about, and that then sticks through the next reload's `priorSelectionKey`.
  static func isFallbackSelection(_ node: RailNode, sessionID: UUID?, worktreeID: UUID?) -> Bool {
    if let session = node.session { return session.id == sessionID }
    // Only a row the rail would let you select — the restore path does not go through
    // `shouldSelectItem`, so the rule has to be applied here too.
    guard sessionID == nil, !node.isSectionHeading, let worktreeID else { return false }
    return node.worktree?.id == worktreeID
  }

  init(
    title: String, subtitle: String? = nil, state: RunState? = nil, dot: SessionDot? = nil,
    heldElsewhere: Bool = false,
    worktree: Worktree? = nil, session: AgentSession? = nil, children: [RailNode] = [],
    groupRepositoryID: String? = nil, section: Section? = nil, sectionKey: String? = nil,
    matchOffset: Int? = nil, matchLength: Int = 0, groupID: String? = nil
  ) {
    self.groupID = groupID
    self.groupRepositoryID = groupRepositoryID
    self.title = title
    self.subtitle = subtitle
    self.state = state
    self.dot = dot
    self.heldElsewhere = heldElsewhere
    self.worktree = worktree
    self.session = session
    self.children = children
    self.section = section
    self.sectionKey = sectionKey
    self.matchOffset = matchOffset
    self.matchLength = matchLength
  }
}

/// AppKit draws the selection and supplies the outline's per-level indentation.
final class RailRowView: NSTableRowView {
  /// The heading inset. The outline adds its own indentation for each level.
  static let headingInset: CGFloat = 12
}

/// The logo stays still while the status at its lower right can pulse independently.
final class RailAgentIcon: NSView {
  static let size = NSSize(width: 23, height: 23)
  private static let badge = NSRect(x: 10, y: 0, width: 13, height: 13)
  let image: NSImage?
  private let dimmed: Bool

  init(engine: SessionEngine, dot: NSImageView, state: String, dimmed: Bool) {
    image = NSImage(named: "rail-\(engine.rawValue)")
    self.dimmed = dimmed
    super.init(frame: NSRect(origin: .zero, size: Self.size))
    dot.frame = Self.badge
    dot.imageScaling = .scaleProportionallyUpOrDown
    dot.setAccessibilityElement(false)
    addSubview(dot)
    setContentHuggingPriority(.required, for: .horizontal)
    setContentCompressionResistancePriority(.required, for: .horizontal)
    let label = "\(engine.name) · \(state)"
    setAccessibilityElement(true)
    setAccessibilityRole(.image)
    setAccessibilityLabel(label)
    toolTip = label
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var intrinsicContentSize: NSSize { Self.size }

  override func draw(_ dirtyRect: NSRect) {
    image?.draw(
      in: NSRect(x: 0, y: 5, width: 18, height: 18), from: .zero, operation: .sourceOver,
      fraction: dimmed ? 0.55 : 1)
    // Separate outlined symbols and the gaps in filled symbols from the logo.
    NSColor.controlBackgroundColor.setFill()
    NSBezierPath(ovalIn: Self.badge).fill()
  }
}

/// The rail's outline view, subclassed only to turn Return/Enter into an "enter this session"
/// signal. Arrow keys and type-select fall through to AppKit, so navigating the rail stays a
/// plain selection change; pressing Return is the master-detail dive that carries focus into the
/// composer.
final class RailOutlineView: NSOutlineView {
  var onActivate: (() -> Void)?
  /// ← or → asked for a fold: the item, and whether it is to be collapsed. Handed to the rail
  /// rather than done here with `collapseItem`, because a fold is the rail's to write down — in
  /// the exception sets every reload reads — before the outline is moved to match.
  var onFold: ((Any, Bool) -> Void)?

  /// AppKit's disclosure triangle, kept and given no room. The heading draws its own chevron, so
  /// the triangle must not show — but an outline told not to show it at all
  /// (`shouldShowOutlineCellForItem`) also refuses `collapseItem` and `expandItem` outright,
  /// which leaves a rebuild as the only way to fold and so no slide. A zero frame is neither
  /// drawn nor clicked, and leaves every row's indent exactly where it was (measured).
  override func frameOfOutlineCell(atRow row: Int) -> NSRect { .zero }

  override func keyDown(with event: NSEvent) {
    // 36 = Return, 76 = keypad Enter, 123/124 = ← and →. Everything else (↑↓, first-letter jump)
    // falls through so the rail still navigates without stealing focus.
    switch event.keyCode {
    case 36, 76:
      onActivate?()
      return
    case 123 where moveFold(expand: false), 124 where moveFold(expand: true):
      return
    default:
      break
    }
    super.keyDown(with: event)
  }

  /// ← and → on the selected row, the way a source list behaves everywhere: → opens a folded row
  /// and steps into an open one, ← closes an open row and steps out of a closed one.
  ///
  /// Written out rather than left to AppKit, because the fold has to be written down before it is
  /// shown (`onFold`), and AppKit's own arrow handling would move the outline and nothing else.
  ///
  /// Returns whether the key was used; false falls through, so ← at the top level still does
  /// whatever AppKit would have done with it.
  private func moveFold(expand: Bool) -> Bool {
    let row = selectedRow
    guard row >= 0, let item = item(atRow: row) else { return false }
    func select(row target: Int) -> Bool {
      guard target >= 0, target < numberOfRows else { return false }
      selectRowIndexes(IndexSet(integer: target), byExtendingSelection: false)
      scrollRowToVisible(target)
      return true
    }
    if expand {
      if isExpandable(item), !isItemExpanded(item) {
        onFold?(item, false)
        return true
      }
      // Already open: step into it. The first child is always the next row.
      guard isItemExpanded(item), numberOfChildren(ofItem: item) > 0 else { return false }
      return select(row: row + 1)
    }
    if isExpandable(item), isItemExpanded(item) {
      onFold?(item, true)
      return true
    }
    guard let parent = parent(forItem: item) else { return false }
    return select(row: self.row(forItem: parent))
  }
}

final class SessionRailViewController: NSViewController, NSOutlineViewDataSource,
  NSOutlineViewDelegate, NSMenuDelegate, NSSearchFieldDelegate, NSTextFieldDelegate
{
  var workspace: Workspace?
  var onSelectWorktree: ((UUID) -> Void)?
  var onSelectSession: ((AgentSession) -> Void)?
  var onCloseRepository: ((String) -> Void)?
  var onAdoptRepository: ((Workspace, String, DropDestination) -> Bool)?
  /// A repository was dragged to a new place in the rail's order. The workspace has already been
  /// rearranged; this only asks the window to redraw and re-record its state.
  var onReorderRepositories: (() -> Void)?
  var onNewSession: ((String, SessionEngine) -> Void)?
  var exchangeItem: ((AgentSession, String) -> NSMenuItem?)?
  /// The window's Sort Sessions items, for the rail's own right-click.
  var fillSortMenu: ((NSMenu) -> Void)?
  /// The heading's New Session In: start a session in that specific worktree (the heading's `+`
  /// starts one in main).
  var onNewSessionInWorktree: ((UUID, SessionEngine) -> Void)?
  /// A file row folded into the rail was picked (a single click): open it as a preview tab, the one
  /// reused by the next pick so tabs do not pile up.
  var onStartSession: ((AgentSession) -> Void)?
  /// Move a side session to top level (see `SessionOrigin`).
  var onDetachSession: ((AgentSession) -> Void)?
  /// Put the first session under the second, its row dropped on the second's
  /// (`WorkspaceWindowController.nest`), and whether that may be done (`mayNest`).
  var onNestSession: ((AgentSession, AgentSession) -> Void)?
  var mayNest: ((AgentSession, AgentSession) -> Bool)?
  /// Whether a side session's row may be dropped out to the top of its block
  /// (`WorkspaceWindowController.mayDetach`).
  var mayDetach: ((AgentSession) -> Bool)?
  /// Resume Previous Conversation from a row. The window's, since the swap changes the session's
  /// id and the window is what moves everything keyed by it — a row nobody has opened since launch
  /// is not wired to it yet.
  var onResumePreviousConversation: ((AgentSession) -> Void)?
  /// Why a session may not be moved now (`WorkspaceWindowController.moveRefusal`), said on its
  /// greyed Move To item.
  var moveRefusal: ((AgentSession) -> String?)?
  /// Where Move To offers to take a session (`WorkspaceWindowController.moveDestinations`).
  var moveDestinations: ((AgentSession) -> [WorkspaceWindowController.MoveDestination])?
  /// Move a session to a checkout, chosen from Move To.
  var onMoveSession: ((AgentSession, URL) -> Void)?
  /// Why a session may not go to a new scratch directory now
  /// (`WorkspaceWindowController.scratchMoveRefusal`), said on its greyed Move to Scratch item.
  var scratchMoveRefusal: ((AgentSession) -> String?)?
  /// Move a session into a new scratch directory, chosen from Move to Scratch.
  var onMoveToScratch: ((AgentSession) -> Void)?
  /// Delete a session for good — the rail has already confirmed, so the window just does it.
  var onDeleteSession: ((AgentSession) -> Void)?
  /// Replace a session's tags with what was typed into the rail's editor.
  var onSetTags: ((AgentSession, [String]) -> Void)?
  /// Rename… from a row: the session and the name typed for it.
  var onRename: ((AgentSession, String) -> Void)?
  /// The rename sheet's Suggest: a name drawn up from the conversation, or nil.
  var onSuggestTitle: ((AgentSession, @escaping (String?) -> Void) -> Void)?
  /// A tag's chip was clicked: open the page it names, for the session it labels.
  var onOpenTag: ((URL, AgentSession) -> Void)?
  /// Fired whenever the query changes, so the window can re-highlight the open transcript for the
  /// new terms. Distinct from a rail reload: the rail filters itself, but the running column needs
  /// the terms to mark where a session matched.
  var onSearchChanged: (() -> Void)?
  /// A specific search hit was clicked: open its session and jump the transcript to that offset.
  /// The offset is into the session's rendered transcript, which is what the view shows.
  var onSelectMatch: ((AgentSession, Int, Int) -> Void)?
  /// A deliberate "enter this session" — Return or a double-click on a session row, as opposed to
  /// arrowing past it. Selection has already moved via `onSelectSession`; the window uses this only
  /// to dive focus into the composer. Surveying the rail with the arrows does not fire it.
  var onActivateSession: (() -> Void)?
  /// The other windows' scratch sessions the Scratch heading lists beside this window's own, with
  /// whether each is archived (see `WorkspaceWindowController.scratchElsewhere`). Selecting one
  /// goes through `onSelectSession`, which takes it over before showing it.
  var scratchElsewhere: (() -> [(entry: Workspace.RailEntry, archived: Bool)])?
  /// Whether the last reload drew the Scratch heading — what tells another window that this rail
  /// still lists scratch sessions it may be about to lose.
  private(set) var showsScratch = false

  private let outlineView = RailOutlineView()
  private let searchField = GestureSearchField()
  /// Says what ⏎ escalates to, while the field is focused. See `showSearchHint`.
  private let hintLabel = NSTextField(labelWithString: "")
  private lazy var hintHeight = hintLabel.heightAnchor.constraint(equalToConstant: 0)
  private let emptyLabel = NSTextField(labelWithString: "No matching sessions")
  private let contextMenu = NSMenu()
  private var nodes: [RailNode] = []

  /// The full-text filter. `matches` is the set of session ids the current query hits, or nil
  /// when there is no query — nil means "show everything", which is a different state from an
  /// empty set (a query that matched nothing). The query is transient on purpose: it is momentary
  /// state, and restoring a stale filter that hides the whole rail on launch would be the same
  /// mistake as writing an empty session list over a good one.
  private var matches: Set<UUID>?
  /// One occurrence of the query inside a session's rendered transcript: where to jump, and a
  /// snippet of surrounding text to show in the results list.
  struct Hit {
    let offset: Int
    let length: Int
    let snippet: String
  }
  /// Per matched session, its hits in transcript order — the rows the results list expands to.
  private var hits: [UUID: [Hit]] = [:]
  /// One session's two readings of its transcript, keyed by session id and invalidated on the
  /// transcript's mtime, so a changed conversation reparses and an unchanged one is a straight
  /// substring scan. `gate` is what decides whether the session matches at all; `rendered` is the
  /// transcript as the view shows it, so a hit's offset is a valid location in the text view.
  /// Both come out of one parse — they are two readings of the same records, and two parses of
  /// the same file could only disagree. Touched only on `searchQueue`, which is what keeps this
  /// dictionary off the concurrent-access cliff.
  private var searchCache: [UUID: (mtime: Date, gate: String, rendered: String)] = [:]
  private let searchQueue = DispatchQueue(label: "dev.tnayuki.hukan.rail-search")
  /// A typed query is heavy (it can read many files), so it is debounced; the token drops a run
  /// whose keystroke was superseded before it fired.
  private var pendingSearch: DispatchWorkItem?
  /// Bumped per query so a slow background scan that lands after a newer one is discarded.
  private var searchGeneration = 0
  private var isSearching: Bool { matches != nil }
  /// The rail is showing transcript matches (Return) rather than a title filter (typing). What
  /// Escape steps back out of, and what a reload has to keep rather than recompute.
  private var isSearchingTranscripts = false
  /// A transcript scan is in flight — the note under the rail says so, since a scan over every
  /// session's transcript is the one search here that is not instant. The note waits a beat
  /// (`scanNote`) so a scan that answers at once does not flash it.
  private var isScanning = false
  private var showsScanNote = false
  private var scanNote: DispatchWorkItem?
  /// Sessions whose hit rows are folded away in the result list. A long transcript can match
  /// dozens of times, and one such session would otherwise bury every other result; folding it
  /// leaves the session on the list (with its count) while giving the space back. Transient —
  /// a new query is a new result set, so it starts fresh.
  private var collapsedResultSessions: Set<UUID> = []
  /// Everything that decides which rows are *open*, as of the last time the outline was made to
  /// match it. A fold made on the rail is applied in place, with AppKit's slide
  /// (`applyFoldsInPlace`), and says so here; a set changed anywhere else — a script, a restore —
  /// is seen by the next reload as an arrangement it has not applied, and rebuilds. Read off the
  /// workspace each time rather than flagged by whoever wrote a fold, so every writer is seen the
  /// same way.
  private struct Arrangement: Equatable {
    var groups: Set<String>
    var families: Set<String>
    var repositories: Set<String>
    var archives: Set<String>
    var results: Set<UUID>
    /// A results list and the tree never share a shape, but they can share a key sequence (a
    /// results list of main's sessions reads like the tree minus its heading), so the mode is
    /// part of the arrangement rather than inferred from the keys.
    var searching: Bool
  }
  private var lastArrangement: Arrangement?
  private var arrangement: Arrangement {
    Arrangement(
      groups: workspace?.collapsedGroups ?? [], families: workspace?.collapsedFamilies ?? [],
      repositories: collapsedRepositories,
      archives: expandedArchives, results: collapsedResultSessions, searching: isSearching)
  }
  /// reloadData() clears the selection, and restoring it fires the selection-changed
  /// delegate. That runs onSelectWorktree, which reloads the window, which lands back here —
  /// mutual recursion that crashes. Ignore notifications while we are the ones driving.
  private var isUpdatingSelection = false
  /// The notification does not always arrive inside the flag's window — NSOutlineView can
  /// post it a runloop turn later, by which point the flag is back down and our own
  /// selection looks like a click. Remember the row we set so it can be recognised.
  private var programmaticRow: Int?
  /// The row navigation follows while several are selected: the one that joined the selection
  /// last. AppKit exposes no anchor, and `selectedRow` is the *lowest* selected index — which
  /// would send the transcript column to the top of a range the moment you shift-clicked
  /// downwards. Diffed against the previous selection instead, which is what "the row you last
  /// touched" actually means.
  private var selectedRows = IndexSet()
  private var anchorRow: Int?
  /// The `selectedSessionID` the last reload acted on. A fresh, non-nil session pick (a new
  /// session, an activation) differs from it and takes the rail's highlight; a background refresh,
  /// where it has not moved, leaves the user's own selection alone — a file row or a worktree
  /// heading that `selectedSessionID` does not describe, and which used to snap back to the session
  /// on every reload.
  private var lastAppliedSessionID: UUID?
  /// The rail's disclosure state lives on the workspace (so it rides the window's restorable
  /// state across a restart) — these bridge to it, leaving the rest of the rail's code unchanged.
  /// Each is the exception set to one default: a repository stands open unless listed, an
  /// Archived section stays folded unless listed. One default apiece is what keeps these one set
  /// each — the time buckets needed two, because a bucket's default depended on which bucket it
  /// was.
  private var collapsedRepositories: Set<String> {
    get { workspace?.collapsedRepositories ?? [] }
    set { workspace?.collapsedRepositories = newValue }
  }
  private var expandedArchives: Set<String> {
    get { workspace?.expandedArchives ?? [] }
    set { workspace?.expandedArchives = newValue }
  }

  /// Up while the rail is telling the window where the selection went. The window answers by
  /// reloading, and reloading the *rail* there is both pointless and destructive: the rows are the
  /// ones it just drew, and rebuilding them clears the outline's selection — taking AppKit's own
  /// range origin with it, which is what ⇧↑/⇧↓ extends from. That is why a shift-extension could
  /// never reach a third row. Every keypress told the window, the window reloaded, and the reload
  /// handed the outline a brand-new selection whose origin was wherever the restore happened to
  /// put it, so the next ⇧ started over from two.
  private var isNotifyingSelection = false

  /// Keeps the rows' ages current: `3m` has to become `4m` with nothing else happening, and no
  /// reload runs for that. Redraws the rows in place — the cheap reload — once a minute while the
  /// rail is on screen, and stops when it is not. A minute, since that is the finest unit shown
  /// past the first one; the seconds a fresh session counts through are not worth a tick apiece.
  private var ageTick: Timer?

  override func loadView() {
    let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("rail"))
    column.resizingMask = .autoresizingMask
    outlineView.addTableColumn(column)
    outlineView.outlineTableColumn = column
    outlineView.headerView = nil
    outlineView.style = .sourceList
    outlineView.rowHeight = 26
    outlineView.indentationPerLevel = 10
    outlineView.postsFrameChangedNotifications = true
    NotificationCenter.default.addObserver(
      self, selector: #selector(railDidResize(_:)), name: NSView.frameDidChangeNotification,
      object: outlineView)
    outlineView.floatsGroupRows = false
    outlineView.dataSource = self
    outlineView.delegate = self
    // Return/Enter and a double-click both mean "enter this session"; a single click or an arrow
    // keypress only selects. This is the master-detail split — see `onActivateSession`.
    outlineView.onActivate = { [weak self] in self?.activateSelectedSession() }
    outlineView.onFold = { [weak self] item, collapsed in self?.setFold(item, collapsed: collapsed)
    }
    // Several sessions can be selected at once, so one act — Archive, Delete, Stop — can reach a
    // handful of rows. It never changes what navigation means: the transcript column follows the
    // row you last touched (see `outlineViewSelectionDidChange`), so widening the selection widens
    // only what the context menu acts on. Restricted to sessions, and to one kind at a time, by
    // `selectionIndexesForProposedSelection`.
    outlineView.allowsMultipleSelection = true
    outlineView.target = self
    outlineView.doubleAction = #selector(sessionRowDoubleClicked)
    contextMenu.delegate = self
    outlineView.menu = contextMenu
    // Reordering repositories, or moving them between windows; a session onto a repository's
    // heading, which moves it there. `.move` stays inside this app.
    outlineView.registerForDraggedTypes([.hukanRepositoryRow, .hukanGroupRow, .hukanSessionRow])
    outlineView.setDraggingSourceOperationMask(.move, forLocal: true)
    outlineView.setDraggingSourceOperationMask([], forLocal: false)
    // An insertion line rather than a gap: a repository is one outline item now, so a gap opened
    // inside the tree would read as a place among some worktree's rows — which is never where a
    // repository can land. The line only ever sits between two repositories.
    outlineView.draggingDestinationFeedbackStyle = .regular
    // Layer-backed so a reorder can be cross-faded (see `reload`). Without this the layer is
    // nil and the transition is simply skipped, so the rail still updates — just without the
    // little fade.
    outlineView.wantsLayer = true

    let scrollView = NSScrollView()
    scrollView.documentView = outlineView
    scrollView.hasVerticalScroller = true
    scrollView.drawsBackground = false
    scrollView.translatesAutoresizingMaskIntoConstraints = false

    // One field, two operations told apart by gesture — the same rule the files panel follows.
    // Typing filters by title: in memory, instant, no disk touched. Return searches the
    // transcripts themselves, which means reading every session's file, so it waits to be asked
    // for and runs off the main thread from the moment the key lands.
    // The verb typing runs, and what it runs over. Left unset, AppKit substitutes "Search", which
    // names the wrong one of the two gestures; what ⏎ adds is said by `hintLabel`, for as long as
    // the field has the focus that makes ⏎ mean anything. The noun is there because ⌘⇧P and ⌘P
    // now aim at one of these two fields each, so which is which has to be readable from the
    // field rather than from the toolbar item's label, which icon mode does not draw.
    searchField.placeholderString = "Filter Sessions"
    searchField.onFocusChange = { [weak self] focused in self?.showSearchHint(focused) }
    searchField.delegate = self
    searchField.sendsWholeSearchString = false
    searchField.sendsSearchStringImmediately = false
    searchField.translatesAutoresizingMaskIntoConstraints = false

    // Shown only while a query matches nothing, so an empty rail during search does not read as
    // "no sessions at all". Hidden otherwise.
    emptyLabel.font = .systemFont(ofSize: 12)
    emptyLabel.textColor = .tertiaryLabelColor
    emptyLabel.alignment = .center
    emptyLabel.isHidden = true
    emptyLabel.translatesAutoresizingMaskIntoConstraints = false

    // New sessions are made from each repository heading's own `+` (and File ▸ New Session,
    // ⌘⇧N), so the rail needs no global footer button — the search field caps the column and the
    // scroll view fills the rest.
    // Sits directly under the field, which is in the toolbar over this column, and only while
    // that field is being typed in.
    hintLabel.stringValue = "⏎ to search transcripts"
    hintLabel.font = .systemFont(ofSize: 11)
    hintLabel.textColor = .tertiaryLabelColor
    hintLabel.alignment = .center
    hintLabel.isHidden = true
    hintLabel.translatesAutoresizingMaskIntoConstraints = false

    let container = NSView()
    container.addSubview(hintLabel)
    container.addSubview(scrollView)
    container.addSubview(emptyLabel)
    NSLayoutConstraint.activate([
      // The list starts at the safe area: the rail runs the window's full height, and the
      // titlebar region above — traffic lights, the sidebar toggle, and now this rail's own
      // search field (`filterSearchField`) — is the toolbar's, not the list's.
      hintLabel.topAnchor.constraint(equalTo: container.safeAreaLayoutGuide.topAnchor),
      hintLabel.leadingAnchor.constraint(equalTo: container.leadingAnchor),
      hintLabel.trailingAnchor.constraint(equalTo: container.trailingAnchor),
      hintHeight,
      scrollView.topAnchor.constraint(equalTo: hintLabel.bottomAnchor),
      scrollView.leadingAnchor.constraint(equalTo: container.leadingAnchor),
      scrollView.trailingAnchor.constraint(equalTo: container.trailingAnchor),
      scrollView.bottomAnchor.constraint(equalTo: container.bottomAnchor),
      emptyLabel.centerXAnchor.constraint(equalTo: scrollView.centerXAnchor),
      emptyLabel.topAnchor.constraint(equalTo: scrollView.topAnchor, constant: 24),
      emptyLabel.leadingAnchor.constraint(
        greaterThanOrEqualTo: container.leadingAnchor, constant: 12),
      emptyLabel.trailingAnchor.constraint(
        lessThanOrEqualTo: container.trailingAnchor, constant: -12),
    ])
    view = container
  }

  override func viewWillAppear() {
    super.viewWillAppear()
    ageTick?.invalidate()
    let tick = Timer(timeInterval: 60, repeats: true) { [weak self] _ in
      guard let self, isViewLoaded else { return }
      self.refreshRows()
    }
    tick.tolerance = 10
    RunLoop.main.add(tick, forMode: .common)
    ageTick = tick
  }

  override func viewDidDisappear() {
    super.viewDidDisappear()
    ageTick?.invalidate()
    ageTick = nil
  }

  // MARK: - Full-text search

  /// Typing filters by title, live and in memory. Editing the query also drops any transcript
  /// results: what is on the rail must never be the answer to a query no longer in the field.
  /// The field took or lost focus: show or hide the line that names the second gesture. Animated
  /// so the list does not jump under the eye.
  private func showSearchHint(_ shown: Bool) {
    guard isViewLoaded else { return }
    hintLabel.isHidden = !shown
    NSAnimationContext.runLayoutChange(duration: 0.12) {
      hintHeight.animator().constant = shown ? 18 : 0
    }
  }

  func controlTextDidChange(_ obj: Notification) {
    guard (obj.object as? NSSearchField) === searchField else { return }
    applyTitleFilter()
  }

  func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
    if editingGroupID != nil, control !== searchField {
      return groupNameField(control, doCommandBy: selector)
    }
    guard control === searchField else { return false }
    switch selector {
    case #selector(NSResponder.insertNewline(_:)):
      runTranscriptSearch()
      return true
    case #selector(NSResponder.cancelOperation(_:)):
      // Escape backs out one step: the transcript results first, then the query itself.
      if isSearchingTranscripts {
        applyTitleFilter()
      } else if !searchField.stringValue.isEmpty {
        searchField.stringValue = ""
        applyTitleFilter()
      }
      return true
    default:
      return false
    }
  }

  /// Narrow to the sessions whose title contains every term. No disk, no queue — the titles are
  /// already in memory, so this is the keystroke-rate half of the field.
  private func applyTitleFilter() {
    pendingSearch?.cancel()
    // Any transcript scan still running belongs to an older query now.
    searchGeneration += 1
    scanNote?.cancel()
    isScanning = false
    showsScanNote = false
    isSearchingTranscripts = false
    hits = [:]
    let terms = Self.terms(searchField.stringValue)
    guard !terms.isEmpty else {
      matches = nil
      reload()
      onSearchChanged?()
      return
    }
    matches = Set(
      searchRequests().filter { request in
        terms.allSatisfy { request.title.contains($0) }
      }.map(\.id))
    reload()
    onSearchChanged?()
  }

  /// Return: search the transcripts. Kicked off at once — no debounce, since the gesture *is*
  /// the commit — and the reading happens on `searchQueue`, so the field stays live throughout.
  ///
  /// The rail empties the moment the key lands, the way the files panel's list does: the gesture
  /// has to visibly take, and leaving the title filter's rows up through the scan showed the
  /// answer to the *other* question while this one was being read — with the note that would have
  /// said so suppressed, because it only ever appeared over an empty rail.
  private func runTranscriptSearch() {
    pendingSearch?.cancel()
    guard !Self.terms(searchField.stringValue).isEmpty else {
      applyTitleFilter()
      return
    }
    isSearchingTranscripts = true
    isScanning = true
    collapsedResultSessions = []
    matches = []
    hits = [:]
    scanNote?.cancel()
    showsScanNote = false
    let note = DispatchWorkItem { [weak self] in
      guard let self, self.isScanning else { return }
      self.showsScanNote = true
      self.reload()
    }
    scanNote = note
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: note)
    reload()
    runSearch(searchField.stringValue)
  }

  /// Compute the matching session ids for `raw` and re-filter the rail. The disk scan runs on
  /// `searchQueue` (which also owns the cache); the result lands back on the main thread and is
  /// dropped if a newer query has since started.
  private func runSearch(_ raw: String) {
    let terms = Self.terms(raw)
    guard !terms.isEmpty else {
      matches = nil
      reload()
      onSearchChanged?()
      return
    }
    let requests = searchRequests()
    searchGeneration += 1
    let generation = searchGeneration
    searchQueue.async { [weak self] in
      guard let self else { return }
      let result = self.scan(terms: terms, requests: requests)
      DispatchQueue.main.async {
        guard generation == self.searchGeneration else { return }
        self.matches = result.matches
        self.hits = result.hits
        self.scanNote?.cancel()
        self.isScanning = false
        self.showsScanNote = false
        self.reload()
        self.onSearchChanged?()
      }
    }
  }

  /// The scripting entry point (`session filter` on the window). Same filter as typing, but run to
  /// completion synchronously so a script can set the query and read the result on the next line —
  /// it is already on the main thread, and an automated call reading a few files inline is fine
  /// where a keystroke would not be. Any in-flight typed scan is dropped by the generation bump.
  func applyScriptedSearch(_ raw: String) {
    loadViewIfNeeded()
    pendingSearch?.cancel()
    scanNote?.cancel()
    isScanning = false
    showsScanNote = false
    isSearchingTranscripts = !Self.terms(raw).isEmpty
    collapsedResultSessions = []
    searchField.stringValue = raw
    searchGeneration += 1
    let terms = Self.terms(raw)
    guard !terms.isEmpty else {
      matches = nil
      reload()
      onSearchChanged?()
      return
    }
    let requests = searchRequests()
    let result = searchQueue.sync { scan(terms: terms, requests: requests) }
    matches = result.matches
    hits = result.hits
    reload()
    onSearchChanged?()
  }

  /// ⌘⇧P: the field, focused and ready to type. The window has already unfolded the rail. The
  /// field rides a toolbar item that unhides with the column, so it may not be back in the window
  /// on this turn of the run loop — chase it briefly rather than dropping the focus, the same as
  /// the files panel's.
  func focusFilter() {
    loadViewIfNeeded()
    var attempts = 20
    func land() {
      if let window = searchField.window {
        window.makeFirstResponder(searchField)
        searchField.selectText(nil)
        return
      }
      guard attempts > 0 else { return }
      attempts -= 1
      DispatchQueue.main.async(execute: land)
    }
    land()
  }

  /// The field itself, for the toolbar's sidebar section to host in an `NSSearchToolbarItem` —
  /// the rail's own header row moved up beside the sidebar toggle, into the strip the traffic
  /// lights already occupy, so the list starts at the top of the rail. The rail keeps the field
  /// (delegate, the two gestures, the query everything below reads); the window only places it.
  var filterSearchField: NSSearchField {
    loadViewIfNeeded()
    return searchField
  }

  /// The current query text, and the sessions the filter shows (all of them when none is set) —
  /// both read by the scripting bridge so the filter is drivable and its result checkable without
  /// a screenshot.
  var searchQuery: String {
    loadViewIfNeeded()
    return searchField.stringValue
  }
  /// The query split into the terms the transcript highlight paints — same split the filter uses.
  var searchTerms: [String] {
    loadViewIfNeeded()
    return Self.terms(searchField.stringValue)
  }
  var filteredSessionIDs: [UUID] {
    let all = workspace?.sessions.map(\.id) ?? []
    guard let matches else { return all }
    return all.filter(matches.contains)
  }

  /// Every selected row's session, top to bottom — the anchor is `workspace.selectedSession`.
  /// Exposed for the scripting surface: a multi-selection is rows on a list with no text to read
  /// back, so checking one any other way means clicking at coordinates.
  var selectedSessionIDs: [UUID] {
    outlineView.selectedRowIndexes.compactMap {
      (outlineView.item(atRow: $0) as? RailNode)?.session?.id
    }
  }

  /// The outline itself, for the tests that have to drive a real one — the selection rules are
  /// delegate callbacks, so there is nothing to exercise without a view behind them.
  var outlineViewForTesting: NSOutlineView { outlineView }

  /// `setArchived` without a menu item in front of it, for the same reason.
  func archiveForTesting(_ sessions: [AgentSession]) { setArchived(true, sessions) }

  /// Select exactly these sessions, the last of them as the anchor — the scripted counterpart of
  /// ⌘-clicking a few rows. Rows that are not on the rail (a session inside a folded section, one
  /// filtered away) are skipped rather than refused, the way a click on a row that is not there
  /// would be. Drives the same selection change a click does, so the anchor, the transcript column
  /// and the context menu all follow from it.
  func selectSessions(_ ids: [UUID]) {
    loadViewIfNeeded()
    var rows = IndexSet()
    var anchor: Int?
    for id in ids {
      guard
        let row = (0..<outlineView.numberOfRows).first(where: {
          (outlineView.item(atRow: $0) as? RailNode)?.session?.id == id
        })
      else { continue }
      rows.insert(row)
      anchor = row
    }
    guard !rows.isEmpty else { return }
    // Both set *before* the selection changes, because the delegate that follows derives the
    // anchor by diffing the new selection against `selectedRows` — left describing the old set, it
    // would take the highest new row and overrule the anchor named here. Written as the incoming
    // set, the diff is empty and the delegate keeps the anchor it is given.
    selectedRows = rows
    anchorRow = anchor
    programmaticRow = nil
    outlineView.selectRowIndexes(rows, byExtendingSelection: false)
  }

  /// A query as the search reads it: lowercased words, every one of which a session must hold.
  /// `ccd_session_mgmt`'s transcript search reads its query the same way, so the agent and the
  /// field find the same sessions.
  static func terms(_ raw: String) -> [String] {
    raw.lowercased().split(whereSeparator: { $0.isWhitespace }).map(String.init)
  }

  /// What a session is labelled with, lowercased, which the search reads beside its transcript:
  /// the agent name, the title and the tags.
  static func searchLabel(of session: AgentSession) -> String {
    ([session.engine.rawValue, session.title ?? ""] + session.tags).joined(separator: "\n")
      .lowercased()
  }

  /// Whether a session whose label and gate (`gateText`) are these holds every term.
  static func matches(_ terms: [String], label: String, gate: String) -> Bool {
    let haystack = label + "\n" + gate
    return terms.allSatisfy { haystack.contains($0) }
  }

  /// Snapshot what to scan on the main thread — session objects are not to be touched off it.
  private typealias SearchRequest = (id: UUID, title: String, url: URL, codex: CodexThread?)

  private func searchRequests() -> [SearchRequest] {
    guard let workspace else { return [] }
    return workspace.sessions.compactMap { session in
      guard let home = workspace.transcriptHome(of: session) else { return nil }
      return (session.id, Self.searchLabel(of: session), home, session.codexThread)
    }
  }

  /// Which of `requests` contain every term (title plus transcript), and — for those that do —
  /// where the terms land in the rendered transcript. Runs on `searchQueue`, the only place the
  /// cache is touched. The gate and the hit offsets are two readings of one parse (see
  /// `cachedTranscript`), so a term that makes a session match can always be pointed at.
  private func scan(terms: [String], requests: [SearchRequest])
    -> (matches: Set<UUID>, hits: [UUID: [Hit]])
  {
    var found = Set<UUID>()
    var hits: [UUID: [Hit]] = [:]
    for request in requests {
      let transcript = cachedTranscript(request)
      guard Self.matches(terms, label: request.title, gate: transcript.gate) else { continue }
      found.insert(request.id)
      hits[request.id] = renderedHits(in: transcript.rendered as NSString, terms: terms)
    }
    return (found, hits)
  }

  /// Every occurrence of any term in the session's rendered transcript, in order, each with a
  /// one-line snippet for the results list. Empty when the match was on the title alone (the
  /// title is not part of the transcript). Runs on `searchQueue`.
  private func renderedHits(in rendered: NSString, terms: [String]) -> [Hit] {
    guard rendered.length > 0 else { return [] }
    var found: [(offset: Int, length: Int)] = []
    for term in terms where !term.isEmpty {
      var scan = NSRange(location: 0, length: rendered.length)
      while scan.length > 0 {
        let r = rendered.range(of: term, options: .caseInsensitive, range: scan)
        guard r.location != NSNotFound else { break }
        found.append((r.location, r.length))
        let next = r.location + max(r.length, 1)
        scan = NSRange(location: next, length: rendered.length - next)
      }
    }
    // Terms interleave, so sort by position and drop duplicate starts (two terms sharing a spot).
    found.sort { $0.offset < $1.offset }
    var result: [Hit] = []
    var lastOffset = -1
    for match in found where match.offset != lastOffset {
      lastOffset = match.offset
      result.append(
        Hit(
          offset: match.offset, length: match.length,
          snippet: Self.snippet(in: rendered, around: match.offset, length: match.length)))
    }
    return result
  }

  /// A single trimmed line of context around a match — a little before, the rest after, newlines
  /// flattened to spaces so it fits one row. Ellipses mark where it was cut. `ccd_session_mgmt`'s
  /// search asks for a wider one, being read rather than scanned down a list.
  static func snippet(
    in text: NSString, around offset: Int, length: Int, lead: Int = 18, trail: Int = 46
  ) -> String {
    let start = max(0, offset - lead)
    let end = min(text.length, offset + length + trail)
    var piece = text.substring(with: NSRange(location: start, length: end - start))
    piece = piece.replacingOccurrences(of: "\n", with: " ")
      .replacingOccurrences(of: "\t", with: " ")
      .trimmingCharacters(in: .whitespaces)
    while piece.contains("  ") { piece = piece.replacingOccurrences(of: "  ", with: " ") }
    return (start > 0 ? "…" : "") + piece + (end < text.length ? "…" : "")
  }

  /// One session's transcript, read once and kept two ways (see `searchCache`). Runs only on
  /// `searchQueue`, so the cache needs no further locking.
  private func cachedTranscript(_ request: SearchRequest) -> (gate: String, rendered: String) {
    let (id, _, url, thread) = request
    let mtime: Date
    if let thread {
      guard let path = thread.path else { return ("", "") }
      mtime =
        (try? URL(fileURLWithPath: path).resourceValues(forKeys: [.contentModificationDateKey])
          .contentModificationDate) ?? .distantPast
    } else {
      mtime = ClaudeSessionStore.lastModified(id: id, worktree: url) ?? .distantPast
    }
    if let entry = searchCache[id], entry.mtime == mtime { return (entry.gate, entry.rendered) }
    let records: [HistoryRecord]
    if let thread {
      records = CodexHistory.snapshot(turns: CodexHistory.localTurns(thread) ?? []).records
    } else {
      records = ClaudeSessionStore.history(id: id, worktree: url)?.records ?? []
    }
    let entry = (mtime, Self.gateText(records), Transcript.render(records).string)
    searchCache[id] = entry
    return (entry.1, entry.2)
  }

  /// What decides whether a session matches: everything the transcript is made of, lowercased.
  /// The tool calls are in it because they are on screen — a `▸ Bash  git worktree add …` line is
  /// as much a part of the conversation as the sentence above it — and each carries its argument
  /// *in full* rather than the 90-character summary the folded line shows, since a fold is a
  /// reading convenience and must never act as a filter on the search. What a call returned is in
  /// it for the same reason: it is what the call shows once opened.
  static func gateText(_ records: [HistoryRecord]) -> String {
    records.flatMap(searchableParts).joined(separator: "\n").lowercased()
  }

  /// What one record puts in the gate, as written — the same reading `ccd_session_mgmt`'s
  /// transcript search matches against, so the agent and the field find the same sessions.
  static func searchableParts(_ record: HistoryRecord) -> [String] {
    switch record.kind {
    case .userText(let body), .assistantText(let body), .apiError(let body):
      return [body]
    case .conversationReset(let trigger):
      return [Transcript.conversationResetNote(trigger: trigger)]
    case .userShell(let command, _):
      return ["! " + command] + (record.result.map { [$0.text] } ?? [])
    case .toolUse(let name, let input):
      var parts = [name]
      if let argument = Transcript.toolArgument(tool: name, input: input) {
        parts.append(argument.full)
      }
      if let returned = record.result?.text, !returned.isEmpty { parts.append(returned) }
      return parts
    }
  }

  func reload() {
    loadViewIfNeeded()
    guard let workspace else { return }
    // See `isNotifyingSelection`. The pointer is taken anyway, so the next real reload does not
    // mistake it for a pick made somewhere else.
    if isNotifyingSelection {
      lastAppliedSessionID = workspace.selectedSessionID
      return
    }
    let before = flattenedKeys(nodes)
    let previous = nodes
    // Where a session stands rides on its own row, under the title — the worktree is no level of
    // the rail's (see `RailRepository.sessions`) — so a row reads the same in the tree and in a
    // results list, and is drawn from the session at draw time rather than kept on the node.
    func node(for entry: Workspace.RailEntry) -> RailNode {
      let (session, worktree) = (entry.session, entry.worktree)
      return RailNode(
        title: session.title ?? "New session",
        state: session.railState,
        dot: session.dot,
        heldElsewhere: session.isHeldElsewhere,
        worktree: worktree,
        session: session)
    }
    // A live query turns the rail into a results list (see `resultsNodes`); otherwise it is the
    // repository's sessions under its heading, then the Archived section if it holds anything.
    if isSearching {
      nodes = resultsNodes(node(for:))
    } else {
      // The rail used to be arranged by worktree — main's sessions under the heading, each linked
      // worktree a heading of its own over its sessions — and the arrangement was the desk's: a
      // desk belonged to a worktree, so the worktree was what a row was chosen under. A desk is a
      // session's now, and an agent moving its session between worktrees moved a row from heading
      // to heading under a reader who had chosen nothing. So the sessions stand under the
      // repository alone, in the order you last instructed them, and say where they are.
      let repositoryNodes = workspace.railRepositories.map { repo in
        // No "Sessions" label over the plain rows — a repository's rows *are* its sessions, so the
        // label would name the obvious and charge an indent for it. The section below them names
        // something the rows do not say, which is the difference.
        var children = families(repo.sessions, node: node(for:))
        if !repo.archived.isEmpty {
          children.append(
            RailNode(
              title: "Archived", children: families(repo.archived, node: node(for:)),
              section: .archived, sectionKey: repo.repositoryID))
        }
        return RailNode(
          title: repo.repositoryName,
          worktree: repo.main?.worktree,
          children: children,
          groupRepositoryID: repo.repositoryID)
      }
      let byID = Dictionary(
        uniqueKeysWithValues: repositoryNodes.compactMap { node in
          node.repositoryID.map { ($0, node) }
        })
      nodes = workspace.topLevelOrder.compactMap { key in
        let id = String(key.dropFirst(2))
        if key.hasPrefix("r:") { return byID[id] }
        guard let group = workspace.groups.first(where: { $0.id == id }) else { return nil }
        let children = group.repositoryIDs.compactMap { byID[$0] }
        let sessions = workspace.sessions.filter { session in
          workspace.worktree(id: session.worktreeID).map {
            group.repositoryIDs.contains($0.repositoryID)
          } ?? false
        }
        let state: RunState? =
          sessions.contains { $0.railState == .needsAttention }
          ? .needsAttention
          : sessions.contains { $0.state == .running && $0.isWorking } ? .running : nil
        return RailNode(
          title: group.name.uppercased(), state: state, children: children, groupID: id)
      }
      // First: it is the same in every window, so it heads what is this window's own.
      if let scratch = scratchNode(node(for:)) { nodes.insert(scratch, at: 0) }
    }
    showsScratch = nodes.contains { $0.repositoryID == Scratch.railID }
    // The "nothing matched" note, shown only when a query is live and cleared everything, and
    // "Searching transcripts…" in its place while a scan is out. A scan the note has not fired
    // for yet says nothing at all: the rail emptied when the key landed, and calling that
    // "no matching sessions" for the beat before the note appears would be answering a question
    // still being read — which is the whole reason the note waits.
    emptyLabel.stringValue = showsScanNote ? "Searching transcripts…" : "No matching sessions"
    emptyLabel.isHidden = !(nodes.isEmpty && (showsScanNote || (isSearching && !isScanning)))

    isUpdatingSelection = true
    defer {
      isUpdatingSelection = false
      lastArrangement = arrangement
      lastAppliedSessionID = workspace.selectedSessionID
    }

    // Two kinds of reload. Most are the first: something a row *shows* moved — a title arrived,
    // a dot changed colour, a diffstat ticked — and the tree's shape did not. Those are redrawn in
    // place, into the instances the outline already holds, so AppKit keeps everything it owns:
    // the selection, the row a ⇧-range extends from, which items are open, where the scroll is.
    // The rail used to `reloadData()` for all of them, and every one of those cleared the lot;
    // the restore below put the selection back but could not put back the range's origin, which
    // is what made a ⇧↑ never reach a third row. Only a change of shape — a row appearing,
    // leaving or moving, a fold, the switch into or out of a results list — rebuilds.
    let after = flattenedKeys(nodes)
    let sameShape = !before.isEmpty && before == after && arrangement == lastArrangement
    if sameShape {
      for (mine, theirs) in zip(previous, nodes) { mine.adopt(theirs) }
      nodes = previous
      refreshRows()
      applyExternalPick(workspace)
      return
    }

    // The reader's scroll position, to put back at the end. `reloadData()` collapses the whole
    // tree before the re-expansion below rebuilds it, and because the RailNodes are made fresh
    // the outline cannot anchor to its old items — the clip origin clamps to the momentarily-
    // shrunken height and the view jumps (usually to the top).
    let clip = outlineView.enclosingScrollView?.contentView
    let savedScrollOrigin = clip?.bounds.origin
    // The rows the user was on, by stable identity, to put the highlight back after `reloadData()`
    // clears it. A set, not one key: a batch act may be lined up on several. Captured now, while
    // the old items are still in the outline.
    let priorSelectionKeys = Set(
      outlineView.selectedRowIndexes.compactMap { selectionKey(of: outlineView.item(atRow: $0)) })
    let priorAnchorKey = anchorRow.flatMap { selectionKey(of: outlineView.item(atRow: $0)) }

    outlineView.reloadData()
    // reloadData leaves every item collapsed, so this pass is what makes anything below the top
    // level show at all. Three defaults, one exception set each (see `collapsedRepositories`).
    // A search keeps only the folds made in it (`isFolded`). A fold
    // *is* allowed to hide the selected row: the transcript column goes on showing what it was
    // showing, which is what a sidebar fold does everywhere. The time buckets needed the opposite
    // rule only because their fold was automatic — "Older" collapsed itself on every reload, so a
    // session selected inside it was folded away again by the next background refresh, without
    // anyone having asked. Every fold left is an explicit one (`isFolded`).
    // A folded node's children still get their state applied — expanding it later must reveal them
    // in the shape they were left, not a fresh-from-reloadData collapse.
    func applyNode(_ node: RailNode) {
      guard node.isGroupHeading || !node.children.isEmpty else { return }
      if !isFolded(node) { outlineView.expandItem(node) }
      for child in node.children { applyNode(child) }
    }
    for node in nodes { applyNode(node) }

    // Put the rail's highlighted rows back. reloadData() cleared them; the rows to restore are the
    // ones the user was on — sessions, but also a repository heading, which `selectedSessionID`
    // cannot describe. A pick from elsewhere overrides that (see `applyExternalPick`).
    var targetRows = IndexSet()
    var targetAnchor: Int?
    if !applyExternalPick(workspace), !priorSelectionKeys.isEmpty {
      for row in 0..<outlineView.numberOfRows {
        guard let key = selectionKey(of: outlineView.item(atRow: row)) else { continue }
        if priorSelectionKeys.contains(key) { targetRows.insert(row) }
        if key == priorAnchorKey { targetAnchor = row }
      }
    }
    if targetRows.isEmpty, outlineView.selectedRowIndexes.isEmpty {
      // The prior selection is gone (its session closed, its row folded away): fall back to
      // whatever the workspace points at — the session, else its repository heading. Nothing selected
      // at all (a window restored with an empty pointer) leaves the rail unhighlighted, which is
      // the honest answer; see `isFallbackSelection`.
      if let row = (0..<outlineView.numberOfRows).first(where: { index in
        guard let node = outlineView.item(atRow: index) as? RailNode else { return false }
        return RailNode.isFallbackSelection(
          node, sessionID: workspace.selectedSessionID, worktreeID: workspace.selectedWorktreeID)
      }) {
        targetRows = IndexSet(integer: row)
        targetAnchor = row
      }
    }
    if !targetRows.isEmpty, outlineView.selectedRowIndexes != targetRows {
      // Only a single restore can be recognised later by row (see `programmaticRow`); a wider one
      // is covered by `isUpdatingSelection`, which is up for the whole of this block.
      programmaticRow = targetRows.count == 1 ? targetRows.first : nil
      outlineView.selectRowIndexes(targetRows, byExtendingSelection: false)
      selectedRows = targetRows
      anchorRow = targetAnchor ?? targetRows.last
    }

    // Put the reader back where they were. A shorter tree clamps this to the new bottom on its
    // own; selection is left as found, so this never fights a click (a clicked row is already in
    // view). Only a content refresh is being smoothed here, not a deliberate navigation.
    if let clip, let savedScrollOrigin, clip.bounds.origin != savedScrollOrigin {
      clip.scroll(to: savedScrollOrigin)
      outlineView.enclosingScrollView?.reflectScrolledClipView(clip)
    }
  }

  /// A session's id changed with its conversation (`AgentSession.onConversationChange`): what the
  /// rail holds by it — the pick it last applied, a folded result — moves to the new one, so the
  /// row keeps its place and its selection. A query's matches and hits do not: they were found in
  /// the conversation left, and offsets into it point nowhere in the new one. The query is asked
  /// again, which also drops a scan still on its way, since that would land under the old id.
  func sessionRekeyed(from old: UUID, to new: UUID) {
    if lastAppliedSessionID == old { lastAppliedSessionID = new }
    if collapsedResultSessions.remove(old) != nil { collapsedResultSessions.insert(new) }
    guard matches != nil else { return }
    if isSearchingTranscripts {
      let folded = collapsedResultSessions
      runTranscriptSearch()
      collapsedResultSessions = folded
    } else {
      applyTitleFilter()
    }
  }

  /// A pick from *elsewhere* — a new session, a tapped notification, an activation by key —
  /// replaces the selection outright: the window is pointing somewhere new, and carrying a
  /// multi-selection into that would leave rows highlighted that have nothing to do with where
  /// you just went. Returns whether there was one.
  ///
  /// A pick the rail itself made is not that, and telling them apart is what the last test is
  /// for: ⌘-clicking a second row moves the anchor, which the window follows by pointing at it,
  /// and a reload that treated that as a fresh pick would collapse the selection to one row the
  /// instant it was widened. The row already being selected is exactly what says which it is.
  @discardableResult
  private func applyExternalPick(_ workspace: Workspace) -> Bool {
    guard let sessionID = workspace.selectedSessionID, sessionID != lastAppliedSessionID,
      !selectedSessionIDs.contains(sessionID),
      let row = (0..<outlineView.numberOfRows).first(where: {
        (outlineView.item(atRow: $0) as? RailNode)?.session?.id == sessionID
      })
    else { return false }
    programmaticRow = row
    outlineView.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
    selectedRows = IndexSet(integer: row)
    anchorRow = row
    return true
  }

  /// The search-results tree: one header per matched session (recency order, the normal session
  /// row) expanding to a row per hit — the snippet, carrying the offset a click jumps to. A
  /// session that matched on its title alone has no hits, so it shows as a bare header.
  /// Rows with each side session under the session that started it, as deep as the starts go:
  /// a report climbs the same tree — a side session's own side sessions report to it, not to the
  /// top — so a rail that flattened the family would hide who answers to whom. A side session
  /// whose starter is not among `entries` (in the other section, or gone) stands on its own. The
  /// order among siblings is the rail's order, read off `entries`, and a family moves with its
  /// top row.
  private func families(
    _ entries: [Workspace.RailEntry], node: (Workspace.RailEntry) -> RailNode
  ) -> [RailNode] {
    let ids = Set(entries.map(\.session.id))
    var children: [UUID: [Workspace.RailEntry]] = [:]
    var tops: [Workspace.RailEntry] = []
    for entry in entries {
      if let origin = entry.session.origin, !origin.detached, ids.contains(origin.parentID),
        origin.parentID != entry.session.id
      {
        children[origin.parentID, default: []].append(entry)
      } else {
        tops.append(entry)
      }
    }
    // A cycle cannot be made through `start_session` — a session's starter exists before it — but
    // a hand-edited saved state could hold one, and its rows must still be drawn somewhere.
    var placed = Set<UUID>()
    func build(_ entry: Workspace.RailEntry) -> RailNode {
      placed.insert(entry.session.id)
      let row = node(entry)
      row.children = (children[entry.session.id] ?? [])
        .filter { !placed.contains($0.session.id) }
        .map(build)
      return row
    }
    var rows = tops.map(build)
    for entry in entries where !placed.contains(entry.session.id) { rows.append(build(entry)) }
    // A folded family's row says the loudest state inside it — needing you over working — as a
    // folded group's heading does, since a fold that hid a pulsing row is the one thing the rail
    // must not do. Its own state shows when it is the loudest.
    func louden(_ row: RailNode) {
      row.children.forEach(louden)
      guard let session = row.session, !row.children.isEmpty,
        workspace?.collapsedFamilies.contains(session.id.uuidString) == true
      else { return }
      func all(_ node: RailNode) -> [RailNode] { node.children.flatMap { [$0] + all($0) } }
      let below = all(row).compactMap(\.session)
      if row.state != .needsAttention, below.contains(where: { $0.railState == .needsAttention }) {
        row.state = .needsAttention
        // A lock outranks it: the row cannot be acted on, and the lock is what says why.
        if !row.heldElsewhere { row.dot = .rollUp(.needsAttention) }
      } else if row.state != .needsAttention, !session.isWorking,
        below.contains(where: { $0.state == .running && $0.isWorking })
      {
        row.state = .running
        row.workingInside = true
        if !row.heldElsewhere { row.dot = .rollUp(.running) }
      }
    }
    rows.forEach(louden)
    return rows
  }

  /// The Scratch heading, first on the rail: every scratch session of every window, less what the
  /// other windows are showing (`scratchElsewhere`), arranged as a repository's are — the rail's
  /// order, side sessions under their starter, an Archived fold at the foot. Nothing when there is
  /// none: File ▸ New Scratch Session is where the first one comes from.
  private func scratchNode(_ makeSessionRow: (Workspace.RailEntry) -> RailNode) -> RailNode? {
    guard let workspace else { return nil }
    let own = workspace.scratchEntries
    let elsewhere = scratchElsewhere?() ?? []
    let plain = workspace.railOrdered(
      own.filter { !workspace.isArchived($0.session) }
        + elsewhere.filter { !$0.archived }.map(\.entry))
    let archived = workspace.railOrdered(
      own.filter { workspace.isArchived($0.session) } + elsewhere.filter(\.archived).map(\.entry))
    guard !plain.isEmpty || !archived.isEmpty else { return nil }
    var children = families(plain, node: makeSessionRow)
    if !archived.isEmpty {
      children.append(
        RailNode(
          title: "Archived", children: families(archived, node: makeSessionRow),
          section: .archived, sectionKey: Scratch.railID))
    }
    return RailNode(title: "Scratch", children: children, groupRepositoryID: Scratch.railID)
  }

  /// The Scratch heading's rows as last drawn, a line each: `here` or `elsewhere` (held by another
  /// window), the session id and its title, indented two spaces a level; `Archived` for the fold's
  /// heading. Empty when the heading is not drawn. For the `scratch` verb.
  var scratchRowsForScripting: [String] {
    guard let heading = nodes.first(where: { $0.repositoryID == Scratch.railID }) else { return [] }
    func lines(_ node: RailNode, depth: Int) -> [String] {
      let indent = String(repeating: "  ", count: depth)
      let line: String
      if let session = node.session {
        line =
          indent + (isElsewhere(session) ? "elsewhere" : "here") + "\t"
          + session.id.uuidString + "\t" + node.title
      } else {
        line = indent + node.title
      }
      return [line] + node.children.flatMap { lines($0, depth: depth + 1) }
    }
    return heading.children.flatMap { lines($0, depth: 0) }
  }

  /// Whether a row is another window's scratch session, shown here but held there. What acts on a
  /// session — the lifecycle items, Archive, Delete, a rename — acts through the window holding
  /// it, so such a row is selected (and so taken over) first.
  private func isElsewhere(_ session: AgentSession) -> Bool {
    workspace?.session(id: session.id) !== session
  }

  private func resultsNodes(_ makeSessionRow: (Workspace.RailEntry) -> RailNode) -> [RailNode] {
    guard let workspace, let matches else { return [] }
    let matched = workspace.sessions
      .filter { matches.contains($0.id) }
      .sorted { $0.updatedAt > $1.updatedAt }
    return matched.compactMap { session -> RailNode? in
      guard let worktree = workspace.worktree(id: session.worktreeID) else { return nil }
      let header = makeSessionRow(Workspace.RailEntry(session: session, worktree: worktree))
      header.children = (hits[session.id] ?? []).map { hit in
        RailNode(
          title: hit.snippet, session: session,
          matchOffset: hit.offset, matchLength: hit.length)
      }
      return header
    }
  }

  /// The rail's rows top to bottom as identity keys, so two reloads can be compared to tell a
  /// reorder from a content change — and, since `reload` redraws in place when they are equal,
  /// to tell the same *shape*. The depth rides in the key for that: a flat sequence alone cannot
  /// say which parent a row is under.
  private func flattenedKeys(_ nodes: [RailNode], depth: Int = 0) -> [String] {
    nodes.flatMap { ["\(depth):" + $0.identityKey] + flattenedKeys($0.children, depth: depth + 1) }
  }

  func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
    if let node = item as? RailNode { return node.children.count }
    return nodes.count
  }

  func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
    if let node = item as? RailNode { return node.children[index] }
    return nodes[index]
  }

  func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
    if let node = item as? RailNode { return node.isGroupHeading || !node.children.isEmpty }
    return false
  }

  // Deliberately not a group item to AppKit: a source-list group row grows its own Show/Hide
  // disclosure on hover at the trailing edge, which would fight the always-visible one drawn in
  // the cell. The heading still reads as a heading because the cell styles it, and it stays
  // unselectable via shouldSelectItem below.
  func outlineView(_ outlineView: NSOutlineView, isGroupItem item: Any) -> Bool {
    false
  }

  // Shown, so the outline will fold — AppKit ties collapsibility to the cell — and given no room
  // (`RailOutlineView.frameOfOutlineCell`), since every heading carries its own chevron.
  func outlineView(_ outlineView: NSOutlineView, shouldShowOutlineCellForItem item: Any) -> Bool {
    true
  }

  // MARK: - Reordering repositories

  /// The repository heading is a handle because it is a row that *is* what moves: grab it and
  /// everything under it comes along, because it *is* one outline item now. A session row is the
  /// other, for the same reason — the session is what it moves, onto a repository's heading
  /// (`sessionDrop`) or another session's row (`nestDrop`), never to a place in the order, which
  /// is the rail's own.
  ///
  /// Never while searching: the results list is not in repository order, so there is no order
  /// there to rearrange.
  func outlineView(_ outlineView: NSOutlineView, pasteboardWriterForItem item: Any)
    -> NSPasteboardWriting?
  {
    // A session row is a handle too, now that the rail is flat: it is exactly what moves, and
    // where it can go is a repository's heading (Move To by hand), another session's row, or — for
    // a side session — out to the top of its own block. Only one this window holds that can go to
    // one of those now; a row that cannot is not picked up at all, as a heading in a search is not.
    if !isSearching, let node = item as? RailNode, let session = node.session, !node.isHit,
      !isElsewhere(session),
      moveRefusal?(session) == nil || canBePlaced(session) || mayDetach?(session) == true
    {
      let entry = NSPasteboardItem()
      entry.setString(session.id.uuidString, forType: .hukanSessionRow)
      return entry
    }
    // Not the Scratch heading: it stands first in every window, in no group, and moves nowhere.
    guard !isSearching, let node = item as? RailNode,
      let repositoryID = node.groupID ?? (node.isRepositoryHeading ? node.repositoryID : nil),
      repositoryID != Scratch.railID
    else { return nil }
    let entry = NSPasteboardItem()
    entry.setString(
      repositoryID, forType: node.isGroupHeading ? .hukanGroupRow : .hukanRepositoryRow)
    return entry
  }

  func outlineView(
    _ outlineView: NSOutlineView, validateDrop info: NSDraggingInfo, proposedItem item: Any?,
    proposedChildIndex index: Int
  ) -> NSDragOperation {
    if nestDrop(info, item: item, childIndex: index) != nil { return .move }
    if let out = detachDrop(info, item: item, childIndex: index) {
      return out.onHeading ? .move : []
    }
    if let move = sessionDrop(info, item: item) {
      outlineView.setDropItem(move.heading, dropChildIndex: NSOutlineViewDropOnItemIndex)
      return .move
    }
    if info.draggingPasteboard.string(forType: .hukanSessionRow) != nil { return [] }
    guard !isSearching, let workspace,
      let source = (info.draggingSource as? NSView)?.window?.windowController
        as? WorkspaceWindowController,
      Self.allowsDrop(
        repositoryID: draggedRepositoryID(from: info),
        groupID: info.draggingPasteboard.string(forType: .hukanGroupRow),
        from: source.workspace, to: workspace)
    else { return [] }
    if draggedRepositoryID(from: info) != nil,
      case .group(let id, let childIndex) = dropDestination(item: item, childIndex: index),
      let group = nodes.first(where: { $0.groupID == id })
    {
      outlineView.setDropItem(group, dropChildIndex: childIndex)
      return .move
    }
    guard
      draggedRepositoryID(from: info) != nil
        || info.draggingPasteboard.string(forType: .hukanGroupRow) != nil,
      let boundary = dropBoundary(item: item, childIndex: index)
    else { return [] }
    // Retarget rather than refuse. Most of what the outline proposes — a drop *on* a row, or a
    // place among some heading's children — is not a position in the top-level order at all, and
    // refusing those would blink the insertion line out over most of the rail: "not here", when
    // the answer is "here, at this boundary".
    outlineView.setDropItem(nil, dropChildIndex: boundary + scratchOffset)
    return .move
  }

  func outlineView(
    _ outlineView: NSOutlineView, acceptDrop info: NSDraggingInfo, item: Any?, childIndex index: Int
  ) -> Bool {
    if let nesting = nestDrop(info, item: item, childIndex: index) {
      onNestSession?(nesting.session, nesting.parent)
      return true
    }
    if let out = detachDrop(info, item: item, childIndex: index) {
      guard out.onHeading else { return false }
      onDetachSession?(out.session)
      return true
    }
    if let move = sessionDrop(info, item: item) {
      move.source.moveFolder(move.session, to: move.url)
      return true
    }
    guard !isSearching, let workspace else { return false }
    guard
      let source = (info.draggingSource as? NSView)?.window?.windowController
        as? WorkspaceWindowController,
      Self.allowsDrop(
        repositoryID: draggedRepositoryID(from: info),
        groupID: info.draggingPasteboard.string(forType: .hukanGroupRow),
        from: source.workspace, to: workspace)
    else { return false }
    let changed: Bool
    if let id = draggedRepositoryID(from: info) {
      guard let destination = dropDestination(item: item, childIndex: index) else {
        return false
      }
      switch destination {
      case .group(let groupID, let childIndex):
        guard let node = nodes.first(where: { $0.groupID == groupID }),
          let group = workspace.groups.first(where: { $0.id == groupID })
        else { return false }
        let before =
          childIndex >= 0 && childIndex < node.children.count
          ? node.children[childIndex].repositoryID : nil
        let position =
          before.flatMap { group.repositoryIDs.firstIndex(of: $0) } ?? group.repositoryIDs.count
        changed =
          source.workspace === workspace
          ? workspace.moveRailRepository(id, to: groupID, at: position)
          : onAdoptRepository?(source.workspace, id, .group(groupID, position)) ?? false
      case .topLevel(let boundary):
        changed =
          source.workspace === workspace
          ? workspace.moveRailRepository(id, to: nil, at: boundary)
          : onAdoptRepository?(source.workspace, id, .topLevel(boundary)) ?? false
      }
    } else if let id = info.draggingPasteboard.string(forType: .hukanGroupRow) {
      guard let boundary = dropBoundary(item: item, childIndex: index) else { return false }
      changed = workspace.moveRailGroup(id, at: boundary)
    } else {
      return false
    }
    guard changed else { return false }
    onReorderRepositories?()
    return true
  }

  /// A dragged session row dropped *on* another session's row — not between rows, which is a move
  /// (`sessionDrop`) — read as putting it under that one, when it may go there. Within the window
  /// only: a family nests and reports inside the window it is in.
  private func nestDrop(_ info: NSDraggingInfo, item: Any?, childIndex index: Int) -> (
    session: AgentSession, parent: AgentSession
  )? {
    guard !isSearching, index == NSOutlineViewDropOnItemIndex,
      let node = item as? RailNode, let parent = node.session, !node.isHit, !isElsewhere(parent),
      let session = draggedOwnSession(info), mayNest?(session, parent) == true
    else { return nil }
    return (session, parent)
  }

  /// A dragged side session over its own block of the rail — its repository's, or Scratch's. Dropped
  /// *on* the heading (`onHeading`) it is Detach to Top Level: the way out, as a drop on a row
  /// (`nestDrop`) is the way in. Anywhere else in the block it lands nowhere — between rows was
  /// tried as the way out too, and a short drag let go near where it began detached the session
  /// nobody meant to move. Ahead of Move To, which the block would otherwise mean for one in a
  /// linked checkout: the menu still moves it.
  private func detachDrop(_ info: NSDraggingInfo, item: Any?, childIndex index: Int) -> (
    session: AgentSession, onHeading: Bool
  )? {
    guard !isSearching, let session = draggedOwnSession(info), mayDetach?(session) == true
    else { return nil }
    var node = item as? RailNode
    while let current = node, !current.isRepositoryHeading {
      node = outlineView.parent(forItem: current) as? RailNode
    }
    func holds(_ node: RailNode) -> Bool {
      node.session === session || node.children.contains(where: holds)
    }
    guard let heading = node, holds(heading) else { return nil }
    return (session, index == NSOutlineViewDropOnItemIndex && item as? RailNode === heading)
  }

  /// The session whose row is being dragged, when the drag began in this window's rail: what a
  /// pasteboard says from anywhere else is not this window's row being moved. One row only: a drag
  /// of a selection carries every row, and reading the first would act on one nobody pointed at.
  private func draggedOwnSession(_ info: NSDraggingInfo) -> AgentSession? {
    let rows = (info.draggingPasteboard.pasteboardItems ?? []).compactMap {
      $0.string(forType: .hukanSessionRow)
    }
    guard let workspace, let source = info.draggingSource as? NSView, source.window === view.window,
      rows.count == 1, let id = UUID(uuidString: rows[0])
    else { return nil }
    return workspace.session(id: id)
  }

  /// Whether some row of this window's could take `session` dropped on it (`nestDrop`).
  private func canBePlaced(_ session: AgentSession) -> Bool {
    guard let workspace, let mayNest else { return false }
    return workspace.sessions.contains { mayNest(session, $0) }
  }

  /// A dragged session row over this rail, read as a move: the repository heading it is over —
  /// the row itself, or the heading of the block it is in, so the whole block is the target — and
  /// that repository's main checkout, when it is one Move To offers the session (the window
  /// holding the session decides, `WorkspaceWindowController.moveDestinations`). nil for anything
  /// else, which lands nowhere.
  private func sessionDrop(_ info: NSDraggingInfo, item: Any?) -> (
    source: WorkspaceWindowController, session: AgentSession, url: URL, heading: RailNode
  )? {
    guard !isSearching, let workspace,
      let raw = info.draggingPasteboard.string(forType: .hukanSessionRow),
      let id = UUID(uuidString: raw),
      let source = (info.draggingSource as? NSView)?.window?.windowController
        as? WorkspaceWindowController,
      let session = source.workspace.session(id: id),
      source.moveRefusal(session) == nil
    else { return nil }
    var node = item as? RailNode
    while let current = node, !current.isRepositoryHeading {
      node = outlineView.parent(forItem: current) as? RailNode
    }
    guard let heading = node, let repositoryID = heading.repositoryID,
      repositoryID != Scratch.railID,
      let repository = workspace.repositories.first(where: { $0.id == repositoryID }),
      let main = repository.worktrees.first(where: \.isMain) ?? repository.worktrees.first
    else { return nil }
    let url = main.url.standardizedFileURL
    guard
      let destination = source.moveDestinations(for: session).first(where: { destination in
        destination.checkouts.contains { $0.url.standardizedFileURL == url }
      }), destination.refusal == nil
    else { return nil }
    return (source, session, main.url, heading)
  }

  private func draggedRepositoryID(from info: NSDraggingInfo) -> String? {
    info.draggingPasteboard.string(forType: .hukanRepositoryRow)
  }

  static func allowsDrop(
    repositoryID: String?, groupID: String?, from source: Workspace, to destination: Workspace
  ) -> Bool {
    if let repositoryID {
      return source.repositories.contains { $0.id == repositoryID }
        && (source === destination || !destination.repositories.contains { $0.id == repositoryID })
    }
    return source === destination
      && groupID.map { id in
        source.groups.contains { $0.id == id }
      } == true
  }

  enum DropDestination: Equatable {
    case topLevel(Int)
    case group(String, Int)
  }

  /// A repository can land among a group's children; a group itself only has a place at the
  /// top level. Drops deeper in a repository snap to that repository's boundary in its parent.
  static func dropDestination(
    _ nodes: [RailNode], item: Any?, childIndex index: Int, draggingGroup: Bool
  ) -> DropDestination? {
    if !draggingGroup, let node = item as? RailNode,
      let topIndex = topLevelIndex(nodes, of: node), let id = nodes[topIndex].groupID
    {
      let group = nodes[topIndex]
      if node === group {
        return .group(
          id, index < 0 ? NSOutlineViewDropOnItemIndex : min(max(0, index), group.children.count))
      }
      if let child = topLevelIndex(group.children, of: node) { return .group(id, child) }
    }
    return dropBoundary(nodes, item: item, childIndex: index).map(DropDestination.topLevel)
  }

  /// The repository boundary a proposed drop belongs to, as an index into the top level. A
  /// repository is one outline item, so its own index is already a position in the order — a drop
  /// anywhere inside it is a drop on it, and there is no run of rows to snap down through. `-1`,
  /// which is what the space under the last row proposes ("on the outline itself"), is the end of
  /// the list.
  ///
  /// Static, and given the nodes, so the rule can be exercised without an outline view behind it.
  static func dropBoundary(_ nodes: [RailNode], item: Any?, childIndex index: Int) -> Int? {
    guard !nodes.isEmpty else { return nil }
    if let node = item as? RailNode { return topLevelIndex(nodes, of: node) }
    return index < 0 ? nodes.count : min(max(index, 0), nodes.count)
  }

  /// Which top-level row a node sits under — itself, if it is one.
  static func topLevelIndex(_ nodes: [RailNode], of node: RailNode) -> Int? {
    func holds(_ parent: RailNode) -> Bool {
      parent === node || parent.children.contains(where: holds)
    }
    return nodes.firstIndex(where: holds)
  }

  /// The Scratch heading heads the rail but is no place in its order (`Workspace.topLevelOrder`),
  /// so the drop rules are worked out over the rows after it: a top-level index the outline
  /// proposes steps past it, and a drop anywhere on it lands at the head of the order.
  private var orderNodes: [RailNode] { Array(nodes.dropFirst(scratchOffset)) }
  private var scratchOffset: Int { nodes.first?.repositoryID == Scratch.railID ? 1 : 0 }

  private func isInScratch(_ item: Any?) -> Bool {
    guard scratchOffset == 1, let node = item as? RailNode else { return false }
    return Self.topLevelIndex(nodes, of: node) == 0
  }

  /// In the order's terms: what `Workspace.moveRailRepository` and `moveRailGroup` take.
  private func dropBoundary(item: Any?, childIndex index: Int) -> Int? {
    if isInScratch(item) { return 0 }
    let index = item == nil && index >= 0 ? max(0, index - scratchOffset) : index
    return Self.dropBoundary(orderNodes, item: item, childIndex: index)
  }

  private func dropDestination(item: Any?, childIndex index: Int) -> DropDestination? {
    if isInScratch(item) { return .topLevel(0) }
    let index = item == nil && index >= 0 ? max(0, index - scratchOffset) : index
    return Self.dropDestination(orderNodes, item: item, childIndex: index, draggingGroup: false)
  }

  func outlineView(_ outlineView: NSOutlineView, rowViewForItem item: Any) -> NSTableRowView? {
    RailRowView()
  }

  func outlineView(_ outlineView: NSOutlineView, shouldSelectItem item: Any) -> Bool {
    // A repository heading is a destination — selecting it selects the main checkout, so its file
    // tree is reachable with no session named. Only the Archived heading is a pure label.
    guard let node = item as? RailNode else { return false }
    // The Scratch heading has no checkout behind it to select: each of its sessions has its own.
    return !node.isSectionHeading && node.repositoryID != Scratch.railID
  }

  /// The same state signal on a session and on a folded group's aggregate. The dot is the rail's
  /// one signal, so it must not be color-only: the description gives VoiceOver the state the tint
  /// encodes.
  private static func statusDot(symbol: String, tint: NSColor, label: String?, thinking: Bool)
    -> NSImageView
  {
    let dot = NSImageView()
    dot.image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)
    dot.contentTintColor = tint
    dot.symbolConfiguration = .init(pointSize: 11, weight: .semibold)
    dot.setThinkingPulse(thinking)
    return dot
  }

  func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any)
    -> NSView?
  {
    guard let node = item as? RailNode else { return nil }
    let cell = NSTableCellView()
    // Headings and snippets use the standard inset. Session logos use part of it.
    let indent = RailRowView.headingInset

    if node.section == .archived, let sectionKey = node.sectionKey {
      // The Archived heading at the foot of a repository's sessions. Plain case and dimmed, so it
      // never reads like the uppercased repository heading above it. No count: what is in it is
      // one click away, and a number beside every label is a second thing to read on a row whose
      // job is to be one word. No `+` either: nothing new is ever made here.
      let label = NSTextField(labelWithString: node.title)
      label.font = .systemFont(ofSize: 11, weight: .medium)
      label.textColor = .tertiaryLabelColor
      label.translatesAutoresizingMaskIntoConstraints = false
      cell.addSubview(label)

      let expanded = expandedArchives.contains(sectionKey)
      let disclose = NSButton()
      disclose.translatesAutoresizingMaskIntoConstraints = false
      disclose.isBordered = false
      disclose.bezelStyle = .regularSquare
      disclose.imagePosition = .imageOnly
      disclose.image = NSImage(
        systemSymbolName: expanded ? "chevron.down" : "chevron.forward",
        accessibilityDescription: expanded ? "Collapse" : "Expand")
      disclose.symbolConfiguration = .init(pointSize: 9, weight: .semibold)
      disclose.contentTintColor = .tertiaryLabelColor
      disclose.toolTip = expanded ? "Collapse" : "Expand"
      disclose.identifier = NSUserInterfaceItemIdentifier(sectionKey)
      disclose.target = self
      disclose.action = #selector(toggleSection(_:))
      cell.addSubview(disclose)

      NSLayoutConstraint.activate([
        label.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: indent),
        label.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
        disclose.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -4),
        disclose.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
        disclose.widthAnchor.constraint(equalToConstant: 16),
        disclose.heightAnchor.constraint(equalToConstant: 16),
        label.trailingAnchor.constraint(lessThanOrEqualTo: disclose.leadingAnchor, constant: -6),
      ])
      return cell
    }

    if node.isHit {
      // A single search hit: the snippet on one line, dimmed and slightly inset so it reads as
      // a detail under its session header. Clicking it jumps the transcript to the match.
      let label = NSTextField(labelWithString: node.title)
      label.font = .systemFont(ofSize: 11)
      label.textColor = .secondaryLabelColor
      label.lineBreakMode = .byTruncatingTail
      label.translatesAutoresizingMaskIntoConstraints = false
      label.toolTip = node.title
      cell.addSubview(label)
      NSLayoutConstraint.activate([
        label.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: indent + 8),
        label.trailingAnchor.constraint(lessThanOrEqualTo: cell.trailingAnchor, constant: -4),
        label.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
      ])
      return cell
    }

    if let id = node.groupID {
      let editing = editingGroupID == id
      let label =
        editing
        ? NSTextField(string: workspace?.groups.first { $0.id == id }?.name ?? node.title)
        : NSTextField(labelWithString: node.title)
      label.font = .systemFont(ofSize: 11, weight: .semibold)
      label.textColor = .tertiaryLabelColor
      label.translatesAutoresizingMaskIntoConstraints = false
      label.identifier = NSUserInterfaceItemIdentifier(id)
      label.delegate = self
      cell.addSubview(label)
      let collapsed = workspace?.collapsedGroups.contains(id) == true
      let disclose = NSButton(
        image: NSImage(
          systemSymbolName: collapsed ? "chevron.forward" : "chevron.down",
          accessibilityDescription: "Fold group")!, target: self,
        action: #selector(toggleGroup(_:)))
      disclose.isBordered = false
      disclose.identifier = NSUserInterfaceItemIdentifier(id)
      disclose.contentTintColor = .tertiaryLabelColor
      disclose.symbolConfiguration = .init(pointSize: 9, weight: .semibold)
      disclose.translatesAutoresizingMaskIntoConstraints = false
      cell.addSubview(disclose)
      NSLayoutConstraint.activate([
        label.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: indent),
        label.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
        label.trailingAnchor.constraint(lessThanOrEqualTo: disclose.leadingAnchor, constant: -24),
        disclose.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -4),
        disclose.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
        disclose.widthAnchor.constraint(equalToConstant: 16),
      ])
      // Folded, the group would hide exactly what the rail is for, so its heading carries the
      // loudest state inside it: needing you outranks working, and an idle group says nothing.
      if collapsed, let state = node.state {
        let dot = Self.statusDot(
          symbol: state.symbolName, tint: state.tint, label: state.label,
          thinking: state == .running)
        dot.translatesAutoresizingMaskIntoConstraints = false
        cell.addSubview(dot)
        NSLayoutConstraint.activate([
          dot.trailingAnchor.constraint(equalTo: disclose.leadingAnchor, constant: -6),
          dot.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
          dot.widthAnchor.constraint(equalToConstant: 14),
          dot.heightAnchor.constraint(equalToConstant: 14),
        ])
      }
      if editing {
        DispatchQueue.main.async { [weak self, weak label] in
          guard self?.editingGroupID == id, let label else { return }
          // Select through the editor the focus just started, not `selectText`: that ends the
          // editing under way before beginning its own, and the end is read as the name being
          // committed — the field closed the moment it opened.
          label.window?.makeFirstResponder(label)
          label.currentEditor()?.selectAll(nil)
        }
      }
      return cell
    }

    if node.isRepositoryHeading {
      let label = NSTextField(labelWithString: node.title)
      label.font = .systemFont(ofSize: 11, weight: .semibold)
      label.textColor = .tertiaryLabelColor
      label.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
      label.translatesAutoresizingMaskIntoConstraints = false
      cell.addSubview(label)

      NSLayoutConstraint.activate([
        // Past the gutter the line runs down. This is the rail's leftmost edge — everything else
        // is a step in from it.
        label.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: indent),
        label.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
      ])
      // No branch after the name: every session row says which branch it stands on, so the
      // heading saying main's would be the same word again over the rows that already carry it.
      if let repositoryID = node.repositoryID {
        // Our own disclosure, always visible rather than AppKit's hover-only Show/Hide (which
        // is suppressed by returning false from isGroupItem). Because it is a fixed control,
        // the `+` pinned to its left never shifts. It carries its repositoryID on
        // `identifier`, so one action serves every heading; `repositoryID` on a group node is
        // the group's own.
        let collapsed = collapsedRepositories.contains(repositoryID)
        let disclose = NSButton()
        disclose.translatesAutoresizingMaskIntoConstraints = false
        disclose.isBordered = false
        disclose.bezelStyle = .regularSquare
        disclose.imagePosition = .imageOnly
        disclose.image = NSImage(
          systemSymbolName: collapsed ? "chevron.forward" : "chevron.down",
          accessibilityDescription: collapsed ? "Expand" : "Collapse")
        disclose.symbolConfiguration = .init(pointSize: 9, weight: .semibold)
        disclose.contentTintColor = .tertiaryLabelColor
        disclose.toolTip = collapsed ? "Expand" : "Collapse"
        disclose.identifier = NSUserInterfaceItemIdentifier(repositoryID)
        disclose.target = self
        disclose.action = #selector(toggleRepository(_:))
        cell.addSubview(disclose)

        // A per-repository new-session control on the heading itself, which is main: a single
        // footer button has to guess a target worktree once several repositories are open, and on
        // the heading the repository is unambiguous.
        let add = NSButton()
        add.translatesAutoresizingMaskIntoConstraints = false
        add.isBordered = false
        add.bezelStyle = .regularSquare
        add.imagePosition = .imageOnly
        add.image = NSImage(systemSymbolName: "plus", accessibilityDescription: "New session")
        add.symbolConfiguration = .init(pointSize: 10, weight: .semibold)
        add.contentTintColor = .tertiaryLabelColor
        add.toolTip =
          SessionEngine.codex.unavailableReason == nil
          ? "New Claude Code or Codex session" : "New Claude Code session"
        add.identifier = NSUserInterfaceItemIdentifier(repositoryID)
        add.target = self
        add.action = #selector(newSessionInRepository(_:))
        cell.addSubview(add)

        NSLayoutConstraint.activate([
          disclose.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -4),
          disclose.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
          disclose.widthAnchor.constraint(equalToConstant: 16),
          disclose.heightAnchor.constraint(equalToConstant: 16),

          add.trailingAnchor.constraint(equalTo: disclose.leadingAnchor, constant: -4),
          add.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
          add.widthAnchor.constraint(equalToConstant: 16),
          add.heightAnchor.constraint(equalToConstant: 16),
          // The name stops short of the controls, so a long one truncates rather than running
          // under the `+`.
          label.trailingAnchor.constraint(lessThanOrEqualTo: add.leadingAnchor, constant: -6),
        ])
      }
      return cell
    }

    // The shape says how the last turn ended and the fill whether an engine is up for it
    // (`SessionDot`). A working session pulses and nothing else does, so scanning the rail the one
    // moving dot is the one still working; the row view is rebuilt on every state change, so the
    // effect starts and stops with the turn on its own.
    let shown =
      node.dot
      ?? SessionDot(
        symbol: "circle.dashed", tint: .secondaryLabelColor, label: "not running",
        pulses: false)
    let dot = Self.statusDot(
      symbol: shown.symbol, tint: shown.tint, label: shown.label, thinking: shown.pulses)

    let name = NSTextField(labelWithString: node.title)
    name.font = .systemFont(ofSize: 13)
    // A held session is greyed whole — the row reads as "not yours right now" at a glance, the
    // same signal the locked dot carries.
    if node.heldElsewhere { name.textColor = .tertiaryLabelColor }
    name.lineBreakMode = .byTruncatingTail
    name.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

    var trailing: [NSView] = []
    // In results mode a session header carries its hit count, so the list reads as "N matches
    // here" before it is even expanded. Its children are hit rows; a title-only match has none.
    if isSearching, node.children.first?.isHit == true, let session = node.session {
      let count = NSTextField(labelWithString: "\(node.children.count)")
      count.font = .systemFont(ofSize: 10, weight: .semibold)
      count.textColor = .secondaryLabelColor
      count.setContentHuggingPriority(.defaultHigh, for: .horizontal)
      trailing.append(count)

      // Its own chevron, the way the repository and bucket headings carry theirs — the rail
      // suppresses AppKit's triangle, so this is what folds a session's hits by mouse.
      let collapsed = collapsedResultSessions.contains(session.id)
      let disclose = NSButton()
      disclose.translatesAutoresizingMaskIntoConstraints = false
      disclose.isBordered = false
      disclose.bezelStyle = .regularSquare
      disclose.imagePosition = .imageOnly
      disclose.image = NSImage(
        systemSymbolName: collapsed ? "chevron.forward" : "chevron.down",
        accessibilityDescription: collapsed ? "Expand" : "Collapse")
      disclose.symbolConfiguration = .init(pointSize: 9, weight: .semibold)
      disclose.contentTintColor = .tertiaryLabelColor
      disclose.toolTip = collapsed ? "Show matches" : "Hide matches"
      disclose.identifier = NSUserInterfaceItemIdentifier(session.id.uuidString)
      disclose.target = self
      disclose.action = #selector(toggleResultSession(_:))
      disclose.setContentHuggingPriority(.required, for: .horizontal)
      disclose.widthAnchor.constraint(equalToConstant: 16).isActive = true
      disclose.heightAnchor.constraint(equalToConstant: 16).isActive = true
      trailing.append(disclose)
    }
    // A session with side sessions under it carries the same chevron, and folded, how many are
    // inside — the count a results header carries, for the same reason: a folded row should say
    // what it holds.
    if !isSearching, !node.children.isEmpty, let session = node.session {
      let collapsed = workspace?.collapsedFamilies.contains(session.id.uuidString) == true
      if collapsed {
        func count(_ node: RailNode) -> Int { node.children.reduce(0) { $0 + 1 + count($1) } }
        let label = NSTextField(labelWithString: "\(count(node))")
        label.font = .systemFont(ofSize: 10, weight: .semibold)
        label.textColor = .secondaryLabelColor
        label.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        trailing.append(label)
      }
      let disclose = NSButton()
      disclose.translatesAutoresizingMaskIntoConstraints = false
      disclose.isBordered = false
      disclose.bezelStyle = .regularSquare
      disclose.imagePosition = .imageOnly
      disclose.image = NSImage(
        systemSymbolName: collapsed ? "chevron.forward" : "chevron.down",
        accessibilityDescription: collapsed ? "Expand" : "Collapse")
      disclose.symbolConfiguration = .init(pointSize: 9, weight: .semibold)
      disclose.contentTintColor = .tertiaryLabelColor
      disclose.toolTip = collapsed ? "Show side sessions" : "Hide side sessions"
      disclose.identifier = NSUserInterfaceItemIdentifier(session.id.uuidString)
      disclose.target = self
      disclose.action = #selector(toggleFamily(_:))
      disclose.setContentHuggingPriority(.required, for: .horizontal)
      disclose.widthAnchor.constraint(equalToConstant: 16).isActive = true
      disclose.heightAnchor.constraint(equalToConstant: 16).isActive = true
      trailing.append(disclose)
    }
    // How long since you last instructed it, at the trailing edge. The instruction rather than
    // the last activity, because it is the sort key: the numbers then read in order down the
    // column, where "last activity" would put a `2m` above a `30s` whenever an agent was still
    // talking. This is the date information the time buckets carried, without their boundaries.
    // Read off the session at draw time, not stored on the node, so the minute tick (see
    // `ageTick`) redraws it without a reload.
    var age: NSTextField?
    if let session = node.session, node.matchOffset == nil,
      let text = AgentSession.age(since: session.lastInstructedAt)
    {
      let label = NSTextField(labelWithString: text)
      label.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
      // Tertiary: quaternary is for a refinement of something already on the row, and this is
      // the one thing here that is read as a value in its own right.
      label.textColor = .tertiaryLabelColor
      label.setContentHuggingPriority(.required, for: .horizontal)
      label.setContentCompressionResistancePriority(.required, for: .horizontal)
      age = label
    }
    let marker: NSView
    if let session = node.session {
      marker = RailAgentIcon(
        engine: session.engine, dot: dot, state: shown.label, dimmed: node.heldElsewhere)
    } else {
      marker = dot
    }
    let row = NSStackView(views: [marker, name] + trailing)
    row.orientation = .horizontal
    row.alignment = .centerY
    row.spacing = Self.titleGap
    // The age sits in the trailing gravity area, so it lines up down the column at the edge —
    // the same edge the headings' chevrons keep — rather than following each title's length.
    if let age { row.addView(age, in: .trailing) }
    row.translatesAutoresizingMaskIntoConstraints = false
    cell.addSubview(row)
    NSLayoutConstraint.activate([
      row.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: Self.iconInset),
      row.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -4),
      row.topAnchor.constraint(equalTo: cell.topAnchor),
      row.heightAnchor.constraint(equalToConstant: outlineView.rowHeight),
    ])
    // The branch and tags wrap under the title, leaving the marker in its own column.
    if let detail = detail(of: node), let session = node.session {
      let flow = TagFlowView(tags: detail.tags, branch: detail.branch, status: detail.status) {
        [weak self] url in
        self?.openTag(url, of: session)
      }
      flow.translatesAutoresizingMaskIntoConstraints = false
      cell.addSubview(flow)
      let width = tagWidth(of: node)
      let flowHeight = TagFlowView.height(
        of: detail.tags, branch: detail.branch, status: detail.status, width: width)
      NSLayoutConstraint.activate([
        flow.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: Self.tagLeading),
        flow.widthAnchor.constraint(equalToConstant: width),
        flow.topAnchor.constraint(equalTo: cell.topAnchor, constant: Self.tagTop),
        flow.heightAnchor.constraint(equalToConstant: flowHeight),
      ])
      // What the session's subagents are doing, and where their work went — each a line of its own
      // below, at the indent of the line above, so the row reads as one task and what it sent out.
      var lines: [NSView] = []
      for agent in detail.agents { lines.append(Self.agentsLine(agent)) }
      for child in detail.childWorktrees {
        lines.append(Self.childWorktreeLine(child))
      }
      for (index, line) in lines.enumerated() {
        line.translatesAutoresizingMaskIntoConstraints = false
        cell.addSubview(line)
        let top =
          Self.tagTop + flowHeight + CGFloat(index + 1) * Self.extraLineGap
          + CGFloat(index) * Self.extraLineHeight
        NSLayoutConstraint.activate([
          line.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: Self.tagLeading),
          line.trailingAnchor.constraint(lessThanOrEqualTo: cell.trailingAnchor, constant: -4),
          line.topAnchor.constraint(equalTo: cell.topAnchor, constant: top),
          line.heightAnchor.constraint(equalToConstant: Self.extraLineHeight),
        ])
      }
    }
    return cell
  }

  /// The lines a row adds below its branch and tags — one per kind of thing its subagents left.
  private static let extraLineHeight: CGFloat = 16
  private static let extraLineGap: CGFloat = 3

  /// `Write tag tests · Bash`, the person glyph in front: one subagent at work, what it was sent to
  /// do and the last tool it used.
  private static func agentsLine(_ text: String) -> NSView {
    let glyph = NSImageView(
      image: NSImage(systemSymbolName: "person.fill", accessibilityDescription: "Subagent")
        ?? NSImage())
    glyph.symbolConfiguration = .init(pointSize: 9, weight: .regular)
    glyph.contentTintColor = .systemGreen
    let label = NSTextField(labelWithString: text)
    label.font = .systemFont(ofSize: 11)
    label.textColor = .systemGreen
    label.lineBreakMode = .byTruncatingTail
    label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    let row = NSStackView(views: [glyph, label])
    row.orientation = .horizontal
    row.alignment = .centerY
    row.spacing = 4
    return row
  }

  /// A worktree a subagent made, under the branch of the session that sent it: its branch, struck
  /// through if git no longer lists it.
  private static func childWorktreeLine(_ branch: BranchMark.Content) -> NSView {
    let mark = BranchMark(branch)
    mark.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    let row = NSStackView(views: [mark])
    row.orientation = .horizontal
    row.alignment = .centerY
    row.spacing = 6
    row.edgeInsets = NSEdgeInsets(top: 0, left: 12, bottom: 0, right: 0)
    return row
  }

  // MARK: - The line under the title

  /// A chip naming a page was clicked. The page is the task's, so it opens on the desk of the
  /// session it labels, and the session is selected first, since the desk on screen is the
  /// selected session's. ⌘ sends the page out to the default browser instead and leaves the rail
  /// where it was — the transcript's link rule, read the same way here.
  private func openTag(_ url: URL, of session: AgentSession) {
    if !NSEvent.modifierFlags.contains(.command) { selectSessions([session.id]) }
    onOpenTag?(url, session)
  }

  /// What a session row draws under its title.
  struct RowDetail {
    /// nil on a scratch session's row: a scratch directory is not a git repository, and its name —
    /// a date and six hex digits — is no branch, so the line starts at the tags.
    var branch: BranchMark.Content?
    var tags: [String]
    /// A line per subagent at work — what it was sent to do and the last tool it used — with what
    /// does not fit folded into a last `+2 more`; empty when none runs.
    var agents: [String] = []
    /// The worktrees its subagents made that git still lists. A subagent is no row of its own —
    /// nobody can speak to one directly, its approvals come to the parent — so where its work went
    /// is said here, on the row of the session that sent it.
    var childWorktrees: [BranchMark.Content] = []
    /// The session's status: the first sentence of its last turn's `wrap_up` recap, closing the
    /// line, until a message opens the next turn.
    var status: String?
    /// How many lines the row draws below the branch and tags.
    var extraLines: Int { agents.count + childWorktrees.count }
  }

  /// The line under a session row's title, or nil on a row that has none — a hit, a heading, or a
  /// scratch session's row with nothing to say, since scratch stands on no branch.
  func detail(of node: RailNode) -> RowDetail? {
    guard node.matchOffset == nil, let session = node.session else { return nil }
    var detail: RowDetail
    if let gone = session.goneWorktree {
      detail = RowDetail(
        branch: .init(
          name: gone.branch ?? gone.url.lastPathComponent, isGone: true, path: gone.url.path),
        tags: SessionTags.chips(tags: session.tags, pullRequests: session.pullRequests))
    } else {
      guard let worktree = workspace?.worktree(id: session.worktreeID) ?? node.worktree else {
        return nil
      }
      detail = RowDetail(
        branch: worktree.repository.isScratch && worktree.branch == nil
          ? nil : .init(name: worktree.displayName, path: worktree.url.path),
        tags: SessionTags.chips(tags: session.tags, pullRequests: session.pullRequests))
    }
    detail.status = session.wrapUpStatus
    detail.agents = Self.agentLines(session.runningSubagents)
    if let workspace {
      detail.childWorktrees = session.subagentWorktrees.compactMap { url in
        guard let worktree = workspace.worktree(atRoot: url), worktree.id != session.worktreeID
        else { return nil }
        return BranchMark.Content(name: worktree.displayName, path: worktree.url.path)
      }
    }
    if detail.branch == nil, detail.tags.isEmpty, detail.status == nil, detail.extraLines == 0 {
      return nil
    }
    return detail
  }

  /// The running subagents as the row says them: one each, in the order they were started — what
  /// it was sent to do, then the last tool it used — up to `agentLimit`, past which the rest are a
  /// count, since a row that grew a line per subagent without end would push the rail's other
  /// sessions off the column.
  static func agentLines(_ running: [AgentSession.RunningSubagent]) -> [String] {
    let shown = running.count > agentLimit ? agentLimit - 1 : running.count
    var lines = running.prefix(shown).map { agent -> String in
      let what = agent.description.isEmpty ? "Subagent" : agent.description
      return agent.lastTool.map { "\(what) · \($0)" } ?? what
    }
    if running.count > shown { lines.append("+\(running.count - shown) more") }
    return lines
  }
  static let agentLimit = 3

  /// Spend part of the heading inset on the logo to preserve the title's width.
  private static let iconInset: CGFloat = 4
  private static let titleGap: CGFloat = 5
  private static let tagLeading = iconInset + RailAgentIcon.size.width + titleGap
  /// The first tag line's top, tucked up under the title line rather than a whole row below it.
  private static let tagTop: CGFloat = 22
  private static let tagBottom: CGFloat = 6

  /// A tagged row is as tall as its tags wrap to at the width it has, worked out before the row is
  /// made: the outline asks for every height to place the rows, and a row's height cannot be read
  /// off a cell that does not exist yet. The width is the column's less the row's indent, the
  /// outline's own per level and the rail's once.
  func outlineView(_ outlineView: NSOutlineView, heightOfRowByItem item: Any) -> CGFloat {
    guard let node = item as? RailNode, let detail = detail(of: node) else {
      return outlineView.rowHeight
    }
    let line = TagFlowView.height(
      of: detail.tags, branch: detail.branch, status: detail.status, width: tagWidth(of: node))
    let extra = CGFloat(detail.extraLines) * (Self.extraLineGap + Self.extraLineHeight)
    return Self.tagTop + line + extra + Self.tagBottom
  }

  /// The width a row's tags wrap in: the row's cell, less the row's own inset and the status dot.
  /// The cell is worked out from the rail's width rather than read off the outline, which cannot be
  /// asked for a row's frame while it is still asking for the heights that place it, and rather
  /// than from the column's, which lags behind a resize and was still at its initial 100pt when the
  /// first heights were asked. The cell is given exactly this width too, so the lines it draws are
  /// the lines counted.
  func tagWidth(of node: RailNode) -> CGFloat {
    let level = CGFloat(max(outlineView.level(forItem: node), 0))
    let cell =
      outlineView.bounds.width - Self.cellLeading - level * outlineView.indentationPerLevel
      - Self.cellTrailing
    return cell - Self.tagLeading - 4
  }

  /// Where the source-list outline puts a top-level cell, in from each edge of the rail. The
  /// style's own insets, measured rather than documented — `SessionTagsTests` holds them against
  /// the outline's real cell frames, so a release that moves them fails there and not on screen.
  static let cellLeading: CGFloat = 25
  static let cellTrailing: CGFloat = 16

  /// The width the tagged rows were last measured at; a frame change that kept it is a move.
  private var lastTagWidth: CGFloat = 0

  /// The rail changed width, so a tagged row may wrap onto a different number of lines — and its
  /// cell, which was given the old width, has to be made again.
  @objc private func railDidResize(_ notification: Notification) {
    guard outlineView.bounds.width != lastTagWidth else { return }
    lastTagWidth = outlineView.bounds.width
    let tagged = IndexSet(
      (0..<outlineView.numberOfRows).filter {
        (outlineView.item(atRow: $0) as? RailNode).flatMap(detail(of:)) != nil
      })
    guard !tagged.isEmpty else { return }
    outlineView.reloadData(forRowIndexes: tagged, columnIndexes: IndexSet(integer: 0))
    NSAnimationContext.runAnimationGroup { context in
      context.duration = 0
      outlineView.noteHeightOfRows(withIndexesChanged: tagged)
    }
  }

  /// The sessions a click on `row` acts on. The AppKit rule, spelled out because getting it wrong
  /// means deleting four things when one was meant: a click inside the selection acts on the
  /// selection, a click outside it acts on that row alone. Sessions only — a heading is never part
  /// of a batch.
  private func clickedSessions(row: Int) -> [AgentSession] {
    guard row >= 0 else { return [] }
    let rows = outlineView.selectedRowIndexes.contains(row) ? outlineView.selectedRowIndexes : [row]
    return rows.compactMap { (outlineView.item(atRow: $0) as? RailNode)?.session }
  }

  /// Built per click rather than kept around: what it offers depends on where the click
  /// landed, and `clickedRow` is only meaningful during the click.
  func menuNeedsUpdate(_ menu: NSMenu) {
    menu.removeAllItems()

    let row = outlineView.clickedRow
    let node = row >= 0 ? outlineView.item(atRow: row) as? RailNode : nil
    func groupItem(_ title: String, _ action: Selector, _ value: Any?) -> NSMenuItem {
      let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
      item.target = self
      item.representedObject = value
      return item
    }
    if let id = node?.groupID {
      menu.addItem(groupItem("Rename", #selector(renameClickedGroup(_:)), id))
      menu.addItem(groupItem("Ungroup", #selector(ungroupClickedGroup(_:)), id))
      return
    }
    if node == nil {
      menu.addItem(groupItem("New Group", #selector(createClickedGroup(_:)), nil))
      // The rail's order, from the rail itself — the same items the toolbar's glyph pulls down.
      if let fillSortMenu {
        let submenu = NSMenu(title: "Sort By")
        fillSortMenu(submenu)
        let sort = NSMenuItem(title: "Sort By", action: nil, keyEquivalent: "")
        sort.submenu = submenu
        menu.addItem(sort)
      }
    }
    // A row under Scratch: the heading, or a session standing in a scratch directory. It has no
    // worktrees to choose among, no group to join and nothing to close — a scratch directory leaves
    // with its last session.
    let isScratch = node?.repositoryID.map { $0 == Scratch.railID || Scratch.contains($0) } == true
    if let node, node.isRepositoryHeading, !isScratch, let id = node.repositoryID, let workspace {
      // A worktree is no row of its own, so this is where a session is started in one that has
      // none — the heading's `+` is main's. Only when there is more than main to choose from.
      let worktrees = workspace.worktrees.filter { $0.repositoryID == id }
      if worktrees.count > 1 {
        let submenu = NSMenu(title: "New Session In")
        for worktree in worktrees {
          let item = groupItem(
            worktree.displayName, #selector(newSessionInClickedWorktree(_:)), worktree.id)
          item.toolTip = worktree.url.path
          submenu.addItem(item)
        }
        let start = NSMenuItem(title: "New Session In", action: nil, keyEquivalent: "")
        start.submenu = submenu
        menu.addItem(start)
        let codex = NSMenuItem(title: "New Codex Session In", action: nil, keyEquivalent: "")
        let targets = NSMenu(title: codex.title)
        for worktree in worktrees {
          targets.addItem(codexSessionItem(worktree.displayName, target: worktree.id))
        }
        codex.toolTip = SessionEngine.codex.unavailableReason
        codex.isEnabled = codex.toolTip == nil
        if codex.toolTip == nil { codex.submenu = targets }
        menu.addItem(codex)
        menu.addItem(.separator())
      }
      let submenu = NSMenu(title: "Move to Group")
      for group in workspace.orderedGroups {
        let item = groupItem(group.name, #selector(moveClickedRepository(_:)), [id, group.id])
        item.state = workspace.groupID(for: id) == group.id ? .on : .off
        submenu.addItem(item)
      }
      submenu.addItem(.separator())
      submenu.addItem(groupItem("New Group", #selector(createClickedGroup(_:)), id))
      let move = NSMenuItem(title: "Move to Group", action: nil, keyEquivalent: "")
      move.submenu = submenu
      menu.addItem(move)
      if workspace.groupID(for: id) != nil {
        menu.addItem(
          groupItem("Remove from Group", #selector(moveClickedRepository(_:)), [id, ""]))
      }
      menu.addItem(.separator())
    }
    let sessions = clickedSessions(row: row)
    // What the lifecycle items act on: never a held session — it belongs to another process, and
    // we do not act on what we do not own — so a batch quietly narrows to the ones that are ours
    // rather than refusing outright. The copy items below act on the whole set instead, held rows
    // included: that narrowing is about acting, and naming a session is only reading it.
    // Nor another window's scratch session: what acts on it acts through the window holding it.
    let clicked = sessions.filter { !$0.isHeldElsewhere && !isElsewhere($0) }
    /// `count` suffixes a batch and is left off a single: "Stop Session" reads better than
    /// "Stop 1 Session", and the singular is overwhelmingly the case.
    func label(_ verb: String, _ noun: String = "Session") -> String {
      clicked.count == 1 ? "\(verb) \(noun)" : "\(verb) \(clicked.count) \(noun)s"
    }
    func add(_ title: String, _ action: Selector) {
      let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
      item.target = self
      item.representedObject = clicked
      menu.addItem(item)
    }
    // A session's own lifecycle, from its row. Running: Restart (cycle the engine, resume)
    // and Stop (take it down; the next send resumes). Not running: Start, the deliberate eager
    // bring-up that is the counterpart to Stop. All distinct from Escape's turn-interrupt, which
    // stops the turn but leaves the engine up.
    if !clicked.isEmpty {
      // A mixed batch gets both, each acting on the half it applies to — refusing a batch because
      // one row of it is already running would make the act depend on state you cannot see once
      // five rows are selected.
      if clicked.contains(where: \.isRunning) {
        add(label("Restart"), #selector(restartClickedSessions(_:)))
        if !clicked.contains(where: { $0.isRunning && $0.canRestart }) {
          menu.items.last?.action = nil
          menu.items.last?.toolTip =
            clicked.lazy.filter(\.isRunning).compactMap(\.lifecycleUnavailableReason).first
        }
        add(label("Stop"), #selector(stopClickedSessions(_:)))
      }
      if clicked.contains(where: { !$0.isRunning }) {
        add(label("Start"), #selector(startClickedSessions(_:)))
        if !clicked.contains(where: { !$0.isRunning && $0.canStart }) {
          menu.items.last?.action = nil
          menu.items.last?.toolTip =
            clicked.lazy.filter { !$0.isRunning }.compactMap(\.lifecycleUnavailableReason).first
        }
      }
      // Back to the conversation a reset replaced — the desktop app's "Resume previous session".
      // One session's, and only while nothing is under way that the swap would cut. Not asked:
      // nothing is deleted, and the conversation left becomes the previous one, a click away.
      if clicked.count == 1, let session = clicked.first, session.canResumePreviousConversation {
        add("Resume Previous Conversation", #selector(resumeClickedPreviousConversation(_:)))
        let home = workspace?.transcriptHome(of: session)
        if let item = menu.items.last {
          if let previous = session.previousConversationIDs.last, session.engine == .claude,
            !(home.map { ClaudeSessionStore.isResumable(id: previous, worktree: $0) } ?? false)
          {
            item.action = nil
            item.toolTip = "The previous conversation left no transcript to resume."
          } else if workspace?.previousConversationIsFree(for: session) != true {
            item.action = nil
            item.toolTip = "Another process has the previous conversation open."
          }
        }
      }
      // To a checkout of another open repository, conversation and all — the desktop app's move,
      // which the engine does. One session's, greyed with the reason when it cannot move now, as
      // Rename is; a repository with several checkouts names them one level down.
      if clicked.count == 1, let session = clicked.first {
        let move = NSMenuItem(title: "Move To", action: nil, keyEquivalent: "")
        let destinations = moveDestinations?(session) ?? []
        if let refusal = moveRefusal?(session) {
          move.toolTip = refusal
        } else if destinations.isEmpty {
          move.toolTip = "No other repository is open."
        } else {
          let submenu = NSMenu()
          for destination in destinations {
            func item(_ title: String, _ url: URL) -> NSMenuItem {
              let item = NSMenuItem(
                title: title, action: #selector(moveClickedSession(_:)), keyEquivalent: "")
              item.target = self
              item.representedObject = [session, url] as [Any]
              if let refusal = destination.refusal {
                item.action = nil
                item.toolTip = refusal
              }
              return item
            }
            if destination.checkouts.count == 1, let only = destination.checkouts.first {
              submenu.addItem(item(destination.title, only.url))
            } else {
              let parent = NSMenuItem(title: destination.title, action: nil, keyEquivalent: "")
              let checkouts = NSMenu()
              for checkout in destination.checkouts {
                checkouts.addItem(item(checkout.title, checkout.url))
              }
              parent.submenu = checkouts
              submenu.addItem(parent)
            }
          }
          move.submenu = submenu
        }
        menu.addItem(move)
        // Out of its repository into a new scratch directory, by the same move. An item of its
        // own, not a Move To destination: there is no scratch directory to choose, one is made.
        // Not on a scratch session, which is in one already.
        if workspace?.worktree(id: session.worktreeID)?.repository.isScratch == false {
          let scratch = NSMenuItem(
            title: "Move to Scratch", action: #selector(moveClickedSessionToScratch(_:)),
            keyEquivalent: "")
          scratch.target = self
          scratch.representedObject = session
          if let refusal = scratchMoveRefusal?(session) {
            scratch.action = nil
            scratch.toolTip = refusal
          } else {
            scratch.toolTip =
              "Moves the conversation to a new, empty scratch directory. The repository's files "
              + "stay where they are."
          }
          menu.addItem(scratch)
        }
      }
      menu.addItem(.separator())
    }
    // The ways to name a session: the tags it is labelled with, the file to read it out of, the
    // id to resume it by, and the name other sessions message it by. They sit between the lifecycle items and the Archive/Delete pair, which is where the files
    // panel puts Copy Path — after what merely acts on the thing, before what destroys it — and
    // nothing may come between Archive and Delete, since the pair is read as one choice.
    if !sessions.isEmpty {
      func copy(_ title: String, _ action: Selector) {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        item.representedObject = sessions
        menu.addItem(item)
      }
      let count = sessions.count
      // A third way to name it, and the one written by hand. One session at a time: a batch would
      // have to say whose tags the field opens on, and replacing five lists with one is a different
      // act from labelling a row.
      if count == 1, !clicked.isEmpty {
        // The name first: it is what the row is read by, and the tags under it after. Off unless
        // the engine is running: the name is the engine's to write, and starting one only to
        // rename is more than a rename is worth.
        copy("Rename…", #selector(renameClickedSession(_:)))
        if let rename = menu.items.last, let session = sessions.first {
          if !session.isRunning {
            rename.action = nil
            rename.toolTip = "Start the session to rename it."
          } else if session.engine == .codex, session.codexThread == nil {
            // Codex renames a thread, and there is none until the first message starts it.
            rename.action = nil
            rename.toolTip = "Send a message first; Codex names a conversation once it starts."
          }
        }
        copy("Edit Tags…", #selector(editClickedTags(_:)))
        if let session = clicked.first, let text = session.lastAnswer,
          let item = exchangeItem?(session, text)
        {
          menu.addItem(item)
        }
        // A side session worth keeping past the work that started it is moved out from under
        // that session rather than archived with it (see `SessionOrigin`).
        if let origin = sessions.first?.origin, !origin.detached {
          copy("Detach to Top Level", #selector(detachClickedSession(_:)))
        }
      }
      copy(
        count == 1 ? "Copy Transcript Path" : "Copy \(count) Transcript Paths",
        #selector(copyClickedTranscriptPaths(_:)))
      if sessions.allSatisfy({ $0.engine == .codex && $0.codexThread?.path == nil }) {
        menu.items.last?.action = nil
        menu.items.last?.toolTip = "Codex has not reported a transcript path."
      }
      copy(
        count == 1 ? "Copy Session ID" : "Copy \(count) Session IDs",
        #selector(copyClickedSessionIDs(_:)))
      if sessions.allSatisfy({ $0.nativeID == nil }) {
        menu.items.last?.action = nil
        menu.items.last?.toolTip = "Codex has not saved a thread yet."
      }
      // Counted by what will be copied rather than by the rows: only a session whose engine is up
      // has a name, and a batch of five with two running copies two. Off when none has one —
      // starting an engine to read a name off it would be acting where this item only reads.
      let names = agentNames(of: sessions).count
      copy(
        names <= 1 ? "Copy Agent Name" : "Copy \(names) Agent Names",
        #selector(copyClickedAgentNames(_:)))
      if names == 0, let item = menu.items.last {
        item.action = nil
        item.toolTip =
          sessions.allSatisfy { $0.engine == .codex }
          ? "Codex sessions have no agent name."
          : "A session has a name only while it is running."
      }
      menu.addItem(.separator())
    }
    if !clicked.isEmpty {
      // Archive and Delete are one pair, in that order: both are "get this row out of the way",
      // and they are the two answers to it — the reversible one, then the one that cannot be
      // undone. Reading them together is what says which is which, so no separator comes between.
      // Which way Archive goes is read off the set rather than offered both ways — a batch holding
      // some of each archives, since that is the direction that makes the selection uniform.
      // Only main's sessions are offered it at all (see `Workspace.canArchive`), so a right-click
      // in a linked worktree simply does not carry the pair — an item that would refuse is worse
      // than no item.
      let archivable = clicked.filter { workspace?.canArchive($0) == true }
      let unarchived = archivable.filter { workspace?.archivedSessionIDs.contains($0.id) != true }
      if archivable.isEmpty {
        // Nothing to offer.
      } else if unarchived.isEmpty {
        let item = NSMenuItem(
          title: archivable.count == 1
            ? "Unarchive Session" : "Unarchive \(archivable.count) Sessions",
          action: #selector(unarchiveClickedSessions(_:)), keyEquivalent: "")
        item.target = self
        item.representedObject = archivable
        menu.addItem(item)
      } else {
        let item = NSMenuItem(
          title: unarchived.count == 1
            ? "Archive Session" : "Archive \(unarchived.count) Sessions",
          action: #selector(archiveClickedSessions(_:)), keyEquivalent: "")
        item.target = self
        item.representedObject = unarchived
        menu.addItem(item)
      }
      // As Start and Restart do, a batch acts on the rows it can: one row that cannot go yet
      // does not hold the others back, and the item counts what will actually be deleted.
      let deletable = clicked.filter(\.canDelete)
      let held = clicked.lazy.filter { !$0.canDelete }.compactMap(\.lifecycleUnavailableReason)
      let deleteTitle =
        deletable.count == 1 || clicked.count == 1
        ? "Delete Session…"
        : "Delete \(deletable.isEmpty ? clicked.count : deletable.count) Sessions…"
      add(deleteTitle, #selector(deleteClickedSessions(_:)))
      if let item = menu.items.last {
        if deletable.isEmpty {
          item.action = nil
        } else {
          item.representedObject = deletable
        }
        item.toolTip = held.first
      }
      menu.addItem(.separator())
    }
    // Offered on any row of the repository, not just its heading — with a rail this dense
    // the heading is a small target, and every row belongs to exactly one repository.
    if isScratch {
      let new = NSMenuItem(
        title: "New Scratch Session",
        action: #selector(newSessionInClickedRepository(_:)), keyEquivalent: "")
      new.target = self
      new.representedObject = Scratch.railID
      menu.addItem(new)
      menu.addItem(codexSessionItem("New Codex Scratch Session", target: Scratch.railID))
      menu.addItem(.separator())
    } else if let repositoryID = node?.repositoryID {
      let new = NSMenuItem(
        title: "New Session",
        action: #selector(newSessionInClickedRepository(_:)), keyEquivalent: "")
      new.target = self
      new.representedObject = repositoryID
      menu.addItem(new)
      menu.addItem(codexSessionItem("New Codex Session", target: repositoryID))
      let close = NSMenuItem(
        title: "Close \((repositoryID as NSString).lastPathComponent)",
        action: #selector(closeClickedRepository(_:)), keyEquivalent: "")
      close.target = self
      close.representedObject = repositoryID
      menu.addItem(close)
      menu.addItem(.separator())
    }

    // nil target: this walks the responder chain up to the window controller, the same way
    // the empty-state button reaches it. A session with no folder is the other way to start.
    if !isScratch {
      menu.addItem(
        NSMenuItem(
          title: "New Scratch Session",
          action: #selector(WorkspaceWindowController.newScratchSession(_:)),
          keyEquivalent: ""))
      menu.addItem(codexSessionItem("New Codex Scratch Session", target: Scratch.railID))
    }
    menu.addItem(
      NSMenuItem(
        title: "Open Repository…",
        action: #selector(WorkspaceWindowController.openRepository(_:)),
        keyEquivalent: ""))
    // Reopening in the place you closed from. This is what a closed repository left as a dimmed
    // row on the rail would have bought, without the row: a repository that is closed has no
    // worktrees, no sessions and nothing measured, so it would sit here saying nothing for good —
    // on the one column whose job is to show what is waiting on you.
    let recent = NSMenuItem(title: "Open Recent", action: nil, keyEquivalent: "")
    recent.submenu = RecentRepositoriesMenu(title: "Open Recent")
    menu.addItem(recent)
  }

  /// The tags as one line, a comma between, in a sheet: the row has no room for a field of its own,
  /// and a tag is decided against the ticket rather than against the rows around it, which is what
  /// keeps a group's name on its row instead.
  @objc private func editClickedTags(_ sender: NSMenuItem) {
    guard let session = (sender.representedObject as? [AgentSession])?.first else { return }
    let alert = NSAlert()
    alert.messageText = "Tags"
    alert.informativeText =
      "Separate tags with commas. Write each as kind: value — only the value is shown, and the "
      + "kind picks its colour. End one with <https://…> to open that page when it is clicked."
    let field = NSTextField(string: SessionTags.joined(session.tags))
    field.placeholderString = "JIRA: ABC-123, PR: #42"
    field.frame = NSRect(x: 0, y: 0, width: 360, height: 22)
    alert.accessoryView = field
    alert.addButton(withTitle: "Save")
    alert.addButton(withTitle: "Cancel")
    alert.window.initialFirstResponder = field
    let apply = { [weak self] (response: NSApplication.ModalResponse) in
      guard response == .alertFirstButtonReturn else { return }
      self?.onSetTags?(session, SessionTags.parse(field.stringValue))
    }
    if let window = view.window {
      alert.beginSheetModal(for: window, completionHandler: apply)
    } else {
      apply(alert.runModal())
    }
  }

  /// The name typed in a sheet, like the tags beside it: a name is decided against what the
  /// conversation is about rather than against the rows around it. Suggest asks the engine for one
  /// drawn up from the conversation — the opening message and the latest few — and puts it in the
  /// field to keep or edit; nothing is named until Rename is pressed.
  @objc private func renameClickedSession(_ sender: NSMenuItem) {
    guard let session = (sender.representedObject as? [AgentSession])?.first else { return }
    let alert = NSAlert()
    alert.messageText = "Rename Session"
    alert.informativeText =
      "\(session.engine.name) keeps the name in the conversation."
    let field = NSTextField(string: session.title ?? "")
    field.placeholderString = "What this session is for"
    let suggest = SuggestButton(title: "Suggest", target: nil, action: nil)
    suggest.bezelStyle = .rounded
    suggest.toolTip = "Ask \(session.engine.name) for a name drawn up from the conversation"
    suggest.isEnabled = session.canSuggestTitle
    suggest.onPress = { [weak self, weak field, weak suggest] in
      guard let self, let onSuggestTitle = self.onSuggestTitle else { return }
      let previous = field?.stringValue
      suggest?.isEnabled = false
      onSuggestTitle(session) { title in
        suggest?.isEnabled = session.canSuggestTitle
        guard let title, let field else { return NSSound.beep() }
        guard field.stringValue == previous else { return }
        field.stringValue = title
        field.currentEditor()?.selectAll(nil)
      }
    }
    let row = NSStackView(views: [field, suggest])
    row.orientation = .horizontal
    row.frame = NSRect(x: 0, y: 0, width: 400, height: 24)
    field.widthAnchor.constraint(greaterThanOrEqualToConstant: 300).isActive = true
    alert.accessoryView = row
    alert.addButton(withTitle: "Rename")
    alert.addButton(withTitle: "Cancel")
    alert.window.initialFirstResponder = field
    let apply = { [weak self] (response: NSApplication.ModalResponse) in
      let name = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
      guard response == .alertFirstButtonReturn, !name.isEmpty, name != session.title else {
        return
      }
      self?.onRename?(session, name)
    }
    if let window = view.window {
      alert.beginSheetModal(for: window, completionHandler: apply)
    } else {
      apply(alert.runModal())
    }
  }

  @objc private func copyClickedTranscriptPaths(_ sender: NSMenuItem) {
    guard let sessions = sender.representedObject as? [AgentSession] else { return }
    put(transcriptPaths(of: sessions))
  }

  @objc private func copyClickedSessionIDs(_ sender: NSMenuItem) {
    guard let sessions = sender.representedObject as? [AgentSession] else { return }
    put(sessionIDs(of: sessions))
  }

  @objc private func copyClickedAgentNames(_ sender: NSMenuItem) {
    guard let sessions = sender.representedObject as? [AgentSession] else { return }
    // Read again rather than taken from the menu: the name is the process's, and a new title or a
    // restart while the menu was open can change it. An engine that exited in that time leaves nothing to
    // copy, and the beep is what keeps the pasteboard's older contents from passing for its name.
    let names = agentNames(of: sessions)
    guard !names.isEmpty else { return NSSound.beep() }
    put(names)
  }

  /// The names other Claude sessions address these by — what `ListAgents` lists and `SendMessage`
  /// takes — read off Claude Code's registry at the moment they are asked for, since the name is
  /// the running process's and follows its title. Usually that is the title the row shows; only
  /// an untitled session has one made from its directory. A session with no engine up has none
  /// and drops out; one held by another process is named like the rest, naming being a read.
  ///
  /// Not the session id: `SendMessage` reads a bare id as a name and matches nothing, so the id
  /// cannot stand in for this, nor this for the id, which outlives every process.
  func agentNames(
    of sessions: [AgentSession], registry: URL = ClaudeSessionStore.registryDirectory
  ) -> [String] {
    let owners = ClaudeSessionStore.liveProcessOwners(in: registry)
    return sessions.compactMap { $0.engine == .claude ? owners[$0.id]?.name : nil }
  }

  /// Where each session's conversation is written, absolute and in that order.
  ///
  /// Absolute is the only form there is: the file lives in Claude Code's store, not in the
  /// worktree, so there is nothing for it to be relative to — which is why this is one item where
  /// the files panel's Copy Path is two. A session that has never run is named too, its file not
  /// existing yet being a fact about the conversation rather than about the path: the id and the
  /// worktree are what decide the name, and both are already settled. A session whose worktree
  /// this window no longer holds is the one thing that cannot be named, and it drops out.
  ///
  /// Split from the click so it can be asserted: the menu is built from `clickedRow`, which is
  /// only meaningful while the click that raised it is being handled.
  func transcriptPaths(of sessions: [AgentSession]) -> [String] {
    guard let workspace else { return [] }
    // Another window's scratch session is filed under a directory that window holds; copying is
    // only reading, so it is read off the row's entry rather than by taking the session over.
    let elsewhere = sessions.contains(where: isElsewhere) ? (scratchElsewhere?() ?? []) : []
    return sessions.compactMap { session in
      if session.engine == .codex { return session.codexThread?.path }
      guard
        let home = workspace.transcriptHome(of: session)
          ?? elsewhere.first(where: { $0.entry.session === session })?.entry.worktree.url
      else { return nil }
      return ClaudeSessionStore.transcriptURL(id: session.id, worktree: home).path
    }
  }

  /// The ids, spelt the way Claude Code spells them — so what is pasted matches the store rather
  /// than only resolving against it (see `ClaudeSessionStore.name`).
  func sessionIDs(of sessions: [AgentSession]) -> [String] {
    sessions.compactMap(\.nativeID)
  }

  /// One a line, which is the shape a batch of anything goes onto the pasteboard as.
  private func put(_ lines: [String]) {
    guard !lines.isEmpty else { return }
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(lines.joined(separator: "\n"), forType: .string)
  }

  @objc private func closeClickedRepository(_ sender: NSMenuItem) {
    guard let repositoryID = sender.representedObject as? String else { return }
    onCloseRepository?(repositoryID)
  }

  @objc private func stopClickedSessions(_ sender: NSMenuItem) {
    guard let sessions = sender.representedObject as? [AgentSession] else { return }
    guard
      confirmBusyTeardown(
        sessions, title: "Stop",
        detail: "Stopping interrupts the current turn; the next message resumes the session.")
    else { return }
    for session in sessions { session.stop() }
    // The session's own `onStateChange` reloads on exit, but that lands asynchronously; reflect
    // the intent now so the row does not sit on a stale "thinking" until the engine is gone.
    reload()
  }

  @objc private func restartClickedSessions(_ sender: NSMenuItem) {
    guard let sessions = sender.representedObject as? [AgentSession] else { return }
    guard
      confirmBusyTeardown(
        sessions, title: "Restart",
        detail: "Restarting interrupts the current turn, then brings the session back up.")
    else { return }
    let restarting = sessions.filter { $0.isRunning && $0.canRestart }
    // An engine of an archived row is one still exiting from the archiving — a restart brings it
    // back, so it is a start by hand and takes the flag off as one.
    setArchived(false, restarting)
    for session in restarting { session.restart() }
    reload()
  }

  @objc private func resumeClickedPreviousConversation(_ sender: NSMenuItem) {
    guard let session = (sender.representedObject as? [AgentSession])?.first else { return }
    onResumePreviousConversation?(session)
    reload()
  }

  @objc private func moveClickedSession(_ sender: NSMenuItem) {
    guard let pair = sender.representedObject as? [Any], pair.count == 2,
      let session = pair[0] as? AgentSession, let url = pair[1] as? URL
    else { return }
    onMoveSession?(session, url)
  }

  @objc private func moveClickedSessionToScratch(_ sender: NSMenuItem) {
    guard let session = sender.representedObject as? AgentSession else { return }
    onMoveToScratch?(session)
  }

  @objc private func detachClickedSession(_ sender: NSMenuItem) {
    guard let session = (sender.representedObject as? [AgentSession])?.first else { return }
    onDetachSession?(session)
  }

  @objc private func startClickedSessions(_ sender: NSMenuItem) {
    guard let sessions = sender.representedObject as? [AgentSession] else { return }
    for session in sessions where !session.isRunning { onStartSession?(session) }
  }

  /// Archive: stop these sessions and put their rows below the fold. Confirmed only while an
  /// agent is mid-turn — the same rule as Stop, since that is the same act — and never otherwise:
  /// nothing is destroyed and Unarchive is right there, which is the whole difference between
  /// this and Delete below.
  @objc private func archiveClickedSessions(_ sender: NSMenuItem) {
    guard let sessions = sender.representedObject as? [AgentSession] else { return }
    guard
      confirmBusyTeardown(
        sessions, title: "Archive",
        detail: "Archiving stops it; the next message resumes the session.")
    else { return }
    setArchived(true, sessions)
  }

  @objc private func unarchiveClickedSessions(_ sender: NSMenuItem) {
    guard let sessions = sender.representedObject as? [AgentSession] else { return }
    setArchived(false, sessions)
  }

  /// The person put these away, from the menu or a next-step card. Only this moves the selection:
  /// an agent's archiving must not turn the page on someone reading.
  func archive(_ sessions: [AgentSession]) { setArchived(true, sessions) }

  private func setArchived(_ archived: Bool, _ sessions: [AgentSession]) {
    guard let workspace else { return }
    let open = workspace.selectedSession
    let wasArchived = open.map { workspace.archivedSessionIDs.contains($0.id) } ?? true
    // Taken first: stopping an engine tells the window, whose reload has the row gone already.
    // A results list keeps the row.
    let neighbors =
      archived && !wasArchived && !isSearching ? open.map(neighbors(of:)) ?? [] : []
    guard workspace.setArchived(archived, for: sessions) else { return }
    // Asked of the flag, not of where the row stands: one stopped mid-turn keeps its place until
    // its engine is gone, and would leave with the selection then.
    var next: RailNode?
    if let open, workspace.archivedSessionIDs.contains(open.id) {
      next = neighbors.first { node in
        node.session.map { !workspace.archivedSessionIDs.contains($0.id) } ?? true
      }
    }
    reload()
    if let key = next?.identityKey,
      let row = (0..<outlineView.numberOfRows).first(where: {
        selectionKey(of: outlineView.item(atRow: $0)) == key
      })
    {
      // As a click on it would, so the window follows through the same callbacks.
      programmaticRow = nil
      outlineView.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
      outlineView.scrollRowToVisible(row)
    }
    view.window?.invalidateRestorableState()
  }

  /// Where the selection may go when `session` is put away, nearest first: the rows after it under
  /// its heading, then the ones before, then the heading — which Scratch's is not, standing for no
  /// checkout.
  private func neighbors(of session: AgentSession) -> [RailNode] {
    guard let workspace else { return [] }
    let rows = (0..<outlineView.numberOfRows).compactMap {
      outlineView.item(atRow: $0) as? RailNode
    }
    // One inside a folded family is looked for from the row it is folded into.
    var place: Int?
    var id: UUID? = session.id
    var seen = Set<UUID>()
    while place == nil, let current = id, seen.insert(current).inserted {
      place = rows.firstIndex { $0.session?.id == current }
      id = workspace.session(id: current)?.origin?.parentID
    }
    guard let place, let heading = heading(above: rows[place]) else { return [] }
    let open = rows.indices.filter { index in
      guard let candidate = rows[index].session else { return false }
      return workspace.session(id: candidate.id) === candidate
        && self.heading(above: rows[index]) === heading
    }
    let nearest = open.filter { $0 >= place } + open.filter { $0 < place }.reversed()
    return nearest.map { rows[$0] } + (heading.worktree == nil ? [] : [heading])
  }

  private func heading(above node: RailNode) -> RailNode? {
    var item: RailNode? = node
    while let current = item, !current.isRepositoryHeading {
      item = outlineView.parent(forItem: current) as? RailNode
    }
    return item
  }

  /// Delete: confirm first, always. Unlike Stop — which loses nothing, the transcript stays on
  /// disk — this unlinks that transcript, so the conversation is gone for good, and it is Claude
  /// Code's record, not hukan's. Hence a confirm even when the session is idle, and the
  /// destructive button style. One sheet for the whole batch: four confirms in a row is not four
  /// decisions, it is one decision and three reflexes.
  @objc private func deleteClickedSessions(_ sender: NSMenuItem) {
    guard let sessions = sender.representedObject as? [AgentSession], !sessions.isEmpty else {
      return
    }
    let alert = NSAlert()
    let working = sessions.filter(\.isWorking).count
    if sessions.count == 1 {
      alert.messageText = "Delete “\(sessions[0].title ?? "New session")”?"
    } else {
      alert.messageText = "Delete \(sessions.count) sessions?"
    }
    // How many are mid-turn, because that is the half of the warning a batch can no longer say by
    // looking at the row you right-clicked.
    let stopped =
      working == 0
      ? ""
      : (sessions.count == 1
        ? "The agent is still working, and will be stopped. "
        : "\(working) of them are still working, and will be stopped. ")
    // A machine is deleted with its session, and it is the one thing on the desk that cost
    // something to make, so the alert says so rather than letting it go unmentioned.
    let machines = sessions.reduce(0) { $0 + MachineStore.sessions(of: $1.id).count }
    let deleted =
      switch (sessions.count == 1, machines) {
      case (true, 0): "Its conversation"
      case (true, 1): "Its conversation and its virtual machine"
      case (true, _): "Its conversation and its \(machines) virtual machines"
      case (false, 0): "Their conversations"
      case (false, 1): "Their conversations and 1 virtual machine"
      case (false, _): "Their conversations and \(machines) virtual machines"
      }
    // A scratch session's folder was made for it, so it goes with it — files and all, which is
    // the part a person might not expect from deleting a conversation.
    let scratch = sessions.filter {
      workspace?.worktree(id: $0.worktreeID)?.repository.isScratch == true
    }.count
    let folders =
      switch (sessions.count == 1, scratch) {
      case (_, 0): ""
      case (true, _): " Its scratch folder goes too, with every file in it."
      case (false, 1): " One is a scratch session, and its folder goes too, with every file in it."
      case (false, _):
        " \(scratch) are scratch sessions, and their folders go too, with every file in them."
      }
    alert.informativeText =
      stopped + "\(deleted) will be deleted for good — this cannot be undone." + folders
    if sessions.contains(where: { $0.codexThread != nil }) {
      alert.informativeText +=
        " Codex also deletes the thread's spawned subagents and their conversations."
    }
    if sessions.contains(where: { !$0.previousCodexThreads.isEmpty }) {
      alert.informativeText += " Earlier Codex conversations are kept."
    }
    alert.addButton(withTitle: "Delete").hasDestructiveAction = true
    alert.addButton(withTitle: "Cancel").keyEquivalent = "\u{1b}"
    guard alert.runModal() == .alertFirstButtonReturn else { return }
    for session in sessions { onDeleteSession?(session) }
  }

  /// Confirm a Stop/Restart only while an agent is mid-turn — that is the case that loses work.
  /// An idle-but-live session loses nothing (its transcript is on disk), so it goes through
  /// silently. App-modal like the close-repository confirm; returns whether to proceed. One sheet
  /// for the batch, and it names how many are actually working: with five rows selected, "the
  /// agent is still working" is not something you can check by looking.
  private func confirmBusyTeardown(_ sessions: [AgentSession], title: String, detail: String)
    -> Bool
  {
    let working = sessions.filter(\.isWorking).count
    guard working > 0 else { return true }
    let alert = NSAlert()
    alert.messageText =
      sessions.count == 1 ? "\(title) this session?" : "\(title) \(sessions.count) sessions?"
    alert.informativeText =
      (working == 1 && sessions.count == 1
        ? "The agent is still working. " : "\(working) of them are still working. ") + detail
    alert.addButton(withTitle: title)
    alert.addButton(withTitle: "Cancel")
    return alert.runModal() == .alertFirstButtonReturn
  }

  @objc private func newSessionInClickedRepository(_ sender: NSMenuItem) {
    guard let repositoryID = sender.representedObject as? String else { return }
    newSession(inRepository: repositoryID)
  }

  /// Making a session in a collapsed repository expands it first — otherwise the row you just
  /// created lands out of sight. The reload that follows creation redraws the chevron open.
  private func newSession(inRepository repositoryID: String, engine: SessionEngine = .claude) {
    guard engine.unavailableReason == nil else { return }
    collapsedRepositories.remove(repositoryID)
    onNewSession?(repositoryID, engine)
  }

  func codexSessionItem(_ title: String, target: Any) -> NSMenuItem {
    let item = NSMenuItem(title: title, action: #selector(newCodexSession(_:)), keyEquivalent: "")
    item.target = self
    item.representedObject = target
    if let reason = SessionEngine.codex.unavailableReason {
      item.action = nil
      item.isEnabled = false
      item.toolTip = reason
    }
    return item
  }

  @objc private func newCodexSession(_ sender: NSMenuItem) {
    guard SessionEngine.codex.unavailableReason == nil else { return }
    if let id = sender.representedObject as? String {
      newSession(inRepository: id, engine: .codex)
    } else if let id = sender.representedObject as? UUID {
      onNewSessionInWorktree?(id, .codex)
    }
  }

  /// A fold from the keyboard (see `RailOutlineView.onFold`): written into whichever exception
  /// set speaks for the row, then applied in place — the same path the chevrons take.
  private func setFold(_ item: Any, collapsed: Bool) {
    guard let node = item as? RailNode else { return }
    func write(_ set: inout Set<String>, _ key: String, _ present: Bool) {
      if present { set.insert(key) } else { set.remove(key) }
    }
    if isSearching {
      guard let session = node.session else { return }
      if collapsed {
        collapsedResultSessions.insert(session.id)
      } else {
        collapsedResultSessions.remove(session.id)
      }
    } else if let id = node.groupID, let workspace {
      write(&workspace.collapsedGroups, id, collapsed)
    } else if let session = node.session, !node.children.isEmpty, let workspace {
      write(&workspace.collapsedFamilies, session.id.uuidString, collapsed)
    } else if node.isRepositoryHeading, let repositoryID = node.repositoryID {
      write(&collapsedRepositories, repositoryID, collapsed)
    } else if node.section == .archived, let key = node.sectionKey {
      // The one set written the other way round: absence means folded.
      write(&expandedArchives, key, !collapsed)
    } else {
      return
    }
    reloadAfterFold()
  }

  /// Whether a heading stands folded: one default per kind of row, one exception set each (see
  /// `collapsedRepositories`).
  private func isFolded(_ node: RailNode) -> Bool {
    // A results list keeps one fold, a matched session's hit rows, folded by the reader. Nothing
    // else is folded there — hiding a match behind a fold reads as no match — and asking the
    // tree's sets first is what kept this one from ever applying.
    if isSearching {
      return node.session.map { collapsedResultSessions.contains($0.id) } ?? false
    }
    if let id = node.groupID { return workspace?.collapsedGroups.contains(id) ?? false }
    if let session = node.session, !node.children.isEmpty {
      return workspace?.collapsedFamilies.contains(session.id.uuidString) ?? false
    }
    if node.isRepositoryHeading, let repositoryID = node.repositoryID {
      return collapsedRepositories.contains(repositoryID)
    }
    if node.section == .archived, let key = node.sectionKey {
      return !expandedArchives.contains(key)
    }
    return false
  }

  /// A fold moved: open or shut the rows it names where they stand, with AppKit's own slide —
  /// the files panel's tree folds the same way — then reload, which finds the arrangement already
  /// applied and only redraws (the chevrons turn), and record it.
  private func reloadAfterFold() {
    applyFoldsInPlace()
    reload()
    view.window?.invalidateRestorableState()
  }

  /// Move the outline to the fold the sets now describe, row by row rather than by rebuilding.
  /// Only while the rows on screen are the rows `nodes` holds — a reload still owed (the tree
  /// changed shape underneath) is left to rebuild, which applies every fold anyway. The selection
  /// is the rail's bookkeeping by *row*, and a fold moves every row below it, so the rows are
  /// re-read by identity afterwards; a selected row the fold hid simply drops out of the
  /// selection, and the transcript goes on showing what it was showing, as a sidebar does.
  private func applyFoldsInPlace() {
    guard lastArrangement != nil, lastArrangement != arrangement, !nodes.isEmpty,
      outlineView.numberOfRows > 0, outlineView.item(atRow: 0) as AnyObject? === nodes.first
    else { return }
    let anchorKey = anchorRow.flatMap { selectionKey(of: outlineView.item(atRow: $0)) }
    isUpdatingSelection = true
    NSAnimationContext.runLayoutChange {
      func apply(_ node: RailNode) {
        guard node.isGroupHeading || !node.children.isEmpty else { return }
        let folded = isFolded(node)
        if folded, outlineView.isItemExpanded(node) {
          outlineView.animator().collapseItem(node)
        } else if !folded, !outlineView.isItemExpanded(node) {
          outlineView.animator().expandItem(node)
        }
        for child in node.children { apply(child) }
      }
      for node in nodes { apply(node) }
    }
    isUpdatingSelection = false
    selectedRows = outlineView.selectedRowIndexes
    anchorRow = anchorKey.flatMap { key in
      selectedRows.first { selectionKey(of: outlineView.item(atRow: $0)) == key }
    }
    lastArrangement = arrangement
  }

  private var editingGroupID: String?

  /// Redraw every row in place — except a group heading whose name is being typed, since a
  /// redraw rebuilds the cell and would take the field, and what was typed, with it.
  private func refreshRows() {
    var rows = IndexSet(0..<outlineView.numberOfRows)
    if let id = editingGroupID,
      let row = rows.first(where: { (outlineView.item(atRow: $0) as? RailNode)?.groupID == id })
    {
      rows.remove(row)
    }
    outlineView.reloadData(forRowIndexes: rows, columnIndexes: IndexSet(integer: 0))
    // A row's tags may have come or gone, and its height with them.
    NSAnimationContext.runAnimationGroup { context in
      context.duration = 0
      outlineView.noteHeightOfRows(withIndexesChanged: rows)
    }
  }

  private func editGroup(_ id: String) {
    if isSearching { applyScriptedSearch("") }
    editingGroupID = id
    lastArrangement = nil
    reload()
    guard let node = nodes.first(where: { $0.groupID == id }) else { return }
    let row = outlineView.row(forItem: node)
    guard row >= 0 else { return }
    outlineView.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
    outlineView.scrollRowToVisible(row)
    _ = outlineView.view(atColumn: 0, row: row, makeIfNecessary: true)
  }

  @objc private func createClickedGroup(_ sender: NSMenuItem) {
    guard let workspace else { return }
    let id = workspace.createGroup()
    if let repositoryID = sender.representedObject as? String {
      workspace.moveRailRepository(repositoryID, to: id, at: 0)
    }
    editGroup(id)
    view.window?.invalidateRestorableState()
  }

  @objc private func renameClickedGroup(_ sender: NSMenuItem) {
    guard let id = sender.representedObject as? String else { return }
    editGroup(id)
  }

  @objc private func ungroupClickedGroup(_ sender: NSMenuItem) {
    guard let id = sender.representedObject as? String else { return }
    workspace?.ungroup(id)
    reloadAfterFold()
  }

  @objc private func moveClickedRepository(_ sender: NSMenuItem) {
    guard let values = sender.representedObject as? [String], let workspace else { return }
    let groupID = values[1].isEmpty ? nil : values[1]
    let index =
      groupID.flatMap { id in workspace.groups.first { $0.id == id }?.repositoryIDs.count }
      ?? workspace.topLevelOrder.count
    workspace.moveRailRepository(values[0], to: groupID, at: index)
    reloadAfterFold()
  }

  private func groupNameField(_ control: NSControl, doCommandBy commandSelector: Selector) -> Bool {
    guard
      commandSelector == #selector(NSResponder.insertNewline(_:))
        || commandSelector == #selector(NSResponder.cancelOperation(_:))
    else { return false }
    if commandSelector == #selector(NSResponder.insertNewline(_:)),
      let field = control as? NSTextField,
      let id = editingGroupID
    {
      workspace?.renameGroup(id, name: field.stringValue)
    }
    editingGroupID = nil
    view.window?.makeFirstResponder(outlineView)
    reloadAfterFold()
    return true
  }

  func controlTextDidEndEditing(_ notification: Notification) {
    guard !isUpdatingSelection, let id = editingGroupID,
      let field = notification.object as? NSTextField, field.identifier?.rawValue == id
    else { return }
    workspace?.renameGroup(id, name: field.stringValue)
    editingGroupID = nil
    reloadAfterFold()
  }

  @objc private func toggleGroup(_ sender: NSButton) {
    guard let id = sender.identifier?.rawValue, let workspace else { return }
    if workspace.collapsedGroups.contains(id) {
      workspace.collapsedGroups.remove(id)
    } else {
      workspace.collapsedGroups.insert(id)
    }
    reloadAfterFold()
  }

  /// The heading's disclosure. Toggles this repository's collapsed state and reloads so the
  /// rows and the chevron's direction both follow.
  @objc private func toggleRepository(_ sender: NSButton) {
    guard let repositoryID = sender.identifier?.rawValue else { return }
    if collapsedRepositories.contains(repositoryID) {
      collapsedRepositories.remove(repositoryID)
    } else {
      collapsedRepositories.insert(repositoryID)
    }
    reloadAfterFold()
  }

  /// A matched session's disclosure in the result list. Folds its hit rows away, leaving the
  /// session row and its count.
  /// A family's chevron: fold a session's side sessions under it, or open them.
  @objc private func toggleFamily(_ sender: NSButton) {
    guard let id = sender.identifier?.rawValue, let workspace else { return }
    if workspace.collapsedFamilies.contains(id) {
      workspace.collapsedFamilies.remove(id)
    } else {
      workspace.collapsedFamilies.insert(id)
    }
    reloadAfterFold()
  }

  @objc private func toggleResultSession(_ sender: NSButton) {
    guard let raw = sender.identifier?.rawValue, let id = UUID(uuidString: raw) else { return }
    if collapsedResultSessions.contains(id) {
      collapsedResultSessions.remove(id)
    } else {
      collapsedResultSessions.insert(id)
    }
    reloadAfterFold()
  }

  /// The Archived heading's disclosure — the one set written the other way round: a section
  /// nobody has opened stays folded, which is the whole point of putting anything in it.
  @objc private func toggleSection(_ sender: NSButton) {
    guard let key = sender.identifier?.rawValue else { return }
    if expandedArchives.contains(key) {
      expandedArchives.remove(key)
    } else {
      expandedArchives.insert(key)
    }
    reloadAfterFold()
  }

  /// The repository heading's `+` — the heading is main, so this starts a session there. The
  /// repositoryID rides on the button's `identifier`, set when the row was built, so one action
  /// handles whichever heading was clicked.
  @objc private func newSessionInRepository(_ sender: NSButton) {
    guard let repositoryID = sender.identifier?.rawValue else { return }
    guard SessionEngine.codex.unavailableReason == nil else {
      return newSession(inRepository: repositoryID)
    }
    let menu = NSMenu(title: "New Session")
    let claude = menu.addItem(
      withTitle: "Claude Code", action: #selector(newSessionInClickedRepository(_:)),
      keyEquivalent: "")
    claude.target = self
    claude.representedObject = repositoryID
    menu.addItem(codexSessionItem("Codex", target: repositoryID))
    menu.popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.maxY), in: sender)
  }

  /// The heading's New Session In: a session in that one worktree.
  @objc private func newSessionInClickedWorktree(_ sender: NSMenuItem) {
    guard let worktreeID = sender.representedObject as? UUID else { return }
    onNewSessionInWorktree?(worktreeID, .claude)
  }

  /// Return/Enter in the rail: dive into the session navigation is on — the anchor, not the top of
  /// a range, which is what makes Return mean the same thing whether one row is selected or five.
  /// A heading has no composer to focus, so it is a no-op.
  private func activateSelectedSession() {
    guard let row = anchorRow, let node = outlineView.item(atRow: row) as? RailNode,
      node.session != nil
    else { return }
    onActivateSession?()
  }

  /// Double-click a row: a session dives in like Return. A heading does nothing — double-clicking
  /// it must not steal focus.
  @objc private func sessionRowDoubleClicked() {
    let row = outlineView.clickedRow
    guard row >= 0 else { return }
    guard let node = outlineView.item(atRow: row) as? RailNode, node.session != nil else { return }
    onActivateSession?()
  }

  /// Only sessions may be selected together. A rail row is one of four kinds, and a selection
  /// mixing a repository heading with two sessions is not something any act could be given — so
  /// the moment the proposal is wider than one row, everything that is not a session is dropped
  /// out of it. One row of any kind is still selectable, which is what keeps a heading a
  /// destination.
  ///
  /// Never in results mode: a hit row means "jump to this occurrence", which is a place and not a
  /// thing, so a set of them says nothing.
  func outlineView(
    _ outlineView: NSOutlineView, selectionIndexesForProposedSelection proposed: IndexSet
  ) -> IndexSet {
    guard proposed.count > 1 else { return proposed }
    if isSearching { return anchorRow.map(IndexSet.init(integer:)) ?? IndexSet() }
    let sessions = proposed.filter {
      let node = outlineView.item(atRow: $0) as? RailNode
      return node?.session != nil
    }
    return sessions.isEmpty ? IndexSet() : IndexSet(sessions)
  }

  /// The session name leads; the worktree it sits in follows, dimmed. Leading with the
  /// worktree would bury the thing actually being supervised.
  func outlineViewSelectionDidChange(_ notification: Notification) {
    // Nothing is recorded while we are the ones driving. `reloadData()` clears the selection and
    // posts this notification, and the bookkeeping below used to run before the check — so a
    // reload wiped the anchor and the set it was itself about to put back, from a notification
    // that describes an empty outline rather than anything a person did. The reload writes both
    // itself once the rows have settled.
    guard !isUpdatingSelection else { return }
    if let expected = programmaticRow, outlineView.selectedRow == expected {
      programmaticRow = nil
      selectedRows = outlineView.selectedRowIndexes
      anchorRow = expected
      return
    }
    programmaticRow = nil
    let current = outlineView.selectedRowIndexes
    // The row that just joined is where navigation goes. Nothing joined (a row was dropped from
    // the selection instead) leaves the anchor where it was, if it is still selected — deselecting
    // one of five must not swap the transcript column out.
    let added = current.subtracting(selectedRows)
    let anchor =
      added.last ?? (anchorRow.map(current.contains) == true ? anchorRow : current.last)
    selectedRows = current
    anchorRow = anchor
    guard let anchor, let item = outlineView.item(atRow: anchor) else { return }
    guard let node = item as? RailNode else { return }
    isNotifyingSelection = true
    defer { isNotifyingSelection = false }
    if let session = node.session, let offset = node.matchOffset {
      // A search hit: open its session and jump the transcript to this occurrence.
      onSelectMatch?(session, offset, node.matchLength)
    } else if let session = node.session {
      onSelectSession?(session)
    } else if let worktree = node.worktree {
      onSelectWorktree?(worktree.id)
    }
  }

  /// A stable identity for a selectable rail row across reloads, so the reload can put the
  /// highlight back on the same row after `reloadData()` clears it, rather than re-deriving it
  /// from the session.
  private func selectionKey(of item: Any?) -> String? {
    (item as? RailNode)?.identityKey
  }
}

/// A button that runs a closure — for the one inside the rename sheet, whose target would
/// otherwise have to outlive a sheet that keeps nothing alive itself.
private final class SuggestButton: NSButton {
  var onPress: (() -> Void)?

  override init(frame frameRect: NSRect) {
    super.init(frame: frameRect)
    target = self
    action = #selector(pressed)
  }

  required init?(coder: NSCoder) { fatalError() }

  convenience init(title: String, target: AnyObject?, action: Selector?) {
    self.init(frame: .zero)
    self.title = title
  }

  @objc private func pressed() { onPress?() }
}
