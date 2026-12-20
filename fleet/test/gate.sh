#!/usr/bin/env bash
# The budget hook, called the way Claude Code calls it. No model is called.
# Run: fleet/test/gate.sh     (KIT=<copy of fleet/> tests another copy)
set -uo pipefail
KIT="${KIT:-$(cd "$(dirname "$0")/.." && pwd)}"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/fleet-gate-test.XXXXXX")"
PASS=0; FAIL=0
check() { local n="$1"; shift; if "$@" >/dev/null 2>&1; then PASS=$((PASS+1)); printf '  ✓ %s\n' "$n"
          else FAIL=$((FAIL+1)); printf '  ✗ %s\n' "$n"; fi; }
G="$WORK/gate"; T="$WORK/p/s1.jsonl"; WT="$WORK/wt"
setup() { # mode lead_tokens worker_tokens workers_max
  rm -rf "$G" "$WORK/p"; mkdir -p "$G" "$WORK/p/s1/subagents"; : > "$G/starts"; : > "$G/fuel"
  jq -n --arg m "$1" --argjson x "$4" --arg wt "$WT" --arg rt "$WORK" \
    '{mode: $m, budget: 1000, worker_budget: 300, workers_max: $x, context_warn: 0, worktree: $wt, runtime: $rt}' > "$G/limits.json"
  spent "$2" > "$T"; [ "$3" = 0 ] || spent "$3" > "$WORK/p/s1/subagents/agent-w.jsonl"
}
N=0; spent() { N=$((N+1)); jq -nc --arg i "r$N" --argjson n "$1" '{type: "assistant", message: {id: $i, model: "m", usage: {input_tokens: $n, output_tokens: 0}}}'; }
call() { # tool [file] [agent id]
  jq -nc --arg t "$1" --arg f "${2:-}" --arg a "${3:-}" --arg tp "${TP:-$T}" \
    '{session_id: "s1", transcript_path: $tp, tool_name: $t, tool_input: {file_path: $f}} + (if $a == "" then {} else {agent_id: $a} end)' \
    | FLEET_LANE="${LANE-acme-x}" FLEET_PRD=x FLEET_GATE_DIR="$G" FLEET_METER_MAX_AGE="${AGE:-0}" /bin/bash "$KIT/hooks/gate.sh"
}
denied() { jq -e '.hookSpecificOutput.permissionDecision == "deny"' <<<"$1"; }
silent() { [ -z "$1" ]; }
told()   { grep -q "$2" <<<"$(jq -r '.systemMessage // empty' <<<"$1")"; }
allowed() { ! denied "$1"; }
heard()  { grep -q "$2" <<<"$(jq -r '.hookSpecificOutput.additionalContext // empty' <<<"$1")"; }
unheard() { ! heard "$1" .; }

echo "gate · $WORK"
setup stop 5000 0 3
check "outside a flight it does nothing" silent "$(LANE='' call Agent)"

# warn: one message for each limit, and never a refusal
setup warn 100 0 3
check "under every limit it is silent" silent "$(call Edit)"
setup warn 850 0 3; o="$(call Edit)"
check "warn: 80% is said" told "$o" "850 of its 1k"
check "warn: the lead hears it too, not only the pilot" heard "$o" "850 of its 1k"
check "warn: and only once" silent "$(call Edit)"
setup warn 850 0 3; jq '.context_warn = 800' "$G/limits.json" > "$G/l" && mv "$G/l" "$G/limits.json"; o="$(call Edit)"
check "warn: a large context is said to the pilot" told "$o" "is carrying 850 tokens"
check "warn: and to the lead, who can act on it" heard "$o" "is carrying 850 tokens"
setup warn 2000 400 1; o="$(call Agent '' w)"
check "warn: past the budget is said" told "$o" "2k of its 1k"
check "warn: a worker past its own budget is said" told "$o" "A worker of acme-x has used 400"
check "warn: a worker over the number set is said" told "$o" "It has started 1, and the number set for one brief is 1"
check "warn: nothing is refused" allowed "$o"
check "warn: the worker hears about its own budget" heard "$o" "A worker of acme-x has used 400"
check "warn: and not about the lane's" sh -c '! printf "%s" "$1" | jq -r .hookSpecificOutput.additionalContext | grep -q "2k of its 1k"' _ "$o"
o="$(call Edit "$WT/src/a.ts")"
check "warn: not even edits past the budget" allowed "$o"
check "warn: a limit a worker passed still reaches the lead" heard "$o" "2k of its 1k"
check "warn: and the pilot is not told twice" sh -c '! printf "%s" "$1" | jq -e .systemMessage' _ "$o"
check "warn: after that it is silent" silent "$(call Edit "$WT/src/a.ts")"
check "warnings reach the decisions log" grep -q "budget (warn)" "$WORK/decisions.log"
setup warn 100 0 3
check "warn: a missing transcript is said, not ignored" told "$(TP=/nowhere.jsonl call Agent)" "cannot read"
setup warn 100 0 3; head -c 2100000 /dev/zero | tr '\0' 'x' > "$T"; echo >> "$T"
check "a long transcript with no spend in it is reported as unreadable" told "$(call Edit)" "cannot read"

# stop
setup stop 100 0 3
check "stop: under the limits a worker starts" silent "$(call Agent)"
setup stop 850 0 3
check "stop: from 80% no new workers" denied "$(call Agent)"
check "stop: but edits go on" allowed "$(call Edit "$WT/src/a.ts")"
setup stop 1200 0 3
check "stop: past the budget, no edits to code" denied "$(call Edit "$WT/src/a.ts")"
check "stop: the session brief can still be written" allowed "$(call Write "$WT/docs/02-working/sessions/b.md")"
check "stop: a path that climbs out of the briefs folder is refused" denied "$(call Write "$WT/docs/02-working/../../src/a.ts")"
check "stop: Bash is never refused, so work can be committed" allowed "$(call Bash)"
echo 2000 >> "$G/fuel"
check "stop: fuel lets it carry on" allowed "$(call Edit "$WT/src/a.ts")"
setup stop 100 400 9
check "stop: a worker past its own budget is refused" denied "$(call Read /a w)"
check "stop: but can commit" allowed "$(call Bash '' w)"
check "stop: and hand back its answer" allowed "$(call StructuredOutput '' w)"
check "stop: the lead is not held to a worker's budget" allowed "$(call Read /a)"
setup stop 100 0 3
check "stop: a broken meter means no new workers" denied "$(TP=/nowhere.jsonl call Agent)"
check "stop: and nothing else is refused" allowed "$(TP=/nowhere.jsonl call Edit "$WT/a")"

# Parallel starts in one message. Repeated, because a race does not show every time. AGE makes the
# calls reuse one reading: otherwise the meter's own lock spaces them out and hides the race.
worst=3
for round in 1 2 3 4 5; do
  setup stop 100 0 3; call Read >/dev/null
  for i in 1 2 3 4 5 6 7 8; do AGE=60 call Agent > "$WORK/o$i" & done; wait
  n=0; for i in 1 2 3 4 5 6 7 8; do denied "$(cat "$WORK/o$i")" >/dev/null 2>&1 || n=$((n+1)); done
  [ "$n" = 3 ] || worst="$n"
done
check "stop: eight at once with a limit of 3 gives exactly 3, five times over" [ "$worst" = 3 ]

echo; echo "passed $PASS · failed $FAIL"
[ "$FAIL" -eq 0 ] && rm -rf "$WORK"
[ "$FAIL" -eq 0 ]
