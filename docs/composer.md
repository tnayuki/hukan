# The composer

Settled decisions, moved out of CLAUDE.md so it stays loadable. Each bullet is a decision
and the reasoning behind it; read the file before changing the area it covers.

- **A `/` at the head of the Claude Code composer completes the engine's list.** Its built-ins
  and every skill and user command it found arrive together in the startup reply, undistinguished
  — which is exactly what a completion list wants, since the person typing `/` is not asking
  where a command came from. So there is no table of commands here and no directory to scan, and
  a skill added on disk is offered the moment an engine has restarted. Typing filters, Return or
  Tab takes the row, Escape puts it away — each of those already means something in the composer,
  so the list only borrows them while it is open, and Escape reaches it before it reaches the
  turn it would otherwise interrupt. A slash command is the whole message or it is nothing: the
  name runs to the first space, after which what is being typed is the argument and the list has
  nothing left to say, and a `/` anywhere but the first character is a path. **One Claude Code list per
  window, never saved.**
  The Claude Code sessions share an install, so the first Claude Code engine
  up answers for the rest — which is what makes a `/` typed into a session that has never started
  complete anything at all — while a list read at launch would be a stale answer for as long as
  the window lived, and offering a skill that has since been removed is worse than offering
  nothing. **The startup reply is not the whole list, though.** A mod registers its commands from
  `session.start`, after initialize has answered, and a skill can turn up as the agent works in a
  subdirectory; both reach hukan as the engine's `commands_changed` push, the full list, which
  replaces the old one, as the engine tells a client to. Reading the reply alone left every mod's
  commands out. So a session that has not started takes each newer list the window hears, not
  only the first, while a session whose own engine has answered keeps that answer.
  `/login` and `/logout` are the exception hukan supplies itself: the engine lists only
  commands it would run, and those two it hands back to be run in a terminal, so the one command
  a signed-out session needs is the one its engine could never have named. `/btw` is the third,
  for the opposite reason: `-p` does not run it (sent as a message it comes back as a synthetic
  reply), and what it opens is the window's — a side chat (`docs/desk.md`). Unlike those two it
  is read by the composer and not by the session's `send`: a line that reaches a session any
  other way — a script, an outside client, another session's brief — is a message to the
  conversation, and an outside client decides nothing about the window.
- **Codex commands and skills.** The terminal client handles its own commands. The composer
  lists actions hukan implements for the current row. A local action runs after the field
  is cleared so switching conversations preserves both drafts. `/btw` opens a temporary
  [side chat](codex.md#temporary-side-chats), `/compact` compacts an idle live thread and
  `/clear` keeps its previous conversation [on the same row](codex.md#clearing-and-rolling-back).
  A leading `/` also finds
  enabled skills from `skills/list` for this checkout. A leading `$` limits the list to
  skills. Taking a skill inserts `$name ` and sending it includes its native name and path.
  `skills/changed` drops the cache and refreshes the visible checkout.
- **What has already been asked completes too, and the bridge is the reading.** The composer is
  ASCII when the input method is off and the prompts typed here are Japanese — 97% of 13,000
  sends — so the two are joined by how a prompt *reads* rather than by its characters: `kentou`
  finds 検討して. That is macOS's own Japanese tokenizer answering, a morphological reading and
  not a transliteration, which is why this is possible at all — no character rule can choose 検討's
  reading. One spelling is settled on for both sides, so which of the several ways a reading and a
  keyboard each write it hardly matters: a long vowel spelt out or written with a macron, the small
  tsu against a doubled consonant, Hepburn against the kunrei-style an IME takes just as happily.
  What the reading cannot do is disambiguate — 日本語 comes back `nippongo` — and it reads an
  initialism aloud, so `PRを作って` is `pīāru…` and the `PR` a person would type survives only in
  the text. **So the text is matched beside the reading**, which is also what leaves an ASCII word
  in a Japanese sentence findable as itself.
  **It shares the slash list's panel and its keys**, because it is one act: the field is completing
  what the whole message will be, and where the candidate came from is not a distinction the person
  completing it is making. **What it does not share is the selection, and that is the difference
  between a list asked for and a list offered.** A slash list is reached for — `/` is typed, and
  while it stands there Return can mean nothing but "take a row" — so it opens on its best match
  and Return is a keystroke saved. A reading's list opens by itself over ordinary text, where
  Return already means send, so it opens on no row at all: the ASCII messages sent as they stand
  are acknowledgements — `yes` 248 sends, `ok` 111, `dou` 33 — and every one of them is also a
  query that opens this list, so a row selected before anything was aimed at it turns the sends
  this composer makes most into a prompt nobody chose. Sharing Return was tried and that is the
  cost it carried: those sends went Esc then Return, which is a list standing in front of the
  message rather than beside it. What enters it is an arrow — up, since the list reads bottom-up,
  so the best match is one key away — or Tab, which takes the best row outright and is where the
  keystroke Return gave back is kept: Tab has no other meaning while a list is open, and Return
  now has one. A digit or a single letter is still kept out, by the two-character floor and by
  there having to be a letter at all, since a query that matches most of the history answers
  nothing whether it is selected or not.
  **The list reads bottom-up, best nearest the field.** The panel stands over the transcript
  because the composer is at the foot of the column, so a ranking that starts at the top puts the
  best answer as far from the caret as the list is long. The slash list turned round with it: one
  panel, one order, and the arrows then read as they look. With nothing selected the walk starts
  from the field itself, which sits below the bottom row — up enters at the best match, down wraps
  round to the far end.
  **The store is the transcripts**, the same stance as git and the session list — nothing is
  written and there is no cache, a cache being a second copy of another tool's master data.
  `~/.claude/history.jsonl` looks like the source and is not: the CLI writes it from its
  interactive REPL only, so it holds 131 lines against those 13,000 sends. The scope is the
  repository's worktrees, git's set: a worktree git stops listing takes its sessions off the rail,
  so its prompts leave with them. Known Codex rollouts contribute visible user messages from
  their own checkout ([Codex sessions](codex.md)). Read once per repository per window on a
  background queue, with
  what is sent afterwards appended, since the one prompt a snapshot could never offer is the one
  typed a minute ago. **The scan is Foundation's rather than a byte loop**, which is not a style
  choice: the same loop written in Swift costs 236ms optimised and 36.6 *seconds* unoptimised over
  one repository's 268MB, so the Debug build spent a minute on what a release spent a quarter
  second on. Handing the newline and the key to Foundation costs 430ms in either build.
  **What it does not buy is keystrokes**, and that was measured too: only 7% of the prompts here
  were ever typed twice, and the ones that repeat — `どう`, `続けて`, `yes` — are far too short to
  be worth completing. What is long enough to complete was typed once. So it is for recalling how
  something was asked, not for typing it again faster, and it is scoped and shaped accordingly.
- **A line that starts with `!` runs a command, on either engine, and the engine is told what it
  printed.** Claude Code tells the person to type `! <command>` — its system prompt and its own
  tool results say so, for a login or anything its sandbox refused — and the terminal UI runs the
  command itself and files it in the conversation, where the model reads it with the next message.
  That last part is what a terminal tab cannot do and why this is here at all. `-p` has no such
  mode: a `!` line sent over it is a message, and the model answers it by running the command
  through its own Bash, past the permission gate. **So for Claude Code hukan runs the command**
  (`UserShell`: the login shell `-ilc`, as the engine is started, so the PATH is the terminal's;
  in the directory the engine is working in, which is not always the one its transcript is filed
  under; stdin closed, since nothing could answer it; each stream capped at 30,000 characters
  for the model, as the terminal UI caps it, and only that much held while it runs; over when
  the shell exits, not when a process it left in the background lets go of the pipes) **and
  files it in bash mode's tags**: `<bash-input>` and `<bash-stdout>…<bash-stderr>`, plus
  `<bash-exit-code>` on a failure, as two blocks of one message with `shouldQuery: false`, which
  the engine appends without calling a model. One message, not the terminal UI's two, because
  the engine folds messages written back to back into one and answers it once — two left an
  answer owed forever and the session busy. That answer, an `init` and an empty `result` of no
  turn, is swallowed rather than read as a turn, and nothing else is written until it has come:
  a send right behind it would be folded in too. The record is written once no turn of the
  engine's own is open (a subagent's report can open one under the command), carries a uuid of
  hukan's so the next message forks after it, and dies with the engine — a stop, a restart or
  quitting hukan kills the command's process group and ignores its end, and a command still
  queued is held rather than run after the stop. A stopped command is filed as one, with a
  failing status and a line saying the person stopped it, so a cut-off build does not read as
  one that passed. It waits for a folder change in flight, Send now or not, since it runs where the engine is
  going, and is held if the change fails. While it runs or is being filed, the conversation
  cannot be rolled back under it. Its output is drawn as it prints, on either engine — a login
  that prints a code and waits must be readable before it ends. The transcript reads either shape back as one command
  with its output, the output found as the latest command's without one, since the engine's
  attachment records can come between the terminal UI's two messages. In a transcript being
  followed whose two messages land in separate reads, the command keeps "No output" until it is
  read again. Codex has its own (`thread/shellCommand`, [Codex sessions](codex.md)),
  and its model is never told about `!`, which is only a tip its terminal UI shows people; it is
  offered there for the same reason it is here, the output reaching the next turn. The command
  is drawn in the person's tint behind the `!` that ran it, and its output open under it rather
  than folded as an agent's command is, since reading it is why it was run — at most 200 lines,
  the rest counted. **Only the composer runs one.** The command runs with the person's whole
  authority, outside any sandbox, so a line arriving any other way — a script's `send`, an outside
  client, another session's brief, Remote Control — is a message whatever it starts with; that is
  `/btw`'s rule for the same reason. A side chat runs nothing, and a `!` line with a file attached
  is a message. Mid-turn it waits in the queue like type-ahead and runs when the turn ends; it
  cannot ride into the engine's own queue as a message does, so Send now on it cuts the turn. The
  other way round, Send now on a message while a command runs waits for it to end: there is no
  agent turn to join, and handed over at once the message would open one under the command,
  ahead of the command's record, or steer the command's Codex turn.
  A queued one does not survive a relaunch as a command: restored lines are text. Its run is a
  turn to the rail and the stop button — the session is busy — but not to the session's reports:
  no answer, no plan step checked off, nothing told to the session above a side session, and the
  owner of the last model turn stays its owner. A report waiting for the session to settle goes
  once it ends.
