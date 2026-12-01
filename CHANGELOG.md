# Changelog

## Unreleased

- A session Claude Code still runs in the background is reattached with `claude attach <id>`
  instead of being reopened with `claude --resume <id>`, which does not reach it and only says
  that it runs in the background. Closing the terminal of a background session, or every
  terminal, leaves the session running, so this is the usual state after closing everything to
  restart. The script asks Claude Code for its running sessions (`claude agents --json`): the
  background ones are listed with a `background, reattach` badge, the interactive ones and the
  background ones with a `claude attach` console open count as already open. The forwarded
  `claude` flags are not passed to `claude attach`. Without the command, as before.
- A transcript left behind by a fork is no longer offered. Moving a session into the background
  continues it under a new id (`--fork-session`), in a new transcript that starts by repeating the
  old one's messages with their original uuids. The old transcript still held those prompts,
  so it was offered too, with the same title, and reopening it brought back the conversation as
  it stood before the fork. A transcript whose last typed prompt reappears in another one that
  goes past it is now left out, on a `Left behind by a fork` line; when nothing was typed after the
  fork, the copy Claude Code still runs wins, failing that the one created later. A branch worked
  on after the fork has prompts of its own and is still offered.

- The grouping and order confirmed on the arrangement screen are remembered in
  `recover-sessions-options.json` (next to the transcripts) and become the starting point of the
  next run, `-DryRun` and `-NoPrompt` included, instead of `single`/`oldest`. `-Grouping` and
  `-Order` on the command line still win for that run, and are remembered only if confirmed on
  the screen. Cancelling with `esc` changes nothing; deleting the file restores the defaults.
- Prompts sent by `claude -p` or the Agent SDK (transcript entries whose `entrypoint` is
  `sdk-cli`, `sdk-ts`, ...) no longer count as typed. Before, every scripted run was offered for
  reopening: it had to be closed by hand with `/done`, or it was skipped with a "working directory
  is gone" warning once its scratch folder was deleted. A session started that way and later
  worked on interactively still counts, from the prompts typed in it.

## 3.3.0

- New `/done` command (`commands/done.md`, installed into your personal Claude Code
  configuration by `install.ps1`). A session whose last human turn is `/done` counts as
  concluded: the picker lists it unticked and marked `closed`, and `-All`/`-DryRun` leave it out
  and name it on a `Closed with /done, left alone:` line. `-Include` still reopens it. A new
  prompt typed in the session afterwards makes it recoverable again. Nothing is stored outside
  the transcript, and closed sessions are kept out of `recover-sessions-deselected.json`.
- A request typed as the arguments of a command (`/plan <request>`, or a custom command or
  skill given arguments) now counts as a prompt. Before, it was dropped along with the command
  tags around it, so a session started that way showed a later prompt as its opening, or, if it
  held nothing else, was not offered at all. Built-in housekeeping commands such as
  `/plugin enable …` or `/model …` still do not count.

## 3.2.1

- The picker labelled every session with the title Claude Code generates for it, ignoring the one
  set with `/rename`. A custom title now wins whenever the transcript carries one. Recency could
  not decide this: Claude Code keeps refreshing its own generated title after a rename, so the
  newer of the two entries is always the one you did not choose.

## 3.2.0

- The picker lists sessions newest-first instead of oldest-first. Launch order is unaffected —
  it is still decided separately by `-Order` (`oldest` by default, so the most recent session
  ends up the active tab).
- Fixed a nested-subagent leak: a subagent spawned from a workflow keeps its transcript under
  `subagents/workflows/<wf-id>/`, so its immediate parent folder is never literally named
  `subagents` and it slipped past the old filter. The check now looks for `subagents` anywhere
  in the path.
- The picker recomputed every session's word-wrapped detail height on every arrow key, which
  made long lists visibly slow to scroll. That scan now only reruns when the console is resized.
- Redraws (picker, conversation reader, grouping/order screen) used to clear the screen and then
  print each line as its own write, which flickered visibly on Windows Terminal. A frame is now
  built in memory and flushed in a single write instead.

## 3.1.0

- The picker remembers what you untick. Confirming a selection with sessions left unticked
  records them in `recover-sessions-deselected.json` (next to the transcripts), and any of them
  reappearing in a later run starts unticked again instead of asking a second time. Ticking one
  back on forgets it. Cancelling with `esc` does not count as a decision. Entries for sessions
  whose transcript no longer exists are pruned automatically on read.
- The picker and the conversation reader now redraw on their own when the terminal window is
  resized, instead of waiting for the next keystroke.
- The picker's session list colours the working directory and the title differently, and drops
  the title to its own row when it does not fit next to the folder instead of truncating it away.

## 3.0.0

- Choosing is now the default: running the script shows the session list instead of reopening
  everything. A recovery brings back a whole afternoon of work, which is worth a look first.
- `-All` reopens without the list, taking over what the absence of `-Pick` used to mean.
  `-Include` implies it — naming the sessions is already a choice.
- `-Pick` is still accepted and does nothing. It is declared rather than dropped so that typing
  it out of habit does not sweep it into the forwarded arguments and hand it to `claude`.

## 2.0.0

- Dropped the Claude Code plugin: the `.claude-plugin` manifests, the `/recover-sessions` slash
  command and the installers are gone, and the project is the PowerShell script alone.

  The command added nothing. All it could do was launch the same script in a terminal tab, which
  you can do yourself — and in the situation this exists for, the machine has just rebooted and
  Claude Code is not running either. A profile function does the job better, and the README shows
  one.

  The script still knows it may be started from inside Claude Code and still handles that: the
  inherited environment, the self-exclusion, and handing the picker a real console.

## 1.1.0

- `/recover-sessions` now shows the picker instead of deciding for you. A tool call has no
  keyboard, and the command used to work around that by skipping the interactive half entirely —
  so the slash command, the way most people run this, silently reopened whatever it judged best.
  `-Pick` under a redirected stdin now opens a terminal tab and puts the list there, carrying the
  original arguments and excluding the session it was launched from.

## 1.0.0

First release.

- `/recover-sessions [days]` reopens the Claude Code sessions worked on in the last N days, one
  Windows Terminal tab each.
- Sessions are selected by human message timestamps rather than file modification time, so a
  previous recovery does not pollute the next one.
- Per-session working directory resolved from the transcript, matching how `claude --resume`
  looks an id up.
- Already-open sessions and the invoking session are skipped, making repeat runs safe.
- Inherited `NO_COLOR` / `CLAUDECODE` / `CLAUDE_CODE_*` cleared before spawning tabs, so
  recovered sessions keep their UI colours and do not think they are nested.
- Falls back to separate console windows when Windows Terminal is absent.
- Called with no arguments, prints usage and examples instead of guessing how far back to go.
- Before opening anything, an interactive screen asks how to arrange the tabs: `-Grouping`
  spreads them over one window, one per working directory, or one per session, and `-Order`
  sets the launch order within a window. Both are parameters too; `-NoPrompt` skips the screen,
  as does having no console to ask on.
- `v` in the picker opens the highlighted conversation in a scrollable reader — messages only,
  no tool calls — so a session can be identified before deciding to reopen it. Keystrokes made
  while a transcript loads are discarded, leaving the picker requires confirmation, and an
  unreadable transcript reports itself instead of taking the picker down.
- Listings show the session's Claude Code title next to its working directory, and its opening
  prompt wrapped over up to ten lines (`-SampleLines`) instead of cut at the first.
- `-Pick` opens an interactive list — arrows, space to toggle, enter to reopen — for choosing a
  subset. `-Include` does the same non-interactively, for when the script is driven by a tool
  rather than typed at a prompt.
- Unrecognised arguments are forwarded verbatim to every `claude` invocation, so
  `/recover-sessions 3 --dangerously-skip-permissions` or `--model opus` work as typed. Nothing
  is added to the command line on your behalf.
