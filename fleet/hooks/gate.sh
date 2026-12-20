#!/usr/bin/env bash
# PreToolUse hook for a lead started by `fleet fly`. It compares the flight's spend with its limits.
# A warning goes to the pilot (systemMessage, which the model never sees) and to the agent it is about
# (additionalContext), once each.
# BUDGET_MODE=warn (the default) tells the pilot once about each limit passed, and refuses nothing.
# BUDGET_MODE=stop refuses some tools, so a lead left alone finishes instead of building on.
# It is a brake for a cooperative agent, not a security boundary: Bash is never refused, because
# the agent must always be able to commit and push, and Bash can do anything.
# Outside a flight it does nothing. Any fault of its own ends in exit 0.
set -uo pipefail
G="${FLEET_GATE_DIR:-}"
[ -n "${FLEET_LANE:-}" ] && [ -f "$G/limits.json" ] || exit 0
KIT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
. "$KIT/lib/common.sh"; . "$KIT/lib/meter.sh"

input="$(cat)"
sid=""; tool=""; agent=""; transcript=""; file=""
eval "$(jq -r '@sh "sid=\(.session_id // "") tool=\(.tool_name // "") agent=\(.agent_id // "") transcript=\(.transcript_path // "") file=\(.tool_input.file_path // .tool_input.notebook_path // "")"' <<<"$input" 2>/dev/null)"
[ -n "$sid" ] && [ -n "$tool" ] || exit 0
eval "$(jq -r '@sh "mode=\(.mode) budget=\(.budget) worker_budget=\(.worker_budget) workers_max=\(.workers_max) context_warn=\(.context_warn) worktree=\(.worktree) RT=\(.runtime)"' "$G/limits.json")"
budget="$(flight_budget "$G")"
mkdir -p "$G/told" "$G/meter"
notes=""; heard=""

# Say it once per flight, whatever runs in parallel: mkdir succeeds for one caller only.
# The lead hears every limit on its own next call, even when a worker's call was the one that passed it.
# A worker hears only about its own budget.
tell() { # key message
  if [ -z "$agent" ] || [ "$1" = "worker-$agent" ]; then
    mkdir "$G/told/agent-$1" 2>/dev/null && heard="${heard:+$heard }$2"
  fi
  mkdir "$G/told/$1" 2>/dev/null || return 0
  notes="${notes:+$notes }$2"
  FLEET_ACTOR="$FLEET_LANE" decide "budget ($mode): $2"
}
finish() { # [reason to refuse]
  [ -n "${1:-}$notes$heard" ] || exit 0
  jq -nc --arg r "${1:-}" --arg n "$notes" --arg h "$heard" '
    (if $n == "" then {} else {systemMessage: ("⚠️ " + $n)} end)
    + (if $r + $h == "" then {} else {hookSpecificOutput: ({hookEventName: "PreToolUse"}
        + (if $r == "" then {} else {permissionDecision: "deny", permissionDecisionReason: $r} end)
        + (if $h == "" then {} else {additionalContext: ("From the fleet budget meter: " + $h)} end))} end)'
  exit 0
}
stopping() { [ "$mode" = stop ]; }

starts_worker=0; case "$tool" in Agent|Task|Workflow) starts_worker=1 ;; esac

m="$(meter_session "$transcript" "$G/meter/$sid.json" "${FLEET_METER_MAX_AGE:-2}" 2>/dev/null)" || m=""
if ! jq -e '.weighted | type == "number"' <<<"$m" >/dev/null 2>&1 || meter_blind "$m" "$transcript"; then
  tell meter "The fleet cannot read this session's spend, so its budget is not being watched."
  stopping && [ $starts_worker = 1 ] && finish "The fleet's meter is broken, so no new workers. Do this task yourself, and tell the pilot."
  finish
fi
spend="$(flight_spend "$G")"
eval "$(jq -r --arg a "$agent" '@sh "workers=\(.workers) context=\(.context) mine=\(.by_worker[$a].w // 0)"' <<<"$m")"
pct=0; [ "$budget" -gt 0 ] && pct=$((spend * 100 / budget))
of="$(_human "$spend") of its $(_human "$budget") token budget"

if [ -n "$agent" ] && [ "$worker_budget" -gt 0 ] && [ "$mine" -ge "$worker_budget" ]; then
  tell "worker-$agent" "A worker of $FLEET_LANE has used $(_human "$mine"), past the $(_human "$worker_budget") set for one worker."
  # StructuredOutput is how some workers hand back their answer. Refusing it would trap them.
  if stopping; then case "$tool" in Bash|StructuredOutput) ;; *)
    finish "You have used your token budget for this task. Commit anything unfinished, then report what you found and what is left, and stop." ;; esac; fi
fi
if [ "$pct" -ge 100 ]; then
  tell spend-100 "$FLEET_LANE has used $of.$(stopping && echo " It is paused: 'fleet fuel ${FLEET_PRD:-<prd>} <tokens>' gives it more.")"
elif [ "$pct" -ge 80 ]; then
  tell spend-80 "$FLEET_LANE has used $of ($pct%)."
fi
[ -z "$agent" ] && [ "$context_warn" -gt 0 ] && [ "$context" -ge "$context_warn" ] \
  && tell context "$FLEET_LANE is carrying $(_human "$context") tokens of context, and every step re-reads it. At a good break, write the session brief and start fresh."

if stopping && [ "$pct" -ge 100 ]; then
  case "$tool" in Edit|Write|MultiEdit|NotebookEdit)
    ok=0
    case "$file" in */../*|*/..) ;; "$worktree"/docs/02-working/*|docs/02-working/*) ok=1 ;; esac
    [ $ok = 1 ] || finish "This brief has used $of. Commit and push what you have, write the session brief in docs/02-working/, and stop. Only the pilot can add budget." ;;
  esac
fi

if [ $starts_worker = 1 ]; then
  if stopping && [ "$pct" -ge 80 ]; then
    finish "This brief has used $of, so no new workers. Finish the current item yourself, then write the session brief."
  fi
  # Parallel Agent calls in one message each run this hook, so count and add under one lock.
  if ! dir_lock "$G/starts.lock"; then stopping && finish "The fleet could not count this worker. Try again."; finish; fi
  used="$(wc -l < "$G/starts" 2>/dev/null | tr -d ' ')"; used="${used:-0}"
  [ "$workers" -gt "$used" ] && used="$workers"     # workflows start workers without an Agent call
  over=0; [ "$workers_max" -gt 0 ] && [ "$used" -ge "$workers_max" ] && over=1
  if [ $over = 0 ] || ! stopping; then printf '%s\n' "$tool" >> "$G/starts"; fi
  rmdir "$G/starts.lock" 2>/dev/null
  if [ $over = 1 ]; then
    tell workers "$FLEET_LANE is starting another worker. It has started $used, and the number set for one brief is $workers_max."
    stopping && finish "This brief has started $used workers, and its limit is $workers_max. Do the rest yourself. Do not work around this limit."
  fi
fi
finish
