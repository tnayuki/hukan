import AppKit
import UniformTypeIdentifiers

/// The editor's text view. An `NSTextView`, where the transcript is `ReadingView` — a
/// view of its own over TextKit 2 stacks, with a selection, a find client and a fold toggle of
/// its own. None of that means anything to a source file, which is edited, and so wants exactly
/// what `NSTextView` is; only `WordSelectingTextView` is shared, which is what `EditorTextView`
/// is built on. A fragment subclass widening every line's rendering surface to the
/// column's full width — which here, where nothing wraps, is the width of the longest line in
/// the file. Ten lines of duplicated AppKit boilerplate is the cheaper side of the trade.
///
/// It never wraps: a gutter bar or number maps to exactly one file line, and wrapping would
/// split that line across rows. Long lines scroll sideways, and wrapped reading stays the
/// transcript's, for prose — which is what `EditorScrollView` is for.
func makeEditorTextView() -> (NSScrollView, NSTextView) {
  let textView = EditorTextView(usingTextLayoutManager: true)
  let scrollView = EditorScrollView()
  scrollView.documentView = textView
  textView.minSize = .zero
  textView.maxSize = NSSize(
    width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
  textView.isVerticallyResizable = true
  textView.isHorizontallyResizable = true
  textView.autoresizingMask = []
  textView.textContainer?.widthTracksTextView = false
  textView.textContainer?.size = NSSize(
    width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
  // Every paragraph is laid out as an `EmphasisFragment`, the one place a bold or an italic can
  // be drawn without touching the font (see `SyntaxHighlighting`). The layout manager holds its
  // delegate weakly, so the table lives as long as the view does, associated with it.
  let emphasis = EmphasisTable()
  objc_setAssociatedObject(textView, &emphasisTableKey, emphasis, .OBJC_ASSOCIATION_RETAIN)
  textView.textLayoutManager?.delegate = emphasis
  // Nothing is open yet; the load path turns editing on once a file's text has landed, and off
  // again while the next one is being read.
  textView.isEditable = false
  textView.isSelectable = true
  textView.drawsBackground = false
  // Narrower on the leading edge than the transcript's 14: that one is prose with nothing to
  // its left, so it needs the whole inset to keep off the window's edge, while here the gutter
  // already sits there with a padding of its own. Stacked, the two put 18pt of nothing between
  // a change bar and the line it marks.
  textView.textContainerInset = NSSize(width: 4, height: 12)
  scrollView.drawsBackground = false
  scrollView.hasVerticalScroller = true
  scrollView.hasHorizontalScroller = true
  return (scrollView, textView)
}

private nonisolated(unsafe) var emphasisTableKey = 0

/// The source pane's text view: `WordSelectingTextView`'s reading of a double-click, and an undo
/// stack belonging to the file rather than to the window (see `UndoStackOwner`).
///
/// The stack is answered here rather than only through the window, so an edit registers against
/// the file whether or not the pane holds the focus at the time — a drop, a scripted `edit`, or a
/// rename arriving while the panel is focused all reach the buffer, and each of them belongs to
/// the file's own ⌘Z.
final class EditorTextView: WordSelectingTextView, UndoStackOwner {
  let ownUndoManager = UndoManager()
  /// True while the session owning this desk is being deleted: the text stays selectable and
  /// savable, but takes no edit — typed, undone or redone — that would go with the desk unasked.
  /// The undo history is only out of reach meanwhile, so a delete that fails gives it back.
  var isEditingHeld: () -> Bool = { false }
  override var undoManager: UndoManager? { isEditingHeld() ? nil : ownUndoManager }

  override func shouldChangeText(in range: NSRange, replacementString string: String?) -> Bool {
    guard !isEditingHeld() else {
      NSSound.beep()
      return false
    }
    return super.shouldChangeText(in: range, replacementString: string)
  }

  /// The find bar's Replace All comes this way, past the single-range check.
  override func shouldChangeText(
    inRanges affectedRanges: [NSValue], replacementStrings: [String]?
  ) -> Bool {
    guard !isEditingHeld() else {
      NSSound.beep()
      return false
    }
    return super.shouldChangeText(inRanges: affectedRanges, replacementStrings: replacementStrings)
  }
}

// MARK: - Right: files (the editable source)

final class FileContentViewController: NSViewController {
  private let scrollView: NSScrollView
  private let textView: NSTextView
  /// The other half of the pane, for a file whose content is pixels. Held rather than built on
  /// demand because a tab is a file and a file does not change kind — except by a rename, which
  /// re-reads and may cross between the two.
  private let imagePane = ImagePane()
  /// Which half is in front. The pane is one tab either way: a buffer is `(Worktree, relative
  /// path)` whatever the bytes are, so an image is not a second kind of tab, it is this pane
  /// answering differently.
  private var showsImage = false {
    didSet {
      guard showsImage != oldValue, isViewLoaded else { return }
      scrollView.isHidden = showsImage
      imagePane.isHidden = !showsImage
    }
  }
  /// A Markdown file's preview: the same file read through the transcript's renderer instead of
  /// edited. Fixed for the pane's life, the way a tab's kind is — a tab is the source or the
  /// preview, and opening the other is opening the other tab. Built only for a preview, which
  /// then never builds a gutter, a highlighter or a git base: there is nothing here to number,
  /// colour or diff.
  let isRendered: Bool
  private var reading: (scrollView: NSScrollView, view: ReadingView)?
  /// Where a link in the preview goes, decided by whoever holds the desk — a relative path is a
  /// file of this worktree, an address is a web tab.
  var onOpenURL: ((URL) -> Void)?
  /// Fired on every change to the buffer, with its text, so a preview of the same file can follow
  /// what is being typed rather than what was last saved.
  var onTextChanged: ((String) -> Void)?
  private var gutter: EditorGutter?
  /// The open file's syntax highlighter, held for exactly as long as the file is showing —
  /// nil when no vendored grammar covers it, and the text renders plain.
  private var highlighter: SyntaxHighlighter?
  private var worktree: Worktree?
  private var path: String?
  /// What the gutter diffs the buffer against — the file at HEAD and in the index. Read when
  /// the file opens and again whenever git moves under it, so an edit re-diffs two strings in
  /// process instead of re-opening the repository on every keystroke.
  private var fileBase = Git.FileBase()
  /// Coalesces the re-diff a burst of typing would otherwise ask for.
  private var pendingDiff: DispatchWorkItem?
  /// The open file's bare name, for the one place it is still spoken aloud: the alert that asks
  /// about an unsaved edit. The pane itself never names the file — the tab does (see `loadView`).
  private var baseFileName = ""
  /// What the file holds on disk, as the buffer last agreed with it — set when the text is read
  /// and again when it is written. It is what `isDirty` is decided against, and holding it is
  /// what the answer costs: one more copy of the text per open file, beside the two `fileBase`
  /// already keeps.
  private var savedText = ""
  /// True while the buffer says something other than the file does. Guards the on-disk refresh
  /// (an agent editing the same worktree must not clobber an unsaved edit) and gates the save.
  /// The tab wears the dot for it, so every transition — not just the first edit — has to reach
  /// the strip.
  ///
  /// Read off the text rather than latched by the first keystroke, because a buffer walks back:
  /// undo takes an edit off again, and a latch left the tab offering to save a file with nothing
  /// left to write — and the window's closing question asking about it. Typing a deletion back
  /// by hand ends the same way, and answers the same.
  private var isDirty = false {
    didSet {
      guard isDirty != oldValue else { return }
      onDirtyChanged?()
    }
  }
  /// The file moved on disk and this pane has not taken it. Two things note it and neither of
  /// them can read: a pane on a desk nobody is looking at, which must not pay a whole-file parse
  /// for a tab off screen, and one holding an unsaved edit, which must not lose it. `catchUpWith`
  /// is what spends the note — when the desk comes up, and when an undo takes the edit back off —
  /// so the only state it survives in is the one it cannot be spent in: a buffer still dirty.
  /// That is what the tab marks, and what ⌘S asks about.
  private var hasDiskChange = false {
    didSet {
      guard hasDiskChange != oldValue else { return }
      onDiskChangeChanged?()
    }
  }
  /// Set once the current path's text has landed, so a reveal asked for mid-load can wait.
  private var isLoaded = false
  private var pendingReveal: (line: Int, term: String?)?
  /// Fired after a save lands, naming the worktree written to and the path in it, so the column
  /// can re-ask git about that file and its changed state catches up (an FSEvents IgnoreSelf
  /// drops our own write, so nothing else would notice it).
  var onSaved: ((UUID, String) -> Void)?
  /// Fired the moment an untouched file is first edited, so a preview tab can pin itself — you do
  /// not want the tab you just started typing in to be discarded by the next single click.
  var onEdited: (() -> Void)?
  /// Fired on every crossing into and out of unsaved, so the tab can put its dot up and take it
  /// down. Separate from `onEdited` because that one is the pin and fires once; this one has to
  /// catch the save, and the Don't Save that throws the edit away.
  var onDirtyChanged: (() -> Void)?
  /// Fired when the pane learns the file moved under its edit, and when that is resolved, so the
  /// tab can put its mark up beside the dot. A second hook rather than `onDirtyChanged`'s, since
  /// a note landing on a buffer that is already dirty crosses nothing that one reports.
  var onDiskChangeChanged: (() -> Void)?

  init(rendered: Bool = false) {
    (scrollView, textView) = makeEditorTextView()
    isRendered = rendered
    if rendered { reading = makeReadingView() }
    super.init(nibName: nil, bundle: nil)
    reading?.view.onOpenURL = { [weak self] url in
      self?.onOpenURL?(url)
      return true
    }
    textView.allowsUndo = true
    // ⌘F in a file is the text view's own find bar, the way ⌘F in a terminal is SwiftTerm's.
    textView.usesFindBar = true
    textView.isIncrementalSearchingEnabled = true
    // The storage's own edit notification, not `NSText.didChangeNotification`: that one is the
    // *typing* notification and no more — an undo moves the text without posting one, which is
    // how the dot survived a ⌘Z that had already put the file back. Everything that touches the
    // text goes through the storage, hukan's own load included, which is why `savedText` is set
    // before the text it describes (see `render`).
    NotificationCenter.default.addObserver(
      self, selector: #selector(textChanged), name: NSTextStorage.didProcessEditingNotification,
      object: textView.textStorage)
    if !rendered {
      NotificationCenter.default.addObserver(
        self, selector: #selector(textSizeChanged), name: TextSizes.didChange,
        object: TextSizes.Kind.editor.rawValue)
    }
  }

  required init?(coder: NSCoder) { fatalError() }

  /// The pane is the text and nothing else — no header naming the file. The tab above it already
  /// carries that name (and the full path in its tooltip), so a strip of chrome under the strip
  /// was saying it twice, costing 36pt of the file to do so. The one thing the header held that
  /// the tab did not — the unsaved-edit dot — moved onto the tab, where it is beside the ✕ that
  /// would discard it.
  override func loadView() {
    if let reading {
      // No gutter and no image half: a preview is text to read and nothing else.
      let container = NSView()
      reading.scrollView.translatesAutoresizingMaskIntoConstraints = false
      container.addSubview(reading.scrollView)
      _ = reading.scrollView.pin(to: container)
      view = container
      render()
      return
    }
    scrollView.translatesAutoresizingMaskIntoConstraints = false

    let gutter = EditorGutter(scrollView: scrollView, textView: textView)
    gutter.backgroundColor = .windowBackgroundColor
    scrollView.verticalRulerView = gutter
    scrollView.hasVerticalRuler = true
    scrollView.rulersVisible = true
    self.gutter = gutter

    imagePane.translatesAutoresizingMaskIntoConstraints = false
    imagePane.isHidden = true

    let container = NSView()
    container.addSubview(scrollView)
    container.addSubview(imagePane)
    NSLayoutConstraint.activate([
      scrollView.leadingAnchor.constraint(equalTo: container.leadingAnchor),
      scrollView.trailingAnchor.constraint(equalTo: container.trailingAnchor),
      scrollView.topAnchor.constraint(equalTo: container.topAnchor),
      scrollView.bottomAnchor.constraint(equalTo: container.bottomAnchor),
      imagePane.leadingAnchor.constraint(equalTo: container.leadingAnchor),
      imagePane.trailingAnchor.constraint(equalTo: container.trailingAnchor),
      imagePane.topAnchor.constraint(equalTo: container.topAnchor),
      imagePane.bottomAnchor.constraint(equalTo: container.bottomAnchor),
    ])
    view = container
    render()
  }

  /// The open file, so the column can fall back to it when a switch is cancelled.
  var currentPath: String? { path }
  /// Which checkout's file that is — the half of a buffer's identity the path alone does not say.
  var currentWorktreeID: UUID? { worktree?.id }

  /// Before an unsaved edit is lost, ask. Save writes it, Don't Save drops it, Cancel keeps it
  /// and returns false so the caller aborts the move; a no-op returning true when nothing is
  /// dirty. The one modal in the file pane, and only over an otherwise unrecoverable loss.
  func confirmLeavingCurrentFile() -> Bool {
    guard isDirty else { return true }
    let alert = NSAlert()
    alert.messageText = "Save the changes to “\(baseFileName)”?"
    alert.informativeText = "Your edits will be lost if you don’t save them."
    alert.addButton(withTitle: "Save")
    alert.addButton(withTitle: "Cancel").keyEquivalent = "\u{1b}"
    alert.addButton(withTitle: "Don’t Save")
    switch alert.runModal() {
    case .alertFirstButtonReturn:
      save()
      return true
    case .alertThirdButtonReturn:
      isDirty = false
      return true
    default:
      return false
    }
  }

  /// The editor's size moved (⌘+ / ⌘− / ⌘0 on any source tab): every open buffer of a file's
  /// text takes it, the one being typed into included. A note standing in for a file that is not
  /// text is not a buffer and keeps its size (see `SourceRead`). Only the font attribute changes,
  /// so the edit notification that follows carries no characters and `textChanged` lets it pass —
  /// the buffer is no more dirty for being read larger.
  @objc private func textSizeChanged() {
    guard isShowingSource, let storage = textView.textStorage else { return }
    let font = TextSizes.shared.font(.editor)
    textView.typingAttributes[.font] = font
    storage.addAttribute(.font, value: font, range: NSRange(location: 0, length: storage.length))
  }

  /// Characters that land carry the font they were made with, and an undo makes them with the
  /// one they were taken out at — so text replaced before a zoom came back at the old size inside
  /// a buffer at the new one. They are refitted as they land: an attribute fix inside the edit
  /// being processed, which the storage allows and which registers no undo of its own.
  private func fitEditorFont(in storage: NSTextStorage, range: NSRange) {
    let font = TextSizes.shared.font(.editor)
    let range = NSIntersectionRange(range, NSRange(location: 0, length: storage.length))
    guard range.length > 0 else { return }
    storage.enumerateAttribute(.font, in: range) { value, run, _ in
      guard (value as? NSFont) != font else { return }
      storage.addAttribute(.font, value: font, range: run)
    }
  }

  @objc private func textChanged() {
    guard textView.isEditable else { return }
    // An attribute-only edit — the size changing — is not a change to the text.
    guard let storage = textView.textStorage, storage.editedMask.contains(.editedCharacters)
    else { return }
    fitEditorFont(in: storage, range: storage.editedRange)
    // Fire the pin hook only on the transition into dirty, not on every keystroke — and before
    // the flag flips, because the flag's own hook rebuilds the tab strip and the pin has to be
    // in place by then or the tab redraws as a preview it no longer is. A tab pinned this way
    // stays pinned when the edit is undone: the pin is what the reader touching it made of the
    // tab, and taking it back would hand a tab they are working in to the next single click.
    let edited = textView.string != savedText
    if edited, !isDirty { onEdited?() }
    isDirty = edited
    // An undo back to what the file said leaves nothing to protect, so a change noted while the
    // buffer was dirty is taken now — the one moment a pane can stop refusing the disk without
    // anybody deciding anything.
    if !edited { catchUpWithDisk() }
    scheduleLineChanges()
    onTextChanged?(textView.string)
  }

  /// The buffer as it stands, saved or not — what a preview opened beside it starts from.
  var currentText: String? { isLoaded && textView.isEditable ? textView.string : nil }

  /// Whether the tab is showing a file's text — not an image, a preview or the note standing in
  /// for a file that is not text. What the editor's zoom keys are aimed by.
  var isShowingSource: Bool { !isRendered && !isShowingImage && currentText != nil }

  /// The size the buffer is drawn at, read off the text itself — what a check of the zoom keys
  /// has to see, since the size store changing proves nothing about the pane following it.
  var sourceFontSize: CGFloat? {
    guard isLoaded, let storage = textView.textStorage, storage.length > 0 else { return nil }
    return (storage.attribute(.font, at: 0, effectiveRange: nil) as? NSFont)?.pointSize
  }

  /// Whether the open file has an unsaved edit, so the Save menu item can enable itself.
  var hasUnsavedEdit: Bool { isDirty }

  var isEditingHeld: () -> Bool {
    get { (textView as? EditorTextView)?.isEditingHeld ?? { false } }
    set { (textView as? EditorTextView)?.isEditingHeld = newValue }
  }

  /// Whether the file moved on disk under an edit this pane is still holding — what the tab marks.
  /// Read together rather than off the note alone, so the mark can never stand on a pane that has
  /// nothing to resolve: a clean one reads the file the moment it is looked at.
  var hasDiskChangeUnderEdit: Bool { hasDiskChange && isDirty }

  /// Write the edited source back to disk, atomically, and let the column re-ask git so the
  /// file's changed state updates. Driven by Cmd+S, or by leaving the file. A no-op unless there
  /// is an unsaved edit to a real file.
  func save() {
    guard isDirty, textView.isEditable, let worktree, let path else { return }
    guard !hasDiskChange || confirmOverwritingDiskChange() else { return }
    let url = Self.fileURL(worktree: worktree, path: path)
    do {
      try textView.string.write(to: url, atomically: true, encoding: .utf8)
      savedText = textView.string
      isDirty = false
      onSaved?(worktree.id, path)
    } catch {
      NSSound.beep()
    }
  }

  /// ⌘S over a buffer whose file moved on disk since it was read. An ordinary save replaces the
  /// pane's own last reading of the file; this one replaces somebody else's writing of it —
  /// nearly always an agent's — so it is the second thing in this pane worth a modal, beside the
  /// unsaved edit above, and for the same reason: the loss cannot be undone and nothing else
  /// would mention it.
  ///
  /// Three answers, the closing tab's read from the other side. Overwrite writes the edit and is
  /// the default, ⌘S having been pressed deliberately; Reload drops it and takes the file as it
  /// now stands; Cancel keeps both and leaves the mark up. No Compare, which VS Code offers
  /// here: the file pane has no diff at all, and what the other side wrote is git's to show.
  private func confirmOverwritingDiskChange() -> Bool {
    let alert = NSAlert()
    alert.messageText = "“\(baseFileName)” has changed on disk since you started editing it."
    alert.informativeText =
      "Overwrite replaces the file with your edits. Reload discards your edits and reads the file "
      + "as it now stands."
    alert.addButton(withTitle: "Overwrite")
    alert.addButton(withTitle: "Cancel").keyEquivalent = "\u{1b}"
    alert.addButton(withTitle: "Reload")
    switch alert.runModal() {
    case .alertFirstButtonReturn:
      // The note is spent either way: the file about to be written is the one this answered for.
      hasDiskChange = false
      return true
    case .alertThirdButtonReturn:
      // Dropping the edit is what lets the re-read through, so the flag goes down first.
      isDirty = false
      refreshCurrent()
      return false
    default:
      return false
    }
  }

  /// Open a file's source. There is no second mode to pick — the pane is the source, always.
  func show(worktree: Worktree?, path: String?) {
    loadViewIfNeeded()
    // The caller confirms any unsaved edit before switching (see the column); the new file
    // starts clean.
    isDirty = false
    isLoaded = false
    pendingReveal = nil
    self.worktree = worktree
    self.path = path
    baseFileName = path.map { ($0 as NSString).lastPathComponent } ?? ""
    guard !isRendered else {
      render()
      return
    }
    // The new file starts over: the highlighter is per-language, the gutter per-file.
    highlighter = path.flatMap { SyntaxHighlighter(textView: textView, path: $0) }
    gutter?.lineChanges = Git.LineChanges()
    fileBase = Git.FileBase()
    render()
  }

  /// The panel renamed the open file: a buffer is keyed by `(Worktree, relative path)`, so the
  /// pane follows the name rather than pointing at one that is gone. A clean buffer re-reads,
  /// since the language and the gutter's base are both per-path; a dirty one keeps its text the
  /// way it does through an agent's write, and ⌘S now writes it to the new name.
  func renamed(to newPath: String) {
    loadViewIfNeeded()
    path = newPath
    baseFileName = (newPath as NSString).lastPathComponent
    guard !isRendered else {
      render(preservingScroll: true)
      return
    }
    highlighter = SyntaxHighlighter(textView: textView, path: newPath)
    guard !isDirty else {
      // The text stays; what it is measured against moves with the name — and so does the
      // language it is read through. No replacement is coming to ask for the re-parse, so it is
      // asked for here, after a clear, or a rename into an extension no grammar covers would
      // keep the old one's colours over text nothing is parsing.
      loadFileBase()
      SyntaxHighlighting.clear(in: textView)
      highlighter?.refresh()
      return
    }
    render(preservingScroll: true)
  }

  /// Re-read the open file after it changed on disk, keeping the reader where they were
  /// scrolled. Unlike `show` it does not jump to the top — an agent saving mid-read should
  /// refresh the text under the eye, not yank the view around.
  func refreshCurrent() {
    loadViewIfNeeded()
    // An unsaved edit outweighs the on-disk copy — never overwrite it from a refresh.
    guard !isDirty else { return }
    guard worktree != nil, path != nil else { return }
    render(preservingScroll: true)
  }

  /// The file moved on disk. Nothing is read here, and nothing is even built: this is called for
  /// every tab on the worktree, most of them on desks nobody is looking at, so what it costs has
  /// to be one flag.
  func noteDiskChange() {
    guard worktree != nil, path != nil else { return }
    hasDiskChange = true
  }

  /// Spend a noted change: a clean buffer re-reads, a dirty one keeps its edit and stays marked.
  /// Called when the pane's desk comes on screen, and when an undo takes the edit back off —
  /// which is the moment there is nothing left to protect.
  func catchUpWithDisk() {
    guard hasDiskChange, !isDirty else { return }
    refreshCurrent()
  }

  func render(preservingScroll: Bool = false) {
    loadViewIfNeeded()
    // Every caller here is "read this file now", so whatever had been noted is spent. Cleared in
    // front of the read rather than behind it: a change landing while it runs notes itself again,
    // and on a visible pane that note is spent by another read, where clearing afterwards would
    // write over it and leave the newer file unread.
    hasDiskChange = false
    if isRendered {
      renderPreview(preservingScroll: preservingScroll)
      return
    }
    guard let worktree, let path else {
      showsImage = false
      textView.isEditable = false
      scrollView.keepingLeadingEdge { scrollView.rulersVisible = true }
      savedText = ""
      textView.textStorage?.setAttributedString(
        NSAttributedString(
          string: "",
          attributes: [.font: TextSizes.shared.font(.editor)]))
      SyntaxHighlighting.clear(in: textView)
      return
    }
    let url = Self.fileURL(worktree: worktree, path: path)
    DispatchQueue.global(qos: .userInitiated).async {
      let read = Self.read(at: url, path: path)
      DispatchQueue.main.async { [weak self] in
        guard let self, self.path == path else { return }
        if case .image(let image) = read {
          self.showImage(image, keepingPlace: preservingScroll)
          return
        }
        let isText = read.isText
        let rendered = read.rendered
        // Where the reader is now, not where they were when the read began: the gutter may have
        // come, gone or grown a digit since, and the leading edge moved with it.
        let restoreOrigin = preservingScroll ? self.scrollView.contentView.bounds.origin : nil
        let wasAtLeadingEdge = self.scrollView.isAtLeadingEdge
        self.showsImage = false
        // What the buffer has to differ from to be worth saving — the text just read, which is
        // what the file holds until this pane writes it. Set before the text lands, since landing
        // it is itself an edit of the storage and the answer has to be ready for it.
        self.savedText = rendered.string
        // Editable only where the buffer *is* the file. What stands in for one that is not text
        // is a note about it, and a note typed into and saved is the file overwritten by its own
        // description — see `SourceRead`. Decided before the text lands, for the same reason as
        // `savedText`: the landing's edit notification reads it, and a note arriving in a buffer
        // still marked editable from the text before it was refitted to the editor's zoom.
        self.textView.isEditable = isText
        self.textView.textStorage?.setAttributedString(rendered)
        // The highlight belongs to the text that has just been replaced, so it goes with it:
        // the emphasis table and the rendering attributes are the only trace of the previous
        // file left in the view, and nothing else would take them off a file no grammar covers.
        SyntaxHighlighting.clear(in: self.textView)
        self.textView.typingAttributes = [
          .font: TextSizes.shared.font(.editor), .foregroundColor: NSColor.labelColor,
        ]
        // A gutter row is a file line, and a note has none to number, so the ruler goes with the
        // text it measures.
        self.scrollView.rulersVisible = isText
        self.isDirty = false
        self.isLoaded = true
        if isText {
          self.loadFileBase()
        } else {
          self.fileBase = Git.FileBase()
          self.gutter?.lineChanges = Git.LineChanges()
        }
        // A refresh keeps the reader where they were, sideways included; an open starts at
        // the leading edge — which is not x = 0 once a ruler is in the way, see the helper.
        if var restoreOrigin {
          if wasAtLeadingEdge { restoreOrigin.x = self.scrollView.leadingEdgeX }
          self.scrollView.contentView.scroll(to: restoreOrigin)
          self.scrollView.reflectScrolledClipView(self.scrollView.contentView)
        } else {
          // The caret goes to the top with the scroll: `setAttributedString` leaves the
          // insertion point at the end, and a commit message is typed at line one.
          self.textView.setSelectedRange(NSRange(location: 0, length: 0))
          self.scrollView.scrollToLeadingEdge(y: 0)
        }
        if let pending = self.pendingReveal {
          self.pendingReveal = nil
          self.reveal(line: pending.line, term: pending.term)
        }
        // Last, because the highlighter aims its query at what is on screen and the lines above
        // decide what that is. Asked for here rather than left to the notification the
        // replacement posts, which would open every file through the typing debounce.
        self.highlighter?.refresh()
      }
    }
  }

  // MARK: The preview

  /// Read the file and draw it as a document. The read is the editor's, so a file that is not
  /// text says so here in the same words, drawn as a note rather than rendered.
  private func renderPreview(preservingScroll: Bool) {
    guard let reading, let worktree, let path else {
      reading?.view.setContent(NSAttributedString())
      return
    }
    let url = Self.fileURL(worktree: worktree, path: path)
    DispatchQueue.global(qos: .userInitiated).async {
      let read = Self.read(at: url, path: path)
      DispatchQueue.main.async { [weak self] in
        guard let self, self.path == path else { return }
        switch read {
        case .text(let text):
          self.showPreview(of: text, keepingPlace: preservingScroll)
        case .notText(let note):
          reading.view.setContent(Transcript.note(note))
        case .image:
          reading.view.setContent(Transcript.note("An image has no preview"))
        }
        self.isLoaded = true
      }
    }
  }

  /// Draw `text` — the file as read, or the source tab's buffer as it is being typed. A redraw
  /// keeps the reader on the block they were reading: the anchor is an offset into the old text,
  /// which an edit above it moves, but it lands within a line or two and the alternative is the
  /// preview jumping to the top on every keystroke.
  func showPreview(of text: String, keepingPlace: Bool = true) {
    guard let reading else { return }
    loadViewIfNeeded()
    let anchor = keepingPlace ? reading.view.readerAnchor() : nil
    reading.view.setContent(Transcript.markdown(text, document: true))
    reading.view.layoutSubtreeIfNeeded()
    if let anchor {
      reading.view.scroll(to: anchor)
    } else {
      reading.scrollView.contentView.scroll(to: .zero)
      reading.scrollView.reflectScrolledClipView(reading.scrollView.contentView)
    }
  }

  /// The source line of the block at the top of the preview — where Open Source lands, so going
  /// to the text to correct something arrives at what was being read.
  var previewTopSourceLine: Int? {
    guard let view = reading?.view, let anchor = view.readerAnchor(), view.length > 0 else {
      return nil
    }
    let offset = min(anchor.offset, view.length - 1)
    return view.attribute(.markdownSourceLine, at: offset) as? Int
  }

  /// Land an image in the pane. Nothing the text half keeps means anything here — there is no
  /// buffer to be dirty, no base to diff against, no grammar and no lines to number — so all of
  /// it is cleared rather than left standing from whatever the tab showed before.
  private func showImage(_ image: ImageFile.Loaded, keepingPlace: Bool) {
    savedText = ""
    textView.isEditable = false
    textView.textStorage?.setAttributedString(NSAttributedString(string: ""))
    SyntaxHighlighting.clear(in: textView)
    scrollView.keepingLeadingEdge { scrollView.rulersVisible = false }
    fileBase = Git.FileBase()
    gutter?.lineChanges = Git.LineChanges()
    isDirty = false
    isLoaded = true
    pendingReveal = nil
    imagePane.show(image, keepingPlace: keepingPlace)
    showsImage = true
  }

  /// Whether the tab is showing an image rather than source. What the zoom keys are aimed by,
  /// and what ⌘F is kept away from — there is nothing in a picture for a find bar to reach.
  var isShowingImage: Bool { isViewLoaded && showsImage }

  /// The image half's own readings, for the checks that have nowhere else to come from: the size
  /// it is drawn at in points (pixels over the display's scale — actual pixels), and how far a
  /// pinch or a key has taken it from there.
  var imageDrawnSize: NSSize? { isShowingImage ? imagePane.drawnSize : nil }
  var imageMagnification: CGFloat? { isShowingImage ? imagePane.magnification : nil }
  var imageMaxMagnification: CGFloat? { isShowingImage ? imagePane.maxMagnification : nil }

  func zoomImage(by delta: Int) { imagePane.zoom(by: delta) }
  func resetImageZoom() { imagePane.resetZoom() }

  /// Scroll to `line` (1-based) and select `term` on it — or the whole line when the term is
  /// absent, as it is once the line was edited. The files panel's hand-off for a content hit.
  /// Deferred until the file's text has landed.
  func reveal(line: Int, term: String?) {
    guard !isRendered else { return }
    guard isLoaded, let storage = textView.textStorage else {
      pendingReveal = (line, term)
      return
    }
    let text = storage.string as NSString
    // Walk line ranges from the top; a line past the end lands on the last one.
    var lineRange = text.lineRange(for: NSRange(location: 0, length: 0))
    var current = 1
    while current < line, NSMaxRange(lineRange) < text.length {
      lineRange = text.lineRange(for: NSRange(location: NSMaxRange(lineRange), length: 0))
      current += 1
    }
    var target = lineRange
    var isWholeLine = true
    if let term, !term.isEmpty {
      let found = text.range(of: term, options: [.caseInsensitive], range: lineRange)
      if found.location != NSNotFound {
        target = found
        isWholeLine = false
      }
    }
    // Trailing newline off the selection, so a whole-line select does not spill onto the next.
    if target.length > 0, text.character(at: target.location + target.length - 1) == 0x0A {
      target.length -= 1
    }
    textView.setSelectedRange(target)
    textView.scrollRangeToVisible(target)
    // A line wider than the pane cannot be shown whole, and AppKit then stops short of the
    // leading edge with its first characters under the numbers. A line is read from its start.
    if isWholeLine { scrollView.scrollToLeadingEdge(y: scrollView.contentView.bounds.origin.y) }
    textView.showFindIndicator(for: target)
  }

  /// Put the keyboard in the buffer — what an outside hand-off wants: a `git commit` message
  /// lands ready to type, not behind a click. Safe mid-load: the text view exists from init,
  /// and the async load only turns editing on under the caret already placed here.
  func focus() {
    loadViewIfNeeded()
    if let reading {
      view.window?.makeFirstResponder(reading.view)
      return
    }
    view.window?.makeFirstResponder(showsImage ? imagePane : textView)
  }

  /// ⌘F: the text view's find bar. The menu item is already disabled over an image (see the
  /// desk's `canFind`); this is the other side of the same rule, for every other way in.
  func performFind(_ sender: Any?) {
    if let reading {
      view.window?.makeFirstResponder(reading.view)
      reading.view.performFindPanelAction(sender)
      return
    }
    guard !showsImage else { return }
    view.window?.makeFirstResponder(textView)
    textView.performFindPanelAction(sender)
  }

  /// Re-read what the gutter diffs against — the file at HEAD and in the index — and re-diff
  /// once it lands. Off the main thread, like every other git question; a stale answer for a
  /// since-switched file is dropped.
  private func loadFileBase() {
    // An outside file (absolute-keyed — see `fileURL`) has no git base, so no bars.
    guard let worktree, let path, !path.hasPrefix("/") else {
      fileBase = Git.FileBase()
      gutter?.lineChanges = Git.LineChanges()
      return
    }
    let url = worktree.url
    DispatchQueue.global(qos: .utility).async {
      let base = Git.fileBase(at: url, path: path)
      DispatchQueue.main.async { [weak self] in
        guard let self, self.path == path else { return }
        self.fileBase = base
        self.updateLineChanges()
      }
    }
  }

  /// Re-diff after a short pause. Typing is a burst and each keystroke moves every line below
  /// it, so the bars are recomputed once the burst stops rather than per character.
  private func scheduleLineChanges() {
    pendingDiff?.cancel()
    let work = DispatchWorkItem { [weak self] in self?.updateLineChanges() }
    pendingDiff = work
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: work)
  }

  /// Diff the *buffer* against the cached base, off the main thread. The bars therefore mark an
  /// edit as it is typed, and go on marking it until it is committed — staging alone only
  /// hollows them.
  private func updateLineChanges() {
    pendingDiff?.cancel()
    pendingDiff = nil
    guard let path, !fileBase.isEmpty else {
      gutter?.lineChanges = Git.LineChanges()
      return
    }
    let base = fileBase
    let current = textView.string
    DispatchQueue.global(qos: .utility).async {
      let changes = Git.lineChanges(base: base, current: current)
      DispatchQueue.main.async { [weak self] in
        guard let self, self.path == path else { return }
        self.gutter?.lineChanges = changes
      }
    }
  }

  /// Where the buffer lives on disk. Nearly always the path relative to the worktree — the
  /// buffer's identity — but a file no worktree contains (a COMMIT_EDITMSG under `.git`, an
  /// `$EDITOR` hand-off from outside every checkout) rides keyed by its absolute path, which
  /// this is the one place allowed to read literally.
  static func fileURL(worktree: Worktree, path: String) -> URL {
    path.hasPrefix("/") ? URL(fileURLWithPath: path) : worktree.url.appendingPathComponent(path)
  }

  /// What a read of the file came back with. A file hukan cannot read as text is not an empty
  /// file, and telling the two apart is the whole of this: the read used to fall back to `""`,
  /// which lands in the pane as a buffer the reader can type into — and ⌘S writes that buffer
  /// over the file, so a `.zip` opened by a mis-click and one keystroke was the archive gone.
  /// It is a state instead, said in the pane and left uneditable, the same call the browser's
  /// error page makes for a load that failed: what did not work says so, rather than showing
  /// nothing and reading as "the file is empty".
  private enum SourceRead {
    case text(String)
    case notText(String)
    case image(ImageFile.Loaded)

    var isText: Bool {
      if case .text = self { return true }
      return false
    }

    /// The note is drawn in a file's monospace, secondary — it stands where the text would be, and
    /// it is not the text, so it stays at the standard size whatever the zoom keys made the
    /// editor's.
    var rendered: NSAttributedString {
      switch self {
      case .text(let raw):
        return NSAttributedString(
          string: raw,
          attributes: [.font: TextSizes.shared.font(.editor), .foregroundColor: NSColor.labelColor])
      case .notText(let note):
        return NSAttributedString(
          string: note,
          attributes: [.font: monospace, .foregroundColor: NSColor.secondaryLabelColor])
      // Never asked for: an image is shown by `showImage`, which never reaches the text view.
      case .image:
        return NSAttributedString()
      }
    }
  }

  /// Whether a tab here would show the file rather than the note `read` puts in its place —
  /// asked by the transcript's menu, which offers Open only when there is something to open. The
  /// same two tests `read` makes, the whole file included: deciding from its head would offer
  /// Open on a file that turns out not to be UTF-8 further down. An image is taken at its
  /// extension and not decoded, which is a right-click's worth of work spent on one too large or
  /// too broken to draw.
  static func shows(fileAt url: URL) -> Bool {
    if ImageFile.covers(path: url.path) { return true }
    guard let data = try? Data(contentsOf: url, options: [.mappedIfSafe]) else { return false }
    return String(data: data, encoding: .utf8) != nil
  }

  /// Read the file. An image is read as one — the extension decides, see `ImageFile` — and
  /// anything else mapped rather than copied, since the decision being made here is whether the
  /// bytes are UTF-8 at all and a file large enough for that to matter is one this should not be
  /// holding twice.
  private static func read(at url: URL, path: String) -> SourceRead {
    if ImageFile.covers(path: path) {
      switch ImageFile.read(at: url) {
      case .image(let image):
        return .image(image)
      // An image hukan will not draw falls back to the note a file that is not text gets. It is
      // the same answer said in the same place, which is what keeps a `.png` that is too large
      // from reading as a `.png` that is broken.
      case .failed(let note):
        return .notText(note)
      }
    }
    guard let data = try? Data(contentsOf: url, options: [.mappedIfSafe]) else {
      return .notText("This file could not be read")
    }
    guard let text = String(data: data, encoding: .utf8) else {
      return .notText("\(Self.describe(path)) — \(fileSizeText(data.count))")
    }
    return .text(text)
  }

  /// What the file is, in the words the system already has for it. "Not a text file" is true of a
  /// `.zip` and of an `.icns` alike and says nothing about either, and over a file that plainly
  /// is one thing it reads as a misclassification. `UTType` names it — "Zip archive", "Mach-O
  /// dynamic library", "TrueType® OpenType® font" — and falls back to the flat answer for an
  /// extension it has never heard of, which is where the flat answer was always right.
  private static func describe(_ path: String) -> String {
    let suffix = (path as NSString).pathExtension
    guard !suffix.isEmpty,
      let described = UTType(filenameExtension: suffix)?.localizedDescription
    else { return "Not a text file" }
    return described
  }
}

/// The worktree's desk (the tabs: files, web, terminals) and the files panel that indexes it.
///
/// Not a view controller, and not a split: the two sit in different places in the window now —
/// the desk beside the transcript, under the toolbar, and the panel as a column of its own on
/// the trailing edge, running the window's full height the way the rail does on the leading
/// edge. A split view holding both would put a divider view in the titlebar, which shows
/// through the toolbar's glass; two full-height items have no divider between them to leak (a
/// sidebar item's is zero-width). So what is left here is the seam that keeps the pair talking
/// — a pick in the panel opens a tab on the desk — with no view of its own. The window owns
/// where they sit and how wide they are.
final class FileColumns {
  var workspace: Workspace? {
    didSet { desk.workspace = workspace }
  }
  var onNeedsReload: (() -> Void)?
  /// ⌃⌘T / the desk's `+` bubbles up to the window controller, which owns terminal creation.
  /// A directory with it is the files panel's Open in Terminal; nil is the worktree's root.
  var onNewTerminal: ((URL?) -> Void)?
  /// A double-click on a tab, or its menu, asking for the whole window. The columns are the
  /// window controller's, so this bubbles up the same way.
  var onSetMaximized: ((Bool) -> Void)?

  let desk = WorktreeDeskViewController()
  let panel = FilesPanelViewController()

  init() {
    desk.onNewTerminal = { [weak self] in self?.onNewTerminal?(nil) }
    desk.onNewBrowser = { [weak self] in self?.openBrowser() }
    desk.onSetMaximized = { [weak self] maximized in self?.onSetMaximized?(maximized) }
    // An FSEvents IgnoreSelf drops our own write, so a save is noticed nowhere unless it is
    // said here — the same hand-off the panel's own writes take (`applyFileEdit`). git is asked
    // again about the file written, since the diffstat, the ± scope and the rail all read that
    // answer and a save is exactly what makes a diff appear or go away; `ownWrite` is what says
    // not to re-read the file afterwards, the buffer already holding what went to disk. The
    // panel re-runs its content hits on top of that, which git's answer does not move — it would
    // otherwise keep listing the line just fixed.
    desk.onFileSaved = { [weak self] worktreeID, path in
      guard let self else { return }
      // An outside file (absolute-keyed) is not the worktree's contents: git has nothing to
      // re-measure for it, and `moved` expects relative paths.
      guard !path.hasPrefix("/") else { return }
      self.workspace?.refreshFiles(worktreeID: worktreeID, moved: [path], ownWrite: true)
      self.panel.filesChangedOnDisk()
      self.onNeedsReload?()
    }
    // A single click previews, a double-click (or Return) pins — the rail's gesture, kept.
    panel.onSelect = { [weak self] path, line in self?.openFromPanel(path, line: line, pin: false) }
    panel.onActivate = { [weak self] path, line in self?.openFromPanel(path, line: line, pin: true)
    }
    panel.onOpenPreview = { [weak self] path in
      guard let self, let workspace = self.workspace,
        let worktree = workspace.selectedWorktreeID.flatMap({ workspace.worktree(id: $0) })
      else { return }
      self.desk.openFile(worktree: worktree, path: path, preview: false, rendered: true)
    }
    // The History section is the panel's other half and opens tabs the same way — the index is
    // here, the reading is on the desk.
    panel.history.onSelect = { [weak self] oid in self?.openCommitFromPanel(oid, pin: false) }
    panel.history.onActivate = { [weak self] oid in self?.openCommitFromPanel(oid, pin: true) }
    panel.history.onLoadMore = { [weak self] in self?.loadMoreHistory() }
    // The panel's context menu: a shell where the row is, and the writes it makes to the
    // worktree.
    panel.onNewTerminal = { [weak self] url in self?.onNewTerminal?(url) }
    panel.onFileEdit = { [weak self] edit in self?.applyFileEdit(edit) }
  }

  /// The files panel wrote to the worktree. FSEvents is asked to ignore hukan's own writes, so
  /// nothing here happens on its own: the desk is told what moved under its tabs, and git is
  /// asked again about the paths written — `ownWrite`, since no open file's *contents* changed
  /// under them. A rename names both ends, which on a directory is every file that went with it.
  private func applyFileEdit(_ edit: FilesPanelViewController.FileEdit) {
    // The panel's worktree, not the selection's: they agree, but the panel is where the edit was
    // made, and the path it reports is relative to that.
    guard let workspace, let worktree = panel.worktree else { return }
    let written: Set<String>
    switch edit {
    case .createdFolder:
      // Nothing to open: a folder has no tab, and git has nothing to re-read for an empty one.
      return
    case .created(let path):
      // A file made from the menu is one you are about to write in, so it opens as a lasting tab
      // rather than in the preview slot the next click would take back.
      desk.openFile(worktree: worktree, path: path, preview: false)
      written = [path]
    case .renamed(let from, let to):
      desk.fileRenamed(worktreeID: worktree.id, from: from, to: to)
      written = [from, to]
    case .deleted(let path):
      desk.fileDeleted(worktreeID: worktree.id, path: path)
      written = [path]
    case .copiedIn(let paths):
      // No tab: a dropped file is not one you are about to write in, and a drop can be twenty at
      // once — the row the panel selects is the whole of the report. Not `ownWrite` either: these
      // are the one thing the panel writes whose *contents* a tab may already be showing, so a
      // file replaced under an open tab has to be re-read the way an agent's write would be.
      workspace.refreshFiles(worktreeID: worktree.id, moved: Set(paths))
      return
    }
    workspace.refreshFiles(worktreeID: worktree.id, moved: written, ownWrite: true)
  }

  private func openFromPanel(_ path: String, line: Int?, pin: Bool) {
    guard let workspace,
      let worktree = workspace.selectedWorktreeID.flatMap({ workspace.worktree(id: $0) })
    else { return }
    // A worktree no session stands in has no desk to open on, so the pick has nowhere to go.
    guard desk.deskID != nil else {
      NSSound.beep()
      return
    }
    desk.openFile(
      worktree: worktree, path: path, preview: !pin, reveal: line.map { ($0, panel.query) })
  }

  /// The History section reached the end of what has been read. The limit lives on the worktree,
  /// so every other reason to re-read git — a commit landing, a branch moving — hands back what
  /// has been paged in rather than the first page again.
  private func loadMoreHistory() {
    guard let workspace, let worktreeID = workspace.selectedWorktreeID else { return }
    // Not `needsFileReload`: that asks for the whole worktree again — the tracked list and the
    // working-tree diff along with the log — and the section asks for a page every time it is
    // scrolled to the end.
    workspace.loadMoreHistory(worktreeID: worktreeID) { [weak self] in
      self?.onNeedsReload?()
    }
  }

  private func openCommitFromPanel(_ oid: String, pin: Bool) {
    guard let workspace,
      let worktree = workspace.selectedWorktreeID.flatMap({ workspace.worktree(id: $0) })
    else { return }
    guard desk.deskID != nil else {
      NSSound.beep()
      return
    }
    desk.openCommit(worktree: worktree, oid: oid, preview: !pin)
  }

  /// ⌘P: the panel's filter, focused and ready to type. The window has already made sure the
  /// panel is showing.
  func focusFilter() {
    panel.focusFilter()
  }

  /// The toolbar's History glyph and ⌘⇧L: fold the History section away, or bring it back.
  func toggleHistorySection() {
    panel.toggleHistory()
  }

  /// Unfold it without folding it — what revealing the panel from the toolbar's glyph does.
  func expandHistorySection() {
    panel.expandHistory()
  }

  /// Whether the section has commits to show — nothing to fold on a checkout that has committed
  /// nothing of its own, so the menu item goes grey rather than toggling an invisible thing.
  var hasHistory: Bool { panel.history.hasAnythingToShow }
  var isHistoryVisible: Bool { panel.isHistoryVisible }

  func reload() {
    guard let workspace else { return }
    let worktree = workspace.selectedWorktreeID.flatMap { workspace.worktree(id: $0) }

    // Query git for a worktree that has not been loaded yet, then redraw — this is what fills in
    // the panel's tree for the selected worktree.
    if let worktree, !worktree.hasLoadedFiles || worktree.needsFileReload {
      workspace.loadFiles(worktreeID: worktree.id) { [weak self] in
        self?.onNeedsReload?()
      }
    }

    panel.show(worktree: worktree)
    desk.reload(deskID: workspace.selectedSession?.id)
  }

  /// Show a just-created terminal in the desk. The controller has already appended it to
  /// `Workspace.terminals`.
  func openTerminal(id: UUID) {
    desk.open(terminalID: id)
  }

  /// Open a new web tab on the selected session's desk.
  func openBrowser() {
    desk.openBrowser()
  }

  /// Open an address on the selected session's desk — a link followed from the transcript.
  func openBrowser(url: URL) {
    desk.openBrowser(url: url)
  }

  /// Whether there is a desk to put a tab on — a session selected. ⌘T and ⌃⌘T validate on it: a
  /// desk is a session's, so with none selected there is nobody whose tab it would be.
  var hasDesk: Bool { workspace?.selectedSession != nil }

  /// ⌘W: close the active tab (file or terminal). Returns whether one was showing to close.
  @discardableResult
  func closeActiveTab() -> Bool {
    desk.closeActiveTab()
  }

  /// Whether any tab is the active surface — the Close Tab menu item validates on this.
  var hasClosableTab: Bool { desk.isViewLoaded && desk.hasClosableTab }

  /// Whether a terminal is the active tab — the Clear Terminal menu item validates on this.
  var hasActiveTerminal: Bool { desk.isViewLoaded && desk.activeTerminal != nil }

  /// Whether the desk holds more than one tab — the tab-cycling items validate on this.
  var hasMultipleTabs: Bool { desk.isViewLoaded && desk.tabCount > 1 }

  /// How many tabs the strip holds — ⌘1…⌘9 validate on it, so ⌘7 with four tabs is disabled
  /// rather than a beep.
  var tabCount: Int { desk.isViewLoaded ? desk.tabCount : 0 }

  /// Whether the window is showing the desk alone. The window controller owns the columns and
  /// so owns the answer; the desk is told, and reads it back for its tab menu.
  var isDeskMaximized: Bool {
    get { desk.isMaximized }
    set { desk.isMaximized = newValue }
  }

  /// ⌘1…⌘9: show the Nth tab.
  func selectTab(at index: Int) {
    desk.selectTab(at: index)
  }

  /// ⌃⇥ / ⌃⇧⇥: step through the desk's tabs.
  func selectNextTab() {
    desk.cycleTab(by: 1)
  }

  func selectPreviousTab() {
    desk.cycleTab(by: -1)
  }

  /// ⌘K: clear the active terminal's scrollback.
  func clearActiveTerminal() {
    desk.activeTerminal?.clearBuffer()
  }

  /// ⌘F: find within the active surface — a terminal's find bar (SwiftTerm's) or a file's (the
  /// text view's). The menu item is the sender both bars read their action tag from
  /// (`showFindPanel`), so it is passed straight through.
  func findInActiveSurface(_ sender: Any?) {
    desk.performFind(sender)
  }

  /// Whether the active surface has something ⌘F can search — the Find item validates on this.
  var canFind: Bool { desk.isViewLoaded && desk.canFind }

  /// The web tab showing on the desk, under the four keys the chrome's own row carries — back,
  /// forward, reload, address — and their validation. Guarded on the view being loaded, like the
  /// rest here.
  var canBrowserGoBack: Bool { desk.isViewLoaded && desk.canBrowserGoBack }
  var canBrowserGoForward: Bool { desk.isViewLoaded && desk.canBrowserGoForward }
  var isShowingWebTab: Bool { desk.isViewLoaded && desk.isShowingWebTab }
  func browserGoBack() { desk.browserGoBack() }
  func browserGoForward() { desk.browserGoForward() }
  func browserReload() { desk.browserReload() }
  func browserFocusAddress() { desk.browserFocusAddress() }
  /// Whether the showing tab has a size to change. See the desk.
  var canZoom: Bool { desk.isViewLoaded && desk.canZoom }
  func zoom(by delta: Int) { desk.zoom(by: delta) }
  func resetZoom() { desk.resetZoom() }

  /// A terminal renamed itself (OSC title); repaint the strip's labels.
  func refreshTerminalTabs() {
    guard desk.isViewLoaded else { return }
    desk.reload(deskID: workspace?.selectedSession?.id)
  }

  /// A worktree's files changed on disk. Every open tab on that worktree hears about it,
  /// whichever desk it stands on — a desk is a session's, and the write reaches a checkout rather
  /// than a conversation, so narrowing this to the desk on screen left a second session's tab on
  /// the same file showing what was there before. The panel and the reload are the showing
  /// worktree's alone: the panel lists one worktree, and the ± measures one.
  func filesChangedOnDisk(worktreeID: UUID, changed: Set<String>? = nil) {
    desk.refreshOpenFiles(worktreeID: worktreeID, changed: changed)
    guard worktreeID == workspace?.selectedWorktreeID else { return }
    panel.filesChangedOnDisk(changed: changed)
    onNeedsReload?()
  }

  /// Cmd+S from the menu: write the open source file back to disk.
  func saveCurrent() {
    desk.activeFileContent?.save()
  }

  /// Whether the open file has an unsaved edit, so the Save menu item can validate itself.
  var hasUnsavedEdit: Bool { desk.activeFileContent?.hasUnsavedEdit ?? false }
}
