# natlab — NAT simulation lab for P2P traversal

A reusable lab for the P2P traversal phases in
`ISPApp-TunnelHub/docs/p2p-traversal-design-2026-12.md`. It builds real Linux NATs
(nftables + conntrack in network namespaces) inside one throwaway privileged
container, runs two clients through them, and records direct success,
time-to-direct, packets sent and relay fallback per trial. It is the "natlab"
that design §7 asks to have in-repo before it gates anything. It is a
rebuild: the November scratchpad lab was lost, and its findings are in
`memory/project_cgnat_lab_finding.md`.

The container runs with `--network none`. Nothing leaves the VM and nothing
touches production.

## Quick start (macOS + OrbStack, or any Docker host)

```sh
cd e2e/natlab
./natlab.sh build        # cross-compile tool/ for linux, build the 25 MB alpine image
./natlab.sh gates        # design §7 regression gates (P1/P2/P3 + poisoning arm), ~2 min
./natlab.sh d5 6 1024    # hard<->hard double-block sweep, 6 trials/config, 1,024 pkts/side
./natlab.sh matrix -n 3 -j 8 -l baseline -p "eif apdf pba1024 sym64k"   # all pairs, 3 trials each
./natlab.sh shell        # poke around: /natlab/lab.sh up 1 home+pba1024 apdf
./natlab.sh clean        # remove the image and bin/
```

`natlab.sh` starts OrbStack (`orb start`) if Docker is not answering. It does
not stop OrbStack afterwards, because other work may be using it. On a Linux
host, run `lab.sh`/`matrix.sh` directly as root with `NATLAB=$PWD`.

Results go to `results/<timestamp>-<label>/`:
- `results.jsonl`: one line per trial, holding the coordinator's verdict, both sides' reports, wire counters and conntrack counts;
- `results.csv`: one row per trial;
- `summary.md`: per pair, the direct rate, p50/p95 time-to-direct, packets per trial and relay fallback.

## Layout

| File | Role |
|---|---|
| `natlab.sh` | Host entry point: build, then run things in a fresh `--privileged --network none` container. |
| `Dockerfile` | alpine 3.20 + nftables, iproute2, conntrack-tools, jq, tayga (edge/testing). No Go toolchain. |
| `lab.sh` | Topology builder and single-trial runner (`up` / `down` / `trial`). |
| `matrix.sh` | Runs pairs of profiles × N trials in parallel; writes jsonl/csv/md. |
| `gates.sh` | Design §7 gates as PASS/FAIL. |
| `d5.sh` | Owner decision D5: double-block sweep with the model beside each measurement. |
| `classify.sh` | Phase 2 classification gate with wantasticd's real classifier (see (c) below). |
| `tool/` | `natlab` binary: its own `go.mod`, standard library only, never imported by wantasticd. |

## Topology

```
clientA -> [A layers, inner..outer] -> inetA -> core -> inetB -> [B layers] -> clientB
                                                 |
                       observer A 198.51.100.10 (UDP 3478; control TCP 7000)  ~ the LB
                       observer B 198.51.100.11 (UDP 3478, 3479, 3480-3489)   ~ hub STUN ports P1/P2
```

- Side A's outermost public address is 203.0.113.2 and side B's is 198.18.0.2. Inner links are 10.S.0.0/24 and 100.(64+S).j.0/24.
- `inetA`/`inetB` are real forwarding hops. A low-TTL prime sent with TTL = layers + 1 crosses the side's own NATs (so it installs filter state there) and dies at `inet`. It never reaches the other side. In this topology the 3d calibration finds exactly that TTL.
- Each trial gets its own namespaces (`n<id>-*`) with identical addressing, so `-j` trials run in parallel without interfering.
- Clients bind to ports 20000-29999 (side a) and 30000-39999 (side b).

## Side profiles

A side profile lists its layers innermost first, joined with `+`. Options follow the type, separated by `:`.

| Profile | Mapping | Filtering | Implementation |
|---|---|---|---|
| `public` | none | none | client holds the public address |
| `eif` | EIM (port-preserving) | endpoint-independent (full cone) | masquerade + blanket UDP DNAT of the public IP to the inner host |
| `adf` | EIM | address-dependent | masquerade; outbound adds `ip daddr` to a timed set; inbound from a set member is DNATed |
| `apdf` / `home` | EIM | address-and-port-dependent (port-restricted) | plain masquerade (conntrack is natively EIM+APDF for one client) |
| `seq[:s=N]` | EDM, sequential, stride N (default 1) | APDF | `snat to IP : numgen inc mod 4096 map {i : 10000 + i*N}`; one counter shared by every flow through the NAT |
| `seq:noise=L` | as above, plus "other subscribers" | APDF | a noise netns behind the same NAT opens L new flows/s (the λ of Rung 6a) |
| `pba<SIZE>` | EDM, random within one contiguous block | APDF | `snat to IP:lo-hi fully-random` per subscriber. Blocks sit on a grid from `off=` (default 1024, the RFC 7422 offset), the block index is random per trial (`k=` to pin it), so `pba4032` is the RFC 7422 4032@1024 layout. |
| `sym2k`, `sym21k`, `sym64k`, `sym<lo>-<hi>` | EDM, random-fully over the range | APDF | `fully-random` SNAT over 40000-42047, 40000-61000 or 1024-65535 |
| `udpblock` | EIM | all UDP dropped (TCP passes) | forward drop |
| `v6fw[:eif][:v4sym]` | dual-stack: IPv4 EIM NAT plus routed IPv6 | IPv6 stateful (APDF; `:eif` = open) | `v4sym` makes the IPv4 side symmetric, so only IPv6 (Rung 1) can go direct |
| `nat64` | IPv6-only client; NAT64 + IPv4 masquerade (EIM, RFC 6146) | APDF | tayga (`wkpf-strict no`, because lab addresses are TEST-NETs) |

Options that apply to every layer:

| Option | Effect | Default |
|---|---|---|
| `t=<s>` | UDP mapping timeout, both conntrack timers, per netns | 120 s, the RFC 4787 floor; also `NATLAB_UDP_TIMEOUT` |
| `q=<n>` | per-subscriber conntrack quota (`ct count over n drop`), the CGN port limit of RFC 6888 REQ-4 | off |
| `poison` | the NAT keeps conntrack state for unsolicited inbound packets (Linux confirms it on local delivery + ICMP), so a later outbound flow that collides is remapped. This reproduces the "Mac left as :9837 instead of :31000" router. Without it, unsolicited inbound is dropped before confirmation. | off |

Stacked NATs are written with `+`: `home+pba1024` is a home NAT behind a PBA CGN, and `pba1024+pba4032` is double CGN.

Pair scenarios: `hairpin-on,x` / `hairpin-off,x` put both clients behind one EIM NAT that isolates subscribers from each other. They can reach each other only by hairpinning through the public IP.

## Clients (pluggable)

`NATLAB_CLIENT_A` / `NATLAB_CLIENT_B` are commands that run in each client namespace. They receive `NATLAB_SESSION`, `NATLAB_ROLE` (a|b), `NATLAB_PORT_LO/HI`, `NATLAB_PRIME_TTL` (layers + 1), `NATLAB_DEADLINE`, and `NATLAB_NAT64`/`NATLAB_COORD` on IPv6-only sides. Every other `NATLAB_*` variable passes through from the host. A client talks JSON lines to the coordinator at 198.51.100.10:7000:

- `hello {session, role}`
- `info {data}`, forwarded to the peer
- `ready`; the coordinator answers `go {t0}` once both sides are ready
- `event` / `relay`, forwarded to the peer
- `probe {from, to, txid}`: the coordinator sends one unsolicited UDP packet from an observer address
- `direct` (first authenticated packet from the peer); the coordinator sends `done` once both sides have reported it
- `result {data}`: the coordinator then prints the combined line

### (a) `natlab peer` — the strategy bench (default)

It implements the design's ladder so each strategy can be validated alone:

- **Rung 3 classification.** 3a uses two observers. 3e runs the filter test before anything is sent to observer B (EIF, then ADF vs APDF via port P2). 3b takes a 6-socket allocation sample and classifies it as stride / block / wide, with λ. 3d calibrates the prime TTL the way the design describes it: send TTL=t toward observer B, then ask the coordinator for a packet from that port. By default each step uses a fresh observer port; `NATLAB_CALIB_SAME_PORT=1` uses one port for every step, as the design text says.
- **Rung 4.** Ordered rounds at 0, 50, 100, 150, 200, 300, 450, 700, 1000, 1500, 2000 ms, then 1/s. The LAN candidate is tried only when both sides share an egress IP. Triggered acks are limited to 10/s per source.
- **Rung 5.** Low-TTL priming from the main socket.
- **Rung 6a.** Prediction: a 2-socket re-sample, W = e_last + s·j, |W| ≤ 64, sent through the coordinator. The easy side primes W, then the hard side sends.
- **Rung 7.** Bounded birthday: N = min(32, span/16), or 64 when span ≥ 2,048; K = min(256, ⌈2.303·R/N⌉); P_est = 1 − e^(−NK/R); it runs only when P_est ≥ 0.5. The hard side sends from N fresh sockets in waves at +0, +500, +1000 and +2000 ms, triggered by `primeDone`.
- **D5 double-block** (below).
- **Planner.** The same deterministic `decide()` runs on both sides (strategy table of §3.3, simplified). `NATLAB_STRATEGY` forces one of `rung4 | rung4-ordered | predict | birthday | doubleblock | none`.
- **Pacing.** Everything is paced by the §2.0 per-agent token bucket: 100 pps, burst 20, refilled in 10 ms steps (`NATLAB_PPS` changes the rate).
- **Punches** are 18-byte HMAC'd packets. "Direct" means each side received an authenticated packet from the other.

Other knobs: `NATLAB_DESIGN_3E=1` (3e probe from B:P1 exactly as the design text says), `NATLAB_CALIB_SAME_PORT=1`, `NATLAB_RUNG4_PRIME=1` (low-TTL Rung 4 opener, see findings), `NATLAB_K`, `NATLAB_N`, `NATLAB_DB_BUDGET`, `NATLAB_DB_MAX_R`, `NATLAB_PRIME_FULL_TTL=1` (the poisoning arm), `NATLAB_VERBOSE=1`, and `NATLAB_KEEP_LOGS=/natlab/results/dbg` (keeps the per-trial client and coordinator logs).

### (b) Real wantasticd code — `natlab wrap-p2p-peer`

```sh
./natlab.sh p2p-peer    # builds e2e/netns-p2p-peer (wireguard-go P2P client) into bin/
NATLAB_CLIENT_A="/natlab/bin/natlab wrap-p2p-peer" NATLAB_CLIENT_B="/natlab/bin/natlab wrap-p2p-peer" \
  ./natlab.sh matrix -n 3 -l wantasticd -P "apdf,apdf eif,pba1024"
```

The adapter learns the reflexive address the way today's hub does: one observer request from the exact listen port before the WireGuard bind takes it. It then starts `netns-p2p-peer`, swaps keys through the coordinator, POSTs the PunchRelay to the peer's `/relay`, and polls `/status` for `direct`. Packets are counted on the wire (nft counter on the client's UDP egress, observers excluded), so the comparison with the bench is fair. Until wantasticd has the Phase 2 observers, only today's legacy logic is exercised. Any other binary can be plugged in the same way through a small adapter that speaks the JSON-lines protocol above.

### (c) Phase 2 classification with the real client — `natlab.sh classify`

```sh
./natlab.sh classify-bin            # go test -c of internal/device/wireguard-go/device for linux
./natlab.sh classify 6              # 16 profiles x 6 trials; or: classify 24 sym21k seq:noise=20
```

`classify.sh` builds each profile on side A (side B is unused), runs the coordinator in the core
namespace and `natlab-classify.test -test.run TestNatlabClassify` in the client namespace. That
test is wantasticd's own classification path: a WireGuard device on a port in 20000-29999, the
STUN hook in its bind, padded STUN from the WireGuard socket (`p2p_stun.go`), the filter-probe
NatReports (`p2p_phase2.go`), the Rung 3b sample from fresh sockets and `classifyNATv2`
(`p2p_classify.go`). The coordinator plays the hub's observer: it answers padded STUN on
198.51.100.11:3478 and sends the Rung 3e probes, STUN-formatted, from :3479 and :3490, so no probe
ever comes from the port the client queries (finding 1 below). Probes go to the mapping observer A
saw, as the hub sends them to the balancer-observed address. The script prints class/filter
accuracy per profile and fails when a profile is below 6/6 (5/6 for `sym21k` and
`seq:noise=20`, the known Rung 3b error cases).

Results (`results/*-classify`, 2 Dec 2026): every profile 6/6 on class and filter (public, eif, adf,
apdf, home:poison, home+eif, seq, seq:s=2, seq:noise=20, pba1024, pba4032, home+pba1024, sym2k,
sym21k, sym64k, udpblock). In a 24-trial rerun, `sym21k` read as `edm-block` 2/24 (4/24 in an
earlier run; a 6-sample span under 8,192 ports, finding 5, predicted ≈3.7%); `seq:noise=20`,
`sym2k`, `pba4032`, `home:poison` and `adf` were 24/24. `seq:noise=20` needed the "whole strides with strangers between" rule in
`analyzeAllocation`: by the 4-of-5 rule alone it read as `edm-block` 5/6.

## Results (run 2 Dec 2026, OrbStack on Apple silicon, kernel 7.2.12-orbstack)

Raw data is in `results/` (each run has a `results.jsonl`, `results.csv` and `summary.md`). Times count from the coordinator's `go`, i.e. after classification. Pacing everywhere is the §2.0 bucket: 100 pps, burst 20.

### Gates (design §7) — `results/*-gates`, 6 trials each

| Gate | Result |
|---|---|
| P1 cellular-easy (`eif:t=65` vs home) → direct | PASS, plan rung4, 6/6, ≤2 punch packets per side |
| P2 cellular-PBA (`pba1024` vs home) → birthday ≥5/6 | PASS, 6/6, p50 ≈ 0.8 s, ≤96 packets per side |
| P3 symmetric 21k (`sym21k` vs home) → relay within budget | PASS, 0/6 direct, ≤21 packets per side. The plan must be relay; a misroute to birthday (a classifier error, see finding 5) prints WARN and is checked only against the §6 caps. An earlier development run, whose results were discarded, misrouted 1/6. |
| Poisoning arm, full-TTL priming → 0/N | PASS, 0/6 |
| Poisoning arm, low-TTL priming → ≥5/6 | PASS, 5/6 |

### Baseline matrix (`-s auto`): 17 profiles, all 153 unordered pairs × 3 = 459 trials — `results/*-baseline`

By pair class (classes as measured by Rung 3, not as configured):

| Pair class | Direct | p50 ms | p95 ms | Punch packets per trial (both sides) | ... when direct | Relay fallback OK |
|---|---|---|---|---|---|---|
| easy ↔ easy (public / EIM, incl. NAT64, stacked home+eif) | 63/63 (100%) | 0 | 2 | 3 | 3 | 63/63 |
| easy (public/EIF/ADF) ↔ any hard | 90/90 (100%) | 0 | 51 | 3 | 3 | 90/90 |
| easy (APDF) ↔ edm-seq (Rung 6a predict) | 15/15 (100%) | 1 | 29 | 13 | 13 | 15/15 |
| easy (APDF) ↔ edm-block (Rung 7 birthday) | 45/57 (79%) | 1094 | 1733 | 154 | 139 | 57/57 |
| easy (APDF) ↔ edm-wide | 0/18 (relay by plan) | – | – | 45 | – | 18/18 |
| hard ↔ hard | 6/162 (4%; doubleblock when both windows ≤ 1,024) | 9892 | 15599 | 101 | 804 | 162/162 |
| both dual-stack IPv6, IPv4 symmetric (`v6fw:v4sym`) | 3/3 via IPv6 (Rung 1) | 1 | 3 | 5 | 5 | 3/3 |
| one side UDP-blocked | 0/51 (Rung 8 not in tool) | – | – | 0 | – | 51/51 |

Selected pairs (full table in `summary.md`), as direct / p50 ms / punch packets per trial:
- `apdf` ↔ `pba256`: 3/3, 405, 77
- `apdf` ↔ `pba1024`: 3/3, 637, 104
- `apdf` ↔ `pba4032`: 2/3, 1861, 250
- `apdf` ↔ `sym2k`: 3/3, 1406, 180 (the 2,048-port random range classifies as `edm-block`)
- `apdf` ↔ `home+pba1024`: 3/3, 531, 100
- `apdf` ↔ `pba1024+pba4032` (double CGN): 3/3, 1334, 171
- `apdf` ↔ `seq:noise=20`: 3/3, 22, 24
- `apdf` ↔ `sym64k`: 0/3, relay, 41

**Legacy ordering for comparison** (`-s rung4-ordered`, no prediction or priming; `results/*-legacy-rung4`):
- 0/3 against every hard profile (seq, seq+noise, pba256/1024/4032, sym2k, sym64k, home+pba1024), at about 41 packets per trial.
- hairpin-on: 3/3. hairpin-off: 0/3 → relay.
- The ladder's Rungs 5-7 are what turn APDF ↔ hard from 0% into 79-100%.

**Real wireguard-go P2P code** through the `wrap-p2p-peer` hook (`results/*-wantasticd-wrap`, 2 trials each):
- apdf↔apdf, eif↔apdf and home+eif↔apdf are direct in about 56-108 ms (status is polled every 50 ms), at about 14 wire packets.
- apdf↔pba1024 and apdf↔sym64k: 0/2, relay, about 140 wire packets per trial.
- This binary was built from the wantasticd working tree on 2 Dec 2026, which included another agent's uncommitted `p2p_*.go` edits. Rebuild with `./natlab.sh p2p-peer` before relying on these numbers.

### D5: hard↔hard double-block — `results/*-d5`, 6 trials per row

Strategy: side a primes K ports of b's learned window from one socket at TTL = layers+1. Then side b sends M packets over a's learned window at full TTL, one shuffled pass per fresh socket.

Polite budget:
- K ≤ 1,024 and M = 1,024 per side, which is design §6's cap of 1,024 distinct destination ports per device-hour;
- 100 pps;
- 30 s deadline.

`q` is the per-subscriber conntrack quota at the CGN.

Two models are shown:
- **client model**: 1 − e^(−K·M/(W_a·W_b)) with the learned windows. This is what a client can compute.
- **true model**: the same formula restricted to the packets that land inside the real blocks and fit under the quota.

| Both sides | Direct | Client model | True model | Learned window (mean) | Packets/trial | Packets when direct | ms to direct, p50 (min-max) | Sweeper CGN entries (max) |
|---|---|---|---|---|---|---|---|---|
| pba256, q=256 | 5/6 | 98% | 52% | 253 | 538 | 381 | 3786 (2566-3830) | 256 = quota exhausted |
| pba256, q=512 | 4/6 | 82% | 65% | 246 | 730 | 535 | 5121 (3474-7279) | 512 = quota exhausted |
| pba512, q=512 | 2/6 | 84% | 55% | 567 | 1346 | 898 | 9185 (7959-9185) | 512 = quota exhausted |
| pba512, q=1024 | 3/6 | 85% | 75% | 534 | 1184 | 859 | 9258 (5444-9985) | 1024 |
| pba1024, q=1024 | 4/6 | 61% | 52% | 1025 | 1685 | 1527 | 14986 (13383-16644) | 1024 = quota exhausted |
| pba1024, q=2048 | 4/6 | 62% | 50% | 1003 | 1277 | 988 | 10059 (8610-10162) | 1033 |
| pba4032 (RFC 7422), q=4032 | 0/6 | 6% | 5% | 4185 | 2048 | – | – | 1033 |
| pba4032, q=8064 | 0/6 | 6% | 5% | 4628 | 2048 | – | – | 1033 |
| sym2k | 0/6 | 27% | 17% | 1954 | 2003 | – | – | 1033 |
| sym21k | 0/6 | 0% | 0% | 20694 | 2048 | – | – | 1033 |
| sym64k | 0/6 | 0% | 0% | 57427 | 2048 | – | – | 1033 |

Pooled over the 36 trials with R ≤ 1,024, the true model predicts 20.9 successes and 22 were measured. The lab reproduces P = 1 − e^(−K_in·M_in/(R_a·R_b)).

What this means for D5:
- **Hard↔hard works only for small blocks, and only part of the time.** With the polite budget, the measured rate is about 33-83% (pooled 22/36) for blocks of 256-1,024. It is **0%** for the RFC 7422 4,032-port block and for every random range (2k/21k/64k). Those must fall back to relay, and the fallback worked in 66/66 trials.
- **It is slow.** Successes take 3.8 s (R=256), about 9 s (R=512) and 10-15 s (R=1,024) at 100 pps. R=1,024 with q=R exceeds the 12 s attempt window. A D5 rung needs its own window (about 20-30 s) with the relay carrying traffic meanwhile.
- **Each success costs 380-1,530 packets.** In the worst case the sweeper sends 1,024 distinct destination ports in about 10 s, i.e. the whole hourly §6 allowance in one attempt.
- **Collateral damage, the D5 blocker.** With a quota equal to the block (q=R, the normal PBA case), the sweep **exhausts the subscriber's entire CGN quota** (256/512/1,024 of 256/512/1,024 entries) for the mapping lifetime of at least 120 s. During that time every other new flow from that subscriber is dropped, including other pairs, which violates "must not affect other pairs". Making D5 safe needs a quota estimate. The client cannot measure the quota today, so a hard cap such as M ≤ R/4 would be required, and that brings P down to roughly 1 − e^(−1/4) ≈ 22% for R ≤ 512.
- **The client's own P_est is optimistic** (98% vs 52% true for pba256 q=256), for two reasons. The 6-sample window under-covers the block (70-100% coverage), and quota is invisible to the client. The auto-planner's gate of P_est ≥ 0.5 therefore admits attempts whose true P is about 0.5. Gate D5 on a calibrated estimate (for example a 0.6 discount), not on the raw formula.

### Other findings from this lab

1. **3e as written misclassifies EIM routers that keep state for unsolicited inbound packets** (`results/*-poison3e-*`, 3/3 each):
   - The design sends the unsolicited EIF probe from observer B:**P1** and then runs 3a against B:P1. On a `poison` router the probe confirms a conntrack entry, so the 3a request collides and is remapped. A≠B, and a port-preserving EIM NAT is classified `edm-wide` → relay.
   - With the probes sent from B ports that 3a never uses (P2, then a third port P3), it classifies `eim/apdf` and birthday succeeds 3/3. **Design change: observer B needs three ports**, or P1 must never be the 3e source.
2. **3d "ascending t with the same C" fails on the same routers.** The first, too-short step lets the hub's return packet poison C, so every later step is remapped and calibration never succeeds (3/3). It is worse than that:
   - Linux NAT reuses an existing mapping for the same internal source (`find_appropriate_src`), so once one flow was remapped to :9009, **every new flow from the WireGuard socket left as :9009**. The hub-observed endpoint (:20682) went stale and birthday failed 3/3 even with the right TTL.
   - Rule for the design: never let a packet arrive *before* our own outbound on any (observer, port) we will later send to. Use a fresh C per step.
3. **Simultaneous Rung 4 fails against poisoning routers, even EIM↔EIM** (`results/*-rung4prime0`: home↔home:poison 1/6, poison↔poison 0/6). Whichever packet arrives first poisons the far router.
   - Opening Rung 4 with one low-TTL punch per target at t=0, then full TTL from +100 ms (`NATLAB_RUNG4_PRIME=1`), gives 6/6 and 6/6 (`results/*-rung4prime1`). The cost is one packet per target and 100 ms.
   - It needs `ttl_prime`, which is only known on calibrated EIM sides. Candidate for Phase 1/3.
4. **Full-TTL priming against a poisoning CGN is 0/6, low-TTL 5/6.** This reproduces the lost lab's finding with the mechanism visible: full-TTL primes confirm entries on the hard NAT, and its allocator then never picks exactly the primed ports.
5. **The 6-sample classifier has small but real error rates:**
   - A 21,001-port random range shows a span ≤ 8,192 with probability ≈ 3.7% per sample (6·r⁵ − 5·r⁶, r = 0.39), giving `edm-block` and a birthday attempt within the caps. It was seen 1/6 in a discarded development gate run.
   - A 256-port block can make both observers see the same port (probability 1/R), so 3a reports `eim`. It was seen 1/66 in D5, where the primer then had K=1.
   - `seq` with λ = 20 flows/s sometimes classifies as `edm-block`.
6. **IPv6 Rung 1 rescues IPv4 hard↔hard:** `v6fw:v4sym` pairs were direct 3/3 over IPv6 while IPv4 was symmetric on both sides. NAT64 sides (tayga + masquerade) behave as EIM/APDF, as RFC 6146 requires, and pair like any easy side.

## Limits of the simulation compared with real carriers

- **Linux conntrack stands in for every NAT.** Real CGNs (Huawei/Cisco/A10 PBA, UPF-integrated NAT) and home routers have their own allocation and filtering code. Profiles reproduce the classes the design reasons about, not any particular vendor. None of the profiles is calibrated against a real capture. The only real sample is still the Maroc Telecom side (EIM, port-preserving, 12/12), and inwi stays an assumption (`memory/project_cgnat_lab_finding.md`).
- **Port reuse.** Linux `fully-random` may give the same external port to flows toward different destinations. A port-counting CGN would not, so the lab is slightly optimistic about block capacity. The `q=` quota limits mapping *count*, not distinct ports.
- **EIF/ADF only on port-preserving EIM layers.** The inbound DNAT assumes the external port equals the inner port. An EDM layer with EIF filtering (an RFC 6888 REQ-7 CGN that randomizes ports) is not modelled.
- **No loss, jitter or RTT.** Links are veth with sub-millisecond RTT. Time-to-direct is therefore pure pacing and protocol: it counts from the coordinator's `go`, after classification, and the hub signalling RTT that the design's Δt̂ budgets for is not included. Real RTT widens the Rung 6a window (λ·Δt) and lets the hard side's mappings age.
- **Everything else is quiet.** There is no other traffic on the CGN except the optional `noise=` subscriber (λ), and no concurrent sessions eating the block quota.
- **Topology-known prime TTL.** Calibration (3d) works only on EIM sides. EDM sides (D5 primers) fall back to `layers + 1`, which a real client does not know.
- **IDS/abuse detection is not modelled.** "Polite" means the design's §6 caps (100 pps, ≤1,024 distinct destination ports per hour). Whether a carrier flags 1,024 ports in 10 s is unknown.
- **The client is a bench, not wantasticd.** Punches are 18-byte HMAC packets, there is no WireGuard handshake, and the plan is a simplified §3.3. Real-code checks go through the `wrap-p2p-peer` hook.
- **TCP simultaneous open (Rung 8) is not implemented.** The `udpblock` profile only proves relay fallback.
- **The gate is still the canary.** Design §7: "No success claim is made from simulation alone". This lab narrows the hypotheses; canary funnel data decides.
