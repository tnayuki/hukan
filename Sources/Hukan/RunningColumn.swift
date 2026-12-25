import AppKit

final class RunningColumnViewController: NSViewController {
  var workspace: Workspace?

  /// Names the conversation on screen, so the pane says what it is rather than leaving you to
  /// read it off the rail selection. The toolbar carries the worktree (repo/branch); this
  /// carries the session, which is the other half — what the agent is actually working on.
  private let titleLabel = NSTextField(labelWithString: "")
  /// The session's usage in dollars or credits. The tooltip identifies the source.
  private let costLabel = NSTextField(labelWithString: "")
  /// How much of this session's context window is gone. Hidden until the engine has answered
  /// once — a session that has never connected has no window to be a fraction of.
  private let contextLabel = NSTextField(labelWithString: "")
  /// What the next message costs before a word of it is read, and how long that holds.
  private let nextLabel = NSTextField(labelWithString: "")
  /// Counts `nextLabel` down while a session with a live cache is on screen.
  private var nextTimer: Timer?
  private let scrollView: NSScrollView
  private let textView: ReadingView
  private let input = ComposerInput()
  /// The conversation's find bar, between the header and the transcript while a find is on.
  let findBar = TranscriptFindBar()
  /// Its height at nothing while it is away, so the transcript meets the header.
  private var findBarFolded = NSLayoutConstraint()
  var inputField: NSView { input.focusTarget }

  /// A column beside this one is sliding: keep the transcript wrapped where it is until the
  /// slide lands (see `ReadingView.holdWrap`).
  func holdTranscriptWrap() { textView.holdWrap() }
  func releaseTranscriptWrap() { textView.releaseWrap() }

  /// Where the keyboard goes when a session is dived into: whatever is asking. A question's own
  /// Other row while its card is up, the composer otherwise — the two mean different things now,
  /// the card answering the question and the composer cutting the turn short.
  func focusInput() {
    if focusPendingQuestion() { return }
    view.window?.makeFirstResponder(input.focusTarget)
  }

  /// Land the keyboard on a question that is already waiting, and only that. The key that walks
  /// the blocked sessions and a tapped banner both mean "go and clear this", so what is asking
  /// should be what answers a keystroke — but with nothing asking they leave the focus where it
  /// was, being navigation rather than a dive into the conversation. Says whether it took.
  @discardableResult
  func focusPendingQuestion() -> Bool {
    guard let card = cards.compactMap({ $0 as? QuestionCard }).first else { return false }
    focusedQuestionID = attached?.pendingQuestion?.requestID
    card.focusOther()
    return true
  }
  /// The composer itself, for the `completions` scripting verb.
  var composerForScripting: ComposerInput { input }
  var hasAttachments: Bool { !input.attachments.isEmpty }
  private let bottomArea = NSView()
  private let body = NSView()
  /// Pins the top of the composer stack; swapped to sit below the approval card when one shows.
  private var inputTopConstraint: NSLayoutConstraint!
  /// The cards above the composer, top-down: the agent's task list, then whichever decision is
  /// up (an approval or an AskUserQuestion). The decision sits nearest the field because it is
  /// the one stopped on you; the task list is state, and stays out of the way above it.
  private var cards: [NSView] = []
  /// The mods' card over the composer — the band's site and the status lines under it — kept
  /// across reloads, as long as it is the same session's: the band's site holds a scroll position
  /// and may hold the keyboard, and rebuilding it on every status line or turn would drop both.
  private var modBandCardView: LayerSurface?
  private var modBandStack: NSStackView?
  private var modBandSite: ModSiteView?
  private weak var modBandSession: AgentSession?
  /// The band tree the site last drew (`AgentSession.modBandRevision`).
  private var modBandDrawn: Int?
  /// The constraints that seat the cards, renewed on every reload: the band's card stays put
  /// across one, and so must lose its old seat itself.
  private var cardPlacement: [NSLayoutConstraint] = []

  private func dropModBandCard() {
    modBandCardView?.removeFromSuperview()
    modBandCardView = nil
    modBandStack = nil
    modBandSite = nil
    modBandDrawn = nil
  }

  /// The mods' band and status lines as one quiet card, or nil when no mod draws either.
  private func modBandCard(for session: AgentSession) -> NSView? {
    if modBandSession !== session {
      dropModBandCard()
      modBandSession = session
    }
    // While the engine is not running, what the mods last drew here, under a notice saying so.
    let band = session.shownModBand
    let statuses = session.shownModStatuses
    guard band != nil || !statuses.isEmpty else {
      dropModBandCard()
      return nil
    }
    let card: LayerSurface
    let stack: NSStackView
    if let existing = modBandCardView, let existingStack = modBandStack {
      card = existing
      stack = existingStack
    } else {
      card = LayerSurface()
      card.wantsLayer = true
      card.layer?.cornerRadius = 8
      card.paintLayer = { $0.backgroundColor = NSColor.quaternarySystemFill.cgColor }
      stack = NSStackView()
      stack.orientation = .vertical
      stack.alignment = .leading
      stack.spacing = 4
      stack.translatesAutoresizingMaskIntoConstraints = false
      card.addSubview(stack)
      stack.pin(to: card, insets: NSEdgeInsets(top: 6, left: 10, bottom: 6, right: 10))
      modBandCardView = card
      modBandStack = stack
    }
    if let tree = band {
      let site: ModSiteView
      if let existing = modBandSite {
        site = existing
      } else {
        site = ModSiteView(
          session: session, site: .band, inset: 0, maxRows: ModSurface.bandRows)
        // An action in the band brings the band back with its answer, drawn as the handler left
        // it.
        site.renderRequest = { [weak session] in session?.modBandRender ?? [:] }
        site.onTook = { [weak session] tree in
          if let tree { session?.takeModBand(tree) } else { session?.refreshModBand() }
        }
        site.onEscape = { [weak self] in self?.focusInput() }
        site.onOpenURL = { [weak self] url in _ = self?.onOpenURL?(url) }
        session.modBandLayout = { [weak site] in site?.siteLayout() }
        stack.insertArrangedSubview(site, at: 0)
        site.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        modBandSite = site
      }
      if modBandDrawn != session.modBandRevision {
        modBandDrawn = session.modBandRevision
        site.draw(tree)
      }
    } else if let site = modBandSite {
      site.removeFromSuperview()
      modBandSite = nil
      modBandDrawn = nil
      session.modBandLayout = { nil }
    }
    // The status lines and the notice are only words: drawn afresh each time.
    for line in stack.arrangedSubviews where line !== modBandSite { line.removeFromSuperview() }
    if session.showsModMemory {
      let notice = ModMemoryNotice(drawnAt: session.modMemory.drawnAt) {
        [weak self, weak session] in
        if let session { self?.onStartSession?(session) }
      }
      stack.insertArrangedSubview(notice, at: 0)
      notice.widthAnchor.constraint(lessThanOrEqualTo: stack.widthAnchor).isActive = true
    }
    for status in statuses {
      let line = NSTextField(labelWithString: status.text)
      line.font = .systemFont(ofSize: 11)
      // A remembered line is a reading that has gone stale, so it is put back a step.
      line.textColor = session.showsModMemory ? .tertiaryLabelColor : .secondaryLabelColor
      line.lineBreakMode = .byTruncatingTail
      line.toolTip = "\(status.plugin): \(status.text)"
      line.setContentCompressionResistancePriority(.init(rawValue: 200), for: .horizontal)
      stack.addArrangedSubview(line)
      line.widthAnchor.constraint(lessThanOrEqualTo: stack.widthAnchor).isActive = true
    }
    return card
  }

  /// How wide the band is, in cells: the column less the card's margins and padding.
  private var bandColumns: Int {
    max(Int((view.bounds.width - 44) / ModRenderer.Metrics.standard.ch), 20)
  }

  /// A band is drawn to its width in cells, which a mod may branch on: a column resized by a
  /// column's worth asks for it again (coalesced by the session).
  override func viewDidLayout() {
    super.viewDidLayout()
    if let session = attached { syncBandColumns(session) }
  }

  /// Record the band's width, and when it moved by a column ask for the band again: the one place
  /// that does both, so a session brought on screen at another width is not left drawn for the
  /// old one with the new width already written down.
  private func syncBandColumns(_ session: AgentSession) {
    guard session.modBandColumns != bandColumns else { return }
    session.modBandColumns = bandColumns
    if session.modBand != nil { session.refreshModBand() }
  }

  /// A plugin moved the band's window or ring.
  func takeModBand(_ move: ModSurface.ScrollMove) { modBandSite?.take(move) }
  func takeModBand(_ move: ModSurface.FocusMove) { modBandSite?.take(move) }

  /// The question whose Other row has already been handed the focus. The card claims the
  /// keyboard once, when the question lands — never again, or a rebuild would take it back from
  /// the composer you deliberately moved to (which is how you interrupt a question now).
  private var focusedQuestionID: String?
  private var emptyState: EmptyStateView?

  /// A "Thinking" indicator floating at the foot of the transcript, centred — the conversation
  /// itself shows the agent is working, which the composer's corner never managed to say
  /// legibly. Shown while a turn is actually in flight; the pulsing dot inside it comes from
  /// `setThinkingPulse`.
  private let thinkingPill = ArrowCursorView()
  private let thinkingDot = NSImageView()

  /// Shown when new transcript content arrived while you were scrolled up reading — so the view
  /// never yanks you to the bottom mid-read, but you can still see something came in and jump
  /// down. Hidden whenever you are already at (or scroll back to) the bottom.
  private let jumpButton = LayerSurface()
  /// The jump pill's two homes: at the foot of the transcript normally, or riding just above
  /// the thinking pill when that is showing — both are bottom-centre, so they would collide.
  private var jumpAtBottom: NSLayoutConstraint!
  private var jumpAbovePill: NSLayoutConstraint!
  /// How near the bottom a reader who is pinned may drift and still count as pinned, in points.
  /// A turn's own layout jitter and the reserved thinking strip mean the clip rarely sits
  /// exactly at the end. It is for *staying* pinned, never for becoming so — that takes reaching
  /// the end (see `transcriptScrolled`).
  private static let pinTolerance: CGFloat = 24

  /// Per-session controls, sitting in the header next to the cost. Model, mode and effort are
  /// decisions made while looking at this one agent's conversation, so they live on its header
  /// rather than in an app menu — and above the field, not stacked over it. Each is an icon-led
  /// `HeaderPicker` that spells its value only when it leaves the default, so the header does not
  /// carry "Default Auto Default" at rest.
  private let modelPicker = HeaderPicker(symbol: "sparkles")
  private let modePicker = HeaderPicker(symbol: "shield.lefthalf.filled")
  private let effortPicker = HeaderPicker(symbol: "gauge.medium")
  /// Remote Control, the fourth of these and the only one that reaches outside the machine. It
  /// earns the same header because it is the same kind of fact — one conversation's, not the
  /// window's, so it would be a lie anywhere the selection can change under it (the rule the
  /// context dial beside it already follows). It is hidden outright, not disabled, when the
  /// engine says the bridge is unavailable: a control for something this deployment will never
  /// offer is furniture.
  private let remoteToggle = HeaderToggle(
    symbol: "antenna.radiowaves.left.and.right", label: "Remote")
  /// Reasoning effort choices. `default` passes no `--effort` (the model's own default).
  private let claudeEfforts: [(title: String, id: String)] = [
    ("Default", "default"), ("Low", "low"), ("Medium", "medium"),
    ("High", "high"), ("xHigh", "xhigh"), ("Max", "max"),
  ]
  private var efforts: [(title: String, id: String)] {
    guard let session = attached, session.engine == .codex else { return claudeEfforts }
    // Spelled from the Claude list where the two share an id, so `xhigh` reads xHigh on both.
    return [("Default", "default")]
      + session.codexEffortChoices.map { id in
        (claudeEfforts.first { $0.id == id }?.title ?? id.capitalized, id)
      }
  }
  /// Type-ahead lines waiting for the turn to end, shown so a queued message is never invisible.
  private let queuedStack = NSStackView()
  /// The bordered card the whole queue rides inside. Hidden, with the stack, when nothing waits.
  private let queuedCard = LayerSurface()
  /// The card's top and bottom padding around the stack. Collapsed to zero while the queue is
  /// empty so the hidden card reserves no height above the field (a plain view's `isHidden`
  /// stops it drawing but not laying out); restored to `queuedCardPadding` once a line waits.
  private var queuedCardTopInset: NSLayoutConstraint!
  private var queuedCardBottomInset: NSLayoutConstraint!
  private let queuedCardPadding: CGFloat = 6

  /// The QR panel the antenna opens on hover, and the address it is currently for. Nil whenever
  /// there is nothing to show, which is also what closes a panel standing over a bridge that has
  /// since gone down.
  private var remoteQRPopover: NSPopover?
  private var remoteQRURL: URL?
  /// Popup titles paired with the model id sent to the engine.
  /// Fallback model list, used only until the engine advertises its own roster. Kept to
  /// known-good aliases; the real list (Fable, 1M variants, the recommended default) arrives
  /// from the session's initialize reply.
  private let fallbackModels: [(title: String, id: String)] = [
    ("Default", "default"), ("Opus", "opus"), ("Sonnet", "sonnet"), ("Haiku", "haiku"),
  ]
  /// The model list currently in the popup — the engine roster if known, else the fallback.
  /// The change action reads the id from here, so it stays correct as the list is rebuilt.
  private var modelChoices: [(title: String, id: String)] = []

  /// What the `…` on a message offers. The column only knows which session is on screen and where
  /// the message begins; branching and going back are the window's, which owns session creation
  /// and the confirmations.
  var onForkSession: ((AgentSession, String, NSRange) -> Void)?
  var onNewCodexSession: (() -> Void)?
  var onRollBackSession: ((AgentSession, String, NSRange) -> Void)?
  /// A link clicked in the transcript. The column knows a URL was pressed and nothing else —
  /// which worktree's desk it belongs on, and whether it belongs in hukan at all, is the
  /// window's, the way forking and rolling back are.
  var onOpenURL: ((URL) -> Bool)?
  /// The notice over a remembered band asked for the session to be started.
  var onStartSession: ((AgentSession) -> Void)?
  var exchangeItem: ((AgentSession, String) -> NSMenuItem?)?
  /// A file named in the transcript, opened from the right-click menu. Where it opens is the
  /// window's, by the one resolution every outside path takes.
  var onOpenFile: ((URL) -> Void)?
  /// A selection in the conversation was asked about aside: the window opens a side chat of the
  /// session on screen with the text quoted in its composer.
  var onAskInSideChat: ((AgentSession, String) -> Void)? {
    didSet {
      textView.onAskAboutSelection =
        onAskInSideChat == nil
        ? nil
        : { [weak self] text in
          guard let self, let session = self.attached else { return }
          self.onAskInSideChat?(session, text)
        }
    }
  }
  /// Ask the window for the whole width, or to put the other columns back — the desk's
  /// `onSetMaximized` for the column beside it. The columns are the window's, so maximizing is
  /// asked for here, never done here.
  var onSetMaximized: ((Bool) -> Void)?
  /// The next-step box's archive button archived the session: the rail and the saved state are
  /// the window's to bring up to date.
  var onArchived: (() -> Void)?

  /// Whether the window is showing this column alone right now. Set by the window controller once
  /// the columns have moved, and read back by the header's double-click so it knows which way it
  /// is toggling.
  var isMaximized = false

  init() {
    (scrollView, textView) = makeReadingView()
    super.init(nibName: nil, bundle: nil)
    // Set once, not per attached session: where a link goes does not depend on which
    // conversation is on screen (the mirror, set in `attach`, is the thing that does).
    textView.onOpenURL = { [weak self] url in
      self?.onOpenURL?(url) ?? false
    }
    // A relative path means the checkout the conversation stands in now — after an
    // `EnterWorktree`, the agent's paths are that worktree's, not main's.
    textView.resolvePath = { [weak self] token in
      let root = self?.attached.flatMap { self?.workspace?.worktree(id: $0.worktreeID)?.url }
      return TranscriptPath.file(named: token, relativeTo: root)
    }
    textView.onOpenFile = { [weak self] url in self?.onOpenFile?(url) }
    textView.opensFile = { FileContentViewController.shows(fileAt: $0) }
    textView.exchangeItem = { [weak self] text in
      guard let self, let session = self.attached else { return nil }
      return self.exchangeItem?(session, text)
    }
    textView.messageActions = [
      ReadingView.MessageAction(
        title: "Fork Before This Message",
        isEnabled: { [weak self] in
          self?.attached?.engine.unavailableReason == nil
        },
        perform: { [weak self] anchor, range in
          guard let self, let session = self.attached else { return }
          self.onForkSession?(session, anchor, range)
        }),
      ReadingView.MessageAction(
        title: "Roll Back to Before This Message",
        isEnabled: { [weak self] in self?.attached?.canRollBack ?? false },
        perform: { [weak self] anchor, range in
          guard let self, let session = self.attached else { return }
          self.onRollBackSession?(session, anchor, range)
        }),
    ]
  }

  required init?(coder: NSCoder) { fatalError() }

  /// The side chat this column draws, when it draws one rather than the rail's selection — the
  /// column on a side chat's desk tab. The same transcript, composer and header, less what does
  /// not apply to a conversation nobody can resume: no fork or roll back (they cut a transcript),
  /// no permission mode (a side chat only reads), no effort (a launch setting, and relaunching
  /// would branch the parent afresh) and no Remote Control.
  private(set) var sideChat: AgentSession?

  convenience init(sideChat session: AgentSession) {
    self.init()
    sideChat = session
    textView.messageActions = []
  }

  /// Add `text` after what the composer already holds — a selection asked about in a side chat that
  /// is already open, under whatever was being typed there.
  func appendToDraft(_ text: String) {
    guard let session = sideChat ?? attached else { return }
    let held = isViewLoaded ? input.stringValue : session.draft
    let gap = held.isEmpty || held.hasSuffix("\n\n") ? "" : held.hasSuffix("\n") ? "\n" : "\n\n"
    session.draft = held + gap + text
    if isViewLoaded { input.stringValue = session.draft }
  }

  override func loadView() {
    input.translatesAutoresizingMaskIntoConstraints = false
    input.localCommand = { [weak self] in self?.codexCommand(in: $0) }
    input.onSend = { [weak self] text, attachments in
      guard let self else { return }
      // `/btw` is the composer's to read, never `send`'s (see `AgentSession.askAside`) — and an
      // aside is not a prompt to offer again in the worktree's list.
      if let question = AgentSession.sideChatQuestion(in: text) {
        self.attached?.askAside(question, attachments: attachments)
        return
      }
      // `!` runs a command, and only from here: the composer is the one input that is only ever
      // the person's typing (see `AgentSession.runShell`). With a file attached it is a message.
      if self.sideChat == nil, attachments.isEmpty, AgentSession.shellCommand(in: text) != nil {
        self.attached?.runShell(text)
      } else {
        self.attached?.send(text, attachments: attachments)
      }
      // Nor is a question typed in a side chat.
      if self.sideChat != nil { return }
      // What was just sent is a past prompt from here on. The history is read once when the
      // repository is first asked for it, so without this the one prompt the list could never
      // offer is the one typed a minute ago.
      if let worktreeID = self.workspace?.selectedWorktreeID {
        self.workspace?.notePrompt(text, forWorktree: worktreeID)
      }
    }
    // The past prompts the field completes against, asked as they are needed. The worktree is
    // read at the keystroke rather than captured, so the list follows the rail's selection the
    // way the rest of this column does.
    input.promptSource = { [weak self] in
      guard let self, let workspace = self.workspace, let id = workspace.selectedWorktreeID
      else { return [] }
      return workspace.promptHistory(forWorktree: id)
    }
    input.onSendEmpty = { [weak self] in self?.attached?.sendLastQueuedNow() }
    // Keep the attached session's unsent draft in step with the field, so switching sessions
    // swaps the text with the conversation and a restart puts it back (see `attach`).
    // Marking restorable state dirty on each edit is what makes a restart actually restore the
    // latest text: AppKit only re-encodes an invalidated window, so without this a draft typed
    // with no later invalidate before quit saves stale — "the input reverts a bit, sometimes".
    input.onChange = { [weak self] in
      guard let self else { return }
      self.attached?.draft = self.input.stringValue
      self.view.window?.invalidateRestorableState()
    }
    // Route the in-field stop through the same path as the old toolbar button, so an approval
    // on screen is escaped first and only then the turn is interrupted.
    input.onStop = { [weak self] in
      guard let self else { return }
      // The window's interrupt is aimed at the rail's selection, which a side chat is not.
      if let sideChat = self.sideChat { return sideChat.interrupt() }
      NSApp.sendAction(
        #selector(WorkspaceWindowController.interruptSession(_:)), to: nil, from: self)
    }

    // The model value ("Opus", a 1M variant) is the widest and least essential to read in full,
    // so it yields first when the header is tight.
    modelPicker.setContentCompressionResistancePriority(.init(rawValue: 240), for: .horizontal)
    modelPicker.onSelect = { [weak self] index in self?.selectModel(index) }
    modePicker.onSelect = { [weak self] index in self?.selectMode(index) }
    effortPicker.onSelect = { [weak self] index in self?.selectEffort(index) }
    remoteToggle.onToggle = { [weak self] on in self?.attached?.setRemoteControl(on) }
    // Hover opens the code; the click stays the switch. The two never compete because the hover
    // has something to show only while the bridge is up, which is exactly when the click means
    // "turn it off" rather than "turn it on".
    remoteToggle.onHover = { [weak self] inside in
      guard let self else { return }
      if inside { self.openRemoteQR() } else { self.closeRemoteQR() }
    }
    queuedStack.orientation = .vertical
    queuedStack.alignment = .leading
    queuedStack.spacing = 4
    queuedStack.translatesAutoresizingMaskIntoConstraints = false

    // The whole queue rides inside one bordered card — the same look the composer and the
    // approval/question cards carry — so however many lines are held, they read as a single
    // block waiting above the field rather than loose text. The card collapses (`isHidden`)
    // with the stack when nothing is queued.
    queuedCard.wantsLayer = true
    queuedCard.layer?.cornerRadius = 6
    queuedCard.layer?.borderWidth = 1
    queuedCard.paintLayer = {
      $0.borderColor = NSColor.separatorColor.cgColor
      $0.backgroundColor = NSColor.quaternarySystemFill.cgColor
    }
    queuedCard.isHidden = true
    queuedCard.translatesAutoresizingMaskIntoConstraints = false
    queuedCard.addSubview(queuedStack)
    let insets = queuedStack.pin(
      to: queuedCard, insets: NSEdgeInsets(top: 0, left: 8, bottom: 0, right: 6))
    queuedCardTopInset = insets[2]
    queuedCardBottomInset = insets[3]

    // The pill carries the antenna and the address it leads to, on the accent tint that says it
    // acts rather than reads — the one thing in this stack that leaves the window.
    for child in [queuedCard, input] { bottomArea.addSubview(child) }
    // The composer stacks top-down: the queued type-ahead card, then the field. The
    // model/mode/effort controls now ride in the header (next to the cost), not here. The top
    // of this card is what the approval card displaces, so it is the tracked one.
    inputTopConstraint = queuedCard.topAnchor.constraint(
      equalTo: bottomArea.topAnchor, constant: 10)
    NSLayoutConstraint.activate([
      queuedCard.leadingAnchor.constraint(equalTo: bottomArea.leadingAnchor, constant: 12),
      queuedCard.trailingAnchor.constraint(equalTo: bottomArea.trailingAnchor, constant: -12),
      inputTopConstraint,

      input.leadingAnchor.constraint(equalTo: bottomArea.leadingAnchor, constant: 12),
      input.trailingAnchor.constraint(equalTo: bottomArea.trailingAnchor, constant: -12),
      input.topAnchor.constraint(equalTo: queuedCard.bottomAnchor, constant: 6),
      input.bottomAnchor.constraint(equalTo: bottomArea.bottomAnchor, constant: -12),
    ])

    scrollView.translatesAutoresizingMaskIntoConstraints = false
    body.addSubview(scrollView)
    scrollView.pin(to: body)
    // A little breathing room under the last line, and somewhere for the jump pill to sit.
    // While the agent thinks, the strip deepens so the thinking pill floats below the last
    // line instead of over it (see refreshComposerAccessories).
    scrollView.automaticallyAdjustsContentInsets = false
    scrollView.contentInsets = NSEdgeInsets(top: 0, left: 0, bottom: 10, right: 0)

    // "Thinking" pill: floats bottom-centre at the foot of the transcript while a turn is in
    // flight — the state reads in the conversation itself, where the eye already is. Rounded,
    // bordered, on a near-opaque wash so it stays legible over the text edge.
    thinkingDot.image = NSImage(systemSymbolName: "circle.fill", accessibilityDescription: nil)
    thinkingDot.contentTintColor = .systemBlue
    thinkingDot.symbolConfiguration = .init(pointSize: 7, weight: .semibold)
    let thinkingLabel = NSTextField(labelWithString: "Thinking")
    thinkingLabel.font = .systemFont(ofSize: 11, weight: .medium)
    thinkingLabel.textColor = .secondaryLabelColor
    let pillStack = NSStackView(views: [thinkingDot, thinkingLabel])
    pillStack.orientation = .horizontal
    pillStack.spacing = 5
    pillStack.translatesAutoresizingMaskIntoConstraints = false
    thinkingPill.wantsLayer = true
    thinkingPill.layer?.cornerRadius = 10
    thinkingPill.layer?.borderWidth = 1
    thinkingPill.paintLayer = {
      $0.backgroundColor = NSColor.windowBackgroundColor.withAlphaComponent(0.92).cgColor
      $0.borderColor = NSColor.separatorColor.cgColor
    }
    thinkingPill.translatesAutoresizingMaskIntoConstraints = false
    thinkingPill.isHidden = true
    thinkingPill.addSubview(pillStack)
    pillStack.pin(to: thinkingPill, insets: NSEdgeInsets(top: 4, left: 10, bottom: 4, right: 10))
    body.addSubview(thinkingPill)
    NSLayoutConstraint.activate([
      thinkingPill.centerXAnchor.constraint(equalTo: body.centerXAnchor),
      thinkingPill.bottomAnchor.constraint(equalTo: body.bottomAnchor, constant: -6),
    ])

    // "New below" pill: floats at the foot of the transcript, centered. Tapping it jumps to the
    // latest; it hides itself the moment you are back at the bottom (see transcriptScrolled /
    // scrollTranscriptToBottom). Built as a padded view rather than a button so the label and
    // arrow keep clear of the rounded ends.
    jumpButton.wantsLayer = true
    jumpButton.paintLayer = { $0.backgroundColor = NSColor.controlAccentColor.cgColor }
    jumpButton.layer?.cornerRadius = 11
    let jumpLabel = NSTextField(labelWithString: "新着")
    jumpLabel.font = .systemFont(ofSize: 11, weight: .semibold)
    jumpLabel.textColor = .white
    let jumpArrow = NSImageView()
    jumpArrow.image = NSImage(
      systemSymbolName: "arrow.down", accessibilityDescription: "Jump to latest")
    jumpArrow.symbolConfiguration = .init(pointSize: 10, weight: .semibold)
    jumpArrow.contentTintColor = .white
    let jumpStack = NSStackView(views: [jumpLabel, jumpArrow])
    jumpStack.orientation = .horizontal
    jumpStack.spacing = 4
    jumpStack.translatesAutoresizingMaskIntoConstraints = false
    jumpButton.addSubview(jumpStack)
    jumpStack.pin(to: jumpButton, insets: NSEdgeInsets(top: 4, left: 12, bottom: 4, right: 11))
    jumpButton.addGestureRecognizer(
      NSClickGestureRecognizer(target: self, action: #selector(jumpToBottomTapped)))
    jumpButton.translatesAutoresizingMaskIntoConstraints = false
    jumpButton.isHidden = true
    body.addSubview(jumpButton)
    // Both pills are bottom-centre, so the jump pill hops up above the thinking pill while
    // that is showing (the constraint pair is swapped in refreshComposerAccessories).
    jumpAtBottom = jumpButton.bottomAnchor.constraint(equalTo: body.bottomAnchor, constant: -6)
    jumpAbovePill = jumpButton.bottomAnchor.constraint(
      equalTo: thinkingPill.topAnchor, constant: -6)
    NSLayoutConstraint.activate([
      jumpButton.centerXAnchor.constraint(equalTo: body.centerXAnchor),
      jumpAtBottom,
    ])

    // Watch the clip view so the pill self-hides once the reader returns to the bottom, and so
    // the reader's place is recorded as a character offset before anything can relayout under it.
    scrollView.contentView.postsBoundsChangedNotifications = true
    NotificationCenter.default.addObserver(
      self, selector: #selector(transcriptScrolled),
      name: NSView.boundsDidChangeNotification, object: scrollView.contentView)
    // The bounds notification says the origin moved and nothing else: a clip that only changes
    // height — the bottom area growing under it — posts a frame change and no bounds change
    // (measured), and that height change is the one the handler has to see (see
    // `placedClipHeight`).
    scrollView.contentView.postsFrameChangedNotifications = true
    NotificationCenter.default.addObserver(
      self, selector: #selector(transcriptScrolled),
      name: NSView.frameDidChangeNotification, object: scrollView.contentView)
    // And the scroll view for when the reader has their hand on it, which the clip view's
    // notification cannot say by itself (see `isLiveScrolling`).
    NotificationCenter.default.addObserver(
      self, selector: #selector(liveScrollStarted),
      name: NSScrollView.willStartLiveScrollNotification, object: scrollView)
    NotificationCenter.default.addObserver(
      self, selector: #selector(liveScrollEnded),
      name: NSScrollView.didEndLiveScrollNotification, object: scrollView)
    // The view says when it has re-wrapped — from its own layout, which is the one moment the
    // reader's text actually moves (see `onRewrap`).
    textView.onRewrap = { [weak self] in self?.putReaderBack() }

    titleLabel.font = .systemFont(ofSize: 13, weight: .semibold)
    titleLabel.textColor = .labelColor
    titleLabel.lineBreakMode = .byTruncatingTail
    // The title truncates before the trailing controls do — a long session name must eat its own
    // tail, not push the model/mode/effort pickers off the header. So it sits below the pickers'
    // resistance (the model's is 240; the rest default-low at 250).
    titleLabel.setContentCompressionResistancePriority(.init(rawValue: 200), for: .horizontal)
    costLabel.font = .systemFont(ofSize: 11, weight: .regular)
    costLabel.textColor = .secondaryLabelColor
    costLabel.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
    contextLabel.font = .systemFont(ofSize: 11, weight: .regular)
    contextLabel.textColor = .secondaryLabelColor
    contextLabel.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
    nextLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
    nextLabel.lineBreakMode = .byTruncatingTail
    nextLabel.isHidden = true
    // Gives way after the title and before the model picker.
    nextLabel.setContentCompressionResistancePriority(.init(rawValue: 230), for: .horizontal)
    // Beside the cost, not in the toolbar: both are this session's own consumption, while the
    // toolbar's two readings are the account's plan and the app's footprint. And it lands next
    // to the model picker, which is what you reach for when the window is filling up.
    let header = HeaderBar(
      views: [titleLabel],
      trailing: [
        contextLabel, costLabel, nextLabel, remoteToggle, modelPicker, modePicker, effortPicker,
      ])
    // The header is to this column what the tab strip is to the desk: it names what is showing,
    // it survives the fold, and so it is where the maximize gesture goes. A conversation has no
    // preview state to leave, so the first double-click is already the maximize.
    header.onDoubleClick = { [weak self] in
      guard let self, self.attached != nil else { return }
      self.onSetMaximized?(!self.isMaximized)
    }
    let container = NSView()
    findBar.isHidden = true
    findBar.onSearch = { [weak self] term in
      guard let self else { return }
      self.termIsUnshared = true
      self.runFind { $0.search(term, moving: true) }
      self.awaitedMove = self.textView.find.matches.isEmpty ? .first : nil
    }
    findBar.onStep = { [weak self] in self?.stepFind(by: $0) }
    findBar.onDone = { [weak self] in
      guard let self else { return }
      self.endFind()
      self.view.window?.makeFirstResponder(self.textView)
    }
    findBarFolded = findBar.heightAnchor.constraint(equalToConstant: 0)
    for child in [header, findBar, body, bottomArea] {
      child.translatesAutoresizingMaskIntoConstraints = false
      container.addSubview(child)
    }
    NSLayoutConstraint.activate([
      header.leadingAnchor.constraint(equalTo: container.leadingAnchor),
      header.trailingAnchor.constraint(equalTo: container.trailingAnchor),
      // The column already hangs below the toolbar (`ToolbarInsetViewController`), so this is
      // the same as the top — kept as the safe area for the cases AppKit adds one anyway.
      header.topAnchor.constraint(equalTo: container.safeAreaLayoutGuide.topAnchor),

      body.leadingAnchor.constraint(equalTo: container.leadingAnchor),
      body.trailingAnchor.constraint(equalTo: container.trailingAnchor),
      findBar.leadingAnchor.constraint(equalTo: container.leadingAnchor),
      findBar.trailingAnchor.constraint(equalTo: container.trailingAnchor),
      findBar.topAnchor.constraint(equalTo: header.bottomAnchor),
      findBarFolded,
      body.topAnchor.constraint(equalTo: findBar.bottomAnchor),

      bottomArea.leadingAnchor.constraint(equalTo: container.leadingAnchor),
      bottomArea.trailingAnchor.constraint(equalTo: container.trailingAnchor),
      bottomArea.topAnchor.constraint(equalTo: body.bottomAnchor),
      bottomArea.bottomAnchor.constraint(equalTo: container.bottomAnchor),
    ])
    view = container
  }

  /// The session on screen. The append hook is swapped per session, so track who that is.
  private weak var attached: AgentSession?

  /// The rail's active search terms, mirrored here so an opened session shows *where* it matched:
  /// every occurrence is background-highlighted and the view lands on the first one instead of the
  /// bottom. Set by the window whenever the query changes or a session is opened. Lowercased
  /// already (the match is case-insensitive regardless).
  var highlightTerms: [String] = []
  /// A translucent wash rather than an opaque find-yellow, so the transcript's own text colour
  /// stays legible over it in both light and dark — no foreground override to undo on clear.
  private static let matchHighlight = NSColor.systemYellow.withDynamicAlpha(0.38)

  /// Re-highlight the current transcript for the live terms, scrolling to the first hit. Called
  /// when the query changes while a session is already open (no reattach, so `attach`'s own
  /// highlight pass does not run).
  func refreshHighlight() {
    loadViewIfNeeded()
    applyTranscriptHighlight(scrollToFirst: true)
  }

  /// ⌘F and its family in the conversation, once the focus says the transcript is what is being
  /// read (see `WorkspaceWindowController.find`). The find reads the folded calls as they are
  /// (`TranscriptFind`); what it cannot read is the history the view is holding back, so opening
  /// the bar pulls that in: an answer drawn from part of a conversation is not the conversation's.
  func performFind(_ sender: Any?) {
    loadViewIfNeeded()
    switch NSFindPanelAction(rawValue: UInt((sender as? NSMenuItem)?.tag ?? 1)) {
    case .next?:
      if !isFinding { beginFind() }
      stepFind(by: 1)
    case .previous?:
      if !isFinding { beginFind() }
      stepFind(by: -1)
    case .setFindString?:
      guard let selection = textView.selectedText(), !selection.isEmpty else { return }
      findBar.term = selection
      shareFindTerm()
      awaitedMove = nil
      if isFinding { runFind { $0.search(selection, moving: false) } }
    default:
      if !isFinding { beginFind() }
      view.window?.makeFirstResponder(findBar.field)
      findBar.field.currentEditor()?.selectAll(nil)
    }
  }

  private var isFinding: Bool { !findBar.isHidden }

  /// Where the term is shared with every other find on the Mac. The tests put their own here.
  var findPasteboard = NSPasteboard(name: .find)

  /// Where the reader asked to go while there was nothing to go to: made once history that lands
  /// later holds a match. A term the bar opened with only marks its matches until they step.
  private enum AwaitedMove {
    case first
    case step(Int)
  }
  private var awaitedMove: AwaitedMove?

  /// The reader typed a term no other find has been told of. Not shared at every keystroke, but
  /// before the bar goes, or opening it again would bring back the term before it.
  private var termIsUnshared = false

  private func beginFind() {
    if let shared = findPasteboard.string(forType: .string), !shared.contains("\n") {
      findBar.term = shared
    }
    awaitedMove = nil
    termIsUnshared = false
    findBarFolded.isActive = false
    findBar.isHidden = false
    runFind { $0.search(findBar.term, moving: false) }
    readForFind()
  }

  private func endFind() {
    guard isFinding else { return }
    if termIsUnshared { shareFindTerm() }
    awaitedMove = nil
    findBar.isHidden = true
    findBarFolded.isActive = true
    textView.find.end()
    // The rail's wash went with the lines the find folded and opened.
    if !highlightTerms.isEmpty { runFind { _ in applyTranscriptHighlight(scrollToFirst: false) } }
  }

  private func stepFind(by direction: Int) {
    shareFindTerm()
    runFind { $0.step(by: direction) }
    awaitedMove = textView.find.matches.isEmpty ? .step(direction) : nil
  }

  private func shareFindTerm() {
    termIsUnshared = false
    guard !findBar.term.isEmpty else { return }
    findPasteboard.clearContents()
    findPasteboard.setString(findBar.term, forType: .string)
  }

  /// Run part of the find and take where it left the view as the reader's place: a match is where
  /// they went, and the folds that opened and closed on the way are not them scrolling.
  private func runFind(_ body: (TranscriptFind) -> Void) {
    let before = scrollView.documentVisibleRect.minY
    let wasPinned = anchorWasPinned
    isRestoringAnchor = true
    body(textView.find)
    isRestoringAnchor = false
    let moved = scrollView.documentVisibleRect.minY != before
    recordReader(pinned: moved ? isTranscriptPinned(within: 0.5) : wasPinned)
    findBar.show(count: textView.find.matches.count, index: textView.find.index)
  }

  /// The session whose subagents are being read. One read at a time for each: the live refreshes
  /// ask far more often than a long one takes.
  private weak var readingSubagentsOf: AgentSession?

  /// Bring in what the find cannot see yet: the history above, then the subagents' conversations,
  /// which are files of their own. Comes back here as each lands.
  private func readForFind() {
    guard isFinding, let session = attached else { return }
    if session.hasPendingPrefix {
      session.loadEarlierIfNeeded(all: true)
      return
    }
    guard readingSubagentsOf !== session else { return }
    let unread = textView.find.unreadSubagents()
    guard !unread.isEmpty else { return }
    let returned = textView.find.returnedSubagents()
    let began = session.readSubagents(unread) { [weak self, weak session] texts in
      guard let self, let session else { return }
      if self.readingSubagentsOf === session { self.readingSubagentsOf = nil }
      guard self.isFinding, self.attached === session else { return }
      self.countLiveBeforeLanding()
      self.textView.find.setSubagents(texts, returned: returned)
      self.refreshFind()
    }
    if began { readingSubagentsOf = session }
  }

  /// More of the conversation is in the view: count it, and make the move the reader asked for if
  /// it brought matches. Ones a live reply already added to the count do not make it.
  private func refreshFind() {
    guard isFinding else { return }
    let known = textView.find.matches.count
    runFind {
      $0.refresh()
      guard let move = awaitedMove, $0.matches.count > known else { return }
      awaitedMove = nil
      switch move {
      case .first: $0.search(findBar.term, moving: true)
      case .step(let direction): $0.step(by: direction)
      }
    }
    readForFind()
  }

  private var liveFindIsDue = false

  /// Count what the agent said since the last count, before something read lands: a move the reader
  /// is waiting on is made for what the read brings, not for that.
  private func countLiveBeforeLanding() {
    if isFinding, liveFindIsDue { runFind { $0.refresh() } }
  }

  /// The conversation went on under the find: count again, a few times a second at most, since a
  /// reply streams in far more pieces than that. Only counted — a reply that says the term is not
  /// the reader asking to be taken to it.
  private func refreshFindLive() {
    guard isFinding else { return }
    // Nothing the reader was waiting for is still on its way, so what comes from here on is news.
    if attached?.hasPendingPrefix != true,
      readingSubagentsOf == nil || readingSubagentsOf !== attached
    {
      awaitedMove = nil
    }
    guard !liveFindIsDue else { return }
    liveFindIsDue = true
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
      guard let self else { return }
      self.liveFindIsDue = false
      guard self.isFinding else { return }
      self.runFind { $0.refresh() }
      self.readForFind()
    }
  }

  /// What the last highlight pass painted: how many occurrences, and the character offset of the
  /// first (the one it scrolled to), or -1 when there is no match. Surfaced to scripting so the
  /// highlight is checkable without a screenshot — the app's screen-recording grant is not always
  /// there on an ad-hoc-signed dev build, and this proves the marking ran on the real transcript.
  private(set) var transcriptMatchCount = 0
  private(set) var transcriptFirstMatchOffset = -1

  /// A "jump to this offset" from a clicked search hit, held until the transcript is laid out. A
  /// just-opened detached session loads its history asynchronously, so the jump waits for
  /// `onReload` when the text is not there yet.
  private var pendingScrollOffset: Int?
  private var pendingScrollLength = 0

  /// Jump the transcript to a search hit: select the occurrence and scroll it into view. Deferred
  /// via `pendingScrollOffset` when the session's transcript has not loaded yet.
  /// Where the reader is, as a character offset into the conversation. A scroll position in
  /// points names a different part of the text once the column has been re-wrapped, so this is
  /// what a width change has to leave alone — and the only way to assert that without pixels.
  var transcriptReaderOffset: Int {
    textView.readerAnchor()?.offset ?? 0
  }

  func jumpToOffset(_ offset: Int, length: Int) {
    loadViewIfNeeded()
    pendingScrollOffset = offset
    pendingScrollLength = length
    applyPendingScroll()
  }

  /// Consume the pending jump once the storage covers it. Left pending (an early return) when the
  /// offset is past the current text — the history has not landed — so `onReload` can retry.
  @discardableResult
  private func applyPendingScroll() -> Bool {
    guard let offset = pendingScrollOffset else { return false }
    // The offset was measured against a full render (the rail searches the file, not the view),
    // so with history still unrendered above, the same number names a different character. Pull
    // the rest in — the jump retries from `onPrepend` when it lands.
    if let attached, attached.hasPendingPrefix {
      attached.loadEarlierIfNeeded(all: true)
      return false
    }
    let length = max(1, pendingScrollLength)
    guard offset >= 0, offset + length <= textView.length else { return false }
    pendingScrollOffset = nil
    let range = NSRange(location: offset, length: length)
    textView.setSelectedRange(range)
    textView.scrollRangeToVisible(range)
    recordReader(pinned: isTranscriptPinnedToBottom)
    jumpButton.isHidden = true
    return true
  }

  /// Whether the last pass left a wash in the storage. Clearing one touches every character, and
  /// an edit that wide relayouts the whole document — which moves a scrolled-up reader — so it
  /// must not run on a rail keystroke that has nothing to clear.
  private var hasPaintedHighlight = false

  /// Paint `highlightTerms` across the view's storage and, when asked, bring the first match into
  /// view. Returns whether it scrolled to a match, so the caller can fall back to the bottom when
  /// there is nothing to jump to. View-only: it never touches the session's transcript, and the
  /// wash rides in `.backgroundColor`, which the transcript's own block fills (a private key) do
  /// not use — so clearing is a plain attribute removal, and the next reload wipes it anyway.
  @discardableResult
  private func applyTranscriptHighlight(scrollToFirst: Bool) -> Bool {
    transcriptMatchCount = 0
    transcriptFirstMatchOffset = -1
    if hasPaintedHighlight {
      textView.clearAttribute(.backgroundColor)
      hasPaintedHighlight = false
    }
    guard !highlightTerms.isEmpty, textView.length > 0 else { return false }

    let text = textView.string as NSString
    var firstMatch: NSRange?
    var found: [NSRange] = []
    for term in highlightTerms where !term.isEmpty {
      var scan = NSRange(location: 0, length: text.length)
      while scan.length > 0 {
        let hit = text.range(of: term, options: .caseInsensitive, range: scan)
        guard hit.location != NSNotFound else { break }
        found.append(hit)
        if firstMatch == nil || hit.location < firstMatch!.location { firstMatch = hit }
        let next = hit.location + max(hit.length, 1)
        scan = NSRange(location: next, length: text.length - next)
      }
    }
    if !found.isEmpty {
      textView.paint(.backgroundColor, value: Self.matchHighlight, ranges: found)
      hasPaintedHighlight = true
      transcriptMatchCount = found.count
    }

    guard let first = firstMatch else { return false }
    transcriptFirstMatchOffset = first.location
    if scrollToFirst {
      textView.scrollRangeToVisible(first)
      jumpButton.isHidden = true
    }
    return true
  }

  /// Where the reader was in each session they left, by session id. Kept only for a session
  /// left scrolled up: one left at the bottom was following the conversation, and coming back to
  /// it means the bottom again, whatever has arrived since. Never saved — a place in a transcript
  /// is this window's fact, and a restored window has no reader to have left it.
  private var readerPlaces: [UUID: ReadingView.ReaderAnchor] = [:]

  /// Where a session lands when it comes on screen with nothing else asking for a place: the
  /// reader's own place in it if they left one, otherwise the end.
  private func landReader(in session: AgentSession?) {
    if let session, let place = readerPlaces[session.id], place.offset < textView.length {
      isRestoringAnchor = true
      textView.scroll(to: place)
      isRestoringAnchor = false
      recordReader(pinned: false)
    } else {
      scrollTranscriptToBottom()
    }
  }

  /// A session's id changed with its conversation. A place in the old conversation is not one in
  /// the new, so it is dropped rather than moved: the new conversation opens at its end.
  func sessionRekeyed(from old: UUID) {
    readerPlaces.removeValue(forKey: old)
  }

  func detachSessions(in worktreeIDs: Set<UUID>) {
    if let attached, worktreeIDs.contains(attached.worktreeID) { attach(nil) }
  }

  /// Let go of `session` when it is the one on screen — it is leaving for another window.
  func detach(_ session: AgentSession) {
    if attached === session { attach(nil) }
  }

  private func attach(_ session: AgentSession?) {
    guard attached !== session else { return }
    // A question already up on the session arriving is marked as claimed without being focused:
    // arrowing down the rail is surveying, and it must not keep pulling the keyboard out of the
    // list. What lands in the card is a question that *arrives* — and the dive, which aims at
    // whatever is asking (`focusInput`).
    focusedQuestionID = session?.pendingQuestion?.requestID
    // The draft belongs to the session being left, not the one arriving — snapshot it before
    // the field is repointed, then load the incoming session's own. So does the reader's place.
    attached?.draft = input.stringValue
    attached?.draftAttachments = input.attachments.map(\.path)
    if let leaving = attached {
      readerPlaces[leaving.id] = anchorWasPinned ? nil : textView.readerAnchor()
    }
    attached?.onAppend = nil
    attached?.onReload = nil
    attached?.onPrepend = nil
    attached?.onReplace = nil
    attached?.onEdit = nil
    attached?.onFoldedResult = nil
    // A find is in the conversation being left.
    endFind()
    attached = session
    if session?.engine == .codex {
      modePicker.setTitles(CodexSandbox.allCases.map(\.label), defaultAt: 0)
    } else {
      modePicker.setTitles(
        PermissionMode.allCases.map(\.label),
        defaultAt: PermissionMode.allCases.firstIndex(of: AgentSession.defaultPermissionMode) ?? 0)
    }
    textView.allowsSideChat = session?.isSideChat != true
    // A different session invalidates any jump aimed at the previous one; a hit-click sets a
    // fresh one after this reload (see the window's onSelectMatch).
    pendingScrollOffset = nil
    // Fold toggles route through the session so its transcript and this view's text stay at
    // identical offsets (see `TranscriptStorageMirror`).
    textView.mirror = session
    input.stringValue = session?.draft ?? ""
    input.replaceAttachments(with: session?.draftAttachments ?? [])
    // Replacing the storage takes the wash with the text it rode on, so nothing is left to clear.
    hasPaintedHighlight = false
    // The replacement resizes the view; the placement below is what answers it.
    isRestoringAnchor = true
    textView.setContent(session?.transcript ?? NSAttributedString())
    isRestoringAnchor = false
    // New content follows the reader only when they are already at the bottom. Scrolled up,
    // the view stays put and the "新着" pill appears instead.
    //
    // What is read is `anchorWasPinned` — where the last scroll or placement left them — and not
    // the clip's position now. Measuring it here re-asked a question the reader had already
    // answered, and `pinTolerance` swallowed the answer: a nudge shorter than it left the clip
    // geometrically still at the bottom, so the next frame of the stream took the reader for
    // pinned and put them back under their own finger. Measured, a scroll of 8, 16 or 24 points
    // away from the tail was undone within ten flushes and 32 held; a stream runs thirty flushes
    // a second, which is exactly where the start of a trackpad gesture lands.
    session?.onAppend = { [weak self] fragment in
      guard let self else { return }
      let wasPinned = self.anchorWasPinned
      self.textView.append(fragment)
      self.refreshFindLive()
      if wasPinned {
        self.scrollTranscriptToBottom()
      } else {
        self.jumpButton.isHidden = false
      }
    }
    session?.onReplace = { [weak self] range, formatted in
      guard let self, NSMaxRange(range) <= self.textView.length else { return }
      let wasPinned = self.anchorWasPinned
      self.textView.replace(range, with: formatted)
      self.refreshFindLive()
      if wasPinned {
        self.scrollTranscriptToBottom()
      } else {
        self.jumpButton.isHidden = false
      }
    }
    session?.onEdit = { [weak self] range, replacement in
      guard let self, NSMaxRange(range) <= self.textView.length else { return }
      // Under the flag: the clip settling over the fold's new height is not the reader scrolling
      // off the fold they just opened.
      self.isRestoringAnchor = true
      self.textView.replace(range, with: replacement)
      self.isRestoringAnchor = false
      self.refreshFindLive()
    }
    session?.onFoldedResult = { [weak self] in self?.refreshFindLive() }
    // Earlier conversation arrived above the reader. The view slides it in without moving them:
    // the slice is laid out as a segment of its own and the scroll origin moves down by exactly
    // what it added. The highlight pass re-runs so matches inside the new text get their wash
    // too; it never scrolls.
    session?.onPrepend = { [weak self] inserted in
      guard let self else { return }
      self.countLiveBeforeLanding()
      self.isRestoringAnchor = true
      self.textView.prepend(inserted)
      self.applyTranscriptHighlight(scrollToFirst: false)
      self.isRestoringAnchor = false
      self.scrollAnchor = self.textView.readerAnchor()
      // A hit-jump that was waiting for the text above it may be satisfied now.
      self.applyPendingScroll()
      self.refreshFind()
    }
    // A wholesale reload (history loaded, or an outside change) is like reopening the session:
    // land at the bottom — or, under an active search, on the first match instead (a detached
    // session's history arrives here, so this is where the highlight first has text to land on).
    session?.onReload = { [weak self, weak session] in
      guard let self, let session, self.attached === session else { return }
      self.hasPaintedHighlight = false
      self.isRestoringAnchor = true
      self.textView.setContent(session.transcript)
      self.isRestoringAnchor = false
      // A pending hit-jump wins over scroll-to-first-match, which wins over the bottom.
      let hasJump = self.pendingScrollOffset != nil
      let matched = self.applyTranscriptHighlight(scrollToFirst: !hasJump)
      if hasJump {
        self.applyPendingScroll()
      } else if !matched {
        self.landReader(in: session)
      }
      self.refreshFind()
    }
    let hasJump = pendingScrollOffset != nil
    let matched = applyTranscriptHighlight(scrollToFirst: !hasJump)
    if hasJump {
      applyPendingScroll()
    } else if !matched {
      landReader(in: session)
    }

    // Opening a session is what pulls its history off disk — and its task list, which is read
    // from the engine's store rather than restored from anything hukan saved. Unlike the
    // history this is not once-only: the store moves under a session nobody is watching (a
    // second window, an engine hukan does not own), so every open re-reads it.
    if let session, let home = workspace?.historyDirectory(of: session) {
      if session.engine == .codex { workspace?.codexDiscovery?.prepare(session) }
      session.loadHistoryIfNeeded(at: home)
      session.refreshTasks()
      // Opening a session held by another process is what makes its file worth watching: from
      // here on the pane is behind whatever that process writes unless the file is followed.
      workspace?.syncTranscriptWatcher()
    }
  }

  /// Whether the transcript is scrolled to (or within `pinTolerance` of) the bottom. The text
  /// view is flipped, so the latest content sits at the largest y; "at the bottom" is the clip's
  /// origin having reached the furthest it can scroll. Content shorter than the view is always
  /// pinned.
  private var isTranscriptPinnedToBottom: Bool { isTranscriptPinned(within: Self.pinTolerance) }

  private func isTranscriptPinned(within tolerance: CGFloat) -> Bool {
    guard let document = scrollView.documentView else { return true }
    let clip = scrollView.contentView
    let maxOriginY = document.bounds.height + scrollView.contentInsets.bottom - clip.bounds.height
    if maxOriginY <= 0 { return true }
    return clip.bounds.origin.y >= maxOriginY - tolerance
  }

  /// Scroll so the latest content is visible. Every segment is laid out exactly, so the end is
  /// where the view says it is: nothing to lay out first, and no estimate for a long reply to
  /// overrun.
  private func scrollTranscriptToBottom() {
    // A placement is not the reader's scroll, so it must not come back in as one
    // (`transcriptScrolled`) while it is under way.
    let wasRestoring = isRestoringAnchor
    isRestoringAnchor = true
    defer { isRestoringAnchor = wasRestoring }
    textView.scrollToBottom()
    recordReader(pinned: true)
    jumpButton.isHidden = true
  }

  @objc private func jumpToBottomTapped() {
    scrollTranscriptToBottom()
  }

  @objc private func liveScrollStarted() { isLiveScrolling = true }
  @objc private func liveScrollEnded() { isLiveScrolling = false }

  /// Where the reader is, as a character offset (see `ReadingView.ReaderAnchor`).
  /// Recorded on every scroll so it is always the pre-relayout truth by the time a relayout needs
  /// it — reading it afterwards would read a position the relayout has already moved.
  private var scrollAnchor: ReadingView.ReaderAnchor?
  /// Whether that scroll left the reader at the bottom. A relayout must send them back to the
  /// bottom, not to the line that happened to be at the top of the last viewport.
  private var anchorWasPinned = true
  /// Set while the anchor is being put back, so the scroll that does it is not mistaken for the
  /// reader's own and recorded over the anchor it is restoring.
  private var isRestoringAnchor = false
  /// Whether the reader has their hand on the scroll view right now — a trackpad gesture, a drag
  /// of the knob. `NSScrollView` is the only thing that knows: the clip view's notification says
  /// that the origin moved and never who moved it, and the two need telling apart in the one
  /// case where the direction is the answer (see `transcriptScrolled`).
  private var isLiveScrolling = false
  /// Where the clip was when the reader was last placed or recorded, so a scroll can be read as
  /// a direction and not only as a distance from the bottom.
  private var lastReaderOrigin: CGFloat = 0
  /// The widths the reader was last placed or recorded at — the text's wrap width and the
  /// view's frame width, which a live resize may move a turn apart. Only a width change re-wraps
  /// the document, and so only a width change moves the reader's own text; an append grows the
  /// tail and leaves it alone.
  private var placedWidth: CGFloat = 0
  private var placedFrameWidth: CGFloat = 0
  /// The clip's height when the reader was last placed or recorded. A card landing under the
  /// transcript — an approval, the task list, a draft grown past the composer's floor — makes
  /// the bottom area taller and this view shorter, and a clip that shrinks keeps its origin: the
  /// tail slides out of view by the card's height with nothing having scrolled (see
  /// `transcriptScrolled`).
  private var placedClipHeight: CGFloat = 0

  /// Whether a scroll arriving now can be the reader's. Not while the anchor is being put back,
  /// and not while the view is between widths: the text is still wrapped to a width the reader
  /// was never placed at, or the frame has moved and the text has yet to follow it — and
  /// `NSTextView` answers the frame's move on its own, by re-estimating its height and shifting
  /// the viewport by what it thinks moved, a scroll nobody asked for that lands before the
  /// container has changed at all.
  private var isReaderScroll: Bool {
    !isRestoringAnchor && textView.wrapWidth == placedWidth
      && textView.frame.width == placedFrameWidth
  }

  /// The reader scrolled; drop the pill once they are back at the bottom (whether by this scroll
  /// or by tapping the pill, which scrolls there), and remember where they are in the text.
  @objc private func transcriptScrolled() {
    // A re-wrap arrives here as a scroll nobody asked for: the document is re-measured under the
    // clip view, which clamps its origin to the height it currently claims, and the view shifts
    // its viewport by what it estimates moved — and recording either would overwrite the very
    // place being restored to. Everything between one width and the next is the layout's own
    // doing (`isReaderScroll`); `putReaderBack` follows it, and the deliberate placements record
    // themselves (`recordReader`).
    guard isReaderScroll else { return }
    // The clip changing height is not a scroll either, and it arrives here as one. It is the
    // bottom area growing or shrinking under the transcript — a card coming or going, the
    // queued line, the composer growing with a draft — and on a session switch it lands *after*
    // the placement at the end, since `reload` scrolls while attaching and hangs the cards
    // afterwards. A reader up in the text still has their line, the origin not having moved;
    // one at the bottom has just lost the tail by the card's height, which measured as having
    // left it and stopped the follow. The end they were at is where they go back to.
    let clipHeight = scrollView.contentView.bounds.height
    if clipHeight != placedClipHeight {
      if anchorWasPinned {
        isRestoringAnchor = true
        scrollTranscriptToBottom()
        isRestoringAnchor = false
      } else {
        recordReader(pinned: false)
      }
      return
    }
    // Away from the tail under the reader's own hand is leaving it, however short the move; and
    // rejoining it is reaching the clip's limit, not nearing it. `pinTolerance` is read only to
    // let a reader who is pinned stay pinned through the layout's own jitter — it used to answer
    // for becoming pinned as well, and a nudge back toward the end that stopped inside it was
    // taken for a return, after which the next change to the document's height sent the reader
    // on to an end they had not asked for. On a long transcript that is the very next moment,
    // since the view re-estimates its height on the first downward scroll (see
    // `documentHeightChanged`), and the bounds change that resize brings arrives here too, with
    // nobody's hand on the view. Only a live scroll may be read as a direction: outside one, the
    // origin coming up is the document having shrunk under a clip that was already at the bottom
    // (a fold closing, a streamed run re-rendering shorter), which is the layout's doing and not
    // a decision to stop following — and that is the drift the tolerance is for.
    let origin = scrollView.documentVisibleRect.minY
    let leftTheTail = isLiveScrolling && origin < lastReaderOrigin - 0.5
    let pinned =
      !leftTheTail && isTranscriptPinned(within: anchorWasPinned ? Self.pinTolerance : 0.5)
    if pinned { jumpButton.isHidden = true }
    recordReader(pinned: pinned)
    // Nearing the top of a tail-loaded transcript is the ask for what comes before it: within
    // two viewports, so the next slice is usually in place before the reader arrives. The
    // session ignores the call when nothing is pending or a load is already running.
    if scrollView.documentVisibleRect.minY < scrollView.contentView.bounds.height * 2 {
      attached?.loadEarlierIfNeeded()
    }
  }

  /// The transcript has been re-wrapped, so the clip view's point offset now names a different
  /// part of the conversation — put the reader back on their own text (or at the bottom, if that
  /// is where they were). Once per width the text is actually laid out at (see
  /// `ReadingView.onRewrap`), by which time every segment is laid out and the view
  /// sized to them, so the scroll lands where it is aimed.
  private func putReaderBack() {
    isRestoringAnchor = true
    if anchorWasPinned {
      scrollTranscriptToBottom()
    } else if let scrollAnchor {
      textView.scroll(to: scrollAnchor)
    }
    isRestoringAnchor = false
    placedWidth = textView.wrapWidth
    placedFrameWidth = textView.frame.width
    placedClipHeight = scrollView.contentView.bounds.height
  }

  /// Where the reader now is, taken as theirs. The scroll notification is one way here; a
  /// deliberate placement — a jump to a search hit, a trip to the bottom — is the other, and it
  /// says so itself rather than waiting for a notification a re-wrap would have to swallow.
  private func recordReader(pinned: Bool) {
    anchorWasPinned = pinned
    lastReaderOrigin = scrollView.documentVisibleRect.minY
    scrollAnchor = textView.readerAnchor()
    placedWidth = textView.wrapWidth
    placedFrameWidth = textView.frame.width
    placedClipHeight = scrollView.contentView.bounds.height
  }

  /// The context gauge: a dial glyph and the percentage, the same icon-and-digits idiom the
  /// toolbar's plan usage uses for the other budget being spent. No words — what it means is in
  /// the tooltip, which is where the toolbar puts its own.
  ///
  /// Amber past three quarters and red past nine tenths. The window is not a limit you are
  /// warned about and then stopped at — it compacts, and a compaction is the agent forgetting
  /// the middle of the conversation — so the point of the colour is to be noticed while
  /// `/compact` on your own terms, a fork, or a fresh session are still choices.
  private func applyContextUsage(_ usage: ContextUsage?, total: Int?) {
    guard let usage else {
      contextLabel.attributedStringValue = NSAttributedString()
      contextLabel.toolTip = nil
      return
    }
    let color: NSColor =
      switch usage.percentage {
      case ..<75: .secondaryLabelColor
      case ..<90: .systemOrange
      default: .systemRed
      }
    let line = NSMutableAttributedString()
    if let icon = Self.contextIcon(color) {
      let attachment = NSTextAttachment()
      attachment.image = icon
      let font = contextLabel.font ?? .systemFont(ofSize: 11)
      attachment.bounds = CGRect(
        x: 0, y: (font.capHeight - icon.size.height) / 2,
        width: icon.size.width, height: icon.size.height)
      line.append(NSAttributedString(attachment: attachment))
    }
    line.append(
      NSAttributedString(
        string: " \(usage.percentage)%",
        attributes: [
          .font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular),
          .foregroundColor: color,
        ]))
    contextLabel.attributedStringValue = line

    var lines = [
      "Context: \(Self.tokens(usage.totalTokens)) of \(Self.tokens(usage.maxTokens)) tokens"
    ]
    for category in usage.spent {
      lines.append("  \(category.name): \(Self.tokens(category.tokens))")
    }
    if let total { lines.append("Thread total: \(Self.tokens(total)) tokens") }
    contextLabel.toolTip = lines.joined(separator: "\n")
  }

  private static func tokens(_ count: Int) -> String {
    Self.tokenFormatter.string(from: NSNumber(value: count)) ?? "\(count)"
  }

  /// The dial, tinted to match the digits beside it.
  private static func contextIcon(_ color: NSColor) -> NSImage? {
    let configuration = NSImage.SymbolConfiguration(pointSize: 11, weight: .regular)
      .applying(NSImage.SymbolConfiguration(paletteColors: [color]))
    return NSImage(systemSymbolName: "gauge.with.needle", accessibilityDescription: nil)?
      .withSymbolConfiguration(configuration)
  }

  private func applyUsage(_ session: AgentSession?) {
    let display = session.map(Self.costDisplay)
    costLabel.stringValue = display?.label ?? ""
    costLabel.toolTip = display?.tooltip
    applyContextUsage(session?.contextUsage, total: session?.codexTotalTokens)
    applyNextMessage(session)
  }

  /// The price of going on, in the header while there is still a choice about it. Amber for the
  /// last fifth of the cache's life, when sending now rather than later is what saves the money.
  private func applyNextMessage(_ session: AgentSession?) {
    nextTimer?.invalidate()
    nextTimer = nil
    let display = session.flatMap { Self.nextMessageDisplay($0) }
    nextLabel.isHidden = display == nil
    nextLabel.stringValue = display?.label ?? ""
    nextLabel.toolTip = display?.tooltip
    nextLabel.textColor = display?.expiring == true ? .systemOrange : .secondaryLabelColor
    guard let refresh = display?.refresh else { return }
    let timer = Timer(timeInterval: refresh, repeats: false) { [weak self] _ in
      self?.applyNextMessage(self?.attached)
    }
    // Common modes, so an open menu or a scroll does not hold the count.
    RunLoop.main.add(timer, forMode: .common)
    nextTimer = timer
  }

  struct NextMessageDisplay {
    let label: String
    let tooltip: String
    let expiring: Bool
    /// Seconds until the label reads differently; nil once the cache is gone.
    let refresh: TimeInterval?
  }

  /// Nil while a turn, or another process holding the session, is moving both figures; with
  /// nothing cached to read again; and for a chosen model with no price.
  static func nextMessageDisplay(_ session: AgentSession, now: Date = Date())
    -> NextMessageDisplay?
  {
    guard !session.isTurnActive, !session.isHeldElsewhere, let carried = session.cost.carried else {
      return nil
    }
    // The cache is one model's: the next message on another writes the conversation anew. With no
    // pick, a running engine is on the model it reported and a resumed one on the conversation's.
    let chosen =
      session.pickedModel ?? (session.isRunning ? session.reportedModel : nil) ?? carried.model
    let model = session.availableModels.first { $0.matches(chosen) }?.resolvedModel ?? chosen
    return nextMessageDisplay(carried, model: model, now: now)
  }

  static func nextMessageDisplay(_ carried: CarriedPrompt, model: String, now: Date)
    -> NextMessageDisplay?
  {
    guard let warm = carried.usd(on: model, cached: true),
      let cold = carried.usd(on: model, cached: false)
    else { return nil }
    func dollars(_ usd: Double) -> String { usd < 0.01 ? "<$0.01" : String(format: "$%.2f", usd) }
    let switched =
      AgentModel.withoutContextSuffix(model) != AgentModel.withoutContextSuffix(carried.model)
    let left = carried.expires.timeIntervalSince(now)
    let isCached = !switched && left > 0
    let minutes = (left / 60).rounded(.up)

    var lines = ["The next message sends \(tokens(carried.tokens)) tokens again"]
    if isCached {
      let time = carried.expires.formatted(date: .omitted, time: .shortened)
      lines.append("  Until \(time), from the cache: \(dollars(warm))")
      lines.append("  After that, cached anew: \(dollars(cold))")
    } else {
      lines.append(
        switched
          ? "  Not cached for the chosen model: \(dollars(cold))"
          : "  The cache has expired: \(dollars(cold))")
    }
    lines.append("Each tool call sends them once more, from the cache.")
    lines.append("What you write and the answer are extra.")
    lines.append("Estimated at standard Anthropic API rates")
    return NextMessageDisplay(
      label: isCached
        ? "next \(dollars(warm)) · \(Int(minutes))m" : "next \(dollars(cold)) · uncached",
      tooltip: lines.joined(separator: "\n"),
      expiring: isCached && left <= carried.lifetime / 5,
      // Just past the minute, so the count is not read a moment before it changes.
      refresh: isCached ? left - (minutes - 1) * 60 + 0.05 : nil)
  }

  static func costDisplay(_ session: AgentSession) -> (label: String, tooltip: String?) {
    let report = session.codexCostReport
    let credits = report?.credits.flatMap { amount -> String? in
      guard amount > 0 else { return nil }
      return amount < 0.01 ? "<0.01" : String(format: "%.2f", amount)
    }
    let label: String
    var lines: [String] = []
    if let usd = session.costUSD, usd > 0 || report?.native == true {
      let prefix = session.costApproximate ? "~" : ""
      label = usd > 0 && usd < 0.01 ? "\(prefix)<$0.01" : String(format: "\(prefix)$%.2f", usd)
      if let report, report.usd != nil {
        lines.append(report.native ? "USD usage reported by Codex" : "Estimated cost from Codex")
      } else {
        let provider = session.engine == .codex ? "OpenAI" : "Anthropic"
        lines.append("Estimated at standard \(provider) API rates")
        if session.cost.approximate { lines.append("Some usage could not be priced.") }
      }
    } else if let credits {
      label = "\(credits) cr"
    } else {
      return ("", nil)
    }
    if let credits { lines.append("Codex estimates \(credits) credits") }
    lines.append("Your plan determines what you pay.")
    if let detail = costTooltip(
      byModel: session.cost.byModel, total: session.cost.tokens, models: session.availableModels)
    {
      lines.append(detail)
    } else if let report {
      for (model, total) in report.tokensByModel.sorted(by: { $0.key < $1.key }) {
        lines.append("\(model) · \(tokens(total)) tokens")
      }
    }
    // Claude Code's only: a Codex rollout does not say which tool a prompt grew by. Shown when the
    // figure is the estimate the breakdown divides, not a dollar amount Codex reported.
    if report?.usd == nil, let breakdown = session.cost.breakdown {
      lines += spending(breakdown)
    }
    return (label, lines.joined(separator: "\n"))
  }

  /// The tooltip's lines on where a Claude Code session's money went (`costDisplay`): the costliest
  /// tools, then the person's messages, what the engine added, the web searches and the subagents. A tool's figure counts every later
  /// request that read its results again, which is why a screenshot early in a long conversation
  /// can outweigh a hundred commands — and why it is the figure worth showing.
  static func spending(_ estimate: CostBreakdown) -> [String] {
    /// A figure that left out a model with no price is a floor, and one that is nothing but such a
    /// model is not a figure at all.
    func dollars(_ usd: Double, unpriced: Bool = false) -> String {
      if unpriced, usd < 0.01 { return "unpriced" }
      return (unpriced ? "~" : "") + (usd < 0.01 ? "<$0.01" : String(format: "$%.2f", usd))
    }
    func short(_ tokens: Double) -> String {
      switch tokens {
      case 1_000_000...: return String(format: "%.1fM", tokens / 1_000_000)
      case 1_000...: return String(format: "%.0fK", tokens / 1_000)
      default: return String(format: "%.0f", tokens)
      }
    }
    func detail(_ cost: ToolCost) -> String {
      var parts: [String] = []
      if cost.calls > 0 { parts.append(cost.calls == 1 ? "1 call" : "\(cost.calls) calls") }
      if cost.input >= 1 { parts.append("\(short(cost.input)) in") }
      if cost.output >= 1 { parts.append("\(short(cost.output)) out") }
      if cost.images > 0 { parts.append(cost.images == 1 ? "1 image" : "\(cost.images) images") }
      return "  " + parts.joined(separator: " · ")
    }
    /// The tool's own name, without the `mcp__<server>__` an MCP tool is spelled with.
    func label(_ tool: String) -> String {
      if tool.isEmpty { return "Unknown tool" }
      guard tool.hasPrefix("mcp__"), let last = tool.components(separatedBy: "__").last,
        !last.isEmpty
      else { return tool }
      return last
    }

    var lines: [String] = []
    let tools = estimate.byTool.filter { !$0.value.isEmpty }.sorted { $0.value.usd > $1.value.usd }
    let shown = 6
    if !tools.isEmpty || !estimate.messages.isEmpty || !estimate.context.isEmpty {
      lines.append("By tool, with later re-reads")
      for (tool, cost) in tools.prefix(shown) {
        lines += [
          "  \(label(tool)) \(dollars(cost.usd, unpriced: cost.unpriced))", "  " + detail(cost),
        ]
      }
      let rest = tools.dropFirst(shown)
      if !rest.isEmpty {
        lines.append(
          "  \(rest.count) other tools "
            + dollars(
              rest.reduce(0) { $0 + $1.value.usd }, unpriced: rest.contains { $0.value.unpriced }))
      }
      if !estimate.messages.isEmpty {
        lines += [
          "  Your messages \(dollars(estimate.messages.usd, unpriced: estimate.messages.unpriced))",
          "  " + detail(estimate.messages),
        ]
      }
      if !estimate.context.isEmpty {
        lines += [
          "  Added context \(dollars(estimate.context.usd, unpriced: estimate.context.unpriced))",
          "  " + detail(estimate.context),
        ]
      }
    }
    if estimate.webSearches > 0 {
      let searches = estimate.webSearches
      lines.append(
        "\(searches == 1 ? "1 web search" : "\(searches) web searches") "
          + dollars(Double(searches) * Pricing.webSearch))
    }
    if estimate.subagents > 0 {
      let count = estimate.subagents
      lines.append(
        "\(count == 1 ? "1 subagent" : "\(count) subagents") "
          + dollars(estimate.subagentsUSD, unpriced: estimate.subagentsApproximate))
    }
    return lines
  }

  private static let tokenFormatter: NumberFormatter = {
    let formatter = NumberFormatter()
    formatter.numberStyle = .decimal
    return formatter
  }()

  /// The token breakdown behind the cost, for the header label's tooltip: a block per model that
  /// produced tokens (heaviest first) — a header line naming the model, then the four counts
  /// stacked under it — and a Total block below when more than one model contributed (with a single
  /// model its own block already is the total, but it still carries its name: which model burned
  /// the tokens is half of what the tooltip answers). The counts stack vertically rather than
  /// sitting on one line so a wide figure (thousands separators, cache reads in the millions) never
  /// overflows the tooltip's max width and wraps mid-line. Nil (no tooltip) when there is nothing
  /// to show. `byModel` is keyed by the resolved id the transcript records; `models` maps those
  /// back to the roster's display names when the session has connected.
  private static func costTooltip(
    byModel: [String: TokenTotals],
    total: TokenTotals,
    models: [AgentModel]
  ) -> String? {
    guard !total.isEmpty else { return nil }
    func block(_ header: String?, _ t: TokenTotals) -> [String] {
      let indent = header == nil ? "" : "  "
      return (header.map { [$0] } ?? [])
        + [
          "\(indent)Input \(tokens(t.input))",
          "\(indent)Output \(tokens(t.output))",
          "\(indent)Cache read \(tokens(t.cacheRead))",
          "\(indent)Cache write \(tokens(t.cacheWrite))",
        ]
    }
    func name(for id: String) -> String {
      if id.isEmpty { return "Unknown model" }
      // `matches` tolerates the `[1m]` suffix the roster's resolvedModel carries but the
      // transcript id does not — otherwise every priced line fell through to the raw-id fallback.
      if let match = models.first(where: { $0.matches(id) }) {
        return match.displayName
      }
      // No roster match (a detached session, or a model the engine never advertised): the raw id,
      // minus the noisy vendor prefix and any `[1m]` suffix.
      let bare = AgentModel.withoutContextSuffix(id)
      return bare.hasPrefix("claude-") ? String(bare.dropFirst("claude-".count)) : bare
    }
    let priced =
      byModel.filter { !$0.value.isEmpty }
      .sorted { $0.value.total > $1.value.total }
    // No per-model split (an old transcript parsed before models were recorded): the bare totals.
    guard !priced.isEmpty else { return block(nil, total).joined(separator: "\n") }
    var lines = priced.flatMap { block(name(for: $0.key), $0.value) }
    // A lone model's block already is the total, so no Total repeats it.
    if priced.count > 1 { lines += block("Total", total) }
    return lines.joined(separator: "\n")
  }

  func reload() {
    loadViewIfNeeded()

    // Where the question's Other row stood: whether it held the keyboard, and where its caret
    // was. The card about to be built is a different object showing the same question, so this
    // is what lets a rebuild land under someone mid-word without them noticing.
    let questionFocus = cards.compactMap { ($0 as? QuestionCard)?.otherFocus }.first
    // The band's card stays where it is across a reload — taking it out would take the keyboard
    // from a control in it — and is only reseated; the rest are built afresh.
    NSLayoutConstraint.deactivate(cardPlacement)
    cardPlacement = []
    for card in cards where card !== modBandCardView { card.removeFromSuperview() }
    cards = []
    emptyState?.removeFromSuperview()
    emptyState = nil
    inputTopConstraint.isActive = true

    if let sideChat {
      // Nothing to choose and no card to show: a side chat asks no one anything (its approvals
      // are refused, `AgentSession`), so the conversation and the composer are the whole of it.
      attach(sideChat)
      input.isEnabled = !sideChat.hasSideChatEnded
      input.commands = []
      titleLabel.stringValue = sideChat.title.map { "Side chat — \($0)" } ?? "Side chat"
      applyUsage(sideChat)
      refreshComposerAccessories()
      return
    }

    guard let workspace, let worktreeID = workspace.selectedWorktreeID,
      workspace.worktree(id: worktreeID) != nil
    else {
      dropModBandCard()
      attach(nil)
      applyUsage(nil)
      scrollView.isHidden = true
      bottomArea.isHidden = true
      // Open Recent beside the panel: an empty window is where the list is worth most, since
      // what it offers is exactly what this window has not got.
      let recent = RecentRepositoriesMenu(title: "Open Recent")
      recent.pullDownTitle = "Open Recent"
      let empty = EmptyStateView(
        symbol: "square.stack.3d.up",
        title: "No repositories yet",
        message: "Add a repository to start running agents in its worktrees.",
        actionTitle: "Open Repository…",
        action: #selector(WorkspaceWindowController.openRepository(_:)),
        secondary: recent)
      empty.translatesAutoresizingMaskIntoConstraints = false
      body.addSubview(empty)
      empty.pin(to: body)
      emptyState = empty
      return
    }

    scrollView.isHidden = false
    bottomArea.isHidden = false

    attach(workspace.selectedSession)
    // A held session is viewable but not sendable — another process owns its engine, so a send
    // would only be refused. Disable the field (the row is still selectable for reading/searching).
    input.isEnabled = attached?.canStart == true && attached?.isHeldElsewhere != true
    if let session = attached, session.engine == .codex {
      input.commands = CommandCompletion.codex(for: session)
    } else {
      input.commands = (attached?.availableCommands ?? []) + CommandCompletion.intercepted
    }
    titleLabel.stringValue =
      attached?.title
      ?? (workspace.selectedSession == nil
        ? workspace.worktree(id: worktreeID)?.displayName ?? "" : "New session")
    // The title is the conversation's on either agent — the rail's logo says whose it is — and
    // why the composer is off, when it is, rides on the title rather than replacing it.
    titleLabel.toolTip = attached.flatMap { session in
      session.isHeldElsewhere
        ? "Open in another process"
        : session.canStart ? nil : session.lifecycleUnavailableReason
    }
    applyUsage(attached)
    refreshComposerAccessories()

    // Only the session on screen, since the cards sit above its own composer. Decisions
    // waiting in other sessions show as a badge in the rail.
    guard let session = attached else {
      dropModBandCard()
      return
    }
    if session.hasOpenTasks {
      cards.append(
        TaskCard(tasks: workspace.cardTasks(of: session), expanded: session.tasksExpanded) {
          [weak self, weak session]
          in
          session?.tasksExpanded.toggle()
          self?.reload()
        })
    }
    // What the session's mods draw above the prompt, then their status lines — under the task
    // list and above a decision, which stays nearest the field.
    syncBandColumns(session)
    if let band = modBandCard(for: session) { cards.append(band) }
    if let grant = session.pendingGrant {
      cards.append(
        GrantCard(grant: grant) { [weak session] level in session?.resolveGrant(level) })
    } else if let question = session.pendingQuestion {
      cards.append(
        QuestionCard(
          question: question,
          onAnswer: { [weak session] answer in session?.answerQuestion(answer) },
          onToggleOption: { [weak session] index in session?.toggleQuestionOption(index) },
          onTogglePreview: { [weak session] index in session?.toggleQuestionPreview(index) },
          onOther: { [weak session] text in session?.setQuestionOther(text) },
          onEscape: { [weak self] in
            self?.view.window?.makeFirstResponder(self?.input.focusTarget)
          }))
    } else if let approval = session.pendingApproval {
      cards.append(
        ApprovalCard(approval: approval) { [weak session] allow in
          session?.resolveApproval(allow: allow)
        })
    } else if let next = session.nextStep {
      // The last turn's next step, nearest the field like a decision — it is one, when blocked.
      cards.append(
        NextStepCard(wrapUp: next) { [weak self, weak session] action in
          guard let session else { return }
          session.takeNextStep(action) {
            guard let workspace = self?.workspace,
              workspace.setArchived(true, for: [session])
            else { return }
            self?.onArchived?()
          }
        })
    }
    guard !cards.isEmpty else { return }

    // The stack hangs off the top of the composer area and the queued card hangs off the last
    // of it, so however many cards are up they read as one column above the field.
    inputTopConstraint.isActive = false
    var above = bottomArea.topAnchor
    var gap: CGFloat = 10
    for card in cards {
      card.translatesAutoresizingMaskIntoConstraints = false
      if card.superview !== bottomArea { bottomArea.addSubview(card) }
      let seat = [
        card.leadingAnchor.constraint(equalTo: bottomArea.leadingAnchor, constant: 12),
        card.trailingAnchor.constraint(equalTo: bottomArea.trailingAnchor, constant: -12),
        card.topAnchor.constraint(equalTo: above, constant: gap),
      ]
      NSLayoutConstraint.activate(seat)
      cardPlacement += seat
      above = card.bottomAnchor
      gap = 8
    }
    let queued = queuedCard.topAnchor.constraint(equalTo: above, constant: 8)
    queued.isActive = true
    cardPlacement.append(queued)

    // The keyboard goes to the question, and it goes there once: a card that has just landed
    // claims it, and every rebuild after that only puts back what the card it replaced had. A
    // question answered leaves the id behind it, so the next one claims the focus afresh.
    if let card = cards.compactMap({ $0 as? QuestionCard }).first,
      let question = session.pendingQuestion
    {
      if focusedQuestionID != question.requestID {
        focusedQuestionID = question.requestID
        card.focusOther()
      } else if let selection = questionFocus {
        card.focusOther(selecting: selection)
      }
    }
  }

  /// Mirror the attached session's model, mode and queue into the composer controls. Called
  /// from `reload`, which runs on every state change, so the queue and a live mode switch both
  /// stay in step without their own observers.
  private func refreshComposerAccessories() {
    let session = attached
    // A held session cannot be started, so the launch-time pickers have nothing to act on — an
    // effort change would try to respawn an engine we are not allowed to spawn.
    let adjustable = session?.canStart == true && session?.isHeldElsewhere != true
    modelPicker.isEnabled = adjustable
    // Codex's sandbox included: a change mid-turn applies from the next turn, as an effort
    // change does.
    modePicker.isEnabled = adjustable
    effortPicker.isEnabled = adjustable

    // The in-field stop shows for the whole turn — interrupt is meaningful throughout. The
    // thinking pill marks only the genuinely-working slice: `.running` excludes idle and the
    // fresh-but-unprompted session, and it is not the needs-you state (an approval card is up
    // then, not thinking).
    input.isRunning = session?.isTurnActive == true
    let thinking = session?.isTurnActive == true && session?.state == .running
    thinkingPill.isHidden = !thinking
    thinkingDot.setThinkingPulse(thinking)
    // The jump pill shares the bottom-centre spot; hop it above the thinking pill while that
    // is up. Deactivate both first — setting the new one active before the old is released
    // would leave the pair momentarily in conflict.
    jumpAtBottom.isActive = false
    jumpAbovePill.isActive = false
    (thinking ? jumpAbovePill : jumpAtBottom).isActive = true
    // Deepen the foot strip while the pill shows, so it floats below the last line instead of
    // over it. Only nudge the scroll when the reader is already pinned to the bottom — the
    // pill must never yank someone who is scrolled up reading.
    let reserved: CGFloat = thinking ? 38 : 10
    if scrollView.contentInsets.bottom != reserved {
      let wasPinned = isTranscriptPinnedToBottom
      scrollView.contentInsets = NSEdgeInsets(top: 0, left: 0, bottom: reserved, right: 0)
      if thinking, wasPinned { scrollTranscriptToBottom() }
    }

    // The engine roster if this session has connected, else the fallback aliases. Rebuild the
    // popup items only when the set changes, so an unrelated reload does not disturb it.
    let roster = session?.availableModels ?? []
    // The engine's own label, verbatim: it is the one party that knows whether this account needs
    // "Fable 5" to tell two Fables apart or just "Fable".
    let choices: [(title: String, id: String)]
    if session?.engine == .codex {
      // The configured provider can use a model outside the advertised list.
      let current = session?.currentModel ?? "default"
      let advertised = roster.map { (title: $0.displayName, id: $0.value) }
      choices =
        advertised.contains(where: { $0.id == current })
        ? advertised
        : [(current == "default" ? "Codex default" : current, current)] + advertised
    } else {
      choices =
        roster.isEmpty ? fallbackModels : roster.map { (title: $0.displayName, id: $0.value) }
    }
    if choices.map(\.id) != modelChoices.map(\.id)
      || choices.map(\.title) != modelChoices.map(\.title)
    {
      modelChoices = choices
      modelPicker.setTitles(
        choices.map(\.title), defaultAt: choices.firstIndex(where: { $0.id == "default" }) ?? 0)
    }
    if let session {
      // Codex uses the next turn's model id. Claude's resolved id can
      // instead name a roster alias, including a context-window suffix.
      let selectedModelID: String = {
        if session.engine == .codex { return session.currentModel }
        if let reported = session.reportedModel,
          let match = session.availableModels.first(where: { $0.matches(reported) })
        {
          return match.value
        }
        return session.model
      }()
      if let index = modelChoices.firstIndex(where: { $0.id == selectedModelID }) {
        modelPicker.select(index)
      }
      if session.engine == .codex {
        modePicker.select(CodexSandbox.allCases.firstIndex(of: session.codexSandbox) ?? 0)
      } else if let index = PermissionMode.allCases.firstIndex(of: session.permissionMode) {
        modePicker.select(index)
      }
      effortPicker.setTitles(efforts.map(\.title), defaultAt: 0)
      if let index = efforts.firstIndex(where: { $0.id == session.effort }) {
        effortPicker.select(index)
      }
    }
    refreshRemoteControl(session)

    for view in queuedStack.arrangedSubviews { view.removeFromSuperview() }
    let queued = session?.queuedMessages ?? []
    for (index, message) in queued.enumerated() {
      let row = queuedRow(index: index, message: message)
      queuedStack.addArrangedSubview(row)
      // Activate the width match only once the row shares an ancestor with the stack,
      // i.e. after it is added — activating it inside queuedRow throws (no common ancestor).
      row.widthAnchor.constraint(equalTo: queuedStack.widthAnchor).isActive = true
    }
    queuedCard.isHidden = queued.isEmpty
    queuedCardTopInset.constant = queued.isEmpty ? 0 : queuedCardPadding
    queuedCardBottomInset.constant = queued.isEmpty ? 0 : -queuedCardPadding

  }

  /// Mirror the session's bridge into the header's antenna.
  private func refreshRemoteControl(_ session: AgentSession?) {
    modePicker.isHidden = sideChat != nil
    effortPicker.isHidden = sideChat != nil || efforts.count <= 1
    let display = RemoteControlDisplay(session: session)
    remoteToggle.isHidden = !display.isShown || sideChat != nil
    remoteToggle.isEnabled = display.isEnabled
    remoteToggle.setOn(display.isOn)
    remoteToggle.toolTip = display.toolTip

    // The pill is the way *out* — the header's antenna says whether the bridge is up, this says
    // where it goes — so it shows only while there is somewhere to go, and it is a link rather
    // than a second switch. Nothing while off, which is what keeps the composer's stack for what
    // is actually waiting on you.
    // The address is not spelled anywhere on the header — a URL has no business in a strip of
    // one-word controls — so it lives behind the hover, as a code a phone can read. The panel is
    // dropped whenever there is nothing to show, which also closes it on a bridge going down
    // under the pointer.
    remoteQRURL = display.url
    if display.url == nil { closeRemoteQR() }
  }

  /// Show the address as a code beside the antenna.
  ///
  /// `.applicationDefined`, so the hover is the only thing that opens or closes it. Scanning it
  /// means picking up a phone while the pointer sits where it was left — which keeps the panel up
  /// on its own — and any other behaviour would let a stray click take the code away mid-scan.
  private func openRemoteQR() {
    guard let url = remoteQRURL, remoteQRPopover == nil, !remoteToggle.isHidden else { return }
    let popover = NSPopover()
    popover.behavior = .applicationDefined
    popover.contentViewController = NSViewController()
    popover.contentViewController?.view = RemoteControlQRView(
      url: url, account: attached?.accountEmail)
    popover.show(relativeTo: remoteToggle.bounds, of: remoteToggle, preferredEdge: .maxY)
    remoteQRPopover = popover
  }

  private func closeRemoteQR() {
    remoteQRPopover?.close()
    remoteQRPopover = nil
  }

  /// One held type-ahead line: its text, then send-now / edit / delete. The buttons carry their
  /// index in `tag`; the rows are rebuilt on every queue change, so the tags never go stale.
  private func queuedRow(index: Int, message: QueuedMessage) -> NSView {
    let prefix = message.requiresExplicitSend ? "Held · " : "⤷ "
    let label = NSTextField(labelWithString: prefix + queuedSummary(message))
    if message.requiresExplicitSend {
      label.toolTip = "Review this message and send it when ready. It will not send automatically."
    }
    label.font = .systemFont(ofSize: 13)
    label.textColor = .secondaryLabelColor
    label.lineBreakMode = .byTruncatingTail
    label.maximumNumberOfLines = 1
    // The label yields, so a long line truncates and the buttons keep their place.
    label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    label.setContentHuggingPriority(.defaultLow, for: .horizontal)

    // While a card waits the press is not a steer but a redirect: it drops the decision and
    // cuts the turn, so it says so.
    let deciding =
      attached?.pendingApproval != nil || attached?.pendingQuestion != nil
      || attached?.pendingGrant != nil
    let send = queueButton(
      "paperplane.fill",
      tip: deciding
        ? "Skip the decision and send this instead"
        : attached?.engine == .codex && attached?.isTurnActive == true
          ? "Add to the current Codex turn" : "Send now",
      action: #selector(queuedSendNow(_:)), index: index)
    send.isEnabled =
      attached?.canStart == true && attached?.state != .signedOut
      && attached?.hasSideChatEnded != true
    let edit = queueButton(
      "pencil", tip: "Edit",
      action: #selector(queuedEdit(_:)), index: index)
    let delete = queueButton(
      "xmark", tip: "Delete",
      action: #selector(queuedDelete(_:)), index: index)

    let row = NSStackView(views: [label, send, edit, delete])
    row.orientation = .horizontal
    row.alignment = .centerY
    row.spacing = 2
    // The label absorbs the slack (it already hugs loosely), so the three buttons sit flush
    // against the trailing edge whatever the line's length — a fixed control cluster the eye
    // can go straight to, rather than trailing off wherever the text happens to end.
    row.distribution = .fill
    return row
  }

  /// A queued line as one line of text. Attachments are counted rather than named — the paths
  /// are long and the chips already showed what they are — and a message that is nothing but a
  /// pasted screenshot reads as its count instead of as an empty row.
  private func queuedSummary(_ message: QueuedMessage) -> String {
    let line = message.text.replacingOccurrences(of: "\n", with: " ")
    guard !message.attachments.isEmpty else { return line }
    let count = "\(message.attachments.count) attached"
    return line.isEmpty ? count : "\(line)  (\(count))"
  }

  private func queueButton(_ symbol: String, tip: String, action: Selector, index: Int) -> NSButton
  {
    let button = NSButton()
    button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: tip)
    button.symbolConfiguration = .init(pointSize: 10, weight: .regular)
    button.imagePosition = .imageOnly
    button.isBordered = false
    button.setButtonType(.momentaryChange)
    button.contentTintColor = .secondaryLabelColor
    button.target = self
    button.action = action
    button.tag = index
    button.toolTip = tip
    button.setContentHuggingPriority(.required, for: .horizontal)
    return button
  }

  @objc private func queuedSendNow(_ sender: NSButton) { attached?.sendQueuedNow(at: sender.tag) }
  @objc private func queuedDelete(_ sender: NSButton) { attached?.removeQueued(at: sender.tag) }

  @objc private func queuedEdit(_ sender: NSButton) {
    guard let message = attached?.takeQueued(at: sender.tag) else { return }
    // Reopen it in the composer, appending if something is already half-typed there. Its
    // attachments come back as chips, so re-sending the line sends what it was queued with.
    let text = message.text
    input.stringValue = input.stringValue.isEmpty ? text : input.stringValue + "\n" + text
    input.attach(message.attachments.map(\.path))
    attached?.draft = input.stringValue  // the setter is programmatic, so mirror by hand
    // takeQueued already invalidated — but that fired *before* this draft change, and a
    // programmatic set does not run `onChange`. Without invalidating again the reopened text
    // saves stale, and the queued line it came from is already gone: quit here and it is lost.
    view.window?.invalidateRestorableState()
    view.window?.makeFirstResponder(input.focusTarget)
  }

  /// A local action is only a complete command typed in this composer. Keep attachments,
  /// ordinary paths and messages from other callers on their usual path.
  private func codexCommand(in text: String) -> (() -> Void)? {
    guard let session = attached, session.engine == .codex, !session.isSideChat, text.hasPrefix("/")
    else { return nil }
    let parts = text.dropFirst().split(maxSplits: 1, whereSeparator: \.isWhitespace)
    guard let name = parts.first, text.hasPrefix("/" + name),
      let command = CodexCommand(rawValue: String(name)),
      parts.count == 1 || command == .rename
    else { return nil }
    if command == .login || command == .logout || command == .btw { return nil }
    let argument = parts.dropFirst().first.map(String.init) ?? ""
    return { [weak self, weak session] in
      guard let self, let session, session === self.attached else { return }
      guard command.available(in: session) else {
        return session.note("/\(name) is unavailable in this session right now.")
      }
      switch command {
      case .model: self.modelPicker.performClick(nil)
      case .effort: self.effortPicker.performClick(nil)
      case .permissions: self.modePicker.performClick(nil)
      case .new: self.onNewCodexSession?()
      case .compact: session.compactCodex()
      case .clear: session.clearCodexConversation()
      case .fork:
        if let anchor = session.lastRecordUUID {
          self.onForkSession?(
            session, anchor, NSRange(location: session.transcript.length, length: 0))
        }
      case .rename:
        guard !argument.isEmpty else { return session.note("Usage: /rename <name>") }
        session.rename(to: argument) { [weak session] taken in
          if !taken { session?.note("Codex could not rename this thread.") }
        }
      case .status:
        var lines = [
          "Codex", session.currentModel, session.effort,
          session.codexSandbox.label,
        ]
        if let id = session.nativeID { lines.append(id) }
        session.note(lines.joined(separator: " · "))
      case .skills: self.input.browseSkills()
      case .login, .logout, .btw: break
      }
    }
  }

  private func selectModel(_ index: Int) {
    guard let session = attached, modelChoices.indices.contains(index) else { return }
    session.setModel(modelChoices[index].id)
  }

  private func selectMode(_ index: Int) {
    if let session = attached, session.engine == .codex {
      // Taken mid-turn too; it applies from the next turn (`AgentSession.codexTurnSandbox`).
      guard CodexSandbox.allCases.indices.contains(index) else { return }
      session.codexSandbox = CodexSandbox.allCases[index]
      return
    }
    let cases = PermissionMode.allCases
    guard let session = attached, cases.indices.contains(index) else { return }
    session.setPermissionMode(cases[index])
    // Persist the choice: encodeState reads it back off the live session at save time.
    view.window?.invalidateRestorableState()
  }

  private func selectEffort(_ index: Int) {
    guard let session = attached, efforts.indices.contains(index) else { return }
    session.setEffort(efforts[index].id)
    view.window?.invalidateRestorableState()
  }

}

/// What the header's antenna shows for a session — pulled out of the column so the decisions can
/// be read (and tested) without standing a view up, the whole of it being about the session rather
/// than about layout.
///
/// Two questions, and they are not the same one. **Whether to show it** is whether this install
/// offers the bridge at all — a fact the window carries across from the first engine that answered,
/// the way the slash command list travels, so a conversation that has not started still says the
/// feature exists. It was tied to *this* session's engine at first, which meant the antenna was
/// invisible on every detached row and the feature could not be found without already knowing it
/// was there. **Whether it can be pressed** is whether an engine of this session's own is up,
/// because the bridge is the engine's to hold and there is nothing to queue an intent against —
/// disabled rather than hidden, which is what the model and mode pickers beside it already do for
/// a held session.
struct RemoteControlDisplay {
  let isShown: Bool
  let isEnabled: Bool
  /// `connecting` reads as on, so the antenna does not flick back for the beat between the
  /// request being answered and the bridge arriving.
  let isOn: Bool
  let toolTip: String?
  /// The pill's text, and nil for no pill at all. Present only where there is somewhere to go:
  /// the bridge up and an address to reach it at.
  let url: URL?

  init(session: AgentSession?) {
    self.init(
      availability: session?.remoteControl, bridge: session?.bridgeState ?? .off,
      hasLiveEngine: session?.hasLiveEngine ?? false, isHeld: session?.isHeldElsewhere == true,
      isAsking: session?.isSettingRemoteControl ?? false, url: session?.remoteControlURL)
  }

  /// The decision on its own facts, which is also how it is read in tests — standing a session up
  /// with a live engine behind it would mean spawning `claude` to check a tooltip.
  init(
    availability: ClaudeRemoteControl?, bridge: ClaudeBridgeState, hasLiveEngine: Bool,
    isHeld: Bool, isAsking: Bool, url: URL? = nil
  ) {
    // An address exists only while the bridge is actually up, which is the whole condition for
    // the hover having anything to show.
    self.url = bridge == .connected ? url : nil
    // `connecting` counts as on and says nothing extra. The engine's own `ready` lands within a
    // beat of the request, so a word for the gap would be a flicker naming a state nobody can act
    // on — and the antenna lighting up is already the whole of what there is to report.
    isOn = bridge.isOn
    guard let availability, availability.isAvailable else {
      isShown = false
      isEnabled = false
      toolTip = nil
      return
    }
    isShown = true
    // A held session is somebody else's engine to speak to, a request in flight owns the control
    // until it is answered, and a session with no engine has nobody to ask.
    isEnabled = hasLiveEngine && !isHeld && !isAsking
    guard hasLiveEngine else {
      toolTip =
        "Remote Control reaches this conversation from claude.ai/code and the Claude app. "
        + "Send a message to start the session first — the bridge is the running engine's."
      return
    }
    switch bridge {
    case .connected:
      toolTip =
        "Remote Control is on — this conversation is reachable from claude.ai/code and the "
        + "Claude app. The session keeps running here."
    case .connecting:
      toolTip = "Connecting to Remote Control…"
    case .failed(let detail):
      toolTip = "Remote Control failed" + (detail.map { ": \($0)" } ?? ".")
    case .off:
      // The disclosure the engine asks a host to show. The standing answer is on, but it came
      // from a policy or a rollout rather than from this person, so hukan says so rather than
      // acting on it — which is the same split `startsOnItsOwn` makes at start.
      toolTip =
        availability.autoEnable && availability.autoOnByDefault
        ? "Remote Control is on by default for your organization. Turn it on to reach this "
          + "conversation from claude.ai/code and the Claude app."
        : "Turn on to reach this conversation from claude.ai/code and the Claude app. The "
          + "conversation travels via Anthropic's servers."
    }
  }
}

/// What a token in the transcript names on disk, if anything.
///
/// The token is what a double-click selects, so a path arrives with the `:120` an agent hands a
/// file and its line in; the line is dropped, a tab having no way to be opened at one. A token
/// the disk does not answer for names nothing — the file an old turn mentioned and a later one
/// deleted, or a word that only looks like a path. A directory is answered too, and the menu
/// offers it only to the Finder.
enum TranscriptPath {
  static func file(named token: String, relativeTo root: URL?) -> URL? {
    var path = token
    if let colon = path.lastIndex(of: ":"),
      path[path.index(after: colon)...].allSatisfy(\.isNumber),
      path.index(after: colon) < path.endIndex
    {
      path = String(path[..<colon])
    }
    guard !path.isEmpty, !path.contains("://") else { return nil }
    let url: URL
    if path.hasPrefix("/") {
      url = URL(fileURLWithPath: path)
    } else if path == "~" || path.hasPrefix("~/") {
      url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
    } else if let root {
      url = root.appendingPathComponent(path)
    } else {
      return nil
    }
    let standardized = url.standardizedFileURL
    var isDirectory: ObjCBool = false
    guard FileManager.default.fileExists(atPath: standardized.path, isDirectory: &isDirectory)
    else { return nil }
    return URL(fileURLWithPath: standardized.path, isDirectory: isDirectory.boolValue)
  }
}
