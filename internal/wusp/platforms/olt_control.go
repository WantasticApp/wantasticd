package platforms

import (
	"context"

	"wantastic-agent/internal/wusp"
	"wantastic-agent/internal/wusp/fiberolt"
)

// oltEnv is what the fiberolt control engine runs against on this backend:
// the web API client, the FOS command line, and the persisted Enable flag.
func (b *hostBackend) oltEnv() *fiberolt.Env {
	return &fiberolt.Env{
		API: b.oltClient(),
		CLI: b.oltCLIRunner(),
		EnableWrite: func(enabled bool) error {
			return b.updateState(func(state *hostState) {
				state.OLTEnabled = &enabled
			})
		},
		AutoSave: func() bool {
			state, err := b.readState()
			return err == nil && state.OLTAutoSave
		},
		SetAutoSave: func(on bool) error {
			return b.updateState(func(state *hostState) {
				state.OLTAutoSave = on
			})
		},
	}
}

// oltCLIRunner returns the CLI as the engine's interface (never a typed nil).
func (b *hostBackend) oltCLIRunner() interface{ Run(string) (string, error) } {
	if cli := b.oltCLI(); cli != nil {
		return cli
	}
	return nil
}

// setOLTParam applies a Device.WUSP_OLT.* write from the console onto the
// vendor device through the shared fiberolt control surface. Unsupported
// leaves return wusp.ErrUSPPathUnsupported.
func (b *hostBackend) setOLTParam(ctx context.Context, path string, value wusp.Value) error {
	return fiberolt.Set(ctx, b.oltEnv(), path, value)
}

// OLTOperate runs Device.WUSP_OLT Operate commands on behalf of the agent.
// Commands execute only when the console asks, never on a timer.
func (b *hostBackend) OLTOperate(ctx context.Context, cmd string, input *wusp.Message) error {
	if b.kind != KindOLT {
		return wusp.ErrUSPPathUnsupported
	}
	return fiberolt.OLTOperate(ctx, b.oltClient(), cmd, input)
}

// OLTOperateWithDir runs Upgrade-style commands that read staged files from
// the agent's transfer directory.
func (b *hostBackend) OLTOperateWithDir(ctx context.Context, cmd, stagingDir string, input *wusp.Message) error {
	if b.kind != KindOLT {
		return wusp.ErrUSPPathUnsupported
	}
	env := b.oltEnv()
	env.StagingDir = stagingDir
	out, err := fiberolt.Operate(ctx, env, cmd, input)
	if err != nil {
		return err
	}
	if input != nil && out != nil {
		for _, f := range out.Fields {
			input.Set(f.Path, f.Val)
		}
	}
	return nil
}

// OLTOperateResult runs any Device.WUSP_OLT command of the fiberolt
// registry and returns its output message (result fields such as Config or
// ControlSchema); stagingDir is the agent transfer directory for commands
// that read uploaded files.
func (b *hostBackend) OLTOperateResult(ctx context.Context, cmd, stagingDir string, input *wusp.Message) (*wusp.Message, error) {
	if b.kind != KindOLT {
		return nil, wusp.ErrUSPPathUnsupported
	}
	env := b.oltEnv()
	env.StagingDir = stagingDir
	return fiberolt.Operate(ctx, env, cmd, input)
}
