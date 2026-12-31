# The rail

Settled decisions, moved out of CLAUDE.md so it stays loadable. Each bullet is a decision
and the reasoning behind it; read the file before changing the area it covers.

- **The agent belongs to the row.** Each session shows the Codex or Claude logo, including
  in search results and Scratch. Its lower-right corner carries the session's status symbol.
  Only that symbol pulses while the agent works. The tooltip and VoiceOver give the agent
  name and status together. The agent name is searchable and stays separate from the editable
  title. A folded group keeps its aggregate signal because it can hold both agents.
  With the CLI installed, the repository heading offers both agents. A missing CLI leaves
  the Claude Code action available and the Codex menu items disabled. Saved Codex
  references stay on the rail, including those in Scratch. Interactive Codex threads from
  other apps join the same checkout. A thread stays read-only while another process holds
  its writer. See [Codex sessions](codex.md) for native ids, thread history, deletion and
  quoting an answer into another session.

- **The rail has a history, and Back and Forward walk it.** A step is wherever the selection
  lands, by any route — a click, a key, a tapped notification, a search hit — because the rail is
  the window's navigation and the question "where was I a moment ago" does not care how you got
  there. A place is the session, not the worktree it stood in: an agent's `EnterWorktree` moves a
  session without anyone choosing anything, so it is no step, and going back reaches the
  conversation wherever it now lives. What has gone since — a deleted session, a worktree git
  stopped listing — is stepped over rather than removed, so the order around it holds. Per window
  and never saved, the reader's place in the transcript's rule: a restored window has no reader to
  have been anywhere. **The chevrons open the content section, not the rail's**: the rail's row is
  spent to the point on its filter and its sort, each of which cost the rail's floor its width,
  and over the
  conversation is where Finder and Xcode put theirs — first in the column whose contents they
  change. **The keys are ⌃⌘←/→, Xcode's, and not the browser's ⌘[ / ⌘]**, which the web tab holds:
  a focused web view answers yes to every ⌘-key put to it, so one pair could not be split between
  the two by where the focus is, and ⌃⌘ is already the family of what the window is showing.
- **The rail lists a repository's sessions; a worktree is where a session stands, not a row.**
  Under the heading come the repository's sessions, whichever worktree each is in, in the order
  you last instructed them, then the Archived section. It was arranged by worktree — main's
  sessions under the heading, each linked worktree a heading over its own — and that arrangement
  was the desk's: while a desk belonged to a worktree, the worktree was what a row was chosen
  under. A desk is a session's now (`docs/model.md`), and an agent's `EnterWorktree` moved a row from one
  heading to another under a reader who had chosen nothing. Tags settled the rest, the ticket
  being what a row is looked for by where the worktree's name only stood in for it. **The line
  under the title names the branch, then the tags** — the branch rather than the worktree's
  directory, since git never checks one branch out twice, so the branch names the worktree, and
  it is what the pull request and the agent call it too; the path is the branch's tooltip. Every session row has that line, so the
  rows are one height again apart from tags that wrap — save a scratch session's, which stands on
  no branch: its directory's name is a date and six hex digits, no stand-in for one, so the line
  starts at the tags, and a scratch row with neither tags nor a status has no line at all. **The line ends in the session's status**:
  the first sentence of the recap its last turn closed with (`wrap_up`, `docs/model.md`), standing
  until a message opens the next turn — the desktop app's sidebar status, in the room the branch
  and tags leave, or on a line of its own under them when too little is left, cut to one line
  either way. It is laid out by the same function that gives the row its height before the row
  exists, so the status is one more item of the line rather than an exception to the heights
  rule. Not stored: it is the transcript's last turn, read off the file's tail at launch for every
  row and off the whole conversation once it is opened. **A turn that ended on a next-step box puts the row
  in the needs-you state** a waiting card does — the question is the person's, whether or not the
  agent said `blocked`, since agents rarely do and a box standing at the end of a turn is the
  person's move either way; a recap alone is not — until a message
  opens the next turn; it is the row's state only, so an archived session stays folded, archiving
  having been the answer, and an outside client's send is refused as it is for a card. It waits as
  a card does in the family too: its side sessions' reports are not delivered over it, since the
  turn they would open puts the question away unanswered, and archiving the session that started
  it does not take it along. The heading drops the branch it carried,
  the rows below saying it already. **What has moved in the worktree is not on the row, and a tool
  call says what it changed instead.** The row carried the worktree's diffstat at its trailing
  edge, and that number is the worktree's, not the session's: with no worktrees in use every row
  stands on main and the same `+120 −30` ran down the column, saying nothing about any one row
  and reading as though each session had written it. The selected session's worktree is the
  toolbar's to measure, as it already was. What a session did is said where it did it — an
  `Edit` or `Write` line in the transcript ends in the lines that call changed, the engine's own
  patch out of the result (`toolUseResult.structuredPatch`, `tool_use_result` on the stream),
  so nothing is diffed and a checkout shared by several sessions cannot mix them up. The result
  arrives after the line is drawn, so it is put on the line in place, the one edit inside the
  transcript besides a fold. **Never summed**: a total needs a start, and every start on offer
  is a number that wants explaining — counting committed work for ever, or emptying on each
  send — where one call's count can only mean what it says. A file changed by a shell command has
  no patch and is not counted; measuring git around each call would catch it, at the price of
  counting whatever the session next door wrote in the meantime.
  **A worktree no session stands in is not on the rail** — a
  terminal's `git worktree add`, what a Remote Control worker leaves — and is reached by starting
  a session there, from the heading's right-click: the heading's `+` is main's. The worktrees
  under a repository are still kept in order by name, compared the Finder's way, for the readers
  that list them (`hukan status`, the outside client's session list).
  **A subagent is not a row; the row of the session that sent it says what it is doing and where
  its work went.** The desktop app nests the subagents a session sends off under it as sessions of
  their own, and the question was whether this rail should too. It should not, because of what a
  row is here: a session you can speak to, whose approvals land on it. Over `-p` a subagent is
  neither — the engine refuses `send_task_message` there (measured, 2.1.300), and its approvals
  arrive as the parent's `can_use_tool`, so its waiting is already the parent's row's. What is left
  to say is two facts, and both are on the parent's row: a line for each one at work — what it was
  sent to do and the last tool it used, three at most and the rest counted, since a row that grew
  without end would push the other sessions off the column — from the stream's own task events,
  and the worktrees they made, from the engine's
  record beside the transcript (`subagents/*.meta.json`) — the record and not the worktree's
  `agent-<id>` name, which is a convention. Read when one starts or reports and when the session
  is opened, so a session never opened in this window says nothing of what its subagents left.
  **What a subagent did is read inside the call that sent it.** Opening an `Agent` line in the
  transcript puts the subagent's own conversation under its prompt — the engine's file for it,
  `subagents/agent-<id>.jsonl`, found by the call's id in the record, and read when the line is
  opened, the one moment it is wanted. That file is all sidechain, the mark a session's own file is
  read past, so it is read with the mark rather than without. Inside, nothing answers a click: a
  click in an opened call already means fold the call, and a nested call that also took one would
  leave which was meant to chance; and its messages carry no fork or rollback mark, that
  conversation not being the session's to cut.
  **A side session is a row, nested under the top of the family that started it.** What a
  subagent lacks a side session has (`docs/model.md`): it is spoken to and its approvals land on
  it, so it takes a row — and the row stands under the session that started it, because that
  session is what it reports to and what archiving takes it with. **A tree, as deep as the starts
  go** — not the desktop app's one level under the top session, which was tried first: a side
  session's own side sessions report to it and not to the top, so a rail that flattened the family
  hid who answers to whom, the one thing the nesting is for. Among siblings the rail's order holds,
  and the family moves with its top row — a side session instructed more recently does not lift
  its starter, the family being one piece of work.
  One whose starter is in the other section or gone stands on its own, and so does one detached
  (the right-click's Detach to Top Level, or the agent's `detach_session`, `ccd_session_mgmt`'s).
  **The way back in is a drag, and so is the way out**: a session's row dropped *on* another's
  goes under that one, its own side sessions with it, whichever session started it or none did;
  a side session's row dropped on its own repository's heading is Detach to Top Level. Only the
  heading: between rows was the way out at first, and a short drag let go near where it began
  detached a session nobody meant to move. Elsewhere in its own block it lands nowhere, which takes
  the block from Move To for a side session in a linked checkout, whose move to main stays on the
  menu. No menu item: a list of every row it could go under is the rail over again, and a
  selection-plus-right-click that told parent from child was a gesture nobody would find. Back
  under the session that started it is the same drop, not an item of its own. Only within the
  window's rail block — one repository, or Scratch — since the rail draws a family inside one, and
  never under its own side session, onto an archived row, or where another process holds either. **A family folds, by hand only,
  and its folded row says what is inside.** A session that sends work off a lot grows a family
  long enough to push the next top row out of reach, and a family whose work is done is the
  thing to put away. But the rows under it are the ones most likely to be waiting on you, so the
  folded row takes the rule a folded group's heading has: it carries the loudest state inside —
  needing you over working, pulsing when something under it works — and how many rows it holds,
  the count a results header carries. It opens by default and is never opened or folded for you;
  a family that unfolded itself when a card came up would be overriding the one fold that was the
  person's to make, when the row it folds into already says so. Saved with the window, by the top
  session's id.
  **The order is the window's choice of three, and only an order.** When you last instructed a
  session is the default and the one the ages down the trailing edge read in; by branch, and by
  the value of one *kind* of tag, are the other two — the kind because a session carries several
  and a ticket and a pull request are not one sequence, and each falls back to the instruction
  order where it has nothing to say. No headings come with them: grouping by branch would be the
  worktree headings back under another name, and an order costs nothing to undo. An instruction
  is any message the session is given, not only one typed into this window's composer: one sent
  from Remote Control or by another session stamps the order too (and, like a send, takes the row
  out of the Archived fold) — a session driven from a phone otherwise kept the age of its last
  local send and sank while it worked. The agent's own turns — a task notification, a tool's
  result — are not instructions and move nothing. No pinning
  either, there being nothing a pinned row would say that the choice of order does not. The
  choice is a glyph pulling down a menu at the rail's toolbar row — a pop-up naming the order
  would spend the width that row's floor is measured from — and the same items under View and on
  the rail's own right-click, a menu being where an option is looked for. Saved with the window.
  **Above the repositories, a group is a name someone gave, and it is the window's.** One window
  per customer is the arrangement the rail exists to make unnecessary — what is waiting on you is
  the question, and it was split across as many rails as there were customers. So repositories
  gather under named groups, and the membership is made by hand rather than read off the remote's
  owner: that was the obvious derivation and the one the checkouts here refute, one customer
  spanning two GitHub organizations and another a GitHub one and an SVN host, so the rule would
  have needed a table of exceptions written by hand anyway. **It is view state, not a session
  note** — saved with the window beside the folds and the order's kind, keyed by repository
  path, and kept for a repository that has closed, so opening it again in the same window puts it
  back where it was. Nothing of a closed member is drawn: the membership waits in the state, which
  is not the dimmed row Open Recent was chosen over. Opened in another window it arrives loose,
  the one place this can disagree, and the one consolidating into a single window removes. **A
  folded group's heading carries the loudest state inside it** — needing you over working, and
  idle saying nothing — because a fold that hides a pulsing row is the one thing the rail must not
  do, and pulling the row out of the fold, which is what the Archived section does, would undo the
  fold that a customer's whole block was folded to get. The group's heading takes the uppercase
  label the repository had, and the repository its name, so the two levels never read alike.
  **Moving between windows is a transfer, not a close and an open.** Gathering windows into one
  is the reason groups exist, and the cheap version of the move — close it there, open it here —
  stops every engine and shell in the repository and drops every unsaved buffer, so consolidating
  would cost the agents that are working right now. So the objects themselves change hands: the
  sessions keep their engines, the terminals their shells, the tabs their pages, grants and undo
  stacks, and only the closures that name a window are rewired. The tabs leave the source desk
  before the source redraws, since that redraw closes whatever no longer has a worktree. Only a
  repository crosses — a group is a window's own arrangement, and the other side cannot already
  hold it (`docs/model.md`). It is not a close, so Open Recent does not hear of it, and the source forgets
  its membership there, the move having been the decision.
  **Scratch is one heading, first, in every window** (`docs/model.md` says why it is shared). It
  heads the rail because it is the same in every window, over what is each window's own — the
  place a sidebar gives what is common to all of it — and because what starts there is the quick
  thing, which should not need a scroll past every repository to reach. It is
  laid out as a repository's — the rail's order, side sessions under their starter, an Archived
  fold, a `+` — but it stands for no checkout, so selecting it selects nothing, and it moves
  nowhere and joins no group. It is drawn only while there is a scratch session to list: the empty
  heading on every rail would be furniture, and New Scratch Session sits in the File menu and on
  the rail's right-click instead. Its name is *Scratch*, not *No folder* — what a heading names is
  a place that is there, which the directory is. A row held by another window acts through that
  window: its right-click offers only what reads it (the copy items), and selecting it is what
  brings it here, where the rest applies. Every rail redraws when a window's scratch sessions or
  its selection change, and only then.
- **A row's dot is drawn from four facts and nothing else, each set in one place.** (a) Whether
  a `claude` process is up: the fill. (b) If not, why: the person stopped it (Stop, Archive, a
  scripted stop, closing its repository with it up — recorded when the stop is asked for, not when
  the engine has gone), hukan took it down (up when the window last saved, or its worktree left),
  it exited on its own, it never came up (the launch threw, or it answered signed out), or nothing
  is known. (c) How the last turn ended — done, failed, cut by you — set where the turn's `result`
  arrives. (d) Whether a decision waits on the person: a next-step box, read back off the
  transcript, or a card, which lives only as long as its engine. **With an engine up the shape is
  (d), then the turn under way, then (c)**: ! filled, ● (the one that pulses), ✓, ✕, ■, or a grey
  ● before any turn. **With none up the shape is (b)**: ■ stopped by you, ⏸ taken down by hukan,
  ✕ exited, ⚠ never came up, a dashed ring for nothing known — outlined, and orange while a box
  still waits, since a box outlives its engine and is still the person's to answer. A teardown
  hukan makes only to start the engine again — a restart, an effort respawn, the reconnect after
  `/login` — records nothing, and an engine coming up clears (b). **This replaced a design that
  put (b) and (c) into one shape**: a down session showed its last turn's shape outlined unless
  something else outranked it, and every review turned up another pair that read the same (a
  turn cut then a quit against a stop by you, a failed turn then a quit against a crash) and
  another path that set the shape from somewhere new (a stop, a quit, a crash, a reconnect, a
  respawn, each with a box surviving it or not). Before that, a down session was a plain grey ring
  whatever had happened. **The window saves (a), (b) and (c)**, never (d), and reading them back
  makes an engine that was up one hukan took down unless the person's stop was already on it —
  quitting stops every engine without a word to the sessions, and a crash takes them anyway — so
  after a relaunch ⏸ marks the sessions that were running, until they are started or stopped. A
  repository closed keeps its sessions' facts for when it opens again, and the launch's are applied
  once, so they never come back over what happened since. Starting every engine again at launch
  was weighed and refused: every engine and its MCP servers coming up at once is a spike for
  sessions nobody may speak to that day, and ⏸ already says which ones to pick up. Read back by the
  scripting dictionary's `dot`, in the words VoiceOver gets.
- **A session leaves the rail by being archived, not by getting old.** The rail carried time
  buckets — Today, Yesterday, Last 7 days, Older, the last folded — and the proxy was wrong in
  both directions: a one-shot finished twenty minutes ago sat in Today all day, while a session
  still working or waiting on you sank into a collapsed Older, which is the opposite of the rail's
  one job. The boundaries also crossed at midnight, so the row you left in place was somewhere
  else in the morning. Archiving is your decision instead: one `Archived` section at the foot of
  the repository's rows, folded until asked. What the buckets
  did carry — when — every row now says for itself, at its trailing edge: how long since you
  last instructed it, which is the sort key, so the numbers read in order down the column where
  "last activity" would not. **The mark is the engine's own** — Claude Code's `archived.json`
  beside the transcript, Codex's `thread/archive` — so what is put away here is put away in its
  other clients, and the reverse (`docs/model.md`, [Codex](codex.md#archiving)). **Any session can
  be archived.** It was main's alone while a
  `git worktree remove` took a task's sessions off the rail with its worktree; now that they stay
  (see the repository bullet in `docs/model.md`), the long tail grows wherever the work was. **A
  session that is working or waiting on you comes back out** — the flag stays, the showing is what
  the rule overrides — because a pulsing row must never be behind a fold. **A message you send it
  takes the flag off outright**, which is the difference between coming out and staying out: a
  send is what resumes an archived session, so it is the archiving decided the other way. Under
  the showing rule alone, a message sent to an archived session lent its row the length of the
  turn and the fold took it back the moment the agent answered — the conversation you are in
  being put away while you watch it, and the flag still set to do the same thing on the next
  send. **Start takes it off too**, and so does Restart, scripted or not: they bring the engine
  up as a send does (a restart even one still exiting from the archiving), and with the flag left
  on, the engine ran below the fold with no turn to bring the row out — unless another process
  holding the session turns the start away, as nothing came up. Those, a send and Unarchive
  are the only ways back; a side session's report is not one, and an archived starter's reports
  are dropped rather than starting it. **Archiving stops the
  engine**: archived means done with, and a process kept alive for a row below the fold is one
  nobody is watching — while without the stop a working session took the flag and stayed on the
  rail until its turn ended, so archiving it looked like nothing had happened. It is the same act
  as Stop Session, confirmed the same way when a turn is under way, and the two differ only in
  where the row goes. Nothing is destroyed: the transcript stays where Claude Code wrote it, and
  the next send resumes it — which is the whole distance between this and Delete Session, and the
  two sit together on the menu for that reason. **Archiving the open session by hand moves to its
  neighbor**, as a mail client does: the next row under the same heading that is not archived, else
  the one before, else the heading. It used to stay up with nothing on the rail highlighted, on the
  grounds that a fold may hide the selected row; but putting a conversation away is not folding a
  section, and it left you reading the one thing you had said you were done with. For the same
  reason a heading never opens an archived session on its own. Archiving some other row moves
  nothing, and neither does an agent's archiving, which must not turn the page on someone reading;
  nor in a results list, where the row stays. The last scratch session stays up too, its heading
  standing for no checkout. Closing the fold itself may still hide the selected row, and
  the transcript column goes on showing what it was showing, the way a sidebar fold
  behaves everywhere — the buckets needed the opposite rule only because their fold was automatic,
  and every fold left is an explicit one. A count-based backstop (the ninth session archives
  itself) was built and taken out: it is the clock's mistake one variable along. What keeps the
  manual act from rotting is instead that **the rail selects several sessions at once**, so a
  morning's abandoned attempts go in one gesture. Selection stays navigation — the transcript
  column follows the row you touched last, never a "3 selected" placeholder — so what widens is
  only what the context menu acts on; the batch is sessions only, and `approve`/`deny` are
  pointedly not in it, since making a decision cheaper by the dozen is the opposite of why they
  are guarded.
- **Move To is a row's, one at a time, by menu or by drag.** Right-click a single Claude Code
  or [Codex](codex.md#moving-a-thread) session in this window. The menu lists each repository open in any
  window, this window's first, its checkouts one level down when it has several, never scratch
  and never the checkout the session is in. When the session cannot move now the item is greyed
  and its tooltip says why, as Rename's does. **A session row is a drag handle** for the same
  move: dropped on a repository's heading — or anywhere in its block, which retargets to the
  heading — it goes to that repository's main checkout, in this window or another's; a row that
  can neither move, go under another session nor leave the one it is under is not picked up.
  Dropped on a session's row it goes under that session instead, and a side session dropped on its
  own repository's heading leaves its starter (the family bullet). It never drops between rows, since the order is the rail's own,
  and a linked checkout is the menu's to choose, the rail having no row for one. What the move is
  and is not is in `docs/model.md`.
- **Move to Scratch is an item of its own, under Move To.** The way back out of a project, the
  same move into a new scratch directory made for it. Not a Move To destination, which stays
  never scratch: there is no scratch directory to choose, since one is made each time — the one a
  session came from was removed when it left empty, and one still standing is another
  conversation's. It is greyed with the reason where Move To is, and also for an unsaved edit on
  the desk and for a session nested under another or with sessions under it, since scratch is on
  every window's rail and another window showing a scratch session takes it over. That the
  repository's files stay behind is said in its tooltip, not on a confirmation: nothing is lost,
  and the move back is Move To. Not on a scratch session's row, which is in scratch already.
- **A cleared conversation stays with the row.** A [Codex row](codex.md#clearing-and-rolling-back)
  keeps native thread references, and Delete acts on the current thread and its descendants.
  In Claude Code a reset gives the row a new
  conversation and keeps the old one as a previous conversation (`docs/model.md`), and the row's
  right-click carries *Resume Previous Conversation* — the desktop app's "Resume previous
  session" — to go back to it. It is one swap, not a history to pick from: the session takes the
  newest previous conversation's id, the one it leaves becomes the newest previous one, so the
  same item goes forward again; a running engine is restarted onto it, a stopped one resumes it
  on the next send. Nothing is asked, because nothing is deleted. It is offered for one row at a
  time and not while anything is under way — a turn, a subagent, a reset still settling, another
  process holding the session — since the swap restarts the engine; and it is greyed when the
  previous conversation left no transcript (a `/clear` sent as the first message), as there is
  nothing to resume, or when another process holds the previous conversation itself (a `claude
  --resume` of it in a terminal): the registry keys the two ids apart, so the row's own hold does
  not see it, and the swap would put a second engine on that transcript. Not a row of its own on the rail, because the old conversation is the same
  piece of work's past, and two rows for one task is the split a reset exists to avoid.
  **Delete Session removes previous Claude Code conversations too.** Only the row's note keeps them off the
  rail, and the note goes with the row, so a past left on disk came back on the next scan as
  sessions nobody had kept. One another process has resumed in the meantime, or that is a row of
  this window, is that holder's now and stays. **The
  row's name carries over only if someone chose it.** The engine drops its name with the
  conversation, and a name it drew up should go with it — it was drawn from what is no longer
  there — so a cleared row is named afresh by what it is asked next; but a name the person gave
  (a rename, `custom-title` in the transcript) is theirs, and a row that loses it on a `/clear` is
  a row they can no longer find, so the engine is asked to give the new conversation the same
  name, which it writes as its own. Going back brings the old conversation's name back with it.
- **A session started outside the window gets its row from the registry, not from a transcript.**
  The rail is built by listing Claude Code's transcripts, and that list cannot answer for a
  `claude` someone starts in a terminal: the transcript is not written until the first message —
  measured at eleven seconds on a session started here, which is simply how long it took to type —
  so the session is working with no row until the next time a repository is opened or the app is
  relaunched, which is the one thing the rail exists to prevent. What is on time is the
  per-process registry hukan already watches for the held-elsewhere state: a record appears the
  moment the engine is up, and it carries the directory as well as the id, which is the whole of
  what a row needs. So the acquire edge that greys a row also *makes* one, held, when the id is
  unknown and the directory is a worktree this window holds. Only the worktree root, never a
  directory inside it: Claude Code keys its transcript directory off the process's directory, so a
  session started one level down is one the transcript listing will never see, and a row for it is
  a row the next discovery drops. The record is written once and never rewritten, which is what
  rules out waiting for the transcript and re-reading on a second event — there is no second
  event. **The two things it then owes are what nothing else will do for it.** Its name arrives
  when its transcript does, so the transcript store is watched — but only while such a row is
  still nameless, since every `claude` on the machine writes into that directory. And a row whose
  process goes without leaving a transcript behind was never a conversation, so it leaves with the
  process: without that, a `claude` started and quit before a word was typed would leave a
  permanent "New session" on the rail, which is exactly the pile of rows standing for nothing that
  this window is supposed to be the opposite of. A New Session opened here by hand is someone's
  intent and stays.
  **Not every record is a conversation, and the registry says which.** `claude remote-control` is
  a persistent server that spawns sessions for a phone, and it and they register here like
  anything else — as `daemon` and `daemon-worker`, against the `interactive` and `bg` that are
  people's. Neither is a row: the server is a server, and a worker's engine is not hukan's to
  speak to — it cannot be resumed (Claude Code filters both out of `/resume` itself), its
  approvals are waiting on the phone, and a row that can only be looked at is the dimmed
  repository row the rail already refuses. What that work leaves behind instead is a *worktree*,
  which git lists and a session started there shows with its ± and its history — the work is
  reachable without hukan pretending the conversation is yours. **The hold is the opposite reading of the same
  record and counts every kind**: what it prevents is two engines writing one transcript, which
  is true whoever the other one is, so the kind is read where the row is made and nowhere else.
  An absent kind is an older CLI's and reads as a session, since the kinds worth excluding are
  ones the engine names.
- **A session's name is the engine's to keep, and hukan only asks.** The engine draws one up from
  the opening message when hukan asks it to (`generate_session_title`, since a `-p` engine names
  nothing unasked), and *Rename…* on the row asks it to take one given by hand (`rename_session`
  as the host, which the engine records as the person's own: `custom-title` and `agent-name`).
  Either way the name lands in the transcript, so `claude --resume` and every other list of the
  session show the same one, and hukan never holds a name the transcript does not — the same
  stance as tags not being written into it, from the other side. **Which name wins is the kind,
  not the place**: the engine re-appends a chosen name and then its drawn-up one every time it
  starts, so a reader taking the last record would undo every rename at the next restart; the
  order is the engine's own list's — agent name, then the chosen title, then the drawn-up one.
  The sheet's *Suggest* is the drawn-up kind on demand (`persist: false`, from the opening and
  the latest few messages, a subject drifting as the work does), offered to edit and kept only
  by Rename. **A session with no engine running cannot be renamed** — the item is off — rather
  than one being started for the length of a rename: renaming is not starting, and an engine
  brought up and torn down for one string is more machinery than the act is worth.
- **A session carries tags, and the agent is the one who writes them.** What a row says it is
  working on — the ticket, the issue — is what a person scans the rail for, and
  a title is the wrong place for it: the engine draws a name up once, early, from the opening
  exchange, and a name is one string where the ticket is often known only later and changes as
  the work does. **Several, not one**, since a task's work is a ticket and its PR at
  the least. Each is `kind: value`; **the row draws only the value and the kind picks its
  colour** — a row of `JIRA:` prefixes would be the same word down the column, and the colour
  still says which tracker each identifier is from. The colour is a hash of the kind over a
  handful of system colours rather than a table, so a kind nobody planned for is coloured the
  moment it is written, and it is a hash that does not reseed per process, since the colour is the
  only place the kind is shown and it has to be the same one tomorrow. Two kinds can land on one
  colour; the full tag is the chip's tooltip. **Every row draws its chips in one order**, by kind
  and then by value, so a kind stands in the same place down the column whatever order each list
  was written in — the drawing only, the list being kept as the agent or the editor wrote it, or a
  rewrite and the editor's text would disagree with what is stored. **The chips go on lines of their own under the
  title, wrapping onto as many as they need.** On the title's line one of the two had to give
  way: the chips taking precedence left a session with a ticket and a PR showing two letters of
  its title, and a floor under the title squeezed the status dot and cut the ticket to its first
  letter instead. Under it, neither does. What it costs is that a tagged row is taller than the
  rest and the rail is no longer one height — so a row's height is worked out before the row
  exists, from the rail's width and the insets the source-list style puts around a cell, which are
  measured rather than documented and held by a test against the outline's own frames.
  **A tag can name its page, and the click opens it where a link in the transcript would** — on
  the session's desk, the session selected first since the desk on screen is the selected
  session's, ⌘ sending it out to the default browser instead. The page a chip names is
  usually one the agent just made or is working against, which is what a web tab is for, and one rule for every address in the
  window is what keeps the ⌘ meaning one thing. The address rides in the tag's own string, `PR:
  #42 <https://…>`, rather than beside it: the tool, the editor, the saved state and the scripting
  property then stay one string per tag, and a field for addresses would be a second list to keep
  in step with the first. Only `http(s)`, the transcript's narrow half of the scheme table, and
  the label is cut to what a row holds while the address never is — a shortened address is a
  different page. A chip with no address leaves the click to the row, so labelling a session
  costs nothing in how its row is chosen.
  **They are hukan's, not master data.** Claude Code has a `tag` record of its own — one
  string, last one wins, carried across a resume — but nothing in the engine writes it, so using it
  would mean hukan appending to a transcript, which it never does; and a tag exists to find a row
  on this rail, which nothing outside hukan draws. So they are kept in the session's notes beside
  the order (`docs/model.md`), and they live on the session object, so a
  repository moved to another window takes them with it. The engine's `pr-link` record is pointedly not read
  into them either: what a row shows comes from the agent or the person, one rule rather than two.
  **The agent sets them through a hosted tool, `set_tags`, which replaces the whole list** — the
  agent restates the tags it keeps, rather than sending additions and removals that could drift
  from what the row shows; the answer is the list as it now stands. It is answered by the session
  rather than the desk, since it touches no tab, and it asks nobody: it is hukan's own state about
  the session, reaching nothing outside it. The system prompt names the tool (the bullet in `docs/model.md` on
  `EnterWorktree`): left to the tool's description alone, a deferred tool is seen by name
  only, and the agent would tag a session only when told to — which would make the feature depend
  on the person writing the instruction into their own settings. *Edit Tags…* on the row's
  right-click is the same list by hand, one line with commas between, in a sheet: a tag is decided
  against the ticket rather than against the rows around it, which is what keeps a group's name on
  its row instead. One session at a time — replacing five lists with one is a different act from
  labelling a row. The rail's filter matches the tags as it matches the title, since a ticket id is
  exactly what gets typed into it.
- **A pull request is bound, not tagged.** The agent records the pull request its work went into
  with `bind_pr`, a tool of the desktop app's `ccd_pr` server that hukan hosts under the app's name
  (`docs/model.md`), and the row draws it as a chip a `PR:` tag would make — that kind's colour,
  `#<number>`, a click opening the page as a tag's address does, in the same order as the tags —
  so a row reads the same whichever way a pull request got onto it, and a tag naming the same page
  is not drawn twice. **It is a list of its own in the session's notes, not a tag**, because a
  pull request is the session's own work product with an identity hukan can check locally, where a
  tag is free text nobody checks: the URL must be GitHub's shape,
  `https://<host>/<owner>/<repo>/pull/<number>`, on a host `gh` is signed in to — github.com, the
  host `GH_HOST` names, or a key of `gh`'s `hosts.yml`, decided as the desktop app decides it and
  without running `gh` — and of the repository the checkout's `origin` remote names, read through
  libgit2 off the config. A URL that fails says which check it failed and, for an unknown host,
  names the `gh auth login --hostname` that would fix it. Several per session, in the order bound;
  binding one again is a no-op, and `unbind_pr` takes one off. Nothing is picked up
  automatically — the desktop app notices a pull request on the branch, which takes the GitHub API —
  so a line of the system prompt tells the agent to bind one when it opens it or the user names it
  (`docs/model.md`), and the tool is loaded with the conversation rather than deferred. It asks nobody, as `set_tags` does not: it only labels the
  row. Existing `PR:` tags stay tags; nothing is migrated.
- **What the rail does to a session, the agent can ask to do — through the desktop app's tools,
  and on a card where the act is the person's.** The [Codex tools](codex.md#host-tools)
  and their Claude Code counterparts each operate on sessions of their own engine.
  In Claude Code, `ccd_session_mgmt` (`docs/model.md`) reads the
  rail's rows out — `list_sessions` and `get_session`, this window's sessions with their state,
  branch, tags, bound pull requests and the repository's group, since a group gathers repositories
  and not sessions. **A row also carries its `agentName`, which the desktop app's does not**: the
  name `ListAgents` lists and `SendMessage` takes, read off Claude Code's registry while an engine
  holds the session. That name is the title once the session has one, but until then it is drawn
  from the directory (`hukan-58`), and reporting by that one leaves the person to work out which row that is, so the sessions section of the system
  prompt says to call a session by its title — without naming this server, which no line of the
  prompt does — and the field is how the agent finds the title. Not taken: making the agent name
  the title (`--name`, or `rename_session` at every start) — the engine records either as a name
  the person chose (`nameSource: user`, `custom-title`), and every drawn-up title would outlive a
  `/clear` as if it were theirs. `list_events` and `search_session_transcripts` read and search
  their
  transcripts — and calls the rail's own acts: Archive, Unarchive, Delete, Stop, Rename and
  Detach to Top Level, with the composer's model, mode and effort and Remote Control beside them.
  **Each goes exactly as far as the hand version**: archiving stops the engine and folds the row,
  deleting removes the conversation and its machines, and neither touches a worktree — hukan never
  removes one, and the descriptions say so, since an agent that learnt the desktop app may expect
  its archive to. Stopping is the composer's Stop, interrupting the turn, not the right-click's
  engine stop. **A decision already put to the person is not cut from there**: a session waiting on
  a card is not stopped, archived, deleted, moved to another mode or given another effort (which
  restarts its engine), a session another process holds is read but never acted on — nor archived
  with the session that started it — and one at work is not archived or deleted under its turn,
  each checked again when the card is answered; so is that the session is still in this window,
  since a card can stand while its repository closes or goes to another window. Delete
  skips a session whose desk holds an unsaved edit rather than raising the save question over the
  window. A rename needs the session's engine, as Rename… does, and an effort is launch-only, so
  an idle running session is restarted for it and the result says which happened. **The card is the
  grant card's, on the calling session** — never modal, answered by the person alone (no outside
  client, and a script only under the guarded verbs) — naming the act on the named session; a no
  comes back as the user having declined. **Which act asks is the desktop app's rule**, by the
  caller's permission mode: archiving, stopping, unarchiving and Remote Control ask unless the mode
  is auto or bypass, and stopping and unarchiving ask nothing for a session the caller started; a
  model or effort change asks unless it is for a session the caller started and no richer — the
  same model family or a cheaper one, an effort at or below the caller's; a rename asks only when
  the name being replaced is one somebody chose, never in bypass; a mode no wider asks nothing on
  the caller itself or a session it started. **Two ask in every mode**: a delete, one card for the
  whole call since four cards in a row are one decision and three reflexes — naming every session
  it takes, scrolling rather than cutting a name off, and leaving one that moved on to a new
  conversation while it stood — and any move to a wider mode, which no mode can have agreed to in
  advance.
- **A session is named out of the window three ways, and all are reads.** The rail's right-click
  copies the transcript's path, the session's id and its agent name — the file to read the
  conversation out of, the id to resume it by, and the name another Claude session messages it by
  — because what is done with any of them is done somewhere else: handed to an agent, grepped
  for, passed to `claude`, put in `SendMessage`'s `to`. **The name is the one that does not last**:
  it is the running process's, in Claude Code's registry, and gone when the process is. Claude Code
  registers the session's title as the name, one it drew up (`nameSource: auto`) as much as one
  the person chose (`user`), and only a session without a title goes by one drawn from the
  directory (`derived`, `hukan-58`) — measured on 2.1.354 (2026-12-29); when this item was made a
  drawn-up title was not the name. So it usually copies what the row says, and stays because that
  is the address. Two sessions with one title share a name: `ListAgents` tells them apart by a
  `[ref]` the registry does not carry, so the copy cannot add it. The name is read at
  the click and never kept, a session with no engine up has none — the item is off rather than starting one
  to read a name off it — and a batch counts the names it will copy, not its rows. The id cannot
  stand in for it: `SendMessage` reads a bare id as a name and matches nothing, and its explicit
  addresses are sockets, which die with the process too. The path is one item rather than the
  files panel's relative/absolute pair, since a transcript lives in Claude Code's store and has
  nothing in the worktree to be relative to. They sit between the lifecycle items and the Archive/Delete pair,
  which is where the panel puts Copy Path, and nothing may fall between Archive and Delete, whose
  order is what says which of them is the reversible one. **The rest of that menu narrows a batch
  to the sessions hukan owns; these do not** — the narrowing is about acting on another
  process's engine, and naming a session is only reading it. A session that has never run is given
  its path and id as well: its file not existing yet is a fact about the conversation, not about
  the path, which the id and the worktree already decide.
- **A session id is spelt the way Claude Code spells its own.** The CLI names the ids it mints in
  lower case; Swift's `UUID` renders in upper, and hukan supplies the id for every session started
  here, so the store held two spellings of the same kind of thing. Nothing ever opened the wrong
  file — the volume is case-insensitive — so what it cost was invisible and landed entirely on the
  places that compare the two as *strings*: the watch above matched no file it was put there for,
  since every row it watches for is one another `claude` made and therefore one spelt in lower
  case. Reading stays tolerant of either, because the transcripts hukan wrote before this keep
  their names for good.
