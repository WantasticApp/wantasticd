package agent

import (
	"context"
	"errors"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"sync/atomic"
	"testing"

	"wantastic-agent/internal/wusp"
)

// TestEmbeddedTransfersStayInContainer checks the app-extension runtime
// (transferRoot set, as NewUSPRuntime does in embedded mode): every Upload
// and Download path outside the App Group state directory is refused
// before any file is read or written or anything is fetched, while paths
// inside it work. Guideline 2.5.2; the companion of
// internal/embedcore TestEmbeddedRunsNoCommands.
func TestEmbeddedTransfersStayInContainer(t *testing.T) {
	runtime := newTestUSPRuntime(t)
	root := t.TempDir()
	runtime.transferRoot = root
	runtime.transferDir = filepath.Join(root, "wusp-transfers")
	outside := t.TempDir()
	secret := filepath.Join(outside, "secret.txt")
	if err := os.WriteFile(secret, []byte("not yours"), 0o600); err != nil {
		t.Fatal(err)
	}
	// A symlink inside the container that points out of it.
	if err := os.Symlink(outside, filepath.Join(root, "escape")); err != nil {
		t.Fatal(err)
	}

	var fetched atomic.Int32
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		fetched.Add(1)
		w.Write([]byte("data"))
	}))
	defer server.Close()
	ctx := context.Background()
	const path = "Device.DeviceInfo.ProvisioningCode"

	refused := []struct {
		name string
		run  func() error
	}{
		{"local upload outside", func() error {
			_, err := runtime.handleUpload(ctx, wusp.USPTransferRequest{Path: path, URI: "file://" + filepath.Join(outside, "x"), Payload: []byte("x")})
			return err
		}},
		{"local upload through ..", func() error {
			_, err := runtime.handleUpload(ctx, wusp.USPTransferRequest{Path: path, Filename: filepath.Join(root, "..", filepath.Base(outside), "x"), Payload: []byte("x")})
			return err
		}},
		{"local upload through a symlink", func() error {
			_, err := runtime.handleUpload(ctx, wusp.USPTransferRequest{Path: path, Filename: filepath.Join(root, "escape", "x"), Payload: []byte("x")})
			return err
		}},
		{"http upload of a file outside", func() error {
			_, err := runtime.handleUpload(ctx, wusp.USPTransferRequest{Path: path, URI: server.URL,
				Metadata: map[string]string{wusp.TransferMetadataSource: secret}})
			return err
		}},
		{"http upload of a system file", func() error {
			_, err := runtime.handleUpload(ctx, wusp.USPTransferRequest{Path: path, URI: server.URL, Filename: "/etc/hosts"})
			return err
		}},
		{"http download to outside", func() error {
			_, err := runtime.handleDownload(ctx, wusp.USPTransferRequest{Path: path, URI: server.URL, Filename: filepath.Join(outside, "dl")})
			return err
		}},
		{"http download to a relative path", func() error {
			_, err := runtime.handleDownload(ctx, wusp.USPTransferRequest{Path: path, URI: server.URL, Filename: "dl.bin"})
			return err
		}},
		{"local download of a file outside", func() error {
			_, err := runtime.handleDownload(ctx, wusp.USPTransferRequest{Path: path, URI: "file://" + secret})
			return err
		}},
		{"local download copied outside", func() error {
			inside := filepath.Join(root, "inside.txt")
			if err := os.WriteFile(inside, []byte("x"), 0o600); err != nil {
				return err
			}
			_, err := runtime.handleDownload(ctx, wusp.USPTransferRequest{Path: path, URI: "file://" + inside,
				Metadata: map[string]string{wusp.TransferMetadataDestination: filepath.Join(outside, "copy")}})
			return err
		}},
	}
	for _, tc := range refused {
		if err := tc.run(); !errors.Is(err, errTransferOutsideContainer) {
			t.Errorf("%s: err = %v, want a refusal", tc.name, err)
		}
	}
	if n := fetched.Load(); n != 0 {
		t.Errorf("refused transfers reached the server %d times", n)
	}
	for _, name := range []string{"x", "dl", "copy"} {
		if _, err := os.Stat(filepath.Join(outside, name)); err == nil {
			t.Errorf("a refused transfer wrote %s outside the container", name)
		}
	}

	// Inside the container everything works, the default names included.
	if _, err := runtime.handleUpload(ctx, wusp.USPTransferRequest{Path: path, Payload: []byte("hello")}); err != nil {
		t.Fatalf("upload to the default name: %v", err)
	}
	if _, err := os.Stat(filepath.Join(root, "wusp-transfers", sanitizeTransferName(path)+".upload")); err != nil {
		t.Fatalf("default upload target: %v", err)
	}
	target := filepath.Join(root, "sub", "dl.bin")
	if _, err := runtime.handleDownload(ctx, wusp.USPTransferRequest{Path: path, URI: server.URL, Filename: target}); err != nil {
		t.Fatalf("download inside: %v", err)
	}
	if b, err := os.ReadFile(target); err != nil || string(b) != "data" {
		t.Fatalf("download inside wrote %q, %v", b, err)
	}
	if _, err := runtime.handleUpload(ctx, wusp.USPTransferRequest{Path: path, URI: server.URL,
		Metadata: map[string]string{wusp.TransferMetadataSource: target}}); err != nil {
		t.Fatalf("http upload of a file inside: %v", err)
	}
}

// TestDaemonTransfersUnconfined: without transferRoot (the daemon) paths
// are not confined, as before.
func TestDaemonTransfersUnconfined(t *testing.T) {
	runtime := newTestUSPRuntime(t)
	if runtime.transferRoot != "" {
		t.Fatalf("daemon runtime confined to %q", runtime.transferRoot)
	}
	target := filepath.Join(t.TempDir(), "anywhere.bin")
	if _, err := runtime.handleUpload(context.Background(), wusp.USPTransferRequest{Path: "Device.X", Filename: target, Payload: []byte("x")}); err != nil {
		t.Fatalf("daemon upload: %v", err)
	}
}

func TestPathWithin(t *testing.T) {
	root := t.TempDir()
	for _, tc := range []struct {
		path string
		want bool
	}{
		{root, true},
		{filepath.Join(root, "a", "b"), true},
		{filepath.Join(root, "a", "..", "b"), true},
		{filepath.Join(root, ".."), false},
		{filepath.Join(root, "..", "x"), false},
		{root + "-sibling", false},
		{"/etc/hosts", false},
		{"", false},
	} {
		if got := pathWithin(root, tc.path); got != tc.want {
			t.Errorf("pathWithin(%q) = %v, want %v", tc.path, got, tc.want)
		}
	}
}
