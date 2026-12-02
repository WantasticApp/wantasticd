package main

// wrap-p2p-peer is the hook for real wantasticd code: it drives
// e2e/netns-p2p-peer (the wireguard-go P2P client wantasticd ships, with the
// coordinator relay supplied over its localhost HTTP API) through the same
// coordinator, so the matrix can compare it against the strategy tool.
//
// The reflexive address is learned the way the hub learns it: one observer
// request from the exact listen port before the WireGuard bind takes it
// (the NAT mapping outlives the socket). That is only meaningful on EIM
// NATs, which is also all today's hub can report (no Phase 2 STUN yet).

import (
	"bytes"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"flag"
	"fmt"
	"log"
	"net"
	"net/http"
	"os"
	"os/exec"
	"strconv"
	"time"
)

type wrapInfo struct {
	Role     string `json:"role"`
	Observed string `json:"observed"`
	Local    string `json:"local"`
	Key      string `json:"key"`
	Class    string `json:"class"`
}

func runWrap(args []string) {
	fs := flag.NewFlagSet("wrap-p2p-peer", flag.ExitOnError)
	bin := fs.String("bin", envOr("NATLAB_P2P_PEER_BIN", "/natlab/bin/netns-p2p-peer"), "netns-p2p-peer binary")
	api := fs.Int("api-port", 9191, "peer control API port (client netns loopback)")
	coord := fs.String("coord", envOr("NATLAB_COORD", fmt.Sprintf("%s:%d", obsA, ctlPort)), "coordinator")
	session := fs.String("session", os.Getenv("NATLAB_SESSION"), "session")
	role := fs.String("role", os.Getenv("NATLAB_ROLE"), "a|b")
	deadline := fs.Duration("deadline", envDur("NATLAB_DEADLINE", 12*time.Second), "deadline")
	fs.Parse(args)

	conn, err := net.DialTimeout("tcp", *coord, 5*time.Second)
	if err != nil {
		log.Fatal(err)
	}
	ctl := newCtl(conn)
	_ = ctl.send(Msg{T: "hello", Session: *session, Role: *role})
	peerC, goC, doneC, relC := make(chan wrapInfo, 1), make(chan int64, 1), make(chan struct{}), make(chan struct{}, 1)
	go func() {
		for {
			m, err := ctl.recv()
			if err != nil {
				return
			}
			switch m.T {
			case "info":
				var w wrapInfo
				if json.Unmarshal(m.Data, &w) == nil {
					peerC <- w
				}
			case "go":
				goC <- m.T0
			case "relay":
				select {
				case relC <- struct{}{}:
				default:
				}
			case "done":
				select {
				case <-doneC:
				default:
					close(doneC)
				}
			}
		}
	}()

	c, port, err := listenInRange4(envInt("NATLAB_PORT_LO", 0), envInt("NATLAB_PORT_HI", 0))
	if err != nil {
		log.Fatal(err)
	}
	tx := newTxid()
	_, _ = c.WriteToUDP(append(append([]byte{}, magicReq...), tx...), udpAddr(fmt.Sprintf("%s:%d", obsA, obsPort)))
	_ = c.SetReadDeadline(time.Now().Add(2 * time.Second))
	buf := make([]byte, 256)
	observed := ""
	if n, _, err := c.ReadFromUDP(buf); err == nil && n > 16 {
		observed = string(buf[16:n])
	}
	c.Close()
	local := net.JoinHostPort(localIPTo(fmt.Sprintf("%s:%d", obsA, obsPort)), strconv.Itoa(port))

	cmd := exec.Command(*bin, "-listen-port", strconv.Itoa(port), "-api-port", strconv.Itoa(*api))
	cmd.Stdout, cmd.Stderr = os.Stderr, os.Stderr
	if err := cmd.Start(); err != nil {
		log.Fatal(err)
	}
	defer func() { _ = cmd.Process.Kill(); _, _ = cmd.Process.Wait() }()
	base := fmt.Sprintf("http://127.0.0.1:%d", *api)
	var st struct {
		PublicKey string `json:"public_key"`
		Direct    bool   `json:"direct"`
	}
	for i := 0; i < 100; i++ {
		if r, err := http.Get(base + "/status"); err == nil {
			_ = json.NewDecoder(r.Body).Decode(&st)
			r.Body.Close()
			if st.PublicKey != "" {
				break
			}
		}
		time.Sleep(50 * time.Millisecond)
	}
	_ = ctl.send(Msg{T: "info", Data: mustJSON(wrapInfo{Role: *role, Observed: observed, Local: local, Key: st.PublicKey, Class: "wrapped"})})
	other := <-peerC
	_ = ctl.send(Msg{T: "ready"})
	t0 := <-goC

	peerID, peerIP := 2002, "10.255.0.2"
	if *role == "b" {
		peerID, peerIP = 2001, "10.255.0.1"
	}
	sum := sha256.Sum256([]byte(*session))
	body, _ := json.Marshal(map[string]any{"id": peerID, "public_key": other.Key, "observed": other.Observed,
		"local": other.Local, "assigned_ip": peerIP, "nonce": hex.EncodeToString(sum[:8])})
	if r, err := http.Post(base+"/relay", "application/json", bytes.NewReader(body)); err == nil {
		r.Body.Close()
	}
	end := time.Unix(0, t0).Add(*deadline)
	var firstRx int64
	for time.Now().Before(end) && firstRx == 0 {
		if r, err := http.Get(fmt.Sprintf("%s/status?id=%d", base, peerID)); err == nil {
			_ = json.NewDecoder(r.Body).Decode(&st)
			r.Body.Close()
			if st.Direct {
				firstRx = time.Now().UnixNano()
				_ = ctl.send(Msg{T: "direct"})
				break
			}
		}
		time.Sleep(50 * time.Millisecond)
	}
	relayOK := firstRx != 0
	select {
	case <-doneC:
	case <-time.After(time.Until(end)):
	}
	if firstRx == 0 {
		_ = ctl.send(Msg{T: "relay", Data: mustJSON("ping")})
		select {
		case <-relC:
			relayOK = true
		case <-time.After(1500 * time.Millisecond):
		}
	}
	_ = ctl.send(Msg{T: "result", Data: mustJSON(map[string]any{"role": *role, "strategy": "wantasticd-p2p",
		"strategy_req": "wrap-p2p-peer", "class": "wrapped", "observed": observed,
		"first_rx": firstRx, "relay_ok": relayOK})})
	time.Sleep(200 * time.Millisecond)
}
