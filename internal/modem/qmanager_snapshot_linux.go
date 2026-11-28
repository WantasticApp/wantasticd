//go:build linux

package modem

import (
	"bytes"
	"encoding/json"
	"io"
	"os"
	"strconv"
)

// QManager's native QMI broker writes this atomically in a root-owned run
// directory. Its JSON is a cache, not a modem control endpoint.
const qmanagerSnapshotPath = "/var/run/qmanager/qmi.json"

type qmanagerReading struct {
	Value *int `json:"value"`
}

type qmanagerSignal struct {
	RSRP *qmanagerReading `json:"rsrp"`
	RSRQ *qmanagerReading `json:"rsrq"`
	RSSI *qmanagerReading `json:"rssi"`
	SINR *qmanagerReading `json:"sinr"`
}

type qmanagerSnapshot struct {
	Version    int    `json:"v"`
	Mono       *int64 `json:"qmi_mono"`
	State      string `json:"qmi_state"`
	Registered *bool  `json:"registered"`
	Data       *struct {
		Signal struct {
			LTE *qmanagerSignal `json:"lte"`
			NR  *qmanagerSignal `json:"nr"`
		} `json:"signal"`
	} `json:"data"`
}

func readQManagerSignal() (SignalQuality, bool) {
	up, err := os.ReadFile("/proc/uptime")
	if err != nil {
		return SignalQuality{}, false
	}
	fields := bytes.Fields(up)
	if len(fields) == 0 {
		return SignalQuality{}, false
	}
	seconds, err := strconv.ParseFloat(string(fields[0]), 64)
	if err != nil {
		return SignalQuality{}, false
	}
	return readQManagerSignalFrom(qmanagerSnapshotPath, int64(seconds))
}

func readQManagerSignalFrom(path string, uptimeSeconds int64) (SignalQuality, bool) {
	f, err := os.Open(path)
	if err != nil {
		return SignalQuality{}, false
	}
	defer f.Close()
	// The native sidecar is small. Bound reads even if another process has
	// replaced it with a malformed or unexpectedly large file.
	data, err := io.ReadAll(io.LimitReader(f, (64<<10)+1))
	if err != nil || len(data) > 64<<10 {
		return SignalQuality{}, false
	}
	var snap qmanagerSnapshot
	if json.Unmarshal(data, &snap) != nil || snap.Version != 1 || snap.State != "up" ||
		snap.Mono == nil || snap.Registered == nil || !*snap.Registered || snap.Data == nil ||
		snap.Data.Signal.LTE == nil || snap.Data.Signal.NR != nil ||
		uptimeSeconds < *snap.Mono || uptimeSeconds-*snap.Mono > 5 {
		return SignalQuality{}, false
	}
	lte := snap.Data.Signal.LTE
	var sig SignalQuality
	if lte.RSRP != nil && lte.RSRP.Value != nil && *lte.RSRP.Value >= -150 && *lte.RSRP.Value < 0 {
		sig.RSRP = *lte.RSRP.Value
	}
	if lte.RSRQ != nil && lte.RSRQ.Value != nil && *lte.RSRQ.Value >= -40 && *lte.RSRQ.Value < 0 {
		sig.RSRQ = *lte.RSRQ.Value
	}
	if lte.RSSI != nil && lte.RSSI.Value != nil && *lte.RSSI.Value >= -130 && *lte.RSSI.Value < 0 {
		sig.RSSI = *lte.RSSI.Value
		csq := (sig.RSSI + 113) / 2
		if csq < 0 {
			csq = 0
		} else if csq > 31 {
			csq = 31
		}
		sig.CSQ = csq
		sig.Bars = csqToBars(csq)
	}
	if lte.SINR != nil && lte.SINR.Value != nil && *lte.SINR.Value >= -30 && *lte.SINR.Value <= 50 {
		sig.SINR = *lte.SINR.Value
	}
	return sig, sig.RSRP != 0 || sig.RSRQ != 0 || sig.RSSI != 0 || sig.SINR != 0
}
