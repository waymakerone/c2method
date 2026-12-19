# shellcheck shell=bash
# Token metering from Claude Code's own transcripts. Reads only counts, ids, names and times; it
# never prints what anyone said.
#
# Spend is "weighted tokens", so that a cheap model and a dear one add up fairly. Each token is
# multiplied by its price in prices.json: the model's input price, then 1.25 (5 minutes) or 2 (1 hour)
# for a cache write, the model's own rate for a cache read, and 5 for output. An estimate from list
# prices, not a bill. When prices change, change prices.json and nothing else.
#
# A session is <projects>/<folder>/<session id>.jsonl. Its workers are under
# <projects>/<folder>/<session id>/subagents/. One reply is written as several rows with the same
# message id, so each id counts once, at its largest row.

TRANSCRIPTS="${FLEET_TRANSCRIPTS:-${CLAUDE_CONFIG_DIR:-$HOME/.claude}/projects}"

# jq: one transcript row → its message id, weighted tokens, context size, and its model if unpriced.
# Models are matched in the file's order, so a longer name comes before a shorter one.
METER_JQ='def prices: '"$(cat "${BASH_SOURCE[0]%/*}/../prices.json")"';
  def n: . // 0;
  def row: .message as $m | ($m.usage) as $u | ($u.cache_creation.ephemeral_1h_input_tokens | n) as $h
    | ($u.cache_creation_input_tokens | n) as $cw | (($u.input_tokens | n) + $cw + ($u.cache_read_input_tokens | n)) as $ctx
    | ($m.model // "") as $name | (first(prices.models[] | select(.match as $k | $name | contains($k))) // null) as $known
    | ($known // prices.default) as $p | (if $ctx > 100000 then $p.input_over_100k // $p.input else $p.input end) as $in
    | {id: $m.id, ctx: $ctx, unpriced: (if $known then "" else $name end),
       w: ((($u.input_tokens | n) + 1.25 * ($cw - $h) + 2 * $h + $p.cache_read * ($u.cache_read_input_tokens | n) + 5 * ($u.output_tokens | n)) * $in / prices.unit_price)};
  def billed: select(.type == "assistant" and (.message.usage | type) == "object" and .message.id != null and .message.model != "<synthetic>");'

_sizes() { # paths on stdin, NUL separated → "size<TAB>path"
  if stat -f %z / >/dev/null 2>&1; then xargs -0 stat -f "%z$(printf '\t')%N" 2>/dev/null
  else xargs -0 stat -c "%s$(printf '\t')%n" 2>/dev/null; fi
}

_session_files() { # transcript → NUL separated: it and its workers' files
  printf '%s\0' "$1"
  [ -d "${1%.jsonl}/subagents" ] && find "${1%.jsonl}/subagents" -type f -name '*.jsonl' -print0
  return 0
}

# Bytes of <file> up to <size> that are whole lines. The agent may be half way through writing one.
_whole_lines() { # file from size
  local part
  # Nearly always the last byte is a newline, and that check costs nothing.
  [ "$(tail -c +"$3" "$1" | head -c 1 | od -An -tu1 | tr -d ' \n')" = 10 ] && { echo "$3"; return; }
  part="$(tail -c +$(($2 + 1)) "$1" | head -c $(($3 - $2)) | tail -n 1 | wc -c | tr -d ' ')"
  echo $(($3 - part))
}

dir_lock() { # lock folder → 0 when held
  local i=0
  until mkdir "$1" 2>/dev/null; do
    i=$((i + 1))
    # A killed hook leaves its lock behind. No honest holder keeps one for a minute.
    [ -n "$(find "$1" -maxdepth 0 -mmin +1 2>/dev/null)" ] && rmdir "$1" 2>/dev/null && continue
    [ $i -gt 60 ] && return 1
    sleep 0.05
  done
}

# meter_session <transcript> <state file> [max age seconds]
# Reads only what was added since the last call. Prints the state's totals:
# {weighted, lead, workers_spend, workers, largest, largest_id, context, by_worker}
meter_session() {
  local t="$1" st="$2" age="${3:-0}" changed size path from upto rows
  [ -f "$t" ] || return 1
  mkdir -p "$(dirname "$st")" || return 1
  if [ "$age" -gt 0 ] && [ -f "$st" ] && [ $(( $(epoch) - $(jq -r '.at // 0' "$st" 2>/dev/null || echo 0) )) -lt "$age" ]; then
    meter_totals "$st"; return
  fi
  dir_lock "$st.lock" || { [ -f "$st" ] && meter_totals "$st"; return; }
  jq -e '.files' "$st" >/dev/null 2>&1 || echo '{"files":{}}' > "$st"
  changed="$(_session_files "$t" | _sizes | jq -rRn --slurpfile s "$st" \
    '[inputs | split("\t") | {size: (.[0] | tonumber), path: .[1]}] | .[]
     | ($s[0].files[.path].offset // 0) as $o | select(.size != $o)
     | [(if .size < $o then 0 else $o end), .size, .path] | @tsv')"
  rows="$st.rows.$$"; : > "$rows"
  while IFS="$(printf '\t')" read -r from size path; do
    [ -n "$path" ] || continue
    upto="$(_whole_lines "$path" "$from" "$size")"
    [ "$upto" -gt "$from" ] || continue
    tail -c +$((from + 1)) "$path" | head -c $((upto - from)) | { LC_ALL=C grep -a '"usage":{' || true; } \
      | jq -cR --arg p "$path" "$METER_JQ"' fromjson? | billed | row + {p: $p}' >> "$rows" 2>/dev/null || true
    jq -nc --arg p "$path" --argjson f "$from" --argjson u "$upto" '{p: $p, from: $f, upto: $u}' >> "$rows"
  done <<EOF
$changed
EOF
  # recent: the last ids of each file, because a reply's rows can straddle two reads.
  if jq -n --slurpfile s "$st" --arg lead "$t" --argjson now "$(epoch)" '
      reduce inputs as $r ($s[0];
        (.files[$r.p] // {offset: 0, w: 0, ctx: 0, recent: []}) as $f
        | if $r.upto then .files[$r.p] = ($f + {offset: $r.upto})
          else ([$f.recent[] | select(.[0] == $r.id) | .[1]] | first // 0) as $had
            | .files[$r.p] = ($f + {w: ($f.w + ([$r.w - $had, 0] | max)), ctx: $r.ctx,
                recent: (([$f.recent[] | select(.[0] != $r.id)] + [[$r.id, ([$r.w, $had] | max)]]) | .[-12:])}) end)
      | .lead = $lead | .at = $now' "$rows" > "$st.tmp" 2>/dev/null; then mv "$st.tmp" "$st"; else rm -f "$st.tmp"; fi
  rm -f "$rows"; rmdir "$st.lock" 2>/dev/null
  meter_totals "$st"
}

meter_totals() { # state file
  jq -c '.lead as $l | [.files | to_entries[] | select(.key != $l)
        | {key: (.key | split("/") | last | ltrimstr("agent-") | rtrimstr(".jsonl")), value: (.value | {w: (.w | round), ctx})}] as $ws
    | (($ws | max_by(.value.w)) // {key: null, value: {w: 0}}) as $big
    | {weighted: ([.files[].w] | add // 0 | round), lead: (.files[$l].w // 0 | round), workers_spend: ([$ws[].value.w] | add // 0),
       workers: ($ws | length), largest: $big.value.w, largest_id: $big.key, context: (.files[$l].ctx // 0), by_worker: ($ws | from_entries)}' "$1"
}

# A long transcript with no spend in it means the format changed under us. Say so, never "0 spent".
meter_blind() { # totals transcript
  [ "$(jq -r '.weighted' <<<"$1")" = 0 ] && [ "$(wc -c < "$2" | tr -d ' ')" -gt 2000000 ]
}

# A flight is every session run in that terminal, because /clear starts a new session id.
flight_spend() { # gate folder
  local f n=""
  for f in "$1"/meter/*.json; do
    [ -f "$f" ] && n="$n $(jq -r '[.files[].w] | add // 0 | round' "$f" 2>/dev/null)"
  done
  awk -v n="$n" 'BEGIN { k = split(n, a, " "); for (i = 1; i <= k; i++) t += a[i]; printf "%.0f\n", t }'
}
flight_budget() { # gate folder → 0 when there is none
  local b; b="$(jq -r '.budget' "$1/limits.json")"
  [ "$b" = 0 ] && { echo 0; return; }
  awk -v b="$b" '{ b += $1 } END { printf "%.0f\n", b }' "$1/fuel" 2>/dev/null || echo "$b"
}

_human() { # 1234567 → 1.2M
  awk -v n="${1:-0}" 'BEGIN { if (n >= 1e6) printf "%.1fM", n / 1e6; else if (n >= 1e3) printf "%.0fk", n / 1e3; else printf "%d", n }'
}

cmd_meter() {
  local t="${1:-}" st out
  [ -f "$t" ] || die "usage: fleet meter <transcript.jsonl> [--json]"
  st="$(mktemp -d "${TMPDIR:-/tmp}/fleet-meter.XXXXXX")"
  out="$(meter_session "$t" "$st/s.json")" || { rm -rf "$st"; die "could not read $t"; }
  rm -rf "$st"
  if [ "${2:-}" = --json ]; then printf '%s\n' "$out"; return; fi
  say "spend $(_human "$(jq .weighted <<<"$out")") weighted tokens · lead $(_human "$(jq .lead <<<"$out")") · $(jq .workers <<<"$out") workers $(_human "$(jq .workers_spend <<<"$out")") · largest worker $(_human "$(jq .largest <<<"$out")") · context $(_human "$(jq .context <<<"$out")")"
}

# Every session on this machine, heaviest first, whether or not the fleet started it.
cmd_spend() {
  local hours=24 json=0 unpriced tmp f since mins
  while [ $# -gt 0 ]; do case "$1" in
    --hours) hours="${2:-}"; shift ;; --json) json=1 ;; *) die "usage: fleet spend [--hours n] [--json]" ;; esac; shift; done
  case "$hours" in ''|*[!0-9]*|0) die "usage: fleet spend [--hours n] [--json]" ;; esac
  [ -d "$TRANSCRIPTS" ] || die "no transcripts at $TRANSCRIPTS"
  mins=$((hours * 60 + 1)); since=$(( $(epoch) - hours * 3600 ))
  since="$(date -u -r "$since" +%Y-%m-%dT%H:%M:%S 2>/dev/null || date -u -d "@$since" +%Y-%m-%dT%H:%M:%S)"
  tmp="$(mktemp -d "${TMPDIR:-/tmp}/fleet-spend.XXXXXX")"
  # Row: session, worker ("" = the lead), message id, time, weighted, context, model if it has no price
  find "$TRANSCRIPTS" -type f -name '*.jsonl' -mmin "-$mins" | while IFS= read -r f; do
    { LC_ALL=C grep -a -e '"usage":{' -e '"type":"custom-title"' "$f" || true; } | jq -rR --arg f "${f#"$TRANSCRIPTS"/}" --arg since "$since" "$METER_JQ"'
      fromjson? | ($f | split("/")) as $p | ($p[1] | rtrimstr(".jsonl")) as $sid
      | (if ($p | length) > 2 then ($p | last | rtrimstr(".jsonl")) else "" end) as $worker
      | if .type == "custom-title" then (if $worker == "" then ["T", $sid, .customTitle] else empty end)
        else billed | . as $r | select((.timestamp // "") >= $since) | row | ["R", $sid, $worker, .id, $r.timestamp, .w, .ctx, .unpriced] end
      | map(tostring | gsub("[\t\n\r]"; " ")) | join("\t")' 2>/dev/null || true
    printf 'P\t%s\t%s\n' "$(printf '%s' "${f#"$TRANSCRIPTS"/}" | cut -d/ -f2 | sed 's/\.jsonl$//')" "$(printf '%s' "${f#"$TRANSCRIPTS"/}" | cut -d/ -f1)"
  done > "$tmp/rows"
  # A forked or resumed session repeats older replies, so an id counts once on the whole machine.
  LC_ALL=C awk -F'\t' '
    $1 == "T" { title[$2] = $3; next }
    $1 == "P" { folder[$2] = $3; next }
    !($4 in w) { sid[$4] = $2; wk[$4] = $3 }
    $6 + 0 > w[$4] + 0 { w[$4] = $6 }
    $3 == "" && $5 >= at[$2] { at[$2] = $5; ctx[$2] = $7 }
    END {
      for (i in w) { s = sid[i]; tot[s] += w[i]; if (wk[i] != "") { ws[s] += w[i]; one[s SUBSEP wk[i]] += w[i] } }
      for (k in one) { split(k, a, SUBSEP); n[a[1]]++; if (one[k] > big[a[1]]) big[a[1]] = one[k] }
      for (s in tot) printf "%.0f\t%s\t%s\t%.0f\t%d\t%.0f\t%d\n", tot[s], s, (s in title ? title[s] : folder[s]), ws[s], n[s], big[s], ctx[s]
    }' "$tmp/rows" | sort -rn > "$tmp/out"
  unpriced="$(awk -F'\t' '$1 == "R" && $8 != "" { print $8 }' "$tmp/rows" | sort -u | paste -sd ' ' -)"
  if [ $json = 1 ]; then
    jq -Rn --argjson h "$hours" --arg u "$unpriced" '{schema: 1, hours: $h, unpriced_models: ($u | split(" ") | map(select(. != ""))), sessions: [inputs | split("\t") | {session: .[1], name: .[2], weighted: (.[0] | tonumber),
      workers_spend: (.[3] | tonumber), workers: (.[4] | tonumber), largest_worker: (.[5] | tonumber), context: (.[6] | tonumber)}]}
      | .weighted = ([.sessions[].weighted] | add // 0)' "$tmp/out"
  else
    awk -F'\t' -v h="$hours" '
      function hu(n) { return n >= 1e6 ? sprintf("%.1fM", n / 1e6) : sprintf("%.0fk", n / 1e3) }
      { r[NR] = $0; t += $1 }
      END { printf "SPEND · last %d hours · %s weighted tokens · %d sessions\n", h, hu(t), NR
        printf "%-30s %8s %6s %8s %8s %9s %8s\n", "SESSION", "SPEND", "SHARE", "WORKERS", "W-SHARE", "LARGEST-W", "CONTEXT"
        for (i = 1; i <= NR && i <= 25; i++) { split(r[i], a, "\t"); name = a[3]
          if (length(name) > 30) name = "…" substr(name, length(name) - 26)
          printf "%-30s %8s %5.0f%% %8d %7.0f%% %9s %8s\n", name, hu(a[1]), t ? 100 * a[1] / t : 0, a[5], a[1] ? 100 * a[4] / a[1] : 0, hu(a[6]), hu(a[7]) }
        if (NR > 25) printf "… and %d more\n", NR - 25 }' "$tmp/out"
    [ -n "$unpriced" ] && say "No price for: $unpriced. Counted at the default rate. Add it to $FLEET_KIT/prices.json"
  fi
  rm -rf "$tmp"
  return 0
}
