package main

// summarize turns results.jsonl (one combined coordinator line per trial,
// plus the runner's labels and wire counters) into a per-trial CSV and an
// aggregate markdown table.

import (
	"bufio"
	"encoding/csv"
	"encoding/json"
	"flag"
	"fmt"
	"log"
	"os"
	"sort"
	"strconv"
	"strings"
)

type sideRes struct {
	Class     string           `json:"class"`
	Filter    string           `json:"filter"`
	Strategy  string           `json:"strategy"`
	StratReq  string           `json:"strategy_req"`
	Reason    string           `json:"reason"`
	PEst      float64          `json:"p_est"`
	K         int              `json:"k"`
	N         int              `json:"n"`
	M         int              `json:"m"`
	WinLo     int              `json:"win_lo"`
	WinHi     int              `json:"win_hi"`
	TTLPrime  int              `json:"ttl_prime"`
	TTLSource string           `json:"ttl_source"`
	PunchPkts int64            `json:"punch_pkts"`
	Pkts      map[string]int64 `json:"pkts"`
	Distinct  int              `json:"distinct_dsts"`
	PoolSocks int64            `json:"pool_socks"`
	Stride    int              `json:"stride"`
	Lambda    float64          `json:"lambda"`
}

type trialRes struct {
	Session  string  `json:"session"`
	Direct   bool    `json:"direct"`
	TTD      int64   `json:"ttd_ms"`
	Fallback string  `json:"fallback"`
	RelayOK  bool    `json:"relay_ok"`
	Note     string  `json:"note"`
	A        sideRes `json:"a"`
	B        sideRes `json:"b"`
	PA       string  `json:"profile_a"`
	PB       string  `json:"profile_b"`
	Label    string  `json:"label"`
	Trial    int     `json:"trial"`
	WireA    int64   `json:"wire_udp_a"`
	WireB    int64   `json:"wire_udp_b"`
	CtA      int64   `json:"ct_nat_a"`
	CtB      int64   `json:"ct_nat_b"`
}

func runSummarize(args []string) {
	fs := flag.NewFlagSet("summarize", flag.ExitOnError)
	in := fs.String("in", "results.jsonl", "input JSONL")
	csvOut := fs.String("csv", "", "per-trial CSV output")
	mdOut := fs.String("md", "", "aggregate markdown output (default stdout)")
	fs.Parse(args)
	f, err := os.Open(*in)
	if err != nil {
		log.Fatal(err)
	}
	var rows []trialRes
	sc := bufio.NewScanner(f)
	sc.Buffer(make([]byte, 1<<20), 1<<24)
	for sc.Scan() {
		var t trialRes
		if json.Unmarshal(sc.Bytes(), &t) == nil && t.Session != "" {
			rows = append(rows, t)
		}
	}
	if *csvOut != "" {
		cf, err := os.Create(*csvOut)
		if err != nil {
			log.Fatal(err)
		}
		w := csv.NewWriter(cf)
		_ = w.Write([]string{"label", "profile_a", "profile_b", "trial", "strategy_req", "strategy", "reason",
			"class_a", "filter_a", "class_b", "filter_b", "win_a", "win_b", "p_est", "k", "n", "m",
			"direct", "ttd_ms", "punch_pkts_a", "punch_pkts_b", "wire_udp_a", "wire_udp_b",
			"distinct_dsts_a", "distinct_dsts_b", "ct_nat_a", "ct_nat_b", "fallback", "relay_ok", "note"})
		for _, t := range rows {
			pl := planSide(t)
			_ = w.Write([]string{t.Label, t.PA, t.PB, strconv.Itoa(t.Trial), t.A.StratReq, pl.Strategy, pl.Reason,
				t.A.Class, t.A.Filter, t.B.Class, t.B.Filter, win(t.A), win(t.B), fmt.Sprint(pl.PEst),
				strconv.Itoa(pl.K), strconv.Itoa(pl.N), strconv.Itoa(pl.M),
				b01(t.Direct), strconv.FormatInt(t.TTD, 10), i64(t.A.PunchPkts), i64(t.B.PunchPkts),
				i64(t.WireA), i64(t.WireB), strconv.Itoa(t.A.Distinct), strconv.Itoa(t.B.Distinct),
				i64(t.CtA), i64(t.CtB), t.Fallback, b01(t.RelayOK), t.Note})
		}
		w.Flush()
		cf.Close()
	}
	type agg struct {
		key            string
		n, ok, relayOK int
		ttd            []int64
		pkts, wire     int64
		strat, classes map[string]int
		pest           float64
	}
	groups := map[string]*agg{}
	var order []string
	for _, t := range rows {
		k := t.Label + "|" + t.PA + "|" + t.PB + "|" + t.A.StratReq
		g := groups[k]
		if g == nil {
			g = &agg{key: k, strat: map[string]int{}, classes: map[string]int{}}
			groups[k] = g
			order = append(order, k)
		}
		g.n++
		if t.Direct {
			g.ok++
			g.ttd = append(g.ttd, t.TTD)
		}
		if t.RelayOK || t.Direct {
			g.relayOK++
		}
		g.pkts += t.A.PunchPkts + t.B.PunchPkts
		g.wire += t.WireA + t.WireB
		pl := planSide(t)
		g.strat[pl.Strategy]++
		g.classes[short(t.A)+" / "+short(t.B)]++
		g.pest += pl.PEst
	}
	var sb strings.Builder
	sb.WriteString("| profile A | profile B | classes (A / B) | plan | P_est | direct | p50 ms | p95 ms | punch pkts/trial | wire UDP pkts/trial | fallback ok |\n")
	sb.WriteString("|---|---|---|---|---|---|---|---|---|---|---|\n")
	for _, k := range order {
		g := groups[k]
		parts := strings.SplitN(k, "|", 4)
		sort.Slice(g.ttd, func(i, j int) bool { return g.ttd[i] < g.ttd[j] })
		p50, p95 := "-", "-"
		if len(g.ttd) > 0 {
			p50 = strconv.FormatInt(g.ttd[len(g.ttd)/2], 10)
			p95 = strconv.FormatInt(g.ttd[min(len(g.ttd)-1, int(float64(len(g.ttd))*0.95))], 10)
		}
		fmt.Fprintf(&sb, "| %s | %s | %s | %s | %.2f | %d/%d | %s | %s | %d | %d | %d/%d |\n",
			parts[1], parts[2], top(g.classes), top(g.strat), g.pest/float64(g.n), g.ok, g.n, p50, p95,
			g.pkts/int64(g.n), g.wire/int64(g.n), g.relayOK, g.n)
	}
	if *mdOut != "" {
		_ = os.WriteFile(*mdOut, []byte(sb.String()), 0o644)
	} else {
		fmt.Print(sb.String())
	}
}

// planSide: both sides compute the same plan; prefer side a's copy.
func planSide(t trialRes) sideRes {
	if t.A.Strategy != "" {
		return t.A
	}
	return t.B
}

func short(s sideRes) string {
	if s.Filter == "" || s.Filter == "unknown" || strings.HasPrefix(s.Class, "edm") {
		return s.Class
	}
	return s.Class + "/" + s.Filter
}

func win(s sideRes) string {
	if s.WinHi == 0 {
		return ""
	}
	return strconv.Itoa(s.WinHi - s.WinLo + 1)
}

func top(m map[string]int) string {
	best, bn := "", -1
	for k, v := range m {
		if v > bn || (v == bn && k < best) {
			best, bn = k, v
		}
	}
	if len(m) > 1 {
		return best + "*"
	}
	return best
}

func b01(b bool) string {
	if b {
		return "1"
	}
	return "0"
}
func i64(v int64) string { return strconv.FormatInt(v, 10) }
