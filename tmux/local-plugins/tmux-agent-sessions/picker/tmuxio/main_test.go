package tmuxio

import (
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"reflect"
	"strings"
	"testing"
)

// The harness never lets a test reach a real tmux server: tmuxPath is an
// absolute path to a shim that only logs its argv, PATH holds the shim dir
// plus /bin:/usr/bin, and TMUX/TMUX_PANE are unset. Any failed check aborts
// before a single test runs.

var (
	fakeDir  string // per-test fixtures: out-SUB, fail-SUB, rw-exit, mem
	tmuxLog  string // one line per tmux call, args terminated by \x1f
	rwLog    string
	rwCmdLog string // the rw dispatcher shim (rw open, rw forget)
	rwState  string // TMUX_REMOTE_WORKSPACES_STATE_DIR
	feedDir  string // THREAD_MIRROR_STATE_DIR, where feed.json lives
	spyLog   string // the ssh and watchman shims: any call is a failure of the no-process rule
	memLog   string
	wtLog    string
	saveLog  string
	shimSave string
	shimTmux string
	shimRW   string
	homeDir  string
	gitPath  string // real git, found before PATH is narrowed, for fixtures
)

func TestMain(m *testing.M) {
	os.Exit(runTests(m))
}

func runTests(m *testing.M) int {
	tmp, err := os.MkdirTemp("", "tmuxio-test.")
	if err != nil {
		fmt.Fprintln(os.Stderr, "ABORT:", err)
		return 1
	}
	defer os.RemoveAll(tmp)
	gitPath, _ = exec.LookPath("git")
	if err := setupHarness(tmp); err != nil {
		fmt.Fprintln(os.Stderr, "ABORT:", err)
		return 1
	}
	return m.Run()
}

func setupHarness(tmp string) error {
	bin := filepath.Join(tmp, "bin")
	fakeDir = filepath.Join(tmp, "fake")
	homeDir = filepath.Join(tmp, "home")
	for _, d := range []string{bin, fakeDir, homeDir, filepath.Join(tmp, "tmux-tmpdir")} {
		if err := os.MkdirAll(d, 0o755); err != nil {
			return err
		}
	}
	tmuxLog = filepath.Join(tmp, "tmux.log")
	rwLog = filepath.Join(tmp, "rw.log")
	rwCmdLog = filepath.Join(tmp, "rw-cmd.log")
	rwState = filepath.Join(tmp, "rw-state")
	feedDir = filepath.Join(tmp, "thread-mirror-state")
	spyLog = filepath.Join(tmp, "spy.log")
	memLog = filepath.Join(tmp, "mem.log")
	wtLog = filepath.Join(tmp, "wt.log")
	saveLog = filepath.Join(tmp, "save.log")

	logArgs := func(log string) string {
		return fmt.Sprintf("for a in \"$@\"; do printf '%%s\\037' \"$a\"; done >>'%s'\nprintf '\\n' >>'%s'\n", log, log)
	}
	shimTmux = filepath.Join(bin, "tmux")
	shimRW = filepath.Join(bin, "rw-close.sh")
	shimMem := filepath.Join(bin, "pane-mem")
	shimWT := filepath.Join(bin, "wt")
	shimSave = filepath.Join(bin, "resurrect_save.sh")
	shimRWCmd := filepath.Join(bin, "rw")
	shims := map[string]string{
		// ssh, watchman, rwthreads.py and a python3 launcher: nothing may
		// call them while rows load (W8, P2-P14); each logs its name.
		filepath.Join(bin, "ssh"):          "printf 'ssh\\n' >>'" + spyLog + "'\nexit 1\n",
		filepath.Join(bin, "watchman"):     "printf 'watchman\\n' >>'" + spyLog + "'\nexit 1\n",
		filepath.Join(bin, "rwthreads.py"): "printf 'rwthreads.py\\n' >>'" + spyLog + "'\nexit 1\n",
		filepath.Join(bin, "python3"):      "printf 'python3\\n' >>'" + spyLog + "'\nexit 1\n",
		shimTmux: logArgs(tmuxLog) + fmt.Sprintf(
			"if [ -f '%[1]s/fail-'\"$1\" ]; then /bin/cat '%[1]s/fail-'\"$1\" >&2; exit 1; fi\n"+
				"if [ -f '%[1]s/out-'\"$1\" ]; then /bin/cat '%[1]s/out-'\"$1\"; fi\n"+
				"exit 0\n", fakeDir),
		shimRW: logArgs(rwLog) + fmt.Sprintf(
			"if [ -f '%[1]s/rw-exit' ]; then echo 'ssh: connect to host: refused' >&2; exit \"$(/bin/cat '%[1]s/rw-exit')\"; fi\n"+
				"exit 0\n", fakeDir),
		shimMem: logArgs(memLog) + fmt.Sprintf(
			"if [ -f '%[1]s/mem' ]; then /bin/cat '%[1]s/mem'; fi\nexit 0\n", fakeDir),
		// wt OP: prints out-wt-OP, writes err-wt-OP to stderr, exits with
		// exit-wt-OP (0 without), or replaces itself with a long sleep.
		shimWT: logArgs(wtLog) + fmt.Sprintf(
			"if [ -f '%[1]s/sleep-wt' ]; then exec /bin/sleep 5; fi\n"+
				"if [ -f '%[1]s/out-wt-'\"$1\" ]; then /bin/cat '%[1]s/out-wt-'\"$1\"; fi\n"+
				"if [ -f '%[1]s/err-wt-'\"$1\" ]; then /bin/cat '%[1]s/err-wt-'\"$1\" >&2; fi\n"+
				"if [ -f '%[1]s/exit-wt-'\"$1\" ]; then exit \"$(/bin/cat '%[1]s/exit-wt-'\"$1\")\"; fi\n"+
				"exit 0\n", fakeDir),
		shimSave: logArgs(saveLog) + "exit 0\n",
		// rw VERB: logs argv and TMUX_PANE, prints rw-out-VERB, exits
		// with rw-exit-VERB (0 without).
		shimRWCmd: logArgs(rwCmdLog) + fmt.Sprintf(
			"printf 'TMUX_PANE=%%s\\n' \"${TMUX_PANE-unset}\" >>'%[2]s'\n"+
				"if [ -f '%[1]s/rw-out-'\"$1\" ]; then /bin/cat '%[1]s/rw-out-'\"$1\"; fi\n"+
				"if [ -f '%[1]s/rw-exit-'\"$1\" ]; then exit \"$(/bin/cat '%[1]s/rw-exit-'\"$1\")\"; fi\n"+
				"exit 0\n", fakeDir, rwCmdLog+".env"),
	}
	for path, body := range shims {
		if err := os.WriteFile(path, []byte("#!/bin/sh\n"+body), 0o755); err != nil {
			return err
		}
	}

	tmuxPath = shimTmux
	rwClosePath = shimRW
	paneMemPath = shimMem
	if !filepath.IsAbs(tmuxPath) || tmuxPath != shimTmux {
		return fmt.Errorf("tmuxPath %q is not the shim", tmuxPath)
	}

	if err := os.Setenv("PATH", bin+":/bin:/usr/bin"); err != nil {
		return err
	}
	for _, k := range []string{"TMUX", "TMUX_PANE"} {
		if err := os.Unsetenv(k); err != nil {
			return err
		}
		if _, set := os.LookupEnv(k); set {
			return fmt.Errorf("%s is still set", k)
		}
	}
	if p, err := exec.LookPath("tmux"); err == nil && p != shimTmux {
		return fmt.Errorf("tmux resolves to %q, not the shim", p)
	}
	os.Setenv("TMUX_TMPDIR", filepath.Join(tmp, "tmux-tmpdir"))
	os.Setenv("HOME", homeDir)
	os.Unsetenv("AGENT_SESSIONS_RW_CLOSE")
	os.Unsetenv("AGENT_SESSIONS_RW") // rw resolves on PATH, to the shim
	// rw's records are read from a scratch state dir, never the user's.
	os.Unsetenv("XDG_STATE_HOME")
	os.Setenv("TMUX_REMOTE_WORKSPACES_STATE_DIR", rwState)
	// The thread feed is read from a scratch dir, never the user's.
	os.Setenv("THREAD_MIRROR_STATE_DIR", feedDir)
	if feedStateDir() != feedDir {
		return fmt.Errorf("feed state dir %q", feedStateDir())
	}
	if rwBinary() != shimRWCmd || rwStateDir() != rwState {
		return fmt.Errorf("rw resolves to %q, state dir %q", rwBinary(), rwStateDir())
	}
	os.Unsetenv("AGENT_SESSIONS_WT") // wt resolves on PATH, to the shim
	// A real verified save would write the live resurrect directory.
	os.Setenv("AGENT_SESSIONS_RESURRECT_SAVE", shimSave)
	if p, err := exec.LookPath("wt"); err != nil || p != shimWT || wtBinary() != shimWT {
		return fmt.Errorf("wt resolves to %q, not the shim", p)
	}
	if resurrectSavePath() != shimSave {
		return fmt.Errorf("resurrect save resolves to %q, not the shim", resurrectSavePath())
	}

	// The shim must answer and log before anything else calls it.
	if _, err := runTmux("guard-check"); err != nil {
		return fmt.Errorf("shim check: %v", err)
	}
	if got, _ := os.ReadFile(tmuxLog); string(got) != "guard-check\x1f\n" {
		return fmt.Errorf("shim check: log %q", got)
	}
	return nil
}

// reset clears fixtures and logs between cases.
func reset(t *testing.T) {
	t.Helper()
	entries, _ := os.ReadDir(fakeDir)
	for _, e := range entries {
		os.Remove(filepath.Join(fakeDir, e.Name()))
	}
	os.RemoveAll(rwState)
	os.RemoveAll(feedDir)
	for _, f := range []string{spyLog, tmuxLog, rwLog, rwCmdLog, rwCmdLog + ".env", memLog, wtLog, saveLog} {
		if err := os.WriteFile(f, nil, 0o644); err != nil {
			t.Fatal(err)
		}
	}
}

// fixture writes fakeDir/name.
func fixture(t *testing.T, name, content string) {
	t.Helper()
	if err := os.WriteFile(filepath.Join(fakeDir, name), []byte(content), 0o644); err != nil {
		t.Fatal(err)
	}
}

// calls reads a shim log as one argv per call.
func calls(t *testing.T, log string) [][]string {
	t.Helper()
	b, err := os.ReadFile(log)
	if err != nil {
		t.Fatal(err)
	}
	var out [][]string
	for _, line := range strings.Split(strings.TrimSuffix(string(b), "\n"), "\n") {
		if line == "" {
			continue
		}
		args := strings.Split(line, "\x1f")
		out = append(out, args[:len(args)-1])
	}
	return out
}

func expectCalls(t *testing.T, log string, want ...[]string) {
	t.Helper()
	got := calls(t, log)
	if len(got) == 0 && len(want) == 0 {
		return
	}
	if !reflect.DeepEqual(got, want) {
		t.Errorf("%s calls\n got: %q\nwant: %q", filepath.Base(log), got, want)
	}
}

func argv(a ...string) []string { return a }
