# Claude Code and Codex sessions

## Choosing a CLI

A session has one engine for its lifetime. New Session, older state, and creation requests
without an engine use Claude Code. The File menu offers New Codex Session and New Codex
Scratch Session. The repository menu can start either kind in a linked worktree. The rail's
plus button opens the agent choice when Codex is present and starts Claude Code directly
otherwise.

`CodexAvailability` probes `command -v codex` and `codex app-server --help` through an
interactive login shell, off the main thread. Launch and app activation refresh the answer.
The real launch checks the command again in the target checkout. The probe starts no
conversation and consults no account. A missing login has its own path through
`account/read` and `/login`. A configured provider can work without an OpenAI account.

The external `hukan_new_session` tool accepts `engine` with values `claude` and `codex`.
AppleScript exposes the same property on a session. It can be supplied at creation.
A request for an unavailable engine fails before making the session.

## Two durable identities

The row id is the key for hukan's notes, desk, selections, drafts and automation. It exists
before a CLI starts. Claude Code accepts that id when creating a conversation. Codex assigns
a separate `thread.id` upon opening one. Its `sessionId` can cover several threads. Copy
Session ID uses the native id for use with the CLI. Scripts can keep addressing the row by
the original hukan id.

A new Codex thread becomes resumable when Codex accepts its first turn. A fork already has
history. The per-repository note keeps a reference to that thread, its checkout, its
reported path and the title for the rail. A draft can have a checkout without a thread.
One reader per window pages through `thread/list` for the open checkout roots and
current account. An external thread appears once Codex indexes it, usually on the
first send. Interactive sources include `vscode`, which a daemon-backed terminal can report.
One-shot jobs, side chats, child agents and ephemeral threads are excluded. Archived threads are
a second list, since one answer never holds both, and their rows go under Archived.
The initial sort uses Codex's `recencyAt` when available and falls back to `updatedAt`.
Matching the native id preserves the row, selection, draft and notes of a local thread.
Enumerating Claude transcripts can neither prune a Codex reference nor retire a scratch
directory with such a reference.

Viewing a row reads `thread/turns/list` in pages without acquiring a writer. A server
returning `notLoaded` knows only its own loaded threads. Another process can hold the
writer. On macOS the reader checks the exclusive lock in `thread-writer-locks` with
`F_GETLK`, so a stale file after a crash does not keep a row disabled. While held the row
is read-only. The lock directory is a CLI implementation detail. The server's refusal on
resume remains authoritative.

File events in the CLI's reported home prompt a fresh query. The selected conversation
reads back through its last completed turn and replaces any unfinished tail. If the
anchor is gone it rebuilds the history. Other rows wait until selected.
The rail search and offline preview read visible message events from a known local
rollout with a matching thread id.
The offline reader also accepts completed `ImageView` events for [inline previews](transcript.md)
and successful plan and wrap-up calls. The title search and prompt history skip these events.
A fork can reference a prefix in another file. Full history and tool results require the
native API. hukan never writes the rollout or the Codex index.

For an unopened row the rail checks the thread header and reads at most the last 512 KiB
of the rollout. A successful wrap-up on the latest completed turn supplies its summary.
A new turn, interruption or rollback clears it. Opening the row replays plan changes and
wrap-ups in order. Following an outside writer replays the unfinished part from the last
completed turn, so two reads of one advance still move the task list just once.

## Clearing and rolling back

`/clear` starts a fresh conversation on the same row. Its previous thread id stays in
the note even if the window closes before the next send. *Roll Back* creates a native
fork through the preceding completed turn. Two inputs to one turn have no cut between
them. The original stays in place until the fork succeeds and releases its writer.
Neither operation changes files in the checkout.

*Resume Previous Conversation* swaps the current and most recent saved thread on that
row. The desk, tags and hukan id stay with it. A pending send, an active child or a
writer elsewhere prevents a switch. The next send acquires the new writer.

A confirmed Delete stops that
process, asks Codex to delete the current thread with its descendants and waits for
success before dropping the row, notes and any scratch files. Its desk takes no edit
from the confirmation until Codex answers, so nothing typed meanwhile goes with it
unasked. Previous threads outside
that tree remain in Codex and can appear on the rail again.

## Archiving

Archiving a row stops its process and then sends `thread/archive` through the window's reader, so
the thread is archived in Codex's other clients too. Codex refuses while any process holds the
thread's writer, so the request waits for the exit, or for the lock to go when the writer is
somebody else's. Until Codex has taken it the decision stays in the row's note and outranks the
list (`docs/model.md`). The note also remembers where Codex last had the thread, because rows are
restored from the notes before the first list arrives, and a thread whose checkout is gone is in
no list at all.

Codex neither resumes nor forks an archived thread (measured on 0.179.0). A start that is refused
asks for `thread/unarchive` and tries once more, which also covers a thread archived elsewhere a
moment earlier: a send is the archiving decided the other way. A fork, a side chat's included,
archives the thread it read again; the window does that, told and with it noted before the
thread is touched, since the fork's own process can be stopped halfway. The row stays
on that thread until the last fork reading it is through, or nobody would be left to put it back. Going back to a previous thread keeps the row where it is and
moves the new thread to match. Reading history and deleting work on an archived thread as it is.

## Running a thread

One `codex app-server` process per active row keeps stop and restart independent. Its
stdio protocol is JSON lines. Server request ids belong to a different space from client
ids. A string and a number with the same printed value are distinct. Turn notifications
and requests must belong to this thread and the current turn. Streaming text is finalized by
the completed item. Type-ahead waits locally for turn completion. Sending it now steers the
active turn by id. An interrupt holds the queue. A start notification and a successful
start reply both acknowledge delivery. A late reply cannot reopen an earlier turn. An
unconfirmed message returns to the queue for explicit review, as do queued messages
restored after a relaunch or left when the engine stops — the same rule as Claude Code's, since
the turn those lines were typed ahead of is gone on either engine. While a card is up, Send now
on a queued line drops the decision and opens the next turn with that line, as a line typed into
the composer does.

A [`!` line](composer.md) goes to `thread/shellCommand`, which runs it in the thread's shell
outside the sandbox — as Codex's own `!` does — and opens a turn of its own with no model call:
`turn/started`, a `commandExecution` item whose `source` is `userShell` (its `command` wrapped as
`/bin/zsh -lc '…'`, unquoted back for display), the output as deltas, then `turn/completed`. The
thread files it as a `<user_shell_command>` user message that `thread/read` does not return, so
the item is the one record of it; the rollout spells it `CommandExecution` with `source:
"user_shell"` and the shell's argv, which the local reads take too. Its turn checks off no plan
step, live or replayed. Like a report it never steers a running turn. Interrupting it
ends the turn, but Codex leaves the command's process running to its end (measured with
`sleep`, 0.178.0).

The composer offers workspace write access (the default), the same with auto-review, and a read-only sandbox. The
selection persists per session, applies on the next turn and follows a fork. It can be changed
mid-turn like the model and effort; host tools keep to the sandbox the running turn started with. All of them
use on-request approval, with the user as reviewer except under auto-review. Command,
file and additional permission requests go to cards. A command approval uses the server's
`reason` as the heading when present and keeps the literal command and requested access
visible below it. Grants cover only the requested permissions for this turn.
The card never selects a persistent policy amendment.
Unsupported requests and secret questions are refused.

**Auto-review hands the escalations to Codex's own reviewer** (`approvalsReviewer: auto_review`),
a second agent that approves or denies what would leave the sandbox. It is to Codex what the auto
mode is to Claude Code, and is chosen the same way: by the person, per session, never the default,
since it can let through what a person would not. An agent cannot name it — not for a session it
starts, nor for another through `set_session_permission_mode` — but a session started from one that
has it inherits it, as Claude Code's modes are inherited. A choice changed mid-turn counts there only
if it narrows: the running turn cannot hand on what it does not have yet. It covers only what Codex asks: hukan's own
consent cards, for the browser, machines and other sessions, stay the person's. It is sent with
every `turn/start`, which is what moves a thread in or out of it without a restart (measured,
0.179.0). A denial or a timeout is a line in the conversation with the reviewer's reason, which the
rollout read does not bring back; an approval adds nothing to the command it let run. Codex also sends each verdict as a
`guardianWarning`, approvals included, which is ignored as the same thing twice.

Each entry in the session's `model/list` carries its own reasoning levels. Window
restoration gives the header and `/effort` the same choices before the first send.
For a session on the Codex default, the last resolved model identifies which levels
to show. The next connection still lets Codex choose the model. An explicit model
in the session note takes precedence over the window's remembered default.

Codex keeps a turn's model and effort for the turns after it, so leaving them out after
an override would keep the override. Default is therefore sent by name on every turn:
the model and effort a new thread opened with when hukan named no model. A resumed or
forked thread reports what its last turn ran on, which may be an override, so there the
configuration as read from the checkout (`config/read`) says what Default is, and the
catalog's default for the thread's provider only when the configuration names no model —
the catalog's default need not be the configured one. A level the default model excludes resets to Default.

Older windows saved only the selected level. It remains visible alongside Default.
When `thread/list` identifies the selected thread's provider and the model is known,
the existing window reader can fill in the missing levels without resuming the thread.
The live session checks a saved override against its own roster before the first
turn. If the user switches models while resuming, the new selection wins. A level
the selected model excludes resets to Default. A failed read keeps the chosen level
and lets the turn proceed.

The context tooltip separates cached and uncached input, reasoning
and other output from the last request. The cumulative token count is shown separately.
The amount beside the gauge covers [usage in this conversation](#session-cost).

Subagent activity belongs to the parent row. Child notifications can update the child's
latest tool or finish the child. Only the parent can introduce a new child. The rail
stays busy while any child runs. The writer checks outstanding children after the parent
turn ends, since a separate reader cannot tell which children are still loaded.

On an idle live conversation, *Suggest* in the rename sheet asks for a model sample at
the last completed turn with `disableMcp` set. The title is offered for editing. This can
use model quota and adds no messages to the thread. `/compact` requests compaction on
the writer and waits for the corresponding turn.

## Temporary side chats

`/btw` and *Ask in Side Chat* open a temporary fork in a separate process. A selection
joins an open draft only if it comes from the same native thread. After a clear or
rollback, the old tab retains its own conversation.

The fork requests an ephemeral thread, a read-only sandbox without network access, no
approvals, no web search, no hooks, no plugins or apps and no child agents. Each configured
MCP server is disabled individually. Before sending a question, hukan verifies the fork
has no transcript path and checks every page of the server inventory. A failed check ends
the chat. Turns specify no execution environments. The host declines all tool and
approval requests, including calls inherited from the parent. Ask about the conversation
itself in this tab. File and browser work belongs in the main conversation.

## Host tools

New threads get hukan tools at `thread/start`. Resuming or forking keeps the tools the
original thread was created with. To use newly added tools, start a new session or use
`/clear` on an idle row. Tool names used for tags, pull requests and turn summaries
stay compatible with older conversations. The `hukan` namespace is sent directly
because the CLI can omit deferred tools when tool search is unavailable.

The same handlers validate calls from the two engines. A Codex caller can find, read,
search and manage only Codex sessions. A separate reader can page through another
thread without taking its writer. A side session or handoff the person asked for starts at
once, and one the agent proposes waits on their decision, as for Claude Code. A fork for a handoff stops before the caller's active turn. The brief
carries the outstanding work. The parent receives each report as a `peer_report` tool
result, or, for a note kept for the person's next message (`docs/model.md`), as an item
injected into the thread ahead of it. If the last native subagent outlives its turn, its exit releases any waiting
reports. Remote Control remains specific to Claude Code.

The turn's sandbox limits host actions even when a thread was created with broader
access. Browser and virtual machine tools use the existing consent cards and can return
screenshots. Calls waiting on a decision share a queue with native approval requests.
Claude Code's automatic approval preferences do not authorize a Codex session. A
decision expires if its target switches conversations or the caller loses write access.

## Moving a thread

Drag an idle, running session onto another repository's heading or use *Move To* to
choose a checkout. *Move to Scratch* uses the same operation. The writer sends
`thread/settings/update` with the current thread id and the destination `cwd`.
Codex selects the default environment for that directory. The thread id, rollout
path and history stay with the conversation.

The reply can arrive before the new directory takes effect. The row waits for
`thread/settings/updated` with the matching id and directory. If the notification
does not arrive, a metadata-only `thread/read` checks the directory. Input sent in
the meantime waits for confirmation. If the move fails, the input is held for review.
The destination window ignores discovery of the incoming id until the move finishes.
The same row keeps its desk and notes, and reads the destination's skills. Moving an
empty thread leaves it unpublished until Codex accepts the first turn.

## Session cost

The header uses the same token totals, per-model breakdown and cost calculation
for both engines. Both cost readers scan JSON lines in blocks so a long transcript
can be priced without loading it all into memory.
Claude Code records separate input and cache counts. Codex includes
cache reads and writes in input, and reasoning in output. Each decoder separates
the categories before pricing the response. A model change affects later responses.
The tooltip flags a partial estimate when some usage could not be priced, and a `~` before the
amount means the same on either engine: the total left out usage it could not price. That a
figure is an estimate rather than a bill is the tooltip's to say, since nearly every figure is
one; a mark on all of them would mark nothing.

A Claude Code session's figure is its whole spending, put on what caused it. A subagent writes
its conversation to a file of its own, and leaving it out read a subagent-heavy session as a
fraction of what it spent; web searches are billed per search on top of their tokens. No record
says what a tool result came to, so `CostLedger` reads it off the growth of the prompt from one
request to the next, shared out by length and, for an image, by its 28-pixel squares — within 1%
of the growth for an image read alone. A result is charged for every later request that carried
it, until a compaction or a rollback drops it, since that and not its arrival is what it costs: in
three long sessions tool results were 21–36% of the figure and images up to a quarter. Each
request's cost is split between what arrived in it and what it carried, so no share can outgrow
the request that paid it. What a call wrote is estimated from its length (2.4 UTF-8 bytes a
token, measured), because the thinking that shares the response's output count is not kept — and
it is carried too, a Write's file staying in the prompt as a Read's does. What the engine put in
the conversation — reminders, summaries, other sessions' messages — is kept apart from what the
person typed. Not counted, because nothing records it: the requests the engine makes inside
WebSearch and WebFetch. A share's `~` means what the total's does: it left out usage it could not
price.

### The next message's price

What a conversation has cost says nothing about whether to go on with it, so between turns the
header also prices the next message: the last request's prompt, at the cache price while the cache
lasts and at the write price after. Over 30 days of this user's transcripts, priced per model, 53%
of the spending was re-reading conversations, and 22% was writing them to the cache again after an
hour or more away — 635 times, at a median of 274K tokens. On the current models with the one-hour
cache that second price is forty times the first, which is why the countdown is in the label and not
only in the tooltip.

It is a floor: the person's words, the answer and the re-read each tool call makes are left out,
since none can be known beforehand. The lifetime is read off the last write (an hour or five
minutes, the engine's choice), and the clock runs from the record before the response, about when
the request went out. A cache belongs to one model, so picking another shows the uncached price at
once. Nothing is shown during a turn or while another process holds the session, after a compaction or a
rollback until a request has followed, when parts of the prompt were cached for different lifetimes
(one transcript in 506), or for Codex, whose rollout does not say how long its cache is kept.

### What the breakdown leaves out

The breakdown is Claude Code's alone. A Codex rollout records each response's token counts, not
the items that grew its prompt, and a thread's cost can come from Codex itself in dollars or
credits, which no breakdown of ours would add up to.

On a ChatGPT connection the writer requests `account/usage/read` for its thread
when a turn settles. A history reader can make the same request after delivering
the transcript. Only a matching `threadUsage` can supply a dollar amount. Native
USD takes precedence over the server's estimate. Credits have their own unit and
appear in the tooltip when available. The header falls back to credits when there
is no dollar figure. [Plan allowances and credit terms](https://learn.chatgpt.com/docs/pricing)
determine what the account pays.

With no dollar report, the estimate uses [standard OpenAI API token rates](https://developers.openai.com/api/docs/pricing)
and the default cache-write lifetime. It excludes tool fees and speed adjustments.
Live notifications and saved `token_count` records use the same calculation. Each
advance in cumulative usage counts the latest response once. A fork's inherited
tokens, including those of a temporary side chat, stay with the original thread.
The selected row scans its verified local rollout for model changes and usage.
Following an outside writer continues from the last complete line. Unopened rows
keep the bounded preview read.

## Plan usage

The title bar keeps Codex and Claude readings side by side. Each CLI supplies its own
numbers. Switching sessions leaves both visible and a late reply updates only its side.
When only one CLI reports a limit, only its logo and percentages appear.

For ChatGPT accounts the live server answers `account/rateLimits/read` with the thread
id and pushes `account/rateLimits/updated` notifications for the account. With no live
Codex session the window's reader asks for account limits without a thread id. A
standalone history reader can also make that request after delivering a conversation.
Reading usage sends no turn and acquires no writer. The CLI handles authentication.

Any live Claude Code session can answer `get_usage`. Otherwise a short-lived,
non-persistent CLI process answers the same control request with tools, hooks and MCP
servers disabled. Windows share that fallback for five minutes. No prompt is sent.

The percentage next to either logo is the account's weekly usage. The seven-day
window can occupy either Codex slot. Other windows keep their duration even when
shown alone. Claude reports its five-hour and weekly limits independently through
`limits` or the individual `five_hour` and `seven_day` fields. A missing window
stays hidden even if the plan name usually implies it. Each account has its own
toolbar item. Its logo and percentages share a tooltip and accessibility label
with that account's periods, remaining allowances, local reset dates and extra
pools. Refreshing one account leaves the other item's text and tooltip intact.
Long worktree names shorten in the middle to leave space for both accounts.
Hover over the name to read it in full.

The named pools take precedence over the compatibility copy. A partial notification
updates just the windows it carries, including when it arrives during an older read.
An account change invalidates outstanding reads. These account notifications have no
thread id and are handled separately from turn events.

## Asking the other agent

The person can quote selected text or the last answer in a new or existing conversation
in the same checkout. The quoted text and source id are appended to the destination's
draft. A session with an unanswered decision cannot receive a quote. The user can inspect,
edit and send it and quote the reply back. Neither direction copies a transcript, carries
over permissions, creates a parent relationship or schedules another reply. The checkout
is shared, including saved changes. The agent-facing session tools stay within one engine.

## Verification

`CodexTests` includes a scripted stdio peer, mixed session and scratch restoration,
availability, queue, approval and two-way draft checks. To exercise a local Codex CLI as
well, set `TEST_RUNNER_HUKAN_TEST_CODEX` to the absolute path of its executable for the
test run. The smoke test gives it a temporary home and a loopback Responses fixture.
It exercises tag, task, usage and wrap-up calls, an isolated side chat, two sandbox
settings, stop, resume, reading the saved thread and forking through the first turn.
It moves the thread, runs `/bin/pwd` on the next turn, compacts the conversation and
checks the index, working directory and workspace roots on a fresh server. It checks
both a failed rollback and a successful one followed by a swap back.
A second process discovers the active thread and checkout skills, reads updates across
a restart and checks when the writer releases it.
