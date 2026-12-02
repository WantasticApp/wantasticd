#!/usr/bin/env bash
# Design §7 "Lab and simulation regression plan" gates, as pass/fail checks.
#   gates.sh [N]   (default N=6 trials per gate)
# P1 cellular-easy (EIM + EIF + 65 s timeout) vs home  -> plan rung4, N/N direct
# P2 cellular-PBA (1,024 block, APDF) vs home          -> plan birthday, >= 5/6
# P3 non-compliant symmetric random (21k) vs home      -> relay; every trial within the
#    §6 caps (K <= 256 primes, 4N <= 256 pool, + Rung 4 rounds and acks <= 32);
#    trials the 6-sample classifier misroutes to birthday are reported as WARN
# Poisoning arm (hard NAT confirms unsolicited inbound):
#   full-TTL priming -> 0/N ; low-TTL priming -> >= 5/6
set -euo pipefail
NATLAB=${NATLAB:-/natlab}
N=${1:-6}
OUT=$NATLAB/results/$(date +%Y%m%d-%H%M%S)-gates
mkdir -p "$OUT"
m() { local label=$1 pairs=$2; shift 2
  env "$@" "$NATLAB/matrix.sh" -n "$N" -j "$N" -l "$label" -o "$OUT/$label" -P "$pairs" >/dev/null; }
m P1 "eif:t=65,home"
m P2 "pba1024,home"
m P3 "sym21k,home"
m POISON-fullttl "home,pba1024:poison" NATLAB_PRIME_FULL_TTL=1
m POISON-lowttl "home,pba1024:poison"
cat "$OUT"/*/results.jsonl >"$OUT/results.jsonl"
"$NATLAB/bin/natlab" summarize -in "$OUT/results.jsonl" -csv "$OUT/results.csv" -md "$OUT/summary.md"
fail=0
check() { # check <label> <plan> <min ok> <max ok> [max punch pkts per side]
  local f="$OUT/$1/results.jsonl" ok plan maxp
  ok=$(jq -s '[.[] | select(.direct)] | length' "$f")
  plan=$(jq -rs '[.[] | (.a.strategy // .b.strategy)] | unique | join(",")' "$f")
  maxp=$(jq -s '[.[] | .a.punch_pkts, .b.punch_pkts] | max' "$f")
  local verdict=PASS
  [[ $plan == "$2" ]] || verdict=FAIL
  (( ok >= $3 && ok <= $4 )) || verdict=FAIL
  [[ -z ${5:-} ]] || (( maxp <= $5 )) || verdict=FAIL
  [[ $verdict == PASS ]] || fail=1
  printf '%-16s %s  plan=%s direct=%d/%d max_punch_pkts_per_side=%s\n' "$1" "$verdict" "$plan" "$ok" "$N" "$maxp"
}
{
  check P1 rung4 "$N" "$N"
  check P2 birthday $(( N - N / 6 )) "$N"
  # Plan check is relay; a misroute to birthday (classifier error) is a WARN, not a FAIL,
  # as long as every trial stays within the §6 caps.
  p3plan=relay
  [[ $(jq -s '[.[] | select(.a.strategy == "birthday")] | length' "$OUT/P3/results.jsonl") == 0 ]] ||
    p3plan=$(jq -rs '[.[] | (.a.strategy // .b.strategy)] | unique | join(",")' "$OUT/P3/results.jsonl")
  check P3 "$p3plan" 0 "$N" 288
  mis=$(jq -s '[.[] | select(.a.strategy == "birthday")] | length' "$OUT/P3/results.jsonl")
  (( mis == 0 )) || printf '%-16s WARN  %d/%d trials classified the 21k random range as edm-block (6-sample span <= 8,192) and ran birthday\n' P3 "$mis" "$N"
  check POISON-fullttl birthday 0 0
  check POISON-lowttl birthday $(( N - N / 6 )) "$N"
} >"$OUT/gates.txt" # not piped: a pipeline would run the block in a subshell and lose fail
cat "$OUT/gates.txt" "$OUT/summary.md"
exit $fail
