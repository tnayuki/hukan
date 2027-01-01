# hukan

**hukan (俯瞰) is not an editor.** 俯瞰 is the bird's-eye view, and that is what the app is: one
window over a room full of coding agents, each in its own git worktree. The rail down the left
says which one is working, which one is stuck on a question and which one is waiting on your
approval. You stand in the middle of them and see them all from above, and decide which to
advance and which to drop.

![The rail down the left listing every session in every worktree, one of them holding a question
above the composer; the desk on the right showing a commit's diff, with the worktree's files
beside it](docs/hukan.png)

## Claude Code and Codex on macOS

A repository is whatever `git rev-parse --git-common-dir` answers. Its worktrees come from git,
and each worktree can hold Claude Code and Codex sessions side by side. Each CLI owns its
conversations. The window is built with AppKit.

No LSP, no debugger, no multiple cursors, no plugin API. External tools do those better, and
leaving them out is what keeps hukan small enough for one person to hold in their head. What is
here instead is an editable, syntax-highlighted source viewer: fixing the file an agent just
wrote should not mean leaving the window.

Swift 5, AppKit; macOS 15 and up on Apple Silicon, built against the current SDK. git and tree-sitter are
vendored static libraries and ripgrep comes from Homebrew, a dependency of the cask; SwiftTerm and
SwiftTreeSitter are the only package dependencies.

---

## What works

**Layout.** Four columns in one window — the session rail, the running agent, the desk, the files
panel — restored on relaunch with their Space and geometry, and with the rail, the files panel
and its History section still folded if you folded them. The edge columns run the window's
full height, Mail-fashion, and the toolbar is cut into sections that follow them. Either middle
column can have the window to itself: double-click a lasting tab, or the conversation's own
header, and everything else folds away until the same gesture puts it back.

**Back and forward.** The two chevrons over the conversation walk where the rail has been, the
way a browser walks pages: each session or worktree selected, however it was reached, is a step,
and going back to a session takes its desk with it. A session deleted since, or a
worktree git no longer lists, is stepped over. The history is the window's and is not kept across
a relaunch.

**Choose an agent.** New Session and New Scratch Session start Claude Code. With Codex CLI
installed, the rail's `+` offers both agents. File and the rail's context menus also have
separate Codex actions. Those actions stay disabled until hukan finds a usable
`codex app-server` on your login shell's PATH. The choice lasts for the conversation.
Each session on the rail shows its agent's logo with the status symbol at the lower right.
Hover for the agent name and status. Type `Codex` or `Claude` in the rail's search field to
match the agent name alongside titles and tags. A message sent while a session is signed out
or cannot start stays on its queue, marked Held, for you to send again.

**A second opinion.** Select text in a conversation and right-click *Quote Selection in
Codex* or *Quote Selection in Claude Code*. You can also right-click a row to quote its last
answer. Choose a new session or a session in the same checkout. The quote, labelled with its
source, goes into the destination's composer after any existing draft. Edit it and add your
question before sending. Quote the answer back into the original session to continue there.
Both agents can see the files saved in that checkout. Use separate worktrees for independent
edits.

**Codex.** A row marked Codex uses its own `codex app-server` process. Choose Workspace write
(the default), Workspace write with auto-review, or Read-only sandbox in the composer. The
setting takes effect on the next turn. With auto-review, Codex's own reviewer decides what may
leave the sandbox instead of asking you, and a refusal is noted in the conversation with its
reason. It can miss things. A command approval shows Codex's question above the full command. A restored
window remembers each conversation's last model and effort choices, so you can use
`/effort` before sending the next message. A model switch keeps your chosen level
when the new model supports it. Send now adds instructions to the active turn.
A message marked Held needs an explicit send.
Fork cuts between completed turns.
The rail also finds interactive Codex threads started elsewhere at the root of an open
checkout once the CLI indexes them. You can read along while another process holds a thread and continue
after it releases the thread. With the CLI missing, known threads keep their
notes and scratch folders, and the recorded file can supply a text preview. A thread's
complete history, including inherited turns, comes from the CLI. Archiving a session archives
its thread in Codex.
Delete asks Codex to delete the thread and its spawned subagents. Codex uses forks for
temporary read-only side chats and rollback. Mods and Remote Control require Claude Code.

**Agents.** Each Claude Code session keeps `claude -p` running. Both engines stream text and
show tool results, with the rail showing each one's state. Escape
or the composer's stop button interrupts a turn. A line sent while the agent is working waits
above the composer for the turn to end, each with its own send-now, edit and delete; Return on
the empty composer sends the last one queued now. Interrupting the turn keeps them: they go on
waiting for you rather than opening the next turn. Lines left when the engine stops, or brought
back by a relaunch, come back Held. While an approval or a question waits, sending a queued line
now drops that decision and opens the next turn with the line. A line starting with `!` runs a command in the session's checkout,
outside the agent's turn and sandbox — Claude Code's bash mode, Codex's `!` — and shows what it
printed; the agent reads the output with your next message. Only a line typed in the composer
runs. A session's rail row starts, stops, restarts
and deletes it, or archives it out of the way; a stopped session resumes on the next send. The
rail takes several rows at once, and one act reaches all of them. A turn that leaves a subagent
working in the background does not show the green check: the row stays working until the
subagent has reported back and the agent has answered.

**A turn that failed.** The rail says so rather than showing the green check of a turn that
went fine — an unreachable API, a prompt too long, an engine that gave up — and the transcript
carries the engine's own sentence about it, drawn as an error rather than as something the agent
said. A request being retried says so too. Claude Code retries up to ten times with a
growing delay, and the note is what keeps three minutes of silence from reading as a hang.

**Approvals.** A tool call the agent is not already allowed to make becomes a card above the
composer. Allow, Deny, or Escape answers it. Never modal.

**Questions.** The agent's own question is the same kind of card, carrying its options — a click
answers, checkboxes and a Done when it takes more than one, and an option's sketch of its own
outcome folds under it. When the question allows free text, the Other field takes the
keyboard while the card is up, Return sends it with whatever is ticked, and Escape hands the
keyboard back to the composer — where a line interrupts the question instead of answering it.

**Tasks.** The agent's task list as a card. On Claude 5 models, where Claude Code gives the agent
no task tools of its own, the agent keeps the list through the desktop app's `update_plan`, which
hukan hosts under the same name; the plan is read back from the transcript when a session is
reopened, and the step left in progress is checked off when the turn ends normally — the whole
list when the agent closed the turn with `wrap_up`. Otherwise the
card reads Claude Code's task store. Folded it is the count and the task in flight; opened it is
what is left, with anything waiting on an unlanded task marked as held up, and a step handed to a
side session says what that session is doing. The card leaves when the list finishes, so one
still standing after the turn says the work stopped half-done.

**Next step.** A turn of work closes with the desktop app's `wrap_up`, which hukan hosts too: a
short recap whose first sentence becomes the session's status on its rail row, and, when the turn
leaves you something to decide, a card above the composer with the question and one or two
buttons. A reply button sends its words as your answer; Commit, Create PR and Verify send the
agent that request, hukan doing none of them itself; Archive puts the session away. Anything you
send puts the card away. A turn that ends on that card marks the row as waiting on you. Both are read back from the transcript, so a reopened session shows the same.

**Going back.** Every message you sent carries a quiet `…` once there is a conversation above it.
*Fork Before This Message* opens a sibling session in the same worktree holding everything above
it; *Roll Back to Before This Message* cuts this conversation to the same point instead, asking
first. Neither deletes anything, and neither touches the worktree's files. A session another
process holds can be forked, but not rolled back.

**Claude Code side chats.** `/btw` in the composer — with a question or without — or Ask in Side Chat on a
selection in the conversation opens a side chat on the session's desk: a tab holding everything
the session has said, where you can ask about it without the session hearing. Ask in Side Chat
quotes the selection in the side chat already open, if there is one, and leaves the question to
you. A side chat reads files in the checkout and does nothing else, writes no transcript, and is
gone once its tab is closed.

**Worktrees.** Repositories are opened and closed; their worktrees are enumerated from git, never
stored. The rail lists a repository's sessions under its heading, whichever worktree each is in:
the line under a session's title names the branch it stands on, then its tags, and the
worktree's path is the branch's tooltip. A scratch session stands on no branch, so its line
starts at the tags. What has changed in the worktree is the toolbar's, for the
selected session's; on the row it would read the same down every session sharing a checkout.
The sessions are in the order you last instructed them unless you sort them otherwise — by
branch, or by the value of one kind of tag (`JIRA`, `PR`), a session without one coming after —
from the glyph beside the rail's filter, from View ▸ Sort Sessions By, or from the rail's own
right-click; the window keeps its choice across a relaunch. A session whose agent has sent
subagents off says so on its row, a line for each one working — what it was sent to do and the
last tool it used, three at most and the rest counted — and a
worktree a subagent made (`isolation: "worktree"`) is listed under the branch of the session that
sent it. What a subagent did is read in the transcript: opening the
`Agent` call that sent it shows the subagent's own conversation under its prompt.
A session can also start sessions of its own (`start_session`, shaped as the Claude desktop app's
tool): side sessions, nested under the session that started them, as deep as they go, each a
session you can open and speak to, in its own new worktree or the starter's checkout. Each turn a
side session ends is reported to its starter, which carries on once nothing under it is working.
A turn you opened or stopped there yourself does not set the starter going; it hears of it with
your next message, or the next report.
One the agent proposes on its own asks you first on a card, whatever the permission mode, and so
does a task you named, asking whether to do it there or in a new session. A session's side sessions fold
under it by its chevron, the folded row showing whether anything inside is working or waiting on
you. Right-click a side session to
detach it to top level, or drag its row out to its repository's heading; drag a session's row onto
another's in the same repository to put it under that one; archiving a session archives the side sessions under it that have nothing left
to do.
An agent can also look over the window's other sessions and tidy them when you ask, through the
desktop app's `ccd_session_mgmt` tools: list them (state, branch, tags, pull requests, group),
read one's details or the recent turns and tool calls of its current conversation, search the
other sessions' transcripts as the rail's search does, archive, unarchive, delete, stop, rename and detach them, change one's model,
permission mode or effort, turn Remote Control on or off, and read the plan's usage and a session's
context fill. Reading asks nothing, and what is read comes back marked as another session's text
rather than anything you said. Each act does what the rail's does and no more — no worktree is ever removed — and
leaves alone a session that is working, waiting on you, or open in another process. Where the act
is yours to agree to, a card on the asking session says what it would do: a delete and a move to a
more permissive mode always ask, whatever the permission mode, and the rest follow the desktop
app's rules for that mode and for sessions the asking one started.
A worktree is not a row of its own, so one with no session in it is not on the rail. An agent
moving worktree (`EnterWorktree`) takes its session, and its desk, with it, and leaving it
(`ExitWorktree`) brings the session back to the worktree it was started from; the row stays where
it is and its branch changes. What git is told elsewhere arrives as it is told: a `git checkout`
renames the branch on the rows standing in it, and a `git worktree remove` run in a terminal
leaves the sessions that were in that worktree on the rail, on the main checkout, their branch
struck through — the next message resumes the conversation there. Dragging a repository's heading puts it somewhere else in the
rail, sessions and all — the insertion line falls only between repositories, never inside one,
the sessions under a heading keeping the rail's own order. Repositories can be gathered
into named groups — *New Group* on the rail's right-click, then a repository dragged onto the
group's heading or sent there with *Move to Group* — so one window can hold several customers'
work, each folding away under its own heading. A folded group's heading carries a dot when a
session inside it is working or waiting on you. Groups belong to the window and come back with
it, and a repository closed out of one goes back into it when it is opened again here. Dragging a
repository's heading onto another window's rail moves it there whole and still running — its
agents mid-turn, its terminals, its tabs with their pages and unsaved edits — which is how several
windows become one. A repository is open in one window at a time: opening it from another —
the open panel, *Open Recent*, a Finder drop, the command line — brings forward the window that
has it. The open panel takes several at once, and *Open Recent* offers the ones this app has had
open and this window has not — in the File menu, on the rail's right-click, and beside the empty
window's button. An entry that is no longer a directory drops itself.

A session can also start with no folder: *New Scratch Session* in the File menu or on the rail's
right-click makes an empty directory of its own for it, and lists it under *Scratch* at the top of
the rail. Scratch is the same in every window — each lists every window's scratch sessions, except
the one another window is showing and any sharing its folder, such as a fork of it — and selecting
one shown from another window brings it over,
still running, with its tabs. Archiving one keeps its directory; deleting it deletes the directory
and every file in it. A window closing hands its scratch sessions to another window, and with no
window left they come back in the next one to open.

A running session moves to another open repository with its conversation — *Move To* on its
right-click, which names each repository open in any window and, one level down, its checkouts,
or its row dragged onto a repository's heading, which means its main checkout. It is how an idea
worked out in scratch goes into the project made for it: open the project, then move the session
there. Codex keeps the thread and its history, and uses the new checkout for the next turn.
Claude Code moves its transcript and asks on a card first if the folder needs trust. The row,
its tags and its desk's file tabs follow to the destination window. Move To is greyed, with the
reason, for a session that is stopped (start it first), working, waiting on you, archived, or open
in another process. A scratch folder its last session left is removed when nothing is left in
it, and kept when files were made there. *Move to Scratch*, beside Move To, goes the other way:
the conversation moves to a new, empty scratch folder and the repository's files stay where they
are. It is greyed for the same reasons, and also while the session's desk holds an unsaved edit or
the session is nested under another or has sessions under it.

**Change review.** Branch and diffstat against `HEAD` in the toolbar, the changed files in the
panel's ± scope, the changed lines in the open file's gutter. A file git has never seen counts as
added throughout — a brand-new file is what an agent writes most, and waiting for `git add` would
keep it out of every one of those readings. Ignored files stay out. Reading the diff belongs to
the PR.

**History.** The branch's log at the foot of the files panel, newest first, folded away from the
toolbar's glyph beside the ±. It is read a page at a time: scrolling past the last row walks
further back. Each row is a short hash and summary, with a dot where the upstream has not caught
up, and a rule across the list names what the branch was cut from — `origin`'s default branch, or
a local `main`/`master` — with this worktree's own commits above it and the history it inherited
below. A tag draws a rule of its own, carrying a tag glyph so the two cannot be read for each
other, above the commit it names: on the main checkout that is where a release sits, and
everything above the line is what has not gone out under it. Several tags on one commit are one
rule, which names the first and counts the rest; hovering it lists them all. A commit's
right-click menu copies its full hash. The line above the
section is a divider, so it can be dragged as tall as the log you are
reading — or shut, which is the same act as the toolbar's glyph, and is remembered either way.

While git has something underway in the worktree — a rebase stopped on a conflict, a merge waiting
to be committed, a bisect — a line above the rows says so, naming the branch and, where git counts
them, which step of how many. It has to: a rebase replays onto a detached HEAD, so the branch's own
commits leave the list until they are re-applied one at a time, and on a checkout in sync with its
remote the list empties outright — with the files full of conflict markers and nothing else on
screen saying why. The branch keeps its name on the rail and in the top bar for the same reason.

A pick opens the commit on the desk as a read-only tab: the message, then a foldable card per
file — status, path, diffstat, and that file's diff, read only once the card opens. The diff
reads as source rather than patch text: no plumbing lines and no `+`/`-` column (a full-width
band and a two-column gutter say it instead), with the editor's own tree-sitter colors. The
tab's own search field marks every occurrence in every open card at once, and Return steps
through them.

**The desk.** The selected session's tabs, with the files panel as the trailing column, hidden
by the toggle at the toolbar's far end. A desk belongs to a session, not to a worktree: two
conversations in one checkout keep a desk each, and when an agent moves its session into another
worktree the desk goes with it — each file tab opens the same path in the new checkout, a file it
does not have closes, and a tab holding an unsaved edit stays on the checkout it was typed in,
naming that worktree on the strip. With no session selected there is no desk, so New Browser and
New Terminal are off. Each session's strip keeps its own showing tab, so
switching away on the rail and back — or relaunching — lands on what was being read there. The tree is the worktree as it is on disk — every file and
directory, including the ones git ignores, which are drawn dimmed — listed a directory at a time
as it is opened and kept in step with what moves, so a file a build or an agent just wrote is
there as it lands. Nothing is walked because a worktree was opened, which is what lets a
directory of any size — a home directory, say — be opened for nothing. git's diffstats are laid
over it. A file changing on disk lights the row on screen that stands for it — its own, or the
folded directory it is in — and the light fades; a file git ignores lights nothing. One field over the tree runs two jobs, told apart by
gesture: typing filters by path, Return searches contents and the panel becomes a result list
until Escape. Both are ripgrep, from Homebrew: the filter matches a path component that contains what
you typed and everything under a directory whose name does, so `Tests` narrows to that
directory's contents; the search matches a literal line, case-insensitively, and the rows stream
in as they are found. A directory git ignores is on the tree, dimmed, and neither filtered into
nor searched — that is rg's own reading of the ignore rules, which it applies for every
`.gitignore` it passes, including ones no `git init` stands behind. Either gesture can be walked
away from: it says it is reading, and typing again kills the one still out rather than queueing
behind it. The ± scopes both to the changed files, and every row carries its own diffstat.

Space previews the selected row — the Finder's key and the Finder's own Quick Look panel, so a
PDF, a video, a font or an archive is looked at without leaving the window and without becoming a
tab. It closes on the same key, it follows the arrows while it is up, and a directory row gets one
too.

A right-click on a row is where hukan writes to a worktree itself. It opens the row in a lasting
tab, or in another application from the Finder's Open With list, previews it in Quick Look,
reveals it in the Finder, opens a terminal in its directory, and
copies its path — twice over, relative to the worktree and absolute. Below that it makes a new file, renames the row and
deletes it. A name is typed on the row itself: renaming edits it in place, and a new file is made
under an untitled name and handed straight to the same edit. ⏎ on a row starts it, the way the
Finder does, and ⌘↓ is what opens a row from the keyboard. The name is read against the directory
the row is in and may carry directories, which are made on the way, so renaming is also how a file
moves. It cannot climb out of the worktree. New Folder sits beside New File.
While a name is being typed the tree holds still, so an agent writing in the worktree cannot take
the field away mid-word. A delete is confirmed and then really deleted
rather than moved to the Trash. A tab already showing
a renamed file follows the new name, and one showing a deleted file closes. On the panel's own
background the same menu makes a file at the worktree root.

Dragging a file out of the panel onto the composer attaches it, the same way dropping one from
the Finder does — the agent reads it from there, and the chip above the field carries its name. The
same drag is good out to the Finder or another editor, and a folder drags as well, though a folder
never becomes a chip. Dropping files back onto the panel is the other direction: onto a folder row,
or between rows, which means the folder those rows are in. Anything from outside is copied in; a
row of the panel's own moves, which is the rename that carries directories done as a gesture, and
⌥ copies it instead. An open tab follows the file wherever it lands, everything under a folder
included. A name the destination already has gets the Finder's answer — Keep Both, Replace or Stop,
with Apply to All when several collide — except for a folder, which is refused rather than
replaced.

Tabs are files (editable source; an image is drawn instead, and anything else names its own kind
rather than opening blank), commits (read-only), web tabs (one shared cookie store, passing as
this machine's Safari) and terminals (named as Terminal.app names one). An image opens at actual
pixels — one image pixel to one device pixel, so a screenshot is as sharp and as large as it was
taken — over a checkerboard where it is transparent, with its pixel count and size under it; a
file holding several bitmaps, an icon set, shows the largest and says so. What does not fit
scrolls, and a pinch, a two-finger double tap or the zoom keys get closer. On a source tab or a
terminal the zoom keys change the text size instead — one size for every source tab and another
for every terminal, kept across a relaunch. A Markdown file has a
second tab beside its source — Open Preview, on the file's tab or its row in the files panel —
that reads it as a document: lines wrapped in the file close up into their paragraphs, what is
being typed in the source shows as it is typed, a relative link opens the file it names and an
address a web tab, and Open Source goes back to the line that was being read. HTML, Mermaid and
maths stay as their source text. The plain
new-tab key opens a browser rather than a terminal — the shell work here is the agent's — and
the strip walks, numbers, closes and reorders the way a browser's does: a new tab opens at the
end, a drag puts one wherever it is dropped, and closing the active one lands on its right-hand
neighbour. Past the point where the tabs stop fitting, it scrolls sideways instead of squeezing
every label at once, and whichever tab is picked is scrolled back into sight; `+` keeps the
trailing edge, outside the scroll. A click previews and a double-click promotes: a preview
becomes lasting, and a lasting tab takes the whole window. A session with no tabs open has no
desk at all: the conversation takes its width, and the first tab opened gives it back.

The strip comes back after a relaunch — every kind of tab, on its session, in the order it stood
in, open at the tab that was showing. Nothing is read until its tab is looked at, so a desk of a
dozen tabs costs the one on screen. A tab whose file, worktree or session is gone by then does not
come back. A window saved by a version that kept a desk per worktree hands each worktree's tabs to
the session instructed there last; a worktree no session stood in keeps only its web tabs, which
go to the repository's latest session. Unsaved edits are not carried across: closing the window, and quitting, ask about each one
first — Save, Don't Save or Cancel — the way closing a tab does; so do deleting a session and
closing a repository, for the tabs that go with them.

A web tab's field is an address bar and a search box at once, and the text decides which: a
scheme, a slash or a dot makes it an address, anything else is a search. A load that fails says
so on the page — with what went wrong, the address it was, and the offer to search for what you
typed instead, or to open it in Safari. A link in the transcript opens here rather than in the
default browser, ⌘-click sends it out, and a bare URL is a link (code, quoted or fenced, is not).
Right-clicking one offers both of those and copying its address, and so does right-clicking a
URL inside code, which a click still does not follow.
A Markdown link to a local file, or a bare `file:///` address, opens it on the desk. A Markdown
image on a line of its own shows a clickable thumbnail when it names a local picture by absolute path or file URL.
Other images show a link with the description or filename. Web images load only when you
follow the link.
When Codex inspects a local image, a thumbnail appears under *View image*. Click it to
preview the original in Quick Look, or right-click and choose Open to keep it on the desk.
A bare path stays plain text. Right-clicking one — in a code span or
on a tool call's line, what a double-click selects, `:120` and all — offers to open the file in
a tab here, to open it with another application, to look at it in Quick Look, or to reveal it
in the Finder; a file the editor cannot show is not offered to it, and a directory offers only
to be opened in the Finder. A relative path is read against the worktree the session stands in,
and a path with nothing behind it offers nothing.
Inside a page ⌘ is the browser's instead: ⌘-click opens the link as a tab of its own, behind the
one being read, and ⌘⇧-click opens it in front.
The tab does what a page expects of its browser: popups open as tabs and close themselves when
done, a file picker, dialogs, downloads (into Downloads, the Dock stack bouncing) and a name-and-
password or client-certificate challenge all get the system's panels, a swipe goes back, and ⌘F
finds in the page. A web tab comes back after a relaunch with its history, and its address is
what it is found again by before the page has loaded.

A session's agent can be given a web tab. It has tools for the desk's tabs — list them, open one
at an address, read one as text, load an address in it, screenshot
it, run JavaScript in it — and the first time it asks for a tab you have not shared, or to open
one, a card stops the session on you: share it for reading, for reading and driving, or not at
all. The answer stays with the tab, not the call: the sparkles on the tab's bar
and on the strip say it is shared (a wand once it may be driven), a click on it or the tab's menu
takes it back, and a tab shared for driving falls back to reading the moment it moves to another
site. Nothing about it survives a relaunch. Inside a shared tab the agent is you — same cookies,
same logins — which is what lets it read a page behind a sign-in that nothing else it has can
reach, and why the sharing is per tab and asked for.

![A web tab open on the desk beside the commit tab it was opened next to, showing a repository
page under the tab strip's own address bar, with the conversation still running in the column to
its left](docs/hukan-browser.png)

A file tab is syntax-highlighted — Swift, TypeScript, TSX, JavaScript, Python, Ruby, Rust, Go,
C, C++, C#, shell, JSON, YAML and Markdown, a fenced block in the language its info string names and
its emphasis drawn bold and italic — with a gutter carrying its changes against
`HEAD`: green added, blue rewritten, a red wedge where lines were deleted, hollow once staged and
solid while not. The bars measure the buffer, so an edit is marked as it is typed; hover one for
the lines it replaced. Lines never wrap.

An agent rewriting an open file reaches the tab showing it, on every desk and not only the one in
front of you — a clean buffer re-reads where it was scrolled, a tab off screen when it comes up.
A buffer with an unsaved edit keeps it, and wears a warning beside its dot saying the file moved
underneath; undo back to what was read and the file arrives, and ⌘S over it asks first — overwrite
with your edits, reload and drop them, or cancel.

A patch — `.diff`, `.patch`, `.rej` — reads as the file it patches: the payload of each hunk is
colored as the language the patch names, with the added and removed rows carrying the commit
tab's own bands behind them rather than a color of their own.

A double-click takes the whole token — a hash, a path, a URL with its query string, an option —
here and in the transcript alike, on a Japanese line as readily as an English one.

**Opening from outside.** `open -a hukan <path>` — or a Finder drop — opens a directory in the
worktree that contains it, its repository first when none does, and a file as a lasting tab — on
the desk of a session standing in that worktree, which is selected, or on the selected session's
desk when none stands there; a path that does not exist, or a window with no session to open it
on, says so instead of exiting clean. The bundled CLI does the same from any
shell (`…/Hukan.app/Contents/Resources/hukan`, one `ln -s` away from a PATH of your choosing),
and `--wait` returns when the tab closes — which is what hukan's own terminals ship as
`$EDITOR`: `git commit` opens its message as a tab, caret on line one, ⌘S ⌘W commits, and closing
without saving aborts. A profile that exports its own `EDITOR` still wins.

**Cost & usage.** The context gauge shows how full the session's context window is. It turns
amber past three quarters and red past nine tenths. Hover for a breakdown by category.
The amount beside the gauge covers the current conversation. Hover over it for the
source and token counts by model. Claude Code uses API rates, its subagents and web searches
included, and its tooltip also shows where the money went: what each tool's results and calls
cost, images and every later re-read counted, beside your own messages and what the engine
added. Codex shows reported
dollar usage when available, then a Codex estimate or an estimate at standard OpenAI
API rates. A `~` marks a total that left out usage it could not price, on either agent.
If Codex reports only credits and no dollar
estimate is available, the amount is shown in `cr`. Your plan determines what you pay.

Between turns, a Claude Code session also shows what going on costs. `next $0.05 · 42m` means the
next message sends the conversation again for about $0.05 while it is cached, which it stays for
another 42 minutes; it turns amber near the end. `next $2.19 · uncached` means the cache has
expired, or you picked another model, and the whole conversation is written to it anew. What you
type, the answer and any tool calls are extra. Hover for both prices.

The title bar shows Codex and Claude usage side by side, regardless of which session
you select. Each appears when its CLI reports limits. A percentage beside the logo shows
weekly usage. For example, `32% · 5h 8%` means you have used 32% of the weekly allowance
and 8% of the five-hour allowance. Hover over either logo or its percentages to see
that account's periods, remaining allowances, local reset times and model limits.
The CPU and memory tooltip breaks out hukan, both agents, their child processes and the
terminals, with a process count for each.

**Remote Control.** An antenna in the conversation header puts that one session on claude.ai/code
and the Claude mobile app, so a turn you started at the desk can be watched — and answered — from
a phone. The engine does the bridging and keeps running here; hukan only says when. It shows
wherever your Claude Code offers it — including on a session you have not started, though it takes
a running engine to switch — and it is never on unless you say so or you have already said so in
Claude Code's own user-scope setting: a standing "on" that came from an organization default is
disclosed in the tooltip rather than acted on, since this is the switch that sends a conversation
via Anthropic's servers. While it is up, hovering the antenna shows the session's address as a QR
code, with the account it belongs to under it — a bridged conversation opens only for the login
that bridged it, so the phone has to be signed in as the same one — and the transcript says so
too, with the address as a link, so a conversation read back later still knows where it went. What
you type on the phone appears here as you send it, so the conversation reads the same on both
ends. Nothing is remembered per session — turning it on is a decision
about this conversation, now — and the bridge goes with the engine, so a session hukan restarts
comes back off. Turning it off, and a bridge that drops or is refused, say so in the transcript.

**Sessions.** A restored session reads its conversation back rather than opening empty, and
switching back to a session lands on the line you left it at — or at the end, if that is where you
left it. Claude Code supplies its own titles, asked for with the first message — the first line
typed stands in until the answer arrives, and a session that never got one is named the next time
it is spoken to. A row's dot is filled while its agent process is up, and then shows how
the last turn ended (✓ done, ✕ failed, ■ cut by you, ● working) or ! when something waits on
you. Outlined, it says why the engine is down: ■ you stopped it, ⏸ hukan took it down — after a
relaunch, the sessions that were running — ✕ it exited on its own, ⚠ it never came up, a dashed
ring when nothing is known; orange while a next-step box still waits. Restored sessions are not
started. A Claude Code session held by another process shows greyed and cannot be started, but still reads
and searches, and returns the moment that process exits. A `claude` started outside the window —
in a terminal, in a worktree open here — joins the rail as it starts, held, and takes its name
when it writes its first message. A `claude remote-control` server and the sessions it spawns for
a phone are not rows: neither can be resumed or answered from here. What that work leaves behind
is a worktree, which the rail shows like any other. Opened, its conversation keeps up: what the other process writes
arrives as it is written, a rollback it makes included.

**Slash commands.** Both agents offer `/login` and `/logout`. In Codex, type `/` for
actions such as `/model`, `/permissions`, `/status` and `/new`. Other actions such as
`/effort`, `/rename` and `/fork` appear when available. Use `$` or `/skills` to browse
just the skills available in this checkout. In Claude Code a `/` at the
head of the composer also opens the engine's own command list — its
built-ins beside every skill and user command it found, and the commands a mod registers —
filtered as you type, taken with `⏎` or `⇥`. A skill added on disk shows up once an engine has
restarted; nothing here keeps a copy.

**Past prompts, by their reading.** With the input method off, two or more letters in the composer
offer what you have already asked this repository, matched by how it reads: `kentou` finds
検討して, `ririsu` finds リリースして. Both spellings of a long vowel work, and so do Hepburn and
kunrei — `syasin` and `shashin` are one query. A word written in ASCII inside a Japanese sentence
is matched as itself, so `pr` finds PRを作って. Unlike the command list this one opens with no row
selected — it comes up over ordinary text, where `⏎` already means send — so an arrow enters it,
or `⇥` takes the best match outright. The prompts come from Claude Code transcripts and
visible user messages in the Codex threads hukan knows about.

**Markdown.** Rendered on both sides of the conversation, with what you typed tinted and indented.
An image you sent sits under your words as a thumbnail — pasted here, in the desktop app or on a
phone — and is still there when the conversation is read back, since it is drawn from what the
engine kept and not from the file it came from.
A table's cells are selectable — by character inside a cell, by whole cells once the drag leaves
one — and copy as tab-separated text, which is what a spreadsheet and Slack read as a table. A link
in a cell is a link: a click on it opens where every other link in the transcript opens, and a drag
that starts on one still selects.
A code block carries a copy mark at its top-right corner — a fenced block the agent wrote and an
opened tool call's command alike — which takes the block whole, with no trailing newline, and
shows a tick for a beat to say it did.

**What a call changed.** An `Edit` or a `Write` line ends in the lines it added and removed, once
its result has come back — the engine's own patch for that call, so it counts this session's
write and nobody else's, even with several sessions in one checkout. A file changed from the shell
is not counted, and the counts are never added up.

**What a call returned.** Every call opens: under its command is what it returned — the output
whole, and the images a tool hands back, a `Read` of a picture or a screenshot — or the error the
engine flagged, in red. Folded, a call shows none of it.

**Search.** Two questions, two places. *Which conversation* is the rail's field, with the same two
gestures as the panel's: typing filters the sessions by title, `⏎` searches the transcripts
themselves, off the main thread — the tool calls included, each read by the argument it carries in
full rather than by the summary its folded line shows, and by what it returned. Opening a session under transcript results
lands on its first match, highlighted. *Where in this conversation* is the find bar over the transcript, which reads
the folded tool calls and the history above as well, so what it answers for is the conversation
and not the part of it on screen. A call opens when the find lands on a match inside it, and folds
again when it moves on. Which of the two a find means is where the
focus is.

**Notifications.** A banner the moment a session becomes your turn, and only while the window
carrying that session is not the one in front of you — another window's rail is not showing it.
Tapping it jumps to that session, and one key does the same from anywhere. A turn merely
finishing is silent.

**Scripting.** The whole surface is reachable from AppleScript — from outside hukan. A process
hukan started, an agent or a shell in one of its terminals, is refused every Apple event, so a
session's agent cannot drive the window, and neither can a script run in a hukan terminal: run it
from Terminal or another app instead.

**From an MCP client.** The app's own executable is also an MCP server, so a chat in which you
keep track of your work as a whole can ask what the sessions here are doing — which are working,
which are waiting on you and for what, what each was asked and what it last answered — and send
one a message, or start a new one in any worktree open here, as if you had typed it into that
session yourself. A session started that way joins the rail without taking the selection, so
nothing you are typing here lands in it. Any client that starts a local server over stdio takes
the same command and argument; in the Claude desktop app, add it to
`~/Library/Application Support/Claude/claude_desktop_config.json` and restart it:

```json
{
  "mcpServers": {
    "hukan": {
      "command": "/Applications/Hukan.app/Contents/MacOS/Hukan",
      "args": ["--mcp"]
    }
  }
}
```

A message to a working session waits for its turn to end, and one to a stopped session resumes
it; the transcript notes where it came from — the name the client gives itself, and the app it
runs under. What it cannot do is decide anything for you: a session waiting on an approval or a
question is refused, since that answer is yours to give here, and nothing there can stop a
session. It answers while hukan is running and never launches it, and the first call asks macOS to
let the client's app reach hukan — allow it, or later under System Settings ▸ Privacy & Security ▸
Automation.

**Sessions working together.** A session can start another session of its own agent in one of
its repository's worktrees — a Codex session only once you accept its card —
with a first message, the way you would with New Session; it joins the rail without taking the
selection, and its transcript says which session started it. After that Claude Code sessions
speak through Claude Code's own messaging between sessions, and a message one sends another is
drawn under the sender's name, never as something you typed. A Codex session hears each of its
side session's turns as a tool result.

**Mods.** A Claude Code plugin that draws a pane (a mod) draws it on the session's desk, as a
tab beside the conversation: hukan attaches to the session's engine as a surface, the way the
desktop app and VS Code do, and draws the pane with native controls — boxes, text, buttons, fields,
pop-up menus, progress bars, links, Markdown and code in the editor's colours. Closing the tab
closes the pane. While the session's engine is not running, its panes, band and status lines stay
up as they were last drawn, marked with the time and a Start Session button. Click a pane's background, or the band's, to give it the keyboard: Tab walks
its controls, Return presses one, a button's key presses it, and Escape returns to the composer. What a mod draws above the prompt, and its status line, show in a card above the
composer. A mod (or the agent) that opens a session through the desktop app's `ccd_window` tools
works here too: the session shows in the window's one main pane, since hukan has no split view.
Install a mod as you would any plugin; one under development loads from
`CLAUDE_CODE_PLUGIN_DIRS`.

### Virtual machines

A session can have a macOS or Linux guest of its own, running inside hukan on
Virtualization.framework and shown as a tab on its desk (Windows, below, runs in QEMU).
**Window ▸ Virtual Machines** is where they are kept: templates and the copies sessions are
using. Disk space is shown as what each takes on this Mac, since a copy shares its blocks with its
template.

The window's `+` makes a template, from the system and version chosen — the latest macOS, an
Ubuntu release, Windows in a language. The image it is made from is downloaded the first time, as
the first part of making it, and kept for the next: a newer one replaces the older of its line,
and the `…` beside `−` deletes all of them, saying how much that gives back. A macOS template takes
about ten minutes with nothing to answer: hukan installs macOS, creates an account with a generated password,
installs a guest agent reached over vsock, turns SSH back off, turns SIP off through Recovery so
the agent can be given its permissions, and turns off sleep and the screen lock. A template is for
automation: it has SIP off and is not a machine to keep anything in. The window's `−` on a template
being made stops it and throws away what it had done — of any kind, since an installer that stops
on an error of its own can leave its screen waiting there for good.

The tab's `+` copies a template for that session (an APFS clone, so it costs only what changes),
with the session's worktree as `/Volumes/My Shared Files/worktree` — and the next one there when the
session moves to another, the machine running or not. The machine is
saved when hukan quits and resumes after a relaunch; closing its tab deletes it, after asking, and
so do deleting its session, closing its repository and closing the window. Its
right-click menu sets the resolution — following the tab, or held at a size the tab scales — and
suspends it: saved where it was and stopped, which frees one of the two macOS guests a Mac runs at
once without deleting the copy. A stopped machine's menu offers Start in its place. The same menu
saves it as a new template, which can itself be the source of another. Saving shuts the guest down
first with its screen left in the tab, so an app that stops to ask about unsaved work is
answered there. What a machine plays comes out of this Mac's sound output; none has a microphone.

On a Mac with a JIS keyboard the guest types what the keys say — its symbols, and 英数 and かな
switching between ABC and Japanese input — though a macOS guest only ever sees an ANSI keyboard.
A Linux guest is set to the Japanese layout and gets ¥ and ろ from a keyboard its agent adds, so it
reads the keys as a PC's JIS keyboard does: ろ types a backslash. The guest is kept in this Mac's time zone, and a Linux guest scrolls the way this Mac
does and, while it follows its tab, draws at this Mac's scale.

The session's agent can do all of this through tools hukan hosts: open a machine, stop it, run
commands as the guest's user or as root, read and write files, take screenshots of the screen or
of one window, set the resolution, save a template, and close it. It can drive the guest's
interface too: read an application's interface through Accessibility (UI Automation on Windows)
and press what it finds, or
click, type and press keys, with positions in the pixels of the screenshot being looked at. Opening
one, using one for the first time, stopping one, saving a template and deleting a machine each put
a card in front of you.

The guest agent inside a machine is kept current by hukan: when a machine starts, what it has is
compared with what this build of hukan ships and replaced if they differ, so a template does not
have to be made again for that. The toolbar's CPU and memory include the machines this app is
running.

Windows 11 for Arm makes a template the same way, unattended in about twenty minutes, from
Microsoft's own image in the language chosen, checked against Microsoft's checksum and made into
an ISO with wimlib, and run on QEMU, both from Homebrew and installed by the cask, with Microsoft
Defender switched off from the start
— it is the guest's heaviest load while a toolchain installs, and its sample submission would send
files from the worktree to Microsoft. Windows Update and the Store update only when asked to.
Notifications are off, and so are Windows' own tips and suggestions.
It runs on a tab like a macOS machine, with its screen
and keyboard there, and is saved and resumed the same way; it signs itself in again after a sign-out. The agent's tools work on it as they do
on a macOS machine, with ⌘ as the Windows key and ⌥ as Alt; a menu takes a moment to draw after it
is pressed open. The session's worktree is `W:\`, shared over SMB by Samba from Homebrew,
which the cask installs too, and moved there when the session moves, as on macOS — once the guest
has no file open there, until which it goes on seeing the one it had; without Samba
the machine runs without it. Text on the clipboard crosses when the machine's screen takes the
keyboard, into the guest, and when it gives it up, out of it.

A Linux template is Ubuntu, made from Canonical's desktop or server ISO for Apple silicon: New
Template lists the supported LTS releases, each at its newest point release, downloads the one
chosen and checks it against Ubuntu's own checksum, then runs Ubuntu's installer unattended
— nothing to answer, about ten minutes — and sets up a GNOME desktop that signs in by itself
on Wayland, the guest agent, and
Rosetta, so x86_64 programs run — Unity's editor among them, which Rosetta alone cannot start —
with amd64 packages installable by apt beside the arm64 ones, unless the sheet's Rosetta checkbox
is turned off, which leaves all of it out.
The install itself needs no network: what the ISO lacks — 24.04.5's kernel, and Japanese input —
is fetched from Ubuntu's archive and checked as the last part of the ISO's download, so making a
template again needs no connection; if that part fails, the ISO is not kept either. The kernel is Ubuntu's for a virtual machine
(`linux-virtual`): the release's own rather than a later one, with its headers, updated by apt
with the rest, and without the firmware for real hardware. Nothing updates by itself — apt,
snaps, Software Updater and a new release all wait to be asked. It runs inside hukan like a
macOS machine and is saved and resumed the same way, with no limit on how many run at once; the
worktree is `/worktree`, and moves with the session. The agent's commands run in a login bash, and
its screenshots, clicks, typing and keys go through a GNOME Shell extension the agent puts in
place itself, which a running desktop picks up from its next sign-in; there is no accessibility
tree to read. Text with no key on the keyboard — Japanese, say — goes in through IBus, so it
reaches any window with an input method, on Xwayland too. A
Linux guest that reboots comes back up in the same running machine, and is told again what hukan
tells it each boot — this Mac's scale, its time zone, its keyboard.

New Template lists each release's server ISO beside its desktop. A template made from it installs
Ubuntu Server — about a third of the desktop's size on disk, with no GNOME — and the same agent,
shares and Rosetta; nobody signs in, and the account's own half of the agent starts at boot. Its
machines are given commands only: the agent's screen tools answer that there is no desktop, and
the sheet offers no GPU. Its kernel is fetched the same way, as the desktop's is.

On macOS 27 a Linux template can be made with a GPU (the sheet's GPU checkbox, “Run OpenGL and
Vulkan on this Mac's GPU”): its machines' OpenGL 4.6 core and Vulkan run on this Mac's GPU, and
their desktop is drawn by it — programs Rosetta runs included, so Unity's editor draws on it with
its default OpenGL. Such a machine suspends and resumes like any other. Each renders in a process
of its own, so several can run at once.

A Windows template can be made with a GPU too (“Run Vulkan and Direct3D on this Mac's GPU”): its
machines' Vulkan runs on this Mac's GPU, and so does Direct3D 8 to 11, through DXVK — a program the
person launches, or the agent runs, reaches it with no setup, arm64 and x64 alike. Windows' own
desktop still draws as it does without one. Such a machine suspends and resumes like any other,
programs drawing on the GPU included.

### Session lifetime

Nothing leaves the rail by age, and nothing is deleted from disk except by asking — Delete
Session removes the transcript that *is* the session, permanently. Claude sessions are discovered from
Claude Code's transcripts, and one that has yet to write a transcript from the live engine that
holds it, ordered by when you last instructed them, each row saying how long ago that was. *Archive* puts the ones
you are done with into a folded section at the foot of the repository's rows, whichever worktree
they were in. It stops the
agent, the way *Stop Session* does, and destroys nothing: the transcript stays exactly where it
was, *Unarchive* brings the row back, and the next message resumes it. The archive is Claude
Code's or Codex's own, so other clients that read it see the same sessions put away. Archiving
the session you have open moves to the row next to it. A session
that starts working or asks for you comes back out on its own, so nothing waiting on you is ever
hidden — and one you send a message to leaves the fold for good, since instructing a session is
deciding you are not done with it. Several rows can be selected at once, so a batch of finished attempts is one gesture. A
repository's rows leave when it is closed.

In Claude Code, `/clear` — or leaving plan mode with a cleared context — replaces the conversation, not the
session: the row keeps its place, tags and desk, the transcript starts over under a note saying
the context was cleared, and the next launch resumes the new conversation. The old one is kept,
and *Resume Previous Conversation* on the row's right-click goes back to it, the one left becoming
the previous one in turn. Deleting the row deletes the conversations it was cleared of too.

A Claude session is named by Claude Code from the first thing asked of it, and *Rename…* on the row's
right-click names it by hand. The sheet's *Suggest* asks Claude Code for a name drawn up from the
conversation so far — its opening and its latest few messages — to keep or edit. The name is
written into the conversation, so it is the one every list of it shows, `claude --resume`'s
included — which is also why it needs the session's engine running.

A session can carry tags — the ticket or the issue it is working on — so a row
says what it is for at a glance. Each is written `kind: value`, `JIRA: ABC-123` or `Issue: #42`; the
row shows the values under its title, wrapping onto further lines when there are many, in the
same order on every row — by kind, then by value — and the
kind picks each one's colour, the same colour for the same kind in every window and after every
relaunch. A tag can carry the address of what it names, and then clicking it opens that page on
the session's desk — ⌘-click sends it to the default browser, as a link in the transcript does.
The agent tags its own session when the work is tied to
one of those, and changes the tags as the work moves; *Edit Tags…* on the row's right-click does
the same by hand, the tags on one line with a comma between and an address written after a tag
as `<https://…>`. The rail's filter finds a session by
its tags as well as its title. They are the window's, kept with it across a relaunch, and nothing
outside hukan knows of them.

A pull request is bound to its session rather than tagged. After the agent opens one — or when you
name one — it binds it with `bind_pr`, the desktop app's tool of that name, and the row shows it as
`#42` in a pull request's colour; clicking it opens the pull request as a tag's address does. hukan
checks the URL locally before taking it: a GitHub pull request on github.com or a host `gh` is
signed in to, of the repository the checkout's `origin` names. `unbind_pr` takes one off and
`get_status` lists them. hukan does not ask GitHub anything, so it shows no pull request's state.

For Codex, *Copy Session ID* copies the native thread id once Codex has accepted a turn.
*Copy Transcript Path* is available when the CLI has reported a path. AppleScript and external
MCP clients keep using the stable hukan row id.

For Claude Code, the same right-click offers three ways to identify the session.
*Copy Transcript Path* gives the jsonl Claude Code is writing, *Copy Session ID* the id it is
writing under, and *Copy Agent Name* the name another Claude session sends it a message by. All
three answer for a session another process is holding — reading a row is not acting on it. The
path and the id answer for one that has yet to write anything too, since a conversation with no
file yet still has a name waiting for it; the agent name belongs to the running engine, so it is
there only while one is up. Claude Code uses the session's title as that name once it has one, and
a name made from the directory until then, so two sessions with one title share a name.

---

## Install

Homebrew:

```sh
brew tap tnayuki/hukan
brew install --cask hukan
```

The cask installs a prebuilt, ad-hoc-signed `Hukan.app` from the tagged GitHub Release and strips
the Gatekeeper quarantine so it launches. `brew upgrade` follows new versions. For Claude Code
sessions, hukan starts the Claude Code CLI (`claude`), so
[install that separately](https://docs.anthropic.com/en/docs/claude-code).
For Codex sessions, install Codex CLI separately and make `codex` available in the login shell.
After installing it, switch back to hukan to refresh the check. Use `/login` in the session
to sign in through the corresponding CLI.

**hukan says when a newer one has been released.** It reads the version out of the cask that
installs it — one HTTPS GET, hourly, sending nothing — and while that is ahead of the running
build the toolbar's trailing edge carries an arrow, with both version numbers in its tooltip.
Pressing it opens Terminal.app and runs the `brew upgrade`; nothing quits, and the terminal says
to restart hukan afterwards. **hukan ▸ Check for Updates** asks now rather than waiting out the
hour; the answer still lands in the toolbar and nowhere else. Claude Code is not watched the same
way, because it updates itself.

Building from source instead is one `xcodebuild`, with Zig installed for the guest agents (`brew
install zig`) — see [CLAUDE.md](CLAUDE.md).

---

## License

hukan is released under the [MIT License](LICENSE). The licenses of what it ships from others are in
[Resources/Licenses](Resources/Licenses), and inside the app at `Contents/Resources/Licenses`.
