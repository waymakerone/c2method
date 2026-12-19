#!/usr/bin/env bash
# fleet-agent (the subscription-seat dispatcher) against a stub `grok` that records its arguments.
# No model is called, and HOME is temporary, so the real locks in ~/.fleet/locks are never touched.
# The script under test runs under /bin/bash on purpose: macOS ships bash 3.2, where expanding an
# empty array under `set -u` is fatal. A newer bash on PATH would hide that.
# Run: fleet/test/fleet-agent.sh
set -uo pipefail

KIT="$(cd "$(dirname "$0")/.." && pwd)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/fleet-agent.XXXXXX")"
ARGS="$WORK/grok-args"
PASS=0; FAIL=0
check() { local n="$1"; shift; if "$@" >/dev/null 2>&1; then PASS=$((PASS+1)); printf '  ✓ %s\n' "$n"
          else FAIL=$((FAIL+1)); printf '  ✗ %s\n' "$n"; fi; }

mkdir -p "$WORK/bin" "$WORK/home"
echo "the brief" > "$WORK/prompt.txt"
cat > "$WORK/bin/grok" <<'EOF2'
#!/bin/sh
printf '%s\n' "$@" > "$GROK_ARGS_FILE"
EOF2
chmod +x "$WORK/bin/grok"

# seat <name> <model>: one fleet-agent run. Sets RC; stderr goes to $WORK/err.
seat() {
  rm -f "$ARGS"
  env -u GROK_MAX_TURNS -u GROK_CHECKPOINT_TURNS HOME="$WORK/home" PATH="$WORK/bin:$PATH" \
    GROK_ARGS_FILE="$ARGS" /bin/bash "$KIT/bin/fleet-agent" "$1" "$2" "$WORK/prompt.txt" \
    >/dev/null 2>"$WORK/err"
  RC=$?
}
# has_pair <flag> <value>: grok got <flag> immediately followed by <value>.
has_pair() { [ -f "$ARGS" ] && awk -v f="$1" -v v="$2" 'p==f && $0==v {ok=1} {p=$0} END {exit !ok}' "$ARGS"; }
no_flag() { [ -f "$ARGS" ] && ! grep -qxF -e "$1" "$ARGS"; }

echo "fleet-agent · /bin/bash $(/bin/bash -c 'echo "$BASH_VERSION"') · $WORK"

seat acme-thing grok/test-model
check "a lane seat exits cleanly" [ "$RC" -eq 0 ]
check "a lane seat reaches grok with --max-turns 40" has_pair --max-turns 40
check "a lane seat gets no --deny rule" no_flag --deny

seat acme-checkpoint grok/test-model
check "a checkpoint seat exits cleanly" [ "$RC" -eq 0 ]
check "a checkpoint seat gets --max-turns 12" has_pair --max-turns 12
check "a checkpoint seat cannot edit" has_pair --deny 'Edit(**)'
check "a checkpoint seat cannot write" has_pair --deny 'Write(**)'

seat acme-thing opus
check "opus is refused" sh -c "[ $RC -eq 2 ] && grep -q 'refused opus' '$WORK/err'"
check "grok is not called for opus" [ ! -e "$ARGS" ]

echo
echo "passed $PASS · failed $FAIL"
[ "$FAIL" -eq 0 ] && rm -rf "$WORK"
[ "$FAIL" -eq 0 ]
