# herdr-park design notes

## Why
People who run many Claude Code / Codex sessions in herdr leave most of them idle. Each idle agent
keeps 150–300 MB and its MCP servers. Closing the tab loses its place and the context of what it was
doing. Parking stops the agent but keeps the tab, marked, with enough information to resume it.

## Goals
- Park / unpark the focused pane with one key, in place.
- Mark parked tabs (`⏸ ` label prefix) and show a PARKED screen with note and recap.
- Save resume info: kind, session id, cwd, workspace, pane, tab, original label.
- List parked sessions in a popup; unpark from there even when the pane is gone.
- Survive herdr restarts.
- Let agents park themselves or other sessions, inside herdr or in a plain terminal.

## Non-goals
- Context-menu entries: herdr 0.9.5 menus are hard-coded; the manifest `contexts` field is not used by the UI.
- Agents other than Claude Code and Codex.

## Anti-goals
- Touching sessions the user did not ask to park; parking a working or blocked agent without `-f`.
- Closing panes.

## Approaches considered
1. Plugin actions + key bindings calling one zsh script (chosen): small, uses only the herdr CLI.
2. Close the pane and reopen a tab on unpark: loses the tab position.
3. A long-running plugin pane / socket daemon: more moving parts, no gain.

## Decisions and findings
- Stop = `SIGTERM` to the agent's foreground process group (Claude has children such as `caffeinate`),
  `SIGKILL` after 10 s. herdr keeps a stopped agent on the pane for about a second, so toggle decides by the
  real foreground process and park waits for herdr to release the agent.
- Codex session id: herdr's `agent_session` when reported; otherwise the prompts on screen (`› text`)
  matched against `~/.codex/history.jsonl`; otherwise the newest non-subagent rollout for the cwd.
  The Codex TUI talks to a shared app-server daemon that writes the rollouts, so the pane process
  does not hold the rollout open and `lsof` cannot find it.
- Recap: detached `claude -p --model haiku --setting-sources "" --no-session-persistence --tools ""`
  with `HERDR_*` unset, so no hook reports a session for the parked pane. Fallback: Claude's latest
  `away_summary` entry or Codex's `thread_name` from `session_index.jsonl`.
- PARKED screen runs in the pane's foreground; Enter launches a detached unpark that waits for the
  shell prompt. Unpark from a key or the CLI stops the screen first.
- `--self` in a plain terminal: no pane to keep, so the row has no pane; a detached job waits until the
  transcript has been quiet for 5 s, writes the recap, and stops the agent (`CLAUDE_PID`, or the nearest
  `codex` ancestor). `unpark <name>` outside herdr execs the resume in the current terminal.
- Tests must not move herdr focus (`--no-focus`, explicit pane ids): a focused test tab receives the
  user's keystrokes.
