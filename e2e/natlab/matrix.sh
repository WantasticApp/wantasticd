#!/usr/bin/env bash
# Profile matrix runner (inside the lab container). Runs every unordered pair
# of the given side profiles N times, in parallel, and writes
#   <out>/results.jsonl  one combined line per trial
#   <out>/results.csv    per-trial CSV
#   <out>/summary.md     aggregate table (direct rate, time-to-direct, packets)
#
#   matrix.sh [-n N] [-j PARALLEL] [-o OUTDIR] [-s STRATEGY] [-l LABEL]
#             [-p "prof1 prof2 ..."] [-P "pa,pb pa,pb ..."]
#
# -p builds all unordered pairs of the listed profiles; -P gives explicit pairs.
# The client is pluggable: NATLAB_CLIENT_A / NATLAB_CLIENT_B (command run in
# the client netns; default "/natlab/bin/natlab peer"). Any NATLAB_* variable
# in the environment reaches the clients (see tool/peer.go flags).
set -euo pipefail
NATLAB=${NATLAB:-/natlab}
N=3 J=4 OUT="" LABEL=baseline PROFILES="" PAIRS=""
while getopts "n:j:o:s:l:p:P:" o; do
  case $o in
    n) N=$OPTARG ;; j) J=$OPTARG ;; o) OUT=$OPTARG ;; s) export NATLAB_STRATEGY=$OPTARG ;;
    l) LABEL=$OPTARG ;; p) PROFILES=$OPTARG ;; P) PAIRS=$OPTARG ;;
    *) sed -n '2,16p' "$0"; exit 2 ;;
  esac
done
OUT=${OUT:-$NATLAB/results/$(date +%Y%m%d-%H%M%S)-$LABEL}
mkdir -p "$OUT/trials"
if [[ -z $PAIRS ]]; then
  read -ra ps <<<"${PROFILES:?need -p or -P}"
  for ((i = 0; i < ${#ps[@]}; i++)); do
    for ((k = i; k < ${#ps[@]}; k++)); do PAIRS+="${ps[$i]},${ps[$k]} "; done
  done
fi
jobs="$OUT/jobs.txt"; : >"$jobs"
id=$(( (RANDOM % 50) * 100 + 100 ))
for pair in $PAIRS; do
  for ((t = 1; t <= N; t++)); do
    id=$((id + 1)); echo "$id ${pair%,*} ${pair#*,} $t" >>"$jobs"
  done
done
total=$(wc -l <"$jobs")
echo "natlab: $total trials, $J parallel, label=$LABEL strategy=${NATLAB_STRATEGY:-auto} -> $OUT" >&2
export LABEL OUT NATLAB
xargs -P "$J" -L 1 sh -c '
  "$NATLAB/lab.sh" trial "$0" "$1" "$2" "$LABEL" "$3" >"$OUT/trials/$0.json" 2>"$OUT/trials/$0.err" || true
  printf "." >&2' <"$jobs"
echo >&2
cat "$OUT"/trials/*.json >"$OUT/results.jsonl" 2>/dev/null || true
"$NATLAB/bin/natlab" summarize -in "$OUT/results.jsonl" -csv "$OUT/results.csv" -md "$OUT/summary.md"
# Keep only error logs that have content.
find "$OUT/trials" -name '*.err' -empty -delete
rm -f "$jobs"
cat "$OUT/summary.md"
