# The transcript

Settled decisions, moved out of CLAUDE.md so it stays loadable. Each bullet is a decision
and the reasoning behind it; read the file before changing the area it covers.

- **The conversation is drawn by a view that owns its height; the text is still TextKit 2's, in
  slices.** It was one `NSTextView` over the whole conversation, and everything it fought was
  the view's rather than the engine's: it sized itself to TextKit's estimate of the text outside
  the viewport and wrote that estimate over a height that had just been laid out exactly, so the
  reader's line moved under them and every placement had to be re-derived from an anchor; a
  history slice landing above the reader cost a layout of everything already loaded, which over a
  climb is quadratic; and a stray call touching a `layoutManager` converted it to TextKit 1
  without a word, taking the washes, the marks and every table with it. Measured against the
  snapshot references, the engine matched them paragraph for paragraph, so the engine stays and
  the view goes. The transcript is written at its two ends and nowhere else — a reply appends, a
  slice is put in front, and the one edit inside is a tool call folding — so each slice is a
  segment with a TextKit 2 stack of its own, whose geometry is the truth inside it; the document
  adds only where each segment starts, its height is a sum of a few dozen exact numbers, a slice
  landing above the reader shifts the scroll origin by exactly what it added, and a fold re-lays
  out the segment it is in. What the view carries itself is what a text view owned: the
  selection and its copy, the cells of a table, the find, the cursor. What it gives
  up is what a text view gave for nothing — VoiceOver reading the conversation, Look Up and the
  services on a selection — which is the bill, and it was paid knowingly. **It scrolls on the
  main thread, the way an `NSTextView` does**: a plain view is scrolled concurrently by AppKit,
  and a session switch landing while a fling was still running left the overlay scroller
  refusing to show for the gestures that followed, until a click or a focus change reset it —
  found by logging the private knob alpha in the running app, since a synthetic gesture never
  reaches a scroll view without an accessibility grant. **Coming back to a session lands where
  you left it**, unless you left it at the end: the end is where a reader following the
  conversation wants to be whatever has arrived since, and anywhere else is a place they were
  reading, which a session switch is no reason to lose. A search jump and a highlight match
  still come first. The place is this window's fact and is never saved — a restored window has
  no reader to have left one.
- **A link in the transcript opens on the desk, not in the default browser.** The address an agent
  writes is the task's — the PR it just opened, the issue it is working from — which is what a web
  tab is for; ⌘ sends it out instead. Never automatic: hukan following an address out of the
  transcript on its own would be the agent driving the browser, which is the line `approve` draws
  too. Only `http(s)`, which is the narrow half of the scheme table the web view's own navigation
  policy uses — a page already showing may carry on into `blob:`, but a click in another column
  must not conjure a tab out of one. **A bare URL is a link at all only since then**: markdown
  syntax is what an agent writes least, so `gh pr create`'s answer — the most useful address in
  the transcript — was plain black text. The rule is an explicit `http(s)://` up to the first
  space, with trailing sentence punctuation handed back, and no guessing at `www.` or at a bare
  dot, which is what would start colouring `Model.swift` mid-sentence. Code spans and fenced
  blocks are never touched, because code is quoted, not followed. A web tab has no preview slot,
  unlike a file or a commit — the pages an agent hands you are context you want side by side — so
  what keeps them from piling up is that an address already open is switched to rather than opened
  twice.
  **A table's cell is not an exception, and it was one for as long as the table has been drawn.**
  A cell is built by the same pass the prose is, so a URL in one has always been coloured as a
  link — but a table is a single drawn attachment, and a click on it belongs to the drag that
  selects its cells, so the colour was the whole of what arrived: it read as a link and did
  nothing. The link is decided after that drag rather than in front of it, which is what keeps a
  drag that starts on one a selection; a click is the drag that never left the character it began
  on. The pointer turns to a hand over it for the same reason the code mark's turns to an arrow —
  the column's I-beam is the one thing that would say this text is there only to be selected.
- **The first read of a transcript leaves out what the stream already drew.** The history is read
  when a session is first opened, and a side session is at work before that, so its file already
  holds the brief the pane drew. What was written while hukan's own engine was up is dropped by its
  time: the uuid is said on the stream only after the line may be in the file, and a fork's
  inherited lines keep their original times (measured on Claude Code 2.1.354), so they stay.
- **A Markdown path in a conversation opens on the desk.** A click resolves the destination
  against the session's current checkout, using the same lookup as a right-click on a path.
  An absolute path also works outside the checkout. A destination in angle brackets is read
  without them: that is how Codex writes a path with a space, and every scratch directory has
  one. A bare `file:///` address is a link by the same rule as a bare web address. A
  Command-click sends the file URL to macOS. A Markdown file preview keeps its own rules for paths relative to that document.
  A standalone Markdown image with an absolute local path or file URL can show a thumbnail.
  The thumbnail fits the column and copies as the original Markdown. Inline images, missing
  files and remote images use the label or filename. Rendering a message never fetches a
  web image.
- **A picture Codex inspected can be checked in place.** A native `imageView` event carries
  the path. Keep the tool line and add a thumbnail below it when the local file is readable.
  Clicking the thumbnail opens Quick Look for the original. Its file menu also offers Open
  on the desk, and Copy of the thumbnail gives the path. The thumbnail is rebuilt from the
  current file when the transcript is restored. A missing file leaves the tool line intact.
- **A table in the transcript is selected in, and what it copies is tab-separated.** It is drawn
  rather than laid out — the cells are fitted to the pane, and the pane's width is known to
  nothing but the layout — so no range in the storage can name a cell, and the selection is the
  table's own. A drag takes characters while it stays in the cell it started in and snaps to whole
  cells the moment it leaves: a run that ends halfway through a cell two rows down is a shape no
  table can be copied as, so the switch is what keeps the highlight and the copy the same thing,
  and it makes taking a column, or a row, the same gesture rather than a mode. **Tabs rather than
  the markdown the agent wrote**, because a table lifted out on its own is going to a spreadsheet
  or to Slack, and Slack builds a real table out of tab-separated text and out of nothing else —
  which was measured rather than reasoned: a `<table>` on the pasteboard beside it is read first
  and the table dropped, and the dedicated tabular type is not read at all. The markdown is still
  what a selection *through* the transcript yields, where the table is one attachment inside prose
  and pipes are what reads there. A block of cells carries the header whether the drag touched it
  or not, since that is what says what the rows are.
- **A code block is taken from its corner, and the mark is drawn rather than typed.** The command
  an agent hands you is what is lifted out of a transcript most, and by hand that is a triple-click
  — a selection gesture that has to be aimed, and that stops being one act the moment the block is
  more than one line. Every fenced block and every opened tool call's body are one builder, so one
  mark serves both; the folded line is not one of them, having no block and a clipped summary. It
  sits at the **top-right** rather than at the vertical centre a message's `…` takes, because a
  slab can be twenty lines tall and the mark has to be findable without reading down it first —
  which is also what makes it cheap, since only the first line has to keep its trailing edge clear
  where the centred mark costs every line one. **Drawn, never text**, the same call the `…` makes
  and for the same reason: a transcript is selected and copied from constantly, and furniture
  nobody said must not come out with the selection — which is also why it is not a right-click
  item, that menu being spoken for. **What it copies carries no trailing newline**, since what is
  copied here is usually a shell command and a newline pasted into a terminal is the command run
  rather than offered. The glyph turns to a tick for a beat, which is the whole of the report
  available: nothing else moves, and the pasteboard is somewhere else. **The pointer over it is an
  arrow**, since the I-beam the rest of the column shows is the one thing that would say the mark
  is text to be selected. The view decides its cursor in one place, asked both when the pointer
  enters the column and on every move within it — the step from the code onto the mark is never
  an entry — and it is a decision rather than a cursor rect, since a rect is in document
  coordinates and covering the marks would mean asking every code slab in the transcript for a
  corner known only once it is laid out. **A fence inside a message
  you typed is not one of these** — a message's own block styling writes over the code block within
  it, so there is no slab there to have a corner, and that corner is where its `…` already is.
- **A double-click selects the whole token, and a token is what an agent hands you.** A commit
  hash, a session id, a branch name, a path, a URL, an option, a file and its line: the things
  this window is read for, each one unit. macOS breaks all of them, and only on a Japanese line —
  it words a paragraph in the language it detects for it, so one kana anywhere puts the rest of
  the line on a tokenizer that splits a Latin run at every class boundary, while the identical
  English line was already right. So no word rule is invented here: **an ASCII run is worded as if
  it stood alone**, and Japanese keeps the morpheme split it already had. **Honouring whichever
  answer was wider was the first rule, and it is the wrong shape** — the Japanese tokenizer calls
  `kebab-case-name` one word where the English one calls it five, so a rule that took the wider
  answer left the same token reading differently on the two lines, which is the bug and not a
  safety net. It belongs to the transcript, the editor and the commit tab at once, all three being
  the same kind of text — and a table's cells, which are not a text view at all and are read the
  same way regardless. It is a gesture: the double-click's meaning wherever text is read, never a
  mode and never a preference.
- **A find is aimed by the focus.** ⌘F finds inside whatever is being read — the conversation,
  or the desk's active tab — because "which column does this mean" is the question ⌃⌘M already
  answers that way, and answering it any other way is what left the transcript with no find at
  all: it was the desk's key whatever had the focus, so the one column with no tab strip to hang
  a field off was also the one column nothing could search.
  **The conversation's find reads what is folded and pulls in what is above.** The transcript
  keeps two things off the page: the history above, which arrives a slice at a time as the reader
  climbs, and what a tool call holds, whose folded line is a clipped summary while the argument in
  full and the result ride on its token. Both are reading conveniences, and a reading convenience
  must never act as a filter on the search. The find used to meet that by opening every call
  before it searched, which was affordable while a call opened to its command and stopped being so
  once it opened to its result: on a long session it laid out several times the conversation's own
  text on the main thread (measured 2026-12: 393K characters said beside 3.6M folded in 1,776
  calls), before a term was typed, and left it all open. So it searches the tokens where they are
  — 3.2M characters in about 15ms, 30 for a single letter, which is why it needs no index and no
  background pass — and **only the call holding the match being shown is open**, folding again when
  the find moves out of it. One the reader had opened stays open, and so does the last match's
  when the bar closes, being what they came for. This is why the bar is hukan's own: `NSTextFinder`
  searches the text its client shows, and a match in a fold is not in it. The matches on screen are
  washed as they are drawn, off the text being drawn, so a streaming reply is marked without
  touching the storage. A subagent's conversation is a file of its own, read off the main thread
  once the bar is up and again when its call returns, and its matches join the count when it lands. The captions over an opened
  call's parts are hukan's words and never match. The term is shared through the system's find
  pasteboard, as the standard bar's was, when the reader steps or closes the bar rather than at
  every keystroke; one the bar opens with is marked and counted, and nothing moves until the reader
  types or steps. A move asked for before the history above has landed is made when it does. What
  the agent says meanwhile joins the count but never moves the reader.
  **The two index fields are aimed by keys of their own, and ⏎ is still the escalation.** The
  rail's field and the files panel's are not that first key's business — they are indexes, not
  something being read — so each gets one key that lands *in* it and does nothing else. A menu
  item for the escalation was the same offer twice, since the field itself says what ⏎ adds for
  as long as it has the focus; what the second item was actually costing was a key that ran the
  expensive gesture over whatever happened to be left in the field. Each field now names the verb
  and its subject, since a key aims at one of the two and the toolbar item's label is not drawn
  in icon mode.
  **The rail's scan reads the tool calls too, and reads them in full.** It read only what the
  person and the agent had *said*, which sounds like the right narrowing and is not: a
  `▸ Bash  git worktree add …` line is on screen, so a scan that cannot find it is a search
  disagreeing with the window it is in — and once the transcript had a find of its own, that
  disagreement was two fields in one window answering one string two ways. Both readings now come
  off one parse of one file, which is the only arrangement in which they cannot drift; the second
  walk of the transcript that used to produce the narrow one is gone with it. The agent's
  `search_session_transcripts` (`docs/model.md`) reads the same text and matches a query by the
  same rule, so it cannot find a session the field would not, nor miss one it would.
- **A conversation forks or goes back; it is not edited.** Every message you sent carries a quiet
  `…` once there is something above it, and the two things behind it are the two ways to undo an
  exchange. **Fork** opens a sibling session in the same worktree holding everything above that
  message; **roll back** cuts this conversation back to the same point instead. Which one is right
  is whether the attempt being undone is worth anything: fork keeps the road not taken — an
  agent's long context is expensive enough that throwing one away to try a variation is the
  decision the fork exists to avoid — and rolling back is for the exchange that was simply noise,
  where a branch would only leave a row on the rail to ignore. Both are the engine's own work,
  the same git-owns-the-truth stance as the rest: hukan never writes a transcript, it says where
  to cut and the engine writes what follows. **Where they stop agreeing is how the cut is
  delivered.** A fork is a launch — a second session out of one conversation is what
  `--fork-session` is for, and there is no other way to get one — while a rollback is a message
  to the engine already holding the conversation, which cuts it in place. It used to be a launch
  too, and that meant throwing away a warm process and everything it had loaded in order to undo
  one exchange; the relaunch is now only what a session that is *not* running takes, since there
  is nobody to ask. The engine refuses a cut that would drop a turn hukan never displayed, which
  is why hukan has to keep track of what it has shown — a guard worth having, since the whole
  point is undoing what you saw. Neither deletes anything — a rollback re-parents onto an earlier record and leaves the
  abandoned messages in the jsonl — which is why **a transcript is read as a tree, not a list**:
  the conversation is the chain from the last record back through `parentUuid`, and reading the
  file line by line would show messages the agent itself has forgotten. Files are pointedly not
  part of either: the engine can restore those too, and that would be hukan acting on a worktree
  (`docs/model.md`). The mark is on the message rather than in a right-click menu, because a transcript is
  selected and copied from constantly and the context menu is already spoken for. A held session
  — one another live process has open — can be forked but not rolled back: a fork only reads the
  source, while a rollback is only real once the engine holding the conversation applies it, and
  the engine holding a held session is not hukan's to speak to. A fork is a peer
  on the rail rather than a child of what it came from, because the model has Sessions belonging
  to a Worktree and nothing else; that the two share a past is hukan's own fact, not Claude
  Code's, which is why nothing on disk records it.
- **A reset starts the pane over, under a note.** When the engine replaces the conversation
  (`docs/model.md`), what was on screen is the conversation that is gone, so the pane empties and
  the new one starts under a quiet note in the style of the retry note — "Context cleared", "Context
  cleared on leaving plan mode", and so on by the engine's `trigger` — saying the previous one is
  kept, since a transcript that empties itself in front of you otherwise reads as something lost.
  The note is read back too: the engine heads the new transcript with a `derived-from` record
  naming the old conversation and how it was left, and a reread draws the same note from it, while
  the command that cleared it is not drawn, as it never is live. The old conversation is not
  shown above the note — going back to it is the row's (`docs/rail.md`).
- **The agent's task list is a card, not a transcript line, and it is read from the store rather
  than off the wire.** Claude Code keeps one JSON file per task under `~/.claude/tasks/<session
  id>/`, written by `TaskCreate` and amended in place by `TaskUpdate` — so the directory already
  *is* the list, where the calls are only the story of how it got that way, and following them
  would mean replaying a create-then-update stream to work out what it says now. Master data where
  it already is, the same stance as git and the transcripts: hukan re-reads the directory on every
  open and after every task tool's result, which costs a directory listing and a handful of
  few-hundred-byte files (21 in the longest list on this machine), and so needs no cache and no
  watcher. **Restoring after a restart is that same read** — nothing is stored, and no scan of the
  transcript is needed to find what the list ended as. The two calls therefore have no transcript
  line: `TaskUpdate` is a status and an id, which says nothing without the list beside it, and
  `TaskCreate`'s subject is a row of the card already (`TaskStop` and `TaskOutput` only share the
  prefix — they drive background tasks, and keep their lines). It rides in the stack above the
  composer under the same never-modal rule as an approval, but wearing the queued card's quiet grey
  rather than an orange: the cards below it are stopped on *you*, and this one is only the agent
  saying what it is doing. Folded to a row — the count, and the running task in the present-tense
  phrasing the agent writes for exactly that — unless you open it, since a list is context and not
  what you came to read. Opened, it lists **what is left**, not the whole store: the store is
  cumulative over the session, a wall of finished work is not what the card is for, and the count
  carries the finished ones. A task waiting on one that has not landed is drawn as held up rather
  than pending, resolved against the list rather than read off `blockedBy`, since a blocker that
  has since completed blocks nothing. The card leaves when every task is completed, so **a card
  outliving its turn is the signal that the work stopped half-done** — and that signal is free,
  where a rail badge for it would not be: the rail's one signal is the dot, and an agent with
  unfinished tasks is already the pulsing row.
- **The card has two sources, and the plan wins.** On Claude 5 models the engine offers no task
  tools unless a session opts in, so the store above stays empty; the list is kept through the
  desktop app's `update_plan` instead (`ccd_turn`, `docs/model.md`). When the conversation has
  such a plan, the card draws it — the same card, folded to the count and the step in progress,
  opened to the steps left — and the store otherwise, for older models and opted-in sessions.
  The plan is not a store of hukan's: it is the conversation's `update_plan` calls replayed, from
  the stream as they arrive and from the transcript when the conversation is read back, through
  the one function that answers the call — so a reopened session shows the plan it showed while it
  ran, and a reset or going back shows that conversation's own. The call has no transcript line,
  for `TaskUpdate`'s reason: `{"advance": true}` says nothing without the list. A step left in
  progress is checked off when the agent closes its turn — the turn's last message stopped on
  `end_turn`, read on the stream at the turn's successful `result` and in the file from the
  message itself, since the `result` is never written there. **A turn that also holds a `wrap_up`
  checks off the whole list**, steps never started included: the app's wording is that `wrap_up`
  "also checks off the task list", and agents routinely finish the work without advancing
  through it, so checking off only the step in progress left the card standing at 6 of 7 over
  finished work — which broke the signal above, a card outliving its turn meaning the work
  stopped. What was left undone is the recap's to say. A refused `wrap_up` closes nothing, the
  same test as its box. An interrupted or failed turn leaves the step where it was, and so does a
  local slash command, whose successful `result` follows no message of the agent's. A rollback
  replays the plan up to the cut, and a branch inherits its
  source's plan up to the fork point before its own transcript exists. A step handed to a side
  session names it, and when a session this one started answers to that name, what it is doing —
  working, waiting, failed or idle — as its row would. **A call a subagent makes moves nothing and
  is told so**: the plan is taken only from the conversation's own messages, and a call is
  matched to its block on the stream by tool-use id (the call's `_meta`), whose
  `parent_tool_use_id` says whose it is. The engine writes a message before it runs the tools in
  it, so the block is normally there first; a call ahead of its block waits a few seconds for it,
  and one whose block never comes — a subagent's, when the engine does not stream subagents — is
  answered as not shown. No hook is registered for this.
- **The next-step box is a card in the stack, not something under the transcript.** The desktop
  app's `wrap_up` (`ccd_turn`, `docs/model.md`) closes a turn with a recap and, when the turn
  leaves the person something to decide, one question and one or two buttons, recommendation
  first. Here that is a card above the composer, nearest the field where an approval would stand,
  and never modal — the composer under it stays the person's: **anything sent puts the box away**,
  a button included, and so does the next turn starting. It shows the recap, the question and the
  buttons; a call with nothing pending draws no box, its recap being the status alone
  (`docs/rail.md`). Orange, as a card stopped on you is: the box once had the accent's quiet tint
  unless the agent said `blocked`, but agents rarely say it, and a turn that ends on a question is
  the person's move whatever the flag. A reply button sends its label as the
  person's message; an app action sends the request for it, since hukan acts on nothing itself,
  save archiving the session's own row. A reply that would run a command — a leading `/` or `!` —
  is dropped, as the app drops it. The box is the last turn's only: it is the replay of the
  conversation's calls, as the plan is, so it stands again on a reopened session whose last turn
  ended with one and nobody has written since, and not otherwise. The call has no transcript
  line: the box is its card, and the answer the agent writes after it — in full, which the recap
  never replaces — says the rest. A call that is refused (an action that does not hold, a field
  that swallowed the next one) leaves no box; a subagent's leaves nothing at all and is told so,
  by the same matching of call to block as the plan's.
- **A conversation another process is writing is followed by reading its file, not by asking more
  often.** Opened here, such a session's pane is fixed at whatever it said when it was opened:
  there is no stream to hear it on, the engine being someone else's. The file is the one thing it
  says anything through, and the file moving is an event — so the same watch that waits for a name
  carries this too, and nothing is on a clock. **What the follow costs is why it is a tail read
  and not a re-read.** A conversation is the chain walked back from the last line, so reading one
  means parsing every line in the file, and the transcripts here run to tens of megabytes;
  affordable once, when a session is opened, and not at the rate an agent writes lines. So the
  read carries on from where the last one stopped — the bytes taken, and the uuid of the last line
  on the branch. The uuid is what makes the offset safe: a rollback re-parents the tail onto an
  earlier record rather than appending, and bytes alone cannot tell the two apart, so a tail that
  does not hang off the last line taken is refused and the file is walked again. It stops at the
  last newline, never at the file's end, since a line being written is not a record yet. The two
  reads share one reading of what a record means, or a conversation followed and one loaded whole
  would come out different — and the name rides along on the same read, which matters because the
  rows being followed are exactly the ones that went up without one.
- **An image you sent is drawn from the jsonl, not from the file you pasted.** A pasted image is
  kept by the engine as a base64 block in the message itself, and that block is what a restored
  transcript and a message typed in the desktop app or on a phone are drawn from — so the
  thumbnail under a message is there on every reload, whether or not the file it came from still
  is. Drawing from the pasted file's path was the first rule, and it left a conversation showing
  its images only until it was next restored, and one sent elsewhere never showing them. A message
  that was only an image is still a message, drawn as a bubble holding the image. An image inside a
  tool's result is not one you sent: it is drawn with that result (below).
- **An opened call shows what it returned; a folded one shows nothing of it.** Results were left
  out of the transcript from the first commit, for no reason ever written down — and a picture a
  tool handed back (a `Read` of a screenshot, a browser or a guest screenshot) was then nowhere,
  while the desktop app draws it. The app's shape is the one taken: the result goes inside the
  call, under its command — text as a code slab, each image under it, an `is_error` result
  captioned Error in red — so the transcript folded reads exactly as before. Every call with an id
  folds for it, a one-word call included, and folds whether or not its result has arrived: a call
  drawn live gets its result put on its token when the result comes, and has the shape it has
  when read back; one already open then — clicked while it ran, or opened by a find — is drawn
  again. The text is whole, not clipped to a box as the app does — the transcript is
  text, with no inner scroller to clip into, and the find reads the whole result, so a clipped one
  could not show what was found in it. The rail's scan reads results for the same
  reason; it is roughly twice the text it read before (measured 2026-12 on hukan's own
  sessions: 43M characters of results beside 56M of the rest), and a match only a result holds
  lists the session without a hit to jump to — as a match deep in a long command's argument
  already did, the hits being read off the folded transcript. An `Agent` call shows its
  subagent's transcript instead, which already ends in the report the call returned — save an
  error, which is not that report and shows under it.
