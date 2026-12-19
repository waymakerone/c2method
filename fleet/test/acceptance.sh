#!/usr/bin/env bash
# Acceptance tests for the fleet kit (PRD §9). Uses the fake runner, so no tokens are spent.
# Run: fleet/test/acceptance.sh
set -uo pipefail

KIT="$(cd "$(dirname "$0")/.." && pwd)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/fleet-test.XXXXXX")"
export FLEET_RUNNER=fake FLEET_FAKE_DIR="$WORK/fake" FLEET_HOME="$WORK/home" FLEET_STAGGER_SEC=0
mkdir -p "$FLEET_FAKE_DIR"
REPO="$WORK/acme"
PASS=0; FAIL=0

fleet() { (cd "$REPO" && "$KIT/bin/fleet" "$@"); }
. "$KIT/lib/runner-fake.sh"
RT="$FLEET_HOME/acme"

check() { # name, then a command that must succeed
  local name="$1"; shift
  if "$@" >/dev/null 2>&1; then PASS=$((PASS + 1)); printf '  ✓ %s\n' "$name"
  else FAIL=$((FAIL + 1)); printf '  ✗ %s\n' "$name"; fi
}
roster() { jq -r --arg n "$1" --arg f "$2" '.lanes[$n][$f] // empty' "$RT/roster.json"; }
live_names() { jq -r '.[].name' "$FLEET_FAKE_DIR/procs.json"; }
is_live() { live_names | grep -qx "$1"; }
fake_kill() { jq --arg n "$1" 'map(select(.name != $n))' "$FLEET_FAKE_DIR/procs.json" > "$WORK/p" && mv "$WORK/p" "$FLEET_FAKE_DIR/procs.json"; }

prd() { # id version
  cat > "$REPO/docs/prds/$1.md" <<EOF
---
prd_id: $1
version: $2
---
# $1
## Acceptance
- A-1 works. Anchor: test a1 passes.
EOF
}

# --- a throwaway repo with four PRDs ---
mkdir -p "$REPO/docs/prds" "$REPO/src"
git -C "$REPO" init -q -b main
prd purchasing 1.0; prd eom 1.0; prd admin 1.0; prd broken ""
sed -i '' '/^version:/d' "$REPO/docs/prds/broken.md" 2>/dev/null || sed -i '/^version:/d' "$REPO/docs/prds/broken.md"
git -C "$REPO" add -A && git -C "$REPO" -c user.email=t@t -c user.name=t commit -qm init

echo "fleet acceptance · $WORK"
fleet init >/dev/null
check "init writes .fleet/ and ignores worktrees" test -f "$REPO/.fleet/fleet.config"
git -C "$REPO" add -A && git -C "$REPO" -c user.email=t@t -c user.name=t commit -qm fleet

fleet enlist docs/prds/purchasing.md --files 'src/purchasing/**' --data 'migrations/purchasing*' --priority 1 >/dev/null
fleet enlist docs/prds/eom.md --files 'src/eom/**' --priority 2 >/dev/null
fleet enlist docs/prds/admin.md --files 'src/admin/**' --priority 3 >/dev/null

# F-4 overlap refused (files and data), --after allows it
check "F-4 overlapping files surface refused" sh -c "! (cd '$REPO' && '$KIT/bin/fleet' enlist docs/prds/broken.md --files 'src/purchasing/api/**')"
out="$(fleet enlist docs/prds/eom.md --files 'src/eom/**' --data 'migrations/**' --priority 2 2>&1)"
check "F-4 overlapping data surface refused and named" grep -q "data surface" <<<"$out"
check "F-4 refused enlist leaves lanes.json unchanged" test "$(jq '.lanes | length' "$REPO/.fleet/lanes.json")" = 3

# F-6 invalid PRD refused before any process starts
check "F-6 invalid PRD refused" sh -c "! (cd '$REPO' && '$KIT/bin/fleet' enlist docs/prds/broken.md --files 'src/broken/**')"
check "F-6 nothing spawned" test ! -s "$FLEET_FAKE_DIR/spawns.log"

# F-7 / F-5: cold start at ceiling 2 → priority order, extra queued
fleet scale 2 >/dev/null
fleet launch >/dev/null
check "F-7 tower and checkpoint up" sh -c "grep -q acme-tower '$FLEET_FAKE_DIR/spawns.log' && grep -q acme-checkpoint '$FLEET_FAKE_DIR/spawns.log'"
check "F-7 lanes spawned in priority order" test "$(awk -F'\t' '$1 !~ /tower|checkpoint/ {print $1}' "$FLEET_FAKE_DIR/spawns.log" | tr '\n' ' ')" = "acme-purchasing acme-eom "
check "launch retires no enlisted lane" sh -c "! grep -q retire '$RT/decisions.log'"
check "F-5 lane past the ceiling is queued, not spawned" sh -c "jq -e '.[] | select(.prd == \"admin\" and .reason == \"ceiling\")' '$RT/queue.json' && ! grep -q acme-admin '$FLEET_FAKE_DIR/spawns.log'"
check "rule 1: roster entry exists with the spawned id" test "$(roster acme-purchasing id)" = "$(jq -r '.[] | select(.name == "acme-purchasing") | .id' "$FLEET_FAKE_DIR/procs.json")"
check "lane prompt is generated from the PRD" grep -q "PRD 'purchasing'" "$FLEET_FAKE_DIR/prompt-acme-purchasing.txt"
check "lane has its own worktree on fleet/<name>" test "$(git -C "$RT/../../acme/.claude/worktrees/acme-purchasing" branch --show-current 2>/dev/null || git -C "$REPO/.claude/worktrees/acme-purchasing" branch --show-current)" = "fleet/acme-purchasing"

# Lanes report ready → running
fleet beat purchasing ready --seen 1.0 >/dev/null; fleet beat eom ready --seen 1.0 >/dev/null
fleet reconcile >/dev/null
check "lanes that report ready become running" test "$(roster acme-purchasing state)" = running

# F-3 idempotent
fleet reconcile >/dev/null
cp "$RT/roster.json" "$WORK/r1"; cp "$RT/queue.json" "$WORK/q1"
out="$(fleet reconcile)"
check "F-3 second reconcile reports no changes" grep -q "no changes" <<<"$out"
check "F-3 roster byte-identical" cmp -s "$RT/roster.json" "$WORK/r1"

# F-1 killed lane respawns
old="$(roster acme-eom id)"; fake_kill acme-eom
fleet reconcile >/dev/null
check "F-1 killed lane respawns with a new id" sh -c "[ -n '$(roster acme-eom id)' ] && [ '$(roster acme-eom id)' != '$old' ]"
check "F-1 respawn is counted" test "$(roster acme-eom respawns)" = 1

# F-2 tower dies, lanes are adopted from the roster, not restarted
pid="$(roster acme-purchasing id)"; fake_kill acme-tower
fleet reconcile >/dev/null
check "F-2 tower respawned" is_live acme-tower
check "F-2 lane untouched (same id, no message needed)" test "$(roster acme-purchasing id)" = "$pid"

# Scale up: queued lane flies
fleet scale 3 >/dev/null
check "scale 3 flies the queued lane" is_live acme-admin

# F-8 land with uncommitted work: lane asked to checkpoint, nothing stopped or deleted
echo wip > "$REPO/.claude/worktrees/acme-admin/wip.txt"
fake_set_status acme-admin idle
fleet land admin >/dev/null
check "F-8 dirty lane is landing, not stopped" sh -c "[ '$(roster acme-admin state)' = landing ] && jq -e '.[] | select(.name == \"acme-admin\")' '$FLEET_FAKE_DIR/procs.json'"
check "F-8 worktree and work kept" test -f "$REPO/.claude/worktrees/acme-admin/wip.txt"
check "F-8 lane got a LAND message in its inbox" grep -q LAND "$RT/inbox/acme-admin.md"
rm "$REPO/.claude/worktrees/acme-admin/wip.txt"
fleet reconcile >/dev/null
check "F-8 once clean and idle, the lane lands" test "$(roster acme-admin state)" = landed

# F-10 a claim is not a landing: a stale 'landed' from before the lane started is ignored
fleet beat eom landed >/dev/null
sleep 1; fake_kill acme-eom; fleet reconcile >/dev/null
check "F-10 respawned lane ignores its stale 'landed'" sh -c "[ '$(roster acme-eom state)' = starting ] || [ '$(roster acme-eom state)' = running ]"

# F-9 growth: lane lands, PRD version bumps, lane wakes
fleet beat purchasing landed --seen 1.0 >/dev/null
fleet reconcile >/dev/null
check "F-9 lane that reports landed is stopped" sh -c "[ '$(roster acme-purchasing state)' = landed ] && ! jq -e '.[] | select(.name == \"acme-purchasing\")' '$FLEET_FAKE_DIR/procs.json'"
fleet reconcile >/dev/null
check "F-9 no wake without a version change" test "$(roster acme-purchasing state)" = landed
sed -i '' 's/^version: 1.0/version: 1.1/' "$REPO/docs/prds/purchasing.md" 2>/dev/null || sed -i 's/^version: 1.0/version: 1.1/' "$REPO/docs/prds/purchasing.md"
fleet reconcile >/dev/null
check "F-9 PRD 1.0 → 1.1 wakes the lane" is_live acme-purchasing
check "F-9 wake logged" grep -q "wake: PRD 1.0 → 1.1 acme-purchasing" "$RT/decisions.log"

# A stale "landed" stamped in the same second the lane was woken is not a fresh report.
st="$(roster acme-purchasing started)"
jq --arg t "$st" '.lane_status = "landed" | .heartbeat = $t' "$RT/state/purchasing.json" > "$WORK/s" && mv "$WORK/s" "$RT/state/purchasing.json"
n="$(grep -c '^acme-purchasing	' "$FLEET_FAKE_DIR/spawns.log")"
fleet reconcile >/dev/null
check "a landed stamped in the wake second doesn't re-land and re-wake the lane" \
  test "$(grep -c '^acme-purchasing	' "$FLEET_FAKE_DIR/spawns.log")" -eq "$n"

# Hail
fleet hail all "freeze merges" >/dev/null
check "hail all reaches every flying lane's inbox" grep -q "freeze merges" "$RT/inbox/acme-purchasing.md"

# Radar renders
out="$(fleet radar)"
check "radar shows lanes and the pilot list" sh -c "grep -q acme-purchasing <<'EOF'
$out
EOF
grep -q 'WAITING ON PILOT' <<'EOF'
$out
EOF"

# radar --json: the contract cockpits read (schema 1), from the same pass as the board
json="$(fleet radar --json)"
check "radar --json is valid JSON with schema 1" sh -c "jq -e '.schema == 1 and (.lanes | type) == \"array\"' >/dev/null <<'EOF'
$json
EOF"
check "radar --json lists the same lanes as the board" test "$(jq '.lanes | length' <<<"$json")" -eq "$(grep -cE '^acme-' <<<"$out")"
cp "$RT/tower.json" "$WORK/tower.bak" 2>/dev/null || echo '{}' > "$WORK/tower.bak"
jq -n '{escalations: [{id: "esc-open", what: "decide the thing"}, {id: "esc-closed", what: "old", open: false}]}' > "$RT/tower.json"
json="$(fleet radar --json)"
check "an open tower escalation is waiting on the pilot in --json" sh -c "jq -e '.waiting_on_pilot[] | select(.kind == \"tower_escalation\" and .ref == \"esc-open\")' >/dev/null <<'EOF'
$json
EOF"
check "a closed escalation is not (control)" sh -c "! jq -e '.waiting_on_pilot[] | select(.ref == \"esc-closed\")' >/dev/null <<'EOF'
$json
EOF"
cp "$WORK/tower.bak" "$RT/tower.json"
check "radar --json stays valid JSON when live sessions can't be listed" sh -c "cd '$REPO' && FLEET_FAKE_LIST_FAIL=1 '$KIT/bin/fleet' radar --json 2>/dev/null | jq -e '.schema == 1 and ([.lanes[].live] | all(. == false))' >/dev/null"

# A coloured spawn id (the tower spawning from inside a session) must still match its live session.
spawns() { grep -c "^$1	" "$FLEET_FAKE_DIR/spawns.log"; }
n="$(spawns acme-eom)"
fake_kill acme-eom; FLEET_FAKE_COLOR=1 fleet reconcile >/dev/null
check "a coloured spawn is respawned (control)" test "$(spawns acme-eom)" -eq $((n + 1))
check "a coloured spawn id is stored clean" sh -c "jq -r '.lanes[\"acme-eom\"].id' '$RT/roster.json' | grep -Eqx '[0-9a-f]+'"
fleet reconcile >/dev/null
check "a lane spawned with a coloured id is not called lost" test "$(spawns acme-eom)" -eq $((n + 1))

# A reconcile that cannot see live sessions changes nothing, rather than respawning every lane.
n="$(wc -l < "$FLEET_FAKE_DIR/spawns.log")"; flying="$(jq 'length' "$FLEET_FAKE_DIR/procs.json")"
lost="$(grep -c 'lost ' "$RT/decisions.log")"
check "blind-reconcile setup: lanes are flying (control)" test "$flying" -gt 0
FLEET_FAKE_LIST_FAIL=1 fleet reconcile >/dev/null 2>&1
check "a blind reconcile respawns nothing" test "$(wc -l < "$FLEET_FAKE_DIR/spawns.log")" -eq "$n"
check "a blind reconcile marks nothing lost" test "$(grep -c 'lost ' "$RT/decisions.log")" -eq "$lost"

# The tower and checkpoint can be landed and woken, so a role restarts to pick up a config change.
fake_set_status acme-tower idle; fleet land tower >/dev/null
check "land tower lands the tower" sh -c "[ \"\$(jq -r '.lanes[\"acme-tower\"].state' '$RT/roster.json')\" = landed ] && ! jq -e '.[] | select(.name == \"acme-tower\")' '$FLEET_FAKE_DIR/procs.json'"
fleet wake tower >/dev/null
check "wake tower flies it again" is_live acme-tower
check "a role cannot be retired" sh -c "! (cd '$REPO' && '$KIT/bin/fleet' land checkpoint --retire) 2>/dev/null"

# Max respawns → failed → shows on radar
for i in 1 2 3 4; do fake_kill acme-eom; fleet reconcile >/dev/null; done
check "a lane that keeps dying is marked failed" test "$(roster acme-eom state)" = failed
check "failed lane is waiting on the pilot" sh -c "'$KIT/bin/fleet' radar 2>/dev/null | grep -q 'acme-eom failed' || (cd '$REPO' && '$KIT/bin/fleet' radar | grep -q 'acme-eom failed')"
check "and in radar --json as kind failed" sh -c "cd '$REPO' && '$KIT/bin/fleet' radar --json | jq -e '.waiting_on_pilot[] | select(.kind == \"failed\" and .lane == \"acme-eom\")' >/dev/null"

# Ground --now
fleet ground --now >/dev/null
check "ground --now stops every session" test "$(jq 'length' "$FLEET_FAKE_DIR/procs.json")" = 0
check "ground --now keeps worktrees" test -d "$REPO/.claude/worktrees/acme-purchasing"
out="$(fleet reconcile)"
check "a grounded fleet doesn't respawn" test "$(jq 'length' "$FLEET_FAKE_DIR/procs.json")" = 0

# An environmental spawn failure must not spend the lane's respawn budget: the pilot fixes the
# environment (workspace trust, a missing CLI) and the next reconcile brings it up.
fleet launch >/dev/null 2>&1           # the fleet is grounded by now; a grounded fleet spawns nothing
fleet scale 4 >/dev/null 2>&1          # a free slot, or the lane queues and never attempts a spawn
fleet land admin >/dev/null 2>&1; fleet reconcile >/dev/null 2>&1
before="$(roster acme-admin respawns)"
FLEET_FAKE_SPAWN_FAIL=1 fleet wake admin >/dev/null 2>&1
check "a lane the environment refused is down, not failed" test "$(roster acme-admin state)" = down
check "it is not live — the spawn really was refused" test "$(live_names | grep -cx acme-admin || true)" = 0
FLEET_FAKE_SPAWN_FAIL=1 fleet reconcile >/dev/null 2>&1
check "an environmental spawn failure doesn't spend the respawn budget" \
  test "$(roster acme-admin respawns)" = "${before:-0}"
fleet reconcile >/dev/null 2>&1
check "once the environment is fixed, reconcile brings it up with no 'fleet wake'" is_live acme-admin
fleet ground --now >/dev/null 2>&1     # leave the fleet as this section found it

# Enlisting never spawns: adding a PRD to the list and putting an agent in the air are two
# decisions, and only one is reversible by editing a file.
prd late 1.0
git -C "$REPO" add -A && git -C "$REPO" -c user.email=t@t -c user.name=t commit -qm late
fleet launch >/dev/null 2>&1; fleet scale 5 >/dev/null 2>&1
spawns="$(grep -c . "$FLEET_FAKE_DIR/spawns.log" || true)"
fleet enlist docs/prds/late.md --files 'src/late/**' --priority 5 >/dev/null 2>&1
check "enlist does not spawn, even on a launched fleet" \
  test "$(grep -c . "$FLEET_FAKE_DIR/spawns.log" || true)" = "$spawns"
fleet reconcile >/dev/null 2>&1
check "the next reconcile flies it" is_live acme-late

# A runtime belongs to one checkout. Spawning from another would put worktrees somewhere nobody
# is watching while rostering them in the shared runtime. The lane must be landed first, or wake
# refuses for its own reason and the check proves nothing.
fake_set_status acme-late idle            # land only stops a lane once it is idle and clean
fleet land late >/dev/null 2>&1; fleet reconcile >/dev/null 2>&1
echo "/tmp/some-other-clone" > "$RT/repo_path"
check "a command that spawns refuses from the wrong checkout" sh -c "! (cd '$REPO' && '$KIT/bin/fleet' wake late)"
check "and it really did not spawn" test "$(live_names | grep -cx acme-late || true)" = 0
echo "$REPO" > "$RT/repo_path"
fleet wake late >/dev/null 2>&1
check "from the right checkout it flies" is_live acme-late

# A failed lane holds its slot, so a lower-priority lane cannot quietly overtake it. Use a lane
# that is genuinely able to fly, or the check passes for the wrong reason.
fleet ground --now >/dev/null 2>&1; fleet scale 1 >/dev/null 2>&1; fleet launch >/dev/null 2>&1
jq '.lanes["acme-purchasing"].state = "failed"' "$RT/roster.json" > "$WORK/r" && mv "$WORK/r" "$RT/roster.json"
fleet reconcile >/dev/null 2>&1
# eom is next in priority and genuinely able to fly, so it is the one that would overtake.
check "a failed lane holds its slot against the next in line" test "$(live_names | grep -cx acme-eom || true)" = 0
check "and the ceiling still counts it" sh -c "cd '$REPO' && '$KIT/bin/fleet' radar | grep -q '1/1 lanes flying'"

# A lane must start from what the remote has, not from whatever the local branch happened to be.
# A dev checkout's `main` is often behind, and a lane that starts there plans against stale code.
REMOTE="$WORK/remote.git"
git init -q --bare "$REMOTE"
git -C "$REPO" remote add origin "$REMOTE" 2>/dev/null
git -C "$REPO" push -q origin main
CLONE="$WORK/clone"
git clone -q "$REMOTE" "$CLONE"
echo "shipped after the local checkout went stale" > "$CLONE/LATEST.txt"
git -C "$CLONE" add -A && git -C "$CLONE" -c user.email=t@t -c user.name=t commit -qm "advance origin/main"
git -C "$CLONE" push -q origin main            # origin/main is now ahead of the local main
prd fresh 1.0
git -C "$REPO" add -A && git -C "$REPO" -c user.email=t@t -c user.name=t commit -qm fresh
fleet enlist docs/prds/fresh.md --files 'src/fresh/**' --priority 6 >/dev/null 2>&1
fleet scale 6 >/dev/null 2>&1
fleet wake fresh >/dev/null 2>&1
check "a new lane starts from origin, not a stale local branch" \
  test -f "$REPO/.claude/worktrees/acme-fresh/LATEST.txt"

# candidates: finished work is not ready to fly, whatever its anchors say
for s in backlog:todo :plain done:shipped Review:built '"superseded"':old; do
  prd "cand-${s#*:}" 1.0
  echo "Anchor: test passes." >> "$REPO/docs/prds/cand-${s#*:}.md"
  awk -v s="status: ${s%%:*}" '{print} NR == 1 && s != "status: " {print s}' "$REPO/docs/prds/cand-${s#*:}.md" > "$WORK/c" && mv "$WORK/c" "$REPO/docs/prds/cand-${s#*:}.md"
done
git -C "$REPO" add docs/prds
out="$(fleet candidates)"
check "candidates lists open work with its status" grep -q '✓ cand-todo (backlog)' <<<"$out"
check "candidates lists a PRD that has no status" grep -q '✓ cand-plain (no status)' <<<"$out"
check "candidates leaves out done, review and superseded work" sh -c '! grep -qE "cand-(shipped|built|old)"' <<<"$out"
check "candidates says how many it left out" grep -q '^3 finished or on hold' <<<"$out"

# F-12 nothing instance-specific in the kit
check "F-12 no instance paths or names in the kit" sh -c "! grep -rniE 'waymaker|stuartleo|/Users/' '$KIT/bin' '$KIT/lib' '$KIT/hooks' '$KIT/skills' '$KIT/templates' '$KIT/commands'"

echo
echo "passed $PASS · failed $FAIL"
[ "$FAIL" -eq 0 ] && rm -rf "$WORK"
[ "$FAIL" -eq 0 ]
