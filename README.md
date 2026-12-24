# herdr-park

Park idle Claude Code and Codex sessions in [herdr](https://herdr.dev) without closing their tabs.

If you keep dozens of agent sessions open, most of them sit idle and each one holds
150–300 MB of memory plus its MCP servers. Parking a session stops its agent process
but keeps the tab where it is, marked `⏸`, with a screen that shows what the session
was doing. Unparking resumes the exact same session (`claude --resume <id>` /
`codex resume <id>`) in the same pane.

```
  ⏸  PARKED  checkout-fix  (claude)
     session  cb89b623-7030-4fce-9b1e-45ad75b2a371
     cwd      ~/src/shop
     since    2026-12-24 17:42
     note     waiting for the API review
     recap    Fixing the checkout rounding bug; tests pass locally, the PR is
              open and waits for the backend change.

  prefix+u resumes it here · prefix+U lists all parked
  Enter resume here · n note · q shell
```

## Features

- **Park / unpark in place** with one key. The tab keeps its position; its label gets a `⏸ ` prefix.
- **Frees resources**: the agent's whole process group is stopped (a parked pane is a shell plus a tiny
  status screen, ~7 MB).
- **Notes and recaps**: add your own note (`n`), and an automatic one- or two-sentence recap is written
  by Claude Haiku from the end of the transcript, in the session's language.
- **List of parked sessions** in a herdr popup; unpark from there, also when the pane is gone
  (opens a new tab in the saved workspace).
- **Survives restarts**: a parked pane has no agent, so herdr's session restore leaves it parked.
- **Agents can park themselves** (`park --self`), inside herdr or in a plain terminal.
- **Codex without a session id**: when the herdr integration did not report one, the id is found from the
  prompts on screen (matched against `~/.codex/history.jsonl`), then from the newest rollout for the cwd.

## Requirements

- herdr 0.9.5 or newer, macOS or Linux
- zsh, jq
- `claude` CLI for recaps (optional; set `PARK_RECAP=fallback` or `off` to skip it)
- herdr integrations for Claude/Codex (`herdr integration install claude|codex`) so session ids are reported

## Install

```sh
git clone https://github.com/tapoton/herdr-park ~/src/herdr-park
herdr plugin link ~/src/herdr-park

# CLI (optional)
ln -s ~/src/herdr-park/bin/park ~/.local/bin/park
ln -s park ~/.local/bin/parked
ln -s park ~/.local/bin/unpark
```

Add key bindings to `~/.config/herdr/config.toml`, then reload the config (`prefix+R`):

```toml
[[keys.command]]
key = "prefix+u"
type = "plugin_action"
command = "park.toggle"
description = "park / unpark focused pane"

[[keys.command]]
key = "prefix+shift+u"
type = "plugin_action"
command = "park.list"
description = "list parked sessions"
```

herdr's context menus cannot be extended by plugins yet, so keys (or the CLI) are the way in.

## Usage

| Where | Action |
|---|---|
| `prefix+u` on an agent pane | park it (refused while it is working or blocked) |
| `prefix+u` on a parked pane | resume the session there |
| PARKED screen | `Enter` resume · `n` edit note · `q` drop to the shell |
| `prefix+U` | popup: `<number>` resume · `n<number>` note · `d<number>` forget · Esc or `q` close |

CLI:

```sh
park <agent-name|pane-id> [note]          # park now (-f: even if working)
park --when-idle <agent-name|pane-id> [note]  # park once its current turn ends
park --self [note]                        # run by an agent to park itself
parked                                    # list
unpark <agent-name|pane-id>               # resume (in a plain terminal: right there)
park.zsh note <agent-name|pane-id> <text> # edit a note
```

`park --self` inside herdr waits for the agent's turn to end and parks its pane. In a plain terminal it
records the session, waits until the transcript is quiet, stops the agent and prints the name to use with
`unpark`, which then resumes the session in the current terminal.

### Teaching agents

Put something like this in your global `AGENTS.md` / `CLAUDE.md`:

```markdown
## Parking sessions
When the user asks to park a session, use the `park` CLI.
- Park yourself: `park --self '<one-line note: what this session does / where it stopped>'`.
  It returns at once; you are stopped after your current reply ends.
- Park another session: `park <agent-name|pane-id> '<note>'`, or
  `park --when-idle <agent-name|pane-id> '<note>'` to wait for its turn to end.
  Park only the sessions the user named.
- `parked` lists parked sessions; `unpark <name>` resumes one.
```

## Configuration

Optional, `~/.config/herdr-park/config` (zsh syntax):

```sh
PARK_STORE=~/.local/state/herdr-park/parked.tsv  # where parked sessions are kept (default shown)
PARK_RECAP_LANG=English     # recap language; default: the language of the session
PARK_RECAP=haiku            # haiku (default) | fallback (no model call) | off
PARK_HINT='prefix+u resumes it here · prefix+U lists all parked'  # hint on the PARKED screen
```

Background jobs (self-park, recaps) log to `park.log` next to the store.

## How it works

- Parking reads the agent from `herdr agent get` (kind, session id, cwd, pane, tab, workspace),
  appends a row to the store, sends `SIGTERM` (then `SIGKILL`) to the agent's foreground process group,
  waits for the shell prompt, renames the tab and starts the PARKED screen in the pane.
- Unparking stops the screen and runs `herdr agent start <name> --kind <kind> --pane <pane> -- --resume <id>`
  (`resume <id>` for Codex), then restores the tab label.
- Recaps run `claude -p --model haiku` on the last ~30 messages with user settings, hooks and
  session persistence disabled, so nothing touches the parked pane or your session list.

The store is a TSV file: `name kind session_id cwd workspace_id workspace_label parked_at note pane_id tab_id orig_label recap`.

## Limitations

- Only Claude Code and Codex.
- The agent is resumed with its session only; extra flags it was started with (for example
  `codex --add-dir …`) are not restored.
- After a herdr restart the PARKED screen is gone (the pane comes back as a shell); the `⏸` label stays and
  `prefix+u` still resumes it.

## License

MIT
