# The model

Settled decisions, moved out of CLAUDE.md so it stays loadable. Each bullet is a decision
and the reasoning behind it; read the file before changing the area it covers.

For Codex sessions, [engine choice and native thread identity](codex.md) explains which
parts of the model are shared and how the CLI's history is addressed. The Claude Code
protocol details below apply to Claude sessions.

- **Buffer identity is `(Worktree, relative path)` — never the absolute path.** Keying on the
  path splits the same file in two worktrees into two unrelated buffers, and "put main and
  feature side by side" stops working. Practically impossible to retrofit.
- **It is a Worktree, not a Root, and a Repository, not a Project** — git's vocabulary, because
  hukan is git-only and "the folder you opened" is the notion this design argues against. A
  non-git directory still opens as its own repository, but it is the degenerate case, not the
  model.
- **Repository identity is `git rev-parse --git-common-dir`'s parent** — something git
  computes, not a folder someone nominated. Worktrees are enumerated from git, never opened or
  closed individually; they arrive with the repository and leave when git stops listing one —
  the `git worktree remove` a session runs once its task has landed, noticed as it is run. **A
  worktree leaving does not take its sessions with it**: the checkout is over, not the
  conversation, so each session that stood there is put on the main checkout — where a resumed
  engine carries on, having said the worktree is gone and cleared its binding (measured) — and
  its row keeps the branch, struck through. Its transcript stays where `EnterWorktree` filed it,
  under the gone checkout, so that is where every read of it looks, and the mark rides the
  window's restorable state, since no listing of the worktrees there are will reach it again.
  Closing the repository takes the rest, the main checkout included: git will not remove that
  one, so nothing but a decision can.
- **A repository is open in one window at most.** Opening it anywhere else — the open panel, Open
  Recent, a Finder drop, the command line, the `edit` verb — brings forward the window that holds
  it, with the path shown there, the way a document already open is brought forward rather than
  opened twice. Two windows on one repository held two unrelated buffers of one file, so a save in
  one met the other's unsaved edit; two objects for each session, of which only one could run;
  and two writers of its session notes, each with its own copy of every tag. A second window on
  the same work is what moving the repository is for. A state saved before this, holding a
  repository in two windows, keeps it in the window restored first.
- **A session with no folder works in a scratch directory hukan makes for it** — one per session,
  `scratch-<date>-<6 hex>` under hukan's Application Support. The engine has to be given a
  directory: a Claude Code session is filed under its cwd, so a session with none cannot exist.
  The Claude desktop app answers the same way (measured in 18.19841.1: a fresh empty folder per
  session under its `scratch-workspaces`, deleted with the session, kept by archiving). `/tmp`
  was the other candidate and was refused: one shared directory files every unrelated session
  under one repository and lists all of `/tmp` in the files panel, and macOS clears it, after
  which `--resume` has no directory to start in.
  Each directory opens as a repository of its own — the non-git degenerate case — so a scratch
  session is an ordinary session: its transcript is found by the same listing, its notes go to the
  same per-repository file, and it changes windows by the same transfer a dragged repository
  takes. What is its own is where it is listed and who removes it. **Scratch is the same in every
  window**: one heading at the head of each rail lists every window's scratch sessions, less the
  one each other window is showing and what would go with it — the side sessions under it, and
  every session in its directory (a fork stands in its source's), since a directory changes
  windows whole. A session is on screen in one window at most — a web tab, a machine and a
  terminal's size can each be drawn in only one — so the row of a session another window shows is
  hidden rather than shared, and selecting a row held by another window takes the session over,
  engine and tabs running. Per-window Scratch was
  weighed first and refused: it needed the window to remember its directories, which is window
  state a failed restoration loses, and Open Recent to get them back, where a directory nobody
  opened by hand does not belong. So nothing new is remembered: a window holds its scratch
  directories as it holds any repository, a closing window hands them to another still open, and
  at launch — and when a window opens later — a directory no window holds is picked up if a
  conversation is filed under it, removed if it is empty, and left alone if it holds files but no
  conversation, since hukan only deletes what nothing is left to come back to; one a window holds
  with no conversation in it (a session restored that was never sent) leaves the window by the
  same rule. **Archiving keeps the directory; deleting the last conversation in it deletes it,
  files and all**, and the delete's confirmation says so. It leaves the window with the row and
  the disk once the engine has exited, so a window closed in between has nothing to hand on. A scratch directory is never closed (closing would take it off
  every rail and leave it on disk), never grouped, and never noted in Open Recent.
- **What was open and is not is a list, not a row.** Open Recent — in the File menu, on the rail's
  right-click and beside the empty window's button, the three places Open Repository… is already
  reached from — offers the repositories this app has had open that the window it would add to has
  not. The alternative was leaving a closed repository on the rail as a dimmed row, which is where
  you closed it and so where you would look; refused because such a row has nothing to say and
  never will. A closed repository has no worktrees, no sessions and nothing measured — git is not
  being enumerated for it — so it would sit permanently mute on the one column whose job is to show
  what is waiting on you. The archived session it would be modelled on is not the same case: an
  archived session still has a transcript, a history and a resume, and it comes back out of the
  fold the moment it is working. A closed repository can never come back out, because closing it
  stopped everything in it. The rail is also per-window, and the window that held a repository is
  exactly what is gone by the time you want it back.
  **So it is an app-global store**, a list of paths in the defaults — not a preference
  (there is no settings window, and nothing in it is a choice) and not master data (every entry is
  a path git answers for, and losing the list costs one trip through the open panel). An entry is a
  *repository* id, the path git's common dir sits under, so opening a linked worktree records the
  repository and reopening lands on the open/close unit. It is noted when a repository is opened
  *and* when it is closed — closing is what usually fills the menu, but a repository carried across
  restarts until a quit would otherwise never be noted at all — and noted in the model rather than
  at the menu items, so every route in lands in it. Restoration is pointedly not one of those
  routes: a repository coming back is the same one carrying on. Ten places, the length every Open
  Recent on this machine is; an entry that is no longer a directory is dropped from the store on
  the next read, since a repository that has been deleted or moved is gone rather than recent and
  must not hold a place for good; and a name that repeats in the offered list carries the directory
  it sits in, since two rows both reading `hukan` name nothing. **The open panel takes several at
  once** for the same reason the menu exists: it is one trip, and a morning that starts with three
  repositories open was three trips through it.
- **Where a session is, is read off `EnterWorktree` and `ExitWorktree` — and the engine is asked
  to use them.** The engine's process is what moves: `EnterWorktree` switches its working
  directory and relocates its transcript, `ExitWorktree` puts both back. Their results are the one
  record of that, and hukan reads both — in, to a worktree it registers on arrival; out, only onto
  a worktree already open. The original directory is where the session was started, a worktree
  root the window holds, so nothing else is ever registered: a Worktree git does not list is what
  the next reconcile drops, and a session still standing in it is stranded onto main with its
  engine stopped (see the repository bullet). That is why the exit had to be followed at all — an
  `ExitWorktree` with `remove` is git ceasing to list a worktree while the session in it lives on,
  and until the session had gone home first, the reconcile stopped the one process that had just
  finished its task. **The person moves a session through the engine.** *Move To* asks
  Claude Code to `set_cwd`, the headless twin of `/cd`. It carries the transcript into the new
  folder's project slot, re-homes plugins and MCP servers, and after a turn tells the model it
  moved. [Codex](codex.md#moving-a-thread) changes the working directory of its existing thread
  through `thread/settings/update`. Once the engine confirms the change, hukan follows the
  answer as it follows `EnterWorktree`. The row and its desk's file tabs go to the checkout,
  and the note goes to the new repository's file. **Only into a checkout already open**, in any
  window: opening a repository is Open's act, and a move that also opened one would be two acts
  in one; work begun in scratch goes into a project by opening the project and then moving the
  session. *Move to Scratch* is the way back out, into a new scratch directory made for the move
  (`docs/rail.md`), and is not two acts: making the directory is what New Scratch Session does
  behind its one act too, and the window holds a scratch directory without anyone opening it. A
  scratch directory made for a move that does not happen — refused, untrusted, failed — goes
  again. A repository another window holds takes the session over, one window per repository,
  and a desk with an unsaved edit does not go, since the buffer is this window's; nor does a
  session nested under another or with sessions under it, since a family reports and wakes within
  the window it is in — detached, it goes. **The receiving window is told before the engine is
  asked**: Claude Code rewrites its registry record with the new directory about 10 ms before it
  answers (measured on 2.1.354; the watcher beat the answer in 10 moves of 20), and a window that
  read it first put up a second, held row for the session about to arrive. The heading and group
  the session lands under are unfolded, and a tab on a file outside every checkout goes along as
  it is. Whatever was checked when the move was chosen is
  checked again when it is sent, since a trust card may have stood in between. **It needs the
  engine up and does not bring it up**: nothing but a send and Start starts an engine — Rename is
  greyed the same way — so a stopped session is started first, by the person. A folder Claude Code
  has not been told to trust is answered `needs_trust` with nothing changed, and the question goes
  on a card above the composer — a decision put to the person, never modal — before the move is
  asked again with the answer. Refused where the app refuses: under a turn or a decision,
  archived, or held by another process. Nothing steers the model toward those tools by
  itself: a `git worktree add` in Bash reaches the rail, since git lists it, but the engine's
  directory never moves and the desk goes on measuring the checkout the session left. So hukan
  appends one line to the system prompt saying to use them. One line, a fact about the tools and
  not a way of working, and **nothing about what hukan is**: identity is not an instruction, and the
  only behaviour it could add is the agent driving the app — what the guarded scripting verbs exist
  to stop. If hukan is ever explained to an agent, it is in the description of a tool the agent
  calls on it, read when it is used rather than on every turn. **The rule is a line per tool the
  window depends on the agent calling**, not one line in total: the session's tags (`docs/rail.md`) are the
  second, for the same reason — a tool nothing mentions is a tool the model never calls unasked —
  and binding a pull request it opens (`bind_pr`, `docs/rail.md`) the third, and keeping the
  task list (`update_plan`, `docs/transcript.md`) the fourth: on Claude 5 models the engine no
  longer offers the agent task tools of its own, so the card has nothing to draw unless the agent
  keeps the list through this one. Its line says only when — a request that edits files or runs
  more than one command — and the practice (sent beside another call, advanced as steps finish)
  is the tool description's. Closing a turn with `wrap_up` is the fifth: the next-step box and
  the row's status (`docs/transcript.md`, `docs/rail.md`) are only as current as the agent's
  calls, and nothing else fills them. Its line says when — every turn that changed files, ran
  commands or kept a task list — and the one thing a field cannot carry, that the answer to the
  person follows the call in full; the fields and their limits are the description's.
  **The one exception is a section, "Starting other sessions"**: when a piece of work is a session
  of its own rather than this one's or a subagent's. A line saying the tool exists reads as
  permission, not practice, and a session is meant to be reached for unasked — a fix spotted in
  passing, the independent steps of an accepted plan — which a tool's description cannot teach,
  since it says what a call does and never when the work in front of the model is the kind to call
  it for. The wording is the desktop app's own section (read off its bundle) less the cards and
  targets hukan lacks, so the two hosts teach one practice for one tool. It stays a practice and not
  an identity: the app is named only inside the tool's name. The tools a session reaches for on its
  own are also loaded with the conversation (`anthropic/alwaysLoad` in the listing's `_meta`, the
  desktop app's key) rather than left deferred, seen by name alone — `bind_pr` among them, which
  takes both: loaded, its description is in front of the model, but a description says what a call
  does and not that opening a pull request is the moment for it, which is what its line says. The
  tag line no longer names pull requests.
  **A change to any of it reaches only conversations begun after it**: the engine freezes the system prompt and the tools'
  definitions into the transcript at a conversation's first launch (`prompt_snapshot`) and resumes
  on that, so a session older than the change goes on reading what it was started with — measured
  when a resumed session's model took an argument added since for one the tool lacks, and a tool
  added since arrived deferred.
- **A desk is a session's, not a worktree's, and a terminal is a tab on it.** The session's
  conversation has the column beside the desk; the desk is that session's files, commits, web
  tabs and terminals. It was the worktree's, and the agent is what made that wrong: an
  `EnterWorktree` moves the session and not the selection, so a desk keyed by worktree left the
  task's tabs behind in the checkout it had left and swapped the desk out from under a row nobody
  had clicked. So **a file tab remembers its path and follows its session** into the next
  checkout, the task carrying on in another place — a file the new checkout does not have closes,
  and a tab holding an unsaved edit stays on the buffer it was typed into, since the edit is that
  worktree's, and the strip names the worktree beside it. The buffer is still
  `(Worktree, relative path)`; what moved is only who holds the tab. Two conversations in one
  checkout are two desks, and a fork is a desk of its own. **No session, no desk**: with none
  selected the desk is empty, ⌘T and ⌃⌘T are off and a pick in the files panel has nowhere to
  go, since there is nobody whose tab it would be — no repository-level desk stands in, that
  being the worktree desk again under another name. A window saved while desks were worktrees'
  hands each worktree's tabs, once, to the session instructed there last; a worktree no session
  stood in keeps only its web tabs, given to the repository's latest session, since a page is the
  one tab that costs something to find again.
- **Master data lives where it already is.** git owns worktrees, Claude Code owns sessions and
  transcripts; hukan stores open repositories, UI state, and **the session notes: what a
  session's row says that nothing else records** — its tags, when you last instructed it, the session that started it, the composer choices the engine forgets across
  `--resume`, and the conversations a reset replaced under it. The order is one of them: it is when *you* last instructed a session, which nothing
  on disk records. It was re-derived from the transcript's mtime instead, and that answers a
  different question — mtime moves for the agent's own output, and again for the `last-prompt`
  line a quitting engine appends, which re-stamps every attached session within the same second
  and so reshuffled the day's rows on every restart. Stored stamp wins; mtime is only the seed for
  a session no window has seen.
  **The notes are one file per repository, not the window's restorable state.** They rode the
  window first, as UI state, and that lost them two ways. The encoder could write only the
  sessions the window held, so a repository closed and reopened after a relaunch came back with
  no tags and the mtime's order; and anything that is not a restoration — the
  window closed, the repository opened in another window, a launch macOS chose not to restore —
  lost every one. A tag the agent wrote and an order you made are facts about the session,
  not about how a window was left. Per repository because the repository is what opens and
  closes: its file is read when it opens and written as its sessions change, and one nobody has
  open is a file nobody reads. Plain JSON rewritten whole and atomically, under the bundle's own
  Application Support directory — one writer, a few kilobytes, nothing SQLite would add — so the
  Dev app keeps its own, as it keeps its own window state. Not an extended attribute on the
  transcript, which would have made the note leave with the conversation for free: Claude Code
  compacts a transcript past 5 MB by writing a copy and renaming it over the original (as read
  in 2.1.330), and the attribute does not survive the rename — on the long sessions most worth
  tagging. A note leaves when Claude Code has removed the conversation, checked once per
  repository per run, and not merely because a discovery missed it: a checkout git briefly fails
  to list hides its sessions from one rebuild, and their tags must not go with them. What older
  window state held was imported once into an unclaimed file, since the state never said which
  repository a session is from, and each note moves to its repository's file when discovery
  finds the session.
  What stays with the window is what is about the window or only bridges a relaunch: the folds,
  the order's kind, groups, the tabs, drafts and type-ahead, and what a session's mods last drew —
  UI state of the same kind as its last-seen model roster, a picture of the engine's answer shown
  until the engine answers again and never read back as a source (`docs/mods.md`).
  Each roster is stored as a single JSON string with its session id. That keeps each
  model's label, resolved id and [reasoning levels](codex.md#running-a-thread) together.
  The window can still read the separate arrays saved by earlier versions.
- **An archive is kept where the engine keeps it.** It was in the notes while neither engine had
  a place for it. Claude Code's is `<session>/archived.json` beside the transcript, which the Agent
  SDK's `archiveSession` writes and `listSessions` reads (0.3.325); Codex's is a request
  ([Archiving](codex.md#archiving)). hukan writes Claude Code's file itself, since the SDK is
  JavaScript and a runtime for one small file is a poor trade; the transcript is still never
  written. What is documented is the SDK's functions and not the file, so its shape is the thing to
  check when a mark stops being read. **A prompt later than the mark undoes it**, by the SDK's own
  rule and bounds — the last and first 64 KiB of the transcript, what the person typed and nothing
  the engine or another session did — so the two agree on what is archived. An engine writes on its
  way out, so archiving a running session records the mark at once, for a quit in between, and
  dates it again once the engine is gone. The mark is read at each discovery rather than watched.
  The released app and the Dev app share it, where their notes are apart.
  **The note holds only a decision the engine has not taken**: Codex not running, a thread
  another process is writing, a conversation with no transcript yet. It is offered again until it
  is taken, and until then outranks what the engine lists. An archive an earlier version left in
  the notes is handed over the same way, dated the moment of the handover, since an older date
  would let a prompt sent before the archiving undo it. It is a field of its own, only read: a mark
  already there was made since and wins over it, where a write that failed must win over the stale
  mark it was meant to replace.
  **No engine version is checked, for now**: a CLI that does not know the request, or refuses it,
  leaves the decision in the note, and the row stays archived here. A minimum version would not
  catch a later one that changes the file or the answer. Checked against Agent SDK 0.3.358 and
  Codex 0.179.0.
- **A Claude Code session's id follows the engine's reset.** A [Codex reset](codex.md#clearing-and-rolling-back)
  swaps the native thread reference and keeps the row id. In Claude Code, `/clear` (and its
  `/reset` and `/new`), leaving plan mode with the clear-context option, a fresh session for an
  approved plan and onboarding re-run all replace the conversation under a running engine: it
  writes a `conversation_reset` frame, a new transcript from then on, and leaves the old one on
  disk. The row stays the same session to the person — the desktop app's reading, chosen over
  leaving the row on the old conversation (a relaunch then resumed exactly what was cleared) and
  over a second row for the new one (a `/clear` would split one piece of work in two). So the
  session takes the new conversation's id, and everything keyed by the id goes with it: the note
  as a whole record, whatever fields it holds; the desk, its terminals and the machines it made;
  the side sessions it started, which still answer to it; the archive, the family's fold, the
  selection; and the window's saved state, so the next launch resumes the new id. **The frame
  does not say the new id.** Its `new_conversation_id` is the key the desktop app mounts a fresh
  view under and names no file (measured on 2.1.330); the `system/init` after it carries the
  session id the new transcript is written under and `--resume` takes, so a reset is read in two
  steps — the frame starts the pane over, the next event carrying another `session_id` renames.
  An id change without a frame is not followed. **The old conversation is recorded, not
  dropped**: the note keeps the previous ids, newest last, which is what going back reaches
  (`docs/rail.md`) and what keeps discovery from listing an old transcript as a row of its own;
  an outside client or a script holding an old id still reaches the row — unless the old
  conversation has become a row of its own since (resumed in a terminal and adopted), which the id
  then names first. One thing keeps the id it
  had: a side-session family's, which names the notes folder its sessions were already told of.
  And the engine's own registry names the new id a moment before its stream does, so a record
  whose pid is one of this window's engines is never adopted as another process's session.
- **What the engine knows, the engine is asked — over the stream, and never by sending it a
  message.** The model roster, the slash commands, the account's plan usage and how full the
  context window is are all the engine's own facts, so none of them is a table here or a file to
  scan. Two of them ride in on its startup reply; the other two are asked for on the open stream,
  the same channel a model switch goes down. **A probe must not be a turn.** The plan usage was
  read by spawning `claude -p "/usage"` in a scratch directory, and because a slash command is a
  user message, every poll left a session transcript behind — 2400 files over six days, from a
  poll that only runs while the window is up — while the figures themselves had to be recovered
  from an English sentence the CLI happened to print. The line is exactly there: ask a question
  and nothing is written; send a message and a conversation exists.
  **What the engine spells, the engine spells** — a roster entry's label is shown exactly as it
  arrives. It was recomposed for a while, the version dug out of the resolved id and spliced onto
  a numberless name so the picker read "Opus 4.8" rather than "Opus"; that is hukan keeping a copy
  of the engine's naming rule, and the copy went wrong the moment the rule moved. Fable 5.1 shipped
  beside Fable 5, the engine started numbering the label itself to tell the two apart, and the
  picker read "Fable 5 5" — while the name it was actually being asked for, "Fable 5", was sitting
  in the reply. Which of the two Fables an account needs spelled out is the engine's to know, not
  something to be re-derived from a model id here.
- **A turn that failed is `is_error`, not the subtype — and the two disagree exactly where it
  matters.** A request that never reached the API ends the turn with `subtype: "success"` and
  `is_error: true`, so a session whose engine could not resolve a hostname wore the green check
  of a turn that went fine, and the `API Error: …` sentence the engine wrote about it was drawn
  as prose the agent had written. Both halves are read now. **What it failed of is
  `terminal_reason`**, which is the only field that tells the ways a loop can stop apart —
  `api_error`, `prompt_too_long`, `blocking_limit`, `max_turns`, `completed` — where one subtype
  covers all of them; absent on an engine that predates it and on a turn the loop never ran, so
  the subtype is what it falls back to.
  **The failure is said once.** The engine reports an API failure twice, as a message it
  synthesized (`is_api_error_message`, `model: "<synthetic>"`) and then as the result, and the
  message is the better sentence of the two, so the result only marks the session. It is a *kind*
  of transcript record rather than a colour applied on the way past, because the same line has to
  read the same way when the jsonl is re-read after a restart — where the flag is spelt
  `isApiErrorMessage` — and because a line that is on screen has to be findable, which a colour is
  not. Flagged rather than worded, so the flag is what is matched: the sentence is the engine's
  phrasing and moves on an upgrade.
  **And it is appended, never laid over the run above it.** The buffered `assistant` message
  normally replaces the streamed span with its formatted self, which is right for every message
  the agent sends and wrong for this one: a request dropped mid-response is reported by a message
  that says the response above may be incomplete, so replacing there deletes exactly the thing
  being reported.
  **The retries are the other half, and they are the part that reads as a hang.** The engine
  retries up to ten times with a delay that grows to half a minute — three minutes in which
  nothing arrives and nothing is said. One note per turn: the nine after the first would only say
  it again, and a retry that succeeds leaves the note standing as the record of why the answer was
  late. Only while nothing is arriving, though — a drop mid-response is retried under an open run,
  where the transcript is not silent and where a note would sit inside the span the buffered
  message replaces, so it would be taken straight back out.
- **A client outside hukan reaches the sessions over stdio, from the executable the bundle
  already ships.** It was built for the Claude desktop app, which is where a person keeps track of
  their work as a whole, and what this window knows — which session is working, which is waiting on
  you, what each was asked — is the part of that work it cannot see. But nothing in it knows which
  client is asking: any MCP client that starts a local server is the same case, and a script
  speaking the Apple event is too. The client starts the app's own executable as its MCP server,
  and that copy hands each call to the one running, which answers from its own model: the turns
  are read the way the transcript pane reads them, so the two cannot disagree. **No port**: a
  listener on localhost is open to every process on the machine and to any page the browser loads,
  so it would need a token kept somewhere anything could read it, and it would stand open whether
  or not anyone was asking — where the Apple event's caller is decided once, by the person, in the
  automation grant. **Registered by hand, in the client's config, not as a `.mcpb`**: the bundle is
  the Claude app's intended road, but an organization's desktop-extension allowlist refuses a
  bundle it has not listed, and the work machine this is for is likely behind one. **It speaks to
  a session, and decides nothing**: a message — to a session, or the first one of a new session —
  is what the person would otherwise have typed, and the session's own permission mode still
  stands between it and the worktree — bypass included, since directing a bypass session from
  there is a use this was wanted for. An approval or a question is a decision already put to the
  person, so it is never answered from there, and a message is refused to a session waiting on
  one, because a send cuts that turn and drops the decision — a deny by another name. A question
  a turn ended on (`wrap_up`) does not refuse one: the turn is over, a send cuts nothing,
  and the message opens the next turn and puts the box away, as the desktop app takes a send to a
  session it marks blocked from wherever it comes. **What
  arrives this way says where from**, because the client may be a chat that reads mail and
  documents carrying instructions of their own, and a message nobody typed here should not read as
  one somebody did. Where from is two answers put together: the name the client gives itself in
  the handshake says what is calling but nothing checks it, and the app the sending process runs
  under is the kernel's answer but, for a client in a terminal, only the terminal. A session started
  from there **does not take the selection**: the person may be typing into another one, and the
  composer's focus going with the new row would send what they type next somewhere they never aimed
  it. **Not offered to Claude Code, and closed to every process hukan started**:
  the automation grant is what decides who may send the Apple event, and macOS asks nothing of
  an event whose responsible process is the app it goes to — so from inside, the grant would
  stand in front of nothing. hukan refuses every such event before Cocoa scripting sees it,
  whatever the verb, which keeps the rule one line rather than a weighing of verbs. *Inside* is
  the responsible process, the one TCC asks about, not a walk up the parents: a double fork walks
  out of the tree but not out of hukan's responsibility, and a process that leaves through
  another app becomes that app's, whose grant is the person's to give. Launch Services' open and
  AppleScript's fetch of the dictionary still pass, since they show and decide nothing.
- **Inside, each road is narrowed to what it is for.** Sessions working together is a use — one
  agent handing work to another — so it has roads of its own rather than the window's.
  Claude Code already lets sessions list and message each other, and its message waits for the
  receiving turn to end rather than cutting it, so a decision on a card is not thrown away; hukan
  adds what Claude Code cannot do — **starting a session**, as a tool it hosts on the session's
  stream (`start_session`), where the caller is known without asking the kernel and the new
  session's transcript names it, and the rail's own reading and acts, through the desktop app's
  `ccd_session_mgmt` (below). What arrives from another session is drawn as the body that
  was sent, under the sender's name — the engine's wrapper is written for the model, and a
  message nobody typed here must not read as one somebody did. The terminals' editor has a socket
  of its own (`docs/desk.md`).
- **The desktop app's own in-process servers are hosted under the app's names**, `ccd_window`
  (`docs/mods.md`), `ccd_pr`, `ccd_session_mgmt` and `ccd_turn`, so a mod or an agent that learnt the app calls
  the same tools here with no branch on which host it is in. Of `ccd_pr`, only what a local record
  answers is taken: `bind_pr`, `unbind_pr` and `get_status` (`docs/rail.md`). The app's
  `get_status` reports the pull request's state, checks and reviews, and `set_monitor` and
  `set_auto_merge` act on them; all of it is the GitHub API, which is not among hukan's outbound
  requests (`docs/updates.md`), so `get_status` answers with the bindings alone and says hukan does
  not read the state, and the other two are not offered rather than offered and refused. Of
  `ccd_session_mgmt`, what calls an act the rail already has, and the reading beside it (the
  session-family bullet below; the acts and their cards are in `docs/rail.md`). None of its tools
  is loaded with the conversation or named in the system prompt: they are reached for when the
  person asks, which the description found on search carries. Of `ccd_turn`, both tools, loaded
  with the conversation and named by a line each: `update_plan`, the task list the card draws, and
  `wrap_up`, the recap and next step that close a turn. **Neither is stored**: the transcript
  records every call with its input, every refusal as an error result, every turn that ended
  normally (an assistant message stopped on `end_turn`) and every message that opened one, so the
  plan and the last turn's wrap-up are those replayed — live off the stream, from the file when a
  conversation is opened again — and a conversation a reset replaced, or one gone back to, has its
  own. `wrap_up` "also checks off the task list": the turn it closes, once it ends normally,
  checks off every step, the ones never started too (`docs/transcript.md`). **What the person
  reads of `wrap_up` is in their language**, the one departure from the app's wording: the app
  names none, and its "the project's own words" and English examples, read at the end of a turn
  of English tool output and before the closing message, had a Japanese conversation's box and
  buttons come out in English; the description and the `ask`, `recap` and label fields now say
  the language the user writes in. **Of
  `wrap_up`'s app actions, what hukan can honestly offer**: `commit` while the checkout has
  changes and `create_pr` while the branch has commits its upstream (or the base branch) lacks,
  both read off git at the call, and `verify` and `archive` always. A click on the first three
  sends the agent the request as the person's message — hukan commits, pushes and opens nothing
  itself, as it observes worktrees rather than acting on them — and archive is the rail's own act
  on the session's own row. Not offered, and refused with the reason when sent anyway: `merge`,
  since work reaches the base branch through a pull request and there is no local merge here;
  `fix_ci`, `address_comments` and `resolve_conflicts`, which stand on a pull request's state
  that hukan does not read (`get_status` above); and `new_session`, which the app has dropped for
  `start_session` too.
- **A session another session started is a side session, and the command is the desktop
  app's.** `start_session` takes the desktop app's name and arguments — `initiation`, `title`,
  `prompt`, `context` fresh or fork, `background`, `name`, `use_worktree`, `source_branch`,
  `branch_name`, `cwd`, `model`, `effort`, `permission_mode`, `wake_when_done` — less what reaches
  past this Mac (the cloud, SSH hosts, presets), so an agent that learnt one host reads the other;
  `hand_off_to_session` (a fork carrying the remaining plan) likewise. Not taken: the proposals
  that outlive their call (`proposal_id`, `dismiss_task`) — a proposal here is a card the call
  waits on. **The session-reading and session-managing tools are taken, from `ccd_session_mgmt`**
  — a reversal (2026-12-06) of leaving them to Claude Code's own messaging: `ListAgents` names the
  running processes and nothing else, while `list_sessions` answers what a person asking "what
  else is going on" means — state, branch, tags, bound pull requests, the repository's group,
  archived or not — for stopped sessions too. Taken now: `list_sessions`, `get_session`,
  `list_events` and `search_session_transcripts`, and the
  acts the rail or the composer already has — `archive_session`, `unarchive_session`,
  `delete_session`, `stop_session`, `set_session_title`, `set_session_model`,
  `set_session_permission_mode`, `set_session_effort`, `set_remote_control`, `get_usage` — and
  `detach_session`, which moved there from hukan's own server and stays listed in both, since a
  conversation begun before the move resumes on the tool list it was started with. **The two
  that read transcripts read what the pane shows**: a session's current conversation, its live
  branch, through the same parse — not a rolled-back branch, not a subagent's turns, and not a
  conversation a reset replaced, which the descriptions say — and the search decides a match as
  the rail's field does, every word of the query somewhere in the session's name, tags or
  transcript, so the agent and the field find the same sessions. They ask nobody: the
  desktop app asks only in managed deployments that restrict workspace folders, which hukan has
  none of. A session another process holds is read, as the rail reads it. What they return is
  another session's text, which may be shaped as instructions, so each answer opens on a note
  that it is data to weigh and never the user speaking, and `list_events` puts nothing a session
  wrote — a sender's name included — in a header, and indents every line of it, broken at every
  line separator a reader breaks at, not only LF. A page stops at about 60,000 characters whatever
  its `limit`, cutting long messages and results with a note, since it lands in the caller's
  context. Never taken: fast mode, output
  style and `clear_session`, which hukan has no control for; `send_message`, the app's own
  deprecated path, Claude Code's messaging being what sessions speak through; and
  `read_cloud_session` and `export_transcript`, the first out of hukan's reach and the second a
  file of what the transcript already is. The scope is the caller's window — the rail it would be
  read off. `wake_when_done` is accepted and changes nothing: the one case it
  adds in the desktop app, a session whose brief is never sent, does not arise when the brief goes
  with the start. **A side session gets no more than its starter**: a permission mode above the
  starter's is refused, and a model of a higher family or an effort above the starter's is ignored
  and the result says so, the desktop app's rule — a session cannot buy itself more by starting
  another. **A family has a ceiling**, eight at work at once, and a start past it is refused: the
  desktop app caps them without saying the number, and eight fits a plan's four parallel steps and
  their own pieces while stopping a runaway. **A family shares a notes folder**, under the app's
  caches and outside the repository, named in each side session's prompt for hand-over notes too
  large for a report. The result is a session like any other, and the link adds three facts, kept
  in the session's notes like the tags since the transcript records nothing of who started it. **The rail nests
  it under its starter**, as deep as the starts go (`docs/rail.md`).
  **Each turn it ends is reported to its starter** — the opening of its final message, 400
  characters, which the side session is told so it can put the outcome
  there; one whose engine dies before any turn ends is reported as never started. **The starter is
  continued once nothing under it is working, however deep, and it is idle** — a side session going
  idle while its own side session works on is not news yet; one that has stood on a card for ten
  seconds, the desktop app's wait for a card to have settled, no longer holds the others' reports
  back. **What the person already has in hand continues nobody**, read off the desktop app's own
  code (20.12914.0, 2027-01-01) after hukan had been waking starters it would not: a turn the
  person opened in the side session themselves or stopped there, a side session merely standing
  on a card, and a starter whose own last turn was stopped or failed. Those notes are kept, and
  go with the next report that does continue it or ahead of the person's next message there,
  whichever is first — filed so that they open no turn of their own (Claude Code's
  `shouldQuery: false`, Codex's `thread/inject_items`), and not ahead of a slash command, which
  the model may never read. Kept different from the desktop app: it looks only at the sessions
  directly under the starter, continues it ten times rather than five, and quotes up to 4,000
  characters of a report. One message holds every report, worded after the desktop app's `<side-sessions-event>`: a report is
  the other session's account and never an instruction, and a side session waiting on a card is
  named as the person's to answer, never the starter's — so the continuation does not reach past
  the rule that decisions stay the person's. Like a task notification it is not an instruction and
  moves nothing on the rail, and the transcript shows who reported rather than the wording. **Five
  continuations in a row without the person and the reports wait for them** in the transcript
  instead: a report that sets off work ending in another report is a loop nobody is watching.
  **The person may put any session under another** (`docs/rail.md`), and it is then a side session
  in every way one started there is: nested, reporting, archived with it, in its family — its own
  side sessions moving into that family too — and its starter's agent may act on it as on its
  own. What that session above may never have had is the brief, so the first report it gets says
  the person placed the session there — carried by the report, not sent when the row is dropped,
  since a message of its own would be a turn the person did not ask it for — and the session keeps
  that owed in its notes until a report saying it is delivered, a queued report not being saved.
  Nothing is said when it goes back under the session that started it. What the engine was told
  at launch about being a side session, and the notes folder, follow at its next start, as after
  a detach. The person's act only: no tool puts one session under another.
  **What the person did not ask for waits on them.** An "own_initiative" start is a proposal: a card
  on the starter, in every permission mode, since no mode answers whether to do what nobody asked
  for. An "offer" is the same card asking the other question — here, or a session of its own — for
  a task the person named. A "user_asked" start is refused on a turn the person did not open — another session's message,
  a side session's brief, the reports — which is what keeps one agent's words from fanning out into
  sessions nobody asked for; a proposal still goes through. **Detaching** moves it to top level: no
  longer nested, no longer reporting, no longer archived with its starter, which archives the side
  sessions with nothing left to do and no other process holding them.
- **Scope decides where a reading goes.** The toolbar's trailing edge carries the app's
  footprint and both agents' account usage. Each reading keeps its place as you switch
  sessions. The two CLIs answer independently (see [Plan usage](codex.md#plan-usage)).
  **Each session's header shows its context gauge and [cost](codex.md#session-cost)**.
  Both follow the selected conversation. The figure's tooltip explains where it came
  from and breaks down the token counts by model. The gauge sits next to the model
  picker so you can change models as the window fills. A dial and a percentage,
  no words — the same icon-and-digits idiom the
  toolbar uses for the other budget being spent, with the breakdown in the tooltip. **Amber past
  three quarters, red past nine tenths**, because this is not a limit you are warned about and
  then stopped at: the window compacts, and a compaction is the agent forgetting the middle of
  the conversation, so the colour's job is to be noticed while compacting on your own terms, a
  fork, or a fresh session are still choices. It is re-read when a turn ends, when the engine
  starts and when a rollback shortens the conversation — the three things that move it — rather
  than on a timer.
- **hukan observes worktrees, it does not act on them — save one.** A side session asked to have a
  worktree of its own gets one made by hukan (libgit2, a new branch cut from the starter's HEAD or a
  named local branch, where `EnterWorktree` puts its own: `.claude/worktrees/<name>`), as the desktop
  app makes it: telling the side session to `EnterWorktree` first would start its work in the
  checkout it was asked to leave alone, for as long as the model took to comply. A fork from a
  worktree gets one too, cut from the starter's branch tip, so the two do not write one checkout.
  The branch is named as the worktree is, with no prefix — the desktop app's prefix is a setting
  of its user's, and a fixed one here would be a house style nobody chose. It is a create on
  an agent's call, adding a branch nobody had; nothing hukan does removes or merges one. Work reaches
  main through a PR the agent opens itself; cleaning up a merged worktree is a plain `git worktree remove` any
  session can run. No local-merge path, no forced delete — an irreversible decision does not go
  inside hukan without review — and whatever hukan eventually does to a worktree must never be
  modal over the rail.
