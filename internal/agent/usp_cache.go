package agent

import (
	"context"
	"encoding/json"
	"fmt"
	"log"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"sync"
	"time"

	"wantastic-agent/internal/diaglog"
	"wantastic-agent/internal/platform/budget"
	"wantastic-agent/internal/wusp"
)

type persistentDataModelCache struct {
	backend  wusp.DataBackend
	path     string
	interval time.Duration

	mu          sync.RWMutex
	msg         *wusp.Message
	refreshing  bool
	refreshDone chan struct{}
	// rerun asks for one more refresh once the running one ends: a write
	// that landed mid-sweep must not wait for the next periodic refresh.
	rerun          bool
	lastRefresh    time.Time
	watchedUntil   time.Time
	lastRefreshErr error
	changeObserver func(previous, current *wusp.Message)
	startOnce      sync.Once
	// onDemand, when set, re-reads the device pages behind an explicit Get
	// of a subtree (OLT pages the collection cycle does not read). It
	// returns the fresh fields and the path prefixes they replace, or nil
	// when the cached values stand.
	onDemand func(ctx context.Context, paths []string) (*wusp.Message, []string)
}

// onDemandRefreshTimeout bounds one on-demand subtree refresh.
const onDemandRefreshTimeout = 20 * time.Second

type dataModelCacheRefreshStatus struct {
	UpdatedAt          time.Time `json:"updated_at"`
	State              string    `json:"state"`
	FieldCount         int       `json:"field_count"`
	CellularFieldCount int       `json:"cellular_field_count"`
	Error              string    `json:"error,omitempty"`
}

func newPersistentDataModelCache(backend wusp.DataBackend, path string, interval time.Duration) *persistentDataModelCache {
	c := &persistentDataModelCache{backend: backend, path: path, interval: interval}
	if c.interval <= 0 {
		c.interval = time.Minute
	}
	c.load()
	return c
}

func (c *persistentDataModelCache) Collect(ctx context.Context, paths ...string) (*wusp.Message, error) {
	if ctx == nil {
		ctx = context.Background()
	}
	c.mu.RLock()
	warm := c.msg != nil && len(c.msg.Fields) > 0
	c.mu.RUnlock()
	if warm {
		// Only a warm cache: on a cold one the full warm-up runs first.
		c.refreshOnDemand(ctx, paths)
	}
	c.mu.RLock()
	msg := cloneCachedMessage(c.msg)
	c.mu.RUnlock()
	if len(msg.Fields) > 0 {
		return subsetCachedMessage(msg, paths...), nil
	}

	// A cold cache must not fan out several simultaneous modem sweeps when the
	// controller asks for its sectioned WUSP snapshot. Join the active warm-up,
	// or become the single caller that populates the cache.
	if err := c.ensureSnapshot(ctx); err != nil {
		return nil, err
	}
	c.mu.RLock()
	msg = cloneCachedMessage(c.msg)
	c.mu.RUnlock()
	if len(msg.Fields) == 0 {
		return nil, fmt.Errorf("collect data model cache: empty snapshot")
	}
	return subsetCachedMessage(msg, paths...), nil
}

// Value returns one cached parameter without triggering a collection.
func (c *persistentDataModelCache) Value(path string) (wusp.Value, bool) {
	c.mu.RLock()
	defer c.mu.RUnlock()
	if c.msg == nil {
		return wusp.Value{}, false
	}
	return c.msg.Get(path)
}

func (c *persistentDataModelCache) Set(ctx context.Context, path string, value wusp.Value) error {
	if err := c.backend.Set(ctx, path, value); err != nil {
		return err
	}
	// A device mutation is already complete at this point. Patch the requested
	// value into the cache immediately so the WUSP Set response is not held up by
	// a full modem/Wi-Fi collection, then reconcile actual runtime state in the
	// background. Some embedded sweeps legitimately take tens of seconds.
	patch := wusp.NewMessage()
	patch.Set(path, value)
	if err := c.Patch(patch); err != nil {
		log.Printf("[USP] DataModel cache mutation patch warning: continue_on_error=true err=%v", err)
	}
	c.refreshAfterMutation()
	return nil
}

func (c *persistentDataModelCache) Delete(ctx context.Context, paths ...string) error {
	if err := c.backend.Delete(ctx, paths...); err != nil {
		return err
	}
	c.refreshAfterMutation()
	return nil
}

func (c *persistentDataModelCache) Add(ctx context.Context, objectPath string, initial *wusp.Message) ([]string, error) {
	adder, ok := c.backend.(wusp.DataAdder)
	if !ok {
		return nil, wusp.ErrUSPPathUnsupported
	}
	paths, err := adder.Add(ctx, objectPath, initial)
	if err == nil {
		c.refreshAfterMutation()
	}
	return paths, err
}

func (c *persistentDataModelCache) Warmup(ctx context.Context) error {
	if warmer, ok := c.backend.(interface{ Warmup(context.Context) error }); ok {
		if err := warmer.Warmup(ctx); err != nil {
			return err
		}
	}
	return c.Refresh(ctx)
}

func (c *persistentDataModelCache) SetChangeObserver(observer func(previous, current *wusp.Message)) {
	c.mu.Lock()
	c.changeObserver = observer
	c.mu.Unlock()
}

func (c *persistentDataModelCache) Patch(msg *wusp.Message) error {
	if c == nil || msg == nil || len(msg.Fields) == 0 {
		return nil
	}
	// A Set echoes the written value back here; never keep secrets (Wi-Fi
	// passphrases, passwords, keys) in the cache, which is also written to disk.
	fields := make([]wusp.Field, 0, len(msg.Fields))
	for _, f := range msg.Fields {
		if safeDataModelEventPath(f.Path) {
			fields = append(fields, f)
		}
	}
	if len(fields) == 0 {
		return nil
	}
	c.mu.Lock()
	merged := mergeCachedMessageFields(c.msg, fields)
	c.msg = cloneCachedMessage(merged)
	c.mu.Unlock()

	encoded, err := encodeCacheMessage(merged)
	if err != nil {
		return fmt.Errorf("encode data model cache patch: %w", err)
	}
	if err := writeCacheAtomically(c.path, encoded); err != nil {
		return err
	}
	return nil
}

// dataModelCacheWatchedRefresh is the refresh period while the controller is
// reading this device (someone has it open in the console), and
// dataModelCacheWatchWindow how long one read keeps that pace.
const (
	dataModelCacheWatchedRefresh = 15 * time.Second
	dataModelCacheWatchWindow    = 2 * time.Minute
	dataModelCacheSettleDelay    = 4 * time.Second
)

// MarkWatched records a controller read: the cache refreshes on the faster
// watched period for the next dataModelCacheWatchWindow.
func (c *persistentDataModelCache) MarkWatched() {
	c.mu.Lock()
	c.watchedUntil = time.Now().Add(dataModelCacheWatchWindow)
	c.mu.Unlock()
}

func (c *persistentDataModelCache) Start(ctx context.Context) {
	c.startOnce.Do(func() {
		go func() {
			tick := min(c.interval, dataModelCacheWatchedRefresh)
			ticker := time.NewTicker(tick)
			defer ticker.Stop()
			for {
				select {
				case <-ctx.Done():
					return
				case now := <-ticker.C:
					if c.refreshDue(now) {
						c.refreshAsync()
					}
				}
			}
		}()
	})
}

// refreshDue reports whether a periodic refresh should start: every interval,
// or every dataModelCacheWatchedRefresh while the device is being watched.
func (c *persistentDataModelCache) refreshDue(now time.Time) bool {
	c.mu.RLock()
	defer c.mu.RUnlock()
	period := c.interval
	if !now.Before(c.watchedUntil) && !budget.Current().WUSPBackgroundRefresh {
		return false // the budget keeps unwatched refreshes off (iOS)
	}
	if now.Before(c.watchedUntil) && dataModelCacheWatchedRefresh < period {
		period = dataModelCacheWatchedRefresh
	}
	// Half a tick of slack so ticker jitter does not skip a whole period.
	return now.Sub(c.lastRefresh) >= period-dataModelCacheWatchedRefresh/2
}

func (c *persistentDataModelCache) Refresh(ctx context.Context) error {
	if ctx == nil {
		ctx = context.Background()
	}
	done, started := c.beginRefresh()
	if !started {
		return nil
	}
	return c.refreshOwned(ctx, done)
}

func (c *persistentDataModelCache) ensureSnapshot(ctx context.Context) error {
	done, started := c.beginColdRefresh()
	if done == nil {
		return nil // a refresh finished since the caller saw an empty cache
	}
	if started {
		return c.refreshOwned(ctx, done)
	}

	select {
	case <-done:
		c.mu.RLock()
		err := c.lastRefreshErr
		hasSnapshot := c.msg != nil && len(c.msg.Fields) > 0
		c.mu.RUnlock()
		if err != nil {
			return err
		}
		if !hasSnapshot {
			return fmt.Errorf("collect data model cache: empty snapshot")
		}
		return nil
	case <-ctx.Done():
		return ctx.Err()
	}
}

// beginColdRefresh is beginRefresh for a caller that found the cache empty:
// it returns a nil channel when a snapshot arrived in the meantime, so a
// caller that lost the race to a finished refresh does not start another
// full collection.
func (c *persistentDataModelCache) beginColdRefresh() (chan struct{}, bool) {
	c.mu.Lock()
	defer c.mu.Unlock()
	if !c.refreshing && c.msg != nil && len(c.msg.Fields) > 0 {
		return nil, false
	}
	return c.beginRefreshLocked()
}

func (c *persistentDataModelCache) beginRefresh() (chan struct{}, bool) {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.beginRefreshLocked()
}

// beginRefreshLocked joins the running refresh or starts one. mu held.
func (c *persistentDataModelCache) beginRefreshLocked() (chan struct{}, bool) {
	if c.refreshing {
		return c.refreshDone, false
	}
	done := make(chan struct{})
	c.refreshing = true
	c.refreshDone = done
	c.lastRefreshErr = nil
	return done, true
}

func (c *persistentDataModelCache) refreshOwned(ctx context.Context, done chan struct{}) (err error) {
	status := dataModelCacheRefreshStatus{UpdatedAt: time.Now().UTC(), State: "error"}
	defer func() {
		if err != nil {
			status.Error = err.Error()
		} else {
			status.State = "ready"
		}
		writeDataModelCacheRefreshStatus(c.path, status)
		c.mu.Lock()
		c.refreshing = false
		c.lastRefreshErr = err
		c.lastRefresh = time.Now()
		rerun := c.rerun
		c.rerun = false
		close(done)
		c.mu.Unlock()
		if rerun {
			c.refreshAsync()
		}
	}()

	msg, err := c.backend.Collect(ctx)
	if err != nil {
		return fmt.Errorf("collect data model cache: %w", err)
	}
	if msg == nil || len(msg.Fields) == 0 {
		return fmt.Errorf("collect data model cache: empty snapshot")
	}
	c.mu.RLock()
	previous := cloneCachedMessage(c.msg)
	c.mu.RUnlock()
	msg = preserveLastCompleteCellularSnapshot(previous, msg)
	msg = preserveLastSMSInboxSnapshot(previous, msg)
	status.FieldCount = len(msg.Fields)
	status.CellularFieldCount = countCellularSnapshotFields(msg)
	encoded, err := encodeCacheMessage(msg)
	if err != nil {
		return fmt.Errorf("encode data model cache: %w", err)
	}
	if err := writeCacheAtomically(c.path, encoded); err != nil {
		return err
	}
	c.mu.Lock()
	c.msg = cloneCachedMessage(msg)
	observer := c.changeObserver
	c.mu.Unlock()
	objects, values := dataModelMessageCounts(msg)
	diaglog.Printf("[USP] DataModel cache refreshed: objects=%d values=%d file=%s", objects, values, c.path)
	if observer != nil && previous != nil && len(previous.Fields) > 0 {
		observer(previous, cloneCachedMessage(msg))
	}
	return nil
}

func countCellularSnapshotFields(msg *wusp.Message) int {
	if msg == nil {
		return 0
	}
	count := 0
	for _, field := range msg.Fields {
		if hasSnapshotPrefix(field.Path, cellularSnapshotPrefixes) {
			count++
		}
	}
	return count
}

func writeDataModelCacheRefreshStatus(cachePath string, status dataModelCacheRefreshStatus) {
	data, err := json.Marshal(status)
	if err != nil {
		return
	}
	_ = replaceFile(cachePath+".status.json", data)
}

var cellularSnapshotPrefixes = []string{
	"Device.Cellular.",
	"Device.TrustedElements.SIM.",
	"Device.WUSP_CellularTelemetry.",
	"Device.WUSP_CellularControl.",
	"Device.WUSP_GNSS.",
	"Device.DeviceInfo.Location.1.",
}

// preserveLastCompleteCellularSnapshot avoids replacing a useful cellular
// model with the three standard Cellular root values while an embedded modem
// is rebooting, unavailable, or still being collected through a serialized AT
// bridge. The host fields continue to refresh; only missing indexed cellular
// objects are held until the next complete modem snapshot arrives.
func preserveLastCompleteCellularSnapshot(previous, current *wusp.Message) *wusp.Message {
	if current == nil || !hasIndexedCellularSnapshot(previous) || hasIndexedCellularSnapshot(current) {
		return current
	}
	discoveryState := cellularDiscoveryState(current)
	// A completed series of empty hardware scans is authoritative. Cached
	// history must never resurrect a modem after the collector declares it
	// absent.
	if strings.EqualFold(discoveryState, "Absent") {
		return current
	}
	merged := cloneCachedMessage(current)
	seen := make(map[string]struct{}, len(merged.Fields))
	for _, field := range merged.Fields {
		seen[field.Path] = struct{}{}
	}
	for _, field := range previous.Fields {
		if !hasSnapshotPrefix(field.Path, cellularSnapshotPrefixes) {
			continue
		}
		if _, exists := seen[field.Path]; exists {
			continue
		}
		merged.Fields = append(merged.Fields, field)
	}
	// Unknown startup/error state may retain the previous complete model, but
	// it is explicitly historical. Consumers can render it without treating it
	// as current hardware presence.
	for _, field := range previous.Fields {
		if !strings.HasSuffix(field.Path, "NumberOfEntries") ||
			!hasSnapshotPrefix(field.Path, cellularSnapshotPrefixes) {
			continue
		}
		merged.Set(field.Path, field.Val)
	}
	staleInterfaces := make(map[string]struct{})
	for _, field := range previous.Fields {
		const prefix = "Device.WUSP_CellularTelemetry.Interface."
		if !strings.HasPrefix(field.Path, prefix) {
			continue
		}
		parts := strings.Split(strings.TrimPrefix(field.Path, prefix), ".")
		if len(parts) > 1 && parts[0] != "" {
			staleInterfaces[parts[0]] = struct{}{}
		}
	}
	for index := range staleInterfaces {
		merged.Set("Device.WUSP_CellularTelemetry.Interface."+index+".Presence", wusp.String("Stale"))
		merged.Set("Device.Cellular.Interface."+index+".Enable", wusp.Bool(false))
		merged.Set("Device.Cellular.Interface."+index+".Status", wusp.String("Unknown"))
	}
	return merged
}

func cellularDiscoveryState(msg *wusp.Message) string {
	if msg == nil {
		return ""
	}
	value, ok := msg.Get("Device.WUSP_CellularTelemetry.DiscoveryState")
	if !ok {
		return ""
	}
	return strings.TrimSpace(wusp.ValueToString(value))
}

func preserveLastSMSInboxSnapshot(previous, current *wusp.Message) *wusp.Message {
	if previous == nil || current == nil {
		return current
	}
	previousInbox := make([]wusp.Field, 0)
	for _, field := range previous.Fields {
		if !isSMSInboxJSONPath(field.Path) {
			continue
		}
		if strings.TrimSpace(wusp.ValueToString(field.Val)) == "" {
			continue
		}
		previousInbox = append(previousInbox, field)
	}
	if len(previousInbox) == 0 {
		return current
	}

	merged := cloneCachedMessage(current)
	byPath := make(map[string]int, len(merged.Fields))
	for i, field := range merged.Fields {
		byPath[field.Path] = i
	}
	for _, previousField := range previousInbox {
		if i, ok := byPath[previousField.Path]; ok {
			if strings.TrimSpace(wusp.ValueToString(merged.Fields[i].Val)) == "" {
				merged.Fields[i] = previousField
			}
			continue
		}
		byPath[previousField.Path] = len(merged.Fields)
		merged.Fields = append(merged.Fields, previousField)
	}
	return merged
}

func isSMSInboxJSONPath(path string) bool {
	return strings.HasPrefix(path, "Device.WUSP_CellularControl.Interface.") && strings.HasSuffix(path, ".SMSInboxJSON")
}

func hasIndexedCellularSnapshot(msg *wusp.Message) bool {
	if msg == nil {
		return false
	}
	for _, field := range msg.Fields {
		if strings.HasPrefix(field.Path, "Device.Cellular.Interface.") ||
			strings.HasPrefix(field.Path, "Device.WUSP_CellularTelemetry.Interface.") ||
			strings.HasPrefix(field.Path, "Device.WUSP_CellularControl.Interface.") ||
			strings.HasPrefix(field.Path, "Device.WUSP_GNSS.Receiver.") {
			return true
		}
	}
	return false
}

func hasSnapshotPrefix(path string, prefixes []string) bool {
	for _, prefix := range prefixes {
		if strings.HasPrefix(path, prefix) {
			return true
		}
	}
	return false
}

func (c *persistentDataModelCache) refreshAsync() {
	go func() {
		ctx, cancel := context.WithTimeout(context.Background(), c.interval)
		defer cancel()
		if err := c.Refresh(ctx); err != nil {
			log.Printf("[USP] DataModel cache refresh warning: continue_on_error=true err=%v", err)
		}
	}()
}

// refreshSoon starts one refresh now, or queues one behind a running sweep
// so the values it collects are not older than the caller's change.
func (c *persistentDataModelCache) refreshSoon() {
	c.mu.Lock()
	if c.refreshing {
		c.rerun = true
	}
	c.mu.Unlock()
	c.refreshAsync()
}

// refreshAfterMutation reconciles the optimistic cache patch without delaying
// the Set/Add/Delete response: now, and once more after the platform has
// settled (radios and interfaces apply a change over a few seconds). Refresh
// is single-flight; a sweep already running is followed by one more, so a
// burst of related writes still causes at most two platform collections.
func (c *persistentDataModelCache) refreshAfterMutation() {
	c.mu.Lock()
	if c.refreshing {
		c.rerun = true
	}
	c.mu.Unlock()
	c.refreshAsync()
	time.AfterFunc(dataModelCacheSettleDelay, func() {
		c.mu.Lock()
		if c.refreshing {
			c.rerun = true
		}
		c.mu.Unlock()
		c.refreshAsync()
	})
}

func (c *persistentDataModelCache) load() {
	data, err := os.ReadFile(c.path)
	if err != nil {
		return
	}
	msg, err := wusp.DecodeMessageLenient(data)
	if err != nil {
		log.Printf("[USP] DataModel cache ignored: file=%s err=%v", c.path, err)
		return
	}
	c.msg = msg
	objects, values := dataModelMessageCounts(msg)
	log.Printf("[USP] DataModel cache restored: objects=%d values=%d file=%s", objects, values, c.path)
}

// encodeCacheMessage stores fields by path: registry field IDs follow the
// model's sorted path order and shift when the model grows, so an ID-keyed
// cache read by a newer binary would land values on the wrong paths.
func encodeCacheMessage(msg *wusp.Message) ([]byte, error) {
	clone := cloneCachedMessage(msg)
	clone.ResetAllFieldIDs()
	return wusp.EncodeMessageLZ4(clone)
}

// ramCacheDir holds the data-model cache on routers: /tmp is RAM there.
const ramCacheDir = "/tmp/wantastic"

// dataModelCachePath keeps the data-model cache off a router's flash. On
// OpenWrt/QSDK /etc is a small overlay that also holds /etc/config (and
// /usrdata is the modem's data partition); rewriting a mesh-sized model
// there every minute fills it, and then uci commit fails with "I/O error"
// and settings cannot be saved. The flash copy and any temporary files a
// killed write left behind are removed; the RAM cache is rebuilt within a
// minute of a reboot.
func dataModelCachePath(flash, ramDir string) string {
	if runtime.GOOS != "linux" || !(strings.HasPrefix(flash, "/etc/") || strings.HasPrefix(flash, "/usrdata/")) {
		return flash
	}
	_ = os.Remove(flash)
	if stale, err := filepath.Glob(flash + ".*.tmp"); err == nil {
		for _, name := range stale {
			_ = os.Remove(name)
		}
	}
	return filepath.Join(ramDir, filepath.Base(flash))
}

func writeCacheAtomically(path string, data []byte) error {
	if err := os.MkdirAll(filepath.Dir(path), 0o700); err != nil {
		return fmt.Errorf("create data model cache directory: %w", err)
	}
	if err := replaceFile(path, data); err != nil {
		return fmt.Errorf("commit data model cache: %w", err)
	}
	return nil
}

// replaceFileMu serializes saves: Windows refuses two renames onto the same
// file at once ("Access is denied").
var replaceFileMu sync.Mutex

// replaceFile atomically replaces path with data (mode 0600). Each write uses
// its own temporary file: with one fixed name, two saves running at once
// (a periodic refresh and a post-change refresh) renamed each other's file
// away and one failed. The rename is retried briefly: on Windows it fails
// while another process (the tray, an antivirus scan) has the file open.
func replaceFile(path string, data []byte) error {
	tmp, err := os.CreateTemp(filepath.Dir(path), filepath.Base(path)+".*.tmp")
	if err != nil {
		return err
	}
	name := tmp.Name()
	_, err = tmp.Write(data)
	if closeErr := tmp.Close(); err == nil {
		err = closeErr
	}
	if err == nil {
		replaceFileMu.Lock()
		// Another process (a second agent, an antivirus scan) can still hold
		// the destination briefly on Windows; retry a few times.
		for attempt := 0; attempt < 5; attempt++ {
			if err = os.Rename(name, path); err == nil || runtime.GOOS != "windows" {
				break
			}
			time.Sleep(time.Duration(attempt+1) * 20 * time.Millisecond)
		}
		replaceFileMu.Unlock()
	}
	if err != nil {
		os.Remove(name)
	}
	return err
}

func cloneCachedMessage(msg *wusp.Message) *wusp.Message {
	if msg == nil {
		return &wusp.Message{}
	}
	return &wusp.Message{DeviceID: msg.DeviceID, Timestamp: msg.Timestamp, Fields: append([]wusp.Field(nil), msg.Fields...)}
}

func mergeCachedMessageFields(msg *wusp.Message, fields []wusp.Field) *wusp.Message {
	out := cloneCachedMessage(msg)
	byPath := make(map[string]int, len(out.Fields))
	for i, field := range out.Fields {
		byPath[field.Path] = i
	}
	for _, field := range fields {
		field.Path = strings.TrimSpace(field.Path)
		if field.Path == "" {
			continue
		}
		if i, ok := byPath[field.Path]; ok {
			out.Fields[i] = field
			continue
		}
		byPath[field.Path] = len(out.Fields)
		out.Fields = append(out.Fields, field)
	}
	return out
}

func subsetCachedMessage(msg *wusp.Message, paths ...string) *wusp.Message {
	if len(paths) == 0 {
		return msg
	}
	out := &wusp.Message{DeviceID: msg.DeviceID, Timestamp: msg.Timestamp}
	seen := make(map[string]struct{})
	for _, requested := range paths {
		requested = strings.TrimSpace(requested)
		for _, field := range msg.Fields {
			if requested != field.Path && !(strings.HasSuffix(requested, ".") && strings.HasPrefix(field.Path, requested)) {
				continue
			}
			if _, exists := seen[field.Path]; exists {
				continue
			}
			seen[field.Path] = struct{}{}
			out.Fields = append(out.Fields, field)
		}
	}
	return out
}

// Snapshot returns a copy of the cached data model without triggering a
// collection (a cold cache yields an empty message).
func (c *persistentDataModelCache) Snapshot() *wusp.Message {
	if c == nil {
		return &wusp.Message{}
	}
	c.mu.RLock()
	defer c.mu.RUnlock()
	return cloneCachedMessage(c.msg)
}

// TelemetrySnapshot returns the agent's current cached WUSP data model
// without triggering a collection, or nil when the WUSP runtime is absent.
func (a *Agent) TelemetrySnapshot() *wusp.Message {
	if a == nil || a.usp == nil || a.usp.dataModelCache == nil {
		return nil
	}
	return a.usp.dataModelCache.Snapshot()
}

// refreshOnDemand applies an on-demand subtree refresh (see onDemand) to
// the cache: fields under the replaced prefixes are dropped (rows that
// disappeared) and the fresh ones merged in.
func (c *persistentDataModelCache) refreshOnDemand(ctx context.Context, paths []string) {
	if c.onDemand == nil || len(paths) == 0 {
		return
	}
	rctx, cancel := context.WithTimeout(ctx, onDemandRefreshTimeout)
	defer cancel()
	fresh, prefixes := c.onDemand(rctx, paths)
	if fresh == nil || len(fresh.Fields) == 0 {
		return
	}
	c.mu.Lock()
	base := cloneCachedMessage(c.msg)
	kept := base.Fields[:0]
	for _, f := range base.Fields {
		drop := false
		for _, p := range prefixes {
			if f.Path == p || (strings.HasSuffix(p, ".") && strings.HasPrefix(f.Path, p)) {
				drop = true
				break
			}
		}
		if !drop {
			kept = append(kept, f)
		}
	}
	base.Fields = kept
	merged := mergeCachedMessageFields(base, fresh.Fields)
	c.msg = cloneCachedMessage(merged)
	c.mu.Unlock()
	if encoded, err := encodeCacheMessage(merged); err == nil {
		if err := writeCacheAtomically(c.path, encoded); err != nil {
			log.Printf("[USP] DataModel cache on-demand write: %v", err)
		}
	}
}
