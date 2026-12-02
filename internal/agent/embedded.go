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
