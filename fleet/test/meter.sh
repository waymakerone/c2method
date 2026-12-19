#!/usr/bin/env bash
# fleet meter and fleet spend against hand-made transcripts with a known total. No model is called.
# Run: fleet/test/meter.sh     (KIT=<copy of fleet/> tests another copy)
set -uo pipefail
KIT="${KIT:-$(cd "$(dirname "$0")/.." && pwd)}"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/fleet-meter-test.XXXXXX")"
PASS=0; FAIL=0
check() { local n="$1"; shift; if "$@" >/dev/null 2>&1; then PASS=$((PASS+1)); printf '  ✓ %s\n' "$n"
          else FAIL=$((FAIL+1)); printf '  ✗ %s\n' "$n"; fi; }
fleet() { FLEET_TRANSCRIPTS="$WORK/projects" /bin/bash "$KIT/bin/fleet" "$@"; }
eq() { [ "$1" = "$2" ] || { echo "got $1, want $2"; return 1; }; }
NOW="$(date -u +%Y-%m-%dT%H:%M:%S.000Z)"
reply() { # id input write5m write1h read output [model]
  jq -nc --arg id "$1" --arg t "$NOW" --argjson i "$2" --argjson a "$3" --argjson b "$4" --argjson r "$5" --argjson o "$6" --arg m "${7:-claude-sonnet-5-5}" \
    '{type: "assistant", timestamp: $t, message: {id: $id, model: $m, usage: {input_tokens: $i, cache_creation_input_tokens: ($a + $b),
      cache_creation: {ephemeral_5m_input_tokens: $a, ephemeral_1h_input_tokens: $b}, cache_read_input_tokens: $r, output_tokens: $o}}}'
}
P="$WORK/projects/proj"; T="$P/s1.jsonl"; mkdir -p "$P/s1/subagents"
{ echo '{"type":"custom-title","customTitle":"alpha"}'
  reply a 100 400 0 1000 1            # Sonnet 5.5: 100 + 500 + 50 + 5 = 655, then the same reply again, finished:
  reply a 100 400 0 1000 20           # 100 + 500 + 50 + 100 = 750
  reply b 0 0 1000 2000 10            # 2000 + 100 + 50 = 2150
} > "$T"
reply w1 1000 0 0 0 0 > "$P/s1/subagents/agent-one.jsonl"     # 1000
reply w2 0 0 0 1000 500 claude-opus-5-5 > "$P/s1/subagents/agent-two.jsonl"   # (50 + 2500) at twice the price = 5100

echo "meter · $WORK"
m() { fleet meter "$T" --json | jq -r "$1"; }
check "an exact total: both cache-write kinds, repeated rows, two workers" eq "$(m .weighted)" 9000
check "the lead's share is its own" eq "$(m .lead)" 2900
check "workers are counted and the largest is named" eq "$(m '"\(.workers) \(.largest_id) \(.largest)"')" "2 two 5100"
check "context is the last reply's" eq "$(m .context)" 3000

# Each model at its own price. One reply: 1000 input, 1000 cache read, 100 output.
cost() { reply x 1000 0 0 "${2:-1000}" 100 "$1" > "$WORK/one.jsonl"; fleet meter "$WORK/one.jsonl" --json | jq .weighted; }
check "Sonnet 5.5 is the unit" eq "$(cost claude-sonnet-5-5)" 1550
check "Opus 5.5 costs twice that" eq "$(cost claude-opus-5-5)" 3100
check "Fable 5.2 costs four times, and reads its cache for less" eq "$(cost claude-fable-5-2)" 6100
check "an older model keeps its own cache rate" eq "$(cost claude-sonnet-5)" 1600
check "a dated name still finds its price" eq "$(cost claude-opus-4-8-20260101)" 4000
check "Haiku 5.5 costs more past 100k" eq "$(cost claude-haiku-5-5 200000)" 5375

# Incremental reads, through the library the hook uses.
lib() { /bin/bash -c '. "$1/lib/common.sh"; . "$1/lib/meter.sh"; meter_session "$2" "$3"' _ "$KIT" "$T" "$WORK/state.json" | jq -r "$1"; }
check "a first read agrees" eq "$(lib .weighted)" 9000
check "reading again adds nothing" eq "$(lib .weighted)" 9000
reply b 0 0 1000 2000 30 >> "$T"                              # the same reply grows by 20 output = 100
check "a reply that grows between reads counts only the growth" eq "$(lib .weighted)" 9100
reply c 500 0 0 0 0 > "$WORK/row"; head -c 60 "$WORK/row" >> "$T"
check "half a line is left for next time" eq "$(lib .weighted)" 9100
tail -c +61 "$WORK/row" >> "$T"
check "and counted once it is whole" eq "$(lib .weighted)" 9600
echo '{"usage":{ broken' >> "$T"; reply d 50 0 0 0 0 >> "$T"
check "a damaged line does not hide the ones after it" eq "$(lib .weighted)" 9650

# The whole machine.
echo '{"type":"user"}' > "$P/empty.jsonl"
{ reply a 100 400 0 1000 20; reply z 7 0 0 0 0; } > "$P/s2.jsonl"   # a resumed session repeats reply a
jq -c '.timestamp = "2001-01-01T00:00:00.000Z" | .message.id = "old"' "$WORK/row" >> "$P/s2.jsonl"
s() { fleet spend --hours 2 --json | jq -r "$1"; }
check "spend covers every session, and a repeated reply counts once" eq "$(s .weighted)" 9657
check "a reply outside the window is left out" eq "$(s '[.sessions[] | select(.session == "s2").weighted] | add // 0 | . < 900')" true
check "sessions go by their title" eq "$(s '.sessions[0].name')" alpha
check "every model so far has a price" eq "$(s '.unpriced_models | length')" 0
reply q 1 0 0 0 0 claude-next-9 > "$P/s3.jsonl"
check "a model with no price is named, not hidden" eq "$(s '.unpriced_models[0]')" claude-next-9
check "spend needs no fleet or git repo" sh -c "cd / && FLEET_TRANSCRIPTS='$WORK/projects' /bin/bash '$KIT/bin/fleet' spend | grep -q alpha"
check "a bad window is refused" sh -c "! /bin/bash '$KIT/bin/fleet' spend --hours x"

echo; echo "passed $PASS · failed $FAIL"
[ "$FAIL" -eq 0 ] && rm -rf "$WORK"
[ "$FAIL" -eq 0 ]
