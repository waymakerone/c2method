#!/usr/bin/env bash
# fleet fly with a stand-in `claude` that records how it was started. No model is called, and
# HOME and FLEET_HOME are temporary.   Run: fleet/test/fly.sh   (KIT=<copy of fleet/>)
set -uo pipefail
KIT="${KIT:-$(cd "$(dirname "$0")/.." && pwd)}"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/fleet-fly-test.XXXXXX")"; WORK="$(cd "$WORK" && pwd -P)"
PASS=0; FAIL=0
check() { local n="$1"; shift; if "$@" >/dev/null 2>&1; then PASS=$((PASS+1)); printf '  ✓ %s\n' "$n"
          else FAIL=$((FAIL+1)); printf '  ✗ %s\n' "$n"; fi; }
REPO="$WORK/acme"; RT="$WORK/fleet/acme"; OUT="$WORK/out"; mkdir -p "$WORK/bin" "$WORK/home" "$WORK/fake" "$REPO/docs/prds" "$OUT"
cat > "$WORK/bin/claude" <<'E2'
#!/bin/bash
[ "${1:-}" = agents ] && { echo '[]'; exit 0; }
pwd -P > "$OUT/cwd"; printf '%s\0' "$@" > "$OUT/args"; env > "$OUT/env"; echo $$ > "$OUT/pid"
while [ -e "$OUT/hold" ]; do sleep 0.1; done
E2
chmod +x "$WORK/bin/claude"
fleet() { (cd "$REPO" && env HOME="$WORK/home" PATH="$WORK/bin:$PATH" OUT="$OUT" FLEET_HOME="$WORK/fleet" FLEET_RUNNER=fake \
  FLEET_FAKE_DIR="$WORK/fake" FLEET_FLY_NO_TTY=1 CLAUDECODE=1 FLEET_STAGGER_SEC=0 /bin/bash "$KIT/bin/fleet" "$@"); }
arg() { tr '\0' '\n' < "$OUT/args" | awk -v f="$1" 'p == f { print; exit } { p = $0 }'; }
roster() { jq -r --arg f "$1" '.lanes["acme-x"][$f] // empty' "$RT/roster.json"; }
radar() { fleet radar --json | jq -e "$1"; }
git -C "$REPO" init -q -b main
for p in x y; do printf -- '---\nprd_id: %s\nversion: 1.0\n---\n## Acceptance\n- works. Anchor: test passes.\n' $p > "$REPO/docs/prds/$p.md"; done
FLEET_INIT_NO_ROUTER=1 fleet init >/dev/null
git -C "$REPO" add -A; git -C "$REPO" -c user.email=t@t -c user.name=t commit -qm init
fleet enlist docs/prds/x.md --files 'src/x/**' --priority 1 >/dev/null

echo "fly · $WORK"
check "a PRD that is not enlisted does not fly" sh -c "! (cd '$REPO' && HOME='$WORK/home' PATH='$WORK/bin:$PATH' FLEET_HOME='$WORK/fleet' FLEET_RUNNER=fake FLEET_FAKE_DIR='$WORK/fake' FLEET_FLY_NO_TTY=1 /bin/bash '$KIT/bin/fleet' fly y)"
check "and it needs a terminal" sh -c "! (cd '$REPO' && HOME='$WORK/home' PATH='$WORK/bin:$PATH' FLEET_HOME='$WORK/fleet' FLEET_RUNNER=fake FLEET_FAKE_DIR='$WORK/fake' OUT='$OUT' /bin/bash '$KIT/bin/fleet' fly x </dev/null)"
check "and says what to type instead" sh -c "(cd '$REPO' && HOME='$WORK/home' PATH='$WORK/bin:$PATH' FLEET_HOME='$WORK/fleet' FLEET_RUNNER=fake FLEET_FAKE_DIR='$WORK/fake' OUT='$OUT' /bin/bash '$KIT/bin/fleet' fly x </dev/null 2>&1) | grep -q \"cd $REPO && fleet fly x\""
check "neither started anything" [ ! -e "$OUT/pid" ]

touch "$OUT/hold"; fleet fly x > "$WORK/fly.log" 2>&1 & 
i=0; until [ -s "$OUT/pid" ] || [ $i -gt 100 ]; do sleep 0.1; i=$((i+1)); done
check "the lead starts in the lane's worktree" [ "$(cat "$OUT/cwd")" = "$REPO/.claude/worktrees/acme-x" ]
check "its first message is the lane brief" sh -c "tr '\0' '\n' < '$OUT/args' | grep -q \"You own PRD 'x'\""
check "the hook comes from a settings file for this session" jq -e '.hooks.PreToolUse[0].hooks[0].command | test("hooks/gate.sh")' "$(arg --settings)"
check "and that command runs" sh -c "echo '{}' | /bin/sh -c \"\$(jq -r '.hooks.PreToolUse[0].hooks[0].command' '$(arg --settings)')\""
check "no settings file of the pilot's or the repo's is written" sh -c "[ ! -e '$WORK/home/.claude' ] && [ ! -e '$REPO/.claude/settings.json' ]"
check "the gate can find the flight" grep -qx "FLEET_GATE_DIR=$RT/gate/x" "$OUT/env"
check "workers get the configured model" grep -qx CLAUDE_CODE_SUBAGENT_MODEL=sonnet "$OUT/env"
check "warn mode puts no cap on workers" sh -c "! grep -q CLAUDE_CODE_MAX_ '$OUT/env'"
check "a parent session's variables are dropped" sh -c "! grep -q '^CLAUDECODE=' '$OUT/env'"
check "no model is named, so the pilot's own default applies" sh -c "! tr '\0' '\n' < '$OUT/args' | grep -qx -- --model"
check "the roster names the live process" [ "$(roster pid)" = "$(cat "$OUT/pid")" ]
check "radar shows it live, in a terminal" radar '.lanes[0] | .live and .mode == "terminal" and .budget == 15000000'
mkdir "$WORK/out2"                        # no hold file here, so a second lead would end at once
check "a second fly is refused" sh -c "! (cd '$REPO' && HOME='$WORK/home' PATH='$WORK/bin:$PATH' FLEET_HOME='$WORK/fleet' FLEET_RUNNER=fake FLEET_FAKE_DIR='$WORK/fake' FLEET_FLY_NO_TTY=1 OUT='$WORK/out2' /bin/bash '$KIT/bin/fleet' fly x)"
touch "$RT/launched"; fleet reconcile >/dev/null
check "the tower's loop leaves a live terminal alone" [ "$(roster state) $(roster mode)" = "running terminal" ]
check "and starts no background twin" sh -c "! grep -q acme-x '$WORK/fake/spawns.log'"

# Spend on the radar, and fuel
mkdir -p "$WORK/p"; echo '{"type":"assistant","message":{"id":"r","model":"m","usage":{"input_tokens":17000000,"output_tokens":0}}}' > "$WORK/p/s.jsonl"
echo '{"session_id":"s","transcript_path":"'"$WORK/p/s.jsonl"'","tool_name":"Read"}' | FLEET_LANE=acme-x FLEET_GATE_DIR="$RT/gate/x" /bin/bash "$KIT/hooks/gate.sh" >/dev/null
check "radar shows the spend, and asks the pilot about a passed budget" radar '.lanes[0].spend == 17000000 and (.waiting_on_pilot[0] | .kind == "budget" and .lane == "acme-x")'
check "and says it in words" radar '.waiting_on_pilot[0].what == "has used 17.0M of its 15.0M token budget"'
check "the text board agrees" sh -c "(cd '$REPO' && HOME='$WORK/home' PATH='$WORK/bin:$PATH' FLEET_HOME='$WORK/fleet' FLEET_RUNNER=fake FLEET_FAKE_DIR='$WORK/fake' /bin/bash '$KIT/bin/fleet' radar) | grep -q '17.0M/15.0M'"
fleet fuel x 5M >/dev/null
check "fuel raises the budget and clears the request" radar '.lanes[0].budget == 20000000 and .waiting_on_pilot == []'
check "fuel is in the decisions log" grep -q "fuel x +5000000" "$RT/decisions.log"

rm "$OUT/hold"; wait
check "a closed terminal stops counting as flying at once" radar '.flying == 0 and (.lanes[0].live | not)'
fleet reconcile >/dev/null
check "a closed terminal lands the lane, and nothing respawns it" sh -c "[ '$(roster state)' = landed ] && ! grep -q acme-x '$WORK/fake/spawns.log'"
echo 'BUDGET_MODE="stop"' >> "$REPO/.fleet/fleet.config"; fleet fly x --model haiku >/dev/null 2>&1
check "stop mode caps workers at once, and workers of workers" sh -c "grep -qx CLAUDE_CODE_MAX_CONCURRENT_SUBAGENTS=6 '$OUT/env' && grep -qx CLAUDE_CODE_MAX_SUBAGENT_SPAWN_DEPTH=1 '$OUT/env'"
check "--model is passed on" [ "$(arg --model)" = haiku ]
check "a new flight starts with a fresh budget" radar '.lanes[0].budget == 15000000 and .lanes[0].spend == 0'
fleet reconcile >/dev/null; fleet wake x >/dev/null
check "a background lane can take over after the terminal closes" [ "$(roster mode)|$(roster id | grep -c .)" = "|1" ]

echo; echo "passed $PASS · failed $FAIL"
[ "$FAIL" -eq 0 ] && rm -rf "$WORK"
[ "$FAIL" -eq 0 ]
