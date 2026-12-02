package main

// coord runs in the trial's "core" namespace. It plays three parts:
//   - two STUN-like observers (A on obsA:3478, B on obsB:3478/3479 plus
//     fresh calibration ports), so Rung 3 classification runs for real;
//   - a rendezvous/control channel (TCP obsA:7000) that forwards info and
//     events between the two peers, like the hub's PunchRelay/PunchPlan;
//   - the trial judge: it timestamps "go", collects both side reports and
//     prints one combined JSON result line.

import (
	"encoding/json"
	"flag"
	"fmt"
	"log"
	"net"
	"os"
	"sync"
	"time"
)

type coordSession struct {
	conns   map[string]*ctlConn
	ready   map[string]bool
	direct  map[string]bool
	results map[string]json.RawMessage
	queue   map[string][]Msg // messages for a role that has not said hello yet
	t0      int64
	printed bool
}

type coordinator struct {
	mu       sync.Mutex
	sessions map[string]*coordSession
	udp      map[string]*net.UDPConn // "ip:port" -> socket
	once     bool
	done     chan struct{}
	out      *json.Encoder
}

func runCoord(args []string) {
	fs := flag.NewFlagSet("coord", flag.ExitOnError)
	once := fs.Bool("once", true, "exit after the first session has printed its result")
	timeout := fs.Duration("timeout", 180*time.Second, "give up and print partial results after this long")
	fs.Parse(args)

	co := &coordinator{sessions: map[string]*coordSession{}, udp: map[string]*net.UDPConn{},
		once: *once, done: make(chan struct{}), out: json.NewEncoder(os.Stdout)}
	binds := []string{fmt.Sprintf("%s:%d", obsA, obsPort), fmt.Sprintf("%s:%d", obsB, obsPort),
		fmt.Sprintf("%s:%d", obsB, obsPort2), fmt.Sprintf("%s:%d", obsB, obsPort3)}
	for i := 0; i < 10; i++ {
		binds = append(binds, fmt.Sprintf("%s:%d", obsB, calibBase+i))
	}
	binds = append(binds, fmt.Sprintf("[%s]:%d", obsA6, obsPort))
	for _, b := range binds {
		c, err := net.ListenUDP("udp", udpAddr(b))
		if err != nil {
			log.Printf("coord: observer %s: %v (skipped)", b, err)
			continue
		}
		co.udp[b] = c
		go co.observe(c)
	}
	ln, err := net.Listen("tcp", fmt.Sprintf("%s:%d", obsA, ctlPort))
	if err != nil {
		log.Fatalf("coord: control listen: %v", err)
	}
	go func() {
		for {
			c, err := ln.Accept()
			if err != nil {
				return
			}
			go co.serve(newCtl(c))
		}
	}()
	select {
	case <-co.done:
	case <-time.After(*timeout):
		co.mu.Lock()
		for id, s := range co.sessions {
			if !s.printed {
				co.emit(id, s, "coordinator timeout")
			}
		}
		co.mu.Unlock()
	}
}

func (co *coordinator) observe(c *net.UDPConn) {
	buf := make([]byte, 2048)
	for {
		n, src, err := c.ReadFromUDP(buf)
		if err != nil {
			return
		}
		if n == 16 && string(buf[:4]) == string(magicReq) {
			reply := append(append([]byte{}, magicResp...), buf[4:16]...)
			reply = append(reply, []byte(src.String())...)
			_, _ = c.WriteToUDP(reply, src)
		} else if txid, ok := stunPaddedRequest(buf[:n]); ok {
			if reply := stunSuccess(txid, src); reply != nil {
				_, _ = c.WriteToUDP(reply, src)
			}
		}
	}
}

func (co *coordinator) serve(c *ctlConn) {
	defer c.c.Close()
	var session, role string
	for {
		m, err := c.recv()
		if err != nil {
			return
		}
		switch m.T {
		case "hello":
			session, role = m.Session, m.Role
			co.mu.Lock()
			s := co.sessions[session]
			if s == nil {
				s = &coordSession{conns: map[string]*ctlConn{}, ready: map[string]bool{},
					direct: map[string]bool{}, results: map[string]json.RawMessage{}, queue: map[string][]Msg{}}
				co.sessions[session] = s
			}
			s.conns[role] = c
			for _, q := range s.queue[role] {
				_ = c.send(q)
			}
			delete(s.queue, role)
			co.mu.Unlock()
		case "probe":
			// Unsolicited packet from an observer address to the requester's
			// mapping (Rung 3d/3e). Lab only: no reflector checks needed here.
			co.mu.Lock()
			u := co.udp[m.From]
			co.mu.Unlock()
			if u != nil && len(m.Txid) == 12 {
				if dst := udpAddr(m.To); dst != nil {
					pkt := append(append([]byte{}, magicProbe...), m.Txid...)
					if m.Fmt == "stun" {
						pkt = stunSuccess(m.Txid, dst)
					}
					_, _ = u.WriteToUDP(pkt, dst)
				}
			}
		case "info", "event", "relay":
			co.forward(session, role, m)
		case "ready":
			co.mu.Lock()
			s := co.sessions[session]
			s.ready[role] = true
			if s.ready["a"] && s.ready["b"] && s.t0 == 0 {
				s.t0 = time.Now().UnixNano()
				for _, pc := range s.conns {
					_ = pc.send(Msg{T: "go", T0: s.t0})
				}
			}
			co.mu.Unlock()
		case "direct":
			co.mu.Lock()
			s := co.sessions[session]
			s.direct[role] = true
			if s.direct["a"] && s.direct["b"] {
				for _, pc := range s.conns {
					_ = pc.send(Msg{T: "done"})
				}
			}
			co.mu.Unlock()
		case "result":
			co.mu.Lock()
			s := co.sessions[session]
			s.results[role] = m.Data
			if len(s.results) == 2 && !s.printed {
				co.emit(session, s, "")
			}
			co.mu.Unlock()
		}
	}
}

func (co *coordinator) forward(session, role string, m Msg) {
	co.mu.Lock()
	defer co.mu.Unlock()
	s := co.sessions[session]
	if s == nil {
		return
	}
	other := "b"
	if role == "b" {
		other = "a"
	}
	m.Role = role
	if pc := s.conns[other]; pc != nil {
		_ = pc.send(m)
	} else {
		s.queue[other] = append(s.queue[other], m)
	}
}

// emit prints the combined trial result. Caller holds co.mu.
func (co *coordinator) emit(id string, s *coordSession, note string) {
	s.printed = true
	type side struct {
		FirstRx int64 `json:"first_rx"`
		RelayOK bool  `json:"relay_ok"`
	}
	var a, b side
	_ = json.Unmarshal(s.results["a"], &a)
	_ = json.Unmarshal(s.results["b"], &b)
	direct := a.FirstRx > 0 && b.FirstRx > 0 && s.t0 > 0
	ttd := int64(-1)
	if direct {
		last := a.FirstRx
		if b.FirstRx > last {
			last = b.FirstRx
		}
		ttd = (last - s.t0) / int64(time.Millisecond)
	}
	fallback := "direct"
	if !direct {
		fallback = "relay"
	}
	_ = co.out.Encode(map[string]any{
		"session": id, "t0": s.t0, "direct": direct, "ttd_ms": ttd, "fallback": fallback,
		"relay_ok": a.RelayOK && b.RelayOK, "note": note,
		"a": s.results["a"], "b": s.results["b"],
	})
	if co.once {
		select {
		case <-co.done:
		default:
			close(co.done)
		}
	}
}
