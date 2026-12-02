package device

import (
	"bytes"
	"crypto/rand"
	"encoding/binary"
	"net"
	"sync"
	"testing"
	"time"

	"wantastic-agent/internal/device/wireguard-go/conn"
)

// holePunchSend is one punch holePunch handed to the bind.
type holePunchSend struct {
	at  time.Time
	dst string
}

// runHolePunch drives the real holePunch loop for run with plan's targets,
// recording (and dropping) every punch it sends. It returns the sends and
// the time just before the loop started.
func runHolePunch(t *testing.T, plan punchPlan, run time.Duration) ([]holePunchSend, time.Time) {
	t.Helper()
	packet := make([]byte, 45)
	binary.LittleEndian.PutUint32(packet, MessageP2PType)
	packet[4] = P2PSubtypePunchPacket
	if _, err := rand.Read(packet[5:]); err != nil {
		t.Fatal(err)
	}
	var mu sync.Mutex
	var sends []holePunchSend
	bind := &lossyBind{Bind: conn.NewDefaultBind()}
	bind.drop = func(buf []byte, ep conn.Endpoint) bool {
		if !bytes.Equal(buf, packet) {
			return false
		}
		mu.Lock()
		sends = append(sends, holePunchSend{at: time.Now(), dst: ep.DstToString()})
		mu.Unlock()
		return true
	}
	var coordinator NoisePrivateKey
	if _, err := rand.Read(coordinator[:]); err != nil {
		t.Fatal(err)
	}
	node := newE2ENode(t, "punch", coordinator.publicKey(), net.IPv4(10, 255, 255, 1), bind)
	c := node.client

	session := &P2PSession{TargetID: 77, done: make(chan struct{})}
	job := p2pPunchJob{peerID: 77, session: session, packet: packet, reflexiveDelay: plan.reflexiveDelay}
	job.targets, job.held, job.primaryCount = c.parsePlanTargets(plan)
	if len(job.targets) != len(plan.targets) {
		t.Fatalf("parsed %d of %d targets", len(job.targets), len(plan.targets))
	}
	start := time.Now()
	finished := make(chan struct{})
	go func() {
		c.holePunch(job)
		close(finished)
	}()
	time.Sleep(run)
	session.signalDone()
	select {
	case <-finished:
	case <-time.After(2 * time.Second):
		t.Fatal("holePunch did not stop when its session ended")
	}
	mu.Lock()
	defer mu.Unlock()
	return append([]holePunchSend(nil), sends...), start
}

// The hard side of an easy↔hard pair: the real holePunch loop holds its sends
// to the easy peer's public endpoint until p2pHardSideDelay while LAN
// candidates go at once, and the first rounds send only
// p2pFirstRoundTargets primary targets.
func TestHolePunchHoldsReflexiveSendsAndLimitsFirstRounds(t *testing.T) {
	public := testUDP("198.51.100.7:40000")
	plan := punchPlan{
		targets: []net.UDPAddr{
			public,
			testUDP("192.168.1.2:51820"), testUDP("192.168.2.2:51820"), testUDP("192.168.3.2:51820"),
			testUDP("192.168.4.2:51820"), testUDP("192.168.5.2:51820"), testUDP("192.168.6.2:51820"),
		},
		primaryCount:   7,
		reflexiveDelay: p2pHardSideDelay,
	}
	sends, start := runHolePunch(t, plan, 650*time.Millisecond)
	if len(sends) == 0 {
		t.Fatal("holePunch sent nothing")
	}
	var publicAt time.Time
	early := map[string]int{}
	for _, s := range sends {
		if s.dst == public.String() {
			if publicAt.IsZero() {
				publicAt = s.at
			}
			continue
		}
		// Rounds 0-4 are at 0-200 ms; round 5 is at 300 ms.
		if s.at.Sub(start) < 250*time.Millisecond {
			early[s.dst]++
		}
	}
	if publicAt.IsZero() {
		t.Fatal("the public endpoint was never punched")
	}
	// start is just before holePunch's own start, so this is a lower bound.
	if held := publicAt.Sub(start); held < p2pHardSideDelay {
		t.Fatalf("public endpoint punched %s after the start, want >= %s", held, p2pHardSideDelay)
	}
	// Index 0 is held, so rounds 0-4 send indexes 1-4 only.
	for _, target := range plan.targets[1:5] {
		if early[target.String()] == 0 {
			t.Fatalf("first rounds skipped LAN target %s: %v", target.String(), early)
		}
	}
	for _, target := range plan.targets[5:] {
		if early[target.String()] != 0 {
			t.Fatalf("first rounds sent target %s past the first %d: %v", target.String(), p2pFirstRoundTargets, early)
		}
	}
	if len(early) != p2pFirstRoundTargets-1 {
		t.Fatalf("first rounds sent %d targets, want %d: %v", len(early), p2pFirstRoundTargets-1, early)
	}
}

// The real holePunch loop goes through the agent's send bucket: a job with
// far more targets than 100 pps allows is paced, not sent in bursts.
func TestHolePunchPacedBySendBucket(t *testing.T) {
	var targets []net.UDPAddr
	for i := 0; i < 60; i++ {
		targets = append(targets, net.UDPAddr{IP: net.IPv4(192, 168, 10, byte(i+1)), Port: 51820})
	}
	sends, start := runHolePunch(t, punchPlan{targets: targets, primaryCount: len(targets)}, 900*time.Millisecond)
	// Unpaced, rounds 0-8 (0-700 ms) would send 5*5 + 3*60 = 205.
	if len(sends) < 50 {
		t.Fatalf("only %d sends; the test did not load the bucket", len(sends))
	}
	for i, s := range sends {
		allowed := p2pSendBurst + int(s.at.Sub(start).Seconds()*p2pSendRate) + 1
		if i+1 > allowed {
			t.Fatalf("send %d at %s exceeds the %d pps bucket (allowed %d)", i+1, s.at.Sub(start), p2pSendRate, allowed)
		}
	}
	elapsed := sends[len(sends)-1].at.Sub(start)
	t.Logf("%d sends in %s", len(sends), elapsed.Round(time.Millisecond))
}

// Role symmetry: for every pair of NAT classes, each side plans from its own
// class and the other's relayed view, and the two plans never conflict. At
// most one side holds back, and only a port-rewriting side facing a
// port-preserving one; the side that sprays never holds back, and two sides
// never both spray.
func TestPlanPunchRoleSymmetry(t *testing.T) {
	view := func(class natClass, ip string) *P2PSession {
		local := testUDP("10.0.0.2:51820")
		switch class {
		case natClassPublic:
			addr := testUDP(ip + ":51820")
			return &P2PSession{ObservedAddr: addr, LocalAddr: addr, CandidateAddrs: []net.UDPAddr{addr}}
		case natClassMapped:
			return &P2PSession{ObservedAddr: testUDP(ip + ":40000"), LocalAddr: local,
				CandidateAddrs: []net.UDPAddr{local, testUDP(ip + ":51820")}}
		case natClassPreserving:
			return &P2PSession{ObservedAddr: testUDP(ip + ":51820"), LocalAddr: local, CandidateAddrs: []net.UDPAddr{local}}
		case natClassRewriting:
			return &P2PSession{ObservedAddr: testUDP(ip + ":40000"), LocalAddr: local, CandidateAddrs: []net.UDPAddr{local}}
		}
		return &P2PSession{LocalAddr: local, CandidateAddrs: []net.UDPAddr{local}}
	}
	classes := []natClass{natClassUnknown, natClassPublic, natClassMapped, natClassPreserving, natClassRewriting}
	for _, a := range classes {
		for _, b := range classes {
			for attempts := 0; attempts <= p2pSprayMaxAttempts; attempts++ {
				aView, bView := view(a, "198.51.100.7"), view(b, "112.96.1.1")
				if got := classifyNAT(aView.ObservedAddr, aView.LocalAddr, aView.CandidateAddrs); got != a {
					t.Fatalf("fixture for %s classifies as %s", a, got)
				}
				planA := planPunch(bView, a, attempts)
				planB := planPunch(aView, b, attempts)
				name := a.String() + "/" + b.String()
				if planA.peer != b || planB.peer != a {
					t.Fatalf("%s: sides see %s and %s", name, planA.peer, planB.peer)
				}
				for _, p := range []struct {
					self, other punchPlan
				}{{planA, planB}, {planB, planA}} {
					if p.self.reflexiveDelay > 0 {
						if p.self.self != natClassRewriting || p.self.peer != natClassPreserving || p.other.reflexiveDelay != 0 {
							t.Fatalf("%s: %s holds back towards %s (other delay %s)", name, p.self.self, p.self.peer, p.other.reflexiveDelay)
						}
					}
					if len(p.self.spray) > 0 && (p.self.reflexiveDelay > 0 || len(p.other.spray) > 0 || !p.self.self.stableSource()) {
						t.Fatalf("%s: %s sprays with delay %s, other spray %d", name, p.self.self, p.self.reflexiveDelay, len(p.other.spray))
					}
				}
				// Easy↔hard with a stable easy side: the easy side sprays
				// while it still has attempts, and the hard side waits.
				if a == natClassPreserving && b == natClassRewriting {
					if planB.reflexiveDelay != p2pHardSideDelay {
						t.Fatalf("%s: hard side delay %s", name, planB.reflexiveDelay)
					}
					if (attempts < p2pSprayMaxAttempts) != (len(planA.spray) > 0) {
						t.Fatalf("%s attempt %d: easy side spray %d", name, attempts, len(planA.spray))
					}
				}
			}
		}
	}
}
