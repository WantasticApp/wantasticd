package main

import (
	"encoding/base64"
	"encoding/json"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strconv"
	"strings"
	"testing"
)

// cabiHarness drives the C interface the way the extension does: through
// the hand-written header apple/Sources/WantasticCoreC/include/wantastic.h,
// linked against the c-archive. argv: config JSON, state directory.
const cabiHarness = `
#include <fcntl.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>
#include "wantastic.h"

static pthread_mutex_t mu = PTHREAD_MUTEX_INITIALIZER;
static int saw_settings, saw_state, saw_other;

// kind is valid during the call only: compare, keep nothing.
static void on_event(const char *kind) {
	pthread_mutex_lock(&mu);
	if (strcmp(kind, "settings") == 0) saw_settings++;
	else if (strcmp(kind, "state") == 0) saw_state++;
	else saw_other++;
	pthread_mutex_unlock(&mu);
}

static int failed;
#define CHECK(cond, ...) do { if (!(cond)) { fprintf(stderr, "FAIL: " __VA_ARGS__); fprintf(stderr, "\n"); failed = 1; } } while (0)

// expect checks that s contains want, then frees s.
static void expect(char *s, const char *want, const char *what) {
	CHECK(s != NULL, "%s: NULL", what);
	if (s) {
		CHECK(strstr(s, want) != NULL, "%s = %s, want it to contain %s", what, s, want);
		wt_free(s);
	}
}

int main(int argc, char **argv) {
	if (argc != 3) return 2;
	const char *config = argv[1], *state = argv[2];

	// Before any start.
	expect(wt_network_settings(), "\"addresses\":[]", "settings before start");
	expect(wt_request("{\"op\":\"status\"}"), "the core is not running", "status before start");
	expect(wt_request("garbage"), "\"ok\":false", "garbage request");
	expect(wt_start(config, 5, ""), "\"error\"", "start without a state directory");
	expect(wt_start("[1]", 5, state), "\"error\"", "start with a non-object config");
	expect(wt_start(config, -1, state), "\"error\"", "start on fd -1");
	expect(wt_request("{\"op\":\"status\"}"), "the core is not running", "status after failed starts");

	int fds[2];
	if (socketpair(AF_UNIX, SOCK_DGRAM, 0, fds) != 0) { perror("socketpair"); return 2; }

	wt_set_event_callback(on_event);
	char *err = wt_start(config, fds[0], state);
	CHECK(err == NULL, "wt_start = %s", err ? err : "");
	if (err) { wt_free(err); return 1; }
	expect(wt_start(config, fds[0], state), "already running", "second start");

	expect(wt_request("{\"op\":\"status\"}"), "\"ok\":true", "status");
	expect(wt_request("{\"op\":\"status\"}"), "\"device_running\":true", "status device");
	expect(wt_request("{\"op\":\"exitnode.status\"}"), "\"ok\":true", "exitnode.status");
	expect(wt_request("{\"op\":\"nope\"}"), "unknown op nope", "unknown op");

	// Events arrive on a core thread. Settings are read after the event: a
	// settings event that would show what the host already read is dropped.
	for (int i = 0; i < 100; i++) {
		pthread_mutex_lock(&mu);
		int done = saw_settings > 0 && saw_state > 0;
		pthread_mutex_unlock(&mu);
		if (done) break;
		usleep(50000);
	}
	pthread_mutex_lock(&mu);
	CHECK(saw_settings > 0, "no settings event");
	CHECK(saw_state > 0, "no state event");
	CHECK(saw_other == 0, "%d events of another kind", saw_other);
	pthread_mutex_unlock(&mu);
	expect(wt_network_settings(), "\"addresses\":[\"10.99.0.2/32\"]", "settings addresses");
	expect(wt_network_settings(), "\"included_routes\":[\"10.99.0.0/24\"]", "settings routes");
	expect(wt_network_settings(), "\"tunnel_remote_address\":\"127.0.0.1\"", "settings remote");

	// A request that changes the routes fires both events.
	pthread_mutex_lock(&mu);
	saw_settings = saw_state = 0;
	pthread_mutex_unlock(&mu);
	expect(wt_request("{\"op\":\"disconnect\"}"), "\"ok\":true", "disconnect");
	for (int i = 0; i < 100; i++) {
		pthread_mutex_lock(&mu);
		int done = saw_settings > 0 && saw_state > 0;
		pthread_mutex_unlock(&mu);
		if (done) break;
		usleep(50000);
	}
	pthread_mutex_lock(&mu);
	CHECK(saw_settings > 0, "no settings event after disconnect");
	CHECK(saw_state > 0, "no state event after disconnect");
	pthread_mutex_unlock(&mu);
	expect(wt_network_settings(), "\"included_routes\":[]", "settings after disconnect");

	// With the callback removed nothing is called.
	wt_set_event_callback(NULL);
	pthread_mutex_lock(&mu);
	saw_settings = saw_state = 0;
	pthread_mutex_unlock(&mu);
	expect(wt_request("{\"op\":\"connect\"}"), "\"ok\":true", "connect");
	wt_stop();
	usleep(500000);
	pthread_mutex_lock(&mu);
	CHECK(saw_settings == 0 && saw_state == 0, "events after the callback was removed");
	pthread_mutex_unlock(&mu);

	// The extension's fd stays open; the core is stopped and starts again.
	CHECK(fcntl(fds[0], F_GETFD) != -1, "wt_stop closed the tun fd");
	expect(wt_request("{\"op\":\"status\"}"), "the core is not running", "status after stop");
	expect(wt_network_settings(), "\"addresses\":[]", "settings after stop");
	wt_stop(); // a second stop is harmless
	err = wt_start("", fds[0], state);
	CHECK(err == NULL, "restart from the stored config = %s", err ? err : "");
	if (err) wt_free(err);
	expect(wt_request("{\"op\":\"status\"}"), "\"ok\":true", "status after restart");
	wt_stop();
	CHECK(fcntl(fds[0], F_GETFD) != -1, "the second wt_stop closed the tun fd");

	close(fds[0]);
	close(fds[1]);
	if (failed) return 1;
	printf("PASS\n");
	return 0;
}
`

// TestCInterface builds the package as the c-archive the extension links
// (apple/CONTRACT.md A.1) and runs a C program against it through the
// header the Swift side uses, against a local WireGuard hub.
func TestCInterface(t *testing.T) {
	if testing.Short() {
		t.Skip("builds the c-archive")
	}
	if runtime.GOOS != "darwin" {
		t.Skip("the c-archive is built for darwin")
	}
	cc, err := exec.LookPath("cc")
	if err != nil {
		t.Skip("no C compiler")
	}
	header, err := filepath.Abs("../../apple/Sources/WantasticCoreC/include")
	if err != nil {
		t.Fatal(err)
	}
	if _, err := os.Stat(filepath.Join(header, "wantastic.h")); err != nil {
		t.Fatalf("header: %v", err)
	}

	dir := t.TempDir()
	lib := filepath.Join(dir, "libwantastic.a")
	build := exec.Command("go", "build", "-buildmode=c-archive", "-o", lib, ".")
	build.Env = append(os.Environ(), "CGO_ENABLED=1")
	if out, err := build.CombinedOutput(); err != nil {
		t.Fatalf("c-archive: %v\n%s", err, out)
	}
	src := filepath.Join(dir, "harness.c")
	if err := os.WriteFile(src, []byte(cabiHarness), 0o600); err != nil {
		t.Fatal(err)
	}
	bin := filepath.Join(dir, "harness")
	link := exec.Command(cc, "-Wall", "-Werror", "-I", header, "-o", bin, src, lib,
		"-framework", "CoreFoundation", "-framework", "Security", "-framework", "SystemConfiguration", "-lresolv")
	if out, err := link.CombinedOutput(); err != nil {
		t.Fatalf("link: %v\n%s", err, out)
	}

	clientPriv, clientPub := newKey(t)
	hubPub, hubPort, _ := startHub(t, clientPub)
	cfg, _ := json.Marshal(map[string]any{
		"device_id":   "applecore-cabi-test",
		"private_key": base64.StdEncoding.EncodeToString(clientPriv[:]),
		"server": map[string]any{
			"endpoint":    "127.0.0.1",
			"port":        hubPort,
			"public_key":  base64.StdEncoding.EncodeToString(hubPub[:]),
			"allowed_ips": []string{"10.99.0.0/24"},
		},
		"interface":            map[string]any{"addresses": []string{"10.99.0.2/32"}, "mtu": 1380},
		"disable_port_mapping": true,
	})
	stateDir := newStateDir(t)
	run := exec.Command(bin, string(cfg), stateDir)
	out, err := run.CombinedOutput()
	if err != nil || !strings.Contains(string(out), "PASS") {
		t.Fatalf("harness: %v\n%s", err, lastLines(string(out), 40))
	}
	if b, err := os.ReadFile(filepath.Join(stateDir, configFileName)); err != nil || !strings.Contains(string(b), "applecore-cabi-test") {
		t.Fatalf("stored configuration: %v", err)
	}
	t.Logf("harness on port %s: %s", strconv.Itoa(hubPort), strings.TrimSpace(lastLines(string(out), 1)))
}

func lastLines(s string, n int) string {
	lines := strings.Split(strings.TrimRight(s, "\n"), "\n")
	if len(lines) > n {
		lines = lines[len(lines)-n:]
	}
	return strings.Join(lines, "\n")
}
