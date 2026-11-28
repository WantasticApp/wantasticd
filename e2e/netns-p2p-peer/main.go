// netns-p2p-peer is a test-only process for run_netns_p2p_nat.sh. It uses the
// same WireGuard P2P implementation as wantasticd; only coordinator relay
// messages are supplied by the fixture over localhost HTTP.
package main

import (
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"flag"
	"fmt"
	"log"
	"net"
	"net/http"
	"strconv"

	"golang.org/x/crypto/curve25519"

	"wantastic-agent/internal/device/wireguard-go/conn"
	wg "wantastic-agent/internal/device/wireguard-go/device"
	"wantastic-agent/internal/device/wireguard-go/tun/tuntest"
)

type relayRequest struct {
	ID         uint32 `json:"id"`
	PublicKey  string `json:"public_key"`
	Observed   string `json:"observed"`
	Local      string `json:"local"`
	AssignedIP string `json:"assigned_ip"`
	Nonce      string `json:"nonce"`
}

func main() {
	listenPort := flag.Int("listen-port", 42001, "WireGuard UDP listen port")
	apiPort := flag.Int("api-port", 9191, "localhost control API port")
	flag.Parse()
	if *listenPort < 1 || *listenPort > 65535 {
		log.Fatal("invalid WireGuard listen port")
	}
	var private wg.NoisePrivateKey
	if _, err := rand.Read(private[:]); err != nil {
		log.Fatal(err)
	}
	public, err := curve25519.X25519(private[:], curve25519.Basepoint)
	if err != nil {
		log.Fatal(err)
	}
	tun := tuntest.NewChannelTUN()
	device := wg.NewDevice(tun.TUN(), conn.NewDefaultBind(), wg.NewLogger(wg.LogLevelVerbose, "netns-p2p: "))
	defer device.Close()
	if err := device.IpcSet(fmt.Sprintf("private_key=%x\nlisten_port=%d\nreplace_peers=true\n", private[:], *listenPort)); err != nil {
		log.Fatal(err)
	}
	if err := device.Up(); err != nil {
		log.Fatal(err)
	}
	device.StartP2P()
	client := device.GetP2PClient()
	mux := http.NewServeMux()
	mux.HandleFunc("GET /status", func(w http.ResponseWriter, r *http.Request) {
		id, _ := strconv.ParseUint(r.URL.Query().Get("id"), 10, 32)
		_ = json.NewEncoder(w).Encode(struct {
			PublicKey string `json:"public_key"`
			Port      uint16 `json:"port"`
			Direct    bool   `json:"direct"`
		}{hex.EncodeToString(public), device.ListenPort(), client.GetEndpoint(uint32(id)) != nil})
	})
	mux.HandleFunc("POST /relay", func(w http.ResponseWriter, r *http.Request) {
		var request relayRequest
		if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 4096)).Decode(&request); err != nil {
			http.Error(w, err.Error(), http.StatusBadRequest)
			return
		}
		key, keyErr := hex.DecodeString(request.PublicKey)
		nonce, nonceErr := hex.DecodeString(request.Nonce)
		observed, observedErr := net.ResolveUDPAddr("udp", request.Observed)
		local, localErr := net.ResolveUDPAddr("udp", request.Local)
		assigned := net.ParseIP(request.AssignedIP).To4()
		if keyErr != nil || len(key) != 32 || nonceErr != nil || len(nonce) != 8 ||
			observedErr != nil || localErr != nil || assigned == nil || request.ID == 0 {
			http.Error(w, "invalid relay request", http.StatusBadRequest)
			return
		}
		message := &wg.P2PMessage{Subtype: wg.P2PSubtypePunchRelay, TargetID: request.ID}
		copy(message.PublicKey[:], key)
		copy(message.Nonce[:], nonce)
		message.SetObservedAddr(observed)
		message.SetLocalAddr(local)
		message.Payload = wg.AppendP2PCandidatePayload(assigned, []net.UDPAddr{*observed, *local})
		client.HandleMessage(message)
		w.WriteHeader(http.StatusNoContent)
	})
	log.Fatal(http.ListenAndServe(fmt.Sprintf("127.0.0.1:%d", *apiPort), mux))
}
