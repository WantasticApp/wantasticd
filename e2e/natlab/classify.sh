#!/usr/bin/env bash
# Phase 2 classification gate with the real wantasticd classifier: the
# WireGuard socket, receive hook, NatReport probe requests and allocation
# sample of internal/device/wireguard-go/device (TestNatlabClassify, built
# by `natlab.sh classify-bin`), against the lab observers. The coordinator
# stands in for the hub's observer: padded STUN on 198.51.100.11:3478 and
# filter probes from :3479 and :3490 (never from the STUN port).
#   classify.sh [N] [profile...]     N trials per profile (default 6)
# Side B is unused (public). Prints accuracy per profile; exit 1 if any
# profile is below its threshold.
set -euo pipefail
NATLAB=${NATLAB:-/natlab}
N=${1:-6}; shift || true
PROFILES=("$@")
(( ${#PROFILES[@]} )) || PROFILES=(public eif adf apdf home:poison home+eif seq seq:s=2 seq:noise=20
  pba1024 pba4032 home+pba1024 sym2k sym21k sym64k udpblock)
J=${NATLAB_JOBS:-8}
OUT=$NATLAB/results/$(date +%Y%m%d-%H%M%S)-classify
mkdir -p "$OUT"

expected() { # <profile> -> "<class> <filter>" the lab configures
  case $1 in
    public) echo "public eif" ;;
    eif) echo "eim eif" ;;
    adf) echo "eim adf" ;;
    apdf|home|home:poison|home+eif) echo "eim apdf" ;;
    seq*) echo "edm-seq apdf" ;;
    pba*|home+pba*|sym2k) echo "edm-block apdf" ;;
    sym21k|sym64k) echo "edm-wide apdf" ;;
    udpblock) echo "unknown unknown" ;;
    *) echo "? ?" ;;
  esac
}

run_one() { # run_one <id> <profile> <trial>
  local id=$1 profile=$2 trial=$3 coord line
  if ! "$NATLAB/lab.sh" up "$id" "$profile" public >/dev/null 2>"/tmp/natlab-up-$id.log"; then
    # Tagged like any result, so the summary counts it as a wrong answer.
    jq -nc --arg p "$profile" --argjson t "$trial" '{class:"error", filter:"lab up failed", profile:$p, trial:$t}'
    return
  fi
  ip netns exec "n${id}-core" "$NATLAB/bin/natlab" coord -once=false -timeout 60s >/dev/null 2>&1 &
  coord=$!
  sleep 0.2
  line=$(ip netns exec "n${id}-Ac" env NATLAB_SESSION="c$id-$trial" NATLAB_ROLE=a NATLAB_PORT_LO=20000 \
    NATLAB_PORT_HI=29999 NATLAB_PROFILE="$profile" timeout 60 "$NATLAB/bin/natlab-classify.test" \
    -test.run '^TestNatlabClassify$' -test.v 2>&1 | sed -n 's/.*NATLAB_RESULT //p' | tail -n 1)
  kill "$coord" 2>/dev/null || true
  wait "$coord" 2>/dev/null || true
  "$NATLAB/lab.sh" down "$id"
  [[ -n $line ]] || line='{"class":"error","filter":"error"}'
  jq -c --arg p "$profile" --argjson t "$trial" '. + {profile:$p, trial:$t}' <<<"$line"
}

id=100
for profile in "${PROFILES[@]}"; do
  for ((t = 1; t <= N; t++)); do
    id=$((id + 1))
    run_one "$id" "$profile" "$t" >>"$OUT/results.jsonl" &
    while (( $(jobs -rp | wc -l) >= J )); do sleep 0.2; done
  done
done
wait

fail=0
{
  printf '| Profile | Expected | Class correct | Filter correct | Both | Observed (class/filter: count) |\n|---|---|---|---|---|---|\n'
  for profile in "${PROFILES[@]}"; do
    read -r ec ef <<<"$(expected "$profile")"
    f="$OUT/results.jsonl"
    total=$(jq -s --arg p "$profile" '[.[] | select(.profile == $p)] | length' "$f")
    cok=$(jq -s --arg p "$profile" --arg c "$ec" '[.[] | select(.profile == $p and .class == $c)] | length' "$f")
    fok=$(jq -s --arg p "$profile" --arg x "$ef" '[.[] | select(.profile == $p and .filter == $x)] | length' "$f")
    both=$(jq -s --arg p "$profile" --arg c "$ec" --arg x "$ef" '[.[] | select(.profile == $p and .class == $c and .filter == $x)] | length' "$f")
    seen=$(jq -rs --arg p "$profile" '[.[] | select(.profile == $p) | "\(.class)/\(.filter)"] | group_by(.) | map("\(.[0]): \(length)") | join(", ")' "$f")
    printf '| %s | %s/%s | %d/%d | %d/%d | %d/%d | %s |\n' "$profile" "$ec" "$ef" "$cok" "$total" "$fok" "$total" "$both" "$total" "$seen"
    # Gate: every trial right, except the known classifier error rates of
    # design Rung 3b / natlab finding 5 (21k random range, seq with noise),
    # which must still be right in at least 5 of 6.
    need=$total
    case $profile in sym21k|seq:noise=*) need=$(( total - total / 6 )) ;; esac
    (( total > 0 && both >= need )) || fail=1
  done
} >"$OUT/summary.md" # not piped: a pipeline would run the block in a subshell and lose fail
cat "$OUT/summary.md"
echo "results: $OUT"
exit $fail
