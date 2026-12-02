package embedcore

import (
	"bytes"
	"fmt"
	"os"
	"sort"
	"sync"
	"testing"
	"time"

	"golang.org/x/sys/unix"
)

// forkWatch counts the child processes this process starts, whatever path
// it runs them by: kqueue reports every fork of the test process
// (NOTE_FORK), and each one is named on a best-effort basis by looking for
// children of this process right after it. PATH shims only see commands run
// by name; this also catches /sbin/route, /usr/sbin/netstat and friends.
type forkWatch struct {
	kq   int
	self string
	done chan struct{}
	wg   sync.WaitGroup
	once sync.Once

	mu    sync.Mutex
	forks int
	names map[string]bool
}

func watchForks(t *testing.T) *forkWatch {
	t.Helper()
	kq, err := unix.Kqueue()
	if err != nil {
		t.Fatal(err)
	}
	ev := unix.Kevent_t{Ident: uint64(os.Getpid()), Filter: unix.EVFILT_PROC, Flags: unix.EV_ADD | unix.EV_CLEAR, Fflags: unix.NOTE_FORK}
	if _, err := unix.Kevent(kq, []unix.Kevent_t{ev}, nil, nil); err != nil {
		unix.Close(kq)
		t.Fatal(err)
	}
	w := &forkWatch{kq: kq, done: make(chan struct{}), names: map[string]bool{}}
	// A child that has not exec'd yet still carries this process's name.
	if p, err := unix.SysctlKinfoProc("kern.proc.pid", os.Getpid()); err == nil {
		w.self = commName(p)
	}
	w.wg.Add(1)
	go w.run()
	t.Cleanup(func() { w.stop() })
	return w
}

func (w *forkWatch) run() {
	defer w.wg.Done()
	out := make([]unix.Kevent_t, 8)
	for {
		select {
		case <-w.done:
			return
		default:
		}
		ts := unix.NsecToTimespec(int64(50 * time.Millisecond))
		n, err := unix.Kevent(w.kq, nil, out, &ts)
		if err != nil && err != unix.EINTR {
			return
		}
		for i := 0; i < n; i++ {
			if out[i].Fflags&unix.NOTE_FORK == 0 {
				continue
			}
			w.mu.Lock()
			w.forks++ // EV_CLEAR folds a burst into one event: at least one
			w.mu.Unlock()
			w.nameChildren()
		}
	}
}

// nameChildren polls this process's children for a short while and records
// the names they exec'd.
func (w *forkWatch) nameChildren() {
	self := int32(os.Getpid())
	deadline := time.Now().Add(100 * time.Millisecond)
	for time.Now().Before(deadline) {
		procs, err := unix.SysctlKinfoProcSlice("kern.proc.all")
		if err != nil {
			return
		}
		for _, p := range procs {
			if p.Eproc.Ppid != self {
				continue
			}
			name := commName(&p)
			if name == "" || name == w.self {
				continue // forked, not yet exec'd
			}
			w.mu.Lock()
			w.names[name] = true
			w.mu.Unlock()
		}
		time.Sleep(time.Millisecond)
	}
}

func commName(p *unix.KinfoProc) string {
	name, _, _ := bytes.Cut(p.Proc.P_comm[:], []byte{0})
	return string(name)
}

// stop ends the watch and describes the children started, or returns "".
func (w *forkWatch) stop() string {
	w.once.Do(func() {
		close(w.done)
		w.wg.Wait()
		unix.Close(w.kq)
	})
	w.mu.Lock()
	defer w.mu.Unlock()
	if w.forks == 0 {
		return ""
	}
	var names []string
	for n := range w.names {
		names = append(names, n)
	}
	sort.Strings(names)
	return fmt.Sprintf("the process forked (at least %d times); children seen: %v", w.forks, names)
}
