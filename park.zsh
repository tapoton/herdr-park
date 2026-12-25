#!/bin/zsh
# herdr-park: park / unpark Claude and Codex sessions in place.
#
#   park.zsh park [-f] [<agent-name>|<pane-id>] [note...]   stop agent, keep pane, mark tab
#   park.zsh park --when-idle [<agent-name>|<pane-id>] [note...]
#                                                           park once the agent finishes its turn
#                                                           (detached; default target = caller's pane:
#                                                           how an agent parks itself)
#   park.zsh park --self [note...]                           an agent parks itself: inside herdr = --when-idle
#                                                           on its pane; in a plain terminal = save the
#                                                           session and stop the agent after its turn
#   park.zsh note <agent-name|pane-id> [text...]            set the note of a parked session
#   park.zsh recap <pane-id>                                (re)generate the auto recap
#   park.zsh unpark [<agent-name>|<pane-id>]                resume in the same pane (or a new tab)
#   park.zsh toggle [<pane-id>]                             park if agent, unpark if parked
#   park.zsh list                                           print parked sessions
#   park.zsh forget <agent-name>                            drop a row without resuming
#   park.zsh picker                                         interactive list (herdr popup)
#   park.zsh banner <pane-id>                               print the parked banner (run inside the pane)
#
# Invoked as park / parked / unpark (symlinks) it keeps the old CLI:
#   park [-f] <name> [note]   parked   unpark <name>
#
# Store: ~/.local/state/herdr-park/parked.tsv (PARK_STORE), tab-separated:
#   name kind session_id cwd workspace_id workspace_label parked_at note pane_id tab_id orig_label recap
set -uo pipefail
zmodload zsh/datetime

# optional settings: PARK_STORE, PARK_RECAP_LANG, PARK_RECAP, PARK_HINT
CONFIG=${XDG_CONFIG_HOME:-$HOME/.config}/herdr-park/config
[[ -r $CONFIG ]] && source $CONFIG
STORE=${PARK_STORE:-${XDG_STATE_HOME:-$HOME/.local/state}/herdr-park/parked.tsv}
STORE=${~STORE}
MARK='⏸ '
SELF=${0:A}
HERDR=${HERDR_BIN_PATH:-herdr}
LOG=${STORE:h}/park.log   # output of detached jobs (self-park, recap)
mkdir -p ${STORE:h}; touch $STORE

# ---------- helpers ----------
die()    { print -u2 -- "park: $*"; exit 1 }
toast()  { "$HERDR" notification show "$1" ${2:+--body "$2"} >/dev/null 2>&1 || true }
fail()   { toast "park: $1"; die "$1" }      # visible in herdr and on stderr
h()      { "$HERDR" "$@" 2>/dev/null }
clean()  { print -rn -- "${1//$'\t'/ }" }    # no tabs inside a field

# pane id from argument, plugin context, or caller env
context_pane() {
  local p=${1:-}
  [[ -z $p && -n ${HERDR_PLUGIN_CONTEXT_JSON:-} ]] && p=$(print -r -- $HERDR_PLUGIN_CONTEXT_JSON | jq -r '.focused_pane_id // empty')
  [[ -z $p ]] && p=${HERDR_ACTIVE_PANE_ID:-${HERDR_PANE_ID:-}}
  print -r -- $p
}

# row lookup: prints the row; $1 = column number, $2 = value
row_by() { awk -F'\t' -v c=$1 -v v="$2" '$c == v' $STORE | tail -1 }
drop_row() {  # $1 = column, $2 = value
  awk -F'\t' -v c=$1 -v v="$2" '$c != v' $STORE > $STORE.tmp && mv $STORE.tmp $STORE
}

set_field() {  # $1 = key column, $2 = key value, $3 = column to set, $4 = value
  awk -F'\t' -v OFS='\t' -v k=$1 -v kv="$2" -v c=$3 -v v="$(clean "$4")" \
    '{ if ($k == kv) { for (i = NF + 1; i <= 12; i++) $i = ""; $c = v } print }' $STORE > $STORE.tmp && mv $STORE.tmp $STORE
}

pane_exists() { h pane get $1 >/dev/null }

# true when the pane's shell owns the foreground (no command running)
pane_shell_idle() {
  h pane process-info --pane $1 | jq -e '.result.process_info as $p
    | ($p.foreground_processes | length) > 0
      and all($p.foreground_processes[]; .pid == $p.shell_pid)' >/dev/null
}

# a claude/codex process holds the pane's foreground (herdr's agent state lags a bit)
pane_runs_agent() {
  h pane process-info --pane $1 | jq -e 'any(.result.process_info.foreground_processes[];
    (.argv0 | split("/") | last) as $a | $a == "claude" or $a == "codex")' >/dev/null
}

# herdr drops a stopped agent from the pane a moment later; wait for it (max ~5 s)
wait_agent_gone() {
  local i; for i in {1..20}; do h agent get $1 >/dev/null || return 0; sleep 0.25; done
  return 1
}

# foreground process group of the agent (not the shell's)
agent_pgid() {
  h pane process-info --pane $1 | jq -r '.result.process_info
    | select(.foreground_process_group_id != .shell_pid) | .foreground_process_group_id // empty'
}

# the PARKED screen (park.zsh screen) holds the foreground: stop it, wait for the prompt
stop_screen() {
  local pg=$(h pane process-info --pane $1 | jq -r '.result.process_info
    | select(any(.foreground_processes[]; .cmdline | test("park\\.zsh screen")))
    | .foreground_process_group_id // empty')
  [[ -n $pg ]] || return 0
  kill -TERM -$pg 2>/dev/null
  local i; for i in {1..20}; do pane_shell_idle $1 && break; sleep 0.25; done
}

# agent name: valid herdr name, unique among live agents
# herdr agent names: lowercase letter first, then [a-z0-9_-], 1-32 chars
valid_name() { [[ $1 =~ '^[a-z][a-z0-9_-]{0,31}$' ]] }

make_name() {
  setopt local_options extended_glob
  local base=${1:l} n i=2
  base=${base//[^a-z0-9_-]/-}; base=${base##[^a-z]#}; base=${base%%-#}
  [[ -z $base ]] && base=parked
  base=${base[1,28]}; n=$base
  local live=$(h agent list | jq -r '.result.agents[].name // empty')
  while print -r -- $live | grep -qx -- $n || awk -F'\t' -v n=$n '$1==n{f=1} END{exit !f}' $STORE; do
    n=${base}-$((i++))
  done
  print -r -- $n
}

# newest non-subagent Codex rollout whose session_meta cwd equals $1
codex_sid_for_cwd() {
  local f
  for f in $(grep -l "\"cwd\":\"$1\"" ~/.codex/sessions/*/*/*/rollout-*.jsonl 2>/dev/null | xargs ls -t 2>/dev/null); do
    if head -1 $f | jq -e --arg c "$1" '.payload.cwd == $c and ((.payload.source | type) != "object")' >/dev/null 2>&1; then
      print -- ${${f:t:r}[-36,-1]}; return 0
    fi
  done
  return 1
}

# Codex session id from the pane's own transcript: the user prompts shown as "› text"
# are matched against ~/.codex/history.jsonl, which records session_id per prompt.
codex_sid_from_screen() {
  local pane=$1 hist=~/.codex/history.jsonl line sid
  [[ -r $hist ]] || return 1
  local -a prompts
  prompts=("${(@f)$(h pane read $pane --source recent-unwrapped --lines 400 \
    | sed -n 's/^› \(.*[^ ]\) *$/\1/p' | tail -r)}")
  for line in $prompts; do
    [[ ${#line} -lt 4 ]] && continue
    sid=$(tail -5000 $hist | jq -r --arg l "$line" \
      'select(((.text // "") | split("\n")[0]) as $t | $t == $l or (($l | length) > 8 and ($t | startswith($l)))) | .session_id' 2>/dev/null | tail -1)
    [[ -n $sid ]] && { print -r -- $sid; return 0 }
  done
  return 1
}

workspace_label() { h workspace get $1 | jq -r '.result.workspace.label // empty' }
tab_label()       { h tab get $1 | jq -r '.result.tab.label // empty' }

# ---------- recap ----------
# last conversation turns of a session as plain text ("user: …" / "assistant: …")
transcript_tail() {
  local kind=$1 sid=$2 f
  if [[ $kind == claude ]]; then
    f=$(ls ~/.claude/projects/*/$sid.jsonl 2>/dev/null | head -1); [[ -r $f ]] || return 1
    jq -r 'select(.type == "user" or .type == "assistant") | select(.isMeta != true)
      | (.message.content | if type == "string" then . else ([.[]? | select(.type == "text") | .text] | join(" ")) end) as $t
      | select($t != "" and ($t | startswith("<") | not)) | "\(.type): \($t[0:700])"' $f | tail -30
  else
    f=$(ls ~/.codex/sessions/*/*/*/rollout-*$sid.jsonl 2>/dev/null | head -1); [[ -r $f ]] || return 1
    jq -r 'select(.type == "response_item" and .payload.type == "message" and (.payload.role == "user" or .payload.role == "assistant"))
      | ([.payload.content[]? | .text // empty] | join(" ")) as $t
      | select($t != "" and ($t | startswith("<") | not)) | "\(.payload.role): \($t[0:700])"' $f | tail -30
  fi
}

# cheap fallback: Claude's own latest away_summary / title, or Codex thread name
recap_fallback() {
  local kind=$1 sid=$2 f
  if [[ $kind == claude ]]; then
    f=$(ls ~/.claude/projects/*/$sid.jsonl 2>/dev/null | head -1); [[ -r $f ]] || return 1
    jq -r 'select(.type == "system" and .subtype == "away_summary") | .content' $f | tail -1
  else
    grep -h "\"$sid\"" ~/.codex/session_index.jsonl 2>/dev/null | tail -1 | jq -r '.thread_name // empty'
  fi
}

# write column 12 for the pane's row; Haiku summary of the transcript tail, else fallback
do_recap() {  # $1 = pane id, or `-n name`
  local k=9 key=$1; [[ $1 == -n ]] && { k=1; key=$2 }
  local row=$(row_by $k $key); [[ -n $row ]] || return 0
  local -a f=("${(@ps:\t:)row}")
  local kind=${f[2]} sid=${f[3]} text recap=
  text=$(transcript_tail $kind $sid)
  if [[ -n $text && ${PARK_RECAP:-haiku} != off && ${PARK_RECAP:-haiku} != fallback ]]; then
    local lang="in the language the user writes in"; [[ -n ${PARK_RECAP_LANG:-} ]] && lang="in $PARK_RECAP_LANG"
    recap=$(print -r -- "Below is the end of a coding-agent session. Write ${lang}, in at most two short sentences: what the session is working on and where it stopped (what is done, what is next or blocked). No preamble, no markdown.

$text" | env -u HERDR_PANE_ID -u HERDR_ENV -u HERDR_SOCKET_PATH -u HERDR_TAB_ID -u HERDR_WORKSPACE_ID \
      timeout 90 claude -p --setting-sources "" --model haiku --no-session-persistence --tools "" 2>/dev/null | tr '\n' ' ' | sed 's/  */ /g; s/^ //; s/ $//')
  fi
  [[ -n $recap || ${PARK_RECAP:-} == off ]] || recap=$(recap_fallback $kind $sid | tr '\n' ' ')
  [[ -n $recap ]] && set_field $k $key 12 "$recap"
}

# ---------- plain terminal (no herdr) ----------
# nearest ancestor process whose name is $1
ancestor_pid() {
  local p=$$ c
  while (( p > 1 )); do
    c=$(ps -o comm= -p $p 2>/dev/null); [[ ${c:t} == $1 ]] && { print $p; return 0 }
    p=$(ps -o ppid= -p $p 2>/dev/null | tr -d ' ')
  done
  return 1
}

park_plain_self() {
  local note=$(clean "$*") kind sid pid cwd=$PWD f
  if [[ -n ${CLAUDECODE:-} ]]; then
    kind=claude; sid=${CLAUDE_CODE_SESSION_ID:-}; pid=${CLAUDE_PID:-$(ancestor_pid claude)}
    f=$(ls ~/.claude/projects/*/$sid.jsonl 2>/dev/null | head -1)
  elif pid=$(ancestor_pid codex); then
    kind=codex; sid=${CODEX_THREAD_ID:-}
    cwd=$(lsof -a -p $pid -d cwd -Fn 2>/dev/null | sed -n 's/^n//p'); cwd=${cwd:-$PWD}
    [[ -n $sid ]] || sid=$(codex_sid_for_cwd $cwd) || sid=
    f=$(ls ~/.codex/sessions/*/*/*/rollout-*$sid.jsonl 2>/dev/null | head -1)
  else
    die "--self: not running inside claude or codex"
  fi
  [[ -n $sid && -n $pid ]] || die "--self: cannot find the session id / agent process"
  local name=$(make_name ${cwd:t})
  print -r -- "$name	$kind	$sid	$cwd		terminal	$(strftime '%F %H:%M' $EPOCHSECONDS)	$note				" >> $STORE
  # after the agent's turn ends (transcript quiet for 5 s): recap, then stop the agent
  nohup zsh -c '
    f=$1 pid=$2 self=$3 name=$4; zmodload zsh/stat zsh/datetime
    for i in {1..1800}; do
      sleep 1; [[ -n $f ]] || { (( i >= 8 )) && break; continue }
      (( EPOCHSECONDS - $(zstat +mtime $f) >= 5 && i >= 5 )) && break
    done
    zsh $self recap-name $name
    kill -TERM $pid 2>/dev/null' _ "$f" $pid $SELF $name >>$LOG 2>&1 &!
  print "parking $kind session $sid as '$name' after this turn; resume with: unpark $name"
}

# ---------- park ----------
do_park() {
  local force=0
  [[ ${1:-} == -f ]] && { force=1; shift }
  if [[ ${1:-} == --self ]]; then
    shift
    if [[ ${HERDR_ENV:-} == 1 && -n ${HERDR_PANE_ID:-} ]]; then do_park --when-idle $HERDR_PANE_ID "$@"
    else park_plain_self "$@"; fi
    return
  fi
  if [[ ${1:-} == --when-idle ]]; then
    shift
    local t=${1:-}; [[ -n $t ]] && shift || t=${HERDR_PANE_ID:-}
    [[ -n $t ]] || die "--when-idle: no target and not inside a herdr pane"
    h agent get $t >/dev/null || die "no agent '$t'"
    # detached: wait for the current turn to end, then park
    nohup zsh -c 'sleep 3; "$1" agent wait "$2" --until idle --until done --timeout 1800000 >/dev/null 2>&1; shift 2; exec zsh "$@"' \
      _ "$HERDR" $t $SELF park $t "$@" >>$LOG 2>&1 &!
    print "will park $t when its turn ends"
    return 0
  fi
  local target=$(context_pane ${1:-}); shift 2>/dev/null
  local note=$(clean "$*")
  [[ -n $target ]] || fail "no pane to park"

  local a=$(h agent get $target | jq '.result.agent // empty')
  [[ -n $a ]] || fail "no agent in $target"
  local kind=$(print -r -- $a | jq -r '.agent // empty')
  local sid=$(print -r -- $a | jq -r '.agent_session.value // empty')
  local cwd=$(print -r -- $a | jq -r '.cwd // empty')
  local pane=$(print -r -- $a | jq -r '.pane_id')
  local ws=$(print -r -- $a | jq -r '.workspace_id')
  local tab=$(print -r -- $a | jq -r '.tab_id')
  local st=$(print -r -- $a | jq -r '.agent_status')
  local name=$(print -r -- $a | jq -r '.name // empty')

  [[ $kind == claude || $kind == codex ]] || fail "$pane runs '$kind'; only claude/codex"
  pane_runs_agent $pane || fail "$pane: no running $kind process (already parked?)"
  if [[ $force == 0 && ( $st == working || $st == blocked ) ]]; then
    fail "${name:-$pane} is $st — not parked"
  fi
  if [[ -z $sid && $kind == codex ]]; then
    sid=$(codex_sid_from_screen $pane) || sid=$(codex_sid_for_cwd $cwd) || sid=
  fi
  [[ -n $sid ]] || fail "no session id for ${name:-$pane}; not parked"

  local tl=$(tab_label $tab)
  local orig=${tl#$MARK}
  # another pane of this tab already parked: keep its saved original label
  local sib=$(row_by 10 $tab); [[ -n $sib ]] && orig=$(print -r -- $sib | cut -f11)
  [[ -n $name ]] && valid_name $name || name=$(make_name "${cwd:t}-${name:-${orig:-$kind}}")
  drop_row 9 $pane   # stale row for this pane, if any

  local pg=$(agent_pgid $pane)
  [[ -n $pg ]] || fail "cannot find the agent process in $pane"
  print -r -- "$(clean $name)	$kind	$sid	$cwd	$ws	$(clean "$(workspace_label $ws)")	$(strftime '%F %H:%M' $EPOCHSECONDS)	$note	$pane	$tab	$(clean $orig)" >> $STORE

  kill -TERM -$pg 2>/dev/null
  local i
  for i in {1..40}; do pane_shell_idle $pane && break; sleep 0.25; done
  if ! pane_shell_idle $pane; then
    kill -KILL -$pg 2>/dev/null
    for i in {1..20}; do pane_shell_idle $pane && break; sleep 0.25; done
  fi
  pane_shell_idle $pane || fail "agent in $pane did not stop; row saved, tab not marked"
  wait_agent_gone $pane

  [[ $tl == $MARK* ]] || h tab rename $tab "$MARK$orig" >/dev/null
  h pane run $pane " clear; '$SELF' screen $pane" >/dev/null
  nohup zsh $SELF recap $pane >>$LOG 2>&1 &!
  print "parked $name ($kind $sid)"
  toast "⏸ parked $name" "$kind $sid"
}

# ---------- unpark ----------
# $1 = row; $2 = pane to resume in (may be empty => new tab)
resume_row() {
  local row=$1 pane=${2:-}
  local -a f=("${(@ps:\t:)row}")
  local name=${f[1]} kind=${f[2]} sid=${f[3]} cwd=${f[4]} wsl=${f[6]} rpane=${f[9]-} tab=${f[10]-} orig=${f[11]-}

  if [[ -z $pane ]]; then
    # pane is gone: new tab in the saved workspace (ids can change; prefer the label)
    local wsid=$(h workspace list | jq -r --arg l "$wsl" '.result.workspaces[] | select(.label==$l) | .workspace_id' | head -1)
    local -a args=(--cwd $cwd --label ${orig:-$name}); [[ -n ${PARK_NO_FOCUS:-} ]] && args+=(--no-focus) || args+=(--focus); [[ -n $wsid ]] && args+=(--workspace $wsid)
    pane=$(h tab create $args | jq -r '.result.root_pane.pane_id // empty')
    [[ -n $pane ]] || fail "could not create a tab for $name"
    tab=; local i; for i in {1..20}; do pane_shell_idle $pane && break; sleep 0.25; done
  else
    stop_screen $pane
    local i; for i in {1..20}; do pane_shell_idle $pane && break; sleep 0.25; done
    pane_shell_idle $pane || fail "$pane is busy (not at a shell prompt); not unparked"
    h pane run $pane " clear; cd ${(q)cwd}" >/dev/null; sleep 0.3
  fi

  # name taken by a live agent meanwhile? pick a free one
  wait_agent_gone $pane || h agent rename $pane --clear >/dev/null
  local rowname=$name
  # old rows may carry a name herdr rejects (e.g. a bare tab number)
  valid_name $name || name=$(make_name "${cwd:t}-$name")
  h agent get $name >/dev/null && name=$(make_name $name)
  local -a native; [[ $kind == claude ]] && native=(--resume $sid) || native=(resume $sid)
  local out
  out=$("$HERDR" agent start $name --kind $kind --pane $pane --timeout 60000 -- $native 2>&1)
  if [[ $? -ne 0 ]] && ! print -r -- $out | grep -q agent_not_ready; then
    fail "resume of $name failed: $(print -r -- $out | jq -r '.error.message // empty' 2>/dev/null)"
  fi

  if [[ -n $rpane ]]; then drop_row 9 $rpane; else drop_row 1 $rowname; fi
  # restore the tab label unless another pane of the tab is still parked
  if [[ -n $tab ]] && [[ -z $(row_by 10 $tab) ]] && pane_exists $pane; then
    [[ $(tab_label $tab) == $MARK* ]] && h tab rename $tab "${orig}" >/dev/null
  fi
  print "unparked $name in $pane"
  toast "▶ unparked $name" "$kind $sid"
}

# find the parked row for a pane: by pane id, else a row of the same tab whose pane is gone
row_for_pane() {
  local pane=$1 r=$(row_by 9 $1)
  if [[ -z $r ]]; then
    local tab=$(h pane get $pane | jq -r '.result.pane.tab_id // empty')
    [[ -n $tab ]] && r=$(awk -F'\t' -v t=$tab '$10==t' $STORE | while IFS= read -r x; do
      pane_exists "$(print -r -- $x | cut -f9)" || { print -r -- $x; break }; done)
  fi
  print -r -- $r
}

do_unpark() {
  local t=${1:-} row pane
  if [[ -n $t ]] && [[ $t != *:p* ]]; then          # agent name (CLI)
    row=$(row_by 1 $t); [[ -n $row ]] || fail "'$t' is not parked (see: parked)"
    if [[ ${HERDR_ENV:-} != 1 ]]; then               # plain terminal: resume right here
      local -a f=("${(@ps:\t:)row}")
      drop_row 1 $t
      # it was parked in a herdr tab: clear that tab's mark and PARKED screen
      if [[ -n ${f[9]-} ]] && pane_exists ${f[9]}; then
        stop_screen ${f[9]}
        [[ -z $(row_by 10 ${f[10]}) && $(tab_label ${f[10]}) == $MARK* ]] && h tab rename ${f[10]} "${f[11]-}" >/dev/null
      fi
      cd ${f[4]} || die "cwd ${f[4]} is gone"
      print "resuming ${f[2]} ${f[3]} in ${f[4]}"
      [[ ${f[2]} == claude ]] && exec claude --resume ${f[3]} || exec codex resume ${f[3]}
    fi
    pane=$(print -r -- $row | cut -f9)
    pane_exists $pane || pane=
    [[ -n $pane ]] && h tab focus "$(print -r -- $row | cut -f10)" >/dev/null
  else
    pane=$(context_pane $t); [[ -n $pane ]] || fail "no pane to unpark"
    row=$(row_for_pane $pane); [[ -n $row ]] || fail "nothing parked in $pane"
  fi
  resume_row "$row" "$pane"
}

do_toggle() {
  local pane=$(context_pane ${1:-})
  [[ -n $pane ]] || fail "no focused pane"
  if pane_runs_agent $pane; then do_park $pane
  elif [[ -n $(row_for_pane $pane) ]]; then do_unpark $pane
  else fail "no agent and nothing parked in this pane"
  fi
}

do_list() {
  [[ -s $STORE ]] || { print "nothing parked"; return 0 }
  awk -F'\t' '{printf "%-28s %-6s %-14s %s  %s\n", $1, $2, $6, $7, $8; if ($12 != "") printf "    %s\n", $12}' $STORE
}

do_banner() {
  local row=$(row_by 9 ${1:-}); [[ -n $row ]] || return 0
  local -a f=("${(@ps:\t:)row}")
  local name=${f[1]} kind=${f[2]} sid=${f[3]} cwd=${f[4]} at=${f[7]} note=${f[8]-} recap=${f[12]-}
  local w=$(( ${COLUMNS:-100} - 16 )); (( w < 40 )) && w=40
  print -P "\n  %B%F{yellow}⏸  PARKED%f%b  $name  ($kind)"
  print    "     session  $sid"
  print    "     cwd      $cwd"
  print    "     since    $at"
  [[ -n $note ]]  && print -P "     %Bnote%b     ${note//\%/%%}"
  if [[ -n $recap ]]; then
    print -r -- $recap | fold -s -w $w | sed '1s/^/     recap    /; 2,$s/^/              /'
  elif [[ ${PARK_RECAP:-} != off ]]; then
    print -P "     %F{8}recap    …%f"
  fi
  print -P "\n  %F{8}${PARK_HINT:-prefix+u resumes it here · prefix+U lists all parked}%f"
}

# foreground "PARKED" screen: Enter resumes here, q drops to the shell
do_screen() {
  local pane=$1 k
  trap 'exit 0' TERM
  while true; do
    clear; do_banner $pane
    printf '  \e[1mEnter\e[0m resume here · \e[1mn\e[0m note · \e[1mq\e[0m shell\n'
    # redraw every 3 s while the recap is still being written
    if [[ ${PARK_RECAP:-} != off && -z $(row_by 9 $pane | cut -f12) ]]; then read -sk1 -t 3 k || continue
    else read -sk1 k || exit 0; fi
    case $k in
      n|N)  local cur=$(row_by 9 $pane | cut -f8)
            printf '\n'; vared -p '  note> ' cur && set_field 9 $pane 8 "$cur" ;;
      $'\n'|$'\r') [[ -n $(row_by 9 $pane) ]] || exit 0
                   # resume needs the shell prompt back: run detached, after this exits
                   PARK_NO_FOCUS=1 nohup zsh $SELF unpark $pane >/dev/null 2>&1 &!
                   clear; print "resuming…"; exit 0 ;;
      q|Q)         exit 0 ;;
    esac
  done
}

# read one command line; Esc (alone) or Ctrl-C/Ctrl-D cancels (returns 1)
picker_read() {
  local c rest buf=
  printf '> '
  while true; do
    read -rsk1 c || return 1
    case $c in
      $'\e')
        rest=; while read -rsk1 -t 0.03 c; do rest+=$c; done
        [[ -z $rest ]] && { print; return 1; } ;;   # bare Esc: close; arrows etc. ignored
      $'\n'|$'\r') print; : ${(P)1::=$buf}; return 0 ;;
      $'\x7f'|$'\b') [[ -n $buf ]] && { buf=${buf[1,-2]}; printf '\b \b'; } ;;
      $'\x03'|$'\x04') print; return 1 ;;
      [[:print:]]) buf+=$c; printf '%s' $c ;;
    esac
  done
}

do_picker() {
  local -a rows; local i key row pane
  while true; do
    rows=("${(@f)$(<$STORE)}"); rows=(${rows:#})
    clear
    printf '\e[1m⏸  Parked sessions\e[0m  (%d)\n\n' ${#rows}
    if (( ${#rows} == 0 )); then print "  nothing parked  (any key closes)"; read -sk1 '?'; return 0; fi
    for i in {1..${#rows}}; do
      local -a f=("${(@ps:\t:)rows[i]}")
      local gone=; pane_exists ${f[9]:-x} || gone=$'  \e[90m(pane gone: new tab)\e[0m'
      printf '  \e[1m%2d\e[0m  %-28s %-6s %-14s %s%s\n' $i "${f[1]}" "${f[2]}" "${f[6]}" "${f[7]}" "$gone"
      [[ -n ${f[8]-} ]] && printf '        \e[1m%s\e[0m\n' "${f[8]}"
      [[ -n ${f[12]-} ]] && print -r -- "${f[12]}" | fold -s -w $(( ${COLUMNS:-100} - 10 )) | sed $'s/^/        \e[90m/; s/$/\e[0m/'
    done
    printf '\n  \e[90mnumber + Enter: unpark · n<number>: note · d<number>: forget · Esc/q: close\e[0m\n'
    picker_read key || return 0
    case $key in
      q|Q|'') return 0 ;;
      d<->)   i=${key#d}; (( i>=1 && i<=${#rows} )) && drop_row 1 "${rows[i]%%$'\t'*}" ;;
      n<->)   i=${key#n}; (( i>=1 && i<=${#rows} )) || continue
              local nm=${rows[i]%%$'\t'*} cur=$(row_by 1 ${rows[i]%%$'\t'*} | cut -f8)
              vared -p '  note> ' cur && set_field 1 $nm 8 "$cur" ;;
      <->)
        (( key>=1 && key<=${#rows} )) || continue
        row=${rows[key]}; pane=$(print -r -- $row | cut -f9)
        if pane_exists $pane; then h tab focus "$(print -r -- $row | cut -f10)" >/dev/null; else pane=; fi
        resume_row "$row" "$pane"; return 0 ;;
    esac
  done
}

# ---------- dispatch ----------
case ${0:t} in
  park)    sub=park; [[ $# -ge 1 ]] || die "usage: park [-f|--when-idle] <agent-name|pane-id> [note...]" ;;
  parked)  sub=list ;;
  unpark)  sub=unpark ;;
  *)       sub=${1:-}; shift 2>/dev/null ;;
esac
case $sub in
  park)   do_park "$@" ;;
  unpark) do_unpark "$@" ;;
  toggle) do_toggle "$@" ;;
  list)   do_list ;;
  forget) [[ -n ${1:-} ]] || die "usage: forget <name>"; drop_row 1 $1; print "forgot $1" ;;
  picker) do_picker ;;
  note)   [[ -n ${1:-} ]] || die "usage: note <name|pane-id> [text...]"
          k=1; [[ $1 == *:p* ]] && k=9
          [[ -n $(row_by $k $1) ]] || die "'$1' is not parked"
          set_field $k $1 8 "${*[2,-1]}"; print "note set" ;;
  recap)  do_recap "$@" ;;
  recap-name) do_recap -n "$@" ;;
  banner) do_banner "$@" ;;
  screen) do_screen "$@" ;;
  *) die "usage: park.zsh park|unpark|toggle|list|note|forget|picker|recap|banner" ;;
esac
