# shellcheck shell=bash
# fleet fly: the lead runs in the pilot's own terminal, with a budget for the flight.
# A flight's files are in $RT/gate/<prd>/: limits.json, fuel, starts, meter/, told/, settings.json.

gate_dir() { echo "$RT/gate/$1"; }

# A terminal lane is this process: same pid, same start time, so a reused pid never counts.
_started_at() { ps -o lstart= -p "$1" 2>/dev/null | tr -s ' ' | sed 's/^ //; s/ $//'; }
terminal_lane() { [ "$(roster_get "$1" mode)" = terminal ]; }
terminal_alive() { # lane name
  local pid; pid="$(roster_get "$1" pid)"
  [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null && [ "$(_started_at "$pid")" = "$(roster_get "$1" pid_start)" ]
}

# A closed terminal is the pilot's choice, not a crash: the lane lands, and nothing respawns it.
sync_terminals() {
  local name
  for name in $(roster_lanes_in lane "starting,running,landing"); do
    terminal_lane "$name" || continue
    terminal_alive "$name" && continue
    roster_set "$name" state=landed hold=pilot mode=null pid=null pid_start=null
    decide "landed $name (its terminal closed)"
  done
}

_whole() { # value name
  case "$1" in ''|*[!0-9]*) die "$2 must be a whole number, and it is '$1'" ;; esac
}

cmd_fly() {
  local prd="" model="${MODEL_LEAD:-}" name id live wt g sid k
  while [ $# -gt 0 ]; do case "$1" in
    --model) model="${2:-}"; [ $# -gt 1 ] && shift ;; -*) die "fly: unknown option $1" ;; *) prd="$1" ;; esac; shift; done
  [ -n "$prd" ] || die "usage: fleet fly <prd> [--model m]"
  case "$prd" in */*|.*) die "not a prd id: $prd" ;; esac
  command -v claude >/dev/null 2>&1 || die "fleet fly needs Claude Code (claude) on your PATH"
  lane_enlisted "$prd" || die "no enlisted lane '$prd'. Run 'fleet enlist <prd.md> --files <glob>' first"
  validate_lane "$prd" >&2 || die "the PRD for $prd is not ready to fly"
  assert_instance_repo
  case "$BUDGET_MODE" in warn|stop) ;; *) die "BUDGET_MODE must be warn or stop, and it is '$BUDGET_MODE'" ;; esac
  for k in LANE_TOKEN_BUDGET WORKER_TOKEN_BUDGET WORKERS_PER_BRIEF WORKERS_AT_ONCE CONTEXT_WARN_AT; do
    eval "_whole \"\${$k:-0}\" $k"
  done
  name="$(lane_name "$prd")"; sync_terminals
  terminal_lane "$name" && die "$name is already flying in another terminal (pid $(roster_get "$name" pid))"
  id="$(roster_get "$name" id)"
  if [ -n "$id" ]; then
    live="$(runner_list)" || die "cannot list live sessions, so $name may already be flying"
    live_status "$live" "$id" >/dev/null && die "$name is already flying in the background. Run 'fleet land $prd' first"
  fi
  [ -t 0 ] || [ -n "${FLEET_FLY_NO_TTY:-}" ] || die "fleet fly starts Claude in your terminal, so it cannot run inside a Claude session. Open a new terminal tab and run: cd $INSTANCE_REPO && fleet fly $prd"

  seed_state "$prd"; wt="$(ensure_worktree "$name")"; g="$(gate_dir "$prd")"
  [ -f "$g/limits.json" ] && decide "flight over for $name: spend $(flight_spend "$g") of $(flight_budget "$g")"
  rm -rf "$g"; mkdir -p "$g/meter" "$g/told"; : > "$g/starts"; : > "$g/fuel"
  jq -n --arg mode "$BUDGET_MODE" --argjson b "${LANE_TOKEN_BUDGET:-0}" --argjson wb "${WORKER_TOKEN_BUDGET:-0}" \
    --argjson wm "${WORKERS_PER_BRIEF:-0}" --argjson c "${CONTEXT_WARN_AT:-0}" --arg wt "$wt" --arg rt "$RT" \
    '{mode: $mode, budget: $b, worker_budget: $wb, workers_max: $wm, context_warn: $c, worktree: $wt, runtime: $rt}' > "$g/limits.json"
  # --settings adds to the pilot's own settings for this session only. No settings file changes.
  jq -n --arg c "'$FLEET_KIT/hooks/gate.sh'" \
    '{hooks: {PreToolUse: [{matcher: "*", hooks: [{type: "command", command: $c, timeout: 10}]}]}}' > "$g/settings.json"
  sid="$(uuidgen | tr 'A-Z' 'a-z')"
  # Roster first, process second (rule 1). exec keeps this pid, so the row stays true.
  roster_set "$name" role=lane prd="$prd" state=running mode=terminal pid="$$" pid_start="$(_started_at "$$")" \
    worktree="$wt" branch="fleet/$name" model="${model:-your default}" started="$(now)" respawns=0 id=null hold=null nudged=null
  decide "fly $name in a terminal: session $sid, budget ${LANE_TOKEN_BUDGET:-0} ($BUDGET_MODE)"
  say "$name · budget $(_human "${LANE_TOKEN_BUDGET:-0}") · $([ "$BUDGET_MODE" = stop ] && echo "stops at its limits" || echo "warns at its limits")"

  export FLEET_LANE="$name" FLEET_PRD="$prd" FLEET_GATE_DIR="$g"
  [ -n "${WORKER_MODEL:-}" ] && export CLAUDE_CODE_SUBAGENT_MODEL="$WORKER_MODEL"
  if [ "$BUDGET_MODE" = stop ]; then
    [ "${WORKERS_AT_ONCE:-0}" -gt 0 ] && export CLAUDE_CODE_MAX_CONCURRENT_SUBAGENTS="$WORKERS_AT_ONCE"
    export CLAUDE_CODE_MAX_SUBAGENT_SPAWN_DEPTH=1
  fi
  cd "$wt" || die "cannot open $wt"
  set -- --session-id "$sid" -n "$name" --permission-mode "$PERMISSION_MODE" --settings "$g/settings.json"
  [ -n "$model" ] && set -- "$@" --model "$model"
  exec env -u CLAUDECODE -u CLAUDE_PID -u CLAUDE_EFFORT -u CLAUDE_CODE_ENTRYPOINT -u CLAUDE_CODE_SESSION_ID \
    -u CLAUDE_CODE_CHILD_SESSION -u CLAUDE_CODE_MESSAGING_SOCKET -u CLAUDE_CODE_MESSAGING_TOKEN \
    -u CLAUDE_CODE_BRIDGE_SESSION_ID -u CLAUDE_CODE_SESSION_ATTENDED -u CLAUDE_CODE_SSE_PORT \
    claude "$@" "$(_brief_fly "$prd")"
}

_brief_fly() {
  brief_for "$1"
  cat <<EOF

You are the lead, in the pilot's own terminal: ask the pilot here, instead of posting to an inbox.
Budget for this flight: $(_human "${LANE_TOKEN_BUDGET:-0}") weighted tokens, $(_human "${WORKER_TOKEN_BUDGET:-0}") for any one worker, about ${WORKERS_PER_BRIEF:-0} workers. Mode: $BUDGET_MODE.
Read "Workers and budget" in your rulebook before you start a worker.
EOF
}

# The pilot adds budget to a flight. The kit cannot prove who ran this, so it is logged as a ruling.
cmd_fuel() {
  local prd="${1:-}" n="${2:-}" g
  case "$n" in *[0-9]M|*[0-9]m) n="${n%?}000000" ;; *[0-9]k) n="${n%k}000" ;; esac
  case "$n" in ''|0|*[!0-9]*) die "usage: fleet fuel <prd> <tokens>   (5000000 or 5M)" ;; esac
  case "$prd" in ''|*/*|.*) die "usage: fleet fuel <prd> <tokens>" ;; esac
  g="$(gate_dir "$prd")"; [ -f "$g/limits.json" ] || die "$prd has no flight. Start one with 'fleet fly $prd'"
  printf '%s\n' "$n" >> "$g/fuel"; rm -rf "$g/told/spend-80" "$g/told/spend-100" "$g/told/agent-spend-80" "$g/told/agent-spend-100"
  decide "fuel $prd +$n → budget $(flight_budget "$g")"
  say "$(lane_name "$prd"): $(_human "$(flight_spend "$g")") used of $(_human "$(flight_budget "$g")"). If it had paused, tell it to carry on."
}
