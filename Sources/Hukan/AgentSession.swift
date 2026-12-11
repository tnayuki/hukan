import AppKit
import Foundation

/// One choice offered by an `AskUserQuestion`.
struct QuestionOption {
  let label: String
  let description: String
  /// What choosing this would look like — a sketch the agent draws, in practice a few lines of
  /// monospaced ASCII. Where `description` says what the option means, this shows it, which is
  /// why the card gives it a block of its own rather than another line of prose. Usually empty.
  let preview: String
}

/// One question the agent is asking, with its options.
struct AgentQuestion {
  let header: String
  let question: String
  let options: [QuestionOption]
  /// Whether more than one option may be chosen. The picks come back as one comma-joined
  /// answer, so the line the model reads is the same shape either way.
  let multiSelect: Bool

  /// The ticked options' labels, in the order the agent offered them rather than the order they
  /// were ticked, so the answer reads the way the question did. Shared by the card's own Done
  /// and by its Other row, whose line goes out after the ticks rather than instead of them.
  func labels(ticked: Set<Int>) -> [String] {
    options.indices.filter(ticked.contains).map { options[$0].label }
  }
}

/// An `AskUserQuestion` in flight. The questions are shown one at a time and answers accumulate;
/// once the last is answered the whole set goes back to the model at once. It arrives as a
/// `can_use_tool` request (stdio has no real dialog channel), so it is a distinct kind of pending
/// decision from a plain tool approval — options, not allow/deny.
struct PendingQuestion {
  let requestID: String
  let questions: [AgentQuestion]
  var answers: [(header: String, label: String)] = []
  var index: Int = 0
  /// The card's work in progress — which options are ticked, and which previews are open. It
  /// lives here rather than in the card because the running column rebuilds its cards on every
  /// state change, and an FSEvents batch arriving mid-answer would otherwise clear the ticks
  /// under you. Both are indexes into the current question's options, so both reset as the set
  /// advances (see `answerQuestion`).
  var ticked: Set<Int> = []
  var previewsOpen: Set<Int> = []
  /// Your own words, typed into the card's last row — the answer no option offered. It is here
  /// for the reason the ticks are: the card is rebuilt under you. It resets with them as the
  /// set advances, and it is not an index but a text, which is why the card writes it back on
  /// every keystroke without asking for a redraw (see `setQuestionOther`).
  var other: String = ""
  var current: AgentQuestion { questions[index] }
}

/// A tool call the agent is blocked on, waiting for a decision from you.
struct PendingApproval {
  let requestID: String
  let toolName: String
  let title: String
  let detail: String
  /// Echoed back verbatim on allow. The protocol allows editing the call before it runs,
  /// which is where an "edit and allow" affordance would attach.
  let input: [String: Any]
}

/// A browser tool call stopped on the card that asks whether the agent may have the tab. Not a
/// `can_use_tool`: the call is one of hukan's own (`HukanMCP`), held open on the stream until
/// `decide` runs, which is what lets the answer be made once for the tab rather than once per call.
struct PendingGrant {
  let tabID: UUID
  let title: String
  let url: String
  /// What the call needs — reading, or driving — which is what the card's question names.
  let level: BrowserGrant.Level
  /// The tab does not exist yet: `browser_open` is asking to make one at `url` and have it. The
  /// card asks about opening rather than reading, and the answer decides what the new tab is
  /// shared for.
  var opening = false
  /// The tab is a virtual machine rather than a page: the card asks whether the agent may use it
  /// at all — run commands in it, move files in and out, look at its screen — since a command run
  /// is never only a read. The level asked for is always `.drive`.
  var machine = false
  /// With `machine`: the machine is to be deleted, which is asked on its own every time — using
  /// a machine is not consent to throw away what was done in it.
  var closing = false
  /// With `machine`: the machine is to be made a template named `url`, asked on its own for the
  /// same reason — what is in it becomes what every later copy starts from.
  var saving = false
  /// With `machine`: the machine is to be stopped, asked on its own every time — someone may be
  /// working in it, and using a machine is not consent to have it taken away from under them.
  var stopping = false
  /// Not a tab at all: the agent proposes a side session (`start_session`'s "own_initiative"),
  /// `title` naming it and `url` carrying its brief. Asked in every permission mode — a proposal
  /// is the agent asking whether to do something nobody told it to, which no mode answers.
  var proposal = false
  /// With `proposal`: "offer" — the person named the task, and the card asks where it is done,
  /// here or in a session of its own. Declining means here.
  var offer = false
  /// Not a tab either: the agent asks to act on a session through `ccd_session_mgmt` — archive,
  /// delete, rename, a more permissive mode — and the card asks the person whether it may. Allowing
  /// answers `.drive`.
  var consent: SessionConsent? = nil
  /// Answered exactly once: the level granted, or nil for declined.
  let decide: (BrowserGrant.Level?) -> Void
}

/// What a session-management card asks (`PendingGrant.consent`): the act on the named session in
/// plain words, a line on what it does and does not do, and the button that agrees.
struct SessionConsent {
  /// The act as a verb phrase the card and the note both use: `archive “Fix the build”`.
  let act: String
  /// What the act does — and, where someone could fear it, what it leaves alone.
  let detail: String
  /// The agreeing button's title.
  let confirm: String
  /// Whether agreeing loses something for good, which the button's style says.
  var destructive = false
}

/// A line typed ahead while the agent was mid-turn, held as the pair the send handed over —
/// its text and whatever was attached to it, not one flattened string. Flattening was the bug:
/// a pasted screenshot became a `/var/folders` path in the message body, so the agent got a
/// path to read instead of the picture, and the path outlived the temp file in the transcript.
struct QueuedMessage {
  let text: String
  let attachments: [Attachment]

  /// Text with the attachment paths appended — the lossy form, and the only place it is still
  /// used: restorable state keeps strings, so a line that has to survive a quit carries its
  /// files as paths, which for a real file still opens next launch.
  var flattened: String {
    guard !attachments.isEmpty else { return text }
    return [text, attachments.map(\.path).joined(separator: "\n")]
      .filter { !$0.isEmpty }
      .joined(separator: "\n\n")
  }
}

/// One agent running under `claude -p`.
final class AgentSession {
  /// The permission mode a fresh session launches in. `auto` lets the engine decide per tool,
  /// which is what keeps parallel agents moving without a card for every step; it degrades to
  /// Ask where the engine's rollout gate is off (see `PermissionMode`). The save filter keys
  /// on this so a session left at the default is not needlessly persisted.
  static let defaultPermissionMode: PermissionMode = .auto

  /// The engine's session id for the conversation this session holds: what it is launched with
  /// (`--session-id`, `--resume`), the name of its transcript, and the key of everything hukan
  /// keeps about it. Not fixed: a reset (`ConversationReset`) replaces the conversation under a
  /// running engine, and the session takes the new conversation's id from then on, staying the same
  /// row to the person — the desktop app's reading of `/clear`. Going back to a previous
  /// conversation is the same move the other way (`resumePreviousConversation`). Whatever is keyed
  /// by it moves with it through `onConversationChange`.
  private(set) var id: UUID
  /// The conversations a reset replaced under this session, oldest first — its notes' record of
  /// them (`SessionNote.previousConversations`).
  var previousConversationIDs: [UUID] = [] {
    didSet { if previousConversationIDs != oldValue { onNoteChange?() } }
  }
  /// Whether `id` names this session: its id, or one it held before a reset. What an outside
  /// client or a script was handed before the reset still reaches the row it named.
  func answers(to id: UUID) -> Bool { self.id == id || previousConversationIDs.contains(id) }
  /// The session's id changed, from the one given: everything keyed by it is to move to `id`.
  var onConversationChange: ((_ previous: UUID) -> Void)?
  /// A reset has arrived and the new conversation's id has not yet: the next event to carry
  /// another `session_id` names it (see `ConversationReset`).
  private var pendingReset: ConversationReset?
  /// When the agent creates a worktree mid-session its working location moves,
  /// so this cannot be fixed at creation time.
  var worktreeID: UUID
  /// The worktree this session stood in when git stopped listing it — set when the session is
  /// put on the main checkout instead of leaving with the worktree (see
  /// `Workspace.strandSessions`). It is what the row still names, struck through, and where the
  /// transcript goes on living: `EnterWorktree` filed it under that checkout and nothing moves it
  /// back. Cleared when the session moves to a worktree that is there.
  var goneWorktree: GoneWorktree?
  var state: RunState = .idle

  /// When this session last emitted anything — a fragment of output (`append`) or an
  /// approval/question landing. Seeded from the transcript's modification time on discovery,
  /// then bumped on genuine activity. No longer the rail's sort key (that is `lastInstructedAt`);
  /// it picks the fallback session when a selection is lost (`selectedSession`), orders the
  /// search-results list, and stamps the status readout's "… ago".
  var updatedAt = Date.distantPast

  /// When you last gave this session an instruction (a composer send). This — not `updatedAt` —
  /// orders the rail, so the order reflects what you most recently delegated and holds still
  /// while an agent works, instead of churning as the chattiest one streams. The cost, accepted
  /// deliberately: a session you instructed long ago but which is working or waiting now sinks
  /// by its instruction time — its dot and its notification are what reach you, not its position.
  /// Seeded from the transcript mtime for a restored session (a proxy until you send), then set
  /// precisely on each send — and on each message the engine replays from Remote Control or from
  /// another session, which are instructions too. `/login` and a dropped signed-out send do not
  /// count.
  var lastInstructedAt = Date.distantPast {
    didSet { if lastInstructedAt != oldValue { onNoteChange?() } }
  }

  /// Something the session's note is made of changed — its tags, origin, instruction stamp or
  /// composer choices (`SessionNote`). The workspace holding it saves.
  var onNoteChange: (() -> Void)?

  /// How long ago `date` was, at the coarsest unit that still says something — `12s`, `3m`, `5h`,
  /// `2d` — or nil for the distant past, which is a session nobody has instructed yet. The rail's
  /// rows and `hukan status` share it, so a row and its line in a dump never disagree.
  static func age(since date: Date, at now: Date = Date()) -> String? {
    guard date != .distantPast else { return nil }
    let seconds = max(Int(now.timeIntervalSince(date)), 0)
    switch seconds {
    case ..<60: return "\(seconds)s"
    case ..<3600: return "\(seconds / 60)m"
    case ..<86400: return "\(seconds / 3600)h"
    default: return "\(seconds / 86400)d"
    }
  }
  /// A restored UUID has not been reattached with `claude --resume` yet. Showing it with
  /// the same face as a live session would be a lie, so keep them distinct.
  var isDetached = false

  /// Where this session's conversation is branched from, until the branch has been taken.
  ///
  /// A fork is a one-shot launch shape, not a standing property: the first `start` hands it to
  /// the engine, which writes the copied conversation into *this* session's transcript, and from
  /// then on it is an ordinary session that resumes its own file. Clearing it on that first
  /// launch is what keeps a later restart from branching the source a second time on top of the
  /// work already done here.
  var forkOrigin: ClaudeSession.ForkPoint?

  /// Where this session's own conversation is to be cut back to, until the cut has been made.
  ///
  /// Like `forkOrigin`, a one-shot launch shape: the engine resumes the transcript truncated at
  /// this record and writes what follows as a new branch of the same file, so every later launch
  /// loads the rolled-back conversation on its own and this must not be passed again. Nothing is
  /// deleted — the abandoned messages stay in the jsonl, simply no longer reachable from its tip
  /// (see `ClaudeSessionStore.liveBranch`).
  var rollbackAnchor: String?

  /// The uuid of the last transcript record on this conversation's branch — the point a fork
  /// started from the next message would truncate at. Nil only while there is genuinely nothing
  /// above: a conversation with no branch point is exactly the case where forking would produce
  /// an empty session rather than a branch.
  ///
  /// A running engine reports it as it writes (`assistant` events), but a conversation carried
  /// across a relaunch was written by an engine this window never heard, so the tip has to come
  /// off the file as well — `historyCursor`'s, which is the same record the engine will hang the
  /// next message off. Without that the first message sent to a reopened session went down
  /// unanchored and drew no `…`, with the whole conversation it could have been cut back to
  /// sitting above it.
  private(set) var lastRecordUUID: String?

  /// This conversation's user messages in order, each with its own uuid and the record it hangs
  /// off. A fork names the record *before* a message (that is what `--resume-session-at` keeps)
  /// while a rewind names the message itself, so one has to be looked up from the other — and
  /// the `…` menu only ever carries the anchor.
  ///
  /// Filled from both directions: the engine replays every message hukan sends, and a restored
  /// conversation carries the uuids off disk. Kept in order rather than as a map because a
  /// rollback has to leave the *preceding* message as the newest one, which a map cannot say.
  private var userMessages: [(anchor: String?, uuid: String)] = []

  /// The newest user message hukan knows of, which is what the engine wants as proof that no
  /// later turn is being cut away unseen. Nil before the first message of the session.
  private var lastUserMessageUUID: String? { userMessages.last?.uuid }

  /// This row came off Claude Code's registry rather than off a transcript — a `claude` started
  /// outside this window, listed while its process was alive and before it had written anything
  /// (see `Workspace.adoptRegisteredSessions`). It marks the two things nothing else answers
  /// for: once the hold lifts, a row that left no transcript behind was never a conversation and
  /// goes with its process — where a New Session opened here by hand is someone's intent and
  /// stays — and until the transcript arrives there is nobody to read a name off, so the row is
  /// what `syncTranscriptWatcher()` is waiting for.
  var isRegistryBorn = false

  /// A live pid in another process — a second hukan, a terminal `claude --resume`, or a crash
  /// orphan whose pid is still alive — that already owns this session id. Spawning a second
  /// engine on the same transcript would be two claudes writing one file, so hukan refuses:
  /// a held session shows greyed and unstartable, though its transcript still reads and searches
  /// from disk. Set by `markHeldElsewhere`; cleared on the holder's exit (watched directly, so
  /// the hold lifts on its own) or on a successful start of our own. The rail and scripting read
  /// it; they never set it.
  private(set) var heldByPID: pid_t?
  /// Fired whenever `heldByPID` changes, so the rail can re-grey the row. Distinct from
  /// `onStateChange`, which is wired only on a session the window has attached — the held state
  /// must show on a session nobody has selected, so this is wired on every session.
  var onHeldChange: (() -> Void)?
  /// Watches `heldByPID` for exit. Kept alive for the duration of the hold, cancelled when it
  /// lifts. A `DispatchSourceProcess.exit` fires on the holder's death whether it exits cleanly
  /// or crashes — it is the kernel's notification, not a file being removed — which is exactly
  /// the release edge the registry-directory watch would miss on a crash.
  private var holderExitSource: DispatchSourceProcess?

  /// What the session is for, taken from the first thing asked of it. The session is what
  /// the rail lists, so it needs a name of its own — the worktree is only where it happens
  /// to be working.
  var title: String?
  /// Whether this engine has been asked for that name yet (see `askForTitle`). Per process,
  /// since the engine answers from what it holds.
  private var titleAsked = false

  /// Estimated USD spent by this session, summed from the transcript's recorded token `usage`
  /// via `Pricing`. Nil until history loads or a turn ends with priceable usage. On a
  /// subscription no dollars are actually billed — this is the "if it were API-metered" figure,
  /// shown in the conversation header. Set from `history.costUSD` on load and recomputed from
  /// disk at each turn's `result` (the engine writes usage per assistant record as it goes).
  var costUSD: Double?
  /// True when the estimate omitted a real message whose model `Pricing` couldn't price, so the
  /// figure is a floor — shown with a `~` prefix. False in the common all-known-models case.
  var costApproximate = false
  /// Token counts behind the cost, shown in the header's tooltip. Nil until history loads.
  var costTokens: ClaudeSessionStore.TokenTotals?
  /// The same counts split by the model that produced them (resolved id → totals), for the
  /// tooltip's per-model breakdown. Empty until history loads.
  var costTokensByModel: [String: ClaudeSessionStore.TokenTotals] = [:]

  /// The checkout this session's transcript is filed under in Claude Code's store, kept so the
  /// reads of that file — the cost, the subagents, the title, and whether a stopped engine left
  /// anything to `--resume` — need no URL threaded through by the window. It follows the engine
  /// rather than the rail: `EnterWorktree` and `ExitWorktree` move the transcript along with the
  /// working directory, so their results move this too (`apply`), and a stranded session's file
  /// stays under the gone checkout whichever checkout it is started from (`start`). While it
  /// stayed at the checkout a session was started in, a stop after `EnterWorktree` found no file
  /// there and left the row on the green check, and the next send opened a fresh conversation
  /// rather than resuming this one.
  private(set) var lastKnownWorktree: URL?

  /// Per-session choices shown in the composer. Both apply at launch (`--model`,
  /// `--permission-mode`) and can be changed on a live session, so a picker is honest at any
  /// point in the conversation, not just before the first message.
  var model = "default" {
    didSet { if model != oldValue { onNoteChange?() } }
  }
  var permissionMode: PermissionMode = AgentSession.defaultPermissionMode {
    didSet { if permissionMode != oldValue { onNoteChange?() } }
  }
  /// The model the engine reported running (a resolved id like `claude-sonnet-5`), from
  /// system/init. Drives the picker's display so it shows what is actually running — in
  /// particular the model the engine remembered across a resume, which our default would not.
  var reportedModel: String? {
    didSet { if reportedModel != oldValue { onNoteChange?() } }
  }
  /// Reasoning effort passed as `--effort`. Launch-only (no runtime control), so a change lands
  /// the next time the session starts — which the app's restart makes easy.
  var effort = "default" {
    didSet { if effort != oldValue { onNoteChange?() } }
  }

  /// The models the engine advertised for this session (from its initialize reply). Empty until
  /// the session has connected; the picker falls back to a small fixed list until then.
  private(set) var availableModels: [ClaudeModel] = []

  /// The slash commands the engine advertised for this session, from the same reply — its
  /// built-ins and every skill and user command it found, in one list. Empty until the session
  /// has connected, which is why the window keeps the last one it saw and seeds it in: the moment
  /// a completion is most wanted is the first `/` typed into a session that has not started yet.
  private(set) var availableCommands: [ClaudeCommand] = []

  /// Whether `availableCommands` is this session's own engine's answer rather than the window's
  /// seed. Only a seed may be replaced by another seed.
  private var hasOwnCommands = false

  /// What the engine says about Remote Control, from that same reply.
  ///
  /// This is a fact about the *install*, not about this conversation — every session in a window
  /// talks to the same `claude` — so the window seeds it across, exactly as it does the slash
  /// command list, and the first engine up answers for the rest. That is what lets the header
  /// show the control on a session that has not started: whether the bridge exists is knowable
  /// without an engine of one's own, and hiding it until this session had spoken meant the
  /// feature could not be found at all. Whether it can be *used* right now is a separate
  /// question, which `hasLiveEngine` answers.
  /// Internal rather than `private(set)` so tests can seed it, as `tasks` is.
  var remoteControl: ClaudeRemoteControl?

  /// Where the bridge stands for this session. Reset to `.off` whenever the engine goes: a bridge
  /// belongs to a live process, so a state carried across a restart would claim a phone can reach
  /// a conversation nothing is holding.
  var bridgeState: ClaudeBridgeState = .off

  /// Set while a `remote_control` request is in flight, so a second press cannot stack two. The
  /// engine answers before its first `bridge_state` arrives, which is why this is not simply read
  /// off `bridgeState` — between the two there is a beat with no other sign anything is happening.
  var isSettingRemoteControl = false

  /// Where this conversation can be reached while the bridge is up — `session_url` from the
  /// `remote_control` reply, the claude.ai/code address for this session.
  ///
  /// It is the one thing in that reply worth keeping. The bridge's *state* arrives continuously
  /// as `bridge_state`, so holding an id beside it would be a second account of one thing — but
  /// the address is not a state, it is the answer to "so how do I get there from my phone", and
  /// nothing else on the stream ever says it. The engine treats it as required for a successful
  /// enable, so its absence is a bridge that came up with no way in.
  private(set) var remoteControlURL: URL?

  /// The address this conversation has already been told about, so the note is written once per
  /// bridge rather than on every reconnect the engine makes on its own.
  private var announcedRemoteControlURL: URL?

  /// The account this session's engine is signed in as. Seeded across the window like the command
  /// list, since one window talks to one login.
  var accountEmail: String?

  /// Type-ahead held while the agent is mid-turn. Writing a `user` message into a turn the
  /// engine is still working would race it; instead these queue and flush one at a time as
  /// each turn ends. Shown above the composer so a queued line is never invisible.
  private(set) var queuedMessages: [QueuedMessage] = []

  /// The composer's unsent text, held per session so switching conversations swaps the draft
  /// with the transcript and a restart puts it back. The controller owns the field and mirrors
  /// every edit here; the session only stores it (and it rides the same disk path as the queue).
  var draft: String = ""

  /// The session that started this one through `start_session`, if one did (see `SessionOrigin`).
  /// Kept with the session's notes like the tags, since nothing on disk outside hukan knows of it.
  var origin: SessionOrigin? {
    didSet { if origin != oldValue { onNoteChange?() } }
  }

  /// Whose message opened the turn now running — the person's, another session's, or one of
  /// hukan's own reports from the sessions this one started. A turn the person did not open may
  /// not start a session on its own say (see `SessionOrigin`), which is what keeps one agent's
  /// words from setting off a chain of sessions nobody asked for.
  private(set) var turnInput: TurnInput = .person

  /// A turn ended: what its final message said (the `result` the engine closes it with), and
  /// whether it failed. The window passes the report to the session that started this one.
  var onTurnEnded: ((_ report: String?, _ failed: Bool) -> Void)?

  /// What the sessions this one started reported while it could not be told — mid-turn, or with
  /// one of them still working. Delivered in one message when it next can be (see
  /// `WorkspaceWindow.wakeIfSettled`). Not saved: a report waiting through a restart would be
  /// about a turn the person has long since read for themselves.
  var sideNotes: [SideNote] = []

  /// The side sessions found waiting on the person that the last report already named, so a card
  /// that stays up does not continue this session over and over.
  var announcedWaiting: Set<UUID> = []

  /// How many times this session was continued with reports since the person last spoke to it
  /// (see `SideSessionReports.wakeCap`).
  var wakesSincePerson = 0

  /// Whether a turn of this session has ended since it was made — what a side session's starter
  /// is owed a report of even when it never gets that far (`onEngineFailed`).
  private(set) var hasEndedTurn = false

  /// The engine went away on its own, with what it said on the way out.
  var onEngineFailed: ((String) -> Void)?

  /// What the session is labelled with on the rail — `kind: value` strings, set by the agent
  /// through the hosted `set_tags` or by hand from the rail (see `SessionTags`). Kept with the
  /// session's notes (`SessionNotesStore`), since nothing on disk outside hukan knows of it.
  private(set) var tags: [String] = [] {
    didSet { onNoteChange?() }
  }
  /// The agent changed the tags, so the rail has a row to redraw and the window state to save.
  /// Only the agent's change is reported here: the window makes the others itself.
  var onTagsChange: (() -> Void)?

  /// Replace the tags with `tags`, normalised; whether that changed anything. A list that comes out
  /// the same is not a change, so the agent re-stating its tags costs no reload.
  @discardableResult
  func setTags(_ tags: [String]) -> Bool {
    let normalized = SessionTags.normalized(tags)
    guard normalized != self.tags else { return false }
    self.tags = normalized
    return true
  }

  /// The pull requests this session is bound to (`ccd_pr`'s `bind_pr`), canonical URLs in the
  /// order they were bound. Kept with the session's notes like the tags, and drawn beside them, but
  /// a list of its own: each is checked to be a pull request of the checkout's origin before it is
  /// taken, which a free-form tag never is (`PullRequestBinding`).
  var pullRequests: [String] = [] {
    didSet { if pullRequests != oldValue { onNoteChange?() } }
  }

  /// True from the moment a message is delivered until the engine's `result`. This is the
  /// queue gate, and it is deliberately *not* `state == .running`: `start()` sets `.running`
  /// optimistically before any turn exists, so gating on it would trap the first message
  /// forever. A turn is active only once something has actually been sent.
  private(set) var isTurnActive = false

  /// The subagents and workflows this engine has running, by task id — started with
  /// `system/task_started`, retired by the `task_notification` that reports how each ended. One
  /// launched in the background outlives the turn that launched it: the turn's `result` arrives
  /// while it is still working, and the engine opens a turn of its own to hand the model what it
  /// found. Only agents are counted. A backgrounded shell (`local_bash`) is often a server meant
  /// to run until someone stops it, and a row that stayed busy for as long as `npm run dev` does
  /// would say nothing about the agent.
  private var backgroundTasks: [RunningSubagent] = []

  /// One subagent at work, as the parent's row reports it: what it was sent to do, and the last
  /// tool the engine's progress said it used — the one fact about it that moves while it runs.
  struct RunningSubagent: Equatable {
    let id: String
    var description: String
    var lastTool: String?
  }
  /// The subagents running now, in the order they were started.
  var runningSubagents: [RunningSubagent] { backgroundTasks }

  /// The worktrees this session's subagents made (`isolation: "worktree"`), newest first, as
  /// `subagents/*.meta.json` records them — re-read when a subagent starts or reports, and when the
  /// session is opened, so the parent's row can say where its work went. Only paths: which of them
  /// git still lists is the workspace's to answer.
  private(set) var subagentWorktrees: [URL] = []

  /// The conversation of the subagent the tool call `toolUseID` launched, rendered for its place
  /// inside that call: read from the engine's record of it when the call is opened, which is the
  /// one moment it is wanted. Its first message is the prompt the call already shows above it, so
  /// it is left out; and its messages carry no fork or rollback anchor, that conversation not
  /// being this session's to cut.
  func subagentTranscript(forToolUseID toolUseID: String) -> NSAttributedString? {
    guard let home = lastKnownWorktree,
      let history = ClaudeSessionStore.subagentHistory(of: id, toolUseID: toolUseID, worktree: home)
    else { return nil }
    var records = history.records.map {
      HistoryRecord(kind: $0.kind, stamp: $0.stamp, toolUseID: $0.toolUseID, images: $0.images)
    }
    if case .userText = records.first?.kind { records.removeFirst() }
    return Transcript.render(records)
  }

  /// What a render of this session's conversation hands an `Agent` call to open its subagent with.
  private var subagentRenderer: (String) -> NSAttributedString? {
    { [weak self] toolUseID in self?.subagentTranscript(forToolUseID: toolUseID) }
  }

  /// Read the subagents' records again, off the main thread.
  func refreshSubagents() {
    guard !isSideChat, let home = lastKnownWorktree else { return }
    let id = self.id
    DispatchQueue.global(qos: .utility).async { [weak self] in
      let worktrees = ClaudeSessionStore.subagents(of: id, worktree: home).compactMap(\.worktree)
      DispatchQueue.main.async {
        guard let self, worktrees != self.subagentWorktrees else { return }
        self.subagentWorktrees = worktrees
        self.onStateChange?()
      }
    }
  }

  /// Whether the agent has anything in flight — a turn, or a subagent a finished turn left
  /// running. This is what the rail reads as working; `isTurnActive` stays the queue gate and the
  /// interrupt's, since a line sent while only a subagent runs goes straight to the engine.
  var isWorking: Bool { isTurnActive || !backgroundTasks.isEmpty }

  /// Set while an interrupt we asked for is in flight, so the `error_during_execution` result
  /// the engine ends the cut turn with reads as "we stopped it", not "it crashed".
  private var interruptedTurn = false

  /// Set between the last background subagent's report, with no turn in flight, and the turn the
  /// engine opens to hand the model its result — or the grace below running out without one. The
  /// dot reads it as work: the session is about to go on, and the check in between is a flash.
  private var subagentHandoff = false

  /// Set when this turn has already put its own failure in the transcript — an API error, which
  /// the engine reports as a message before it reports it as a result. The result then marks the
  /// session without saying it a second time: two red lines for one failure is the reason said
  /// twice, and the engine's own sentence is the better of them.
  private var turnReportedFailure = false

  /// Set once this turn has said that a request is being retried. The engine retries ten times
  /// with a growing delay, so the nine after the first would only say it again.
  private var turnReportedRetry = false

  /// Set by a stop-button interrupt and read once, by the `flushQueue` that the cut turn's
  /// `result` runs: type-ahead survives the stop, but the stop must not send it. A redirecting
  /// send leaves this false, since there the queued line is precisely what has to go out next.
  private var queueHeldByInterrupt = false

  /// True once a user message has actually gone to the engine. A New Session is started eagerly
  /// just to read the model roster, before anything is sent; until this flips it has written no
  /// transcript, so a launch-only change (effort) can respawn it fresh rather than wait.
  private(set) var hasSent = false

  /// Set between asking the current process to exit and its `onExit`, when that exit is a
  /// deliberate respawn to pick up a launch-only setting on a not-yet-sent session — not a real
  /// termination. Keeps `onExit` from marking the session detached (there is no transcript to
  /// `--resume`), so the next send opens a fresh `--session-id` carrying the new setting.
  private var pendingEffortRestart = false
  /// Set between `restart()`'s terminate and its `onExit`: the exit is a deliberate cycle, so the
  /// session comes straight back (resuming the transcript it just flushed) instead of settling
  /// idle. Unlike `pendingEffortRestart` this leaves the session detached — there is a transcript,
  /// so the respawn must `--resume`.
  private var pendingRestart = false
  /// Set between a stop's terminate and its `onExit`: the exit is one we asked for — the person's
  /// stop or a teardown of hukan's own — so `onExit` stays quiet instead of reporting the
  /// SIGTERM/SIGKILL status (143/137) as a crash, and records no `exited`. Read and cleared at the
  /// top of `onExit`, so it never outlives the engine it was asked of.
  private var deliberateStop = false

  // MARK: The rail's dot — four facts (`SessionDot`)

  /// (b) Why the engine is not up. Nil while one is, and on a session nothing is known of. Each
  /// cause is set in one place (`DownReason`), and an engine coming up clears it.
  private(set) var downReason: DownReason?
  /// (c) How the last turn ended: set where a turn's `result` arrives, and nowhere else.
  private(set) var lastTurnEnd: TurnEnd?

  /// The dot, from (a) `runner`, (b), (c) and (d) `railState`.
  var dot: SessionDot {
    SessionDot.make(
      live: runner != nil, held: heldByPID != nil, waiting: railState == .needsAttention,
      working: dotWorks, turnEnd: lastTurnEnd, down: downReason,
      signedOut: state == .signedOut)
  }

  /// Work as the dot shows it: what is in flight, and the handoff from a subagent's report to the
  /// turn that hands the model its result. Not `state == .running`, which an engine brought up with
  /// nothing to say — Restart Session, the reconnect after `/login` — is too.
  var dotWorks: Bool { isWorking || subagentHandoff }

  /// What the window saves of the dot for a relaunch (`Workspace.encodeState`): (a), (b) and (c).
  /// (d) is not saved — a box is read back off the transcript, and a card dies with its engine.
  var dotFacts: DotFacts { DotFacts(up: runner != nil, down: downReason, turnEnd: lastTurnEnd) }

  /// Take back what the window saved. An engine up when the window saved, and not being stopped
  /// by the person, is one hukan took down: quitting stops every engine without a word to the
  /// sessions, and a crash takes them anyway.
  func restoreDown(_ facts: DotFacts) {
    guard runner == nil else { return }
    downReason = facts.down ?? (facts.up ? .takenDown : nil)
    lastTurnEnd = facts.turnEnd
  }

  /// Set between `stop(then:)`'s terminate and its `onExit`: what to do once the process is
  /// actually gone, rather than once it has been asked to go. Deleting the transcript is the one
  /// such act — see `stop(then:)`.
  private var pendingStop: (() -> Void)?

  /// Full history, replayed into the view when you switch away and come back.
  let transcript = NSMutableAttributedString()
  /// Receives only the appended fragment. Replacing the whole text per event is O(n²).
  var onAppend: ((NSAttributedString) -> Void)?
  var onStateChange: (() -> Void)?
  /// The whole transcript changed rather than grew, so the view has to re-read it.
  var onReload: (() -> Void)?
  /// Earlier conversation arrived at the *front* of the transcript — the argument is what was
  /// inserted at offset 0. Unlike `onReload` this must not reset the view: the reader is mid-
  /// scroll near the top, and the view's job is to slide the insertion in under them.
  var onPrepend: ((NSAttributedString) -> Void)?
  /// A span already on screen was rewritten in place — streamed text swapped for its
  /// formatted version. Replacing just the span keeps this off the length of the transcript.
  var onReplace: ((NSRange, NSAttributedString) -> Void)?
  /// A fold toggled somewhere in the middle of the transcript (see `editTranscript`). Unlike
  /// `onReplace` this must not scroll — the reader is looking at the fold, not the tail.
  var onEdit: ((NSRange, NSAttributedString) -> Void)?
  /// The agent moved into a worktree via EnterWorktree, so its location changed.
  var onEnterWorktree: ((URL) -> Void)?
  /// The agent left its worktree via ExitWorktree, so it is back where it was started. The
  /// argument is the engine's original working directory as the result reports it.
  var onExitWorktree: ((URL) -> Void)?
  /// The composer sent `/login` or `/logout` (the bare verb, without the slash). These need a
  /// real TTY for their OAuth/browser flow and cannot run over stream-json, so the window runs
  /// them in a terminal and reconnects the session afterwards.
  var onLoginRequested: ((String) -> Void)?
  /// The engine reported its slash commands. The window keeps them so every other session —
  /// including one that has never started — can complete against the same list.
  var onCommands: (([ClaudeCommand]) -> Void)?
  /// The engine answered for Remote Control. Kept by the window for the same reason the commands
  /// are: it is one fact about the install, and every session in the window shares it.
  var onRemoteControl: ((ClaudeRemoteControl) -> Void)?
  /// The signed-in account, from the same reply. Travels the same way — one login per window.
  var onAccountEmail: ((String) -> Void)?

  /// This session wants to send but has no live process — a new session never started, or a
  /// restored one only ever looked at. The window resolves the worktree and spawns `claude`.
  /// Start is deferred to here (the first send), so creating or selecting a session never spawns
  /// a process nobody is talking to yet.
  var onNeedsStart: (() -> Void)?

  /// Set while the agent sits blocked on a `can_use_tool` request. Something must always clear
  /// it — `resolveApproval`, the turn's `result`, process exit, or sign-out — or the agent
  /// waits forever.
  private(set) var pendingApproval: PendingApproval?

  /// Set while the agent is asking an `AskUserQuestion`. Mutually exclusive with
  /// `pendingApproval` — a `can_use_tool` is one or the other. Must be answered (even a skip
  /// replies), or the agent waits forever, same as an approval.
  private(set) var pendingQuestion: PendingQuestion?

  /// Set while a browser tool call waits on the card asking for its tab. Cleared by
  /// `resolveGrant`, or declined by anything that ends the turn — the same duty the two above
  /// have, since the engine holds the call open until it is answered.
  private(set) var pendingGrant: PendingGrant?

  /// The window's answer to a browser tool call: it holds the desk, and so the tabs of the
  /// worktree this session is in. Every call arrives here, on this session's own stream, which
  /// is what makes "whose tabs" a fact rather than an argument.
  var onBrowserTool: HukanMCP.Handler?

  /// The agent's own task list, as last read from Claude Code's own store. Nothing of hukan's
  /// keeps it — `refreshTasks` re-reads the directory, which is what makes it survive a restart
  /// without being saved anywhere. Internal so tests can seed it.
  var tasks: [AgentTask] = []

  /// Whether the task card is open. UI state, but it belongs to the session and not to the card:
  /// the running column rebuilds its cards on every state change, so a view holding this would
  /// fold itself back the moment the agent did anything. Not saved — each launch starts folded.
  var tasksExpanded = false

  /// Whether there is a task card to show at all. A finished list is not one to show: the work a
  /// list describes ends with every task completed, so the card leaves when the work does — and
  /// a card still standing once the turn ended is the sign the work stopped half-done.
  var hasOpenTasks: Bool { listedTasks.contains { $0.status != .completed } }

  /// The plan `update_plan` keeps (`TurnPlan`), as this conversation's calls have left it — nil
  /// when none has set one. Nothing saves it: it is the calls the stream delivered, or the ones
  /// the transcript holds when the conversation is read back, replayed. Internal so tests can
  /// seed it.
  var turnPlan: TurnPlan?

  /// What each `update_plan` call the stream delivered answered, by its tool-use id. The call
  /// and its `tool_use` block reach hukan separately, in either order; whichever comes first
  /// moves nothing twice — the block moves the plan, and a call arriving after it is answered
  /// with what the block's move said.
  private var planAnswers: [String: TurnPlan.Outcome] = [:]

  /// What moved the plan on the stream since the pane last started over, kept for a history read
  /// that lands after some of it: the read is the file, which may not hold the newest of these
  /// yet (`adoptPlan(read:)`).
  private var livePlanEvents: [TurnPlan.Event] = []

  /// The list the task card draws: `update_plan`'s plan when the conversation keeps one, which is
  /// how Claude 5 models keep a list, and Claude Code's own task store otherwise — older models,
  /// or a session opted into the engine's task tools. A step handed to a side session carries
  /// that session's short name as its note.
  var listedTasks: [AgentTask] {
    guard let turnPlan else { return tasks }
    return turnPlan.steps.enumerated().map { index, step in
      AgentTask(
        id: String(index + 1), subject: step.content, activeForm: "", status: step.status,
        blockedBy: [], note: step.session)
    }
  }

  private func setTurnPlan(_ plan: TurnPlan?) {
    guard plan != turnPlan else { return }
    turnPlan = plan
    onStateChange?()
  }

  /// The `ccd_turn` calls — `update_plan` and `wrap_up` — whose block arrived carrying a
  /// `parent_tool_use_id`: a subagent's, answered with `subagentPlanRefusal` and never applied.
  private var subagentPlanCalls: Set<String> = []

  /// What became of a held call's block: the main conversation's, a subagent's, or none within
  /// `planBlockWait`.
  enum CallBlock {
    case main
    case subagent
    case missing
  }

  /// `ccd_turn` calls that arrived before their block, held until it does (`awaitBlock`).
  private var heldPlanCalls: [String: (CallBlock) -> Void] = [:]

  /// The one place a `ccd_turn` call waits for its block on the stream — matched by the tool-use
  /// id the call's `_meta` names — to learn whose it is. `then` runs once: when the block
  /// arrives (`applyPlanCall`, `applyWrapUpCall`, `notePlanCallOfSubagent`), or with `.missing`
  /// after `planBlockWait`.
  private func awaitBlock(of id: String, _ then: @escaping (CallBlock) -> Void) {
    heldPlanCalls[id] = then
    DispatchQueue.main.asyncAfter(deadline: .now() + Self.planBlockWait) { [weak self] in
      self?.heldPlanCalls.removeValue(forKey: id)?(.missing)
    }
  }

  /// How long a call waits for its block. The engine writes an assistant message to the stream
  /// as each block closes and only then runs the tool, so the block is normally there first and
  /// this bound is only met by a call whose block never comes — a subagent's, when the engine
  /// does not stream subagents' messages. Long enough for a stream backed up behind a burst of
  /// output, short enough that a subagent is not held up noticeably. Settable for tests.
  static var planBlockWait: TimeInterval = 3

  /// The app's answer to a subagent (read off its bundle), for both of the server's tools.
  static let subagentPlanRefusal =
    "Not shown: you are a subagent, and only the main conversation's task list and wrap-up are "
    + "shown. Do not call update_plan or wrap_up again; carry on with your task and report your "
    + "result as usual."

  /// What a call whose block never arrived is told. Every main-conversation call's block is on
  /// the stream, so a missing one is taken as a subagent's — said as a guess, since hukan cannot
  /// see the subagent's messages to be sure.
  static let unseenPlanCallAnswer =
    "Not shown: this call did not appear in the main conversation's messages, so it is taken as "
    + "a subagent's, and only the main conversation's task list and wrap-up are shown. If you "
    + "are the main conversation, make the call again."

  /// An `update_plan` call of this conversation's, as the stream delivered its block. A call held
  /// waiting for it is answered with what it did.
  private func applyPlanCall(id: String?, input: [String: Any]) {
    if let id, planAnswers[id] != nil { return }
    let outcome = TurnPlan.apply(input, to: turnPlan)
    if let id { planAnswers[id] = outcome }
    livePlanEvents.append(.call(id: id, input: input))
    setTurnPlan(outcome.plan)
    if let id { heldPlanCalls.removeValue(forKey: id)?(.main) }
  }

  /// A subagent's `update_plan` or `wrap_up` block: it moves nothing, and its call is refused.
  private func notePlanCallOfSubagent(id: String) {
    subagentPlanCalls.insert(id)
    heldPlanCalls.removeValue(forKey: id)?(.subagent)
  }

  /// A turn ended normally: the step left in progress is checked off — every step, when the
  /// turn holds an accepted `wrap_up` — and that call becomes the box and the status.
  private func endPlanTurn() {
    livePlanEvents.append(.turnEnded)
    setTurnPlan(
      wrapUpReplay.closesTurn ? turnPlan?.closingTurn() : turnPlan?.endingTurn())
    moveWrapUp(.turnEnded)
  }

  // MARK: wrap_up

  /// What `wrap_up` left (`TurnWrapUp.Replay`): the box and the status of the last turn, and the
  /// calls of the turn under way. Like the plan, nothing saves it — it is the same events
  /// replayed, from the stream and from the transcript. Internal so tests can read it.
  private(set) var wrapUpReplay = TurnWrapUp.Replay()

  /// The last turn's wrap-up, standing until a message opens the next turn.
  var turnWrapUp: TurnWrapUp? { wrapUpReplay.shown }

  /// The box was put away without a message — its archive button. Not saved: a session archived
  /// is out of sight, and the box is the last turn's either way.
  private var nextStepDismissed = false

  /// The box above the composer: the last turn's wrap-up when something waits on the person, not
  /// put away, and nothing else is going on — a turn under way, or a card of its own.
  var nextStep: TurnWrapUp? {
    guard let wrapUp = turnWrapUp, wrapUp.showsBox, !nextStepDismissed, !isTurnActive,
      pendingApproval == nil, pendingQuestion == nil, pendingGrant == nil
    else { return nil }
    return wrapUp
  }

  /// The session's status on its rail row: the first sentence of the last turn's recap.
  var wrapUpStatus: String? { turnWrapUp?.status }

  /// Whether the last turn ended on a box: a question for the person, or the agent saying it is
  /// blocked on them. Either way the next move is theirs, `blocked` or not.
  var waitsOnWrapUp: Bool {
    turnWrapUp?.showsBox == true && !nextStepDismissed && state == .idle && !isTurnActive
  }

  /// The state the rail draws: a turn that ended on a box is waiting on the person like a card
  /// is, until a message opens the next turn.
  var railState: RunState { waitsOnWrapUp ? .needsAttention : state }

  /// The box standing was read off the transcript — at launch, on opening the row, from a
  /// rollback's or a fork's read — rather than delivered by the stream of an engine of this run.
  /// What it waits on is old news: it was there before the window last closed.
  private(set) var boxWasRead = false

  /// Waiting on the person since this run began: a card, or a box the stream delivered. A box only
  /// read back is not news to the session that started this one, and continuing that session over
  /// it would bring its engine up and run a turn nobody asked for, at every relaunch.
  var waitsAfresh: Bool { state == .needsAttention || (waitsOnWrapUp && !boxWasRead) }

  /// The `wrap_up` calls whose block the stream delivered as the main conversation's.
  private var wrapUpBlocks: Set<String> = []

  private func moveWrapUp(_ event: TurnPlan.Event) {
    let before = wrapUpReplay.shown
    wrapUpReplay.apply(event)
    if wrapUpReplay.shown != before {
      nextStepDismissed = false
      boxWasRead = false
      onStateChange?()
    }
  }

  /// A `wrap_up` call of this conversation's, as the stream delivered its block — never a
  /// subagent's (`notePlanCallOfSubagent`). The box waits for the turn to end, and the plan's
  /// check-off with it: the turn it closes checks off the whole list (`endPlanTurn`).
  private func applyWrapUpCall(id: String?, input: [String: Any]) {
    livePlanEvents.append(.wrapUp(id: id, input: input))
    moveWrapUp(.wrapUp(id: id, input: input))
    if let id {
      wrapUpBlocks.insert(id)
      heldPlanCalls.removeValue(forKey: id)?(.main)
    }
  }

  /// A message opened a turn: the box and the status of the one before go.
  func notePrompted() {
    livePlanEvents.append(.prompted)
    moveWrapUp(.prompted)
  }

  /// Whether the tail read below has been asked for, so a discovery pass reads each transcript's
  /// tail once.
  var hasAskedForWrapUpPreview = false

  /// Take the last turn's wrap-up off the end of the transcript, for the rail, before the
  /// session has been opened (`ClaudeSessionStore.wrapUpTail`). Ignored once anything fuller has
  /// spoken — the whole history, or the stream.
  func adoptWrapUpPreview(_ replay: TurnWrapUp.Replay) {
    guard !hasLoadedHistory, livePlanEvents.isEmpty else { return }
    adoptWrapUp(replay)
  }

  /// Put the box away without sending anything.
  func dismissNextStep() {
    guard !nextStepDismissed, turnWrapUp != nil else { return }
    nextStepDismissed = true
    onStateChange?()
  }

  /// Which of the offered app actions hold in the session's checkout. Read off the main thread;
  /// `answer` comes back on it.
  var nextStepAvailability: ((@escaping (Set<String>) -> Void) -> Void)?

  /// `wrap_up` answered. Whose the call is comes from its block, as for `update_plan`
  /// (`awaitBlock`): a subagent's changes nothing and is told so. The conversation's is checked
  /// against what holds in the checkout now, and a refusal keeps it out of the box — recorded as
  /// the error result the transcript will carry, so a replay refuses it too.
  func answerWrapUpCall(_ call: HukanMCP.Call, done: @escaping (HukanMCP.Outcome) -> Void) {
    let read: () -> Void = { [weak self] in
      let finish: (Set<String>?) -> Void = { [weak self] available in
        let outcome = TurnWrapUp.read(call.arguments, id: call.toolUseID, available: available)
        if outcome.isError, let id = call.toolUseID, let self {
          self.livePlanEvents.append(.refused(id: id))
          self.moveWrapUp(.refused(id: id))
        }
        done(outcome.isError ? .error(outcome.text) : .text(outcome.text))
      }
      if let availability = self?.nextStepAvailability {
        availability { finish($0) }
      } else {
        finish(Self.defaultAvailability)
      }
    }
    guard let id = call.toolUseID, !wrapUpBlocks.contains(id) else { return read() }
    if subagentPlanCalls.contains(id) { return done(.error(Self.subagentPlanRefusal)) }
    awaitBlock(of: id) { block in
      switch block {
      case .main: read()
      case .subagent: done(.error(Self.subagentPlanRefusal))
      case .missing: done(.error(Self.unseenPlanCallAnswer))
      }
    }
  }

  /// A button of the box, clicked. A reply sends its label as the person's answer; an app action
  /// sends the request for it — the window commits, pushes and opens nothing itself — except
  /// archive, the rail's own act on the session's own row, which `archive` performs. Either way
  /// the box goes: a send opens the next turn, and an archive puts it away.
  func takeNextStep(_ action: TurnWrapUp.Action, archive: () -> Void) {
    switch action {
    case .reply(let label):
      send(label)
    case .app(let name):
      if let request = Self.request(forAction: name) {
        send(request)
      } else if name == "archive" {
        dismissNextStep()
        archive()
      }
    }
  }

  /// What holds where nothing can be read: the actions that need no checkout.
  static let defaultAvailability: Set<String> = ["verify", "archive"]

  /// What a button of the box sends, for an app action: the request, put to the agent as the
  /// person's message — the window does none of these itself. Nil for archive, which is the
  /// rail's own act and sends nothing.
  static func request(forAction action: String) -> String? {
    switch action {
    case "commit": "Commit the changes."
    case "create_pr": "Open a pull request for this work."
    case "verify": "Verify the change works."
    default: nil
    }
  }

  /// Whether the turn now ending was closed by the agent itself: its last message was the main
  /// conversation's, not a synthetic error, and stopped on `end_turn` — or, where the stream
  /// does not spell the stop reason, carried no tool call. The same mark the transcript's replay
  /// reads (`TurnPlan.events(inRecord:)`), so a turn with no message at all — a local slash
  /// command — checks nothing off live either. Reset at each `result`.
  private var turnClosedByAgent = false

  /// `update_plan` answered. The plan is moved by the call's block on the stream, never here, so
  /// the answer waits for that block: what it did when it is the main conversation's, the
  /// subagent refusal when it carries a `parent_tool_use_id`. Normally the block is already
  /// there; otherwise the call is held for `planBlockWait` and, if none comes, answered as a
  /// subagent's (`unseenPlanCallAnswer`). An engine that sends no tool-use id gets what the input
  /// does to the plan as it stands, which is what its block will do.
  func answerPlanCall(_ call: HukanMCP.Call, done: @escaping (HukanMCP.Outcome) -> Void) {
    guard let id = call.toolUseID else {
      let outcome = TurnPlan.apply(call.arguments, to: turnPlan)
      done(outcome.isError ? .error(outcome.text) : .text(outcome.text))
      return
    }
    if let outcome = planAnswers[id] {
      done(outcome.isError ? .error(outcome.text) : .text(outcome.text))
      return
    }
    if subagentPlanCalls.contains(id) {
      done(.error(Self.subagentPlanRefusal))
      return
    }
    awaitBlock(of: id) { [weak self] block in
      switch block {
      case .main:
        let outcome = self?.planAnswers[id]
        done(
          outcome.map { $0.isError ? .error($0.text) : .text($0.text) }
            ?? .error(Self.unseenPlanCallAnswer))
      case .subagent: done(.error(Self.subagentPlanRefusal))
      case .missing: done(.error(Self.unseenPlanCallAnswer))
      }
    }
  }

  /// Take the plan a read of the transcript gives. Whatever the stream delivered that the read
  /// does not hold yet is replayed on top: the file is written in order, so what it lacks is
  /// everything after the last call of the stream's that it has.
  private func adoptPlan(read events: [TurnPlan.Event]) {
    let read = Set(events.compactMap(\.callID))
    let lastRead = livePlanEvents.lastIndex { event in
      event.callID.map(read.contains) ?? false
    }
    let newer = lastRead.map { Array(livePlanEvents[($0 + 1)...]) } ?? livePlanEvents
    setTurnPlan(TurnPlan.replay(events + newer))
    adoptWrapUp(TurnWrapUp.replay(events + newer))
  }

  /// A wrap-up read off the transcript — the whole history, its tail, a rollback's or a fork's
  /// read. One that lands on an archived session lands put away: archiving answered it, and the
  /// archive is all that is kept of that answer
  /// (`dismissNextStep`).
  private func adoptWrapUp(_ replay: TurnWrapUp.Replay) {
    guard replay != wrapUpReplay else { return }
    if replay.shown != wrapUpReplay.shown {
      nextStepDismissed =
        replay.shown != nil && isArchivedHere?() == true
      boxWasRead = replay.shown != nil
    }
    wrapUpReplay = replay
    onStateChange?()
  }

  /// Whether the window holding this session has it archived — set by the workspace it is in.
  var isArchivedHere: (() -> Bool)?

  /// Forget the plan with the conversation it was the plan of — and its wrap-up.
  private func forgetPlan() {
    turnPlan = nil
    planAnswers = [:]
    livePlanEvents = []
    subagentPlanCalls = []
    wrapUpBlocks = []
    wrapUpReplay = TurnWrapUp.Replay()
    nextStepDismissed = false
    boxWasRead = false
    planReads += 1
  }

  /// Advanced each time the plan is forgotten, and captured by every read of a plan off a
  /// transcript that is not the pane's own history (a rollback's, a fork's): a read that lands
  /// after a later cut is of a conversation that is no longer there, even when the id and the
  /// history generation are unchanged — two rollbacks in a row share both.
  private var planReads = 0

  /// The plan a branch inherits: its source's, up to the point it was taken. The branch's own
  /// transcript does not exist until its engine writes it, so the read its pane makes on open
  /// finds nothing, and the plan would otherwise start empty — refusing the `advance` its first
  /// turn sends. Read off the source's transcript through `anchor`, as the engine's fork does.
  func inheritPlan(fromConversation source: UUID, in worktree: URL, through anchor: String) {
    let conversation = id
    let reads = planReads
    DispatchQueue.global(qos: .userInitiated).async {
      let events = ClaudeSessionStore.planEvents(id: source, worktree: worktree, through: anchor)
      DispatchQueue.main.async { [weak self] in
        guard let self, self.id == conversation, !events.isEmpty else { return }
        self.landPlanRead(events, reads: reads)
      }
    }
  }

  /// Re-read the task list from the engine's store. A no-op when nothing moved, which is what
  /// makes it safe to call from the same paths `onStateChange` drives: the change would
  /// otherwise reload the column, which reads the session again, which reads the store again.
  func refreshTasks() {
    guard !isSideChat else { return }
    let latest = ClaudeSessionStore.tasks(id: id)
    guard latest != tasks else { return }
    tasks = latest
    onStateChange?()
  }

  /// Where the assistant's current text block started, so its rendered span can be replaced in
  /// place as more of it streams in.
  private var streamStart: Int?
  /// Deltas received and not yet rendered. Rendering per SSE chunk re-parsed the accumulated
  /// message per token — O(n²) over a long reply, and enough main-thread time near the end of
  /// one to make scrolling stutter — so deltas pool here and land together, at most every
  /// `streamFlushInterval`. Anything that reads or moves the transcript between flushes calls
  /// `flushStreamRender` first, so the two copies' offsets never see a half-applied run.
  private var pendingStreamText = ""
  private var streamFlushScheduled = false
  /// The incremental renderer's carry, and how much of the streamed span it has settled — a
  /// length relative to `streamStart`, so an edit above the run shifts both together.
  private var streamState = Transcript.MarkdownStreamState()
  private var streamStableLength = 0
  /// ~2 deltas per flush at the API's usual chunk rate, and well under what a reader notices.
  static let streamFlushInterval: TimeInterval = 1.0 / 30.0

  private func scheduleStreamFlush() {
    guard !streamFlushScheduled else { return }
    streamFlushScheduled = true
    DispatchQueue.main.asyncAfter(deadline: .now() + Self.streamFlushInterval) { [weak self] in
      guard let self else { return }
      self.streamFlushScheduled = false
      self.flushStreamRender()
    }
  }

  /// Land the pooled deltas: render the accumulated run so far and replace the part of the
  /// streamed span that could still change. The run is rendered as markdown while it streams so
  /// formatting shows before the block closes — a lone token can't be formatted ("**bo" is not
  /// bold yet), but the run so far can: unclosed markup renders literally until it closes, then
  /// snaps to formatted, the usual streaming look. `markdownStream` keeps the re-rendered part
  /// to the open tail, so a flush costs the tail and not the message.
  func flushStreamRender() {
    guard !pendingStreamText.isEmpty else { return }
    let delta = pendingStreamText
    // Cleared before `markTime`: the separator lands through `append`, which flushes first,
    // and must not find this flush's own text still pending.
    pendingStreamText = ""
    if streamStart == nil {
      markTime()
      streamStart = transcript.length
      streamState = Transcript.MarkdownStreamState()
      streamStableLength = 0
    }
    touch()  // streaming is activity; keep the rail's recency fresh
    let location = streamStart! + streamStableLength
    guard location <= transcript.length else {
      // The transcript moved under the run without the run being reset — nothing sane to
      // replace. Drop the pool; the buffered `assistant` event carries the whole text anyway.
      streamStart = nil
      return
    }
    let range = NSRange(location: location, length: transcript.length - location)
    let (stable, volatile) = Transcript.markdownStream(&streamState, appending: delta)
    let formatted = NSMutableAttributedString(attributedString: stable)
    formatted.append(volatile)
    transcript.replaceCharacters(in: range, with: formatted)
    onReplace?(range, formatted)
    streamStableLength += stable.length
  }

  /// User messages that arrived while a run was streaming, waiting for it to close.
  ///
  /// Every streamed flush replaces from the run's settled point to the end of the transcript,
  /// and the buffered `assistant` replaces the whole run the same way — so a message appended
  /// while the run is open lands *inside* the span being replaced and is wiped by the next
  /// flush. That is the send typed mid-turn and pushed through at once, and a line typed on the
  /// phone of a bridged session. They wait here instead and are drawn the moment the run closes,
  /// right after the text they were sent under.
  private var heldUserMessages: [NSAttributedString] = []

  /// Draw a user message now, or once the open run has closed (see `heldUserMessages`).
  private func appendUserMessage(_ fragment: NSAttributedString) {
    flushStreamRender()
    guard streamStart == nil else {
      heldUserMessages.append(fragment)
      return
    }
    markTime()
    append(fragment)
  }

  /// The run has closed: draw what was sent while it streamed.
  private func releaseHeldUserMessages() {
    guard streamStart == nil, !heldUserMessages.isEmpty else { return }
    let held = heldUserMessages
    heldUserMessages = []
    for fragment in held {
      markTime()
      append(fragment)
    }
  }

  /// When the last block went in, for deciding whether the conversation paused.
  private var lastStamp: Date?

  /// Write a timestamp if this is the first block or the conversation paused before it.
  /// Called at block boundaries, never per streamed token — a separator between two halves
  /// of one sentence would be nonsense.
  private func markTime(_ date: Date = Date()) {
    if lastStamp.map({ date.timeIntervalSince($0) >= Transcript.timeGap }) ?? true {
      append(Transcript.timeSeparator(date))
    }
    lastStamp = date
  }

  /// tool_use id to tool name. Results arrive as separate events, so this is what
  /// correlates a result back to the call it belongs to.
  private var pendingTools: [String: String] = [:]

  private var runner: ClaudeSession?
  /// The engine's pid while one is running, for the footprint gauge's split.
  var enginePID: pid_t? { runner?.processID }
  var isRunning: Bool { runner?.isRunning ?? false }

  init(id: UUID = UUID(), worktreeID: UUID, isDetached: Bool = false, sideChatOf: UUID? = nil) {
    self.id = id
    self.worktreeID = worktreeID
    self.isDetached = isDetached
    self.sideChatOf = sideChatOf
  }

  /// The session this one is a side chat of, or nil for a session of its own.
  ///
  /// A side chat is the parent's conversation branched off into an engine that writes nothing
  /// down and can only read (`ClaudeSession.sideChatArguments`): a question asked beside the work,
  /// answered with the whole conversation in mind, that leaves no trace in it. With no transcript
  /// it is in none of the window's lists — the rail, the notes, the restored state are all read
  /// off a file or written for a row — and lives on its parent's desk as a tab until closed. What
  /// is read off disk for a session is skipped for one, since there is nothing there to read.
  let sideChatOf: UUID?
  var isSideChat: Bool { sideChatOf != nil }

  /// `/btw` in this session's composer: open a side chat on its desk, asking `question` there if
  /// one came with it. The window owns desks, so the session only says it was asked.
  var onSideChatRequested: ((_ question: String, _ attachments: [Attachment]) -> Void)?

  /// `/btw` typed into this session's composer — and only there, which is why the composer calls
  /// this rather than `send` reading the command: a line that arrives any other way (a script, an
  /// outside client, another session's brief) is a message to the conversation, and opening a tab
  /// on the window is not its to do. In a side chat there is nowhere further aside to go, so the
  /// question is asked where it was typed.
  func askAside(_ question: String, attachments: [Attachment] = []) {
    guard isSideChat else { return onSideChatRequested?(question, attachments) ?? () }
    guard !question.isEmpty || !attachments.isEmpty else { return }
    send(question, attachments: attachments)
  }

  /// A side chat's engine went. What was said in it was never written down, so another engine
  /// would be a fresh branch of the parent that has not heard any of it, under a transcript that
  /// says otherwise — the side chat ends instead, and a new one is the way to ask again.
  private(set) var hasSideChatEnded = false

  /// The words `/btw` was followed by, or nil when `text` is not the command. The CLI's own name
  /// for its side question, kept for the side chat the desktop app grew out of it; `-p` does not
  /// run it (measured on 2.1.330: sent as a message it comes back as a synthetic reply), so it is
  /// read here and never reaches the engine.
  /// What a side chat opened on a selection starts with in its composer: the text as a Markdown
  /// quote, and room under it for the question, which is the person's to write. Cut at
  /// `sideChatQuoteLimit`, the desktop app's own cap on what Ask in Side Chat carries (read off its
  /// bundle, 18.35363.2): a selection is something to point at, and the whole of it is in the
  /// conversation the side chat already holds.
  static func sideChatDraft(quoting text: String) -> String {
    var quoted = text.trimmingCharacters(in: .whitespacesAndNewlines)
    if quoted.count > sideChatQuoteLimit {
      quoted = String(quoted.prefix(sideChatQuoteLimit)) + "…"
    }
    let lines = quoted.split(separator: "\n", omittingEmptySubsequences: false)
    return lines.map { $0.isEmpty ? ">" : "> \($0)" }.joined(separator: "\n") + "\n\n"
  }

  static let sideChatQuoteLimit = 1500

  static func sideChatQuestion(in text: String) -> String? {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard trimmed.hasPrefix("/btw") else { return nil }
    let rest = trimmed.dropFirst(4)
    guard rest.isEmpty || rest.first?.isWhitespace == true else { return nil }
    return rest.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  private var hasLoadedHistory = false

  /// Where this session's transcript has been read to, so what the holder writes next can be
  /// picked up without reading the file again — see `follow(at:)`. Nil until the history has
  /// been read, which is what makes "opened" the condition for following at all.
  private var historyCursor: ClaudeSessionStore.HistoryCursor?
  /// One tail read at a time. The file moves while the read is on its way, and a second read
  /// launched from the same cursor would take the same lines twice.
  private var isFollowing = false
  /// Advanced each time the pane starts over (`startOver`), and captured by every history read: a
  /// read that lands after the pane has started over is of the conversation that was left, even
  /// when the id it was read by is still this session's — a reset names the new conversation only
  /// on the event after its frame.
  private var historyGeneration = 0

  /// How much history renders at once: the tail shown on open, and the slice prepended per
  /// backward load. Renders and lays out in well under a frame's worth of anything a reader
  /// notices (~200 ms for a heavy 300), where a long conversation rendered whole costs seconds
  /// of main-thread layout — the freeze this bound exists to remove.
  static let historySliceCount = 300

  /// The records parsed but not yet rendered: everything above what the transcript shows,
  /// oldest first. Consumed from the end by `loadEarlierIfNeeded` as the reader scrolls up,
  /// and empty for a conversation short enough to render whole. Internal so tests can seed it.
  var pendingPrefix: [HistoryRecord] = []
  var hasPendingPrefix: Bool { !pendingPrefix.isEmpty }
  private var isLoadingEarlier = false

  /// The last stamp of the not-yet-rendered records — what the next slice's render inherits, so
  /// slices concatenate to exactly the whole-file render (see `Transcript.render`).
  private static func lastStamp(of records: [HistoryRecord]) -> Date? {
    records.reversed().compactMap(\.stamp).first
  }

  /// Pull the past conversation in from disk the first time this session is opened.
  ///
  /// Reading every transcript up front would mean an I/O storm on launch for sessions
  /// nobody looks at, so it happens on open — the same reasoning as lazy resume. The whole
  /// file is parsed (the conversation is a chain read back through `parentUuid`, so there is
  /// no partial parse), but only the last `historySliceCount` records are rendered and laid
  /// out; the rest wait in `pendingPrefix` for the reader to scroll up. That bound is what
  /// keeps opening a year-long conversation from freezing the window.
  func loadHistoryIfNeeded(at worktreeURL: URL) {
    lastKnownWorktree = worktreeURL
    guard !isSideChat else { return }
    // Every open, like the task list: a subagent may have reported while nobody was looking.
    refreshSubagents()
    guard !hasLoadedHistory else { return }
    hasLoadedHistory = true
    let id = self.id
    let generation = historyGeneration
    let subagent = subagentRenderer
    DispatchQueue.global(qos: .userInitiated).async {
      guard let history = ClaudeSessionStore.history(id: id, worktree: worktreeURL),
        !history.records.isEmpty
      else { return }
      let records = history.records
      let cut = max(0, records.count - Self.historySliceCount)
      let prefix = Array(records[..<cut])
      let rendered = Transcript.render(
        Array(records[cut...]), previousStamp: Self.lastStamp(of: prefix), subagent: subagent)
      DispatchQueue.main.async { [weak self] in
        // A read of a conversation the session has since left is not what its pane shows.
        guard let self, self.id == id, self.historyGeneration == generation else { return }
        self.pendingPrefix = prefix
        self.historyCursor = history.cursor
        // Only if nothing live has beaten this read to it: the session may have resumed on the
        // same click and already have been answered, in which case the engine's own report is
        // the newer of the two.
        if self.lastRecordUUID == nil { self.lastRecordUUID = history.cursor.lastUUID }
        self.noteUserMessageUUIDs(in: records)
        // Inserted at the front, not appended: a session that resumed on the same
        // click may already have produced live output while this was being read — in which
        // case the streamed span just moved down by the insertion.
        self.transcript.insert(rendered, at: 0)
        if let start = self.streamStart { self.streamStart = start + rendered.length }
        if let title = history.title { self.title = title }
        self.costUSD = history.cost.usd
        self.costApproximate = history.cost.approximate
        self.costTokens = history.cost.tokens
        self.costTokensByModel = history.cost.byModel
        self.adoptPlan(read: history.planEvents)
        // Only when nothing live has happened yet, or this would drag the clock
        // backwards and suppress the separator the next message deserves.
        if self.lastStamp == nil { self.lastStamp = history.lastStamp }
        self.onReload?()
        self.onStateChange?()
      }
    }
  }

  /// Whether there is a conversation to follow: one another live process is writing, that this
  /// window has already read once.
  ///
  /// Both halves matter. A session hukan runs says what it is doing over its own stream, so its
  /// pane is never behind; a session nobody has opened has no pane for new records to go after,
  /// and gets the whole file read when it is opened. What is left is the case in between — the
  /// `claude` in a terminal whose conversation is on screen here — where the file is the only
  /// thing it says anything through.
  var isFollowable: Bool { heldByPID != nil && hasLoadedHistory }

  /// Take on whatever the holder has written since the last read.
  ///
  /// Called when the transcript's own file is seen to move, never on a clock: an agent writes a
  /// line every few seconds and a poll fast enough to feel live would be a re-read per second of
  /// a file that has not changed.
  func follow(at worktreeURL: URL) {
    // No cursor yet means the first read is still on its way; it will land with a cursor that
    // covers everything up to its own read, so nothing written in the meantime is missed — the
    // next time the file moves, the tail starts from there.
    guard let cursor = historyCursor, !isFollowing else { return }
    isFollowing = true
    let id = self.id
    DispatchQueue.global(qos: .utility).async { [weak self] in
      let tail = ClaudeSessionStore.historyTail(id: id, worktree: worktreeURL, since: cursor)
      DispatchQueue.main.async {
        guard let self else { return }
        self.isFollowing = false
        guard self.id == id else { return }
        switch tail {
        case .unchanged:
          break
        case .appended(let records, let cursor, let title, let outcomes, let planEvents):
          self.historyCursor = cursor
          // Nothing of this session is hukan's, so the file is the only place its tip is said.
          if let tip = cursor.lastUUID { self.lastRecordUUID = tip }
          if let title, self.title != title {
            self.title = title
            self.onStateChange?()
          }
          if !records.isEmpty { self.appendFollowed(records) }
          // The holder's calls, which reach this window only through the file.
          if !planEvents.isEmpty {
            self.setTurnPlan(
              TurnPlan.replay(planEvents, from: self.turnPlan, wrapUps: self.wrapUpReplay))
            self.adoptWrapUp(TurnWrapUp.replay(planEvents, from: self.wrapUpReplay))
          }
          for (id, outcome) in outcomes {
            if let changed = outcome.changes { self.addChanges(changed, toToolUse: id) }
            if let returned = outcome.result { self.setResult(returned, toToolUse: id) }
          }
        case .rewritten:
          // The branch moved under us: the process that owns this conversation rolled it back,
          // which re-parents the tail rather than extending it. Nothing short of walking the
          // file again is honest about what the agent now remembers.
          self.reloadHistory(at: worktreeURL)
        }
      }
    }
  }

  /// Put records read off the file after what is already shown. The same rendering the live path
  /// uses, threaded through `lastStamp` so a pause the holder took draws its separator exactly
  /// where a whole-file render would have put one.
  private func appendFollowed(_ records: [HistoryRecord]) {
    let rendered = Transcript.render(
      records, previousStamp: lastStamp, subagent: subagentRenderer)
    guard rendered.length > 0 else { return }
    append(rendered)
    if let stamp = records.compactMap(\.stamp).last { lastStamp = stamp }
    noteUserMessageUUIDs(in: records)
  }

  /// Read the conversation again from the top, replacing what is on screen. Only for the
  /// rollback case above — everything else extends what is there.
  private func reloadHistory(at worktreeURL: URL) {
    transcript.deleteCharacters(in: NSRange(location: 0, length: transcript.length))
    pendingPrefix = []
    userMessages.removeAll()
    streamStart = nil
    // The file being re-read holds them already, whatever the run was doing.
    heldUserMessages = []
    lastStamp = nil
    historyCursor = nil
    lastRecordUUID = nil
    hasLoadedHistory = false
    // The plan is the branch's too, and the read that follows replays it.
    forgetPlan()
    onReload?()
    loadHistoryIfNeeded(at: worktreeURL)
  }

  /// Forget the conversation on screen and everything read from it — the transcript, its anchors,
  /// its name, its cost — for one that has replaced it. Nothing is reread: after a reset the
  /// conversation that follows is what the engine streams, and after going back the caller reads
  /// the one it went back to.
  private func startOver() {
    historyGeneration += 1
    transcript.deleteCharacters(in: NSRange(location: 0, length: transcript.length))
    pendingPrefix = []
    // A slice still rendering is dropped when it lands (the generation), so it holds nothing up.
    isLoadingEarlier = false
    userMessages.removeAll()
    streamStart = nil
    heldUserMessages = []
    lastStamp = nil
    historyCursor = nil
    lastRecordUUID = nil
    pendingTools = [:]
    // The engine resets its own cached name with the conversation, and the row reads the new
    // one's name once it has one — a name someone chose comes back (`carryChosenName`).
    title = nil
    titleAsked = false
    costUSD = nil
    costApproximate = false
    costTokens = nil
    costTokensByModel = [:]
    contextUsage = nil
    tasks = []
    // `update_plan`'s plan was this conversation's; the next one has its own calls.
    forgetPlan()
    subagentWorktrees = []
    onReload?()
  }

  /// Take `next` as this session's conversation, the current one becoming the newest previous one
  /// (`SessionNote.previous`), and tell whoever keys anything by the id.
  private func changeConversation(to next: UUID) {
    let previous = id
    guard next != previous else { return }
    id = next
    previousConversationIDs = SessionNote.previous(
      previousConversationIDs, after: previous, becomes: next)
    // Read by the id, so read again: the task list and the subagents are the new conversation's.
    refreshTasks()
    refreshSubagents()
    onConversationChange?(previous)
    onStateChange?()
  }

  /// Give the conversation a reset just started the name someone chose for the one it replaced.
  /// The engine drops the name with the conversation, and a name it drew up should go with it —
  /// it was drawn from what is no longer here — but a name the person gave is theirs, and a row
  /// that loses it on a `/clear` is a row they can no longer find. The name stays the engine's to
  /// keep, as every name here is (`rename`): it is asked to write it into the new transcript,
  /// which exists from the reset on, and the row takes it once the engine has.
  private func carryChosenName(from replaced: UUID) {
    guard let worktree = lastKnownWorktree else { return }
    let conversation = id
    DispatchQueue.global(qos: .utility).async {
      let chosen = ClaudeSessionStore.chosenTitle(id: replaced, worktree: worktree)
      DispatchQueue.main.async { [weak self] in
        guard let self, let chosen, self.id == conversation, let runner = self.runner else {
          return
        }
        runner.renameSession(to: chosen) { [weak self] taken in
          guard taken, let self, self.id == conversation else { return }
          self.adoptEngineTitle(chosen)
        }
      }
    }
  }

  /// Whether the row can go back to the conversation a reset replaced: there is one, and nothing
  /// is under way that the swap would cut — a turn, a subagent, a reset still settling, another
  /// process holding the session.
  var canResumePreviousConversation: Bool {
    !previousConversationIDs.isEmpty && !isWorking && pendingReset == nil && heldByPID == nil
  }

  /// Go back to the newest previous conversation — the desktop app's "Resume previous session".
  /// The one being left becomes a previous conversation in its turn, so going back again returns
  /// to it; nothing is deleted, and nothing is asked. A running engine is restarted onto the
  /// conversation gone back to (`--resume`); a stopped one resumes it on the next send.
  func resumePreviousConversation() {
    guard canResumePreviousConversation, let target = previousConversationIDs.last else { return }
    startOver()
    hasLoadedHistory = false
    isDetached = true
    changeConversation(to: target)
    if isRunning { restart() }
    if let home = lastKnownWorktree { loadHistoryIfNeeded(at: home) }
  }

  /// Whether a `user` event is a prompt someone typed rather than the engine answering its own
  /// tool call. Both arrive as `user`; only the first is a message a rewind can be aimed at.
  /// Whether a replayed user message came from somewhere other than this window's composer.
  ///
  /// **The test is that an origin is present at all, not what it says.** A message hukan hands
  /// the engine over stdin is recorded with no `origin` whatever; one typed on claude.ai/code
  /// arrives with one. Matching a particular value was the first rule and it was wrong twice
  /// over: `bridge` is a kind the engine uses for something else, and what a person typing on the
  /// far end actually produces is `{"kind":"human"}` — read out of a real transcript, since this
  /// is the sort of thing no amount of reading the binary settles.
  ///
  /// Absence is the reliable half, and it is the half hukan needs: the only messages it has
  /// already drawn are the ones it sent, and those are exactly the untagged ones. A tag it has
  /// never seen therefore shows — the worst that costs is a line drawn twice, against a
  /// conversation with the answer arriving under no question.
  static func isFromElsewhere(_ payload: [String: Any]) -> Bool {
    payload["origin"] != nil
  }

  /// Whether a streamed main-conversation message is the one the agent ends its turn with: not a
  /// synthetic error, and stopped on `end_turn` — or, when the stream leaves the stop reason
  /// unset, carrying no tool call, since a message that calls a tool is followed by its result.
  static func closesTurn(_ message: [String: Any], apiError: Bool) -> Bool {
    guard !apiError, message["model"] as? String != "<synthetic>" else { return false }
    if let stop = message["stop_reason"] as? String { return stop == "end_turn" }
    let blocks = message["content"] as? [[String: Any]] ?? []
    return !blocks.contains { $0["type"] as? String == "tool_use" }
  }

  /// Whether a streamed message is a subagent's rather than the conversation's own: the engine
  /// tags one with the id of the call that launched the subagent, and leaves the field null on
  /// the conversation's own.
  static func isSubagentMessage(_ payload: [String: Any]) -> Bool {
    guard let parent = payload["parent_tool_use_id"] as? String else { return false }
    return !parent.isEmpty
  }

  /// Whether a message from elsewhere is the engine waking its own agent — a background task
  /// reporting how it ended — rather than someone instructing it. It is drawn like any other, but
  /// it does not reorder the rail: that is the agent's own work, not a message it was given.
  static func isTaskNotification(_ payload: [String: Any]) -> Bool {
    (payload["origin"] as? [String: Any])?["kind"] as? String == "task-notification"
  }

  /// A user message, however the engine spelled its content — a bare string, or the blocks a
  /// message with attachments arrives as: its text, and the images it carried as base64 blocks
  /// (the shape an image pasted in the desktop app or on a phone arrives in, the same one the
  /// jsonl keeps). Nil when it said nothing and showed nothing.
  static func prompt(_ payload: [String: Any]) -> (text: String, images: [Data])? {
    guard let message = payload["message"] as? [String: Any] else { return nil }
    if let text = message["content"] as? String {
      return text.isEmpty ? nil : (text, [])
    }
    guard let blocks = message["content"] as? [[String: Any]] else { return nil }
    let text =
      blocks
      .filter { $0["type"] as? String == "text" }
      .compactMap { $0["text"] as? String }
      .joined(separator: "\n")
    let images = ClaudeSessionStore.images(in: blocks)
    return text.isEmpty && images.isEmpty ? nil : (text, images)
  }

  private static func isUserPrompt(_ payload: [String: Any]) -> Bool {
    guard let message = payload["message"] as? [String: Any] else { return false }
    if message["content"] is String { return true }
    guard let blocks = message["content"] as? [[String: Any]] else { return false }
    return blocks.contains { $0["type"] as? String != "tool_result" }
  }

  /// Learn where each of a restored conversation's messages sits, so a rollback can name one to
  /// the engine. Only the records that carry both halves are of any use: an anchor to be found
  /// by, and the uuid to rewind to.
  private func noteUserMessageUUIDs(in records: [HistoryRecord]) {
    // Every record here predates anything live: the read is async, so a session that resumed on
    // the same click may already have sent a message while this was on its way. The restored
    // ones therefore go in front of whatever is already there, the same way their render does.
    let restored = records.compactMap { record in
      record.messageUUID.map { (anchor: record.forkAnchor, uuid: $0) }
    }
    userMessages.insert(contentsOf: restored, at: 0)
  }

  /// Render the next slice of unrendered history and put it in front of the transcript, through
  /// `onPrepend`. `all` renders the entire remaining prefix in one pass — a search-hit jump
  /// carries an offset measured against the full render, which is only meaningful once nothing
  /// is missing above it. One load at a time; a scroll that asks again while one is in flight
  /// is satisfied by the answer already coming.
  func loadEarlierIfNeeded(all: Bool = false) {
    guard !pendingPrefix.isEmpty, !isLoadingEarlier else { return }
    isLoadingEarlier = true
    let cut = all ? 0 : max(0, pendingPrefix.count - Self.historySliceCount)
    let remaining = Array(pendingPrefix[..<cut])
    let slice = Array(pendingPrefix[cut...])
    let generation = historyGeneration
    let subagent = subagentRenderer
    DispatchQueue.global(qos: .userInitiated).async {
      let rendered = Transcript.render(
        slice, previousStamp: Self.lastStamp(of: remaining), subagent: subagent)
      DispatchQueue.main.async { [weak self] in
        // A slice of a conversation the pane has since started over from is not its past.
        guard let self, self.historyGeneration == generation else { return }
        self.pendingPrefix = remaining
        self.isLoadingEarlier = false
        self.transcript.insert(rendered, at: 0)
        // The reader is scrolled up, but the agent may still be streaming below them.
        if let start = self.streamStart { self.streamStart = start + rendered.length }
        self.onPrepend?(rendered)
      }
    }
  }

  /// A branch inherits what its source has not rendered yet, so scrolling up in the fork keeps
  /// walking into the same past its pane was seeded from (see `seedForkedConversation`).
  func inheritPendingPrefix(from source: AgentSession) {
    pendingPrefix = source.pendingPrefix
  }

  /// Re-read the transcript's estimated cost after a turn ends. Off the main thread (a full-file
  /// scan), and only fires `onStateChange` when the figure actually moved, so a no-op turn does
  /// not churn the UI. The engine has flushed this turn's assistant usage to disk by `result`.
  private func refreshCostEstimate() {
    guard !isSideChat, let worktree = lastKnownWorktree else { return }
    let id = self.id
    DispatchQueue.global(qos: .utility).async { [weak self] in
      let estimate = ClaudeSessionStore.cost(id: id, worktree: worktree)
      DispatchQueue.main.async {
        guard let self,
          estimate.usd != self.costUSD || estimate.approximate != self.costApproximate
        else { return }
        self.costUSD = estimate.usd
        self.costApproximate = estimate.approximate
        self.costTokens = estimate.tokens
        self.costTokensByModel = estimate.byModel
        self.onStateChange?()
      }
    }
  }

  /// Ask this process's engine for the conversation's name, once.
  ///
  /// A `-p` engine no longer names a session unasked (see `ClaudeSession.generateTitle`), so
  /// without this a session started here keeps hukan's guess from the first line typed for good.
  /// Asked on the first send of each engine, not of each conversation: the engine answers with
  /// the name it restored on a resume at no cost, and a session that predates the change — named
  /// by nobody — gets one the first time it is spoken to again. What the name is drawn from is
  /// the conversation's opening message, which for a new one is the message being sent and for
  /// a resumed one has to be read back off the transcript.
  private func askForTitle(opening: String?) {
    guard let runner, !titleAsked, !isSideChat else { return }
    titleAsked = true
    let ask = { [weak self, weak runner] (description: String?) in
      guard let description, let runner else { return }
      runner.generateTitle(from: description) { self?.adoptEngineTitle($0) }
    }
    if let opening { return ask(opening) }
    guard let worktree = lastKnownWorktree else { return }
    let id = self.id
    DispatchQueue.global(qos: .utility).async {
      let first = ClaudeSessionStore.firstPrompt(id: id, worktree: worktree)
      DispatchQueue.main.async { ask(first) }
    }
  }

  /// Take the engine's name for the conversation — the reply to `askForTitle`, and every
  /// `session_title_changed` after it, which is how a rename made elsewhere (a phone on the
  /// bridge) reaches the rail. Shaped like a title read back off disk, so the row does not change
  /// form on a restore, and silent when nothing moved.
  private func adoptEngineTitle(_ named: String?) {
    guard let named else { return }
    let title = ClaudeSessionStore.titleLine(from: named)
    guard !title.isEmpty, title != self.title else { return }
    self.title = title
    onStateChange?()
  }

  /// Give the conversation a name of its own. The name is the engine's to keep — it writes it to
  /// the transcript, where the rail reads it back and every other place that lists the session
  /// does too — so hukan only asks; it never holds a name the transcript does not. That means a
  /// live engine, which is why Rename… is off on a row with none. `done` says whether the engine
  /// took it.
  func rename(to name: String, done: @escaping (Bool) -> Void) {
    let title = ClaudeSessionStore.titleLine(from: name)
    guard let runner, !title.isEmpty else {
      done(false)
      return
    }
    runner.renameSession(to: title) { [weak self] taken in
      if taken { self?.adoptEngineTitle(title) }
      done(taken)
    }
  }

  /// A name drawn up from what the conversation has been about — offered to a rename as a
  /// starting point, never kept unless the person keeps it. Drawn from the opening message and the
  /// latest few, since a session's subject drifts: the opening is what it was started for, and
  /// the latest are what it has become. Nil when there is no engine, or no answer.
  func suggestTitle(done: @escaping (String?) -> Void) {
    guard let runner, let worktree = lastKnownWorktree else {
      done(nil)
      return
    }
    let id = self.id
    DispatchQueue.global(qos: .userInitiated).async {
      let prompts = ClaudeSessionStore.prompts(id: id, worktree: worktree)
      let opening = prompts.first.map { [$0] } ?? []
      let latest = prompts.dropFirst().suffix(3)
      // Each capped, so a pasted log in one message cannot crowd out the rest.
      let description = (opening + latest).map { String($0.prefix(1500)) }
        .joined(separator: "\n\n")
      DispatchQueue.main.async { [weak runner] in
        guard let runner, !description.isEmpty else { return done(nil) }
        runner.suggestTitle(from: description) { done($0.map(ClaudeSessionStore.titleLine)) }
      }
    }
  }

  /// `holdIdle` starts the process without flipping to `.running`, for a New Session brought up
  /// only to read the roster: no turn exists yet, so the rail row stays idle until the first send.
  func start(at url: URL, tools: [String]? = nil, holdIdle: Bool = false) {
    lastKnownWorktree = goneWorktree?.url ?? url
    guard runner == nil else { return }
    // `runner == nil` only guards this process. The registry Claude Code itself maintains
    // (~/.claude/sessions/<pid>.json) also sees a terminal `claude --resume`, a second window
    // on the same repository, and an orphan left by a crash — any of which plus a fresh spawn
    // would be two claudes writing one transcript. Refuse while that owner is alive; the
    // refusal clears itself the moment it exits (reselect the session to start it then).
    if let owner = ClaudeSessionStore.liveProcessOwning(id: id) {
      // Only narrate the refusal on a fresh hold, so a second send does not spam the transcript.
      // The hold itself greys the row and disables the composer; it clears on its own when the
      // owner exits (watched via `markHeldElsewhere`), whereupon the next send resumes.
      if heldByPID != owner {
        append(
          Transcript.error(
            "Not started — this session is already open in another process (pid \(owner)). "
              + "Close it there; hukan resumes it automatically when that process exits."))
      }
      markHeldElsewhere(by: owner)
      return
    }
    // No live owner: drop any stale hold (the exit watch normally beat us to it) before spawning.
    clearHeldElsewhere()
    let session = ClaudeSession(id: id, worktree: url)
    session.onEvent = { [weak self] event in self?.apply(event) }
    session.onModels = { [weak self] models in
      self?.availableModels = models
      self?.onStateChange?()
    }
    session.onCommands = { [weak self] commands in self?.takeCommands(commands) }
    session.onRemoteControl = { [weak self] availability in
      // A side chat is not a conversation to put on a phone: nothing of it is kept to come back to.
      guard let self, !self.isSideChat else { return }
      // This engine's own answer wins over anything the window seeded in.
      self.remoteControl = availability
      self.onRemoteControl?(availability)
      // The standing user-scope answer, applied once the engine is up. Only when it is theirs:
      // `startsOnItsOwn` is false for an org/rollout default, which shows the control rather
      // than acting on it.
      if availability.startsOnItsOwn, self.bridgeState == .off { self.setRemoteControl(true) }
      self.onStateChange?()
    }
    session.onAccountEmail = { [weak self] email in
      guard let self else { return }
      self.accountEmail = email
      self.onAccountEmail?(email)
      self.onStateChange?()
    }
    session.onInitializeFailed = { [weak self] _ in self?.handleSignedOut() }
    session.onCapabilities = { [weak self] capabilities in
      // A side chat draws no mod surface: what its mods would draw is its parent's to show.
      guard let self, !self.isSideChat else { return }
      guard capabilities.contains(ModSurface.capability) else {
        // An engine that takes no surface will never draw what is remembered again.
        self.forgetModMemory()
        return
      }
      self.attachModSurface()
    }
    session.onExit = { [weak self] status in self?.engineExited(status: status) }
    // Made here and not only when a side session is started: a family the person formed by hand
    // never had one, and the system may clear the caches it lives in.
    let notesFolder = origin.map { SideSessionReports.notesFolder(family: $0.familyID) }
    if let notesFolder, origin?.detached == false {
      try? FileManager.default.createDirectory(at: notesFolder, withIntermediateDirectories: true)
    }
    do {
      try session.start(
        model: model, permissionMode: permissionMode.rawValue, effort: effort,
        tools: tools, resume: isDetached, fork: forkOrigin, rollbackTo: rollbackAnchor,
        sideSession: origin.map { !$0.detached } ?? false,
        notesFolder: notesFolder?.path,
        sideChatOf: sideChatOf)
      // Only a resume needs it said again; every other launch was given `--model`. It queues
      // behind the initialize handshake, so it lands before the first turn opens.
      if let picked = modelPickedWhileDown, isDetached {
        session.setModel(picked)
      }
      modelPickedWhileDown = nil
      runner = session
      titleAsked = false
      // The branch has been taken, or the cut has been made: either way the engine has written
      // it into this session's own transcript, so every later launch resumes that file like any
      // other. Passing the same anchor twice would roll a second turn's work away.
      forkOrigin = nil
      rollbackAnchor = nil
      isDetached = false
      downReason = nil
      if !holdIdle { state = .running }
      onStateChange?()
      // Asked here rather than off the engine's `system/init`, which is a *turn* starting and so
      // never arrives for a session that is up but has not been spoken to. The request queues
      // behind the initialize handshake on its own, so this is simply "as soon as there is
      // anyone to ask" — and there already is something to report, since the window is most of
      // the way full of system prompt and tool schemas before a word is typed.
      refreshContextUsage()
    } catch {
      append(Transcript.error("Could not launch claude: \(error.localizedDescription)"))
      // What the dot said before — a stop of the person's, say — is not why it is down now.
      downReason = .launchFailed
      onStateChange?()
    }
  }

  /// The engine's `initialize` came back an error, so it will never take input. Surface it as
  /// its own terminal state with an actionable note, rather than the silent dead pane a bare
  /// log leaves. The only way out is `/login`, which the composer intercepts.
  private func handleSignedOut() {
    // Nothing is running, and anything queued would sit in an outbox that never drains.
    isTurnActive = false
    queuedMessages.removeAll()
    queueHeldByInterrupt = false
    pendingApproval = nil
    pendingQuestion = nil
    declinePendingGrant()
    state = .signedOut
    append(Transcript.error("Not signed in — type /login and press Enter to authenticate."))
    onStateChange?()
  }

  // MARK: Mods

  /// The panes this session's mods have open (`ModSurface`), as the engine last listed them. Each
  /// is a tab on the session's desk; the window keeps the two in step (`onModPanesChange`).
  private(set) var modRoster = ModSurface.Roster()
  /// The roster changed: a pane opened, closed, was retitled, or asked to be shown.
  var onModPanesChange: (() -> Void)?
  /// The engine said something a pane draws has changed: every open pane asks for its tree again.
  var onModInvalidate: (() -> Void)?
  /// Whether this session's engine has hukan attached as a surface.
  private(set) var isModSurfaceAttached = false
  /// The room the panes have, in cells — the desk's, as last measured by a pane.
  var modViewport = ModSurface.Viewport(columns: 100, rows: 40)

  /// Take a roster. `force` tells the desk even when nothing changed — after a close the desk
  /// took its tab down early, and a refused close comes back as the same roster. Internal so
  /// tests can seed a roster without an engine.
  func setModRoster(_ roster: ModSurface.Roster, force: Bool = false) {
    guard force || roster != modRoster else { return }
    // A refusal answers the request standing when it was sent: once the roster no longer carries
    // that request, the same pane asking again is a new request, refused afresh if it must be.
    if roster.focusRequestedID != refusedModFocusRequest { refusedModFocusRequest = nil }
    modRoster = roster
    if !showsModMemory {
      modMemory.take(roster)
      onModMemoryChange?()
    }
    onModPanesChange?()
  }

  /// What the mods last drew, kept as they drew it (`ModMemory`): mirrored while an engine draws,
  /// shown in its place while none does, and saved with the window.
  private(set) var modMemory = ModMemory()
  /// Whether the desk and the band show `modMemory` rather than an engine's drawing: from the
  /// moment the engine goes, or a window comes back with the session not started, until a new
  /// engine attaches.
  private(set) var showsModMemory = false {
    didSet { if showsModMemory != oldValue { modBandRevision += 1 } }
  }

  /// The panes the desk shows tabs for: the engine's, or the remembered ones while there is none.
  var modPanes: [ModSurface.Pane] {
    showsModMemory ? modMemory.panes.map(\.pane) : modRoster.panes
  }
  /// The band and status lines the column shows, by the same rule.
  var shownModBand: ModSurface.Node? { showsModMemory ? modMemory.band : modBand }
  var shownModStatuses: [(plugin: String, text: String)] {
    showsModMemory ? modMemory.statuses : modStatuses
  }

  /// The memory changed: the window's saved state has a newer picture to keep.
  var onModMemoryChange: (() -> Void)?

  /// A pane drew a tree the engine answered with: remember it as the pane's last. Never the nil
  /// an unanswered ask is handed as the engine exits, which would wipe what the pane showed.
  func rememberModPane(_ id: String, tree: ModSurface.Node?) {
    guard !showsModMemory else { return }
    modMemory.take(tree, forPane: id)
    onModMemoryChange?()
  }

  private func rememberModBand() {
    guard !showsModMemory, runner != nil else { return }
    modMemory.band = modBand?.inert
    modMemory.drawnAt = Date()
    onModMemoryChange?()
  }

  /// Take what a restored window kept, for a session that has not started.
  func restoreModMemory(_ memory: ModMemory) {
    guard runner == nil, modMemory.isEmpty, !memory.isEmpty else { return }
    modMemory = memory
    showsModMemory = true
    onModPanesChange?()
    onModBandChange?()
  }

  /// Drop what is remembered — an engine draws now, or never will.
  private func forgetModMemory() {
    guard showsModMemory || !modMemory.isEmpty else { return }
    let wasShown = showsModMemory
    modMemory = ModMemory()
    showsModMemory = false
    guard wasShown else { return }
    onModPanesChange?()
    onModBandChange?()
  }

  /// Ask the engine, and hear the answer only if it is still the engine that was asked: a reply
  /// that lands after the process exited or was replaced is about panes nothing draws any more.
  private func askMod(
    _ subtype: String, _ request: [String: Any], completion: @escaping ([String: Any]?) -> Void
  ) {
    guard let runner else { return completion(nil) }
    runner.ask(subtype, request) { [weak self, weak runner] reply in
      guard let self, let runner, self.runner === runner else { return completion(nil) }
      completion(reply)
    }
  }

  private func readModRoster(force: Bool = false) {
    askMod("ui_panes", ["client_id": ModSurface.clientID]) { [weak self] reply in
      if let reply, let roster = ModSurface.Roster(reply) {
        self?.setModRoster(roster, force: force)
      } else if force {
        self?.onModPanesChange?()
      }
    }
  }

  /// Attach as this engine's surface, then read the panes it already has: a mod that opened one
  /// at `session.start` did so before anything was attached, and the pane waited for a surface.
  private func attachModSurface() {
    askMod("ui_attach", ModSurface.attach(modViewport)) { [weak self] reply in
      guard let self, reply != nil else { return }
      self.isModSurfaceAttached = true
      // This engine draws from here: the memory follows it rather than standing in for it,
      // keeping the trees of the panes its roster already names until each is drawn afresh.
      if self.showsModMemory {
        var memory = self.modMemory
        memory.take(self.modRoster)
        memory.band = self.modBand?.inert
        memory.statuses = self.modStatuses
        self.modMemory = memory
        self.showsModMemory = false
        self.onModBandChange?()
      }
      // Forced: a pane's request for the keyboard may have been met or refused before the attach
      // was answered, when nothing could be told the engine — the desk settles it again now.
      self.readModRoster(force: true)
      // The engine pushes its roster before it answers the attach, so a pane's tab can be up and
      // asked once already — answered with nothing, there being no surface yet. Ask again now.
      self.onModInvalidate?()
      self.refreshModBand()
    }
  }

  /// What the mods draw above the composer (`AbovePrompt`), as the engine last answered — nil
  /// when no mod draws there. Kept here rather than in the column, so a reload of the column only
  /// draws it and never asks for it.
  private(set) var modBand: ModSurface.Node? {
    didSet { modBandRevision += 1 }
  }
  /// Counts the band's trees, so the column draws one only when it is new.
  private(set) var modBandRevision = 0
  /// How the band's last tree laid out and where its window stands, as the column drawing it
  /// says — what a band render carries for a plugin's `$.ui.scroll` to land.
  var modBandLayout: () -> ModSurface.Layout? = { nil }
  /// The mods' status lines, a line per plugin in the order they first spoke (`$.ui.status`).
  private(set) var modStatuses: [(plugin: String, text: String)] = []
  /// The band or a status line changed.
  var onModBandChange: (() -> Void)?
  /// How wide the band is, in cells — the column's, as last measured.
  var modBandColumns = 80
  /// Whether the band was last drawn for a working turn: what a progress band reads, so a change
  /// of it is a reason to draw the band again.
  private var modBandWorking: Bool?
  /// One band render at a time; an ask that lands while one is out is answered by one more after
  /// it, a beat later — a hook that invalidates as it draws must not keep the engine asked forever
  /// at the speed of the wire.
  private var isRenderingModBand = false
  private var modBandDirty = false

  /// Ask for the band again — after attaching, on an invalidation, and when a turn starts or ends.
  func refreshModBand() {
    guard runner != nil, isModSurfaceAttached else { return }
    if isRenderingModBand {
      modBandDirty = true
      return
    }
    isRenderingModBand = true
    let working = isWorking
    modBandWorking = working
    askMod(
      "ui_render",
      ModSurface.renderBand(columns: modBandColumns, isWorking: working, layout: modBandLayout())
    ) {
      [weak self] reply in
      guard let self else { return }
      self.isRenderingModBand = false
      self.modBand = ModSurface.tree(reply)
      // Only an answer is remembered: the nil every waiting ask is handed as the engine exits
      // says nothing about what the band showed.
      if reply != nil { self.rememberModBand() }
      self.onModBandChange?()
      guard self.modBandDirty else { return }
      self.modBandDirty = false
      DispatchQueue.main.asyncAfter(deadline: .now() + ModSurface.redrawInterval) {
        [weak self] in self?.refreshModBand()
      }
    }
  }

  /// Draw the band again if the turn has started or ended since it was last drawn.
  func refreshModBandIfWorkingChanged() {
    guard isModSurfaceAttached, modBandWorking != isWorking else { return }
    refreshModBand()
  }

  /// Ask for a pane's tree. Nil when there is no engine, it refused, or no mod draws the pane.
  func renderModPane(
    _ pane: ModSurface.Pane, viewport: ModSurface.Viewport, isFocused: Bool = false,
    layout: ModSurface.Layout? = nil, completion: @escaping (ModSurface.Node?) -> Void
  ) {
    guard runner != nil, isModSurfaceAttached else { return completion(nil) }
    askMod(
      "ui_render",
      ModSurface.render(pane: pane, viewport: viewport, isFocused: isFocused, layout: layout)
    ) { [weak self] reply in
      let tree = ModSurface.tree(reply)
      // An answer drawing nothing is remembered as such; a tree is remembered as the pane draws
      // it, and an unanswered ask not at all.
      if reply != nil, tree == nil { self?.rememberModPane(pane.id, tree: nil) }
      completion(tree)
    }
  }

  /// A plugin moved a pane's window (`$.ui.scroll`); the window hands it to the pane.
  var onModScroll: ((ModSurface.ScrollMove) -> Void)?
  /// A plugin moved a pane's focus ring (`$.ui.focus`); the window hands it to the pane.
  var onModFocus: ((ModSurface.FocusMove) -> Void)?

  /// The person scrolled a pane: the engine answers with the offset it holds — the reported one,
  /// a hook's rewrite, or the one it kept when a hook denied the move — and whether the window
  /// keeps to the end.
  func scrollMod(
    _ request: [String: Any], done: @escaping (_ offset: Int?, _ followsEnd: Bool) -> Void
  ) {
    guard isModSurfaceAttached else { return done(nil, false) }
    askMod("ui_scroll", request) { reply in
      done((reply?["offset"] as? NSNumber)?.intValue, reply?["follow_end"] as? Bool == true)
    }
  }

  /// The keyboard moved in a pane: the engine answers with the element it holds the ring on,
  /// which a hook may have redirected.
  func focusMod(
    site: ModSurface.Site, isHeld: Bool, element: ModSurface.Element?, by: String = "person",
    done: @escaping (ModSurface.Element?) -> Void = { _ in }
  ) {
    guard isModSurfaceAttached else { return done(element) }
    askMod("ui_focus", ModSurface.focus(site: site, isHeld: isHeld, element: element, by: by)) {
      reply in done(reply == nil ? element : ModSurface.focusedElement(reply))
    }
  }

  /// Which pane holds the keyboard as last told to the engine; nil for the composer.
  private var toldModPaneFocus: String??

  /// The keyboard went to a pane, or left the panes (nil). Told once per change; telling it also
  /// settles a pane's standing request for the keyboard, granted or not.
  func focusModPane(_ id: String?) {
    guard isModSurfaceAttached, toldModPaneFocus != .some(id) else { return }
    toldModPaneFocus = .some(id)
    askMod("ui_pane_focus", ModSurface.paneFocus(id)) { _ in }
  }

  /// Refuse a pane's standing request for the keyboard, once per request.
  private var refusedModFocusRequest: String?

  func refuseModFocusRequest(_ id: String) {
    guard isModSurfaceAttached, refusedModFocusRequest != id else { return }
    refusedModFocusRequest = id
    toldModPaneFocus = .some(nil)
    askMod("ui_pane_focus", ModSurface.paneFocus(nil)) { _ in }
  }

  /// Whether a pane may take the keyboard it asked for (`$.ui.open({ focus: true })`): only
  /// while the composer is empty, nothing is running, and nothing waits on the person — a pane
  /// that opens while someone is typing must not take their keystrokes.
  var canGrantModFocus: Bool {
    draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !isWorking
      && pendingApproval == nil && pendingQuestion == nil && pendingGrant == nil
  }

  /// Hand the engine a press, a field's text or a pick, with the render of the site it came from
  /// (`render`, a `ui_render` request), and say when it has been handled with the tree as the
  /// handler left it — nil when the engine could not draw it, and the site asks on its own.
  /// A handler that keeps its state in a variable pushes no invalidation, so this tree is the
  /// only word that the press changed anything.
  func pressMod(
    _ press: ModSurface.Press, href: String? = nil, render: [String: Any]? = nil,
    done: @escaping (ModSurface.Node?) -> Void
  ) {
    askMod("ui_press", ModSurface.press(press, href: href, render: render)) { reply in
      done(ModSurface.drawn(reply))
    }
  }

  func inputMod(
    _ press: ModSurface.Press, value: String, submit: Bool, site: ModSurface.Site,
    render: [String: Any]? = nil, done: @escaping (ModSurface.Node?) -> Void
  ) {
    askMod(
      "ui_input",
      ModSurface.input(press, value: value, submit: submit, site: site, render: render)
    ) { reply in done(ModSurface.drawn(reply)) }
  }

  func selectMod(
    _ press: ModSurface.Press, value: String, site: ModSurface.Site,
    render: [String: Any]? = nil, done: @escaping (ModSurface.Node?) -> Void
  ) {
    askMod("ui_select", ModSurface.select(press, value: value, site: site, render: render)) {
      reply in done(ModSurface.drawn(reply))
    }
  }

  /// The band's render request, for an action taken in it to bring back.
  var modBandRender: [String: Any] {
    ModSurface.renderBand(columns: modBandColumns, isWorking: isWorking, layout: modBandLayout())
  }

  /// Take the band's tree as an action in it brought it back.
  func takeModBand(_ tree: ModSurface.Node) {
    modBand = tree
    rememberModBand()
    onModBandChange?()
  }

  /// The person closed a pane's tab. The engine may refuse (a mod's `ui.close` hook can), so the
  /// roster is read again and handed to the desk whether or not it moved: the tab went down
  /// already, and a pane still open has to come back.
  func closeModPane(_ id: String) {
    // A remembered pane has no engine to ask: it is put away here, and stays away.
    if showsModMemory {
      modMemory.panes.removeAll { $0.pane.id == id }
      if modMemory.isEmpty { showsModMemory = false }
      onModMemoryChange?()
      onModPanesChange?()
      return
    }
    askMod("ui_close", ["id": id, "client_id": ModSurface.clientID]) { [weak self] _ in
      self?.readModRoster(force: true)
    }
  }

  /// The person brought a pane's tab forward: the engine's word for which pane is shown follows,
  /// so a mod reading `$.ui.panes()` sees what the person is looking at. Said once per change.
  private var shownModPane: String?

  func showModPane(_ id: String) {
    guard isModSurfaceAttached, shownModPane != id else { return }
    shownModPane = id
    askMod(
      "ui_pane_show", ["id": id, "surface": ModSurface.surface, "client_id": ModSurface.clientID]
    ) { _ in }
  }

  /// Append an out-of-band note to the transcript. Used by the window for events that originate
  /// outside the engine's own stream — launching a `/login` terminal, for one.
  func note(_ text: String) {
    append(Transcript.note(text))
  }

  /// Open a turn on hukan's own say: the sessions this one started have reported. Not an
  /// instruction — the rail's order and the archive are the person's, and a report is the agent's
  /// own work coming back, like a task notification — and not drawn as a message, since nobody
  /// typed it: the transcript gets `shown` as a note, and the engine the text written for it.
  /// Only when the turn is free; a send would cut one, and the window waits for it to end.
  func deliverReports(_ text: String, shown: String) {
    guard !isTurnActive, state != .signedOut else { return }
    if runner == nil {
      onNeedsStart?()
      guard runner != nil else { return }
    }
    turnInput = .reports
    append(Transcript.note(shown))
    runner?.send(text)
    state = .running
    isTurnActive = true
    onStateChange?()
  }

  /// Ask the engine to move this session to `path` (`ClaudeSession.setWorkingDirectory`): the move
  /// is the engine's, since the transcript goes with it, so it needs the engine up — and does not
  /// bring it up, which only a send and Start do. The completion runs on the main thread, nil when
  /// no answer came — no engine, or one that did not take the request. Where the session stands in
  /// the window is the caller's to move once the answer says it moved.
  func moveFolder(
    to path: String, trustedDirectory: String? = nil,
    completion: @escaping (ClaudeSession.WorkingDirectoryChange?) -> Void
  ) {
    guard let runner else { return completion(nil) }
    runner.setWorkingDirectory(path, trustedDirectory: trustedDirectory) { [weak self] change in
      // Where the transcript is now, as an `EnterWorktree` result says it: what an exit's
      // resume check and the next history read go by, whether or not a pane is attached.
      if case .moved(let path, true, true) = change {
        self?.lastKnownWorktree = URL(fileURLWithPath: path)
      }
      completion(change)
    }
  }

  /// Stamp the rail's sort key and let the window take the row out of the Archived fold — for a
  /// composer send, and for a message the engine replays from Remote Control or another session.
  private func noteInstruction() {
    lastInstructedAt = Date()
    onInstructed?()
  }

  /// Take a line from the composer. Delivered straight through when the agent is idle.
  ///
  /// Mid-turn, what happens turns on whether type-ahead is already stacked. Nothing queued
  /// means this send is a redirect, not another line of work to do after: interrupt the running
  /// turn and let this line open the next one the moment the interrupt lands, rather than
  /// holding it until the turn finishes on its own. With a queue already building, the send is
  /// deliberate type-ahead, so it joins the queue as before.
  ///
  /// `input` says whose message it is: a side session's brief is another session's, not the
  /// person's, whatever path it takes in (see `TurnInput`).
  func send(_ text: String, attachments: [Attachment] = [], from input: TurnInput = .person) {
    // `/login` and `/logout` are interactive built-in commands: their OAuth/browser flow needs
    // a real TTY, so sending them over stream-json would just hang on a turn that never ends.
    // Hand the bare verb to the window to run in a terminal instead — this is the one path out
    // of `.signedOut`, but it is intercepted in any state so a deliberate `/logout` works too.
    let command = text.trimmingCharacters(in: .whitespacesAndNewlines)
    if command == "/login" || command == "/logout" {
      onLoginRequested?(String(command.dropFirst()))
      return
    }
    // A signed-out session cannot take a turn — the engine is gone. Drop the line rather than
    // opening a turn that would never be answered; the note already says to run /login.
    if state == .signedOut { return }
    // A side chat whose engine went has nothing left to say this to (see `hasSideChatEnded`).
    if hasSideChatEnded { return }
    // The send is the instruction that orders the rail. Stamp it here — for the immediate
    // deliver, a queued type-ahead line, and a redirect alike — so ordering tracks when you
    // last engaged this session, not the agent's own chatter. `/login` and the signed-out drop
    // returned above, so neither reorders anything.
    // And it is your decision about this session, not just a timestamp: a send is what takes an
    // archived one back out of the fold. Fired before the start below, so the row is already out
    // when the engine's first state change reloads the rail.
    noteInstruction()
    turnInput = input
    if input == .person { wakesSincePerson = 0 }
    // Start is deferred to the first send, so a new or merely-viewed session spawns no `claude`
    // until you actually talk to it. Bring the process up now; bail if it could not start —
    // already owned by another process, in which case `start` left a note. The engine's outbox
    // holds this turn's text until it finishes initializing, so delivering right after is safe.
    if runner == nil {
      onNeedsStart?()
      guard runner != nil else { return }
    }
    if isTurnActive {
      // The turn is only truly waiting on you once the agent has asked — a permission prompt
      // or a question. Blocked like that it never ends on its own, so a queued line would
      // wait forever: take the send as the reply, resolve the prompt, and let this line open
      // the next turn now. While the agent is merely working, a send is type-ahead and joins
      // the queue — which is the whole point of the queue; interrupting there would mean it
      // never fills. A queued line keeps its attachments as attachments, so whenever it does
      // go out it takes the same route an immediate send does — an image as an image.
      // A question is answered on its own card, in the Other row that carries the focus while
      // the card is up — so a line typed down here is the other thing you might mean, and it
      // means what it means for an approval and a grant: the decision is dropped, the turn is
      // cut, and this line opens the next one. It answered the question once, and the two boxes
      // were then one act apart with nothing saying which was which; now the box holding the
      // focus answers and the one you have to move to interrupts.
      if pendingApproval != nil || pendingQuestion != nil || pendingGrant != nil {
        queuedMessages.insert(QueuedMessage(text: text, attachments: attachments), at: 0)
        interrupt(resending: true)
        return
      }
      queuedMessages.append(QueuedMessage(text: text, attachments: attachments))
      onStateChange?()
      return
    }
    deliver(text, attachments: attachments)
  }

  /// Record a message in the transcript and hand it to the engine. Shared by the paths that
  /// open a turn (`deliver`) and the one that jumps a queued line straight to the engine
  /// mid-turn (`sendQueuedNow`), which is why it does not touch turn state itself.
  private func recordAndSend(_ text: String, attachments: [Attachment] = []) {
    // A file that is not an image goes to the engine as its path in text, so the path is what
    // the message says — and what it reads as when the transcript is read back.
    let said = ([text] + attachments.filter { !$0.isImage }.map(\.path))
      .filter { !$0.isEmpty }.joined(separator: "\n")
    let opens = title == nil
    if opens {
      // The same shape the store gives a title read back off disk, so a session's row does not
      // change form when it is restored (see `ClaudeSessionStore.titleLine`).
      let guess = ClaudeSessionStore.titleLine(from: said)
      title = guess.isEmpty ? (attachments.isEmpty ? "" : "画像") : guess
    }
    hasSent = true
    // A message opens the next turn, which the last one's box and status do not outlive.
    notePrompted()
    appendUserMessage(
      Transcript.userMessage(
        said,
        images: attachments.filter(\.isImage).compactMap { NSImage(contentsOfFile: $0.path) },
        forkAnchor: lastRecordUUID))
    runner?.send(text, attachments: attachments)
    askForTitle(opening: opens ? said : nil)
  }

  /// Actually hand a message to the engine and open a turn. Only reached when no turn is in
  /// flight — from `send` directly, or from `flushQueue` as each turn ends.
  private func deliver(_ text: String, attachments: [Attachment] = []) {
    recordAndSend(text, attachments: attachments)
    state = .running
    isTurnActive = true
    onStateChange?()
  }

  /// Put type-ahead back after a restart. Drafts only: this does not open a turn, so nothing is
  /// sent until you press "send now" or the session's next turn ends and flushes the queue.
  /// Whether this conversation can be cut back where it stands.
  ///
  /// Not while another live process owns the session. A rollback is only real once the engine
  /// holding the conversation applies it, and the engine holding a held session is not hukan's
  /// to speak to — so the cut would sit unapplied while the holder went on appending to a
  /// conversation hukan had already stopped showing, and would then, whenever that process
  /// finally exited, throw away everything it had done in between. Forking is unaffected: it
  /// only reads the source, which is why the two verbs differ here.
  var canRollBack: Bool { heldByPID == nil }

  /// Cut this conversation back to just before one of its messages, and bring the engine with it.
  ///
  /// `keeping` is how much of the transcript survives — the same prefix a fork taken at the same
  /// point would inherit. A running engine cuts its own conversation in place, over the stream
  /// it is already listening to; it used to be cycled instead, which threw away a warm process
  /// and everything it had loaded in order to undo one exchange. The relaunch is still what a
  /// session that is *not* running takes, since there is nobody to ask — the cut rides in on
  /// `--resume-session-at` at its next start, which is the same thing later.
  ///
  /// This is where the two undo verbs stop sharing a mechanism: a fork is still a launch
  /// (`--fork-session` is the only way to get a second session out of one conversation), while a
  /// rollback is now a message. What they still share is that neither deletes anything — the
  /// messages after the cut leave the pane, not the disk, and stay in the jsonl unreachable
  /// rather than gone.
  func rollBack(to anchor: String, keeping prefixLength: Int) {
    guard canRollBack else { return }
    // A running engine is asked to cut its own conversation, which it does in place. Only when
    // there is nobody to ask — the engine is down, or hukan never learned the message's uuid —
    // does the cut have to ride in on a relaunch instead.
    if isRunning, let target = userMessages.last(where: { $0.anchor == anchor })?.uuid {
      let lastSeen = lastUserMessageUUID
      runner?.rewindConversation(to: target, lastSeen: lastSeen) { [weak self] response in
        guard let self else { return }
        guard response?["rewound"] as? Bool == true else {
          // The engine kept the conversation, so hukan must keep it too: cutting the pane here
          // would show a rollback that did not happen. Its reasons are all states that pass —
          // a turn in flight, queued input, a pending answer — so saying which one is what
          // makes "try again in a moment" the obvious next move.
          let reason = response?["error"] as? String
          self.append(
            Transcript.error(
              "Could not roll back: \(reason ?? "the engine did not answer").")
          )
          self.onStateChange?()
          return
        }
        self.applyRollBack(to: anchor, keeping: prefixLength)
      }
      return
    }
    rollbackAnchor = anchor
    applyRollBack(to: anchor, keeping: prefixLength)
  }

  /// Drop everything after the cut from the pane and move the branch point back with it. The
  /// messages leave the transcript, not the disk: they stay in the jsonl, unreachable rather
  /// than gone.
  private func applyRollBack(to anchor: String, keeping prefixLength: Int) {
    lastRecordUUID = anchor
    // The cut may take the streamed span with it; whatever streams next must open a fresh run
    // rather than replace through a document that no longer holds this one.
    streamStart = nil
    pendingStreamText = ""
    // Newer than anything the cut keeps, so they go with it.
    heldUserMessages = []
    let length = min(max(prefixLength, 0), transcript.length)
    transcript.deleteCharacters(in: NSRange(location: length, length: transcript.length - length))
    // The cut message and everything after it are unreachable now, so their uuids would only
    // mislead a second rollback — and the one before the cut is what the engine must be told
    // has been seen next time.
    if let index = userMessages.lastIndex(where: { $0.anchor == anchor }) {
      userMessages.removeSubrange(index...)
    }
    onReload?()
    onStateChange?()
    // The conversation just got shorter, which is the other thing that moves the context figure.
    refreshContextUsage()
    replayPlan(through: anchor)
  }

  /// The plan as the conversation stood at `anchor`, read off the transcript: the calls after the
  /// cut are unreachable now, and so is what they did to the list.
  private func replayPlan(through anchor: String) {
    let reads = startPlanRead()
    guard let home = lastKnownWorktree else { return }
    let conversation = id
    DispatchQueue.global(qos: .userInitiated).async {
      let events = ClaudeSessionStore.planEvents(id: conversation, worktree: home, through: anchor)
      DispatchQueue.main.async { [weak self] in
        guard let self, self.id == conversation else { return }
        self.landPlanRead(events, reads: reads)
      }
    }
  }

  /// A cut's read of the plan begins: the plan it cut is forgotten, and what is returned is the
  /// token its result must still match to land (`planReads`).
  func startPlanRead() -> Int {
    forgetPlan()
    onStateChange?()
    return planReads
  }

  /// A cut's read lands — unless another cut, or anything else that forgot the plan, came after
  /// it, in which case it is the plan of a conversation that is no longer on screen.
  func landPlanRead(_ events: [TurnPlan.Event], reads: Int) {
    guard reads == planReads else { return }
    adoptPlan(read: events)
  }

  /// Show the conversation a branch inherits, before its engine has written a line of it.
  ///
  /// The engine does write it — that is what `--fork-session` is — but not until it launches,
  /// and a branch that opens to an empty pane reads as having lost the context it was made to
  /// keep. What is handed in is the source session's own rendered transcript, cut at the fork
  /// point, so the two panes agree to the character without re-reading or re-rendering anything.
  /// `anchor` becomes this session's branch point in turn, so a second fork taken before the
  /// first reply still has somewhere to cut.
  func seedForkedConversation(_ inherited: NSAttributedString, anchor: String) {
    transcript.setAttributedString(inherited)
    lastRecordUUID = anchor
    onReload?()
  }

  /// What was saved is `flattened` text, so a restored line's files are the paths inside it.
  func restoreQueue(_ messages: [String]) {
    guard queuedMessages.isEmpty, !messages.isEmpty else { return }
    queuedMessages = messages.map { QueuedMessage(text: $0, attachments: []) }
  }

  /// One turn ended. Send the next queued line if there is one, which opens the next turn;
  /// otherwise the session is genuinely idle and ready for fresh input.
  private func flushQueue() {
    isTurnActive = false
    // The turn was stopped by hand, so what is queued waits for you rather than going out on
    // the stop button's behalf. One turn's hold only: a later turn flushes as it always did.
    if queueHeldByInterrupt {
      queueHeldByInterrupt = false
      return
    }
    guard !queuedMessages.isEmpty else { return }
    let next = queuedMessages.removeFirst()
    deliver(next.text, attachments: next.attachments)
  }

  // MARK: - Queue controls (the buttons on each type-ahead line)

  /// Send a queued line to the engine right now instead of waiting for the turn to end. The
  /// engine takes it into its own input queue and runs it after the current turn, so it jumps
  /// ahead of everything still held here without a mid-turn write racing the active turn.
  func sendQueuedNow(at index: Int) {
    guard queuedMessages.indices.contains(index) else { return }
    let message = queuedMessages.remove(at: index)
    recordAndSend(message.text, attachments: message.attachments)
    onStateChange?()
  }

  /// The last line queued, sent now — Return on the empty composer. A line typed mid-turn
  /// joins the queue on its first Return, and a second Return, with nothing left in the field,
  /// is the same hand saying it did not mean to wait: the send-now button of the row it just
  /// made, without reaching for it. The last row rather than the first, because the last is the
  /// one the hand just left; the ones before it were queued deliberately and stay queued.
  func sendLastQueuedNow() {
    sendQueuedNow(at: queuedMessages.count - 1)
  }

  /// Drop a queued line — it was typed ahead and is no longer wanted.
  func removeQueued(at index: Int) {
    guard queuedMessages.indices.contains(index) else { return }
    queuedMessages.remove(at: index)
    onStateChange?()
  }

  /// Pull a queued line back out for editing: it leaves the queue and is returned whole,
  /// attachments included, so the composer can reopen it as it was queued. Re-sending it queues
  /// it afresh at the end.
  func takeQueued(at index: Int) -> QueuedMessage? {
    guard queuedMessages.indices.contains(index) else { return nil }
    let message = queuedMessages.remove(at: index)
    onStateChange?()
    return message
  }

  /// Change the model. Applied live if the session is running, and remembered either way so
  /// the next launch uses it. The picker calls this; nothing else should touch `model`.
  func setModel(_ model: String) {
    self.model = model
    // The user's explicit pick supersedes what the engine last reported, so the picker follows
    // the choice rather than snapping back to the reported model on the next refresh.
    reportedModel = nil
    if let runner {
      runner.setModel(model)
      modelPickedWhileDown = nil
    } else {
      modelPickedWhileDown = model
    }
    onStateChange?()
  }

  /// A model picked while no engine was running, for the next start to send. A fresh engine is
  /// launched on `model` (`--model`), but a resumed one starts on the model it remembered and
  /// passes over the flag (`ClaudeSession.launchArguments`) — so the pick goes down the open stream
  /// as soon as the engine is up, the way a pick on a running session does. Without it the engine
  /// reported its old model on the first turn and the picker snapped back to it.
  private(set) var modelPickedWhileDown: String?

  /// Ask this session's engine for the account's plan usage. The figures are account-wide, not
  /// this session's, so any running session answers for all of them — which is why the caller
  /// picks whichever one happens to be up rather than tracking a particular one. Nil when the
  /// engine is down or has no plan limits to report; the completion always runs.
  func requestUsage(completion: @escaping (ClaudeUsage.Snapshot?) -> Void) {
    guard let runner, runner.isRunning else {
      completion(nil)
      return
    }
    runner.requestUsage { completion($0.flatMap(ClaudeUsage.parse)) }
  }

  /// The context reading as of the last time it was asked for, so a reselect or a reload shows
  /// the last figure rather than blanking while a fresh one is on its way. Nil until the session
  /// has connected and answered once.
  private(set) var contextUsage: ContextUsage?

  /// Re-read what this session's context window is spent on. A no-op while one is in flight and
  /// while the engine is down — with nothing to ask, the last reading stands.
  ///
  /// Driven from the end of a turn rather than by a timer: the conversation is the only thing
  /// that moves the figure, and a turn ending is exactly when it has moved. The engine answers
  /// locally, so this costs a line on a stream that is already open.
  func refreshContextUsage() {
    guard let runner, runner.isRunning, !isContextUsageInFlight else { return }
    isContextUsageInFlight = true
    runner.requestContextUsage { [weak self] payload in
      guard let self else { return }
      self.isContextUsageInFlight = false
      guard let usage = payload.flatMap(ContextUsage.init(payload:)) else { return }
      self.contextUsage = usage
      self.onStateChange?()
    }
  }

  private var isContextUsageInFlight = false

  /// Change how much reaches the approval card. Live when running, remembered for next launch.
  func setPermissionMode(_ mode: PermissionMode) {
    guard mode != permissionMode else { return }
    permissionMode = mode
    runner?.setPermissionMode(mode.rawValue)
    onStateChange?()
  }

  /// Put this conversation on the bridge, or take it off.
  ///
  /// Unlike the model and the mode this is *not* remembered for the next launch, and that is the
  /// point: turning it on sends the conversation to Anthropic's servers so another device can
  /// read it, and a preference of hukan's that quietly did that again tomorrow would be hukan
  /// deciding it once on the person's behalf forever. The standing answer, if they want one,
  /// already exists — `remoteControlAtStartup`, user scope, in Claude Code's own settings, which
  /// arrives as `startsOnItsOwn` and is applied at start. Master data where it already is; hukan
  /// gains no setting for this and has no settings window to put one in.
  ///
  /// Nothing happens without a live engine: the bridge is the engine's, so there is nothing to
  /// ask when it is not up, and the control is disabled there rather than queuing an intent.
  func setRemoteControl(_ enabled: Bool) {
    guard let runner, remoteControl?.isAvailable == true, !isSettingRemoteControl else { return }
    guard enabled != bridgeState.isOn else { return }
    isSettingRemoteControl = true
    // Optimistic only as far as "something is happening": the settled state is whatever
    // `bridge_state` says, and the reply below only has to catch the case where it says nothing.
    if enabled { bridgeState = .connecting }
    onStateChange?()
    runner.setRemoteControl(enabled, name: enabled ? title : nil) { [weak self] reply in
      guard let self else { return }
      self.isSettingRemoteControl = false
      // A refusal or a dead engine. `bridge_state` is what reports success, so there is nothing
      // to do on the happy path here — but a refusal sends no state at all, and without this the
      // control would sit on "connecting" for the life of the session.
      // The address rides in on the reply and nowhere else, so it is taken before the state is
      // settled below — whichever of the two completes the pair writes the note.
      if enabled { self.remoteControlURL = (reply?["session_url"] as? String).flatMap(URL.init) }
      if reply == nil, self.bridgeState == .connecting {
        self.applyBridge(.failed(nil))
      } else if !enabled {
        // A disable is answered by the reply; the engine does not always follow it with a state.
        self.applyBridge(.off, asked: true)
      } else {
        self.applyBridge(self.bridgeState)
      }
      self.onStateChange?()
    }
  }

  /// Move the bridge to a new state and say what that means in the conversation.
  ///
  /// One place, because the two things that move it disagree about which of them speaks: a state
  /// pushed by the engine (`bridge_state`) reports a drop, a reconnect and the engine's own
  /// retries, while a *disable* hukan asks for is answered by the reply and not always followed
  /// by a state at all. Narrating at either site alone therefore missed half the transitions.
  ///
  /// The transcript is the right place for all three notes because they are facts about the
  /// conversation rather than about the window: this exchange left the machine here, came back
  /// there, and the address is what someone reading it back would need. The header's antenna
  /// cannot carry them — it only ever shows the two states you can choose between, so on its own
  /// a failure reads as the toggle not having taken.
  private func applyBridge(_ new: ClaudeBridgeState, asked: Bool = false) {
    let previous = bridgeState
    bridgeState = new
    if !new.isOn { remoteControlURL = nil }
    switch new {
    case .connected:
      // Written once per address, so the engine reconnecting on its own does not repeat it, and
      // never for a bridge that came up without one — a note offering no way in says nothing.
      guard let url = remoteControlURL, announcedRemoteControlURL != url else { return }
      announcedRemoteControlURL = url
      append(
        Transcript.note(
          "Remote Control is on — continue here, on your phone, or at \(url.absoluteString)",
          linking: url))
    case .off:
      // Only for a disable someone asked for, and only from a bridge that was actually up. The
      // engine drops and reattaches on its own, and a line each way would bury the conversation
      // the bridge exists to carry — the reasoning that already keeps retries out of here. The
      // antenna and the pill going quiet is what reports a drop; they are on screen.
      guard asked, previous == .connected else { return }
      announcedRemoteControlURL = nil
      append(Transcript.note("Remote Control is off — this conversation is local again."))
    case .failed(let detail):
      // Only ever from a word the engine uses for a failure, so this is its claim and not a guess
      // at one. Narrated on the transition alone: the engine retries.
      guard previous != new else { return }
      append(
        Transcript.error(
          "Remote Control " + (previous == .connected ? "disconnected" : "failed")
            + (detail.map { ": \($0)" } ?? ".")))
    case .connecting:
      break
    }
  }

  /// Change reasoning effort. Remembered and applied at the next launch (no runtime control),
  /// so a running session keeps its current effort until it restarts.
  func setEffort(_ effort: String) {
    guard effort != self.effort else { return }
    self.effort = effort
    // Effort is launch-only. A New Session is started eagerly just to read the roster; if nothing
    // has been sent yet, tear that process down so the next send respawns it with the new effort
    // (it wrote no transcript, so the respawn is clean). Once a message has gone — or the session
    // is not running — the change simply waits for the next natural start.
    if runner != nil && !hasSent {
      pendingEffortRestart = true
      runner?.terminate()
    }
    onStateChange?()
  }

  /// Show a remembered roster on a session that has not connected yet — a restored one, or a
  /// freshly created one in the instant before its own initialize returns. Never overwrites a live
  /// roster: the session's own reply wins the moment it arrives.
  func seedModels(_ models: [ClaudeModel]) {
    guard availableModels.isEmpty, !models.isEmpty else { return }
    availableModels = models
  }

  /// Show a command list this session has not been told yet — the one the window last heard from
  /// any of its sessions. Never overwrite a live list, because the engine's own answer is about
  /// *this* worktree and a seeded one is only a good guess — but a seed does give way to a later
  /// seed, since the window's list grows after initialize (a mod registers its commands from
  /// `session.start`) and a session that has not started would otherwise keep the first answer.
  func seedCommands(_ commands: [ClaudeCommand]) {
    guard !hasOwnCommands, !commands.isEmpty else { return }
    availableCommands = commands
  }

  /// This session's own engine's list — from its initialize reply, or a `commands_changed` push
  /// that replaces it whole, as the engine asks a client to.
  private func takeCommands(_ commands: [ClaudeCommand]) {
    guard !commands.isEmpty else { return }
    hasOwnCommands = true
    availableCommands = commands
    onCommands?(commands)
    onStateChange?()
  }

  /// Take the window's answer about Remote Control, for a session with no engine of its own to
  /// ask. Never overwrites one this session's own engine gave: that one is current, and it is
  /// also the only one whose `autoOnByDefault` was resolved against this very process.
  func seedRemoteControl(_ availability: ClaudeRemoteControl?) {
    guard remoteControl == nil, let availability else { return }
    remoteControl = availability
  }

  /// Whether an engine of this session's own is up. The bridge is the engine's to hold, so this is
  /// what separates "hukan can offer this" from "hukan can ask for it now" — there is nothing to
  /// queue an intent against, and a switch that silently meant "next time you start" would be the
  /// remembered choice this deliberately does not keep.
  var hasLiveEngine: Bool { runner != nil }

  /// Answer the approval on screen. Denying ends the agent's turn rather than the session.
  func resolveApproval(allow: Bool) {
    guard let approval = pendingApproval else { return }
    pendingApproval = nil
    runner?.respond(requestID: approval.requestID, allow: allow, updatedInput: approval.input)
    // Allow leaves no trace — the tool runs and its result is the record, the way the CLI does
    // it. Deny does: the tool did NOT run, which a bare gap would read as nothing happening.
    if !allow { append(Transcript.note("→ denied \(approval.toolName)")) }
    state = .running
    onStateChange?()
  }

  /// One JSON-RPC message for a server hukan hosts — its own, or the desktop app's `ccd_window`,
  /// `ccd_pr`, `ccd_session_mgmt` or `ccd_turn` —
  /// arrived on this session's stream. The handshake and the tool list are the protocol's; a call
  /// goes to `performTool` — only for a tool that server lists (`HukanMCP.handle`). The reply goes to the runner that
  /// asked, not whichever is up when the answer comes — a call waiting on a card can outlive a
  /// restart.
  private func handleMCPMessage(requestID: String, request: [String: Any]) {
    let server = request["server_name"] as? String
    let tools: [[String: Any]]? =
      switch server {
      case HukanMCP.serverName: HukanMCP.toolList
      case WindowMCP.serverName: WindowMCP.toolList
      case PullRequestMCP.serverName: PullRequestMCP.toolList
      case SessionManagementMCP.serverName: SessionManagementMCP.toolList
      case TurnPlanMCP.serverName: TurnPlanMCP.toolList
      default: nil
      }
    guard let runner, let server, let tools, let message = request["message"] as? [String: Any]
    else {
      self.runner?.declineControlRequest(id: requestID, cancelled: false)
      return
    }
    HukanMCP.handle(
      message, server: server, tools: tools,
      handler: { [weak self] call, done in
        guard let self else {
          done(.error("the session is gone"))
          return
        }
        self.performTool(call, done: done)
      },
      reply: { response in runner.respondToMCP(requestID: requestID, response: response) })
  }

  /// One call to a hosted tool. The session's own tags are the session's to answer — no tab is
  /// involved, so neither is the window; everything else is a tab, and goes to the desk.
  func performTool(_ call: HukanMCP.Call, done: @escaping (HukanMCP.Outcome) -> Void) {
    if call.name == HukanMCP.setTagsTool {
      guard let tags = call.strings("tags") else {
        done(.error("`tags` must be a list of strings"))
        return
      }
      if setTags(tags) { onTagsChange?() }
      done(.text(self.tags.isEmpty ? "No tags." : self.tags.joined(separator: "\n")))
      return
    }
    // The plan is the session's too, and only draws its card.
    if call.server == TurnPlanMCP.serverName {
      if call.name == TurnPlanMCP.wrapUpTool { return answerWrapUpCall(call, done: done) }
      answerPlanCall(call, done: done)
      return
    }
    guard let onBrowserTool else {
      done(.error("hukan has no window to answer this in"))
      return
    }
    onBrowserTool(call, done)
  }

  /// A browser tool call needs a tab it has not been given: put the card up and hold the call.
  /// One at a time — the engine runs one tool at a time, so a second cannot arrive while the
  /// first waits.
  func requestGrant(
    tabID: UUID, title: String, url: String, level: BrowserGrant.Level, opening: Bool = false,
    machine: Bool = false, closing: Bool = false, saving: Bool = false, stopping: Bool = false,
    proposal: Bool = false, offer: Bool = false, consent: SessionConsent? = nil,
    decide: @escaping (BrowserGrant.Level?) -> Void
  ) {
    pendingGrant = PendingGrant(
      tabID: tabID, title: title, url: url, level: level, opening: opening, machine: machine,
      closing: closing, saving: saving, stopping: stopping, proposal: proposal, offer: offer,
      consent: consent, decide: decide)
    state = .needsAttention
    touch()  // needing you is activity; float it up so it is easy to find
    onStateChange?()
  }

  /// Answer the grant card: the level shared, or nil for declined. Either way it is on the
  /// record — what the agent was given is the one fact about a tab worth reading back later.
  func resolveGrant(_ level: BrowserGrant.Level?) {
    guard let grant = pendingGrant else { return }
    pendingGrant = nil
    if let consent = grant.consent {
      append(
        Transcript.note(
          level == nil
            ? "→ declined to let the agent \(consent.act)" : "→ let the agent \(consent.act)"))
      state = .running
      onStateChange?()
      grant.decide(level == nil ? nil : .drive)
      return
    }
    if grant.proposal {
      append(
        Transcript.note(
          level != nil
            ? "→ started \u{201C}\(grant.title)\u{201D}"
            : grant.offer
              ? "→ \u{201C}\(grant.title)\u{201D} to be done here"
              : "→ did not start \u{201C}\(grant.title)\u{201D}"))
      state = .running
      onStateChange?()
      grant.decide(level)
      return
    }
    let name = "\u{201C}\(grant.opening && !grant.machine ? grant.url : grant.title)\u{201D}"
    let act = grant.opening ? "opened \(name) for the agent" : "shared \(name) with the agent"
    if grant.machine {
      let what =
        grant.saving
        ? "save \u{201C}\(grant.url)\u{201D} as a template"
        : grant.closing
          ? "delete \(name)"
          : grant.stopping
            ? "suspend \(name)" : grant.opening ? "open a machine from \(name)" : "use \(name)"
      append(
        Transcript.note(
          level == nil ? "→ declined to let the agent \(what)" : "→ let the agent \(what)"))
      state = .running
      onStateChange?()
      grant.decide(level)
      return
    }
    switch level {
    case .read?: append(Transcript.note("→ \(act) (read)"))
    case .drive?: append(Transcript.note("→ \(act) (read and drive)"))
    case nil: append(Transcript.note("→ declined to \(grant.opening ? "open" : "share") \(name)"))
    }
    state = .running
    onStateChange?()
    grant.decide(level)
  }

  /// The turn ended, or the engine went, with a grant card up: the call is over whatever the
  /// card would have said, and the closure holding it must not wait for an answer that will
  /// never come. Silent, unlike `resolveGrant` — nothing was decided.
  private func declinePendingGrant() {
    guard let grant = pendingGrant else { return }
    pendingGrant = nil
    grant.decide(nil)
  }

  /// Answer the question on screen with the chosen option labels — more than one only when the
  /// question is `multiSelect`, none at all when it is skipped. Advances to the next question;
  /// once the last is answered, all the choices go back to the model at once.
  func answerQuestion(_ optionLabels: [String]) {
    guard var question = pendingQuestion else { return }
    // Several picks are still one line: the `[User answered <header>]` prefix is per question,
    // not per choice, and that exact shape is what the engine reads as direct user intent.
    let label = optionLabels.isEmpty ? "(skipped)" : optionLabels.joined(separator: ", ")
    question.answers.append((question.current.header, label))
    let next = question.index + 1
    if next < question.questions.count {
      question.index = next
      question.ticked = []
      question.previewsOpen = []
      question.other = ""
      pendingQuestion = question
      onStateChange?()
      return
    }
    pendingQuestion = nil
    // The answer is both sent to the model and shown in the transcript — one text, the way the
    // CLI does it, so what you chose is on the record instead of a bare "answered".
    let answer = Self.answerMessage(question.answers)
    runner?.respondDeny(requestID: question.requestID, message: answer)
    append(Transcript.userMessage(answer, forkAnchor: lastRecordUUID))
    state = .running
    onStateChange?()
  }

  /// Tick or untick one option of a multi-select question. It goes through the session rather
  /// than staying in the card so that the state survives the card being rebuilt, which is also
  /// why this reports a change: the card is redrawn from it, ticks and all.
  func toggleQuestionOption(_ index: Int) {
    guard var question = pendingQuestion else { return }
    if question.ticked.contains(index) {
      question.ticked.remove(index)
    } else {
      question.ticked.insert(index)
    }
    pendingQuestion = question
    onStateChange?()
  }

  /// Hold what is being typed into the card's Other row. Unlike the ticks this reports no
  /// change: the field on screen is already showing the text, so a redraw per keystroke would
  /// rebuild the card — and the focus and the caret with it — under someone who is typing. What
  /// it is for is the rebuild somebody *else* causes, which finds the draft here.
  func setQuestionOther(_ text: String) {
    guard var question = pendingQuestion else { return }
    question.other = text
    pendingQuestion = question
  }

  /// Open or fold one option's preview. Same reasoning as the ticks, and the same round trip.
  func toggleQuestionPreview(_ index: Int) {
    guard var question = pendingQuestion else { return }
    if question.previewsOpen.contains(index) {
      question.previewsOpen.remove(index)
    } else {
      question.previewsOpen.insert(index)
    }
    pendingQuestion = question
    onStateChange?()
  }

  /// The answer the model reads in place of a dialog result, and the same text shown in the
  /// transcript: one line per question in the `[User answered <header>]: <choice>` shape the
  /// engine recognises as direct user intent — its system prompt trusts that exact prefix.
  static func answerMessage(_ answers: [(header: String, label: String)]) -> String {
    answers
      .map { "[User answered \($0.header.isEmpty ? "AskUserQuestion" : $0.header)]: \($0.label)" }
      .joined(separator: "\n")
  }

  /// Read the `questions` array out of an `AskUserQuestion` tool input.
  static func parseQuestions(_ input: [String: Any]) -> [AgentQuestion] {
    guard let raw = input["questions"] as? [[String: Any]] else { return [] }
    return raw.map { entry in
      let options = (entry["options"] as? [[String: Any]] ?? []).map {
        QuestionOption(
          label: $0["label"] as? String ?? "",
          description: $0["description"] as? String ?? "",
          preview: $0["preview"] as? String ?? "")
      }
      return AgentQuestion(
        header: entry["header"] as? String ?? "",
        question: entry["question"] as? String ?? "",
        options: options,
        multiSelect: entry["multiSelect"] as? Bool ?? false)
    }
  }

  /// The tools that move the task list, and so the ones whose results are worth re-reading the
  /// store after. `TaskStop` and `TaskOutput` share the prefix and are nothing to do with it —
  /// they drive background tasks — which is why this is a list and not a `hasPrefix`.
  static func writesTasks(tool name: String) -> Bool {
    name == "TaskCreate" || name == "TaskUpdate"
  }

  /// The `task_type`s that are an agent at work — a subagent, a workflow's, or one in the cloud —
  /// out of everything the engine tracks as a task (`backgroundTasks` says why shells are not).
  static let agentTaskTypes: Set<String> = ["local_agent", "local_workflow", "remote_agent"]

  /// Stop the running turn. Type-ahead behind it survives either way — it is text you typed,
  /// and the stop button is the one place nothing would hand it back — but what happens to it
  /// next is the difference between the two callers. From a redirecting send
  /// (`resending: true`) the single queued line *is* the redirect, so it opens the next turn
  /// the moment the engine's cut-turn `result` lands and `flushQueue` runs. From the stop
  /// button (`resending: false`) stopping is the whole of what was asked for, so the queue is
  /// held instead: the lines stay above the composer with their send-now, edit and drop
  /// buttons, and going on is your next decision rather than something the stop button made on
  /// its own. That leaves a session idle with a queue, which is the state a relaunch already
  /// restores into.
  func interrupt(resending: Bool = false) {
    queueHeldByInterrupt = !resending
    isTurnActive = false
    interruptedTurn = true
    // Leaving any kind of request unanswered would strand the engine, so reply first.
    if pendingApproval != nil { resolveApproval(allow: false) }
    if pendingGrant != nil { resolveGrant(nil) }
    if let question = pendingQuestion {
      pendingQuestion = nil
      runner?.respondDeny(
        requestID: question.requestID, message: "The user dismissed the question.")
    }
    runner?.interrupt()
    onStateChange?()
  }

  /// The engine's process is gone: what it held goes with it, and (b) says why, unless the exit
  /// was asked for. Internal rather than private so a test can end an engine without one.
  func engineExited(status: Int32) {
    // Whether this exit was asked for — the person's stop or a teardown of hukan's own. Taken
    // and cleared here, once, so it cannot outlive this engine into the next.
    let asked = self.deliberateStop
    self.deliberateStop = false
    // Read before the runner goes: the tail lives on it.
    let stderr = self.runner?.lastError
    self.runner = nil
    if self.isSideChat {
      self.hasSideChatEnded = true
      if !asked {
        self.append(
          Transcript.note(
            "This side chat's engine stopped, and what was said here went with it. Open a new "
              + "side chat to ask again."))
      }
    }
    // The panes were that engine's, drawn by mods it was running: nothing is left to draw them.
    // What they last showed stays up, marked as old, until an engine draws them again.
    if !self.modMemory.isEmpty {
      self.showsModMemory = true
      self.onModMemoryChange?()
    }
    self.isModSurfaceAttached = false
    self.setModRoster(ModSurface.Roster())
    self.modBand = nil
    self.modStatuses = []
    self.shownModPane = nil
    self.toldModPaneFocus = nil
    self.refusedModFocusRequest = nil
    self.isRenderingModBand = false
    self.modBandDirty = false
    self.modBandWorking = nil
    self.onModBandChange?()
    // The bridge was that process's, so it does not survive it: a state kept here would say a
    // phone can reach a conversation nothing is holding. Availability does survive — it is a
    // fact about the install rather than about this process, and dropping it would take the
    // control off the header of a session the user has merely stopped.
    // Assigned rather than run through `applyBridge`: the engine going is not the bridge being
    // switched off, and a line saying so on every stop and restart would narrate the process's
    // life in a conversation that is about something else.
    self.bridgeState = .off
    self.remoteControlURL = nil
    self.announcedRemoteControlURL = nil
    self.isSettingRemoteControl = false
    // A run the engine died in the middle of will never be closed by its `assistant`, so what
    // was sent under it is drawn now rather than held for good.
    self.streamStart = nil
    self.releaseHeldUserMessages()
    // The process is gone, which is the whole of what a deferred stop was waiting for. Run it
    // before the branches below, because each of those is an exit too and the work is owed
    // whichever way this one was reached.
    self.completePendingStop()
    self.pendingApproval = nil
    self.pendingQuestion = nil
    self.declinePendingGrant()
    // The turn is over and nothing can deliver what was queued, so drop it rather than
    // firing it into a fresh process on the next start.
    self.isTurnActive = false
    // An interrupt still waiting on its turn's `result` waits for good: the next engine's first
    // turn is not the one that was cut, and must not end as `.cutByYou`.
    self.interruptedTurn = false
    self.subagentHandoff = false
    // A reset whose new conversation never named itself is not one to wait for any more: the
    // session stays on the conversation it has.
    self.pendingReset = nil
    // Its subagents were the process's; nothing is left to report how they ended.
    self.backgroundTasks.removeAll()
    self.queuedMessages.removeAll()
    self.queueHeldByInterrupt = false
    // A deliberate respawn of a not-yet-sent session to pick up a launch-only setting (effort):
    // reset to the un-started state and let the next send bring it back. Crucially NOT detached —
    // it wrote no transcript, so that next start must be a fresh `--session-id`, not a `--resume`.
    if self.pendingEffortRestart {
      self.pendingEffortRestart = false
      self.state = .idle
      self.onStateChange?()
      return
    }
    // A deliberate restart: the engine we just tore down comes straight back, resuming from the
    // transcript it flushed on the way out. Detached (unlike the effort restart) precisely
    // because there is a transcript now, so the respawn must `--resume` rather than open a fresh
    // id on top of it.
    if self.pendingRestart {
      self.pendingRestart = false
      self.state = .idle
      // Resume only if there is a transcript to resume onto. A New Session cycled before its
      // first send wrote none, so it must come back as a fresh id, not `--resume` a file that
      // does not exist.
      if let url = self.lastKnownWorktree {
        self.isDetached = ClaudeSessionStore.isResumable(id: self.id, worktree: url)
      }
      self.onStateChange?()
      self.onNeedsStart?()
      return
    }
    // A signed-out session exits right after the init error; keep that state and its note
    // rather than overwriting them with a generic "claude exited", which explains nothing.
    if self.state == .signedOut {
      // (b): it never came up. Kept for the dot past a relaunch, which forgets the state — unless
      // a stop was asked of it meanwhile, which already said why.
      if !asked { self.downReason = .launchFailed }
      self.onStateChange?()
      return
    }
    self.state = .idle
    // The process is gone, so the next send must `--resume` this conversation rather than
    // open a fresh `--session-id` on top of an id that already has a transcript — but only if
    // there is one. An engine that died before writing anything (it could not be launched, it
    // exited on its own first flag) wrote no file, and `--resume` against a file that is not
    // there fails with a different error than the one that actually happened, so the session
    // would go on failing after its cause was fixed. Same question `pendingRestart` asks
    // above, for the same reason. (The signed-out branch already returned — it never
    // initialized, so there is nothing to resume either.)
    if let url = self.lastKnownWorktree {
      self.isDetached = ClaudeSessionStore.isResumable(id: self.id, worktree: url)
    } else {
      self.isDetached = true
    }
    // A non-zero status is worth surfacing only when the engine died on its own — a stop we
    // asked for exits with SIGTERM/SIGKILL (143/137), which is not a crash to report. What it
    // wrote to stderr on the way out is the only place the reason ever appears, so it rides
    // along; without it a status number is the whole of what a failure says.
    // (b): an exit nobody asked for is the engine's own. An asked one records nothing here —
    // the person's stop said so when it was asked, and hukan's own teardowns say nothing.
    if !asked { self.downReason = .exited }
    if status != 0 && !asked {
      var message = "claude exited (status \(status))"
      if let reason = stderr, !reason.isEmpty { message += "\n\(reason)" }
      self.append(Transcript.error(message))
      self.onEngineFailed?(message)
    }
    self.onStateChange?()
  }

  /// Take the engine down. `reason` is (b) for the rail's dot, recorded now, when the stop is asked
  /// for, so a quit before the exit lands still saves it: the person's stop unless the caller
  /// says otherwise, and nil for a teardown hukan makes only to start the engine again
  /// (`swapEngine`). The next-step box is not touched — it is (d), and stays the person's.
  func stop(as reason: DownReason? = .stopped) {
    // A stop is the last word on a cycle asked for a moment earlier: without this the engine
    // being stopped comes straight back through `onExit`, which on a session being deleted is
    // the deleted conversation starting itself up again.
    pendingRestart = false
    // So does a respawn for a launch-only setting: its `onExit` would return before the stop is
    // recorded, and leave the stop's flag on for whatever engine came next.
    pendingEffortRestart = false
    if let reason, downReason != reason {
      downReason = reason
      onStateChange?()
    }
    guard let runner else { return }
    deliberateStop = true
    runner.terminate()
  }

  /// Take the engine down to start another in its place — the reconnect after `/login`. Records
  /// nothing on the dot: the session is not down for any reason worth showing, only between two
  /// engines.
  func swapEngine() { stop(as: nil) }

  /// Stop, and act only once the engine's process is actually gone.
  ///
  /// `terminate()` returns as soon as stdin is closed — the exit itself is up to three seconds
  /// of EOF, SIGTERM and SIGKILL away — and the engine's clean exit is exactly where it writes
  /// its transcript tail back to disk, reopening the file to do it. So anything that touches
  /// that file has to wait for the exit rather than for the ask: unlinking at the ask left the
  /// quitting engine to recreate the `.jsonl` a moment later, and the deleted session came back
  /// on the next launch under its own name, the two records written on the way out
  /// (`last-prompt`, `ai-title`) being all that was left of the conversation.
  ///
  /// With no live engine there is nothing to wait for, so the work runs now.
  func stop(then finish: @escaping () -> Void) {
    guard runner != nil else {
      finish()
      return
    }
    pendingStop = finish
    stop()
  }

  /// Run the deferred work now, whether or not `onExit` has arrived. The app-quit teardown drives
  /// its deadline synchronously on the main thread, so no `onExit` can land inside it — a delete
  /// left waiting on one would go with the process, and the session would be back next launch.
  func completePendingStop() {
    guard let finish = pendingStop else { return }
    pendingStop = nil
    finish()
  }

  /// Cycle the engine: stop it and bring it straight back, resuming the conversation. The "turn it
  /// off and on again" for a wedged session — unlike `stop()`, no send is needed to get it back.
  /// The respawn is deferred to `onExit` (via `pendingRestart`) so it lands only once the old
  /// process is truly gone, never two engines on one transcript. A session with no live engine has
  /// nothing to cycle, so this just brings it up.
  func restart() {
    guard runner != nil else {
      onNeedsStart?()
      return
    }
    pendingRestart = true
    runner?.terminate()
  }

  /// Record that another live process owns this session id, and watch that process so the hold
  /// lifts by itself the moment it exits. Idempotent for the same pid — a re-scan that finds the
  /// same holder does not re-arm the watch or re-notify.
  func markHeldElsewhere(by pid: pid_t) {
    guard heldByPID != pid else { return }
    holderExitSource?.cancel()
    heldByPID = pid
    let source = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: .main)
    source.setEventHandler { [weak self] in self?.clearHeldElsewhere() }
    holderExitSource = source
    source.resume()
    onHeldChange?()
  }

  /// Drop the hold — the holder is gone (its `.exit` fired) or we are about to start it ourselves.
  func clearHeldElsewhere() {
    holderExitSource?.cancel()
    holderExitSource = nil
    guard heldByPID != nil else { return }
    heldByPID = nil
    onHeldChange?()
  }

  /// The app-quit teardown drives the close-wait-SIGTERM-SIGKILL sequence itself, across every
  /// session on one shared deadline — the background waiters `stop()` spawns would die with
  /// the process before ever escalating. These expose the three ends of that sequence; the
  /// final SIGKILL is what keeps a mid-turn engine from being orphaned to launchd on our exit.
  func beginStop() { runner?.closeInput() }
  func forceStop() { runner?.forceTerminate() }
  func killStop() { runner?.forceKill() }

  /// Where an `EnterWorktree` put the session. The result's structured half says it as a field
  /// (`worktreePath`, `tool_use_result` on the stream), and that is read first: the sentence is
  /// the engine's phrasing and it moves — 2.1.309 started quoting every path in it, which read
  /// as no path at all, so for as long as nobody noticed no session followed its agent anywhere.
  /// The sentence is what is left for a result that arrives without the field.
  static func enteredWorktree(result: Any?, text: String?) -> URL? {
    if let path = (result as? [String: Any])?["worktreePath"] as? String, path.hasPrefix("/") {
      return URL(fileURLWithPath: path)
    }
    return text.flatMap(worktreePath(fromToolResult:))
  }

  /// Where an `ExitWorktree` left the session: `restoredCwd`, which is the directory it actually
  /// ended up in, fallback included. An engine too old to send that sends `originalCwd`, which is
  /// the same place unless the original directory was gone — and then only the sentence says
  /// where it went instead.
  static func exitedCwd(result: Any?, text: String?) -> URL? {
    if let result = result as? [String: Any] {
      if let path = result["restoredCwd"] as? String, path.hasPrefix("/") {
        return URL(fileURLWithPath: path)
      }
      if result["originalCwdMissing"] as? Bool != true,
        let path = result["originalCwd"] as? String, path.hasPrefix("/")
      {
        return URL(fileURLWithPath: path)
      }
    }
    return text.flatMap(exitedCwd(fromToolResult:))
  }

  /// Pull the path out of "Created worktree at <path> on branch <branch>. …". Every way in says
  /// `worktree at <path>` — created, entered by `path`, switched from another — so the verb is
  /// not read; only the phrase and what follows it. Give up if it does not match.
  static func worktreePath(fromToolResult text: String) -> URL? {
    guard let start = text.range(of: "worktree at ") else { return nil }
    let rest = text[start.upperBound...]
    if rest.hasPrefix("\u{201C}") { return quotedPath(in: rest) }
    let path =
      rest.range(of: " on branch ")
      .map { String(rest[..<$0.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines) }
      ?? pathClosingSentence(in: rest)
    guard path.hasPrefix("/") else { return nil }
    return URL(fileURLWithPath: path)
  }

  /// A path the engine quoted, as it has since 2.1.309: `“/path”`, which is the path exactly —
  /// unless it is followed by `(not its exact spelling)`, the engine's word for a path it had to
  /// clean up to print, which names no directory on disk and is refused rather than guessed at.
  private static func quotedPath(in text: Substring) -> URL? {
    let inner = text.dropFirst()
    guard let close = inner.firstIndex(of: "\u{201D}") else { return nil }
    let path = String(inner[..<close])
    guard path.hasPrefix("/"),
      !inner[inner.index(after: close)...].hasPrefix(" (not its exact spelling)")
    else { return nil }
    return URL(fileURLWithPath: path)
  }

  /// A path that runs to the end of the sentence it was named in. The sentence ends at `". "` and
  /// never at a bare full stop, because a directory name may hold one — this repository's own
  /// path runs through `github.com`, so cutting at the first full stop handed back
  /// `/Users/…/Developer/github`, which matches no worktree — and the last sentence in a result
  /// has no space after its stop, so a trailing one is dropped rather than looked for.
  private static func pathClosingSentence(in text: Substring) -> String {
    var path = String(text.range(of: ". ").map { text[..<$0.lowerBound] } ?? text)
      .trimmingCharacters(in: .whitespacesAndNewlines)
    if path.hasSuffix(".") { path.removeLast() }
    return path
  }

  /// Pull the directory the session went back to out of an `ExitWorktree` result. Every variant
  /// ends by saying where the session now is — "Session is now back in <path>." after a keep or a
  /// remove, or "…so the session is now in <path>." when the original directory was gone and the
  /// engine fell back — and that closing clause is the one thing read. Not `worktreePath`: a
  /// remove's result also says "removed worktree at <path>", and reading that would move the
  /// session *into* the worktree it just left.
  static func exitedCwd(fromToolResult text: String) -> URL? {
    let anchors = ["Session is now back in ", "so the session is now in "]
    guard let start = anchors.lazy.compactMap({ text.range(of: $0) }).first else { return nil }
    let rest = text[start.upperBound...]
    if rest.hasPrefix("\u{201C}") { return quotedPath(in: rest) }
    let path = pathClosingSentence(in: rest)
    guard path.hasPrefix("/") else { return nil }
    return URL(fileURLWithPath: path)
  }

  /// Recency moved. Distinct from onStateChange (a full window reload): activity happens per
  /// fragment while a turn runs, and the only thing that depends on it is the rail's order, so
  /// the subscriber can throttle and reload just that.
  var onRecencyChange: (() -> Void)?

  /// You instructed this session. `onRecencyChange` is the agent speaking and fires per fragment;
  /// this is your send — or a message replayed from Remote Control or another session — and it
  /// fires once per message, which is what makes it the seam the archive flag hangs off (see
  /// `Workspace.noteInstruction`).
  var onInstructed: (() -> Void)?

  /// Bump the rail's sort key: this session just did something. The one way `updatedAt` moves.
  private func touch() {
    updatedAt = Date()
    onRecencyChange?()
  }

  private func append(_ fragment: NSAttributedString) {
    // Whatever this is, it goes after the streamed text, so the pooled deltas land first. A
    // no-op inside a flush's own `markTime`, whose separator belongs *before* the run.
    flushStreamRender()
    // Fresh content is the session speaking, so it counts as activity for the rail's order.
    // History replayed from disk uses `insert`, not this, so loading the past never reorders.
    touch()
    transcript.append(fragment)
    onAppend?(fragment)
  }

  /// Put the lines a call changed on its line, which was drawn when the call went out — the result
  /// that says what it did arrives after. An edit inside the transcript rather than an append, so
  /// it goes the way a fold does.
  private func addChanges(_ changes: LineChanges, toToolUse id: String) {
    guard let (at, run) = Transcript.addingChanges(changes, toToolUse: id, in: transcript)
    else { return }
    editTranscript(in: NSRange(location: at, length: 0), with: run)
  }

  /// Put what a call returned on its line, drawing it again if the call is open right now.
  private func setResult(_ returned: ToolResult, toToolUse id: String) {
    guard let (range, run) = Transcript.settingResult(returned, toToolUse: id, in: transcript)
    else { return }
    editTranscript(in: range, with: run)
  }

  /// An in-place edit that did not come from the engine: a tool call folding open or closed.
  /// The transcript here and the view's storage mirror each other by offset — every streaming
  /// replace assumes it — so the edit must land in both (via `onEdit`), and `streamStart`,
  /// itself an offset into this transcript, shifts with any edit made before it.
  /// (`TranscriptStorageMirror`: this is what the Kit's click delegate routes fold edits through.)
  func editTranscript(in range: NSRange, with replacement: NSAttributedString) {
    // The pooled deltas' replace and this edit shift each other's offsets — one document first.
    flushStreamRender()
    guard NSMaxRange(range) <= transcript.length else { return }
    if let start = streamStart, NSMaxRange(range) <= start {
      streamStart = start + replacement.length - range.length
    }
    transcript.replaceCharacters(in: range, with: replacement)
    onEdit?(range, replacement)
  }

  /// Render an event into the transcript.
  ///
  /// Text comes from `content_block_delta` so it streams token by token; the buffered
  /// `assistant` text repeats it and only reformats what streamed, to avoid printing twice —
  /// unless nothing streamed at all, when it is appended as the sole copy. Tool calls go the
  /// other way: `content_block_start` has empty arguments, so the buffered `assistant`
  /// block — which has them filled in — is the one used.
  func apply(_ event: ClaudeEvent) {
    // Anything but another delta may read the transcript or land beside the streamed span, and
    // the pooled deltas' replace is computed against it — put them in first.
    if event.type != "stream_event" { flushStreamRender() }
    // The new conversation names itself on the first event after a reset that carries a session
    // id — the `system/init` of the turn the reset ends, as measured — and from then on that is
    // this session's id.
    if pendingReset != nil, event.type != "conversation_reset",
      let raw = event.payload["session_id"] as? String, let next = UUID(uuidString: raw),
      next != id
    {
      let replaced = id
      pendingReset = nil
      changeConversation(to: next)
      carryChosenName(from: replaced)
    }
    switch event.type {
    case "conversation_reset":
      guard let reset = ConversationReset(event) else { break }
      pendingReset = reset
      // What is on screen is the conversation that is gone: the pane starts over, empty but for
      // the note saying why, and what arrives next is the new conversation's.
      startOver()
      // Nothing to read: the new conversation's file holds only the command that cleared it, and
      // what follows arrives on the stream. A read of the old one still on its way is dropped.
      hasLoadedHistory = true
      markTime(reset.timestamp ?? Date())
      append(Transcript.note(Transcript.conversationResetNote(trigger: reset.trigger?.rawValue)))
      onStateChange?()

    case "stream_event":
      guard let inner = event.payload["event"] as? [String: Any] else { return }
      if inner["type"] as? String == "content_block_delta",
        let delta = inner["delta"] as? [String: Any],
        delta["type"] as? String == "text_delta",
        let text = delta["text"] as? String
      {
        // Pooled, not rendered here: one render per SSE chunk cost the whole accumulated
        // run each time (see `flushStreamRender`, which is where the look of the streaming
        // render is decided).
        pendingStreamText += text
        scheduleStreamFlush()
      }

    case "assistant":
      // Every `assistant` event carries the uuid of the record the engine just wrote, and it is
      // the same uuid the transcript on disk gets — so the last one seen is where a fork started
      // from the *next* message typed here would truncate. Only `assistant` is trusted for this:
      // `system` events (init, for one) carry uuids that never reach the jsonl, and a branch
      // anchored on one of those would find no such message.
      if let uuid = event.payload["uuid"] as? String { lastRecordUUID = uuid }
      guard let message = event.payload["message"] as? [String: Any],
        let blocks = message["content"] as? [[String: Any]]
      else { return }

      // The buffered message is the first point the whole text exists, so it is where
      // the plain streamed span gets replaced by its formatted self.
      let text =
        blocks
        .filter { $0["type"] as? String == "text" }
        .compactMap { $0["text"] as? String }
        .joined()
      // Flagged rather than worded, so the flag is what is read: matching the sentence would be
      // matching the engine's own phrasing, which moves on an upgrade.
      let apiError = event.payload["is_api_error_message"] as? Bool == true
      if !Self.isSubagentMessage(event.payload) {
        turnClosedByAgent = Self.closesTurn(message, apiError: apiError)
      }

      // A failed request is the exception: the engine reports it as a message of its own
      // (`is_api_error_message`, `model: "<synthetic>"`), which is the agent's turn ending
      // badly rather than the agent speaking, so it is drawn as an error — and appended, never
      // replacing the run above it. That run is the partial answer the error is *about* ("the
      // response above may be incomplete"), so replacing it would delete the very thing being
      // reported.
      if apiError, !text.isEmpty {
        markTime()
        append(Transcript.error(text))
        turnReportedFailure = true
      } else if let start = streamStart, transcript.length > start, !text.isEmpty {
        let range = NSRange(location: start, length: transcript.length - start)
        let formatted = Transcript.markdown(text)
        transcript.replaceCharacters(in: range, with: formatted)
        onReplace?(range, formatted)
      } else if !text.isEmpty {
        // Nothing streamed, so there is no span to replace and this event is the only place the
        // text exists: append it. That is how the engine delivers a message it synthesized itself
        // rather than received (`model: "<synthetic>"`) — a usage-limit notice — which has no
        // `content_block_delta` to have opened a run. Dropping it is why such a line used to
        // appear only after a restart re-read the jsonl, where the parse appends every assistant
        // text block unconditionally (`ClaudeSessionStore.history`).
        markTime()
        append(Transcript.markdown(text))
      }
      streamStart = nil
      releaseHeldUserMessages()

      for block in blocks where block["type"] as? String == "tool_use" {
        let name = block["name"] as? String ?? "tool"
        let input = block["input"] as? [String: Any] ?? [:]
        if let id = block["id"] as? String { pendingTools[id] = name }
        // The main conversation's own plan only: a subagent's message carries the call that
        // launched it.
        if name == TurnPlanMCP.qualifiedName || name == TurnPlanMCP.wrapUpQualifiedName {
          let id = block["id"] as? String
          if Self.isSubagentMessage(event.payload) {
            if let id { notePlanCallOfSubagent(id: id) }
          } else if name == TurnPlanMCP.qualifiedName {
            applyPlanCall(id: id, input: input)
          } else {
            applyWrapUpCall(id: id, input: input)
          }
        }
        // A tool hukan answers with a card of its own — the question, the task list — would only
        // be duplicated by a transcript line. See `Transcript.hasOwnCard`, which is what keeps a
        // replayed conversation reading the same way as a live one.
        guard !Transcript.hasOwnCard(tool: name) else { continue }
        markTime()
        let renderer = subagentRenderer
        let subagent = (block["id"] as? String).map { id in { renderer(id) } }
        append(
          Transcript.toolUse(
            name: name, input: input, subagent: subagent, id: block["id"] as? String))
      }

    case "user":
      // `--replay-user-messages` sends every message hukan wrote back with the uuid the engine
      // filed it under, which is the only place that uuid is ever said. It arrives before any
      // assistant record of this turn, so `lastRecordUUID` is still the anchor the transcript
      // block was given — which is what makes the two halves line up without either side
      // carrying the other's identifier.
      if event.payload["isReplay"] as? Bool == true,
        let uuid = event.payload["uuid"] as? String,
        Self.isUserPrompt(event.payload)
      {
        // A replay is normally an acknowledgement of a message hukan wrote and has already put on
        // screen, so only its uuid is taken. But the engine replays *every* message it accepts,
        // and once a session is bridged some of them were typed on a phone — those hukan never
        // wrote, and nothing else would ever show them: the answer would arrive under no question.
        // The engine marks where a message came from, so this is its own account and not a guess.
        // One from another Claude session is drawn as its body under the sender's name — the
        // content is the engine's wrapper, written for the model, not the words that were sent.
        // Either is an instruction this window did not send, so it is stamped here as `send`
        // stamps the composer's — otherwise a session driven from a phone or by another session
        // keeps the age of its last local send and sinks on the rail while it works.
        if let peer = ClaudeSessionStore.peerMessage(event.payload) {
          append(Transcript.note(Transcript.peerNote(peer.from)))
          appendUserMessage(Transcript.userMessage(peer.body, forkAnchor: lastRecordUUID))
          noteInstruction()
          turnInput = .peer
        } else if Self.isFromElsewhere(event.payload),
          let (text, images) = Self.prompt(event.payload)
        {
          appendUserMessage(
            Transcript.userMessage(
              text, images: images.compactMap(NSImage.init(data:)), forkAnchor: lastRecordUUID))
          if !Self.isTaskNotification(event.payload) {
            noteInstruction()
            turnInput = .person
            wakesSincePerson = 0
          }
        }
        userMessages.append((anchor: lastRecordUUID, uuid: uuid))
        // Whoever sent it, it opens a turn, as the transcript reads it.
        notePrompted()
      }

      // A tool's result is where two things become true. The store a task tool wrote is on disk
      // by now (the call going out says only that it is about to be), and a move into a worktree
      // is announced — the agent that created it is the only one who knows, so it is read out of
      // the result.
      guard let message = event.payload["message"] as? [String: Any],
        let blocks = message["content"] as? [[String: Any]]
      else { return }
      for block in blocks where block["type"] as? String == "tool_result" {
        guard let id = block["tool_use_id"] as? String,
          let name = pendingTools.removeValue(forKey: id)
        else { continue }
        // The call is not the list; the directory is, so the answer is always to go and read it.
        if Self.writesTasks(tool: name) { refreshTasks() }
        // The structured half of a result rides beside the message, so it is this call's only
        // when the message answers this call.
        let result =
          ClaudeSessionStore.answeredToolUseID(in: blocks) == id
          ? event.payload["tool_use_result"] : nil
        // What the call did to the file it wrote is said only here, after its line was drawn.
        if let changes = ClaudeSessionStore.lineChanges(inToolResult: result) {
          addChanges(changes, toToolUse: id)
        }
        // And what it returned, for when the call is opened.
        if let returned = ClaudeSessionStore.toolResult(block) {
          setResult(returned, toToolUse: id)
        }
        guard block["is_error"] as? Bool != true else { continue }
        let text = block["content"] as? String
        switch name {
        case "EnterWorktree":
          guard let path = Self.enteredWorktree(result: result, text: text) else { continue }
          lastKnownWorktree = path
          append(Transcript.note("→ worktree: \(path.path)"))
          onEnterWorktree?(path)
        case "ExitWorktree":
          guard let path = Self.exitedCwd(result: result, text: text) else { continue }
          lastKnownWorktree = path
          append(Transcript.note("→ back in: \(path.path)"))
          onExitWorktree?(path)
        default:
          continue
        }
      }

    // The engine blocks until this is answered, so every branch here must reply — either
    // now, or via the approval card the user resolves later.
    case "control_request":
      guard let requestID = event.payload["request_id"] as? String,
        let request = event.payload["request"] as? [String: Any]
      else { return }
      if request["subtype"] as? String == "mcp_message" {
        handleMCPMessage(requestID: requestID, request: request)
        return
      }
      guard request["subtype"] as? String == "can_use_tool" else {
        // `request_user_dialog` and friends have no surface here yet. Cancelling is
        // the reply that lets the agent carry on instead of hanging.
        runner?.declineControlRequest(id: requestID, cancelled: true)
        return
      }
      let toolName = request["tool_name"] as? String ?? "tool"
      let input = request["input"] as? [String: Any] ?? [:]
      // A side chat has no card to put a question on — it reads, and what it may read without
      // asking is the checkout. Anything past that is refused, and the model is told why rather
      // than left to try again.
      if isSideChat {
        runner?.respondDeny(
          requestID: requestID,
          message:
            "\(toolName) needs the user's approval, which a side chat cannot ask for. Side chats "
            + "can only read inside the session's working folder; ask in the main conversation "
            + "for anything else.")
        return
      }
      // hukan's own tools answer their own permission: the consent that matters is the tab's
      // grant, asked for by the tool itself when it runs, and a generic Allow in front of that
      // would be the same question twice — the first of them saying nothing about which tab.
      // The window-layout tools ask nothing at all: they only change what is on screen, and
      // refuse whatever the user is in the middle of. Nor do the pull-request ones: like the
      // tags, they only label the session's row — nor `update_plan` and `wrap_up`, which only
      // draw the task card and the next-step box. The session-management ones put up a card of
      // their own, naming the session and the act, when the act is the person's to agree to.
      if toolName.hasPrefix("mcp__\(HukanMCP.serverName)__")
        || toolName.hasPrefix("mcp__\(WindowMCP.serverName)__")
        || toolName.hasPrefix("mcp__\(PullRequestMCP.serverName)__")
        || toolName.hasPrefix("mcp__\(SessionManagementMCP.serverName)__")
        || toolName.hasPrefix("mcp__\(TurnPlanMCP.serverName)__")
      {
        runner?.respond(requestID: requestID, allow: true, updatedInput: input)
        return
      }
      // AskUserQuestion arrives here too (stdio has no dialog channel), but it is a set of
      // choices, not an allow/deny. Surface it as a question card; everything else is an
      // approval.
      if toolName == "AskUserQuestion" {
        let questions = Self.parseQuestions(input)
        if !questions.isEmpty {
          pendingQuestion = PendingQuestion(requestID: requestID, questions: questions)
          state = .needsAttention
          touch()  // needing you is activity; float it up so it is easy to find
          onStateChange?()
          return
        }
      }
      pendingApproval = PendingApproval(
        requestID: requestID,
        toolName: toolName,
        // ExitPlanMode isn't a tool to name on the card — it's the "ready to proceed?"
        // checkpoint. Ask the question the CLI asks; the plan itself is in the transcript.
        title: toolName == "ExitPlanMode"
          ? "Would you like to proceed?"
          : (request["display_name"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? toolName,
        detail: Transcript.summarize(tool: toolName, input: input),
        input: input)
      state = .needsAttention
      touch()  // needing you is activity; float it up so it is easy to find
      onStateChange?()

    case "result":
      pendingApproval = nil
      pendingQuestion = nil
      declinePendingGrant()
      state = .idle
      // A turn cut short can end without the `assistant` close that normally retires the run;
      // left set, the next turn's first delta would replace from the dead run's start, taking
      // the notes appended below with it.
      streamStart = nil
      releaseHeldUserMessages()
      // A subagent this turn sent to the background is still working, and the engine will open
      // a turn of its own when it reports back — so the session is not done, and the green check
      // would say it was.
      if !backgroundTasks.isEmpty { state = .running }
      // A backstop for the card: a task tool whose result never reached the loop above (a turn
      // cut short, a shape the stream did not spell the usual way) still leaves the store right,
      // and the end of the turn is when a stale card would start to mislead.
      refreshTasks()
      // Whether the turn failed is `is_error`, not the subtype: a request that never reached
      // the API ends the turn with `subtype: "success"` and `is_error: true`, so a session
      // whose engine could not resolve a hostname wore the green check of a turn that went
      // fine. The subtype stays in the test because it is the older of the two spellings and
      // `error_max_turns` is a failure the flag agrees about anyway.
      let failed = event.subtype != "success" || event.payload["is_error"] as? Bool == true
      // Why the loop stopped, which the subtype cannot say: `api_error`, `prompt_too_long`,
      // `blocking_limit` and the rest all arrive under one subtype. Absent on an engine that
      // predates the field and on a turn the loop never ran (a local slash command), so the
      // subtype is what it falls back to.
      let reason = event.payload["terminal_reason"] as? String
      // (c), its one place.
      lastTurnEnd = interruptedTurn ? .cutByYou : failed ? .failed : .done
      subagentHandoff = false
      if interruptedTurn {
        // We asked for this: the engine ends the turn it cut with an error result. That is
        // not a failure to report — a redirect's next turn (if any) follows immediately.
        interruptedTurn = false
        append(Transcript.note("Interrupted"))
      } else if failed {
        // Not a redirect we asked for: the turn genuinely failed. Mark the session so the rail
        // shows it, rather than leaving the green check `.idle` set just above. `flushQueue`
        // below reopens `.running` if type-ahead is waiting, so this stands only when the turn
        // truly stopped here.
        state = .failed
        // Said once: an API error already put the engine's own sentence in the transcript, and
        // this line is the backstop for a failure nothing narrated.
        if !turnReportedFailure {
          append(Transcript.error("Stopped (\(reason ?? event.subtype ?? "unknown"))"))
        }
      } else {
        append(Transcript.text("\n"))
        // The turn ended normally, so the step the agent left in progress is done — the rule
        // `update_plan`'s description gives it — and the turn's `wrap_up`, if it made one, is
        // its box. Only a turn the agent closed: a local slash command ends in a successful
        // `result` too, with no message of the agent's, and the transcript's replay would not
        // check it off.
        if turnClosedByAgent { endPlanTurn() }
      }
      turnClosedByAgent = false
      turnReportedFailure = false
      turnReportedRetry = false
      // Delivers the next type-ahead line, if any, which reopens `state`/`isTurnActive`.
      flushQueue()
      onStateChange?()
      refreshCostEstimate()
      // A side chat has no transcript to price, but its engine keeps the running total itself.
      if isSideChat, let total = event.payload["total_cost_usd"] as? Double { costUSD = total }
      refreshContextUsage()
      hasEndedTurn = true
      onTurnEnded?(event.payload["result"] as? String, failed)

    case "system" where event.subtype == "commands_changed":
      // The full list after a mid-session change — a mod's `$.command.register`, which runs after
      // initialize, or a skill found as the agent works in a subdirectory.
      if let raw = event.payload["commands"] as? [[String: Any]] {
        takeCommands(ClaudeCommand.list(raw))
      }

    case "system" where event.subtype == "ui_panes":
      if let roster = ModSurface.Roster(event.payload) { setModRoster(roster) }

    case "system" where event.subtype == "ui_invalidate":
      onModInvalidate?()
      refreshModBand()

    case "system" where event.subtype == "ui_scroll":
      if let move = ModSurface.ScrollMove(event.payload) { onModScroll?(move) }

    case "system" where event.subtype == "ui_focus":
      if let move = ModSurface.FocusMove(event.payload) { onModFocus?(move) }

    case "system" where event.subtype == "ui_status":
      // A mod's line under the band: one per plugin, replaced by its next, gone when empty.
      if let plugin = event.payload["plugin"] as? String {
        let text = (event.payload["text"] as? String) ?? ""
        // In the order the plugins first spoke: a line updated keeps its place.
        if text.isEmpty {
          modStatuses.removeAll { $0.plugin == plugin }
        } else if let index = modStatuses.firstIndex(where: { $0.plugin == plugin }) {
          modStatuses[index].text = text
        } else {
          modStatuses.append((plugin, text))
        }
        if !showsModMemory {
          modMemory.statuses = modStatuses
          modMemory.drawnAt = Date()
          onModMemoryChange?()
        }
        onModBandChange?()
      }

    case "system" where event.subtype == "ui_toast":
      // A toast is a word from a mod about something it did: said once, in the conversation it
      // happened in, under the plugin's name.
      if let text = event.payload["text"] as? String, !text.isEmpty {
        let plugin = event.payload["plugin"] as? String
        append(Transcript.note(plugin.map { "\($0): \(text)" } ?? text))
      }

    case "system" where event.subtype == "ui_log":
      // A mod's own diagnostics, for its author — the console, not the conversation.
      if let text = event.payload["text"] as? String {
        NSLog("hukan: mod \(event.payload["plugin"] as? String ?? "?"): \(text)")
      }

    case "system" where event.subtype == "init":
      // The starting point, before any worktree the agent may create. Moves are detected separately.
      state = .running
      // Usually a turn a send opened, but the engine opens one of its own when a background
      // subagent reports back — and that one is as much a turn in flight as any other.
      isTurnActive = true
      // The engine reports the model and permission mode it actually started with, so the
      // pickers reflect reality — the model it remembered across --resume, and the mode as it
      // stands (which the engine forgets on resume, so it reads back as default until we
      // re-apply). `reportedModel` is a resolved id; the picker maps it via the roster.
      if let reported = event.payload["model"] as? String {
        reportedModel = reported
        // Also fold it into `model` (mapped from the resolved id to a picker value) so the
        // value is remembered and shown instantly on the next launch — without this, the
        // picker flashes the default until this event arrives after a resume.
        if let match = availableModels.first(where: { $0.matches(reported) }) {
          model = match.value
        }
      }
      if let raw = event.payload["permissionMode"] as? String,
        let mode = PermissionMode(rawValue: raw)
      {
        permissionMode = mode
      }
      onStateChange?()

    case "system" where event.subtype == "api_retry":
      // The engine retries a failed request up to ten times with a delay that grows to half a
      // minute — three minutes in which a window that says nothing reads as one that has hung.
      // One note per turn is what that gap needs: the nine retries after the first would only
      // say the same thing again, and if the retry succeeds the note stands as the record of
      // why the answer was late.
      //
      // Only while nothing is arriving. A request dropped mid-response is retried under an open
      // run, and there the transcript is not silent — a note there would also sit inside the
      // span the buffered message replaces, so it would be taken back out again.
      guard !turnReportedRetry, streamStart == nil else { break }
      turnReportedRetry = true
      markTime()
      // `error_status` is null for a connection error that never got an HTTP response, which is
      // exactly the case this note exists for, so the number is added only when there is one.
      let status = (event.payload["error_status"] as? NSNumber)?.intValue
      append(
        Transcript.note(
          status.map { "The request failed (HTTP \($0)) — retrying…" }
            ?? "The request failed to reach the API — retrying…"))

    case "system" where event.subtype == "task_started":
      guard let id = event.payload["task_id"] as? String,
        let type = event.payload["task_type"] as? String,
        Self.agentTaskTypes.contains(type), !backgroundTasks.contains(where: { $0.id == id })
      else { break }
      backgroundTasks.append(
        RunningSubagent(id: id, description: event.payload["description"] as? String ?? ""))
      // A subagent sent off into a worktree has made it by now, and its record says which.
      refreshSubagents()
      onStateChange?()

    case "system" where event.subtype == "task_progress":
      guard let id = event.payload["task_id"] as? String,
        let index = backgroundTasks.firstIndex(where: { $0.id == id })
      else { break }
      let tool = event.payload["last_tool_name"] as? String
      guard tool != backgroundTasks[index].lastTool else { break }
      backgroundTasks[index].lastTool = tool
      onStateChange?()

    case "system" where event.subtype == "task_notification":
      // Emitted once per task, whatever it ended as (completed, failed, killed).
      guard let id = event.payload["task_id"] as? String,
        let index = backgroundTasks.firstIndex(where: { $0.id == id })
      else { break }
      backgroundTasks.remove(at: index)
      refreshSubagents()
      onStateChange?()
      guard backgroundTasks.isEmpty, !isTurnActive, state == .running else { break }
      // The last one has reported with no turn in flight. The engine is about to open a turn to
      // hand the model its result, and that turn's `result` is what ends this; going idle here
      // would flash the check in between. Only if no turn follows is the session done now.
      subagentHandoff = true
      DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
        guard let self, self.subagentHandoff else { return }
        self.subagentHandoff = false
        guard !self.isWorking, self.state == .running, self.runner != nil else {
          self.onStateChange?()
          return
        }
        self.state = .idle
        self.onStateChange?()
      }

    case "system" where event.subtype == "bridge_state":
      // Where Remote Control stands, pushed by the engine rather than polled — the same stance
      // as the rest of this protocol. It arrives for every transition, including ones hukan did
      // not ask for: the bridge dropping on its own, and the engine's own reconnect.
      guard let raw = event.payload["state"] as? String else { break }
      isSettingRemoteControl = false
      applyBridge(ClaudeBridgeState(state: raw, detail: event.payload["detail"] as? String))
      onStateChange?()

    case "system" where event.subtype == "session_title_changed":
      adoptEngineTitle(event.payload["title"] as? String)

    default:
      break
    }
  }
}

/// The Kit's click delegate routes fold edits through this, keeping the session's transcript
/// and the view's storage in step (see `editTranscript`).
extension AgentSession: TranscriptStorageMirror {}

extension Sequence where Element == AgentSession {
  /// The session `id` names: the one holding that conversation, and only failing that one a reset
  /// took it from (`AgentSession.answers(to:)`). Exact first, because a cleared conversation can be
  /// a row of its own as well — resumed in a terminal and adopted — and the id a listing gave for
  /// that row must reach it, not the row it was cleared from.
  func first(answering id: UUID) -> AgentSession? {
    first { $0.id == id } ?? first { $0.answers(to: id) }
  }
}
