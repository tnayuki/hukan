import AppKit

// MARK: - Middle: what is running (transcript / terminal)

/// Approvals are never modal. A modal hides the other sessions, which defeats the point
/// of watching them in parallel.
/// A block of text shown inside a card — an approval's plan, a session's task list — rendered
/// into a real, scrollable text view (which the transcript's own NSTextView cannot host — macOS
/// never realizes attachment views, see the charter — but a card is a plain view, so it can).
/// Grows to fit short content and caps at `maxHeight`, scrolling internally past that, so a long
/// plan reads in place without shoving the composer off screen.
final class ScrollBox: LayerSurface {
  let content: NSAttributedString
  let maxHeight: CGFloat
  private let inset: NSSize
  private let bordered: Bool
  private lazy var heightConstraint = heightAnchor.constraint(equalToConstant: maxHeight)

  init(
    content: NSAttributedString, maxHeight: CGFloat = 200, bordered: Bool = true,
    inset: NSSize = NSSize(width: 14, height: 12)
  ) {
    self.content = content
    self.maxHeight = maxHeight
    self.inset = inset
    self.bordered = bordered
    let (scrollView, textView) = makeReadingView()
    super.init(frame: .zero)
    translatesAutoresizingMaskIntoConstraints = false
    wantsLayer = true
    // A box inside a card that already has a border needs none of its own; a plan, standing
    // apart from the card's own text, does.
    if bordered {
      layer?.cornerRadius = 6
      layer?.borderWidth = 1
      paintLayer = { $0.borderColor = NSColor.separatorColor.cgColor }
    }
    textView.textContainerInset = inset
    textView.setContent(content)
    scrollView.translatesAutoresizingMaskIntoConstraints = false
    addSubview(scrollView)
    _ = scrollView.pin(to: self)
    heightConstraint.isActive = true
  }

  /// The markdown form — what an `ExitPlanMode` approval decides on.
  convenience init(plan: String, maxHeight: CGFloat = 200) {
    self.init(content: Transcript.markdown(plan), maxHeight: maxHeight)
  }

  required init?(coder: NSCoder) { fatalError() }

  override func layout() {
    super.layout()
    // The text view's own inset, plus the default lineFragmentPadding of 5 on each side.
    let width = bounds.width - (inset.width * 2 + 5 * 2)
    guard width > 1 else { return }
    let rect = content.boundingRect(
      with: NSSize(width: width, height: .greatestFiniteMagnitude),
      options: [.usesLineFragmentOrigin, .usesFontLeading])
    let target = min(ceil(rect.height) + inset.height * 2, maxHeight)
    if abs(heightConstraint.constant - target) > 0.5 { heightConstraint.constant = target }
  }
}

final class ApprovalCard: LayerSurface {
  private let onDecision: (Bool) -> Void

  init(approval: PendingApproval, onDecision: @escaping (Bool) -> Void) {
    self.onDecision = onDecision
    super.init(frame: .zero)
    wantsLayer = true
    layer?.cornerRadius = 8
    layer?.borderWidth = 1
    // Orange, because the card is stopped on a decision of yours.
    paintLayer = {
      $0.borderColor = NSColor.systemOrange.withAlphaComponent(0.5).cgColor
      $0.backgroundColor = NSColor.systemOrange.withAlphaComponent(0.08).cgColor
    }

    let icon = NSImageView()
    icon.image = NSImage(
      systemSymbolName: "exclamationmark.circle.fill", accessibilityDescription: "Needs approval")
    icon.contentTintColor = .systemOrange
    icon.symbolConfiguration = .init(pointSize: 12, weight: .semibold)

    let title =
      approval.showsFullDetail
      ? NSTextField(wrappingLabelWithString: approval.title)
      : NSTextField(labelWithString: approval.title)
    title.font = .systemFont(ofSize: 12, weight: .semibold)
    if approval.showsFullDetail {
      title.maximumNumberOfLines = 5
      title.toolTip = approval.title
      title.setContentHuggingPriority(.defaultLow, for: .horizontal)
    } else {
      title.lineBreakMode = .byTruncatingTail
    }
    // The split items hold their width at priority ~260, so any content that resists
    // compression harder than that (the default is 750) drags the whole pane wider when the
    // card appears. Dropping below the holding priority makes the text truncate instead.
    title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

    let spacer = NSView()
    spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)

    let deny = NSButton(title: "Deny", target: self, action: #selector(denyClicked))
    deny.bezelStyle = .rounded
    deny.controlSize = .small
    let allow = NSButton(title: "Allow", target: self, action: #selector(allowClicked))
    allow.bezelStyle = .rounded
    allow.controlSize = .small

    let header = NSStackView(
      views: approval.showsFullDetail
        ? [icon, title, deny, allow] : [icon, title, spacer, deny, allow])
    header.orientation = .horizontal
    header.alignment = .centerY
    header.spacing = 6

    let stack = NSStackView(views: [header])
    stack.orientation = .vertical
    stack.alignment = .leading
    stack.spacing = 6
    addSubview(stack)
    stack.pin(to: self, insets: NSEdgeInsets(top: 10, left: 12, bottom: 10, right: 12))
    header.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true

    // ExitPlanMode's "what am I approving?" is the plan itself, so show it in a scrollable box
    // rather than a one-line detail. Every other tool keeps the compact truncating label.
    if approval.showsFullDetail {
      // Preserve the literal command and diff, including Markdown punctuation.
      let box = ScrollBox(
        content: NSAttributedString(
          string: approval.detail,
          attributes: [.font: monospace, .foregroundColor: NSColor.labelColor]))
      stack.addArrangedSubview(box)
      box.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
    } else if approval.toolName == "ExitPlanMode",
      let plan = (approval.input["plan"] as? String)?.trimmingCharacters(
        in: .whitespacesAndNewlines),
      !plan.isEmpty
    {
      let box = ScrollBox(plan: plan)
      stack.addArrangedSubview(box)
      box.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
    } else {
      let body = NSTextField(
        labelWithString: approval.detail.isEmpty ? approval.toolName : approval.detail)
      body.font = monospace
      body.textColor = .secondaryLabelColor
      body.lineBreakMode = .byTruncatingTail
      // Same reason as the title: a long detail (a full command, say) must truncate within the
      // pane, never widen it.
      body.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
      stack.addArrangedSubview(body)
      // Cap the body to the card so a leading-aligned label truncates against a real width
      // rather than reaching for its full intrinsic length.
      body.widthAnchor.constraint(lessThanOrEqualTo: stack.widthAnchor).isActive = true
    }
  }

  required init?(coder: NSCoder) { fatalError() }

  @objc private func allowClicked() { onDecision(true) }
  @objc private func denyClicked() { onDecision(false) }
}

/// The next-step box: what the agent's `wrap_up` left at the end of its turn (`TurnWrapUp`) — the
/// recap, the one question, and the buttons that answer it, recommendation first. A card in the
/// stack like the others, never modal: the composer below stays the person's, and anything sent
/// from it puts the box away, as a click on a button does. Drawn orange, as a card stopped on you
/// is: a turn that ends on a box leaves the next move to the person.
final class NextStepCard: LayerSurface {
  private let actions: [TurnWrapUp.Action]
  private let onAction: (TurnWrapUp.Action) -> Void

  /// The button an app action is drawn as.
  static func title(of action: TurnWrapUp.Action) -> String {
    switch action {
    case .reply(let label): label
    case .app("commit"): "Commit"
    case .app("create_pr"): "Create PR"
    case .app("verify"): "Verify"
    case .app("archive"): "Archive"
    case .app(let other): other
    }
  }

  init(wrapUp: TurnWrapUp, onAction: @escaping (TurnWrapUp.Action) -> Void) {
    actions = wrapUp.actions
    self.onAction = onAction
    super.init(frame: .zero)
    wantsLayer = true
    layer?.cornerRadius = 8
    layer?.borderWidth = 1
    paintLayer = {
      let tint = NSColor.systemOrange
      $0.borderColor = tint.withAlphaComponent(0.5).cgColor
      $0.backgroundColor = tint.withAlphaComponent(0.06).cgColor
    }
    setAccessibilityElement(true)
    setAccessibilityRole(.group)
    setAccessibilityLabel("Next step")

    let recap = NSTextField(wrappingLabelWithString: wrapUp.recap)
    recap.font = .systemFont(ofSize: 12)
    recap.textColor = .secondaryLabelColor
    recap.isSelectable = true
    // Wraps rather than widening the pane, like every card's text (see `ApprovalCard`).
    recap.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

    let stack = NSStackView(views: [recap])
    stack.orientation = .vertical
    stack.alignment = .leading
    stack.spacing = 8
    addSubview(stack)
    stack.pin(to: self, insets: NSEdgeInsets(top: 10, left: 12, bottom: 10, right: 12))
    recap.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true

    guard let ask = wrapUp.ask else { return }
    let icon = NSImageView()
    icon.image = NSImage(
      systemSymbolName: "exclamationmark.circle.fill", accessibilityDescription: "Waiting on you")
    icon.contentTintColor = .systemOrange
    icon.symbolConfiguration = .init(pointSize: 12, weight: .semibold)
    let question = NSTextField(wrappingLabelWithString: ask)
    question.font = .systemFont(ofSize: 12, weight: .semibold)
    question.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    question.setContentHuggingPriority(.defaultLow, for: .horizontal)

    var buttons: [NSView] = []
    for (index, action) in actions.enumerated() {
      let button = NSButton(
        title: Self.title(of: action), target: self, action: #selector(actionClicked(_:)))
      button.bezelStyle = .rounded
      button.controlSize = .small
      button.tag = index
      // The recommendation is the primary button — accent-filled, with no key of its own: the
      // keyboard belongs to the composer under the box.
      if index == 0 { button.bezelColor = .controlAccentColor }
      button.setContentHuggingPriority(.required, for: .horizontal)
      button.setContentCompressionResistancePriority(.required, for: .horizontal)
      buttons.append(button)
    }
    // The primary stands at the trailing end, as an alert's default button does.
    let header = NSStackView(views: [icon, question] + buttons.reversed())
    header.orientation = .horizontal
    header.alignment = .centerY
    header.spacing = 6
    stack.addArrangedSubview(header)
    header.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
  }

  required init?(coder: NSCoder) { fatalError() }

  @objc private func actionClicked(_ sender: NSButton) {
    guard actions.indices.contains(sender.tag) else { return }
    onAction(actions[sender.tag])
  }

  /// The buttons, in the order the agent gave them — for tests, which press them by index.
  func press(_ index: Int) {
    guard actions.indices.contains(index) else { return }
    onAction(actions[index])
  }
}

/// The card a browser tool call stops on: whether this session's agent may have the tab it asked
/// for, and how far. Three answers where the approval card has two, because reading a page and
/// acting on it as you are different decisions and this is the one place they are made — the
/// answer outlives the call and stays with the tab (see `BrowserGrant`), so what is being decided
/// is the tab, not the call. Orange like the approval card: it is stopped on you.
final class GrantCard: LayerSurface {
  private let onDecision: (BrowserGrant.Level?) -> Void

  init(grant: PendingGrant, onDecision: @escaping (BrowserGrant.Level?) -> Void) {
    self.onDecision = onDecision
    super.init(frame: .zero)
    wantsLayer = true
    layer?.cornerRadius = 8
    layer?.borderWidth = 1
    paintLayer = {
      $0.borderColor = NSColor.systemOrange.withAlphaComponent(0.5).cgColor
      $0.backgroundColor = NSColor.systemOrange.withAlphaComponent(0.08).cgColor
    }

    let icon = NSImageView()
    icon.image = NSImage(
      systemSymbolName: grant.consent != nil
        ? "rectangle.stack"
        : grant.proposal
          ? "rectangle.stack.badge.plus" : grant.machine ? "desktopcomputer" : "sparkles",
      accessibilityDescription: "Share a tab")
    icon.contentTintColor = .systemOrange
    icon.symbolConfiguration = .init(pointSize: 12, weight: .semibold)

    // Opening names the site rather than a page: there is no page yet, and the address under
    // the question is what says where the tab is going.
    let question: String
    if let consent = grant.consent {
      question = "Let the agent \(consent.act)?"
    } else if grant.proposal && grant.offer {
      question = "Do \u{201C}\(grant.title)\u{201D} in a new session?"
    } else if grant.proposal {
      question = "Start a session for \u{201C}\(grant.title)\u{201D}?"
    } else if grant.machine && grant.saving {
      question = "Let the agent save \u{201C}\(grant.url)\u{201D} as a template?"
    } else if grant.machine && grant.closing {
      question = "Let the agent delete \u{201C}\(grant.title)\u{201D}?"
    } else if grant.machine && grant.stopping {
      question = "Let the agent suspend \u{201C}\(grant.title)\u{201D}?"
    } else if grant.machine && grant.opening {
      question = "Let the agent open a virtual machine from \u{201C}\(grant.title)\u{201D}?"
    } else if grant.machine {
      question = "Let the agent use \u{201C}\(grant.title)\u{201D}?"
    } else if grant.opening {
      let site = URL(string: grant.url)?.host ?? grant.url
      question = "Let the agent open a tab on \(site)?"
    } else {
      let verb = grant.level == .drive ? "drive" : "read"
      question = "Let the agent \(verb) \u{201C}\(grant.title)\u{201D}?"
    }
    let title = NSTextField(labelWithString: question)
    title.font = .systemFont(ofSize: 12, weight: .semibold)
    title.lineBreakMode = .byTruncatingTail
    title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

    let spacer = NSView()
    spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)

    let decline = NSButton(
      title: "Don\u{2019}t Share", target: self, action: #selector(declineClicked))
    let read = NSButton(title: "Read", target: self, action: #selector(readClicked))
    let drive = NSButton(title: "Read and Drive", target: self, action: #selector(driveClicked))
    for button in [decline, read, drive] {
      button.bezelStyle = .rounded
      button.controlSize = .small
    }
    // A proposal is a yes or a no, like a machine.
    if grant.proposal {
      decline.title = grant.offer ? "Do It Here" : "Not Now"
      drive.title = grant.offer ? "New Session" : "Start Session"
      read.isHidden = true
    }
    // An act on a session is a yes or a no, named by what it does.
    if let consent = grant.consent {
      decline.title = "Don\u{2019}t Allow"
      drive.title = consent.confirm
      drive.hasDestructiveAction = consent.destructive
      read.isHidden = true
    }
    // A machine has one answer, not two: running a command in it is never only reading.
    if grant.machine {
      decline.title = "Don\u{2019}t Allow"
      drive.title = grant.closing ? "Delete" : grant.stopping ? "Suspend" : "Allow"
      drive.hasDestructiveAction = grant.closing
      read.isHidden = true
    }

    let header = NSStackView(views: [icon, title, spacer, decline, read, drive])
    header.orientation = .horizontal
    header.alignment = .centerY
    header.spacing = 6

    // The address under the question, the way a tool's argument sits under an approval's name:
    // the title says which page, the address says which site the answer is about.
    let wraps = grant.proposal || grant.consent != nil
    let body = NSTextField(
      labelWithString: grant.consent.map(\.detail)
        ?? (grant.proposal
          ? grant.url
          : grant.machine && grant.saving
            ? "Shuts down, is copied, restarts. Every copy starts with what is in it, sign-ins"
              + " included."
            : grant.machine && grant.closing
              ? "Everything done in this copy is lost. The template stays."
              : grant.machine && grant.stopping
                ? "Saved as it is, and resumes from there."
                : grant.machine && grant.opening
                  ? "A copy of the template for the agent: commands, files and the screen."
                  : grant.machine
                    ? "Commands, files and the screen — as the guest's user, and as its administrator"
                      + " when asked."
                    : grant.url))
    body.font = wraps ? .systemFont(ofSize: 12) : monospace
    body.textColor = .secondaryLabelColor
    // A brief is read, not glanced at: a few lines of it, where an address is one. So is what an
    // act on a session does.
    body.lineBreakMode = wraps ? .byWordWrapping : .byTruncatingTail
    if wraps { body.maximumNumberOfLines = 4 }
    body.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

    // What an act on a session does is agreed to as a whole, so none of it may fall off the card:
    // a batch delete names every session it takes, which can be more lines than a card should
    // grow, so it scrolls past a few rather than truncating.
    let detail: NSView
    if let consent = grant.consent {
      detail = ScrollBox(
        content: NSAttributedString(
          string: consent.detail,
          attributes: [
            .font: NSFont.systemFont(ofSize: 12), .foregroundColor: NSColor.secondaryLabelColor,
          ]),
        maxHeight: 120, bordered: false, inset: NSSize(width: 0, height: 0))
    } else {
      detail = body
    }

    let stack = NSStackView(views: [header, detail])
    stack.orientation = .vertical
    stack.alignment = .leading
    stack.spacing = 6
    addSubview(stack)
    stack.pin(to: self, insets: NSEdgeInsets(top: 10, left: 12, bottom: 10, right: 12))
    header.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
    if detail === body {
      body.widthAnchor.constraint(lessThanOrEqualTo: stack.widthAnchor).isActive = true
    } else {
      detail.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
    }
  }

  required init?(coder: NSCoder) { fatalError() }

  @objc private func declineClicked() { onDecision(nil) }
  @objc private func readClicked() { onDecision(.read) }
  @objc private func driveClicked() { onDecision(.drive) }
}

/// The agent's own question (`AskUserQuestion`), shown one at a time as its options rather than a
/// generic allow/deny. A click answers with the option label; Skip answers with nothing. Like the
/// approval card, it sits above the composer and never blocks the other sessions.
///
/// A `multiSelect` question is the same card with the options as checkboxes and a Done beside the
/// Skip — the click cannot answer for you once a second tick is allowed, so the send has to become
/// its own act. An option's `preview` — the sketch of what choosing it would look like — folds
/// under it, because a card standing over the composer must not open at the height of every
/// option's mockup at once; opened, several stay open, which is what makes two of them comparable.
///
/// The third answer, your own words, is the last row of the options — a field, the way the CLI
/// makes Other a row of its own list rather than a box somewhere else. It was the composer
/// below for a while, on the grounds that two stacked fields are the same box twice; what that
/// missed is that the two boxes mean different things now. This one answers the question, and
/// the composer interrupts it — so the card takes the focus while it is up, and moving down to
/// the composer by hand is how you say you meant the other thing.
///
/// Typing into it fires no redraw (`AgentSession.setQuestionOther`), and what is typed lives in
/// `PendingQuestion` for the same reason the ticks do: a rebuild landing mid-answer must not
/// take the text — nor, since the running column hands it back afterwards, the caret.
///
/// The card is redrawn from the session on every state change, so what is ticked and what is
/// open live in `PendingQuestion` rather than in this view — a view holding them would lose them
/// to any refresh that landed mid-answer.
final class QuestionCard: LayerSurface, NSTextFieldDelegate {
  private let onAnswer: ([String]) -> Void
  private let onToggleOption: (Int) -> Void
  private let onTogglePreview: (Int) -> Void
  /// Every keystroke in the Other row, so the draft is somewhere the next rebuild can find it.
  private let onOther: (String) -> Void
  /// Escape in that row: the card is done holding the keyboard, and the composer takes it back.
  private let onEscape: () -> Void
  private let otherField = NSTextField()
  /// The multi-select Done, kept so that typing can turn it on. Nothing else about the card
  /// moves on a keystroke — the ticks are a picture of the session's state and the field draws
  /// itself — so this is the one thing a redraw would have been for, and it is cheaper to say it
  /// where it happens than to rebuild the card under the caret.
  private weak var doneButton: NSButton?
  private let optionLabels: [String]
  /// What Done sends: the ticks as they stood when the card was drawn. Held here because the
  /// checkboxes are only a picture of `PendingQuestion.ticked` — the click that changes one goes
  /// through the session and comes back as a fresh card.
  private let tickedLabels: [String]

  init(
    question: PendingQuestion, onAnswer: @escaping ([String]) -> Void,
    onToggleOption: @escaping (Int) -> Void, onTogglePreview: @escaping (Int) -> Void,
    onOther: @escaping (String) -> Void = { _ in }, onEscape: @escaping () -> Void = {}
  ) {
    self.onAnswer = onAnswer
    self.onToggleOption = onToggleOption
    self.onTogglePreview = onTogglePreview
    self.onOther = onOther
    self.onEscape = onEscape
    let current = question.current
    self.optionLabels = current.options.map(\.label)
    self.tickedLabels = current.labels(ticked: question.ticked)
    super.init(frame: .zero)
    wantsLayer = true
    layer?.cornerRadius = 8
    layer?.borderWidth = 1
    paintLayer = {
      $0.borderColor = NSColor.controlAccentColor.withAlphaComponent(0.5).cgColor
      $0.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.08).cgColor
    }

    let total = question.questions.count
    let progress = total > 1 ? "Question \(question.index + 1)/\(total)" : "Question"
    let headerLabel = NSTextField(
      labelWithString: current.header.isEmpty ? progress : "\(progress) · \(current.header)")
    headerLabel.font = .systemFont(ofSize: 11, weight: .semibold)
    headerLabel.textColor = .secondaryLabelColor
    headerLabel.lineBreakMode = .byTruncatingTail
    headerLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

    let questionLabel = NSTextField(wrappingLabelWithString: current.question)
    questionLabel.font = .systemFont(ofSize: 13, weight: .medium)
    questionLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

    var rows: [NSView] = [headerLabel, questionLabel]
    for (index, option) in current.options.enumerated() {
      rows.append(
        optionView(
          option, index: index, multiSelect: current.multiSelect,
          ticked: question.ticked.contains(index),
          previewOpen: question.previewsOpen.contains(index)))
    }
    // The last option, and the only one the agent did not write. Its placeholder is the whole
    // of the instruction: a field standing under the options says what it is for by being one.
    // Every other answer on this card is a click, so the one that is sent with a key has to say
    // which key — and the placeholder is where it says it, because that is the state the reader
    // is in when the question is still "how do I answer this in my own words". A mark at the
    // field's trailing edge was built first and is the wrong way round: it can only appear once
    // there is something to send, which is after the moment it was needed. The CLI says the same
    // thing in a line of key hints under its list, a row of text a window of buttons has no
    // place for.
    otherField.placeholderString = "Other — type your own answer, ⏎ to send"
    otherField.stringValue = question.other
    otherField.delegate = self
    otherField.font = .systemFont(ofSize: 12)
    otherField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    if current.allowsOther { rows.append(otherField) }

    let skip = NSButton(title: "Skip", target: self, action: #selector(skipClicked))
    skip.bezelStyle = .rounded
    skip.controlSize = .small

    var actions: [NSView] = [skip]
    if current.multiSelect {
      // Nothing to send is what Skip already says, so the button that sends stays off until
      // there is something to send and the two never mean the same thing. A line in the Other
      // row is something to send: it is an answer on its own, ticks or no ticks.
      let done = NSButton(title: "Done", target: self, action: #selector(doneClicked))
      done.bezelStyle = .rounded
      done.controlSize = .small
      doneButton = done
      actions.insert(done, at: 0)
    }
    let actionRow = NSStackView(views: actions)
    actionRow.orientation = .horizontal
    actionRow.spacing = 6

    refreshDone()

    let stack = NSStackView(views: rows + [actionRow])
    stack.orientation = .vertical
    stack.alignment = .leading
    stack.spacing = 6
    stack.translatesAutoresizingMaskIntoConstraints = false
    addSubview(stack)
    stack.pin(to: self, insets: NSEdgeInsets(top: 10, left: 12, bottom: 10, right: 12))
    // Each option/label spans the card width so descriptions wrap and long labels truncate
    // within the pane instead of widening it (the split holds width at a low priority).
    for row in rows {
      row.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
    }
  }

  private func optionView(
    _ option: QuestionOption, index: Int, multiSelect: Bool, ticked: Bool, previewOpen: Bool
  ) -> NSView {
    let button: NSButton
    if multiSelect {
      button = NSButton(
        checkboxWithTitle: option.label, target: self, action: #selector(optionToggled(_:)))
      button.state = ticked ? .on : .off
    } else {
      button = NSButton(title: option.label, target: self, action: #selector(optionClicked(_:)))
      button.bezelStyle = .rounded
    }
    button.tag = index
    button.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

    var parts: [NSView] = [button]
    if !option.description.isEmpty {
      let description = NSTextField(wrappingLabelWithString: option.description)
      description.font = .systemFont(ofSize: 11)
      description.textColor = .secondaryLabelColor
      description.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
      parts.append(description)
    }
    if !option.preview.isEmpty {
      let disclosure = NSButton(
        title: previewOpen ? "▾ Preview" : "▸ Preview", target: self,
        action: #selector(previewToggled(_:)))
      disclosure.isBordered = false
      disclosure.controlSize = .small
      disclosure.font = .systemFont(ofSize: 10)
      disclosure.contentTintColor = .tertiaryLabelColor
      disclosure.tag = index
      parts.append(disclosure)
      if previewOpen { parts.append(previewBox(option.preview)) }
    }
    guard parts.count > 1 else { return button }
    let group = NSStackView(views: parts)
    group.orientation = .vertical
    group.alignment = .leading
    group.spacing = 2
    return group
  }

  /// The sketch itself. Monospaced, because what the agent draws in one is a box or a tree that
  /// only lines up in a fixed pitch, and unwrapped for the same reason — a rewrapped diagram is
  /// noise, so a line wider than the column clips and the tooltip carries the whole of it. The
  /// same capped, scrolling box a plan gets, at a height that clears the widest of these seen.
  ///
  /// The font and nothing else. SF Mono carries no CJK, so a sketch with Japanese in it falls
  /// back to Hiragino for those runs, whose advance is 1.49 cells against SF Mono's one — and
  /// the box does not close. Putting every glyph back on the grid was built (sizing the fallback
  /// run up so its advance is exactly the two cells a terminal gives a wide glyph) and then
  /// taken out again, because it fixed nothing real: of the nine sketches in this machine's
  /// history that put Japanese inside box drawing, *none* are composed to a whole number of
  /// cells in the first place — four lean to the terminal's convention, one to counting
  /// characters, four to neither. A renderer cannot align what was not aligned when it was
  /// written, and the mechanism only paid off for art that had to be checked by script to
  /// compose. What is left is the half of the sketches that are pure ASCII, which line up in a
  /// monospaced font by themselves, and Japanese prose inside a sketch, which reads correctly
  /// as long as nothing is padded around it.
  private func previewBox(_ preview: String) -> NSView {
    let paragraph = NSMutableParagraphStyle()
    paragraph.lineBreakMode = .byClipping
    let text = NSAttributedString(
      string: preview,
      attributes: [
        .font: NSFont.monospacedSystemFont(ofSize: 10, weight: .regular),
        .foregroundColor: NSColor.secondaryLabelColor,
        .paragraphStyle: paragraph,
      ])
    let box = ScrollBox(
      content: text, maxHeight: 220, bordered: true, inset: NSSize(width: 8, height: 6))
    box.toolTip = preview
    return box
  }

  required init?(coder: NSCoder) { fatalError() }

  @objc private func optionClicked(_ sender: NSButton) {
    guard optionLabels.indices.contains(sender.tag) else { return }
    onAnswer([optionLabels[sender.tag]])
  }
  @objc private func optionToggled(_ sender: NSButton) { onToggleOption(sender.tag) }
  @objc private func previewToggled(_ sender: NSButton) { onTogglePreview(sender.tag) }
  /// Done, and Return in the Other row, are one act: the ticks as the card drew them plus
  /// whatever is in the field. Text present is what puts it in the answer — there is no tick of
  /// its own to set, since a line typed into a box nobody could mistake for anything else is
  /// already the decision a checkbox beside it would be asking for twice.
  @objc private func doneClicked() { onAnswer(tickedLabels + otherLines) }
  @objc private func skipClicked() { onAnswer([]) }

  private var otherLines: [String] {
    let typed = otherField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
    return typed.isEmpty ? [] : [typed]
  }

  // MARK: - The Other row

  func controlTextDidChange(_ notification: Notification) {
    onOther(otherField.stringValue)
    refreshDone()
  }

  /// Done is on while there is an answer to send — which is the same thing Return here refuses
  /// to send without, so the button and the key can never disagree about whether this card has
  /// anything to say.
  private func refreshDone() {
    doneButton?.isEnabled = !(tickedLabels + otherLines).isEmpty
  }

  func control(
    _ control: NSControl, textView: NSTextView, doCommandBy selector: Selector
  ) -> Bool {
    switch selector {
    case #selector(NSResponder.insertNewline(_:)):
      // Nothing typed is what Skip says, and Skip is a button: a bare Return here answers with
      // the ticks if there are any and otherwise does nothing, rather than skipping a question
      // because the field had the focus and the key was pressed.
      let answer = tickedLabels + otherLines
      if answer.isEmpty { return true }
      onAnswer(answer)
      return true
    case #selector(NSResponder.cancelOperation(_:)):
      onEscape()
      return true
    default:
      return false
    }
  }

  /// Whether the field is the one being typed in, and where its caret is — read by the running
  /// column just before it throws this card away, so the card that replaces it can stand in the
  /// same place. The field editor is shared, so both answers are nil once the focus has left.
  var otherFocus: NSRange? {
    guard otherField.currentEditor() != nil else { return nil }
    return otherField.currentEditor()?.selectedRange
  }

  /// Put the focus in the Other row, with the caret where it was (or at the end, for a card
  /// that has just landed).
  func focusOther(selecting range: NSRange? = nil) {
    guard let window, otherField.window === window else { return }
    window.makeFirstResponder(otherField)
    let end = NSRange(location: (otherField.stringValue as NSString).length, length: 0)
    otherField.currentEditor()?.selectedRange = range ?? end
  }
}

/// The agent's own task list: `update_plan`'s plan when the conversation keeps one (`TurnPlan`),
/// and otherwise the engine's own store (see `AgentTask`), read rather than followed through the
/// calls that write it. Either way the transcript carries no line for the calls (see
/// `Transcript.hasOwnCard`); `AgentSession.listedTasks` decides which. Folded it is one row: how far the list has got, and what
/// is in flight. Opened it is what is *left* of the list, capped and scrolling past that like a
/// plan — the store keeps every task the session ever had, and a wall of finished work is not
/// what the card is for; the count carries the finished ones.
///
/// Quiet chrome on purpose. The cards below it — an approval, a question, the type-ahead — are
/// things stopped on you; this one is the agent saying what it is doing, so it borrows the
/// queued card's bordered grey rather than an orange or an accent that would read as a demand.
final class TaskCard: LayerSurface {
  private let onToggle: () -> Void
  private let header = NSStackView()

  init(tasks: [AgentTask], expanded: Bool, onToggle: @escaping () -> Void) {
    self.onToggle = onToggle
    super.init(frame: .zero)
    wantsLayer = true
    layer?.cornerRadius = 6
    layer?.borderWidth = 1
    // The queued card's quiet grey: this one is the agent saying what it is doing, not a demand.
    paintLayer = {
      $0.borderColor = NSColor.separatorColor.cgColor
      $0.backgroundColor = NSColor.quaternarySystemFill.cgColor
    }

    let chevron = NSTextField(labelWithString: expanded ? "▾" : "▸")
    chevron.font = .systemFont(ofSize: 9)
    chevron.textColor = .tertiaryLabelColor

    let done = tasks.filter { $0.status == .completed }.count
    let count = NSTextField(labelWithString: "\(done)/\(tasks.count)")
    count.font = .systemFont(ofSize: 11, weight: .semibold)
    count.textColor = .secondaryLabelColor

    let current = NSTextField(labelWithString: Self.currentLabel(of: tasks))
    current.font = .systemFont(ofSize: 11)
    current.textColor = .secondaryLabelColor
    current.lineBreakMode = .byTruncatingTail
    // Same as the approval card's title: the split holds the pane's width at a low priority, so
    // a long task name must truncate here rather than drag the whole column wider.
    current.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

    let spacer = NSView()
    spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)

    header.setViews([chevron, count, current, spacer], in: .leading)
    header.orientation = .horizontal
    header.alignment = .firstBaseline
    header.spacing = 6

    let stack = NSStackView(views: [header])
    stack.orientation = .vertical
    stack.alignment = .leading
    stack.spacing = 6
    stack.translatesAutoresizingMaskIntoConstraints = false
    addSubview(stack)
    stack.pin(to: self, insets: NSEdgeInsets(top: 8, left: 10, bottom: 8, right: 10))
    header.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true

    guard expanded else { return }
    let list = ScrollBox(
      content: Self.list(of: tasks), maxHeight: 180, bordered: false,
      inset: NSSize(width: 2, height: 4))
    stack.addArrangedSubview(list)
    list.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
  }

  required init?(coder: NSCoder) { fatalError() }

  /// The folded row's second half: what the agent is on now, in the present-tense phrasing the
  /// task carries for it — or, between tasks, what it will pick up next. Nothing to say once a
  /// list is finished, but a finished list has no card (see `AgentSession.hasOpenTasks`).
  static func currentLabel(of tasks: [AgentTask]) -> String {
    if let running = tasks.first(where: { $0.status == .inProgress }) { return running.label }
    return tasks.first { $0.status == .pending }?.label ?? ""
  }

  /// The ids of the tasks that cannot start yet: the ones waiting on something still unfinished.
  /// A `blockedBy` naming a task that has since landed is not a block, which is why this is
  /// resolved against the list rather than read off the field.
  static func blockedIDs(in tasks: [AgentTask]) -> Set<String> {
    let unfinished = Set(tasks.filter { $0.status != .completed }.map(\.id))
    return Set(tasks.filter { $0.blockedBy.contains(where: unfinished.contains) }.map(\.id))
  }

  /// The opened list: what is left to do, each task under its own glyph. Subjects, never the
  /// present-tense phrasing — that belongs to the folded row, and repeating it here would say
  /// the running task twice and move a line's text under it as it started.
  private static func list(of tasks: [AgentTask]) -> NSAttributedString {
    let paragraph = NSMutableParagraphStyle()
    // A tab stop rather than a space after the glyph, so the subjects line up under each other
    // however wide the glyph in front of them is, and a wrapped one keeps that column.
    paragraph.tabStops = [NSTextTab(textAlignment: .left, location: 16)]
    paragraph.headIndent = 16
    paragraph.paragraphSpacing = 3
    paragraph.lineBreakMode = .byWordWrapping

    let blocked = blockedIDs(in: tasks)
    let result = NSMutableAttributedString()
    for task in tasks where task.status != .completed {
      let glyph: String
      let color: NSColor
      let font: NSFont
      switch task.status {
      case .inProgress:
        (glyph, color, font) = ("▸", .labelColor, .systemFont(ofSize: 11, weight: .semibold))
      case .pending where blocked.contains(task.id):
        // Waiting on another task, not on you: the glyph says so, so a list that looks stalled
        // reads as ordered rather than stuck.
        (glyph, color, font) = ("⊘", .tertiaryLabelColor, .systemFont(ofSize: 11))
      case .pending, .completed:
        (glyph, color, font) = ("☐", .secondaryLabelColor, .systemFont(ofSize: 11))
      }
      if result.length > 0 { result.append(NSAttributedString(string: "\n")) }
      result.append(
        NSAttributedString(
          string: "\(glyph)\t\(task.subject)",
          attributes: [.font: font, .foregroundColor: color, .paragraphStyle: paragraph]))
      if let note = task.note {
        result.append(
          NSAttributedString(
            string: " — \(note)",
            attributes: [
              .font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor.tertiaryLabelColor,
              .paragraphStyle: paragraph,
            ]))
      }
    }
    return result
  }

  /// What a plan step handed to a side session says of it: the session's short name, and — when
  /// a session of that name was started by this one — what it is doing, in the rail's terms.
  static func sessionNote(name: String, state: String?) -> String {
    state.map { "\(name) · \($0)" } ?? name
  }

  /// A side session's state as a plan step shows it — working, waiting, failed or idle, the
  /// states the rail draws a row in. A card waiting on you outranks the work behind it, as on
  /// the rail.
  static func stepState(of session: AgentSession) -> String {
    switch session.railState {
    case .needsAttention, .signedOut: return "waiting"
    case .failed: return session.isWorking ? "working" : "failed"
    case .running: return "working"
    case .idle: return session.isWorking ? "working" : "idle"
    }
  }

  /// The header is the disclosure — the whole of it, not a chevron to hit. A click inside the
  /// opened list never arrives here: the text view takes it, so the list stays selectable.
  override func mouseDown(with event: NSEvent) {
    onToggle()
  }

  override func resetCursorRects() {
    addCursorRect(convert(header.bounds, from: header), cursor: .pointingHand)
  }
}
