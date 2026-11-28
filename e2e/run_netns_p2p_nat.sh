#!/usr/bin/env bash
# Linux-only privileged integration fixture. Two real WireGuard P2P clients
# punch through two and three independent iptables NAT layers respectively.
# The tiny HTTP control API only supplies coordinator PunchRelay metadata;
# the punch MAC and WireGuard handshake travel over the real translated UDP.
set -euo pipefail

if [[ $(uname -s) != Linux || $(id -u) != 0 ]]; then
  echo 'Requires Linux root (or a privileged Linux container).' >&2
  exit 2
fi
for tool in ip iptables curl jq python3; do
  command -v "$tool" >/dev/null || { echo "Missing $tool" >&2; exit 2; }
done
mode=${1:-allow}
if [[ $mode != allow && $mode != block ]]; then
  echo 'Usage: run_netns_p2p_nat.sh [allow|block]' >&2
  exit 2
fi
repo=$(cd "$(dirname "$0")/.." && pwd)
temp=$(mktemp -d)
suffix=$(( $$ % 10000 ))
prefix="wp${suffix}"
names=("${prefix}ao" "${prefix}ai" "${prefix}ap" "${prefix}bo" "${prefix}bm" "${prefix}bi" "${prefix}bp")
peer_a_pid= peer_b_pid=
root_forward=$(sysctl -n net.ipv4.ip_forward)
cleanup() {
  [[ -z $peer_a_pid ]] || kill "$peer_a_pid" 2>/dev/null || true
  [[ -z $peer_b_pid ]] || kill "$peer_b_pid" 2>/dev/null || true
  iptables -D FORWARD -i "ar${suffix}" -o "br${suffix}" -j DROP 2>/dev/null || true
  iptables -D FORWARD -i "br${suffix}" -o "ar${suffix}" -j DROP 2>/dev/null || true
  iptables -D FORWARD -i "ar${suffix}" -o "br${suffix}" -j ACCEPT 2>/dev/null || true
  iptables -D FORWARD -i "br${suffix}" -o "ar${suffix}" -j ACCEPT 2>/dev/null || true
  for ns in "${names[@]}"; do ip netns del "$ns" 2>/dev/null || true; done
  ip link del "ar${suffix}" 2>/dev/null || true
  ip link del "br${suffix}" 2>/dev/null || true
	  sysctl -q -w "net.ipv4.ip_forward=$root_forward" 2>/dev/null || true
  rm -rf "$temp"
}
trap cleanup EXIT
sysctl -q -w net.ipv4.ip_forward=1
for ns in "${names[@]}"; do ip netns add "$ns"; ip -n "$ns" link set lo up; done
ao=${names[0]} ai=${names[1]} ap=${names[2]}
bo=${names[3]} bm=${names[4]} bi=${names[5]} bp=${names[6]}

netcmd() {
  local ns=$1; shift
  if [[ $ns == root ]]; then "$@"; else ip netns exec "$ns" "$@"; fi
}
link() {
  local left=$1 left_if=$2 left_addr=$3 right=$4 right_if=$5 right_addr=$6
  ip link add "$left_if" type veth peer name "$right_if"
  [[ $left == root ]] || ip link set "$left_if" netns "$left"
  [[ $right == root ]] || ip link set "$right_if" netns "$right"
  netcmd "$left" ip addr add "$left_addr" dev "$left_if"
  netcmd "$right" ip addr add "$right_addr" dev "$right_if"
  netcmd "$left" ip link set "$left_if" up
  netcmd "$right" ip link set "$right_if" up
}
link root "ar${suffix}" 198.18.1.1/30 "$ao" wan0 198.18.1.2/30
link "$ao" lan0 100.70.1.1/30 "$ai" wan0 100.70.1.2/30
link "$ai" lan0 10.1.0.1/30 "$ap" wan0 10.1.0.2/30
link root "br${suffix}" 198.18.2.1/30 "$bo" wan0 198.18.2.2/30
iptables -I FORWARD -i "ar${suffix}" -o "br${suffix}" -j ACCEPT
iptables -I FORWARD -i "br${suffix}" -o "ar${suffix}" -j ACCEPT
link "$bo" lan0 100.80.1.1/30 "$bm" wan0 100.80.1.2/30
link "$bm" lan0 100.81.1.1/30 "$bi" wan0 100.81.1.2/30
link "$bi" lan0 10.2.0.1/30 "$bp" wan0 10.2.0.2/30

for entry in "$ao:198.18.1.1" "$ai:100.70.1.1" "$ap:10.1.0.1" \
             "$bo:198.18.2.1" "$bm:100.80.1.1" "$bi:100.81.1.1" "$bp:10.2.0.1"; do
  ns=${entry%%:*}; gateway=${entry#*:}
  ip -n "$ns" route add default via "$gateway"
done
for ns in "$ao" "$ai" "$bo" "$bm" "$bi"; do
  netcmd "$ns" sysctl -q -w net.ipv4.ip_forward=1
  netcmd "$ns" iptables -P FORWARD ACCEPT
  netcmd "$ns" iptables -t nat -A POSTROUTING -o wan0 -j MASQUERADE
done
# Make the two observed coordinator endpoints deterministic. Linux MASQUERADE
# may otherwise remap a colliding source port (as real NATs do); the fixture
# has no live coordinator/STUN service to tell peers that remapped port.
for entry in "$ai:100.70.1.2:42001" "$ao:198.18.1.2:42001" \
             "$bi:100.81.1.2:42002" "$bm:100.80.1.2:42002" "$bo:198.18.2.2:42002"; do
  ns=${entry%%:*}; rest=${entry#*:}; public_ip=${rest%%:*}; port=${rest##*:}
  netcmd "$ns" iptables -t nat -I POSTROUTING 1 -o wan0 -p udp --sport "$port" \
    -j SNAT --to-source "$public_ip:$port"
done
if [[ $mode == block ]]; then
  # The peers can still reach a coordinator; only direct inter-site UDP is off.
  netcmd "$ao" iptables -I FORWARD -p udp -d 198.18.2.2 --dport 42002 -j DROP
  netcmd "$bo" iptables -I FORWARD -p udp -d 198.18.1.2 --dport 42001 -j DROP
fi

# Establish the expected NAT behavior before involving WireGuard. Both sockets
# bind the exact ports the encrypted peers will use; a unidirectional test
# would only prove outbound routing, not reverse conntrack translation.
cat >"$temp/udp_probe.py" <<'PY'
import select
import socket
import sys
import time

local, port, remote, remote_port = sys.argv[1], int(sys.argv[2]), sys.argv[3], int(sys.argv[4])
sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
sock.bind((local, port))
deadline = time.monotonic() + 5
received = False
while time.monotonic() < deadline:
    sock.sendto(b"wantastic-netns-probe", (remote, remote_port))
    ready, _, _ = select.select([sock], [], [], 0.05)
    if ready:
        data, addr = sock.recvfrom(256)
        if data == b"wantastic-netns-probe" and not received:
            print(f"received from {addr[0]}:{addr[1]}", flush=True)
            received = True
if not received:
    print("no reverse UDP", flush=True)
sys.exit(0 if received else 1)
PY
trace_a= trace_b=
trace_pids=()
if command -v tcpdump >/dev/null; then
  netcmd "$ao" tcpdump -n -i wan0 -l 'udp and (port 42001 or port 42002)' >"$temp/trace-a.txt" 2>&1 & trace_a=$!
  netcmd "$bo" tcpdump -n -i wan0 -l 'udp and (port 42001 or port 42002)' >"$temp/trace-b.txt" 2>&1 & trace_b=$!
  for entry in "$bo:lan0:bo-lan" "$bm:wan0:bm-wan" "$bm:lan0:bm-lan" \
               "$bi:wan0:bi-wan" "$bi:lan0:bi-lan" "$bp:wan0:bp-wan"; do
    ns=${entry%%:*}; rest=${entry#*:}; iface=${rest%%:*}; label=${rest##*:}
    netcmd "$ns" tcpdump -n -i "$iface" -l 'udp and (port 42001 or port 42002)' >"$temp/trace-$label.txt" 2>&1 & trace_pids+=("$!")
  done
fi
if [[ $mode == allow ]]; then
  # Hold cross-site packets briefly while both sides open outbound mappings.
  # Otherwise the first inbound packet can create a local conntrack flow
  # before the opposite side has its DNAT mapping.
  iptables -I FORWARD 1 -i "ar${suffix}" -o "br${suffix}" -j DROP
  iptables -I FORWARD 1 -i "br${suffix}" -o "ar${suffix}" -j DROP
fi
netcmd "$ap" python3 "$temp/udp_probe.py" 10.1.0.2 42001 198.18.2.2 42002 >"$temp/probe-a.txt" 2>&1 & probe_a=$!
netcmd "$bp" python3 "$temp/udp_probe.py" 10.2.0.2 42002 198.18.1.2 42001 >"$temp/probe-b.txt" 2>&1 & probe_b=$!
if [[ $mode == allow ]]; then
  sleep 0.5
  iptables -D FORWARD -i "ar${suffix}" -o "br${suffix}" -j DROP
  iptables -D FORWARD -i "br${suffix}" -o "ar${suffix}" -j DROP
fi
probe_a_ok=false; probe_b_ok=false
if wait "$probe_a"; then probe_a_ok=true; fi
if wait "$probe_b"; then probe_b_ok=true; fi
[[ -z $trace_a ]] || kill "$trace_a" 2>/dev/null || true
[[ -z $trace_b ]] || kill "$trace_b" 2>/dev/null || true
for pid in "${trace_pids[@]}"; do kill "$pid" 2>/dev/null || true; done
echo "Plain UDP: A=$probe_a_ok B=$probe_b_ok"
if [[ $mode == allow && ( $probe_a_ok != true || $probe_b_ok != true ) ]]; then
  cat "$temp/probe-a.txt" "$temp/probe-b.txt" >&2
  for trace in "$temp"/trace-*.txt; do
    a_to_b=$(grep -c '198.18.1.2.42001 > 198.18.2.2.42002' "$trace" || true)
    b_to_a=$(grep -c '198.18.2.2.42002 > 198.18.1.2.42001' "$trace" || true)
    echo "${trace##*/}: A→B=$a_to_b B→A=$b_to_a" >&2
  done
  iptables -nvL FORWARD | head -n 7 >&2
  ip route get 198.18.2.2 >&2
  ip neigh show dev "br${suffix}" >&2
  netcmd "$bo" conntrack -L -p udp 2>/dev/null | head -n 12 >&2 || true
  for ns in "$bm" "$bi"; do netcmd "$ns" conntrack -L -p udp 2>/dev/null | head -n 4 >&2 || true; done
  for trace in "$temp"/trace-bo-lan.txt "$temp"/trace-bm-lan.txt "$temp"/trace-bi-lan.txt "$temp"/trace-bp-wan.txt; do
    echo "${trace##*/} raw:" >&2
    grep ' IP ' "$trace" | tail -n 3 >&2 || true
  done
  echo 'FAIL: plain UDP cannot cross the nested NAT topology' >&2
  exit 1
fi
if [[ $mode == block && ( $probe_a_ok == true || $probe_b_ok == true ) ]]; then
  echo 'FAIL: plain UDP crossed the blocked direct path' >&2
  exit 1
fi

peer_bin=${P2P_PEER_BIN:-$temp/netns-p2p-peer}
if [[ ! -x $peer_bin ]]; then
  (cd "$repo" && CGO_ENABLED=0 go build -o "$peer_bin" ./e2e/netns-p2p-peer)
fi
ip netns exec "$ap" "$peer_bin" -listen-port 42001 >"$temp/a.log" 2>&1 & peer_a_pid=$!
ip netns exec "$bp" "$peer_bin" -listen-port 42002 >"$temp/b.log" 2>&1 & peer_b_pid=$!
for attempt in {1..50}; do
  if netcmd "$ap" curl -fsS --max-time 1 http://127.0.0.1:9191/status >"$temp/a.json" 2>/dev/null &&
     netcmd "$bp" curl -fsS --max-time 1 http://127.0.0.1:9191/status >"$temp/b.json" 2>/dev/null; then break; fi
  sleep 0.1
done
jq -e '.public_key and .port == 42001' "$temp/a.json" >/dev/null
jq -e '.public_key and .port == 42002' "$temp/b.json" >/dev/null
key_a=$(jq -r .public_key "$temp/a.json")
key_b=$(jq -r .public_key "$temp/b.json")
nonce=$(od -An -tx1 -N8 /dev/urandom | tr -d ' \n')
jq -n --arg key "$key_b" --arg nonce "$nonce" \
  '{id:2002,public_key:$key,observed:"198.18.2.2:42002",local:"10.2.0.2:42002",assigned_ip:"10.255.0.2",nonce:$nonce}' >"$temp/to-a.json"
jq -n --arg key "$key_a" --arg nonce "$nonce" \
  '{id:2001,public_key:$key,observed:"198.18.1.2:42001",local:"10.1.0.2:42001",assigned_ip:"10.255.0.1",nonce:$nonce}' >"$temp/to-b.json"
netcmd "$ap" curl -fsS -X POST -H 'Content-Type: application/json' --data-binary @"$temp/to-a.json" http://127.0.0.1:9191/relay
netcmd "$bp" curl -fsS -X POST -H 'Content-Type: application/json' --data-binary @"$temp/to-b.json" http://127.0.0.1:9191/relay

direct=false
for attempt in {1..100}; do
  state_a=$(netcmd "$ap" curl -fsS --max-time 1 'http://127.0.0.1:9191/status?id=2002' | jq -r .direct)
  state_b=$(netcmd "$bp" curl -fsS --max-time 1 'http://127.0.0.1:9191/status?id=2001' | jq -r .direct)
  if [[ $state_a == true && $state_b == true ]]; then direct=true; break; fi
  sleep 0.2
done
if [[ $mode == allow && $direct != true ]]; then
  cat "$temp/a.log" "$temp/b.log" >&2
  if command -v conntrack >/dev/null; then
    for ns in "$ai" "$ao" "$bi" "$bm" "$bo"; do
      echo "NAT mappings in $ns:" >&2
      netcmd "$ns" conntrack -L -p udp 2>/dev/null | grep -E '42001|42002' | head -n 8 >&2 || true
    done
  fi
  echo 'FAIL: encrypted P2P path did not establish across double/triple NAT' >&2
  exit 1
fi
if [[ $mode == block && $direct == true ]]; then
  echo 'FAIL: direct P2P unexpectedly established despite inter-site UDP block' >&2
  exit 1
fi
echo "PASS: mode=$mode double/triple NAT, direct=$direct; encrypted P2P outcome verified"
