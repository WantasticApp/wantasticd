package agent

import (
	"context"
	"errors"
	"net/http"
	"net/http/httptest"
	"testing"

	"wantastic-agent/internal/config"
	"wantastic-agent/internal/update"
)

type fakeMigration struct {
	hold   error
	steps  int
	worked bool
	served update.TunnelControl
}

func (f *fakeMigration) Step(context.Context) bool { f.steps++; return f.worked }
func (f *fakeMigration) TunnelHold() error         { return f.hold }
func (f *fakeMigration) Status() any {
	return update.MigrationStatus{State: update.PhaseWaitingUser}
}
func (f *fakeMigration) ServeMigration(w http.ResponseWriter, r *http.Request, tc update.TunnelControl) {
	f.served = tc
	w.WriteHeader(http.StatusTeapot)
}

func withMigration(t *testing.T, m Migration) {
	t.Helper()
	SetMigration(m)
	t.Cleanup(func() { SetMigration(nil) })
}

// T6 (agent side): without a migration (the embedded core, Linux, Windows)
// the endpoints do not exist and nothing is held; with one, its hold
// refuses account changes and Connect, and the API hands it the agent.
func TestMigrationEndpointsAbsentByDefault(t *testing.T) {
	SetMigration(nil)
	s := &APIServer{agent: &Agent{}}
	rec := httptest.NewRecorder()
	s.handleMigration(rec, httptest.NewRequest(http.MethodPost, "/api/migration/release", nil))
	if rec.Code != http.StatusNotFound {
		t.Fatalf("code %d", rec.Code)
	}
	if err := tunnelHold(); err != nil {
		t.Fatalf("hold without a migration: %v", err)
	}
}

func TestMigrationEndpointsDelegate(t *testing.T) {
	f := &fakeMigration{}
	withMigration(t, f)
	a := &Agent{config: &config.Config{}}
	a.config.Interface.DNS = []string{"10.6.81.33", "1.1.1.1"}
	s := &APIServer{agent: a}
	rec := httptest.NewRecorder()
	s.handleMigration(rec, httptest.NewRequest(http.MethodPost, "/api/migration/ready", nil))
	if rec.Code != http.StatusTeapot || f.served == nil {
		t.Fatalf("not delegated: %d", rec.Code)
	}
	if got := f.served.HubAddress(); got != "10.6.81.33" {
		t.Fatalf("hub address %q", got)
	}
}

func TestMigrationHoldRefusesAccountsAndConnect(t *testing.T) {
	f := &fakeMigration{hold: update.ErrTunnelHeld}
	withMigration(t, f)
	s := &APIServer{agent: &Agent{}}
	for _, h := range []func(http.ResponseWriter, *http.Request){s.handleAccountAdd, s.handleAccountUse, s.handleAccountRemove, s.handleAccountRename} {
		rec := httptest.NewRecorder()
		h(rec, withHeader(httptest.NewRequest(http.MethodPost, "/x?id=a", nil)))
		if rec.Code != http.StatusConflict {
			t.Fatalf("account change while migrating: %d", rec.Code)
		}
	}
	if err := tunnelHold(); !errors.Is(err, update.ErrTunnelHeld) {
		t.Fatalf("hold %v", err)
	}
}

func TestMigrationStepReplacesUpdateTick(t *testing.T) {
	f := &fakeMigration{worked: true}
	withMigration(t, f)
	if m := currentMigration(); m == nil || !m.Step(context.Background()) || f.steps != 1 {
		t.Fatal("step not reachable")
	}
}
