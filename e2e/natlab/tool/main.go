// Command natlab is the client/coordinator side of the Wantastic NAT
// simulation lab (e2e/natlab). It runs inside the lab's network namespaces;
// see ../README.md. Standalone module, standard library only.
package main

import (
	"flag"
	"fmt"
	"log"
	"net"
	"os"
	"time"
)

func main() {
	log.SetFlags(log.Lmicroseconds)
	if len(os.Args) < 2 {
		usage()
	}
	switch os.Args[1] {
	case "coord":
		runCoord(os.Args[2:])
	case "peer":
		runPeer(os.Args[2:])
	case "wrap-p2p-peer":
		runWrap(os.Args[2:])
	case "noise":
		runNoise(os.Args[2:])
	case "summarize":
		runSummarize(os.Args[2:])
	default:
		usage()
	}
}

func usage() {
	fmt.Fprintln(os.Stderr, `usage: natlab coord|peer|wrap-p2p-peer|noise|summarize [flags]
  coord          observers + rendezvous + trial judge (core netns)
  peer           strategy test client (client netns)
  wrap-p2p-peer  adapter: drive e2e/netns-p2p-peer (real wireguard-go P2P code)
  noise          "other subscribers": new UDP flows at a fixed rate (lambda)
  summarize      results.jsonl -> per-trial CSV + aggregate markdown`)
	os.Exit(2)
}

// runNoise opens a fresh socket per flow so every packet is a new NAT
// allocation, at rate flows/s (the lambda of design Rung 6a).
func runNoise(args []string) {
	fs := flag.NewFlagSet("noise", flag.ExitOnError)
	rate := fs.Float64("rate", 10, "new flows per second")
	dst := fs.String("dst", fmt.Sprintf("%s:9", obsA), "destination")
	fs.Parse(args)
	if *rate <= 0 {
		select {}
	}
	d := udpAddr(*dst)
	tick := time.NewTicker(time.Duration(float64(time.Second) / *rate))
	for range tick.C {
		c, err := net.ListenUDP("udp4", &net.UDPAddr{})
		if err != nil {
			continue
		}
		_, _ = c.WriteToUDP([]byte("noise"), d)
		c.Close()
	}
}
