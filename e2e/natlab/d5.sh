#!/usr/bin/env bash
# Owner decision D5: hard<->hard "double-block" punching, measured.
#   d5.sh [N] [BUDGET]     (defaults: N=6 trials, BUDGET=1024 packets/side)
# Both sides are endpoint-dependent with APDF filtering. Side a primes K
# ports of b's learned window at low TTL from one socket; side b then sends
# M packets over a's learned window at full TTL, one shuffled pass per fresh
# socket. Model: P = 1 - exp(-K_in * M_in / (R_a * R_b)), where K_in/M_in are
# the packets that land inside the real blocks and fit under the quota.
# BUDGET = 1,024 matches design §6's cap of 1,024 distinct destination ports
# per device per hour; the per-agent bucket stays at 100 pps.
# Quota q = per-subscriber conntrack limit at the CGN (RFC 6888 REQ-4):
# q=R is a strict one-block subscriber, q=2R the design's D5 precondition.
set -euo pipefail
NATLAB=${NATLAB:-/natlab}
N=${1:-6}
BUDGET=${2:-1024}
OUT=$NATLAB/results/$(date +%Y%m%d-%H%M%S)-d5
mkdir -p "$OUT"
pairs=""
for r in 256 512 1024 4032; do
  pairs+="pba$r:q=$r,pba$r:q=$r pba$r:q=$((2 * r)),pba$r:q=$((2 * r)) "
done
pairs+="sym2k,sym2k sym21k,sym21k sym64k,sym64k"
NATLAB_DB_BUDGET=$BUDGET "$NATLAB/matrix.sh" -n "$N" -j "${J:-6}" -s doubleblock -l "d5-budget$BUDGET" \
  -o "$OUT" -P "$pairs" >/dev/null
# Per-config table with the model next to the measurement.
jq -rs '
  group_by(.profile_a)[] |
  { p: .[0].profile_a, n: length, ok: ([.[] | select(.direct)] | length),
    pest: ([.[] | .a.p_est] | add / length),
    k: ([.[] | .a.k] | add / length), m: ([.[] | .a.m] | add / length),
    wa: ([.[] | (.a.win_hi - .a.win_lo + 1)] | add / length),
    pkts: ([.[] | .a.punch_pkts + .b.punch_pkts] | add / length),
    pkts_ok: ([.[] | select(.direct) | .a.punch_pkts + .b.punch_pkts] | if length > 0 then add / length else null end),
    ttd: ([.[] | select(.direct) | .ttd_ms] | sort | if length > 0 then .[length / 2 | floor] else null end),
    ct: ([.[] | .ct_nat_b] | max) } |
  "| \(.p) | \(.ok)/\(.n) | \(.pest * 100 | round)% | \(.wa | round) | \(.k | round) | \(.m | round) | \(.pkts | round) | \(.pkts_ok // "-" | if type == "number" then round else . end) | \(.ttd // "-") | \(.ct) |"
' "$OUT/results.jsonl" >"$OUT/d5-rows.md"
{
  echo "| profile (both sides) | direct | model P (learned windows, no quota) | learned window | K primes | M sweep | punch pkts/trial (both) | pkts/trial when direct | p50 ms to direct | max conntrack entries at sweeper CGN |"
  echo "|---|---|---|---|---|---|---|---|---|---|"
  cat "$OUT/d5-rows.md"
} | tee "$OUT/d5.md"
