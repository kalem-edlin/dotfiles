// Package tmuxio is the picker's tmux side: one snapshot read (one tmux call,
// one pane-mem call) and the actions that used to live in scripts/action.
// See docs/notes/tmux-agent-sessions.md, "Picker".
package tmuxio

import (
	"bytes"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
	"time"

	"agentpicker/state"
	"agentpicker/worktree"
)

// sep is U+241E. tmux may rewrite control characters in format values, and
// session or window names may contain almost anything else, so fields are
// joined with a printable character nobody types (as in v1).
const sep = "␞"

// fields is the list-panes format, in column order. The first 19 are v1's.
// The two paths are kept raw (no clean) and sit before numeric last
// columns, so a path with a line break in it is joined back up by
// parseRows like a multi-line command line is.
var fields = []string{
	"#{session_id}",
	"#{session_name}",
	"#{session_last_attached}",
	"#{window_id}",
	"#{window_index}",
	"#{window_name}",
	"#{window_active}",
	"#{pane_id}",
	"#{pane_index}",
	"#{pane_active}",
	"#{pane_pid}",
	"#{pane_current_command}",
	"#{@remote-host}",
	"#{@agent_kind}",
	"#{@agent_state}",
	"#{@agent_name}",
	"#{@agent_at}",
	"#{@agent_pid}",
	"#{@agent_subs}",
	"#{@workspace-last-command}",
	"#{@agent_state_at}",
	"#{@agent_empty}",
	"#{pane_current_path}",
	"#{@agent_cwd}",
	"#{@pane_focus_at}",
	"#{session_attached}",
	"#{@rw-root-id}",
}

// Column indexes into a row.
const (
	fSessionID = iota
	fSessionName
	fLastAttached
	fWindowID
	fWindowIndex
	fWindowName
	fWindowActive
	fPaneID
	fPaneIndex
	fPaneActive
	fPanePID
	fCommand
	fRemoteHost
	fAgentKind
	fAgentState
	fAgentName
	fAgentAt
	fAgentPID
	fAgentSubs
	fLastCommand
	fStateAt
	fAgentEmpty
	fPath
	fAgentCwd
	fFocusAt
	fAttached
	fRootID
	nFields
)

var listFormat = strings.Join(fields, sep)

// clientFormat is the client's line ahead of the panes: its session id and
// its active pane id.
const clientFormat = "#{session_id}" + sep + "#{pane_id}"

// paneMemPath is scripts/pane-mem. Empty means "locate it next to the
// binary"; tests point it at a fake.
var paneMemPath = ""

// Load reads one snapshot: one tmux call, then one pane-mem call, then
// rw's ownership records (a directory read, no process; D10) and the
// thread feed (one file read, no process; D14).
func (a *actions) Load() (*state.Snapshot, error) {
	var args []string
	if a.client != "" {
		args = append(args, "display-message", "-p", "-c", a.client, clientFormat, ";")
	}
	args = append(args, "list-panes", "-a", "-F", listFormat)
	out, err := runTmux(args...)
	if err != nil {
		return nil, err
	}
	// Without a client there is no client line; keep the shape the
	// parser expects (an empty first line), like v1.
	if a.client == "" {
		out = "\n" + out
	}
	cl, rows := parseRows(out)

	mem, err := readMem(memPIDs(rows))
	if err != nil {
		return nil, err
	}
	snap := buildSnapshot(cl, rows, mem, time.Now().Unix(), a.worktrees(), readOwnership())
	// The remote threads of the laptop client's feed: one more file read,
	// no process (D14, W8).
	attachThreads(snap, readFeed(), home())
	return snap, nil
}

// worktrees is the discovery result, read on the first load and kept for
// the picker run (V5): stay-open actions reload tmux state, not the
// filesystem. A lifecycle action that adds or removes worktrees (B3: N, R,
// D) must set a.rediscover so the next Load scans again.
func (a *actions) worktrees() []worktree.Entry {
	if a.discovered == nil || a.rediscover {
		a.discovered = worktree.Discover(worktree.DevRoot())
		if a.discovered == nil {
			a.discovered = []worktree.Entry{}
		}
		a.rediscover = false
	}
	return a.discovered
}

// parseSnapshot is parseRows plus buildSnapshot without ownership
// records, for tests.
func parseSnapshot(raw string, mem map[int]int64, now int64, entries ...worktree.Entry) *state.Snapshot {
	cl, rows := parseRows(raw)
	return buildSnapshot(cl, rows, mem, now, entries, ownership{})
}

// clientLine is the invoking client's first line: its session id and active
// pane id, both "" when unknown.
type clientLine struct{ session, pane string }

// parseRows splits raw tmux output: the first line is the client's session
// id and active pane id (possibly empty), every following record is one
// pane of nFields fields. A value with a raw newline in it (a multi-line
// @workspace-last-command, say) spreads a record over several lines, so
// lines are joined until the record has all its separators.
func parseRows(raw string) (clientLine, [][]string) {
	first, rest, _ := strings.Cut(raw, "\n")
	sid, pid, _ := strings.Cut(first, sep)
	cl := clientLine{session: strings.TrimSpace(sid), pane: strings.TrimSpace(pid)}

	var rows [][]string
	var acc string
	pending := false
	flush := func() {
		f := strings.Split(acc, sep)
		for len(f) < nFields {
			f = append(f, "")
		}
		if f[fSessionID] != "" && f[fPaneID] != "" {
			rows = append(rows, f)
		}
		acc, pending = "", false
	}
	for _, line := range strings.Split(rest, "\n") {
		if pending {
			acc += "\n" + line
		} else {
			if line == "" {
				continue
			}
			acc, pending = line, true
		}
		if strings.Count(acc, sep) >= nFields-1 {
			flush()
		}
	}
	if pending {
		flush()
	}
	return cl, rows
}

// memPIDs is every pane pid and every non-empty @agent_pid, for pane-mem.
func memPIDs(rows [][]string) []string {
	var pids []string
	for _, f := range rows {
		pids = append(pids, f[fPanePID])
		if f[fAgentPID] != "" {
			pids = append(pids, f[fAgentPID])
		}
	}
	return pids
}

// readMem runs pane-mem once. Its output is "PID KIB" per live root; a pid
// missing from it is not alive.
func readMem(pids []string) (map[int]int64, error) {
	mem := map[int]int64{}
	if len(pids) == 0 {
		return mem, nil
	}
	path := paneMemPath
	if path == "" {
		p, err := locatePaneMem()
		if err != nil {
			return nil, err
		}
		path = p
	}
	var stdout bytes.Buffer
	cmd := exec.Command(path, pids...)
	cmd.Stdout = &stdout
	if err := cmd.Run(); err != nil {
		// pane-mem always exits 0; a non-zero exit still leaves whatever
		// it printed usable. Only a failure to start is an error.
		var exitErr *exec.ExitError
		if !errors.As(err, &exitErr) {
			return nil, fmt.Errorf("pane-mem: %v", err)
		}
	}
	return parseMem(stdout.String()), nil
}

func parseMem(out string) map[int]int64 {
	mem := map[int]int64{}
	for _, line := range strings.Split(out, "\n") {
		f := strings.Fields(line)
		if len(f) != 2 {
			continue
		}
		pid, err1 := strconv.Atoi(f[0])
		kib, err2 := strconv.ParseInt(f[1], 10, 64)
		if err1 == nil && err2 == nil {
			mem[pid] = kib
		}
	}
	return mem
}

// locatePaneMem finds scripts/pane-mem from the binary, which lives at
// PLUGIN/bin/agent-picker. Resolve symlinks first: stow may link the binary.
func locatePaneMem() (string, error) {
	exe, err := os.Executable()
	if err != nil {
		return "", fmt.Errorf("pane-mem: locate binary: %v", err)
	}
	if real, err := filepath.EvalSymlinks(exe); err == nil {
		exe = real
	}
	plugin := filepath.Dir(filepath.Dir(exe))
	return filepath.Join(plugin, "scripts", "pane-mem"), nil
}

// buildSnapshot turns rows into the session tree and gives each discovered
// worktree the session named after it. Rules from v1: an agent whose
// @agent_pid is not alive is no agent; remote panes get no memory; an
// unknown agent state reads as idle. A remote pane's agent options are the
// worker agent's, mirrored by rw with no @agent_pid (R1), so it is an agent
// like a local one; a leftover local @agent_pid (the agent stopped at
// handoff) is still checked and hides stale options. own marks remote panes
// (by @rw-root-id) and remote worktrees (by root) from rw's records (D10).
func buildSnapshot(cl clientLine, rows [][]string, mem map[int]int64, now int64, entries []worktree.Entry, own ownership) *state.Snapshot {
	current := cl.session
	snap := &state.Snapshot{CurrentID: current, CurrentPane: cl.pane, Now: now}
	sessions := map[string]*state.Session{}
	windows := map[string]*state.Window{}

	for _, f := range rows {
		s := sessions[f[fSessionID]]
		if s == nil {
			s = &state.Session{
				ID:           f[fSessionID],
				Name:         clean(f[fSessionName]),
				LastAttached: atoi64(f[fLastAttached]),
				Attached:     atoi(f[fAttached]) > 0,
				Current:      current != "" && f[fSessionID] == current,
			}
			sessions[s.ID] = s
			snap.Sessions = append(snap.Sessions, s)
		}
		// Window ids are unique per server, but a window linked into two
		// sessions has one id in both, so key by session too.
		wkey := s.ID + " " + f[fWindowID]
		w := windows[wkey]
		if w == nil {
			w = &state.Window{
				ID:      f[fWindowID],
				Index:   atoi(f[fWindowIndex]),
				Name:    clean(f[fWindowName]),
				Active:  f[fWindowActive] == "1",
				Session: s,
			}
			windows[wkey] = w
			s.Windows = append(s.Windows, w)
		}
		w.Panes = append(w.Panes, buildPane(f, mem, w, own))
	}

	for _, s := range snap.Sessions {
		sort.SliceStable(s.Windows, func(i, j int) bool { return s.Windows[i].Index < s.Windows[j].Index })
		for _, w := range s.Windows {
			sort.SliceStable(w.Panes, func(i, j int) bool { return w.Panes[i].Index < w.Panes[j].Index })
		}
	}
	// Matching runs in tmux's session order, before the sort, so a name
	// shared by two worktrees resolves the same way whatever the order.
	snap.Worktrees = buildWorktrees(entries, snap.Sessions)
	for _, t := range snap.Worktrees {
		_, t.Remote = own.byRoot[filepath.Clean(t.Root)]
	}
	sortRows(snap.Sessions)
	sortRows(snap.Worktrees)
	return snap
}

// buildWorktrees makes a row per discovered worktree and gives it the
// session named after its directory (V1): a window is in a worktree because
// it is in that session, and pane directories never group. When two
// worktrees share a basename (two clones of one project), the session goes
// to the one holding a pane's directory, else to the first discovered. A
// session takes one worktree at most; sessions named after none stay plain
// session rows. The result is in discovery order, unsorted.
func buildWorktrees(entries []worktree.Entry, sessions []*state.Session) []*state.Worktree {
	out := make([]*state.Worktree, 0, len(entries))
	byName := map[string][]*state.Worktree{}
	for _, e := range entries {
		t := &state.Worktree{
			Root: e.Root, Name: e.Name, Repo: e.Repo, Branch: e.Branch, Head: e.Head,
			Main: e.Main, Locked: e.Locked, Missing: e.Missing, ActiveAt: e.ActiveAt,
		}
		out = append(out, t)
		n := state.SessionName(e.Name)
		byName[n] = append(byName[n], t)
	}
	for _, s := range sessions {
		var t *state.Worktree
		for _, c := range byName[s.Name] {
			if c.Session != nil {
				continue
			}
			if t == nil {
				t = c
			}
			if holdsPane(c.Root, s) {
				t = c
				break
			}
		}
		if t == nil {
			continue
		}
		t.Session, t.Current, t.Windows = s, s.Current, s.Windows
		t.Panes = s.Members()
		for _, p := range t.Panes {
			p.Worktree = t
		}
	}
	return out
}

// holdsPane reports whether a pane of s has its directory at or under root.
func holdsPane(root string, s *state.Session) bool {
	for _, w := range s.Windows {
		for _, p := range w.Panes {
			if d := p.Dir(); d == root || strings.HasPrefix(d, root+"/") {
				return true
			}
		}
	}
	return false
}

// sortRows orders rows for display, by last access only (D78): top to
// bottom, so the most recently accessed row sits nearest the cursor at the
// bottom, with the client's own row last. Agent states do not reorder
// rows. Stable, so full ties keep tmux's order.
func sortRows[R state.Row](rows []R) {
	sort.SliceStable(rows, func(i, j int) bool {
		a, b := rows[i], rows[j]
		if a.IsCurrent() != b.IsCurrent() {
			return b.IsCurrent()
		}
		return a.Recency() < b.Recency()
	})
}

func buildPane(f []string, mem map[int]int64, w *state.Window, own ownership) *state.Pane {
	p := &state.Pane{
		ID:          f[fPaneID],
		Index:       atoi(f[fPaneIndex]),
		Active:      f[fPaneActive] == "1",
		PID:         atoi(f[fPanePID]),
		Command:     clean(f[fCommand]),
		LastCommand: clean(f[fLastCommand]),
		Remote:      f[fRemoteHost] != "" || (f[fRootID] != "" && own.byID[f[fRootID]]),
		RootID:      f[fRootID],
		Path:        f[fPath],
		AgentCwd:    f[fAgentCwd],
		FocusAt:     atoi64(f[fFocusAt]),
		Window:      w,
	}
	if !p.Remote {
		p.MemKB, p.HasMem = mem[p.PID]
	}

	kind := f[fAgentKind]
	if kind != "" && f[fAgentPID] != "" {
		pid, err := strconv.Atoi(f[fAgentPID])
		if _, alive := mem[pid]; err != nil || !alive {
			kind = "" // died without clearing its options
		}
	}
	if kind == "" {
		return p
	}
	p.AgentKind = kind
	p.AgentName = clean(f[fAgentName])
	p.AgentEmpty = f[fAgentEmpty] == "1"
	p.AgentAt = atoi64(f[fAgentAt])
	p.StateAt = atoi64(f[fStateAt])
	p.Subs = f[fAgentSubs]
	switch st := state.State(f[fAgentState]); st {
	case state.StateAwaiting, state.StateDone, state.StateWorking:
		p.State = st
	case state.StateDisconnected:
		if p.Remote {
			p.State = st
		} else {
			p.State = state.StateIdle
		}
	default:
		p.State = state.StateIdle
	}
	return p
}

// clean replaces tabs and line breaks with spaces so a name cannot break a
// rendered row.
func clean(s string) string {
	if !strings.ContainsAny(s, "\t\r\n") {
		return s
	}
	return strings.NewReplacer("\t", " ", "\r", " ", "\n", " ").Replace(s)
}

func atoi(s string) int {
	n, _ := strconv.Atoi(s)
	return n
}

func atoi64(s string) int64 {
	n, _ := strconv.ParseInt(s, 10, 64)
	return n
}
