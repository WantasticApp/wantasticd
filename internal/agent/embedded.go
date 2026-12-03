package agent

import (
	"net/http"

	"wantastic-agent/internal/device"
)

// LocalAPI returns the handler behind the local IPC API, for a host that
// serves its requests in-process instead of over localhost (the macOS app
// extension, where the engine runs embedded and opens no listener).
func (a *Agent) LocalAPI() http.Handler {
	return a.apiServer.server.Handler
}

// NetworkSettings is what the host of an embedded engine applies to its
// tunnel interface; see device.NetworkSettings.
func (a *Agent) NetworkSettings() device.NetworkSettings {
	return a.device.NetworkSettings()
}

// NetworkChanged tells the engine that the host's network path changed; see
// device.Device.NetworkChanged.
func (a *Agent) NetworkChanged() error {
	if a.device == nil {
		return nil
	}
	return a.device.NetworkChanged()
}

// WokeFromSleep forwards the host's wake from a long sleep (Android Doze)
// to the device: network.changed's checks plus keepalives and a new P2P
// epoch; see device.Device.WokeFromSleep.
func (a *Agent) WokeFromSleep() error {
	if a.device == nil {
		return nil
	}
	return a.device.WokeFromSleep()
}

// P2PDiagnostics returns the P2P client's state for the host's diagnostics
// (nil when the tunnel is down); see device.Device.P2PDiagnostics.
func (a *Agent) P2PDiagnostics() any {
	if a == nil || a.device == nil {
		return nil
	}
	if d := a.device.P2PDiagnostics(); d != nil {
		return d
	}
	return nil
}
