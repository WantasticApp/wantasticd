package device

import (
	"context"
	"math"
	"net/netip"
	"time"
)

// classifyNATv2 is Rung 3 of the traversal design (§2): the two-observer
// mapping test (3a), the allocation sample (3b) and the filtering test (3e),
// ordered the way the natlab measured them to be safe:
//
//  1. STUN to observer A (the balancer) from the WireGuard socket;
//  2. 3e: the hub sends one probe from observer B's first probe port to the
//     hub-observed mapping, before this side sent anything to observer B:
//     arrival means endpoint-independent filtering;
//  3. STUN to observer B's STUN port from the WireGuard socket;
//  4. otherwise the hub sends one probe from B's second probe port to the
//     mapping towards B: arrival means address-dependent filtering, else
//     address-and-port-dependent;
//  5. when A and B saw different mappings, 3b samples fresh sockets.
//
// Probes never come from an (address, port) this side sends to: a NAT that
// keeps state for unsolicited packets would remap the later request and look
// endpoint-dependent (natlab finding 1). It sends no punch and sends nothing
// to a peer.

// natProbeEnv is the I/O classifyNATv2 needs; tests and the natlab driver
// supply their own.
type natProbeEnv interface {
	// stun sends one padded Binding request from the WireGuard socket to
	// server (one retry) and returns the mapping it saw.
	stun(ctx context.Context, server netip.AddrPort) (netip.AddrPort, bool)
	// filterProbe asks the hub for one probe from observer index (1 or 2) at
	// from, sent to this side's hub-observed IP at port (0: the
	// hub-observed port), and reports whether it arrived.
	filterProbe(ctx context.Context, from netip.AddrPort, index uint8, port uint16) bool
	// sample is Rung 3b from n fresh sockets, spacing apart.
	sample(ctx context.Context, server netip.AddrPort, n int, spacing time.Duration) []p2pAllocSample
}

// natInputs are what a classification starts from.
type natInputs struct {
	// obsA is the balancer's WireGuard address (observer A); invalid when
	// unknown.
	obsA netip.AddrPort
	// observers come from HubCaps: [0] answers STUN, [1] and [2] send the
	// filter probes.
	observers []netip.AddrPort
	// local is the default-route address with the WireGuard listen port.
	local netip.AddrPort
	// mapped are router port mappings (UPnP/NAT-PMP external addresses).
	mapped []netip.AddrPort
}

// natResult is one classification, the NatReport's measured fields.
type natResult struct {
	class      uint8
	confidence uint8
	filter     uint8
	obsA, obsB netip.AddrPort
	stride     int16
	lambda     uint8
	winLo      uint16
	winHi      uint16
	samples    []int
}

const (
	p2pAllocSampleSize    = 6
	p2pAllocSampleSpacing = 10 * time.Millisecond
	// p2pAllocResampleAfter is the quiet-sample re-check of Rung 3b.
	p2pAllocResampleAfter = time.Second
	p2pAllocMaxStride     = 32
	p2pAllocBlockSpan     = 8192
)

func classifyNATv2(ctx context.Context, env natProbeEnv, in natInputs) natResult {
	r := natResult{class: natV2Unknown, filter: natFilterUnknown}
	var stunB netip.AddrPort
	if len(in.observers) > 0 {
		stunB = in.observers[0]
	}

	oa, okA := netip.AddrPort{}, false
	if in.obsA.IsValid() {
		oa, okA = env.stun(ctx, in.obsA)
	}
	probed := false
	if len(in.observers) > 1 {
		probed = true
		if env.filterProbe(ctx, in.observers[1], 1, 0) {
			r.filter = natFilterEIF
		}
	}
	ob, okB := netip.AddrPort{}, false
	if stunB.IsValid() {
		ob, okB = env.stun(ctx, stunB)
	}
	if r.filter != natFilterEIF && probed {
		switch {
		case okB && len(in.observers) > 2:
			if env.filterProbe(ctx, in.observers[2], 2, ob.Port()) {
				r.filter = natFilterADF
			} else {
				r.filter = natFilterAPDF
			}
		case okB:
			// Without a second probe port ADF and APDF look alike.
			r.filter = natFilterAPDFOrADF
		}
	}
	if okA {
		r.obsA = oa
	}
	if okB {
		r.obsB = ob
	}

	first, sampleServer := oa, in.obsA
	if !okA {
		first, sampleServer = ob, stunB
	}
	switch {
	case !okA && !okB:
		return r
	case first == in.local || (okB && ob == in.local):
		r.class, r.confidence = natV2Public, 100
	case okA && okB && oa == ob:
		r.class, r.confidence = natV2EIM, 90
	case okA != okB:
		// One observer only: the port says whether this NAT preserves it on
		// one flow, not whether it maps per destination.
		if first.Port() == in.local.Port() && in.local.Port() != 0 {
			r.class, r.confidence = natV2EIMUnverified, 40
		}
	default:
		classifyAllocation(ctx, env, sampleServer, &r)
	}
	for _, m := range in.mapped {
		// A router mapping counts only when its external IP is the one the
		// observers see; behind a carrier NAT it reaches nobody.
		if r.class > natV2Mapped && m.IsValid() && (m.Addr() == r.obsA.Addr() || m.Addr() == r.obsB.Addr()) {
			r.class, r.confidence = natV2Mapped, 90
			break
		}
	}
	return r
}

// classifyAllocation is Rung 3b: sample S fresh sockets and read the
// allocator from the ports, in send order.
func classifyAllocation(ctx context.Context, env natProbeEnv, server netip.AddrPort, r *natResult) {
	samples := env.sample(ctx, server, p2pAllocSampleSize, p2pAllocSampleSpacing)
	class, stride, lo, hi := analyzeAllocation(samples)
	r.class = class
	for _, s := range samples {
		r.samples = append(r.samples, int(s.mapped.Port()))
	}
	switch class {
	case natV2EDMSeq:
		r.confidence, r.stride = 80, int16(stride)
		r.lambda = allocationRate(ctx, env, server, samples, stride)
	case natV2EDMBlock:
		// One client cannot prove a block exists (design Rung 3b).
		r.confidence = 40
		r.winLo, r.winHi = uint16(lo), uint16(hi)
	case natV2EDMWide:
		r.confidence = 70
	}
}

// analyzeAllocation classifies a Rung 3b sample: the external IP varying
// means arbitrary pooling (wide); at least 4 of 5 deltas equal to one small
// stride, or every delta a few whole strides (other subscribers between
// ours), means sequential; a span within 8,192 ports a block, with the
// window widened by the expected gap; anything else wide. Fewer than 4
// answers is unknown.
func analyzeAllocation(samples []p2pAllocSample) (class uint8, stride, winLo, winHi int) {
	if len(samples) < 4 {
		return natV2Unknown, 0, 0, 0
	}
	ports := make([]int, len(samples))
	for i, s := range samples {
		ports[i] = int(s.mapped.Port())
		if s.mapped.Addr() != samples[0].mapped.Addr() {
			return natV2EDMWide, 0, 0, 0
		}
	}
	counts := map[int]int{}
	for i := 1; i < len(ports); i++ {
		counts[ports[i]-ports[i-1]]++
	}
	best, bestN := 0, 0
	for d, n := range counts {
		if d != 0 && d >= -p2pAllocMaxStride && d <= p2pAllocMaxStride && (n > bestN || (n == bestN && abs(d) < abs(best))) {
			best, bestN = d, n
		}
	}
	lo, hi := ports[0], ports[0]
	for _, p := range ports {
		lo, hi = min(lo, p), max(hi, p)
	}
	span := hi - lo
	switch {
	case bestN >= 4 && bestN >= len(ports)-2:
		return natV2EDMSeq, best, 0, 0
	case bestN >= 2 && sequentialWithOthers(ports, best):
		// Other subscribers' flows landed between ours: every gap is still
		// a whole number of strides (the m_i of the λ estimate). natlab
		// seq:noise=20 put 1-2 of them into a 50 ms sample 5 times in 6.
		return natV2EDMSeq, best, 0, 0
	case span <= p2pAllocBlockSpan:
		gap := int(math.Ceil(float64(span) / float64(len(ports)-1)))
		return natV2EDMBlock, 0, max(1, lo-gap), min(65535, hi+gap)
	default:
		return natV2EDMWide, 0, 0, 0
	}
}

// p2pAllocMaxOthers bounds the other subscribers' allocations one 10 ms
// gap may hold and still read as sequential: λ is clamped to 50/s, which is
// 0.5 per gap.
const p2pAllocMaxOthers = 4

// sequentialWithOthers reports whether every delta of ports is a whole,
// positive number of strides, at most p2pAllocMaxOthers extra each.
func sequentialWithOthers(ports []int, stride int) bool {
	if stride == 0 {
		return false
	}
	for i := 1; i < len(ports); i++ {
		d := ports[i] - ports[i-1]
		if d%stride != 0 || d/stride < 1 || d/stride-1 > p2pAllocMaxOthers {
			return false
		}
	}
	return true
}

// allocationRate is λ of Rung 3b, in allocations per second (other
// subscribers' flows between ours), from the gaps inside the sample. A quiet
// sample says little over 50 ms, so it takes two more sockets about a second
// later and measures over that gap. Clamped to [0, 50].
func allocationRate(ctx context.Context, env natProbeEnv, server netip.AddrPort, samples []p2pAllocSample, stride int) uint8 {
	if stride == 0 || len(samples) < 2 {
		return 0
	}
	others := 0.0
	for i := 1; i < len(samples); i++ {
		d := int(samples[i].mapped.Port()) - int(samples[i-1].mapped.Port())
		if d%stride == 0 && d/stride >= 1 {
			others += float64(d/stride - 1)
		}
	}
	elapsed := samples[len(samples)-1].at.Sub(samples[0].at).Seconds()
	if others == 0 {
		last := samples[len(samples)-1]
		select {
		case <-ctx.Done():
			return 0
		case <-time.After(p2pAllocResampleAfter):
		}
		more := env.sample(ctx, server, 2, p2pAllocSampleSpacing)
		if len(more) == 2 && more[1].mapped.Addr() == last.mapped.Addr() {
			d := int(more[1].mapped.Port()) - int(last.mapped.Port())
			if d%stride == 0 && d/stride >= 2 {
				others = float64(d/stride - 2)
			}
			elapsed = more[1].at.Sub(last.at).Seconds()
		}
	}
	if elapsed <= 0 {
		return 0
	}
	return uint8(math.Max(0, math.Min(50, math.Round(others/elapsed))))
}

func abs(x int) int {
	if x < 0 {
		return -x
	}
	return x
}
