package agent

import (
	"context"
	"errors"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"wantastic-agent/internal/wusp"
)

type blockingCacheBackend struct {
	mu      sync.Mutex
	calls   int
	started chan struct{}
	release chan struct{}
}

func (b *blockingCacheBackend) Collect(ctx context.Context, _ ...string) (*wusp.Message, error) {
	b.mu.Lock()
	b.calls++
	if b.calls == 1 {
		close(b.started)
	}
	b.mu.Unlock()

	select {
	case <-b.release:
		msg := wusp.NewMessage()
		msg.Set("Device.Cellular.Interface.1.IMEI", wusp.String("123456789012345"))
		msg.Set("Device.DeviceInfo.Manufacturer", wusp.String("Wantastic"))
		return msg, nil
	case <-ctx.Done():
		return nil, ctx.Err()
	}
}

func (b *blockingCacheBackend) Set(context.Context, string, wusp.Value) error { return nil }

func (b *blockingCacheBackend) Delete(context.Context, ...string) error { return nil }

func (b *blockingCacheBackend) callCount() int {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.calls
}

type staticCacheBackend struct {
	msg *wusp.Message
}

func (b staticCacheBackend) Collect(context.Context, ...string) (*wusp.Message, error) {
	return cloneCachedMessage(b.msg), nil
}

func (b staticCacheBackend) Set(context.Context, string, wusp.Value) error { return nil }

func (b staticCacheBackend) Delete(context.Context, ...string) error { return nil }

func TestPersistentDataModelCacheColdCollectSingleFlights(t *testing.T) {
	backend := &blockingCacheBackend{started: make(chan struct{}), release: make(chan struct{})}
	cache := newPersistentDataModelCache(backend, t.TempDir()+"/model.cache", time.Minute)

	const workers = 4
	start := make(chan struct{})
	ready := make(chan struct{}, workers)
	results := make(chan *wusp.Message, workers)
	errs := make(chan error, workers)
	for i := 0; i < workers; i++ {
		go func() {
			ready <- struct{}{}
			<-start
			msg, err := cache.Collect(context.Background(), "Device.Cellular.")
			if err != nil {
				errs <- err
				return
			}
			results <- msg
		}()
	}
	for i := 0; i < workers; i++ {
		<-ready
	}
	close(start)

	select {
	case <-backend.started:
	case <-time.After(time.Second):
		t.Fatal("cold cache never started a refresh")
	}
	close(backend.release)

	for i := 0; i < workers; i++ {
		select {
		case err := <-errs:
			t.Fatalf("Collect returned error: %v", err)
		case msg := <-results:
			if value, ok := msg.Get("Device.Cellular.Interface.1.IMEI"); !ok || wusp.ValueToString(value) != "123456789012345" {
				t.Fatalf("unexpected cellular response: %#v", msg.Fields)
			}
		case <-time.After(time.Second):
			t.Fatal("Collect did not finish after cache refresh")
		}
	}
	if calls := backend.callCount(); calls != 1 {
		t.Fatalf("backend Collect calls=%d want 1", calls)
	}
}

func TestPersistentDataModelCacheWaitHonorsContext(t *testing.T) {
	backend := &blockingCacheBackend{started: make(chan struct{}), release: make(chan struct{})}
	cache := newPersistentDataModelCache(backend, t.TempDir()+"/model.cache", time.Minute)

	ownerDone := make(chan error, 1)
	go func() {
		_, err := cache.Collect(context.Background(), "Device.Cellular.")
		ownerDone <- err
	}()
	select {
	case <-backend.started:
	case <-time.After(time.Second):
		t.Fatal("cold cache never started a refresh")
	}

	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Millisecond)
	defer cancel()
	_, err := cache.Collect(ctx, "Device.DeviceInfo.")
	if !errors.Is(err, context.DeadlineExceeded) {
		t.Fatalf("waiting Collect error=%v want context deadline", err)
	}
	if calls := backend.callCount(); calls != 1 {
		t.Fatalf("backend Collect calls=%d want 1", calls)
	}

	close(backend.release)
	select {
	case err := <-ownerDone:
		if err != nil {
			t.Fatalf("owner Collect returned error: %v", err)
		}
	case <-time.After(time.Second):
		t.Fatal("owner Collect did not finish")
	}
}

func TestPersistentDataModelCacheSetDoesNotWaitForFullRefresh(t *testing.T) {
	backend := &blockingCacheBackend{started: make(chan struct{}), release: make(chan struct{})}
	cache := newPersistentDataModelCache(backend, t.TempDir()+"/model.cache", time.Minute)
	cache.mu.Lock()
	cache.msg = wusp.NewMessage()
	cache.msg.Set("Device.WiFi.Radio.1.Channel", wusp.Uint(36))
	cache.mu.Unlock()

	startedAt := time.Now()
	if err := cache.Set(context.Background(), "Device.WiFi.Radio.1.Channel", wusp.Uint(44)); err != nil {
		t.Fatalf("Set returned error: %v", err)
	}
	if elapsed := time.Since(startedAt); elapsed > 100*time.Millisecond {
		t.Fatalf("Set waited for full refresh: %s", elapsed)
	}
	msg, err := cache.Collect(context.Background(), "Device.WiFi.Radio.1.Channel")
	if err != nil {
		t.Fatalf("Collect patched cache: %v", err)
	}
	value, ok := msg.Get("Device.WiFi.Radio.1.Channel")
	if !ok || value.AsUint() != 44 {
		t.Fatalf("patched channel=%v present=%t want 44", value, ok)
	}
	select {
	case <-backend.started:
	case <-time.After(time.Second):
		t.Fatal("asynchronous reconciliation did not start")
	}
	cache.mu.RLock()
	refreshDone := cache.refreshDone
	cache.mu.RUnlock()
	close(backend.release)
	select {
	case <-refreshDone:
	case <-time.After(time.Second):
		t.Fatal("asynchronous reconciliation did not finish")
	}
}

func TestPreserveLastCompleteCellularSnapshot(t *testing.T) {
	previous := wusp.NewMessage()
	previous.Set("Device.DeviceInfo.HostName", wusp.String("before"))
	previous.Set("Device.Cellular.Interface.1.Name", wusp.String("rmnet_data0"))
	previous.Set("Device.Cellular.Interface.1.RSRP", wusp.Int(-96))
	previous.Set("Device.WUSP_CellularTelemetry.Interface.1.Model", wusp.String("RM520N-GL"))
	previous.Set("Device.WUSP_CellularControl.Interface.1.SupportedOperations", wusp.String("SendSMS"))
	previous.Set("Device.WUSP_GNSS.Receiver.1.Status", wusp.String("Fix3D"))

	partial := wusp.NewMessage()
	partial.Set("Device.DeviceInfo.HostName", wusp.String("after"))
	partial.Set("Device.Cellular.InterfaceNumberOfEntries", wusp.Uint(0))
	partial.Set("Device.WUSP_CellularTelemetry.InterfaceNumberOfEntries", wusp.Uint(0))
	partial.Set("Device.WUSP_CellularTelemetry.DiscoveryState", wusp.String("Unknown"))

	merged := preserveLastCompleteCellularSnapshot(previous, partial)
	if value, ok := merged.Get("Device.DeviceInfo.HostName"); !ok || wusp.ValueToString(value) != "after" {
		t.Fatalf("host update not preserved: %#v", merged.Fields)
	}
	for _, path := range []string{
		"Device.Cellular.Interface.1.RSRP",
		"Device.WUSP_CellularTelemetry.Interface.1.Model",
		"Device.WUSP_CellularControl.Interface.1.SupportedOperations",
		"Device.WUSP_GNSS.Receiver.1.Status",
	} {
		if _, ok := merged.Get(path); !ok {
			t.Fatalf("missing retained field %s", path)
		}
	}
	if value, ok := merged.Get("Device.WUSP_CellularTelemetry.Interface.1.Presence"); !ok || wusp.ValueToString(value) != "Stale" {
		t.Fatalf("retained modem was not marked stale: %#v", merged.Fields)
	}
}

func TestConfirmedAbsentCellularSnapshotDoesNotRestorePreviousModem(t *testing.T) {
	previous := wusp.NewMessage()
	previous.Set("Device.Cellular.InterfaceNumberOfEntries", wusp.Uint(1))
	previous.Set("Device.Cellular.Interface.1.Name", wusp.String("rmnet_data0"))
	previous.Set("Device.WUSP_CellularTelemetry.Interface.1.Model", wusp.String("RM520N-GL"))

	current := wusp.NewMessage()
	current.Set("Device.Cellular.InterfaceNumberOfEntries", wusp.Uint(0))
	current.Set("Device.WUSP_CellularTelemetry.InterfaceNumberOfEntries", wusp.Uint(0))
	current.Set("Device.WUSP_CellularTelemetry.DiscoveryState", wusp.String("Absent"))

	merged := preserveLastCompleteCellularSnapshot(previous, current)
	if _, ok := merged.Get("Device.Cellular.Interface.1.Name"); ok {
		t.Fatalf("confirmed absence restored cached modem: %#v", merged.Fields)
	}
}

func TestCompleteCellularSnapshotReplacesPreviousFields(t *testing.T) {
	previous := wusp.NewMessage()
	previous.Set("Device.Cellular.Interface.1.Name", wusp.String("rmnet_data0"))
	previous.Set("Device.Cellular.Interface.1.RSRP", wusp.Int(-96))

	current := wusp.NewMessage()
	current.Set("Device.Cellular.Interface.1.Name", wusp.String("rmnet_data0"))
	current.Set("Device.Cellular.Interface.1.RSRP", wusp.Int(-88))

	merged := preserveLastCompleteCellularSnapshot(previous, current)
	value, ok := merged.Get("Device.Cellular.Interface.1.RSRP")
	if !ok || value.AsInt() != -88 {
		t.Fatalf("RSRP=%v want -88", value)
	}
}

func TestPersistentDataModelCachePatchPersistsSMSInbox(t *testing.T) {
	cachePath := t.TempDir() + "/model.cache"
	cache := newPersistentDataModelCache(staticCacheBackend{
		msg: func() *wusp.Message {
			msg := wusp.NewMessage()
			msg.Set("Device.DeviceInfo.HostName", wusp.String("sdx65"))
			msg.Set("Device.WUSP_CellularControl.Interface.1.SMSInboxJSON", wusp.String(""))
			return msg
		}(),
	}, cachePath, time.Minute)

	patch := cellularOperateStatus(1, "Success", "SMS inbox refreshed", `[{"storage":"ME","index":7,"body":"hello"}]`)
	if err := cache.Patch(patch); err != nil {
		t.Fatalf("Patch returned error: %v", err)
	}

	msg, err := cache.Collect(context.Background(), "Device.WUSP_CellularControl.")
	if err != nil {
		t.Fatalf("Collect returned error: %v", err)
	}
	value, ok := msg.Get("Device.WUSP_CellularControl.Interface.1.SMSInboxJSON")
	if !ok || wusp.ValueToString(value) == "" {
		t.Fatalf("SMSInboxJSON was not patched into cache: %#v", msg.Fields)
	}

	reloaded := newPersistentDataModelCache(staticCacheBackend{}, cachePath, time.Minute)
	msg, err = reloaded.Collect(context.Background(), "Device.WUSP_CellularControl.")
	if err != nil {
		t.Fatalf("reloaded Collect returned error: %v", err)
	}
	value, ok = msg.Get("Device.WUSP_CellularControl.Interface.1.SMSInboxJSON")
	if !ok || !strings.Contains(wusp.ValueToString(value), `"body":"hello"`) {
		t.Fatalf("SMSInboxJSON was not persisted: %#v", msg.Fields)
	}
}

func TestPreserveLastSMSInboxSnapshot(t *testing.T) {
	previous := wusp.NewMessage()
	previous.Set("Device.WUSP_CellularControl.Interface.1.SMSInboxJSON", wusp.String(`[{"body":"kept"}]`))
	previous.Set("Device.WUSP_CellularControl.Interface.1.LastCommandStatus", wusp.String("Success"))

	current := wusp.NewMessage()
	current.Set("Device.WUSP_CellularControl.Interface.1.SMSInboxJSON", wusp.String(""))
	current.Set("Device.WUSP_CellularControl.Interface.1.LastCommandStatus", wusp.String("Idle"))

	merged := preserveLastSMSInboxSnapshot(previous, current)
	value, ok := merged.Get("Device.WUSP_CellularControl.Interface.1.SMSInboxJSON")
	if !ok || wusp.ValueToString(value) != `[{"body":"kept"}]` {
		t.Fatalf("SMSInboxJSON=%q want preserved inbox", wusp.ValueToString(value))
	}
	status, ok := merged.Get("Device.WUSP_CellularControl.Interface.1.LastCommandStatus")
	if !ok || wusp.ValueToString(status) != "Idle" {
		t.Fatalf("LastCommandStatus=%q want current status", wusp.ValueToString(status))
	}
}

type countingCacheBackend struct {
	mu    sync.Mutex
	calls int
	gate  chan struct{} // when set, the first Collect waits on it
}

func (b *countingCacheBackend) Collect(ctx context.Context, _ ...string) (*wusp.Message, error) {
	b.mu.Lock()
	b.calls++
	first := b.calls == 1
	b.mu.Unlock()
	if first && b.gate != nil {
		<-b.gate
	}
	msg := wusp.NewMessage()
	msg.Set("Device.DeviceInfo.Manufacturer", wusp.String("Wantastic"))
	return msg, nil
}

func (b *countingCacheBackend) Set(context.Context, string, wusp.Value) error { return nil }

func (b *countingCacheBackend) Delete(context.Context, ...string) error { return nil }

func (b *countingCacheBackend) count() int {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.calls
}

// A write that lands while a sweep is running gets its own sweep afterwards
// instead of waiting for the next periodic refresh.
func TestPersistentDataModelCacheMutationDuringRefreshReruns(t *testing.T) {
	backend := &countingCacheBackend{gate: make(chan struct{})}
	cache := newPersistentDataModelCache(backend, t.TempDir()+"/model.cache", time.Hour)
	cache.refreshAsync()
	deadline := time.Now().Add(time.Second)
	for backend.count() == 0 && time.Now().Before(deadline) {
		time.Sleep(5 * time.Millisecond)
	}
	if err := cache.Set(context.Background(), "Device.WiFi.Radio.1.Channel", wusp.Uint(44)); err != nil {
		t.Fatal(err)
	}
	close(backend.gate)
	deadline = time.Now().Add(2 * time.Second)
	for backend.count() < 2 && time.Now().Before(deadline) {
		time.Sleep(5 * time.Millisecond)
	}
	if got := backend.count(); got < 2 {
		t.Fatalf("collections = %d, want a second sweep after the mid-sweep write", got)
	}
}

func TestPersistentDataModelCacheRefreshDueWhileWatched(t *testing.T) {
	cache := newPersistentDataModelCache(staticCacheBackend{msg: wusp.NewMessage()}, t.TempDir()+"/model.cache", time.Minute)
	now := time.Now()
	cache.lastRefresh = now.Add(-20 * time.Second)
	if cache.refreshDue(now) {
		t.Fatal("unwatched cache refreshed before its 60s interval")
	}
	cache.MarkWatched()
	if !cache.refreshDue(now) {
		t.Fatal("watched cache did not refresh after 20s")
	}
	cache.lastRefresh = now.Add(-2 * time.Second)
	if cache.refreshDue(now) {
		t.Fatal("watched cache refreshed again after 2s")
	}
}

// TestReplaceFileConcurrent: saves running at once must all succeed and
// leave one complete file (a shared temp name made one of them fail).
func TestReplaceFileConcurrent(t *testing.T) {
	path := filepath.Join(t.TempDir(), "wusp-datamodel.cache")
	var wg sync.WaitGroup
	errs := make(chan error, 32)
	for i := 0; i < 32; i++ {
		wg.Add(1)
		go func(i int) {
			defer wg.Done()
			errs <- replaceFile(path, []byte(strings.Repeat(string(rune('a'+i%26)), 4096)))
		}(i)
	}
	wg.Wait()
	close(errs)
	for err := range errs {
		if err != nil {
			t.Fatalf("concurrent save failed: %v", err)
		}
	}
	data, err := os.ReadFile(path)
	if err != nil || len(data) != 4096 || strings.Count(string(data), string(data[0])) != 4096 {
		t.Fatalf("file is not one complete write: len=%d err=%v", len(data), err)
	}
	if left, _ := filepath.Glob(path + ".*.tmp"); len(left) != 0 {
		t.Fatalf("temporary files left behind: %v", left)
	}
}

// The cache round-trips by path (encodeCacheMessage clears registry IDs).
func TestDataModelCacheEncodesPaths(t *testing.T) {
	msg := wusp.NewMessage()
	msg.Set("Device.DeviceInfo.HostName", wusp.String("G1TK7EY00023A"))
	msg.Set("Device.WiFi.RadioNumberOfEntries", wusp.Uint(2))
	encoded, err := encodeCacheMessage(msg)
	if err != nil {
		t.Fatal(err)
	}
	decoded, err := wusp.DecodeMessageLenient(encoded)
	if err != nil {
		t.Fatal(err)
	}
	if v, ok := decoded.Get("Device.DeviceInfo.HostName"); !ok || v.AsString() != "G1TK7EY00023A" {
		t.Fatalf("hostname round trip: %v %v", v, ok)
	}
}

// A Set echoes the written value through Patch; secrets must never reach the
// cache (memory or the file on disk).
func TestPersistentDataModelCachePatchDropsSecrets(t *testing.T) {
	cachePath := t.TempDir() + "/model.cache"
	cache := newPersistentDataModelCache(staticCacheBackend{
		msg: func() *wusp.Message {
			msg := wusp.NewMessage()
			msg.Set("Device.WiFi.SSID.1.SSID", wusp.String("old"))
			return msg
		}(),
	}, cachePath, time.Minute)
	patch := wusp.NewMessage()
	patch.Set("Device.WiFi.SSID.1.SSID", wusp.String("Casa"))
	patch.Set("Device.WiFi.AccessPoint.1.Security.KeyPassphrase", wusp.String("hunter2secret"))
	patch.Set("Device.WiFi.AccessPoint.1.Security.PreSharedKey", wusp.String("00112233"))
	patch.Set("Device.WUSP_ONU.Network.SSID.1.Passphrase", wusp.String("hunter2secret"))
	if err := cache.Patch(patch); err != nil {
		t.Fatalf("Patch: %v", err)
	}
	msg, err := cache.Collect(context.Background(), "Device.")
	if err != nil {
		t.Fatalf("Collect: %v", err)
	}
	if v, _ := msg.Get("Device.WiFi.SSID.1.SSID"); wusp.ValueToString(v) != "Casa" {
		t.Fatalf("non-secret field not patched: %#v", msg.Fields)
	}
	for _, f := range msg.Fields {
		if strings.Contains(wusp.ValueToString(f.Val), "hunter2") || strings.Contains(wusp.ValueToString(f.Val), "00112233") {
			t.Fatalf("secret %s kept in cache", f.Path)
		}
	}
	raw, err := os.ReadFile(cachePath)
	if err != nil {
		t.Fatalf("read cache file: %v", err)
	}
	if strings.Contains(string(raw), "hunter2") || strings.Contains(string(raw), "00112233") {
		t.Fatalf("secret written to the cache file")
	}
}
