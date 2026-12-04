package embedcore

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"log"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"sync/atomic"

	"wantastic-agent/internal/accounts"
	"wantastic-agent/internal/agent"
	"wantastic-agent/internal/config"
	"wantastic-agent/internal/device"
	"wantastic-agent/internal/platform/budget"
)

// configFileName is the active account's configuration inside the state
// directory, where the accounts store and exit-node state also live.
const configFileName = "config.conf"

// logFileName is the core's log in the state directory; the extension has
// no terminal. It is moved aside to logFileName+".1" at a start once it
// passes logRotateSize.
const (
	logFileName   = "wantastic-core.log"
	logRotateSize = 4 << 20
)

// engine is the one running core of this process.
type engine struct {
	// mu guards sess and is held while an agent starts or stops, never while
	// a configuration loads: resolving a hostname endpoint retries for about
	// a minute offline, and wt_stop must not wait for that.
	mu   sync.Mutex
	sess *session
	// agt is the running agent. It is nil outside a session, and inside one
	// while an account switch runs or after no account could start.
	agt     atomic.Pointer[agent.Agent]
	logFile *os.File
}

// session lasts from wt_start to wt_stop.
type session struct {
	ctx     context.Context
	cancel  context.CancelFunc
	cfgPath string
	// build serialises the agent starts of the session: the first one,
	// account switches and a connect after a failed switch. stop never
	// takes it.
	build sync.Mutex
}

var core engine

// errStopped is returned by an agent start the session ended under.
var errStopped = errors.New("the core was stopped")

// loadConfig reads an account configuration; tests replace it.
var loadConfig = config.LoadFromFile

// start runs the agent in embedded mode on tunFD. configJSON, when set, is
// written to stateDir/config.conf first; when empty the stored file is used
// (it is what the core itself keeps current: account switches and settings
// such as local access are saved there).
func start(configJSON string, tunFD int, stateDir string) error {
	// The memory budget (the iOS one on iOS) holds from the first tunnel:
	// the WireGuard sizes are read when the device is created.
	applyBudget(budget.Current())
	s, err := core.open(configJSON, tunFD, stateDir)
	if err != nil {
		return err
	}
	s.build.Lock()
	_, err = core.startAgent(s)
	s.build.Unlock()
	if err != nil {
		core.end(s)
		return err
	}
	go core.runAccountSwitches(s)
	log.Printf("Core started on tun fd %d with state in %s", tunFD, stateDir)
	events.notify(eventSettings)
	events.notify(eventState)
	return nil
}

// open begins a session: state directory, log, configuration and embedded
// mode. No agent runs yet.
func (e *engine) open(configJSON string, tunFD int, stateDir string) (*session, error) {
	e.mu.Lock()
	defer e.mu.Unlock()
	if e.sess != nil {
		return nil, errors.New("the core is already running")
	}
	stateDir = strings.TrimSpace(stateDir)
	if stateDir == "" {
		return nil, errors.New("a state directory is required")
	}
	if err := os.MkdirAll(stateDir, 0o700); err != nil {
		return nil, fmt.Errorf("state directory: %w", err)
	}
	e.openLog(stateDir)
	// Keys, the device serial, WUSP caches and the IPC port file all follow
	// these into the App Group container.
	os.Setenv("WANTASTIC_STATE_DIR", stateDir)
	os.Setenv("WANTASTIC_CONFIG_DIR", stateDir)

	cfgPath := filepath.Join(stateDir, configFileName)
	if strings.TrimSpace(configJSON) != "" {
		if err := writeConfig(cfgPath, []byte(configJSON)); err != nil {
			return nil, err
		}
	}
	if err := device.EnableEmbedded(tunFD, func() { events.notify(eventSettings) }); err != nil {
		return nil, err
	}
	// A switch asked for in an earlier session is not this one's to run.
	for drained := false; !drained; {
		select {
		case <-agent.AccountSwitches():
		default:
			drained = true
		}
	}
	events.forgetSettings()
	ctx, cancel := context.WithCancel(context.Background())
	e.sess = &session{ctx: ctx, cancel: cancel, cfgPath: cfgPath}
	return e.sess, nil
}

// stop ends the session: it stops the agent if one runs and leaves embedded
// mode, also after a failed account switch left no agent. It returns at
// once even while an agent start waits for its configuration to load; that
// start then finds the session gone and gives up. The tun fd stays open; it
// belongs to the extension.
func stop() {
	core.mu.Lock()
	s := core.sess
	core.mu.Unlock()
	if s != nil {
		core.end(s)
	}
}

// end ends session s, unless it already ended.
func (e *engine) end(s *session) {
	e.mu.Lock()
	defer e.mu.Unlock()
	if e.sess != s {
		return
	}
	e.sess = nil
	s.cancel()
	if agt := e.agt.Swap(nil); agt != nil {
		if err := agt.Stop(); err != nil {
			log.Printf("Core stop: %v", err)
		}
	}
	device.DisableEmbedded()
	events.forgetSettings()
	log.Printf("Core stopped")
	events.notify(eventState)
}

// session returns the current session, or nil.
func (e *engine) session() *session {
	e.mu.Lock()
	defer e.mu.Unlock()
	return e.sess
}

// startAgent loads the session's configuration and starts an agent on it,
// which becomes the running one. The caller holds s.build and no agent runs.
// The configuration loads without e.mu; the start itself holds it, so it
// never overlaps stop (which leaves embedded mode: a start then would
// create an interface of its own).
func (e *engine) startAgent(s *session) (*agent.Agent, error) {
	cfg, err := loadConfig(s.cfgPath)
	if err != nil {
		return nil, err
	}
	// The extension's utun is a system TUN: exit node and local access
	// work on it. Updates come with the app.
	cfg.Interface.TUNMode = true
	cfg.AutoUpdate = false

	e.mu.Lock()
	defer e.mu.Unlock()
	if e.sess != s {
		return nil, errStopped
	}
	agt, err := agent.New(cfg)
	if err != nil {
		return nil, err
	}
	if err := agt.Start(s.ctx); err != nil {
		return nil, err
	}
	e.agt.Store(agt)
	return agt, nil
}

// restart starts the session's agent again when none runs (a connect after
// a failed account switch) and returns the running agent.
func (e *engine) restart() (*agent.Agent, error) {
	s := e.session()
	if s == nil {
		return nil, errors.New("the core is not running")
	}
	if !s.build.TryLock() {
		return nil, errors.New("an account switch is in progress; try again shortly")
	}
	defer s.build.Unlock()
	if agt := e.agt.Load(); agt != nil {
		return agt, nil
	}
	log.Printf("Core: starting the active account again")
	agt, err := e.startAgent(s)
	if err != nil {
		return nil, err
	}
	events.notify(eventSettings)
	return agt, nil
}

// runAccountSwitches does what wantasticd's run loop does for the accounts
// API: the handler only queues the switch.
func (e *engine) runAccountSwitches(s *session) {
	for {
		select {
		case <-s.ctx.Done():
			return
		case id := <-agent.AccountSwitches():
			e.switchAccount(s, id)
		}
	}
}

// switchAccount stops the agent, makes account id the active configuration
// and starts on it. When that account cannot start, the previous one is made
// active and started again, so a bad switch never leaves the tunnel down.
// When neither starts no agent runs; a connect tries the active account
// again. Mirrors the desktop account switching flow.
func (e *engine) switchAccount(s *session, id string) {
	s.build.Lock()
	defer s.build.Unlock()
	store := accounts.Open(s.cfgPath)
	previous := ""
	if list, err := store.List(); err == nil {
		for _, a := range list {
			if a.Active {
				previous = a.ID
			}
		}
	}
	e.mu.Lock()
	if e.sess != s {
		e.mu.Unlock()
		return
	}
	log.Printf("Accounts: switching to %s", id)
	if cur := e.agt.Swap(nil); cur != nil {
		if err := cur.Stop(); err != nil {
			log.Printf("Accounts: stop before switching: %v", err)
		}
	}
	e.mu.Unlock()
	defer func() {
		events.notify(eventSettings)
		events.notify(eventState)
	}()

	_, err := store.Use(id)
	if err == nil {
		if _, err = e.startAgent(s); err == nil {
			log.Printf("Accounts: now connected with account %s", id)
			return
		}
	}
	if errors.Is(err, errStopped) {
		return
	}
	log.Printf("Accounts: switch to %s failed (%v); going back to %s", id, err, previous)
	if previous != "" {
		if _, uerr := store.Use(previous); uerr != nil {
			log.Printf("Accounts: restore %s: %v", previous, uerr)
		}
	}
	if _, err := e.startAgent(s); err != nil && !errors.Is(err, errStopped) {
		log.Printf("Accounts: the previous account did not start again (%v); connect to try again", err)
	}
}

// writeConfig stores the account configuration the extension was started
// with, unless the file already holds exactly that.
func writeConfig(path string, data []byte) error {
	var probe map[string]json.RawMessage
	if err := json.Unmarshal(data, &probe); err != nil {
		return fmt.Errorf("configuration is not a JSON object: %w", err)
	}
	if old, err := os.ReadFile(path); err == nil && bytes.Equal(old, data) {
		return nil
	}
	tmp := path + ".tmp"
	if err := os.WriteFile(tmp, data, 0o600); err != nil {
		return fmt.Errorf("write configuration: %w", err)
	}
	if err := os.Rename(tmp, path); err != nil {
		os.Remove(tmp)
		return fmt.Errorf("write configuration: %w", err)
	}
	return nil
}

// openLog sends the log to stateDir/wantastic-core.log as well as stderr.
func (e *engine) openLog(stateDir string) {
	path := filepath.Join(stateDir, logFileName)
	if fi, err := os.Stat(path); err == nil && fi.Size() > logRotateSize {
		_ = os.Rename(path, path+".1")
	}
	f, err := os.OpenFile(path, os.O_CREATE|os.O_WRONLY|os.O_APPEND, 0o600)
	if err != nil {
		log.Printf("Core log file %s: %v", path, err)
		return
	}
	log.SetOutput(logWriters(f))
	if e.logFile != nil {
		e.logFile.Close()
	}
	e.logFile = f
}

// running returns the running agent, or nil.
func running() *agent.Agent { return core.agt.Load() }

// networkSettings returns the settings the extension must apply; empty
// (no addresses or routes) while the core is stopped.
func networkSettings() device.NetworkSettings {
	if agt := running(); agt != nil {
		return agt.NetworkSettings()
	}
	return (*device.Device)(nil).NetworkSettings()
}
