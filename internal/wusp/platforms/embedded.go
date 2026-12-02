package platforms

import (
	"context"
	"os/exec"
)

// An embedded backend runs inside the macOS App Store app extension
// (Options.Embedded), whose sandbox forbids subprocesses. Every command a
// collector or setter would run fails there as a missing tool, so each
// collector leaves its field out the way it does where the tool is not
// installed; the reads that have an in-process equivalent use it instead.

// noSubprocessError is what refuseCommand returns. It counts as a missing
// tool (isMissingTool), so collectors stay quiet about it.
type noSubprocessError struct{ name string }

func (e *noSubprocessError) Error() string {
	return e.name + ": not available inside the app extension (no subprocesses)"
}

func (e *noSubprocessError) Unwrap() error { return exec.ErrNotFound }

// refuseCommand is the CommandRunner of an embedded backend: it runs
// nothing.
func refuseCommand(_ context.Context, name string, _ ...string) ([]byte, error) {
	return nil, &noSubprocessError{name: name}
}
