#!/usr/bin/env bash
# The exec runner (any agent CLI) against a stand-in "agent" that just sleeps.
# Run: fleet/test/runner-exec.sh
set -uo pipefail

KIT="$(cd "$(dirname "$0")/.." && pwd)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/fleet-exec.XXXXXX")"
export FLEET_RUNNER=exec FLEET_HOME="$WORK/home" FLEET_STAGGER_SEC=0
REPO="$WORK/acme"; RT="$FLEET_HOME/acme"
PASS=0; FAIL=0
fleet() { (cd "$REPO" && "$KIT/bin/fleet" "$@"); }
check() { local n="$1"; shift; if "$@" >/dev/null 2>&1; then PASS=$((PASS+1)); printf '  ✓ %s\n' "$n"
          else FAIL=$((FAIL+1)); printf '  ✗ %s\n' "$n"; fi; }

mkdir -p "$REPO/docs/prds" "$REPO/src/thing"
git -C "$REPO" init -q -b main
cat > "$REPO/docs/prds/thing.md" <<'EOF'
---
prd_id: thing
version: 1.0
---
## Acceptance
- T-1 works. Anchor: tests pass.
EOF
git -C "$REPO" add -A && git -C "$REPO" -c user.email=t@t -c user.name=t commit -qm init
fleet init >/dev/null
# The stand-in agent: writes the prompt it was given, then sits there.
cat >> "$REPO/.fleet/fleet.config" <<'EOF'
AGENT_CMD='sh -c "cp {prompt_file} ./got-prompt.txt; sleep 300"'
LANE_CEILING=1
EOF
fleet enlist docs/prds/thing.md --files 'src/thing/**' --priority 1 >/dev/null

echo "exec runner · $WORK"
fleet launch >/dev/null
pid="$(jq -r '.lanes["acme-thing"].id' "$RT/roster.json")"
check "spawns a real process and records its pid" sh -c "kill -0 $pid"
check "runs the agent in the lane's worktree with its prompt" test -f "$REPO/.claude/worktrees/acme-thing/got-prompt.txt"
check "the prompt is the lane brief" grep -q "PRD 'thing'" "$REPO/.claude/worktrees/acme-thing/got-prompt.txt"
check "listing sees it alive" sh -c "cd '$REPO' && FLEET_RUNNER=exec '$KIT/bin/fleet' radar | grep -q acme-thing"
check "logs are captured" test -s "$RT/logs/acme-thing.log"

# Kill it behind the fleet's back: reconcile must notice and start it again.
kill -9 "$pid"; sleep 1
fleet reconcile >/dev/null
new="$(jq -r '.lanes["acme-thing"].id' "$RT/roster.json")"
check "a dead lane is restarted with a new pid" sh -c "[ '$new' != '$pid' ] && kill -0 $new"

fleet ground --now >/dev/null
check "ground --now stops every process" sh -c "! kill -0 $new 2>/dev/null"

echo
echo "passed $PASS · failed $FAIL"
[ "$FAIL" -eq 0 ] && rm -rf "$WORK"
[ "$FAIL" -eq 0 ]
