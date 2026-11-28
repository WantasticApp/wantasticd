package agent

import (
	"context"
	"errors"
	"testing"

	"wantastic-agent/internal/wusp"
)

// oltOperateBackend records generic OLT Operate dispatches.
type oltOperateBackend struct {
	easyMeshOperateBackend
	cmd, dir string
}

func (b *oltOperateBackend) OLTOperateResult(_ context.Context, cmd, dir string, _ *wusp.Message) (*wusp.Message, error) {
	b.cmd, b.dir = cmd, dir
	out := wusp.NewMessage()
	switch cmd {
	case wusp.WUSPOLTBackupConfigCommand:
		out.Set(wusp.WUSPOLTPrefix+"Config", wusp.String("olt running config"))
	case wusp.WUSPOLTNetworkBackupConfigCommand:
		out.Set(wusp.WUSPOLTPrefix+"Network.Config", wusp.String("olt network config"))
	default:
		out.Set(wusp.WUSPOLTPrefix+"ControlSchema", wusp.String("{}"))
	}
	return out, nil
}

type onuOperateBackend struct {
	easyMeshOperateBackend
	cmd string
}

func (b *onuOperateBackend) ONUOperate(_ context.Context, cmd string, output *wusp.Message) error {
	b.cmd = cmd
	if cmd == wusp.WUSPONUBackupConfigCommand {
		output.Set(wusp.WUSPONUPrefix+"Config", wusp.String("onu config"))
	} else if cmd == wusp.WUSPONUNetworkBackupCommand {
		output.Set(wusp.WUSPONUPrefix+"Network.Config", wusp.String("onu network config"))
	}
	return nil
}

func TestHandleOperateReturnsFiberBackupWithoutInput(t *testing.T) {
	runtime := newTestUSPRuntime(t)
	olt := &oltOperateBackend{}
	runtime.rawBackend = olt
	for _, tc := range []struct{ command, path, want string }{
		{wusp.WUSPOLTBackupConfigCommand, wusp.WUSPOLTPrefix + "Config", "olt running config"},
		{wusp.WUSPOLTNetworkBackupConfigCommand, wusp.WUSPOLTPrefix + "Network.Config", "olt network config"},
	} {
		out, err := runtime.handleOperate(context.Background(), tc.command, nil, nil)
		if err != nil {
			t.Fatalf("%s: %v", tc.command, err)
		}
		value, ok := out.Get(tc.path)
		if !ok || wusp.ValueToString(value) != tc.want {
			t.Fatalf("%s: output %q present=%v", tc.command, wusp.ValueToString(value), ok)
		}
	}
	onu := &onuOperateBackend{}
	runtime.rawBackend = onu
	for _, tc := range []struct{ command, path, want string }{
		{wusp.WUSPONUBackupConfigCommand, wusp.WUSPONUPrefix + "Config", "onu config"},
		{wusp.WUSPONUNetworkBackupCommand, wusp.WUSPONUPrefix + "Network.Config", "onu network config"},
	} {
		out, err := runtime.handleOperate(context.Background(), tc.command, nil, nil)
		if err != nil {
			t.Fatalf("%s: %v", tc.command, err)
		}
		value, ok := out.Get(tc.path)
		if !ok || wusp.ValueToString(value) != tc.want {
			t.Fatalf("%s: output %q present=%v", tc.command, wusp.ValueToString(value), ok)
		}
	}
}

func TestFiberBackupPlaceholderCanCrossWUSPTransport(t *testing.T) {
	for _, path := range []string{wusp.WUSPOLTPrefix + "Config", wusp.WUSPONUPrefix + "Network.Config"} {
		msg := wusp.NewMessage()
		msg.Set(path, wusp.String(""))
		frame, err := wusp.EncodeUSPAgentRequest(wusp.USPAgentRequest{
			ID: 1, Method: wusp.USPAgentMethodOperate, ObjectPath: "Device.", Message: msg,
		})
		if err != nil {
			t.Fatalf("%s: encode backup request: %v", path, err)
		}
		decoded, err := wusp.DecodeUSPAgentRequest(frame)
		if err != nil || decoded.Message == nil {
			t.Fatalf("%s: decode backup request: %v", path, err)
		}
		if _, ok := decoded.Message.Get(path); !ok {
			t.Fatalf("%s: placeholder missing after transport", path)
		}
	}
}

// OLT commands outside the hard-coded cases (Network.*, DescribeControls,
// every future control) reach the backend registry with the transfer dir.
func TestHandleOperateRoutesOLTRegistryCommands(t *testing.T) {
	runtime := newTestUSPRuntime(t)
	backend := &oltOperateBackend{}
	runtime.rawBackend = backend
	runtime.dataModelCache = nil
	runtime.transferDir = "/tmp/xfer"

	for _, cmd := range []string{wusp.WUSPOLTDescribeControlsCommand, wusp.WUSPOLTNetworkACLAddCommand} {
		out, err := runtime.handleOperate(context.Background(), cmd, nil, nil)
		if err != nil {
			t.Fatalf("%s: %v", cmd, err)
		}
		if backend.cmd != cmd || backend.dir != "/tmp/xfer" {
			t.Fatalf("dispatched %q dir %q", backend.cmd, backend.dir)
		}
		if _, ok := out.Get(wusp.WUSPOLTPrefix + "ControlSchema"); !ok {
			t.Fatalf("%s: output message not returned", cmd)
		}
	}

	runtime.rawBackend = &easyMeshOperateBackend{}
	if _, err := runtime.handleOperate(context.Background(), wusp.WUSPOLTDescribeControlsCommand, nil, nil); !errors.Is(err, wusp.ErrUSPPathUnsupported) {
		t.Fatalf("backend without OLT: err = %v", err)
	}
}
