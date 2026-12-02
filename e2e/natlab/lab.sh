#!/usr/bin/env bash
# natlab topology builder and single-trial runner. Runs as root inside the
# privileged lab container (see natlab.sh); every trial gets its own
# isolated set of network namespaces, so trials can run in parallel.
#
#   lab.sh up    <id> <profileA> <profileB>   build, print the namespace map
#   lab.sh down  <id>                          tear down
#   lab.sh trial <id> <profileA> <profileB> <label> <trial#>
#                build, run coord + both clients, print one JSON result line
#
# Topology (per trial):
#   clientA -> [A layers, inner..outer] -> inetA -> core -> inetB -> [B layers] -> clientB
# core hosts observer A 198.51.100.10 (control TCP :7000, UDP :3478) and
# observer B 198.51.100.11 (UDP :3478, :3479, calibration :3480-3489).
# Side A's outermost public address is 203.0.113.2, side B's 198.18.0.2.
#
# Side profile = layers joined by '+', innermost first, each
#   type[:opt[:opt...]]   options: t=<udp timeout s> q=<per-subscriber
#   conntrack quota> poison (unsolicited inbound is confirmed in conntrack,
#   so a later colliding outbound flow is remapped) s=<stride> noise=<flows/s>
#   off=<block grid offset> k=<block index>
# Types:
#   public          no NAT (client holds the public address)
#   eif             EIM mapping + endpoint-independent filtering (full cone)
#   adf             EIM + address-dependent filtering (restricted cone)
#   apdf | home     EIM + address-and-port-dependent filtering (port-restricted)
#   seq             EDM, sequential allocation (stride s, default 1), APDF
#   pba<SIZE>       EDM, random within one contiguous per-subscriber block,
#                   blocks on a grid from off (default 1024, RFC 7422), APDF
#   sym<R>          EDM, random-fully over R ports: sym2k sym21k sym64k, or
#                   sym<lo>-<hi>; APDF
#   udpblock        all UDP dropped (TCP passes, EIM)
#   v6fw            dual-stack: IPv4 EIM/APDF NAT plus routed IPv6 behind a
#                   stateful firewall (v6fw:eif = endpoint-independent v6)
#   nat64           IPv6-only client; tayga NAT64 + IPv4 masquerade (EIM)
# Pair scenarios (use as profileA, profileB ignored): hairpin-on, hairpin-off
# (both clients behind one EIM NAT that isolates subscribers).
set -euo pipefail

NATLAB=${NATLAB:-/natlab}
BIN=${NATLAB_BIN:-$NATLAB/bin/natlab}
DEFAULT_T=${NATLAB_UDP_TIMEOUT:-120}

die() { echo "lab.sh: $*" >&2; exit 2; }

ns_list() { ip netns list 2>/dev/null | awk '{print $1}' | grep -E "^n$1-" || true; }

down() {
  local id=$1 ns
  for ns in $(ns_list "$id"); do
    ip netns pids "$ns" 2>/dev/null | xargs -r kill -9 2>/dev/null || true
    ip netns del "$ns" 2>/dev/null || true
  done
}

mkns() {
  ip netns add "$1"
  ip -n "$1" link set lo up
  ip netns exec "$1" sysctl -qw net.ipv4.ip_forward=1 net.ipv4.conf.all.rp_filter=0 \
    net.ipv4.conf.default.rp_filter=0 net.ipv6.conf.all.forwarding=1 \
    net.ipv6.conf.all.accept_dad=0 net.ipv6.conf.default.accept_dad=0 >/dev/null
}

VETH=0
# link <ns1> <if1> <addr1|-> <ns2> <if2> <addr2|->
link() {
  VETH=$((VETH + 1))
  local t1="x${ID}a${VETH}" t2="x${ID}b${VETH}"
  ip link add "$t1" type veth peer name "$t2"
  ip link set "$t1" netns "$1"; ip link set "$t2" netns "$4"
  ip -n "$1" link set "$t1" name "$2"; ip -n "$4" link set "$t2" name "$5"
  [[ $3 == - ]] || ip -n "$1" addr add "$3" dev "$2"
  [[ $6 == - ]] || ip -n "$4" addr add "$6" dev "$5"
  ip -n "$1" link set "$2" up; ip -n "$4" link set "$5" up
}

opt() { # opt <layer-spec> <key> <default>
  local spec=$1 key=$2 def=$3 o
  IFS=: read -ra parts <<<"$spec"
  for o in "${parts[@]:1}"; do
    [[ $o == "$key" ]] && { echo 1; return; }
    [[ $o == "$key="* ]] && { echo "${o#*=}"; return; }
  done
  echo "$def"
}

# nat_layer <ns> <spec> <wan_ip> <inner_ip> <side 1|2>
nat_layer() {
  local ns=$1 spec=$2 wan=$3 inner=$4 side=$5
  local type=${spec%%:*} t q poison map="" pre="" fwd="" inp="" lo hi size off k nb s m i
  t=$(opt "$spec" t "$DEFAULT_T"); q=$(opt "$spec" q 0); poison=$(opt "$spec" poison 0)
  case $type in
    eif)
      map='oifname "wan" masquerade'
      pre="iifname \"wan\" ip daddr $wan meta l4proto udp dnat to $inner" ;;
    adf)
      map='oifname "wan" masquerade'
      pre="iifname \"wan\" ip daddr $wan ip saddr @adf meta l4proto udp dnat to $inner"
      fwd="iifname != \"wan\" oifname \"wan\" update @adf { ip daddr }" ;;
    apdf|home|nat64) map='oifname "wan" masquerade' ;;
    v6fw)
      map='oifname "wan" masquerade'
      # v6fw:v4sym makes the IPv4 side symmetric so only IPv6 can go direct.
      [[ $(opt "$spec" v4sym 0) == 1 ]] && map="oifname \"wan\" meta l4proto udp snat to $wan:1024-65535 fully-random
    oifname \"wan\" masquerade" ;;
    udpblock)
      map='oifname "wan" masquerade'
      fwd='meta l4proto udp drop' ;;
    seq)
      s=$(opt "$spec" s 1); m=4096
      local elems="" base=10000
      for ((i = 0; i < m; i++)); do elems+="$i : $((base + i * s)), "; done
      map="oifname \"wan\" meta l4proto udp snat to $wan : numgen inc mod $m map { ${elems%, } }
    oifname \"wan\" masquerade" ;;
    pba*)
      size=${type#pba}; [[ $size =~ ^[0-9]+$ ]] || die "bad pba size: $type"
      off=$(opt "$spec" off 1024)
      nb=$(( (65536 - off) / size )); (( nb > 0 )) || die "block $size does not fit"
      k=$(opt "$spec" k $((RANDOM % nb)))
      lo=$((off + k * size)); hi=$((lo + size - 1))
      map="oifname \"wan\" ip saddr $inner meta l4proto udp snat to $wan:$lo-$hi fully-random
    oifname \"wan\" masquerade"
      LAYER_INFO+="${ns}:block=$lo-$hi " ;;
    sym*)
      case ${type#sym} in
        2k) lo=40000; hi=42047 ;; 21k) lo=40000; hi=61000 ;; 64k) lo=1024; hi=65535 ;;
        *-*) lo=${type#sym}; hi=${lo#*-}; lo=${lo%-*} ;;
        *) die "bad sym range: $type" ;;
      esac
      map="oifname \"wan\" meta l4proto udp snat to $wan:$lo-$hi fully-random
    oifname \"wan\" masquerade"
      LAYER_INFO+="${ns}:range=$lo-$hi " ;;
    *) die "unknown layer type: $type" ;;
  esac
  if (( q > 0 )); then
    fwd+="
    iifname != \"wan\" oifname \"wan\" ct state new ct count over $q drop"
  fi
  (( poison )) || inp='iifname "wan" ct state new drop'
  ip netns exec "$ns" nft -f - <<EOF
table ip lab {
  set adf { type ipv4_addr; flags timeout; timeout ${t}s; }
  chain c_pre { type nat hook prerouting priority dstnat; policy accept;
    $pre
  }
  chain c_post { type nat hook postrouting priority srcnat; policy accept;
    $map
  }
  chain c_fwd { type filter hook forward priority filter; policy accept;
    $fwd
  }
  chain c_in { type filter hook input priority filter; policy accept;
    $inp
  }
}
EOF
  ip netns exec "$ns" sysctl -qw net.netfilter.nf_conntrack_udp_timeout="$t" \
    net.netfilter.nf_conntrack_udp_timeout_stream="$t" >/dev/null
  local noise; noise=$(opt "$spec" noise 0)
  if [[ $noise != 0 ]]; then
    local nn="n${ID}-z${side}"
    mkns "$nn"
    link "$ns" nz 10.99.$side.1/24 "$nn" lan 10.99.$side.2/24
    ip -n "$nn" route add default via 10.99.$side.1
    ip netns exec "$nn" "$BIN" noise -rate "$noise" >/dev/null 2>&1 &
    disown
  fi
}

# side <A|B> <profile>: builds client + layers, attaches to inet<side>.
side() {
  local S=$1 prof=$2 n=1 pub gw inet j ns prev inner spec v6=0 nat64=0
  [[ $S == A ]] && { n=1; pub=203.0.113.2; gw=203.0.113.1; inet="n${ID}-iA"; }
  [[ $S == B ]] && { n=2; pub=198.18.0.2; gw=198.18.0.1; inet="n${ID}-iB"; }
  local c="n${ID}-${S}c"
  mkns "$c"
  if [[ $prof == public ]]; then
    link "$inet" "dn$S" "$gw/24" "$c" wan "$pub/24"
    ip -n "$c" route add default via "$gw"
    eval "LAYERS_$S=0 OUTER_$S=$c NAT64_$S=0"
    return
  fi
  IFS=+ read -ra layers <<<"$prof"
  local L=${#layers[@]}
  [[ $prof == *v6fw* ]] && v6=1
  [[ $prof == *nat64* ]] && nat64=1
  if (( nat64 )); then
    (( L == 1 )) || die "nat64 must be the only layer"
  fi
  for ((j = 1; j <= L; j++)); do mkns "n${ID}-${S}$j"; done
  # client <-> L1
  if (( nat64 )); then
    link "n${ID}-${S}1" lan - "$c" lan -
    ip -n "n${ID}-${S}1" -6 addr add "2001:db8:$n:1::1/64" dev lan nodad
    ip -n "$c" -6 addr add "2001:db8:$n:1::2/64" dev lan nodad
    ip -n "$c" -6 route add default via "2001:db8:$n:1::1"
  else
    link "n${ID}-${S}1" lan "10.$n.0.1/24" "$c" lan "10.$n.0.2/24"
    ip -n "$c" route add default via "10.$n.0.1"
  fi
  for ((j = 1; j < L; j++)); do
    link "n${ID}-${S}$((j + 1))" lan "100.$((64 + n)).$j.1/24" "n${ID}-${S}$j" wan "100.$((64 + n)).$j.2/24"
    ip -n "n${ID}-${S}$j" route add default via "100.$((64 + n)).$j.1"
  done
  link "$inet" "dn$S" "$gw/24" "n${ID}-${S}$L" wan "$pub/24"
  ip -n "n${ID}-${S}$L" route add default via "$gw"
  for ((j = 1; j <= L; j++)); do
    spec=${layers[$((j - 1))]}
    if (( j == 1 )); then inner=10.$n.0.2; else inner=100.$((64 + n)).$((j - 1)).2; fi
    local wan=100.$((64 + n)).$j.2; (( j == L )) && wan=$pub
    nat_layer "n${ID}-${S}$j" "$spec" "$wan" "$inner" "$n"
  done
  if (( v6 )); then
    (( L == 1 )) || die "v6fw must be the only layer"
    local fw="n${ID}-${S}1"
    ip -n "$fw" -6 addr add "2001:db8:$n:1::1/64" dev lan nodad
    ip -n "$c" -6 addr add "2001:db8:$n:1::2/64" dev lan nodad
    ip -n "$c" -6 route add default via "2001:db8:$n:1::1"
    ip -n "$fw" -6 addr add "2001:db8:$n::2/64" dev wan nodad
    ip -n "$inet" -6 addr add "2001:db8:$n::1/64" dev "dn$S" nodad
    ip -n "$fw" -6 route add default via "2001:db8:$n::1"
    ip -n "$inet" -6 route add "2001:db8:$n:1::/64" via "2001:db8:$n::2"
    local v6drop='iifname "wan" ct state new drop'
    [[ $(opt "${layers[0]}" eif 0) == 1 ]] && v6drop=''
    ip netns exec "$fw" nft -f - <<EOF
table ip6 fw6 {
  chain c_fwd { type filter hook forward priority filter; policy accept;
    ct state established,related accept
    $v6drop
  }
}
EOF
  fi
  if (( nat64 )); then
    local gwns="n${ID}-${S}1"
    mkdir -p "/tmp/tayga-$ID-$S"
    cat >"/tmp/tayga-$ID-$S/tayga.conf" <<EOF
tun-device nat64
ipv4-addr 192.168.255.1
prefix 64:ff9b::/96
ipv6-addr 2001:db8:$n:ff::1
dynamic-pool 192.168.255.0/24
wkpf-strict no
data-dir /tmp/tayga-$ID-$S
EOF
    ip netns exec "$gwns" tayga -c "/tmp/tayga-$ID-$S/tayga.conf" --mktun >/dev/null
    ip -n "$gwns" link set nat64 up
    ip -n "$gwns" addr add 192.168.255.254/32 dev nat64 2>/dev/null || true
    ip -n "$gwns" route add 192.168.255.0/24 dev nat64
    ip -n "$gwns" -6 route add 64:ff9b::/96 dev nat64
    ip netns exec "$gwns" tayga -c "/tmp/tayga-$ID-$S/tayga.conf" >/dev/null 2>&1
  fi
  eval "LAYERS_$S=$L OUTER_$S=n${ID}-${S}$L NAT64_$S=$nat64"
}

hairpin() {
  local mode=$1 h="n${ID}-H" ca="n${ID}-Ac" cb="n${ID}-Bc" t=$DEFAULT_T
  mkns "$h"; mkns "$ca"; mkns "$cb"
  link "$h" lanA 10.1.0.1/24 "$ca" lan 10.1.0.2/24
  link "$h" lanB 10.2.0.1/24 "$cb" lan 10.2.0.2/24
  link "n${ID}-iA" dnA 203.0.113.1/24 "$h" wan 203.0.113.2/24
  ip -n "$ca" route add default via 10.1.0.1
  ip -n "$cb" route add default via 10.2.0.1
  ip -n "$h" route add default via 203.0.113.1
  local pre="" post=""
  if [[ $mode == on ]]; then
    pre='iifname { "lanA", "lanB" } ip daddr 203.0.113.2 udp dport 20000-29999 dnat to 10.1.0.2
    iifname { "lanA", "lanB" } ip daddr 203.0.113.2 udp dport 30000-39999 dnat to 10.2.0.2'
    post='oifname { "lanA", "lanB" } ct status dnat ip saddr 10.0.0.0/8 snat to 203.0.113.2'
  fi
  ip netns exec "$h" nft -f - <<EOF
table ip lab {
  chain c_pre { type nat hook prerouting priority dstnat; policy accept;
    $pre
  }
  chain c_post { type nat hook postrouting priority srcnat; policy accept;
    oifname "wan" masquerade
    $post
  }
  chain c_fwd { type filter hook forward priority filter; policy accept;
    iifname "lanA" oifname "lanB" ct status dnat accept
    iifname "lanB" oifname "lanA" ct status dnat accept
    iifname "lanA" oifname "lanB" drop
    iifname "lanB" oifname "lanA" drop
  }
  chain c_in { type filter hook input priority filter; policy accept;
    iifname "wan" ct state new drop
  }
}
EOF
  ip netns exec "$h" sysctl -qw net.netfilter.nf_conntrack_udp_timeout="$t" \
    net.netfilter.nf_conntrack_udp_timeout_stream="$t" >/dev/null
  LAYERS_A=1 LAYERS_B=1 OUTER_A=$h OUTER_B=$h NAT64_A=0 NAT64_B=0
}

up() {
  ID=$1; local pa=$2 pb=$3
  LAYER_INFO=""
  down "$ID"
  mkns "n${ID}-core"; mkns "n${ID}-iA"; mkns "n${ID}-iB"
  ip -n "n${ID}-core" addr add 198.51.100.10/32 dev lo
  ip -n "n${ID}-core" addr add 198.51.100.11/32 dev lo
  ip -n "n${ID}-core" -6 addr add 2001:db8:ffff::10/128 dev lo nodad
  link "n${ID}-core" ta 10.255.1.1/30 "n${ID}-iA" tocore 10.255.1.2/30
  link "n${ID}-core" tb 10.255.2.1/30 "n${ID}-iB" tocore 10.255.2.2/30
  ip -n "n${ID}-core" -6 addr add fd00:1::1/64 dev ta nodad
  ip -n "n${ID}-iA" -6 addr add fd00:1::2/64 dev tocore nodad
  ip -n "n${ID}-core" -6 addr add fd00:2::1/64 dev tb nodad
  ip -n "n${ID}-iB" -6 addr add fd00:2::2/64 dev tocore nodad
  ip -n "n${ID}-iA" route add default via 10.255.1.1
  ip -n "n${ID}-iB" route add default via 10.255.2.1
  ip -n "n${ID}-iA" -6 route add default via fd00:1::1
  ip -n "n${ID}-iB" -6 route add default via fd00:2::1
  ip -n "n${ID}-core" route add 203.0.113.0/24 via 10.255.1.2
  ip -n "n${ID}-core" route add 198.18.0.0/24 via 10.255.2.2
  ip -n "n${ID}-core" -6 route add 2001:db8:1::/48 via fd00:1::2
  ip -n "n${ID}-core" -6 route add 2001:db8:2::/48 via fd00:2::2
  case $pa in
    hairpin-on) hairpin on ;;
    hairpin-off) hairpin off ;;
    *) side A "$pa"; side B "$pb" ;;
  esac
  for c in "n${ID}-Ac" "n${ID}-Bc"; do
    ip netns exec "$c" nft -f - <<'EOF'
table inet cnt {
  counter udpout { }
  chain out { type filter hook output priority filter; policy accept;
    meta nfproto ipv4 meta l4proto udp ip daddr != { 198.51.100.10, 198.51.100.11 } counter name udpout
    meta nfproto ipv6 meta l4proto udp ip6 daddr != { 64:ff9b::c633:640a, 64:ff9b::c633:640b } counter name udpout
  }
}
EOF
  done
}

counter() { ip netns exec "$1" nft -j list counter inet cnt udpout 2>/dev/null |
  jq '[.nftables[] | select(.counter) | .counter.packets][0] // 0'; }

trial() {
  local id=$1 pa=$2 pb=$3 label=$4 n=$5
  local tmp="/tmp/natlab-$id"; rm -rf "$tmp"; mkdir -p "$tmp"
  up "$id" "$pa" "$pb"
  local session="$id-$n-$RANDOM"
  local deadline=${NATLAB_DEADLINE:-12s} dbd=${NATLAB_DB_DEADLINE:-30s}
  local ctimeout=$(( ${dbd%s} + 60 ))
  ip netns exec "n${id}-core" "$BIN" coord -timeout "${ctimeout}s" >"$tmp/coord.json" 2>"$tmp/coord.log" &
  local coord=$!
  sleep 0.2
  local cmd_a=${NATLAB_CLIENT_A:-"$BIN peer"} cmd_b=${NATLAB_CLIENT_B:-"$BIN peer"}
  local r ns lo hi ttl cmd extra
  for r in a b; do
    if [[ $r == a ]]; then ns="n${id}-Ac"; lo=20000; hi=29999; ttl=$((LAYERS_A + 1)); cmd=$cmd_a; extra=$NAT64_A
    else ns="n${id}-Bc"; lo=30000; hi=39999; ttl=$((LAYERS_B + 1)); cmd=$cmd_b; extra=$NAT64_B; fi
    local env64=()
    (( extra )) && env64=(NATLAB_NAT64=64:ff9b:: "NATLAB_COORD=[64:ff9b::c633:640a]:7000")
    ip netns exec "$ns" env NATLAB_SESSION="$session" NATLAB_ROLE=$r NATLAB_PORT_LO=$lo NATLAB_PORT_HI=$hi \
      NATLAB_PRIME_TTL=$ttl NATLAB_DEADLINE="$deadline" NATLAB_DB_DEADLINE="$dbd" "${env64[@]}" \
      $cmd >"$tmp/$r.log" 2>&1 &
    disown
  done
  wait "$coord" || true
  sleep 0.3
  local wa wb ca cb
  wa=$(counter "n${id}-Ac"); wb=$(counter "n${id}-Bc")
  ca=$(ip netns exec "$OUTER_A" conntrack -C 2>/dev/null || echo -1)
  cb=$(ip netns exec "$OUTER_B" conntrack -C 2>/dev/null || echo -1)
  local line; line=$(tail -n 1 "$tmp/coord.json")
  if [[ -z $line ]]; then
    line='{"session":"'"$session"'","direct":false,"ttd_ms":-1,"fallback":"error","note":"no coordinator result"}'
  fi
  jq -c --arg pa "$pa" --arg pb "$pb" --arg label "$label" --argjson trial "$n" \
    --argjson wa "${wa:-0}" --argjson wb "${wb:-0}" --argjson ca "$ca" --argjson cb "$cb" --arg li "$LAYER_INFO" \
    '. + {profile_a:$pa, profile_b:$pb, label:$label, trial:$trial, wire_udp_a:$wa, wire_udp_b:$wb,
          ct_nat_a:$ca, ct_nat_b:$cb, layer_info:$li}' <<<"$line"
  if [[ -n ${NATLAB_KEEP_LOGS:-} ]]; then mkdir -p "$NATLAB_KEEP_LOGS/$session"; cp "$tmp"/*.log "$NATLAB_KEEP_LOGS/$session/"; fi
  down "$id"
  pkill -f "tayga-$id-" 2>/dev/null || true
  rm -rf "$tmp" "/tmp/tayga-$id-A" "/tmp/tayga-$id-B"
}

case ${1:-} in
  up) [[ $# -ge 4 ]] || die "usage: up <id> <profileA> <profileB>"; up "$2" "$3" "$4"
      ip netns list | grep "^n$2-" | sort; echo "layers A=$LAYERS_A B=$LAYERS_B $LAYER_INFO" ;;
  down) down "$2" ;;
  trial) [[ $# -ge 6 ]] || die "usage: trial <id> <pA> <pB> <label> <n>"; ID=$2; trial "$2" "$3" "$4" "$5" "$6" ;;
  *) sed -n '2,40p' "$0"; exit 2 ;;
esac
